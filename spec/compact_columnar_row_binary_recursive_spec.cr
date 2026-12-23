require "./spec_helper"

class CrystalClick::CompactColumnarPlan
  def row_binary_spec_decode(streams : CrystalClick::BinaryBulkStreams, rows : UInt64) : CrystalClick::CompactColumnarMark
    decode_mark(streams, rows, CrystalClick::BinaryCodecBudget.new(limits))
  end
end

private class RowBinaryReentrantSink < IO
  getter bytes = IO::Memory.new
  getter nested = IO::Memory.new
  getter entered = false

  def initialize(@mark : CrystalClick::CompactColumnarMark)
  end

  def read(slice : Bytes) : Int32
    raise IO::Error.new("write only")
  end

  def write(slice : Bytes) : Nil
    unless @entered
      @entered = true
      @mark.write_row_binary(@nested)
    end
    @bytes.write(slice)
  end
end

describe "CompactColumnarMark row binary cursor isolation" do
  it "jumps over every instruction of a NULL tuple and resumes at its sibling" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    byte = t.primitive("UInt8")
    strings = t.array(t.primitive("String"))
    pair = t.tuple([byte, strings])
    optional = t.nullable(pair)
    root = t.tuple([optional, byte])
    child = v.tuple(pair, [v.fixed(byte, Bytes[7]), v.array(strings, [v.string("ab"), v.string("")])])
    rows = [
      v.tuple(root, [v.nullable(optional), v.fixed(byte, Bytes[11])]),
      v.tuple(root, [v.nullable(optional, child), v.fixed(byte, Bytes[12])]),
      v.tuple(root, [v.nullable(optional), v.fixed(byte, Bytes[13])]),
    ]
    mark = row_binary_spec_mark(root, rows, CrystalClick::BinaryBulkProfile.with_size_stream)
    output = IO::Memory.new
    mark.write_row_binary(output)
    output.to_slice.should eq(Bytes[1, 11, 0, 7, 2, 2, 97, 98, 0, 12, 1, 13])
  end

  it "writes deep arrays beyond the inline register capacity with custom limits" do
    type = CrystalClick::BinaryDataType.primitive("String")
    value = CrystalClick::BinaryValue.string(type, Bytes[120])
    65.times do
      type = CrystalClick::BinaryDataType.array(type)
      value = CrystalClick::BinaryValue.array(type, [value])
    end
    empty = CrystalClick::BinaryValue.array(type, [] of CrystalClick::BinaryValue)
    limits = CrystalClick::BinaryCodecLimits.new(
      max_depth: 80, max_nodes: 4096, max_elements: 4096, max_bytes: 1_000_000
    )
    mark = row_binary_spec_mark(type, [value, empty, value], CrystalClick::BinaryBulkProfile.with_size_stream, limits)
    expected = IO::Memory.new
    65.times { expected.write_byte(1_u8) }
    expected.write(Bytes[1, 120, 0])
    65.times { expected.write_byte(1_u8) }
    expected.write(Bytes[1, 120])
    2.times do
      output = IO::Memory.new
      mark.write_row_binary(output)
      output.to_slice.should eq(expected.to_slice)
    end
  end

  it "keeps nested sibling and nullable child positions across reentrant writes and failures" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    number = t.primitive("UInt8")
    string = t.primitive("String")
    nullable = t.nullable(string)
    pair = t.tuple([nullable, number] of CrystalClick::BinaryDataType)
    inner = t.array(pair)
    outer = t.array(inner)
    expected = IO::Memory.new
    rows = [] of CrystalClick::BinaryValue
    3.times do |row|
      expected.write(Bytes[4, 0, 2])
      expected.write(Bytes[1, (10 + row).to_u8, 0, 1, 65, (20 + row).to_u8])
      expected.write(Bytes[0, 1, 0, 0x80, 0x20])
      payload = Bytes.new(4096, (97 + row).to_u8)
      expected.write(payload)
      expected.write_byte((30 + row).to_u8)
      rows << v.array(outer, [
        v.array(inner, [] of CrystalClick::BinaryValue),
        v.array(inner, [
          v.tuple(pair, [v.nullable(nullable), v.fixed(number, Bytes[(10 + row).to_u8])] of CrystalClick::BinaryValue),
          v.tuple(pair, [v.nullable(nullable, v.string(string, Bytes[65])), v.fixed(number, Bytes[(20 + row).to_u8])] of CrystalClick::BinaryValue),
        ] of CrystalClick::BinaryValue),
        v.array(inner, [] of CrystalClick::BinaryValue),
        v.array(inner, [
          v.tuple(pair, [v.nullable(nullable, v.string(string, payload)), v.fixed(number, Bytes[(30 + row).to_u8])] of CrystalClick::BinaryValue),
        ] of CrystalClick::BinaryValue),
      ] of CrystalClick::BinaryValue)
    end
    mark = row_binary_spec_mark(outer, rows, CrystalClick::BinaryBulkProfile.with_size_stream)
    sink = RowBinaryReentrantSink.new(mark)
    mark.write_row_binary(sink)
    sink.entered.should be_true
    sink.bytes.to_slice.should eq(expected.to_slice)
    sink.nested.to_slice.should eq(expected.to_slice)
    expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(5000)) }
    retry_sink = IO::Memory.new
    mark.write_row_binary(retry_sink)
    retry_sink.to_slice.should eq(expected.to_slice)
  end
end

private class RowBinarySpecSink < IO
  getter bytes = IO::Memory.new
  getter calls = 0

  def initialize(@limit : Int32? = nil)
  end

  def read(slice : Bytes) : Int32
    raise IO::Error.new("write only")
  end

  def write(slice : Bytes) : Nil
    if limit = @limit
      raise IO::Error.new("sink full") if @bytes.size + slice.size > limit
    end
    @calls += 1
    @bytes.write(slice)
  end
end

private def row_binary_spec_mark(
  type : CrystalClick::BinaryDataType,
  rows : Array(CrystalClick::BinaryValue),
  profile : CrystalClick::BinaryBulkProfile,
  limits : CrystalClick::BinaryCodecLimits = CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS,
) : CrystalClick::CompactColumnarMark
  streams = CrystalClick::BinaryBulkCodec.encode(type, [rows], profile: profile, limits: limits)
  plan = CrystalClick::CompactColumnarPlan.new(type, profile, limits)
  plan.row_binary_spec_decode(streams, rows.size.to_u64)
end

describe "CompactColumnarMark recursive RowBinary output" do
  it "preserves grouped numeric runs at exact buffer fit and across multiple buffers" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    word = t.primitive("UInt16")
    byte = t.primitive("UInt8")
    pair = t.tuple([word, word])
    array = t.array(pair)
    root = t.tuple([word, array, byte])
    expected = IO::Memory.new
    limits = CrystalClick::BinaryCodecLimits.new(max_depth: 16, max_nodes: 100_000, max_elements: 100_000, max_bytes: 1_000_000)
    [{1022, Bytes[0xfe, 7]}, {1023, Bytes[0xff, 7]},
     {1024, Bytes[0x80, 8]}, {2049, Bytes[0x81, 0x10]}].each do |count, length|
      expected.clear
      # The two byte prefix and two byte length leave 4092 bytes for pairs.
      expected.write(Bytes[0xa1, 0xb2])
      expected.write(length)
      pairs = Array(CrystalClick::BinaryValue).new(count) do |i|
        left = Bytes[(i % 256).to_u8, 0x81]
        right = Bytes[0xff, ((i * 17) % 256).to_u8]
        expected.write(left)
        expected.write(right)
        v.tuple(pair, [v.fixed(word, left), v.fixed(word, right)])
      end
      expected.write_byte(0x5a_u8)
      row = v.tuple(root, [v.fixed(word, Bytes[0xa1, 0xb2]), v.array(array, pairs), v.fixed(byte, Bytes[0x5a])])
      mark = row_binary_spec_mark(root, [row], CrystalClick::BinaryBulkProfile.with_size_stream, limits)
      sink = RowBinarySpecSink.new
      mark.write_row_binary(sink)
      sink.bytes.to_slice.should eq(expected.to_slice)
    end
  end

  it "uses only emitted bytes when nullable and string fields interrupt numeric runs" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    word = t.primitive("UInt32")
    wide = t.primitive("UInt64")
    byte = t.primitive("UInt8")
    string = t.primitive("String")
    optional = t.nullable(wide)
    item = t.tuple([word, optional])
    array = t.array(item)
    root = t.tuple([byte, array, string, word])
    expected = IO::Memory.new
    rows = [0, 1, 1024].map do |count|
      expected.write_byte(0x7f_u8)
      case count
      when    0 then expected.write_byte(0_u8)
      when    1 then expected.write_byte(1_u8)
      when 1024 then expected.write(Bytes[0x80, 8])
      end
      items = Array(CrystalClick::BinaryValue).new(count) do |i|
        fixed = Bytes[(i % 256).to_u8, 2, 3, 4]
        payload = Bytes.new(8) { |j| ((i + j * 9) % 256).to_u8 }
        missing = i % 3 != 1
        expected.write(fixed)
        expected.write_byte(missing ? 1_u8 : 0_u8)
        expected.write(payload) unless missing
        value = missing ? v.nullable(optional) : v.nullable(optional, v.fixed(wide, payload))
        v.tuple(item, [v.fixed(word, fixed), value])
      end
      expected.write(Bytes[1, 0xee])
      expected.write(Bytes[9, 8, 7, 6])
      v.tuple(root, [v.fixed(byte, Bytes[0x7f]), v.array(array, items), v.string(string, Bytes[0xee]), v.fixed(word, Bytes[9, 8, 7, 6])])
    end
    limits = CrystalClick::BinaryCodecLimits.new(max_depth: 16, max_nodes: 100_000, max_elements: 100_000, max_bytes: 1_000_000)
    mark = row_binary_spec_mark(root, rows, CrystalClick::BinaryBulkProfile.with_size_stream, limits)
    sink = RowBinaryReentrantSink.new(mark)
    mark.write_row_binary(sink)
    sink.bytes.to_slice.should eq(expected.to_slice)
    sink.nested.to_slice.should eq(expected.to_slice)
    expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(4096)) }
    retry_sink = IO::Memory.new
    mark.write_row_binary(retry_sink)
    retry_sink.to_slice.should eq(expected.to_slice)
  end

  it "keeps numeric array fields aligned across nulls, empty rows and buffer flushes" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    limits = CrystalClick::BinaryCodecLimits.new(max_depth: 16, max_nodes: 32_768, max_elements: 8192, max_bytes: 1_000_000)
    [{"UInt8", 1}, {"Int16", 2}, {"Float32", 4}, {"UInt64", 8}].each do |name, width|
      first = t.primitive(name)
      second = t.primitive("Float64")
      optional = t.nullable(second)
      pair = t.tuple([first, optional], ["key", "value"])
      array = t.array(pair)
      expected = IO::Memory.new
      position = 0
      rows = [{127, Bytes[127]}, {0, Bytes[0]}, {128, Bytes[0x80, 1]}, {513, Bytes[0x81, 4]}].map do |count, prefix|
        expected.write(prefix)
        values = Array(CrystalClick::BinaryValue).new(count) do
          key = Bytes.new(width) { |i| ((position + i * 13) % 256).to_u8 }
          payload = Bytes.new(8) { |i| ((position * 7 + i) % 256).to_u8 }
          missing = position % 3 == 0
          expected.write(key)
          expected.write_byte(missing ? 1_u8 : 0_u8)
          expected.write(payload) unless missing
          position += 1
          value = missing ? v.nullable(optional) : v.nullable(optional, v.fixed(second, payload))
          v.tuple(pair, [v.fixed(first, key), value])
        end
        v.array(array, values)
      end
      mark = row_binary_spec_mark(array, rows, CrystalClick::BinaryBulkProfile.with_size_stream, limits)
      sink = RowBinaryReentrantSink.new(mark)
      mark.write_row_binary(sink)
      sink.bytes.to_slice.should eq(expected.to_slice)
      sink.nested.to_slice.should eq(expected.to_slice)
      expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(4096)) }
      retry_sink = IO::Memory.new
      mark.write_row_binary(retry_sink)
      retry_sink.to_slice.should eq(expected.to_slice)
    end
  end

  it "preserves flattened tuple order with independent nullable fields and a following sibling" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    byte = t.primitive("UInt8")
    optional = t.nullable(byte)
    pair = t.tuple([byte, optional])
    item = t.tuple([optional, pair])
    array = t.array(item)
    root = t.tuple([array, byte])
    values = Array(CrystalClick::BinaryValue).new(4) do |i|
      first = i.bit(0) == 0 ? v.nullable(optional, v.fixed(byte, Bytes[11])) : v.nullable(optional)
      last = i.bit(1) == 0 ? v.nullable(optional, v.fixed(byte, Bytes[22])) : v.nullable(optional)
      v.tuple(item, [first, v.tuple(pair, [v.fixed(byte, Bytes[33]), last])])
    end
    rows = [values, [] of CrystalClick::BinaryValue, values.reverse].map do |items|
      v.tuple(root, [v.array(array, items), v.fixed(byte, Bytes[99])])
    end
    mark = row_binary_spec_mark(root, rows, CrystalClick::BinaryBulkProfile.single_stream)
    output = IO::Memory.new
    mark.write_row_binary(output)
    output.to_slice.should eq(Bytes[
      4, 0, 11, 33, 0, 22, 1, 33, 0, 22, 0, 11, 33, 1, 1, 33, 1, 99,
      0, 99,
      4, 1, 33, 1, 0, 11, 33, 1, 1, 33, 0, 22, 0, 11, 33, 0, 22, 99,
    ])
  end

  it "writes short, wide and nested numeric runs on either side of the inline program limit" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    byte = t.primitive("UInt8")
    optional = t.nullable(byte)
    # Two loop instructions for each Array surround the fields.
    [1, 2, 3, 4, 5, 60, 61].each do |count|
      item = t.tuple(Array.new(count, optional))
      inner = t.array(item)
      outer = t.array(inner)
      expected = IO::Memory.new
      expected.write(Bytes[3, 0, 3])
      items = Array(CrystalClick::BinaryValue).new(3) do |row|
        fields = Array(CrystalClick::BinaryValue).new(count) do |column|
          if (row + column).odd?
            expected.write_byte(1_u8)
            v.nullable(optional)
          else
            value = (row * 64 + column).to_u8
            expected.write(Bytes[0, value])
            v.nullable(optional, v.fixed(byte, Bytes[value]))
          end
        end
        v.tuple(item, fields)
      end
      expected.write_byte(0_u8)
      empty = v.array(inner, [] of CrystalClick::BinaryValue)
      rows = [v.array(outer, [empty, v.array(inner, items), empty])]
      mark = row_binary_spec_mark(outer, rows, CrystalClick::BinaryBulkProfile.single_stream)
      output = IO::Memory.new
      mark.write_row_binary(output)
      output.to_slice.should eq(expected.to_slice)
    end
  end

  it "writes nested tuples, arrays, nullable strings and fixed bytes in row order" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    number = t.primitive("UInt32")
    string = t.primitive("String")
    nullable = t.nullable(string)
    items = t.array(nullable)
    tuple = t.tuple([number, items, string] of CrystalClick::BinaryDataType, ["n", "items", "tail"])
    nested = t.array(tuple)
    long = "x" * 128
    values = [
      v.array(nested, [
        v.tuple(tuple, [
          v.fixed(number, Bytes[0x78, 0x56, 0x34, 0x12]),
          v.array(items, [v.nullable(nullable), v.nullable(nullable, v.string(string, Bytes[0, 0xff])), v.nullable(nullable, v.string(string, Bytes.empty))] of CrystalClick::BinaryValue),
          v.string(string, long.to_slice),
        ] of CrystalClick::BinaryValue),
        v.tuple(tuple, [
          v.fixed(number, Bytes[0xff, 0, 0x80, 0x7f]),
          v.array(items, [] of CrystalClick::BinaryValue),
          v.string(string, "z".to_slice),
        ] of CrystalClick::BinaryValue),
      ] of CrystalClick::BinaryValue),
      v.array(nested, [] of CrystalClick::BinaryValue),
    ] of CrystalClick::BinaryValue
    expected = IO::Memory.new
    expected.write(Bytes[2, 0x78, 0x56, 0x34, 0x12, 3, 1, 0, 2, 0, 0xff, 0, 0, 0x80, 1])
    expected << long
    expected.write(Bytes[0xff, 0, 0x80, 0x7f, 0, 1, 0x7a, 0])
    profile = CrystalClick::BinaryBulkProfile.with_size_stream
    mark = row_binary_spec_mark(nested, values, profile)
    other = row_binary_spec_mark(nested, [] of CrystalClick::BinaryValue, profile)
    GC.collect
    sink = RowBinarySpecSink.new
    sink.write_byte(42_u8)
    mark.write_row_binary(sink)
    other.write_row_binary(sink)
    mark.write_row_binary(sink)
    wanted = IO::Memory.new
    wanted.write_byte(42_u8)
    wanted.write(expected.to_slice)
    wanted.write(expected.to_slice)
    sink.bytes.to_slice.should eq(wanted.to_slice)
    expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(8)) }
    retry_sink = RowBinarySpecSink.new
    mark.write_row_binary(retry_sink)
    retry_sink.bytes.to_slice.should eq(expected.to_slice)
    retry_sink.calls.should eq(1)
  end

  it "writes multi-byte array lengths and preserves numeric payloads" do
    number = CrystalClick::BinaryDataType.primitive("Int16")
    array = CrystalClick::BinaryDataType.array(number)
    values = Array(CrystalClick::BinaryValue).new(128) do |index|
      CrystalClick::BinaryValue.fixed(number, Bytes[index.to_u8, 0xff])
    end
    rows = [CrystalClick::BinaryValue.array(array, values)]
    expected = IO::Memory.new
    expected.write(Bytes[0x80, 1])
    128.times { |index| expected.write(Bytes[index.to_u8, 0xff]) }
    [CrystalClick::BinaryBulkProfile.single_stream, CrystalClick::BinaryBulkProfile.with_size_stream].each do |profile|
      mark = row_binary_spec_mark(array, rows, profile)
      actual = IO::Memory.new
      mark.write_row_binary(actual)
      actual.to_slice.should eq(expected.to_slice)
    end
  end

  it "preserves scalar roots across buffer and VarUInt boundaries" do
    string = CrystalClick::BinaryDataType.primitive("String")
    lengths = [0, 4095, 4096, 4097, 16383, 16384, 32768]
    prefixes = [
      Bytes[0], Bytes[0xff, 0x1f], Bytes[0x80, 0x20], Bytes[0x81, 0x20],
      Bytes[0xff, 0x7f], Bytes[0x80, 0x80, 1], Bytes[0x80, 0x80, 2],
    ]
    expected = IO::Memory.new
    rows = lengths.map_with_index do |length, index|
      payload = Bytes.new(length) { |offset| ((offset + index) % 251).to_u8 }
      expected.write(prefixes[index])
      expected.write(payload)
      CrystalClick::BinaryValue.string(string, payload)
    end
    mark = row_binary_spec_mark(string, rows, CrystalClick::BinaryBulkProfile.with_size_stream)
    sink = RowBinarySpecSink.new
    mark.write_row_binary(sink)
    sink.bytes.to_slice.should eq(expected.to_slice)
    expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(4096)) }
    again = IO::Memory.new
    mark.write_row_binary(again)
    again.to_slice.should eq(expected.to_slice)
  end

  it "writes a fixed-width scalar root without framing" do
    number = CrystalClick::BinaryDataType.primitive("UInt64")
    payloads = [Bytes[0, 1, 2, 3, 4, 5, 6, 7], Bytes[0xff, 0xfe, 0xfd, 0xfc, 0xfb, 0xfa, 0xf9, 0xf8]]
    rows = payloads.map { |payload| CrystalClick::BinaryValue.fixed(number, payload) }
    mark = row_binary_spec_mark(number, rows, CrystalClick::BinaryBulkProfile.single_stream)
    output = RowBinarySpecSink.new
    mark.write_row_binary(output)
    output.calls.should eq(1)
    output.bytes.to_slice.should eq(Bytes[0, 1, 2, 3, 4, 5, 6, 7, 0xff, 0xfe, 0xfd, 0xfc, 0xfb, 0xfa, 0xf9, 0xf8])
  end

  it "interleaves fixed fields and strings around the output buffer boundary" do
    number = CrystalClick::BinaryDataType.primitive("UInt8")
    string = CrystalClick::BinaryDataType.primitive("String")
    tuple = CrystalClick::BinaryDataType.tuple([number, string, number] of CrystalClick::BinaryDataType)
    expected = IO::Memory.new
    lengths = [4091, 4092, 4093, 4096, 4097, 8192]
    prefixes = [Bytes[0xfb, 0x1f], Bytes[0xfc, 0x1f], Bytes[0xfd, 0x1f],
                Bytes[0x80, 0x20], Bytes[0x81, 0x20], Bytes[0x80, 0x40]]
    rows = lengths.map_with_index do |length, index|
      payload = Bytes.new(length, (index + 1).to_u8)
      expected.write_byte(index.to_u8)
      expected.write(prefixes[index])
      expected.write(payload)
      expected.write_byte(0xff_u8)
      CrystalClick::BinaryValue.tuple(tuple, [
        CrystalClick::BinaryValue.fixed(number, Bytes[index.to_u8]),
        CrystalClick::BinaryValue.string(string, payload),
        CrystalClick::BinaryValue.fixed(number, Bytes[0xff]),
      ] of CrystalClick::BinaryValue)
    end
    mark = row_binary_spec_mark(tuple, rows, CrystalClick::BinaryBulkProfile.with_size_stream)
    output = RowBinarySpecSink.new
    mark.write_row_binary(output)
    output.bytes.to_slice.should eq(expected.to_slice)
  end
end

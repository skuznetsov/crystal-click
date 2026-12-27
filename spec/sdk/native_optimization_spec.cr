require "spec"
require "../../src/crystal-click/formats"

module CrystalClick
  # Deliberately fragments a caller-owned, mutable source without changing
  # the order of bytes returned by IO#read.
  private class NativeOptimizationFragmentedIO < IO
    getter position = 0
    getter reads = 0

    def initialize(@source : Bytes, @fragment : Int32)
    end

    def read(slice : Bytes) : Int32
      @reads += 1
      n = Math.min(Math.min(slice.size, @fragment), @source.size - @position)
      slice[0, n].copy_from(@source[@position, n])
      @position += n
      n
    end

    def write(slice : Bytes) : Nil
      raise "unexpected write"
    end
  end

  # A borrowed peek is invalidated on the very next read or skip. Its
  # storage must never become the backing of a published view.
  private class NativePeekInput < IO
    getter skips = 0
    getter peeks = 0
    @window = Bytes.empty

    def initialize(@source : IO::Memory, @limit : Int32)
    end

    def peek : Bytes?
      @peeks += 1
      data = @source.peek
      @window = data[0, Math.min(data.size, @limit)].dup
    end

    def skip(bytes_count : Int) : Nil
      @skips += 1
      @window.fill(0xee_u8)
      @source.skip(bytes_count)
    end

    def read(slice : Bytes) : Int32
      @window.fill(0xee_u8)
      @source.read(slice)
    end

    def write(slice : Bytes) : Nil
      raise "unexpected write"
    end
  end

  private def self.native_optimization_batch(rows : Int32) : Batch
    edges = [0, 1, 127, 128, 129, 16_383, 16_384, 16_385, 65_535, 65_536]
    raw = String.new(Bytes[0, 255, 128, 65, 0])
    strings = Array(String).new(rows) do |i|
      if i == 0
        "p" * 16_360
      elsif i == 1
        "q" * 128
      elsif i < 2 + edges.size
        "z" * edges[i - 2]
      elsif i % 11 == 0
        ""
      else
        "row-#{i}-#{raw}"
      end
    end
    # Nonempty physical string slots under NULL exercise the wire bytes
    # independently of the logical value returned by Column#[].
    flags = Bytes.new(rows) { |i| i % 5 == 0 ? 1_u8 : 0_u8 }
    nullable = Array(String).new(rows) { |i| i % 3 == 0 ? raw : "n#{i}" }
    arrays = Array(Array(String)).new(rows) do |i|
      i % 3 == 0 ? [] of String : ["a#{i}", raw]
    end
    maps = Array(Array(Tuple(String, String))).new(rows) do |i|
      i % 4 == 0 ? [] of Tuple(String, String) : [{raw, "m#{i}"}, {raw, ""}]
    end
    Batch.new([
      Column.string("s", strings),
      Column.from_buffers("n", ColumnType::NullableString, Bytes.empty, null_map: flags, strings: nullable),
      Column.array_string("a", arrays),
      Column.map_string_string("m", maps),
      Column.uint64("u", Array(UInt64).new(rows) { |i| UInt64::MAX - i.to_u64 }),
    ])
  end

  # Return only the decoded blocks. Neither the reader nor the mutable source
  # remains in scope while the caller checks the escaped views.
  private def self.native_optimization_read(wire : String, mode : Symbol) : Tuple(Batch, Batch)
    mutable = wire.to_slice.dup
    reader = case mode
             when :string
               Native::Reader.new(wire)
             when :io
               Native::Reader.new(IO::Memory.new(mutable))
             when :fragmented
               Native::Reader.new(NativeOptimizationFragmentedIO.new(mutable, 31))
             when :slabs
               Native::Reader.new(Native::ReceiveSlabs.new(NativeOptimizationFragmentedIO.new(mutable, 4093)))
             else
               raise "unknown mode"
             end
    first = reader.read.not_nil!
    second = reader.read.not_nil!
    reader.read.should be_nil
    mutable.fill(0_u8)
    {first, second}
  end

  private def self.native_optimization_escape(mode : Symbol) : Tuple(Bytes, Bytes, Bytes)
    key = "key\0\xff" * 4_000
    value = "value\0\x80" * 9_000
    hidden = "null\0\xfe"
    batch = Batch.new([
      Column.map_string_string("m", [[{key, value}, {key, ""}]]),
      Column.from_buffers("n", ColumnType::NullableString, Bytes.empty,
        null_map: Bytes[1], strings: [hidden]),
    ])
    output = IO::Memory.new
    writer = Native::Writer.new(output)
    writer.write(batch)
    writer.write(batch)
    first, _ = native_optimization_read(output.to_s, mode)
    {first["m"].key_view(1), first["m"].string_view(0), first["n"].string_view(0)}
  end

  describe "Native string lane decoding" do
    it "scans physical slots in order with independent, restartable traversals" do
      original = native_optimization_batch(8_193)
      wire = IO::Memory.new
      writer = Native::Writer.new(wire)
      2.times { writer.write(original) }
      [:string, :io, :fragmented, :slabs].each do |mode|
        decoded, _ = native_optimization_read(wire.to_s, mode)
        {"s", "n", "a", "m"}.each do |name|
          column = decoded[name]
          i = 0
          column.each_string_view do |bytes|
            bytes.read_only?.should be_true
            bytes.should eq(original[name].string_view(i))
            bytes.to_unsafe.should eq(column.string_view(i).to_unsafe)
            if i == 12
              column.string_view(-1).should eq(original[name].string_view(-1))
              column.each_string_view do |nested|
                nested.should eq(original[name].string_view(0))
                break
              end
            end
            i += 1
          end
          i.should eq(original[name].value_count)
        end
        i = 0
        decoded["m"].each_key_view do |bytes|
          bytes.read_only?.should be_true
          bytes.should eq(original["m"].key_view(i))
          i += 1
        end
        i.should eq(original["m"].value_count)
      end
    end

    it "distinguishes an empty lane from a missing lane before yielding" do
      empty = native_optimization_batch(0)
      empty["s"].each_string_view { fail "empty string lane" }
      empty["m"].each_key_view { fail "empty key lane" }
      expect_raises(ArgumentError, /no string values/) { empty["u"].each_string_view { } }
      expect_raises(ArgumentError, /no map keys/) { empty["s"].each_key_view { } }
    end

    it "reads short strings in at most one IO call per slot plus framing and slab boundaries" do
      count = 8192
      values = Array(String).new(count) { |i| i.even? ? "even" : "odd-value" }
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([Column.string("s", values)]))
      source = wire.to_slice.dup
      input = NativeOptimizationFragmentedIO.new(source, Int32::MAX)
      reader = Native::Reader.new(input)
      column = reader.read.not_nil!["s"]
      input.position.should eq(wire.size)
      input.reads.should be <= count + 64
      source.fill(0xff_u8)
      values.each_with_index { |value, i| column.string_view(i).should eq(value.to_slice) }
    end

    it "stops at the last payload even on short reads and multi-byte lengths" do
      values = ["abc", "", "a", "b" * 128, "c" * 127, "d" * 16_384, "e", "\0\xff"]
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([Column.string("s", values)]))
      source = wire.to_s + "\xff"
      exact = Native::Limits.new(max_block_bytes: wire.size.to_i64, max_expanded_bytes: 1_000_000_i64)
      [Native::Limits.new, exact].each do |limits|
        [1, 2, 17, Int32::MAX].each do |fragment|
          input = NativeOptimizationFragmentedIO.new(source.to_slice, fragment)
          column = Native::Reader.new(input, limits).read.not_nil!["s"]
          values.each_with_index { |value, i| column.string_view(i).should eq(value.to_slice) }
          input.position.should eq(wire.size)
          input.read_byte.should eq(0xff_u8)
        end
      end
    end

    it "validates a carried length and retires the reader on any incomplete slot" do
      # One String column, two rows. The next byte after abc starts row two.
      header = "\x01\x02\x01s\x06String\x03abc"
      ["", "\x80", "\x02z", "\x80\x00", "\xff\xff\xff\xff\x08"].each do |tail|
        input = NativeOptimizationFragmentedIO.new((header + tail).to_slice, 2)
        reader = Native::Reader.new(input)
        case tail
        when "\x80\x00"
          expect_raises(Native::FormatError, /noncanonical/) { reader.read }
        when "\xff\xff\xff\xff\x08"
          expect_raises(Native::LimitError, /VarUInt/) { reader.read }
        else
          expect_raises(Native::FormatError, /truncated/) { reader.read }
        end
        reader.schema.should be_nil
        expect_raises(Native::FormatError, /failed earlier/) { reader.read }
      end
    end

    it "checks the wire allowance before looking ahead and the expanded allowance before the next payload" do
      header = "\x01\x02\x01s\x06String\x03abc"
      source = header + "\x01z"
      budget = Native::AllocationBudget.new(1_000_000_i64)
      Native::Reader.new(source, allocation_budget: budget).read
      expanded = 1_000_000_i64 - budget.remaining_bytes
      input = NativeOptimizationFragmentedIO.new(source.to_slice, Int32::MAX)
      short_wire = Native::Limits.new(max_block_bytes: header.bytesize.to_i64, max_expanded_bytes: expanded)
      expect_raises(Native::LimitError, /block byte limit/) { Native::Reader.new(input, short_wire).read }
      input.position.should eq(header.bytesize)

      input = NativeOptimizationFragmentedIO.new(source.to_slice, Int32::MAX)
      short_expanded = Native::Limits.new(max_expanded_bytes: expanded - 1)
      expect_raises(Native::LimitError, /expanded byte limit/) { Native::Reader.new(input, short_expanded).read }
      input.position.should eq(header.bytesize + 1)

      input = NativeOptimizationFragmentedIO.new(source.to_slice, Int32::MAX)
      exact = Native::Limits.new(max_block_bytes: source.bytesize.to_i64, max_expanded_bytes: expanded)
      Native::Reader.new(input, exact).read.not_nil!["s"].string_view(1).should eq("z".to_slice)
      input.position.should eq(source.bytesize)
    end

    it "copies a complete peek before skip and falls back on a short window or long length" do
      [["", "one", "t\0wo", "three"], ["one", "b" * 128, "three"], [] of String].each do |values|
        io = IO::Memory.new
        Native::Writer.new(io).write(Batch.new([Column.string("s", values)]))
        [1, 6, io.size].each do |window|
          io.rewind
          input = NativePeekInput.new(io, window)
          reader = Native::Reader.new(input)
          column = reader.read.not_nil!["s"]
          reader.read.should be_nil
          input.peeks.should eq(values.empty? ? 0 : 1)
          complete = window == io.size && !values.empty? && values.all? { |v| v.bytesize < 128 }
          input.skips.should eq(complete ? 1 : 0)
          values.each_with_index { |value, i| column.string_view(i).should eq(value.to_slice) }
        end
      end
    end

    it "preserves implicit strides, a late width change and exact prefix accounting" do
      [0, 4, 127, 128, 16_383].each do |width|
        count = width > 128 ? 9 : 9_001
        values = Array(String).new(count) { |i| (i.even? ? "a" : "b") * width }
        uniform = Column.string("s", values)
        # Use separate columns to exercise an entirely uniform lane and a
        # transition in the middle of its final segment.
        values[count - 2] = "different"
        original = Batch.new([uniform, Column.string("t", values)])
        wire = IO::Memory.new
        Native::Writer.new(wire).write(original)
        source = wire.to_s
        [Native::Reader.new(source), Native::Reader.new(IO::Memory.new(source)),
         Native::Reader.new(Native::ReceiveSlabs.new(IO::Memory.new(source)))].each do |reader|
          copy = reader.read.not_nil!
          reader.read.should be_nil
          copy["s"].@strings.as(Column::StringLane).@ends.should be_nil
          copy["t"].@strings.as(Column::StringLane).@ends.not_nil!.size.should eq(count)
          [count - 1, 0, count - 2, count // 2, 1, count - 3].each do |i|
            {"s", "t"}.each do |name|
              copy[name].string_view(i).should eq(original[name].string_view(i))
              copy[name].prefix_bytes(i + 1).should eq(original[name].prefix_bytes(i + 1))
            end
          end
          expect_raises(IndexError) { copy["s"].string_view(count) }
        end
      end
    end

    it "uses small segment-relative ends on TCP and widens exactly when needed" do
      # More than 65,535 slots, including a multi-byte prefix, empty values
      # and a late change of stride. Neither the row nor the stream offset
      # fits in a UInt16. Only the end within its own allocation needs to.
      small = Array(String).new(65_540) { |i| i < 4_000 ? "a" : (i.even? ? "" : "bb") }
      small[4_128] = "c" * 128
      small[4_129] = "d" * 65_535
      [small, small + ["e" * 65_536, "after", ""], ["a", "f" * 65_536, "last"]].each_with_index do |values, trial|
        wire = IO::Memory.new
        original = Batch.new([Column.string("s", values)])
        Native::Writer.new(wire).write(original)
        input = Native::ReceiveSlabs.new(NativeOptimizationFragmentedIO.new(wire.to_slice, 4093))
        copy = Native::Reader.new(input).read.not_nil!
        column = copy["s"]
        ends = column.@strings.as(Column::StringLane).@ends
        if trial == 0
          ends.is_a?(Slice(UInt16)).should be_true
        else
          ends.is_a?(Slice(Int32)).should be_true
        end
        values.size.times do |i|
          slot = values.size - i - 1
          column.string_view(slot).should eq(values[slot].to_slice)
        end
        encoded = IO::Memory.new
        Native::Writer.new(encoded).write(copy)
        encoded.to_slice.should eq(wire.to_slice)
      end
    end

    it "resumes buffered runs after a split, a width change and a wide dedicated payload" do
      values = Array(String).new(65_536) do |i|
        case i
        when 0...8_001 then "same"
        when 8_001     then ""
        when 8_002     then "x" * 127
        when 8_003     then "y" * 128
        when 32_767    then "z" * 65_536
        else                i.even? ? "even" : "odd\0\xff"
        end
      end
      output = IO::Memory.new
      writer = Native::Writer.new(output)
      writer.write(Batch.new([Column.string("s", values)]))
      writer.write(Batch.new([Column.string("s", ["next"])]))

      {257, Native::ReceiveSlabs::CAPACITY, Int32::MAX}.each do |fragment|
        source = NativeOptimizationFragmentedIO.new(output.to_slice, fragment)
        reader = Native::Reader.new(Native::ReceiveSlabs.new(source))
        column = reader.read.not_nil!["s"]
        reader.read.not_nil!["s"].string_view(0).should eq("next".to_slice)
        reader.read.should be_nil
        GC.collect
        i = 0
        column.each_string_view do |view|
          view.should eq(values[i].to_slice)
          view.read_only?.should be_true
          view.to_unsafe.should eq(column.string_view(i - values.size).to_unsafe)
          i += 1
        end
        i.should eq(values.size)
      end
    end

    it "commits only complete admitted TCP slots and leaves the next packet intact" do
      values = ["", "a", "x" * 127, "y" * 128, "", "b", "last"]
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([Column.string("s", values)]))
      source = wire.to_s + "\xff"
      budget = Native::AllocationBudget.new(1_000_000_i64)
      Native::Reader.new(wire.to_s, allocation_budget: budget).read
      charge = 1_000_000_i64 - budget.remaining_bytes
      bytes = wire.size.to_i64
      [1, 7, 137, Int32::MAX].each do |fragment|
        [{bytes, charge, charge}, {bytes - 1, charge, charge},
         {bytes, charge - 1, charge}, {bytes, charge, charge - 1}].each_with_index do |(limit, expanded, total), trial|
          input = Native::ReceiveSlabs.new(NativeOptimizationFragmentedIO.new(source.to_slice, fragment))
          limits = Native::Limits.new(max_block_bytes: limit, max_expanded_bytes: expanded)
          shared = Native::AllocationBudget.new(total)
          reader = Native::Reader.new(input, limits, allocation_budget: shared)
          if trial == 0
            column = reader.read.not_nil!["s"]
            values.each_with_index { |v, i| column.string_view(i).should eq(v.to_slice) }
            shared.remaining_bytes.should eq(0)
            input.read_byte.should eq(0xff_u8)
          else
            expect_raises(Native::LimitError) { reader.read }
            input.read_byte.should eq('l'.ord.to_u8)
            shared.remaining_bytes.should eq(total - charge + String::HEADER_SIZE + 1 + 4)
            reader.schema.should be_nil
            expect_raises(Native::FormatError, /failed earlier/) { reader.read }
          end
        end
      end
    end

    it "starts a scan segment at its payload when the length straddles two slabs" do
      # Eleven header bytes and a two-byte first length put the next
      # VarUInt's continuation byte at the start of the second slab.
      values = ["a" * 16_370, "b" * 128, "", "c" * 129, "end"]
      wire = IO::Memory.new
      writer = Native::Writer.new(wire)
      writer.write(Batch.new([Column.string("s", values)]))
      writer.write(Batch.new([Column.string("s", ["next"])]))
      wire.to_slice[Native::ReceiveSlabs::CAPACITY - 1, 2].should eq(Bytes[0x80, 0x01])
      wire.rewind
      reader = Native::Reader.new(Native::ReceiveSlabs.new(wire))
      column = reader.read.not_nil!["s"]
      reader.read.not_nil!["s"].string_view(0).should eq("next".to_slice)
      i = 0
      column.each_string_view do |view|
        view.should eq(values[i].to_slice)
        view.to_unsafe.should eq(column.string_view(i).to_unsafe)
        i += 1
      end
      i.should eq(values.size)
    end

    it "stops a uniform TCP run at the exact shared allowance, including empty slots and a width change" do
      {"", "a", "b" * 127}.each do |tag|
        # The final payload either continues a full run or changes its
        # width. The empty prefix run costs no expanded payload bytes.
        {tag.empty? ? "x" : tag, "last"}.each do |last|
          values = Array(String).new(65_536, tag)
          values[-1] = last
          wire = IO::Memory.new
          Native::Writer.new(wire).write(Batch.new([Column.string("s", values)]))
          exact = Native::AllocationBudget.new(32_000_000_i64)
          Native::Reader.new(wire.to_s, allocation_budget: exact).read
          charge = 32_000_000_i64 - exact.remaining_bytes
          wire.write_byte(0xff_u8)

          {charge, charge - 1}.each do |limit|
            shared = Native::AllocationBudget.new(limit)
            input = Native::ReceiveSlabs.new(IO::Memory.new(wire.to_slice))
            reader = Native::Reader.new(input, allocation_budget: shared)
            if limit == charge
              column = reader.read.not_nil!["s"]
              column.string_view(-2).should eq(tag.to_slice)
              column.string_view(-1).should eq(last.to_slice)
              column.@strings.as(Column::StringLane).@uniform.should eq(tag == last ? values.size : values.size - 1)
              shared.remaining_bytes.should eq(0)
              input.read_byte.should eq(0xff_u8)
            else
              expect_raises(Native::LimitError, /expanded byte/) { reader.read }
              shared.remaining_bytes.should eq(last.bytesize + String::HEADER_SIZE)
              input.read_byte.should eq(last.byte_at(0))
              reader.schema.should be_nil
            end
          end
        end
      end
    end

    it "validates malformed lengths and truncated payloads after a buffered TCP run" do
      first = "\x01\x04\x01s\x06String\x01a\x00\x02bc"
      {"\x80\x00" => /noncanonical/, "\xff\xff\xff\xff\x08" => /VarUInt/,
       "\x80" => /truncated/, "\x03xy" => /truncated/}.each do |tail, message|
        [1, 3, Int32::MAX].each do |fragment|
          io = NativeOptimizationFragmentedIO.new((first + tail).to_slice, fragment)
          reader = Native::Reader.new(Native::ReceiveSlabs.new(io))
          expect_raises(Native::FormatError, message) { reader.read }
          reader.schema.should be_nil
          expect_raises(Native::FormatError, /failed earlier/) { reader.read }
        end
      end
    end

    it "charges the short memory path like streaming IO and never skips the next block" do
      values = Array(String).new(4_097) { |i| i % 3 == 0 ? "" : "binary\0\xff" * (i % 10) }
      batch = Batch.new([Column.string("s", values)])
      wire = IO::Memory.new
      Native::Writer.new(wire).write(batch)
      source = wire.to_s
      probes = [IO::Memory.new(source), NativeOptimizationFragmentedIO.new(source.to_slice, 7), Native::ReceiveSlabs.new(IO::Memory.new(source))]
      charges = probes.map do |io|
        budget = Native::AllocationBudget.new(1_000_000_i64)
        reader = Native::Reader.new(io, allocation_budget: budget)
        copy = reader.read.not_nil!
        values.each_with_index { |value, i| copy["s"].string_view(i).should eq(value.to_slice) }
        1_000_000_i64 - budget.remaining_bytes
      end
      charges.uniq.size.should eq(1)
      exact = Native::Limits.new(max_block_bytes: source.bytesize.to_i64, max_expanded_bytes: charges.first)
      io = IO::Memory.new(source + source)
      reader = Native::Reader.new(io, exact)
      2.times do |i|
        reader.read.not_nil!["s"].string_view(47).should eq(values[47].to_slice)
        io.pos.should eq((i + 1) * source.bytesize)
      end
      reader.read.should be_nil
      [Native::Limits.new(max_block_bytes: source.bytesize.to_i64 - 1, max_expanded_bytes: charges.first),
       Native::Limits.new(max_block_bytes: source.bytesize.to_i64, max_expanded_bytes: charges.first - 1)].each do |limits|
        failed = Native::Reader.new(IO::Memory.new(source), limits)
        expect_raises(Native::LimitError) { failed.read }
        failed.schema.should be_nil
        expect_raises(Native::FormatError, /failed earlier/) { failed.read }
      end
    end

    it "keeps only escaped flattened views alive after the source and blocks are released" do
      [:string, :io, :fragmented, :slabs].each do |mode|
        key, value, hidden = native_optimization_escape(mode)
        GC.collect
        {key, value, hidden}.each do |view|
          view.read_only?.should be_true
          expect_raises(Exception, /read-only/) { view[0] = 0_u8 }
        end
        key.should eq(("key\0\xff" * 4_000).to_slice)
        value.should eq(("value\0\x80" * 9_000).to_slice)
        hidden.should eq("null\0\xfe".to_slice)
      end
    end

    it "retains large mixed lanes across fragmented reads, slab boundaries and later blocks" do
      first = native_optimization_batch(24_593)
      second = native_optimization_batch(17)
      wire_io = IO::Memory.new
      writer = Native::Writer.new(wire_io)
      writer.write(first)
      writer.write(second)
      wire = wire_io.to_s

      # The first string starts after the header and ends just before the
      # first 16 KiB receive boundary. The next 128-byte string crosses it.
      wire.byte_slice(16_375, 2).to_slice.should eq(Bytes[0x80, 0x01])

      [:string, :io, :fragmented, :slabs].each do |mode|
        decoded, later = native_optimization_read(wire, mode)
        GC.collect
        decoded.row_count.should eq(first.row_count)
        later.row_count.should eq(second.row_count)
        [first, second].zip([decoded, later]).each do |original, actual|
          original.row_count.times do |i|
            actual["s"].string_view(i).should eq(original["s"].string_view(i))
            actual["n"].string_view(i).should eq(original["n"].string_view(i))
            actual["n"].null_map_view.not_nil![i].should eq(original["n"].null_map_view.not_nil![i])
            actual["s"].string_view(i).read_only?.should be_true
          end
          (0...original.row_count).step(113) do |i|
            actual["a"][i].should eq(original["a"][i])
            actual["m"][i].should eq(original["m"][i])
            actual["u"][i].should eq(original["u"][i])
          end
        end
        output = IO::Memory.new
        copy_writer = Native::Writer.new(output)
        copy_writer.write(decoded)
        copy_writer.write(later)
        output.to_slice.should eq(wire.to_slice)
      end
    end
  end
end

class WideLZ4Error < Exception
end

module CrystalClick
  class CorruptPartError < Exception
  end

  class BoundsError < Exception
  end
end

require "json"
require "../src/crystal-click/internal/lz4"

def read_u32(bytes : Bytes, at : Int32) : Int32
  bytes[at].to_i32 | (bytes[at + 1].to_i32 << 8) |
    (bytes[at + 2].to_i32 << 16) | (bytes[at + 3].to_i32 << 24)
end

def decode_stream(path : String) : {Array(Bytes), Array(Int32)}
  bytes = File.read(path).to_slice
  payloads = [] of Bytes
  sizes = [] of Int32
  offset = 0
  while offset < bytes.size
    raise WideLZ4Error.new("truncated ClickHouse frame") if bytes.size - offset < 25
    raise WideLZ4Error.new("non-LZ4 ClickHouse frame") unless bytes[offset + 16] == 0x82_u8
    compressed_size = read_u32(bytes, offset + 17)
    output_size = read_u32(bytes, offset + 21)
    raise WideLZ4Error.new("invalid ClickHouse frame size") if compressed_size < 9 || output_size != 65536
    raise WideLZ4Error.new("frame extends past stream") if compressed_size > bytes.size - offset - 16
    payloads << bytes[offset + 25, compressed_size - 9]
    sizes << output_size
    offset += 16 + compressed_size
  end
  raise WideLZ4Error.new("no LZ4 frames") if payloads.empty?
  {payloads, sizes}
end

def check_bytes(outputs, sizes, expected)
  at = 0
  outputs.each_with_index do |output, i|
    unless output[0, sizes[i]] == expected[at, sizes[i]]
      raise WideLZ4Error.new("decoded bytes differ from RowBinary oracle")
    end
    at += sizes[i]
  end
  raise WideLZ4Error.new("oracle size differs") unless at == expected.size
end

def measure(payloads : Array(Bytes), sizes : Array(Int32), expected : Bytes, disjoint : Bool, iterations : Int32) : Hash(String, JSON::Any)
  padding = disjoint ? CrystalClick::LZ4::PADDING_SIZE : 0
  outputs = sizes.map { |size| Bytes.new(size + padding) }
  outputs.each_with_index do |output, i|
    if disjoint
      CrystalClick::LZ4.decode_into_disjoint_padded(payloads[i], output, sizes[i])
    else
      CrystalClick::LZ4.decode_into(payloads[i], output, sizes[i])
    end
  end
  check_bytes(outputs, sizes, expected)
  3.times do
    outputs.each_with_index do |output, i|
      if disjoint
        CrystalClick::LZ4.decode_into_disjoint_padded(payloads[i], output, sizes[i])
      else
        CrystalClick::LZ4.decode_into(payloads[i], output, sizes[i])
      end
    end
  end
  started = Time.instant
  iterations.times do
    outputs.each_with_index do |output, i|
      if disjoint
        CrystalClick::LZ4.decode_into_disjoint_padded(payloads[i], output, sizes[i])
      else
        CrystalClick::LZ4.decode_into(payloads[i], output, sizes[i])
      end
    end
  end
  elapsed = (Time.instant - started).total_nanoseconds.to_f64 / iterations
  check_bytes(outputs, sizes, expected)
  result = Hash(String, JSON::Any).new
  result["mode"] = JSON::Any.new(disjoint ? "crystal_disjoint_padded" : "crystal_exact")
  result["frames"] = JSON::Any.new(payloads.size)
  result["decoded_bytes"] = JSON::Any.new(expected.size)
  result["iterations"] = JSON::Any.new(iterations)
  result["ns_per_pass"] = JSON::Any.new(elapsed)
  result["bytes_per_second"] = JSON::Any.new(expected.size.to_f64 * 1_000_000_000.0 / elapsed)
  result["outputs_match_oracle"] = JSON::Any.new(true)
  result
end

if ARGV.size != 4
  raise WideLZ4Error.new("usage: wide_lz4_decode.cr STREAM.bin ORACLE_VALUES.raw ITERATIONS ROUND")
end
payloads, sizes = decode_stream(ARGV[0])
expected = File.read(ARGV[1]).to_slice
iterations = ARGV[2].to_i
round = ARGV[3].to_i
raise WideLZ4Error.new("iterations must be positive") unless iterations > 0
if round.odd?
  puts measure(payloads, sizes, expected, true, iterations).to_json
  puts measure(payloads, sizes, expected, false, iterations).to_json
else
  puts measure(payloads, sizes, expected, false, iterations).to_json
  puts measure(payloads, sizes, expected, true, iterations).to_json
end

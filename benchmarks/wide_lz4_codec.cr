require "crystal-click"
require "digest/sha256"

# Compare two builds using the same merged String data stream. Each file
# contains complete ClickHouse LZ4 frames. Run against trusted benchmark
# fixtures only. Validate checksums, the exact decoder and the encoder
# outside the clocks. The encoder clock includes frame construction.
module WideLZ4Codec
  alias Encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
  alias Block = CrystalClick::CompressedBlock
  alias LZ4 = CrystalClick::LZ4

  record Sample, payload : Bytes, raw : Bytes, destination : Bytes

  def self.check_frame(frame : Bytes) : Nil
    checksum = Bytes.new(Block::CHECKSUM_SIZE)
    Encoding.write_hash128_le(checksum, CrystalClick::CityHashV1.hash128(frame[Block::CHECKSUM_SIZE..]))
    raise "checksum mismatch" unless frame[0, Block::CHECKSUM_SIZE] == checksum
  end

  def self.run(path : String, label : String, samples : Int32, target_bytes : Int64) : Nil
    bytes = File.read(path).to_slice
    frames = [] of Sample
    offset = 0_i64
    while offset < bytes.size
      frame = Block.decode_frame(bytes, offset)
      source = bytes[offset.to_i, (frame.end_offset - offset).to_i]
      raise "expected LZ4" unless source[Block::CHECKSUM_SIZE] == Block::METHOD_LZ4
      check_frame(source)
      frames << Sample.new(source[Block::FRAME_HEADER_SIZE..], frame.output, Bytes.new(frame.output.size + LZ4::PADDING_SIZE))
      offset = frame.end_offset
    end
    raise "empty stream" if frames.empty?
    size = frames.sum(0_i64) { |f| f.raw.size }
    passes = (target_bytes - 1) // size + 1
    digest = Digest::SHA256.hexdigest(bytes)
    workspace = Encoding::LZ4Workspace.new
    encoded_size = frames.sum(0_i64) do |f|
      raise "warm-up mismatch" unless LZ4.decode_into_disjoint_padded(f.payload, f.destination, f.raw.size) == f.raw
      encoded = Encoding.encode_lz4_record_frame(f.raw, workspace)
      check_frame(encoded)
      decoded = Block.decode_frame(encoded, 0_i64)
      raise "round trip mismatch" unless decoded.end_offset == encoded.size && decoded.output == f.raw
      encoded.size
    end

    samples.times do |sample|
      started = Time.instant
      passes.times do
        frames.each { |f| LZ4.decode_into_disjoint_padded(f.payload, f.destination, f.raw.size) }
      end
      decode_ns = (Time.instant - started).total_nanoseconds / passes
      frames.each { |f| raise "decode mismatch" unless f.destination[0, f.raw.size] == f.raw }

      count = 0_i64
      started = Time.instant
      passes.times do
        frames.each { |f| count += Encoding.encode_lz4_record_frame(f.raw, workspace).size }
      end
      encode_ns = (Time.instant - started).total_nanoseconds / passes
      raise "encoded size changed" unless count == encoded_size * passes
      puts "#{label},#{File.basename(path, ".bin")},#{digest},#{sample},#{frames.size},#{size},#{bytes.size},#{encoded_size},#{passes},#{decode_ns},#{encode_ns}"
    end
    raise "input changed" unless digest == Digest::SHA256.hexdigest(bytes)
  end
end

abort "usage: codec LABEL SAMPLES TARGET_BYTES STREAM.bin [...]" unless ARGV.size >= 4
label, samples, target = ARGV[0], ARGV[1].to_i, ARGV[2].to_i64
abort "invalid sample count or byte target" unless samples > 0 && target > 0
puts "label,stream,sha256,sample,frames,raw_bytes,input_bytes,encoded_bytes,passes,decode_ns,encode_ns"
ARGV[3..].each { |path| WideLZ4Codec.run(path, label, samples, target) }

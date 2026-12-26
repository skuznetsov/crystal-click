module CrystalClick::Native
  # :nodoc:
  # Transfer cumulative UInt64 ends in bounded chunks. Read exactly the
  # offset region, even when the next column starts in the same IO buffer.
  module ArrayOffsets
    private ENDS_PER_CHUNK = 1024

    def self.read(io : IO, rows : Int32) : Array(UInt64)
      offsets = Array(UInt64).new(rows)
      previous = 0_u64
      each_chunk(rows) do |_, bytes|
        io.read_fully(bytes)
        (bytes.size // 8).times do |i|
          offset = IO::ByteFormat::LittleEndian.decode(UInt64, bytes[i * 8, 8])
          raise FormatError.new("decreasing Native array offsets") if offset < previous
          offsets << offset
          previous = offset
        end
      end
      offsets
    end

    def self.write(io : IO, offsets : Array(UInt64)) : Nil
      each_chunk(offsets.size) do |start, bytes|
        (bytes.size // 8).times do |i|
          IO::ByteFormat::LittleEndian.encode(offsets[start + i], bytes[i * 8, 8])
        end
        io.write(bytes)
      end
    end

    private def self.each_chunk(rows : Int32, & : Int32, Bytes ->) : Nil
      return if rows == 0
      buffer = Bytes.new(Math.min(rows, ENDS_PER_CHUNK) * 8)
      start = 0
      while start < rows
        count = Math.min(rows - start, ENDS_PER_CHUNK)
        yield start, buffer[0, count * 8]
        start += count
      end
    end
  end
end

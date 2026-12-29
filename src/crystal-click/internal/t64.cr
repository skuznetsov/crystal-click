module CrystalClick
  # ClickHouse T64, byte variant, UInt64. Every matrix holds 64 values.
  # Complete bytes are column-major. Only the last partial byte is stored
  # as individual bit planes. The prefix common to min and max is implicit.
  module T64
    COOKIE = 4_u8
    HEADER =   17

    # A nested T64 block has its own nine-byte header, without a checksum.
    def self.check_nested_size!(encoded : Int64, raw : Int64, limit : Int64) : Nil
      raise CorruptPartError.new("invalid T64 UInt64 size") unless 0 < raw <= Int32::MAX && raw % 8 == 0
      stride = ((raw + 511) // 512) * 8
      planes = encoded - HEADER - CompressedBlock::HEADER_SIZE
      unless encoded <= limit && encoded <= Int32::MAX && 0 <= planes <= stride * 64 && planes % stride == 0
        raise CorruptPartError.new("invalid nested T64 size")
      end
    end

    @[AlwaysInline]
    private def self.read_word(src : Bytes, offset : Int32) : UInt64
      IO::ByteFormat::LittleEndian.decode(UInt64, src[offset, 8])
    end

    # Swap the two three-bit coordinates of an 8x8 bit matrix. Applying
    # the same swaps to the result restores the original eight bytes.
    @[AlwaysInline]
    private def self.transpose(x : UInt64) : UInt64
      t = (x ^ (x >> 7)) & 0x00aa_00aa_00aa_00aa_u64
      x ^= t ^ (t << 7)
      t = (x ^ (x >> 14)) & 0x0000_cccc_0000_cccc_u64
      x ^= t ^ (t << 14)
      t = (x ^ (x >> 28)) & 0x0000_0000_f0f0_f0f0_u64
      x ^ t ^ (t << 28)
    end

    def self.encode(raw : Bytes) : Bytes
      encode_block(raw, false)
    end

    # The LZ4 trial consumes the T64 header and matrices together. Keep
    # one allocation even when the writer ultimately selects bare T64.
    def self.encode_nested(raw : Bytes) : Bytes
      encode_block(raw, true)
    end

    private def self.encode_block(raw : Bytes, nested : Bool) : Bytes
      raise ArgumentError.new("invalid T64 UInt64 input") unless 0 < raw.size <= 4 * 1024 * 1024 && raw.size % 8 == 0
      lo = UInt64::MAX
      hi = 0_u64
      i = 0
      while i < raw.size
        v = read_word(raw, i)
        lo = v if v < lo
        hi = v if v > hi
        i += 8
      end
      bits = 64 - (lo ^ hi).leading_zeros_count.to_i
      count = raw.size // 8
      prefix = nested ? CompressedBlock::HEADER_SIZE : 0
      block = Bytes.new(prefix + HEADER + ((count + 63) // 64) * bits * 8)
      if nested
        block[0] = CompressedBlock::METHOD_T64
        IO::ByteFormat::LittleEndian.encode(block.size.to_u32, block[1, 4])
        IO::ByteFormat::LittleEndian.encode(raw.size.to_u32, block[5, 4])
      end
      output = block[prefix..]
      output[0] = COOKIE
      IO::ByteFormat::LittleEndian.encode(lo, output[1, 8])
      IO::ByteFormat::LittleEndian.encode(hi, output[9, 8])
      return block if bits == 0

      full = bits // 8
      extra = bits & 7
      first = 0
      base = HEADER
      while first < count
        rows = {count - first, 64}.min
        byte = 0
        while byte < full
          source = first * 8 + byte
          dest = base + byte * 64
          row = 0
          while row < rows
            output[dest + row] = raw[source + row * 8]
            row += 1
          end
          byte += 1
        end
        if extra > 0
          group = 0
          while group < rows
            x = 0_u64
            j = 0
            while j < 8 && group + j < rows
              x |= raw[(first + group + j) * 8 + full].to_u64 << (j * 8)
              j += 1
            end
            x = transpose(x)
            pos = base + full * 64 + group // 8
            extra.times do |plane|
              output[pos + plane * 8] = (x >> (plane * 8)).to_u8!
            end
            group += 8
          end
        end
        base += bits * 8
        first += 64
      end
      block
    end

    def self.decode(input : Bytes, size : Int32, workspace : CompressedBlock::DecodeWorkspace, limit : Int64 = CompressedBlock::DEFAULT_MAX_FRAME) : Bytes
      raise CorruptPartError.new("invalid T64 UInt64 size") unless 0 < size <= limit && size % 8 == 0
      raise CorruptPartError.new("truncated T64 header") if input.size < HEADER
      raise UnsupportedFormatError.new("expected UInt64 byte T64") unless input[0] == COOKIE
      lo = read_word(input, 1)
      hi = read_word(input, 9)
      raise CorruptPartError.new("reversed T64 extrema") if hi < lo
      bits = 64 - (lo ^ hi).leading_zeros_count.to_i
      count = size // 8
      unless input.size == HEADER + ((count + 63_i64) // 64) * bits * 8
        raise CorruptPartError.new("T64 matrix size mismatch")
      end
      dest = workspace.buffer_for(size)[0, size]
      raise BoundsError.new("T64 input overlaps output") if LZ4.overlapping_buffers?(input, dest)
      if bits == 0
        count.times { |i| IO::ByteFormat::LittleEndian.encode(lo, dest[i * 8, 8]) }
        return dest
      end

      common = bits == 64 ? 0_u64 : (lo >> bits) << bits
      full = bits // 8
      extra = bits & 7
      first = 0
      base = HEADER
      actual_lo = UInt64::MAX
      actual_hi = 0_u64
      while first < count
        rows = {count - first, 64}.min
        group = 0
        while group < 64
          x = 0_u64
          if extra > 0
            pos = base + full * 64 + group // 8
            x = input[pos].to_u64
            {% for plane in 1...7 %}
              x |= input[pos + {{plane * 8}}].to_u64 << {{plane * 8}} if extra > {{plane}}
            {% end %}
            x = transpose(x)
          end
          # Resolve the number of whole byte columns once per eight rows.
          # Each specialization uses fixed shifts for the transposed bits.
          # Incomplete groups still check every padding row below.
          if full <= 2 && group + 8 <= rows
            out_group = dest[(first + group) * 8, 64]
            {% for width in 0..2 %}
              if full == {{width}}
                {% if width >= 1 %}
                  a = read_word(input, base + group)
                {% end %}
                {% if width >= 2 %}
                  b = read_word(input, base + group + 64)
                {% end %}
                {% for j in 0...8 %}
                  v = common | (((x >> {{j * 8}}) & 255_u64) << {{width * 8}})
                  {% if width >= 1 %}
                    v |= (a >> {{j * 8}}) & 255_u64
                  {% end %}
                  {% if width >= 2 %}
                    v |= ((b >> {{j * 8}}) & 255_u64) << 8
                  {% end %}
                  actual_lo = v if v < actual_lo
                  actual_hi = v if v > actual_hi
                  IO::ByteFormat::LittleEndian.encode(v, out_group[{{j * 8}}, 8])
                {% end %}
              end
            {% end %}
            group += 8
            next
          end
          8.times do |j|
            row = group + j
            v = extra == 0 ? 0_u64 : ((x >> (j * 8)) & 0xff_u64) << (full * 8)
            v |= input[base + row].to_u64 if full >= 1
            v |= input[base + row + 64].to_u64 << 8 if full >= 2
            if full > 2
              byte = 2
              while byte < full
                v |= input[base + row + byte * 64].to_u64 << (byte * 8)
                byte += 1
              end
            end
            if row >= rows
              raise CorruptPartError.new("nonzero T64 padding") unless v == 0
              next
            end
            v |= common
            actual_lo = v if v < actual_lo
            actual_hi = v if v > actual_hi
            IO::ByteFormat::LittleEndian.encode(v, dest[(first + row) * 8, 8])
          end
          group += 8
        end
        first += 64
        base += bits * 8
      end
      raise CorruptPartError.new("T64 extrema mismatch") unless actual_lo == lo && actual_hi == hi
      dest
    end
  end
end

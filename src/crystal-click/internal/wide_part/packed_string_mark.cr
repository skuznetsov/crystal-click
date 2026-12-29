require "./string_view"

module CrystalClick
  class WidePart
    # :nodoc:
    # One decoder-owned payload and exclusive byte ends. The split String
    # format has no terminators, so adjacent ends may coincide.
    class PackedStringMark
      private def initialize(@payload : Bytes, @ends : Slice(Int32))
      end

      def size : Int32
        @ends.size
      end

      # The caller supplies a private, stable payload, never a mapped file
      # or a reusable decompression workspace. Check the complete length
      # stream before requesting it, including rows the caller may skip.
      def self.read(lengths : Bytes, max_bytes : Int, & : Int32 -> Bytes) : self
        raise CorruptPartError.new("truncated String length") unless lengths.size % 8 == 0
        total = 0_u64
        ends = Slice(Int32).new(lengths.size // 8) do |index|
          length = IO::ByteFormat::LittleEndian.decode(UInt64, lengths[index * 8, 8])
          raise CorruptPartError.new("String size exceeds selected data limit") if length > MAX_DATA_FILE_BYTES.to_u64 - total
          raise CorruptPartError.new("String read range exceeds materialization limit") if length > MAX_STRING_RANGE_BYTES.to_u64 - total
          total += length
          total.to_i32
        end
        raise CorruptPartError.new("selected String mark exceeds aggregate materialization limit") if total > max_bytes
        payload = yield total.to_i32
        unless payload.size.to_u64 == total && payload.size <= max_bytes
          raise CorruptPartError.new("String offsets do not consume selected raw bytes")
        end
        new(payload, ends)
      end

      def read_only_string(row : Int32) : ReadOnlyString
        raise BoundsError.new("String row outside mark") unless 0 <= row < size
        start = row == 0 ? 0 : @ends[row - 1]
        ReadOnlyString.new(@payload, start, @ends[row] - start)
      end

      def materialize(offset : Int32, count : Int32) : Array(String)
        if offset < 0 || count < 0 || offset > size || count > size - offset
          raise BoundsError.new("String callback window is outside its selected mark")
        end
        start = offset == 0 ? 0 : @ends[offset - 1]
        Array(String).new(count) do |i|
          finish = @ends[offset + i]
          value = String.new(@payload[start, finish - start])
          start = finish
          value
        end
      end

      # Batch copies share one publication. Never expose a partially built
      # array or point a String into the mark's buffer.
      class Window
        @values = Atomic(Array(String)?).new(nil)

        def initialize(@mark : PackedStringMark, @offset : Int32, @count : Int32)
          if @offset < 0 || @count < 0 || @offset > @mark.size || @count > @mark.size - @offset
            raise BoundsError.new("String callback window is outside its selected mark")
          end
        end

        def read_only_view : WideStringView
          WideStringView.new(@mark, @offset, @count)
        end

        def strings : Slice(String)
          values = @values.get
          unless values
            fresh = @mark.materialize(@offset, @count)
            values = @values.compare_and_set(nil, fresh)[0] || fresh
          end
          values.to_unsafe.to_slice(values.size)
        end
      end
    end
  end
end

require "./string_view"
require "./string_prefix"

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
        ends = Slice(Int32).new(lengths.size // 8)
        index = vector_prefix(lengths, ends)
        total = index == 0 ? 0_u64 : ends[index - 1].to_u64
        while index < ends.size
          length = IO::ByteFormat::LittleEndian.decode(UInt64, lengths[index * 8, 8])
          raise CorruptPartError.new("String size exceeds selected data limit") if length > MAX_DATA_FILE_BYTES.to_u64 - total
          raise CorruptPartError.new("String read range exceeds materialization limit") if length > MAX_STRING_RANGE_BYTES.to_u64 - total
          total += length
          ends[index] = total.to_i32
          index += 1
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

      # :nodoc:
      # Compare one complete decoded mark with the original writer input.
      # Carry the previous end forward. Even empty rows must match their
      # boundary, and neither operand needs padding or a trailing NUL.
      def matches_input?(values : Slice(String)) : Bool
        return false unless values.size == size
        start = 0
        values.each_with_index do |value, i|
          finish = @ends[i]
          return false unless start <= finish <= @payload.size && finish - start == value.bytesize
          unless value.empty?
            return false unless LibC.memcmp(@payload.to_unsafe + start, value.to_unsafe, value.bytesize) == 0
          end
          start = finish
        end
        start == @payload.size
      end

      # :nodoc:
      def same_string_window?(offset : Int32, other : self, other_offset : Int32, count : Int32) : Bool
        if count < 0 || offset < 0 || offset > size || count > size - offset ||
           other_offset < 0 || other_offset > other.size || count > other.size - other_offset
          raise BoundsError.new("String comparison window is outside its selected mark")
        end
        return true if count == 0
        left = @ends[offset, count]
        right = other.@ends[other_offset, count]
        start = offset == 0 ? 0 : @ends[offset - 1]
        other_start = other_offset == 0 ? 0 : other.@ends[other_offset - 1]
        length = left.last - start
        return false unless length == right.last - other_start
        return false unless same_ends?(left, right, start - other_start)
        ReadOnlyString.new(@payload, start, length) == ReadOnlyString.new(other.@payload, other_start, length)
      end

      # The difference of two validated cumulative ends fits in Int32.
      # OR-reducing the mismatches lets LLVM compare multiple boundaries
      # per vector. Even a zero-length row contributes an end. The loop
      # covers exactly two equal-sized slices, including any scalar tail.
      @[NoInline]
      private def same_ends?(left : Slice(Int32), right : Slice(Int32), delta : Int32) : Bool
        return false unless left.size == right.size
        mismatch = 0
        i = 0
        while i < left.size
          mismatch |= (left.unsafe_fetch(i) &- right.unsafe_fetch(i)) ^ delta
          i &+= 1
        end
        mismatch == 0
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

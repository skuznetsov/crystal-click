module CrystalClick
  class Column
    # :nodoc:
    # Decoder-owned string index. A segment starts at the first payload in
    # one allocation. The first length prefix can be in a different slab.
    # Later slots in that segment are either packed or separated by their
    # validated Native prefixes. Never join adjacent allocations by address.
    class StringLane
      include Indexable(Bytes)
      private record Segment, first : Int32, buffer : Bytes, start : Int32

      getter size : Int32
      property wire_bytes = 0_i64
      @segments = [] of Segment
      @width = 0
      @stride = 0_i64
      @uniform = 0
      @ends : Slice(UInt16) | Slice(Int32) | Nil

      def initialize(@size : Int32, @prefixed : Bool, @compact : Bool = false)
      end

      private def ensure_segment(index : Int32, buffer : Bytes, start : Int32, length : Int32) : Nil
        if index == 0
          @width = length
          @stride = length.to_i64
          if @prefixed
            value = length
            loop do
              @stride += 1
              break if value < 128
              value >>= 7
            end
          end
        end
        if index == 0 || @segments.last.buffer.to_unsafe != buffer.to_unsafe
          @segments << Segment.new(index, buffer, start)
        end
      end

      # Equal-width values have no per-slot index. Once the width varies,
      # record ends relative to their allocation, leaving the prefix implicit.
      @[AlwaysInline]
      def append(index : Int32, buffer : Bytes, start : Int32, length : Int32) : Nil
        ensure_segment(index, buffer, start, length)
        if index == @uniform && length == @width
          @uniform += 1
        else
          finish = start + length
          ends = @ends ||= if @compact && finish <= UInt16::MAX
                             Slice(UInt16).new(@size)
                           else
                             Slice(Int32).new(@size)
                           end
          if ends.is_a?(Slice(UInt16))
            if finish <= UInt16::MAX
              ends[index] = finish.to_u16
              return
            end
            # A large dedicated payload can exceed the receive slab.
            # Widen only the initialized suffix, once per lane.
            wide = Slice(Int32).new(@size)
            (@uniform...index).each { |i| wide[i] = ends[i].to_i }
            @ends = ends = wide
          end
          ends[index] = finish
        end
      end

      # Consume only complete one-byte-prefixed slots within the receive
      # window and both budgets. Leave the first other slot to the reader.
      def append_short_run(index : Int32, buffer : Bytes, start : Int32, stop : Int32, allowance : Int64)
        pos = start
        charged = 0_i64
        if index == @uniform && pos < stop
          width = index == 0 ? buffer[pos].to_i : @width
          if width < 128
            # Bound the whole run first, then verify every length byte.
            # Empty slots cost one wire byte and no expanded bytes.
            stride = width + 1
            cost = width == 0 ? 0 : stride + String::HEADER_SIZE
            slots = Math.min(@size - index, (stop - pos) // stride)
            slots = Math.min(slots, allowance // cost).to_i if cost > 0
            limit = pos + slots * stride
            while pos < limit && buffer[pos] == width
              pos += stride
            end
            if pos > start
              ensure_segment(index, buffer, start + 1, width)
              n = (pos - start) // stride
              index += n
              @uniform = index
              charged = n.to_i64 * cost
            end
          end
        end

        # A dedicated payload can widen the lane, but a receive window
        # admits only compact ends. Resolve the segment at its first slot.
        ends = @ends.as?(Slice(UInt16))
        while index < @size && pos < stop
          length = buffer[pos].to_i
          break if length >= 128 || length >= stop - pos
          if length > 0
            cost = length + String::HEADER_SIZE + 1
            break if charged + cost > allowance
            charged += cost
          end
          finish = pos + 1 + length
          if ends && pos != start
            ends[index] = finish.to_u16
          else
            append(index, buffer, pos + 1, length)
            ends = @ends.as?(Slice(UInt16))
          end
          pos = finish
          index += 1
        end
        {index, pos, charged}
      end

      def unsafe_fetch(index : Int) : Bytes
        segments = @segments
        segment = segments.first
        if segments.size > 1 && index >= segments.last.first
          segment = segments.last
        elsif segments.size > 2 && index >= segments[1].first
          # Find the last segment starting at or before the slot. No mutable
          # cursor is shared between independent consumers of a column.
          after = segments.bsearch_index { |s| s.first > index }.not_nil!
          segment = segments[after - 1]
        end
        bytes_at(segment, index)
      end

      # Visit each segment once. The same allocation can recur after a
      # dedicated value, so the next segment's slot bounds this run.
      def each(& : Bytes ->) : Nil
        segments = @segments
        segments.each_with_index do |segment, n|
          stop = segments[n + 1]?.try(&.first) || @size
          unless @prefixed
            (segment.first...stop).each { |i| yield bytes_at(segment, i) }
            next
          end

          # Only the first prefix can live in another allocation. Inside
          # the segment the already validated wire lengths are contiguous.
          bytes = segment.buffer
          pos = segment.start
          i = segment.first
          length = i < @uniform ? @width : @ends.not_nil![i].to_i - pos
          loop do
            yield bytes[pos, length]
            i += 1
            break if i == stop
            pos += length
            length = bytes[pos].to_i
            pos += 1
            if length >= 128
              while bytes[pos] >= 128
                pos += 1
              end
              pos += 1
              length = i < @uniform ? @width : @ends.not_nil![i].to_i - pos
            end
          end
        end
      end

      @[AlwaysInline]
      private def bytes_at(segment : Segment, index : Int) : Bytes
        first = segment.first
        bytes = segment.buffer
        if index < @uniform
          offset = segment.start + (index - first) * @stride
          return bytes[offset, @width]
        end
        ends = @ends.not_nil!
        if index == first
          offset = segment.start
        else
          # The first variable slot can follow an implicit fixed-width end.
          offset = if index == @uniform
                     (segment.start + (index - first - 1) * @stride + @width).to_i
                   else
                     ends[index - 1].to_i
                   end
          if @prefixed
            while bytes[offset] >= 128
              offset += 1
            end
            offset += 1
          end
        end
        bytes[offset, ends[index].to_i - offset]
      end
    end
  end
end

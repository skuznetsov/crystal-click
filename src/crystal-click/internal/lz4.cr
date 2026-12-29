module CrystalClick
  module LZ4
    PADDING_SIZE       =  7
    private FAST_INPUT_MARGIN  = 18
    private FAST_OUTPUT_MARGIN = 32

    private struct ExactOutput
    end

    private struct PaddedOutput
    end

    private struct DisjointPaddedOutput
    end

    def self.decode(input : Bytes, expected_size : Int) : Bytes
      raise CorruptPartError.new("negative LZ4 output size") if expected_size < 0
      output = Bytes.new(expected_size)
      decode_into(input, output, expected_size)
    end

    def self.decode_into(input : Bytes, output : Bytes, expected_size : Int) : Bytes
      raise CorruptPartError.new("negative LZ4 output size") if expected_size < 0
      raise CorruptPartError.new("LZ4 destination is too small") if output.size < expected_size
      raise BoundsError.new("LZ4 destination must be writable") if output.read_only?
      decode_into_impl(ExactOutput, input, output, expected_size)
    end

    # The output must not alias input. The supplied output slice needs seven
    # writable padding bytes beyond the logical result; those bytes may change.
    def self.decode_into_padded(input : Bytes, output : Bytes, expected_size : Int) : Bytes
      raise CorruptPartError.new("negative LZ4 output size") if expected_size < 0
      if output.size < expected_size || output.size - expected_size < PADDING_SIZE
        raise CorruptPartError.new("LZ4 padded destination is too small")
      end
      raise BoundsError.new("LZ4 destination must be writable") if output.read_only?
      decode_into_impl(PaddedOutput, input, output, expected_size)
    end

    # Internal transport path. Input and output must be disjoint. The caller
    # supplies seven writable padding bytes. Bytes after the logical result
    # may change, and malformed input can leave speculative output writes.
    # :nodoc:
    def self.decode_into_disjoint_padded(input : Bytes, output : Bytes, expected_size : Int) : Bytes
      raise CorruptPartError.new("negative LZ4 output size") if expected_size < 0
      if output.size < expected_size || output.size - expected_size < PADDING_SIZE
        raise CorruptPartError.new("LZ4 padded destination is too small")
      end
      raise BoundsError.new("LZ4 destination must be writable") if output.read_only?
      raise BoundsError.new("LZ4 input and destination must be disjoint") if overlapping_buffers?(input, output)
      decode_into_impl(DisjointPaddedOutput, input, output, expected_size)
    end

    # :nodoc:
    @[AlwaysInline]
    def self.overlapping_buffers?(input : Bytes, output : Bytes) : Bool
      return false if input.empty? || output.empty?
      source = input.to_unsafe.address
      target = output.to_unsafe.address
      # Subtract the lower address to avoid overflowing an end pointer.
      source <= target ? target - source < input.size.to_u : source - target < output.size.to_u
    end

    private def self.decode_into_impl(mode : T.class, input : Bytes, output : Bytes, expected_size : Int) : Bytes forall T
      {% unless T == PaddedOutput || T == DisjointPaddedOutput %}
        output = output[0, expected_size]
      {% end %}
      input_index = 0
      output_index = 0

      {% if flag?(:read_rows_profile) %}
        ReadRowsProfile.current_worker?.try &.add_lz4_call
        lz4_started = Time.instant
      {% end %}

      {% if flag?(:nested_columnar_profile) %}
        prof_started = Time.instant
        {% if T == DisjointPaddedOutput %}
          if prof = NestedColumnarProfile.current?
            prof.disjoint_padded_calls += 1
          end
        {% end %}
      {% end %}

      # The original padded API keeps the stock loop, including its
      # partial-write behavior on malformed input. Short pairs need at
      # most 1 + 14 + 2 input bytes and 14 + 18 logical output bytes.
      {% if T == ExactOutput || T == DisjointPaddedOutput %}
        input_pointer = input.to_unsafe
      {% end %}
      {% if T == ExactOutput %}
        fast_input_end = input.size &- FAST_INPUT_MARGIN
        fast_output_enabled = expected_size >= FAST_OUTPUT_MARGIN
        fast_output_end = expected_size
        fast_output_end = expected_size &- FAST_OUTPUT_MARGIN if fast_output_enabled
      {% end %}
      {% if T == DisjointPaddedOutput %}
        output_pointer = output.to_unsafe
        # Cursor limits are formed only when both margins fit in the slices.
        fast_enabled = input.size >= FAST_INPUT_MARGIN && expected_size >= FAST_OUTPUT_MARGIN
        input_limit = input_pointer
        output_limit = output_pointer
        if fast_enabled
          input_limit = input_pointer + (input.size - FAST_INPUT_MARGIN)
          output_limit = output_pointer + (expected_size.to_i32 - FAST_OUTPUT_MARGIN)
        end
      {% end %}
      while input_index < input.size
        {% if T == DisjointPaddedOutput %}
          if fast_enabled
            input_cursor = input_pointer + input_index
            output_cursor = output_pointer + output_index
            while input_cursor <= input_limit && output_cursor <= output_limit
              token = input_cursor.value
              literal_length = token >> 4
              match_nibble = token & 0x0f
              # The 16-byte literal load stays within the input slice.
              # The checked Int32 output limit and fast margin bound the cursor
              # difference to 0..expected_size throughout this loop.
              if token == 0x1b
                # One literal followed by a 15-byte match. Both fit the
                # existing margins. The literal itself counts as history
                # for distance one, and short distances can overlap.
                distance = (input_cursor + 2).value.to_i | ((input_cursor + 3).value.to_i << 8)
                # Two identical token/offset pairs consume eight input and
                # 32 output bytes, within the fast margins. At distance 16
                # both matches repeat the same 15 history bytes. At 32 or
                # more the entire source precedes this pair. Copy complete
                # records, then replace their independent literal bytes.
                history = (output_cursor - output_pointer).to_i32!
                if (distance == 16 || distance >= 32) && distance <= history &&
                   input_cursor[4] == token && input_cursor[6] == input_cursor[2] && input_cursor[7] == input_cursor[3]
                  source = output_cursor - distance
                  if distance == 16
                    source.copy_to(output_cursor, 16)
                    source.copy_to(output_cursor + 16, 16)
                  else
                    source.copy_to(output_cursor, 32)
                  end
                  output_cursor[0] = input_cursor[1]
                  output_cursor[16] = input_cursor[5]
                  input_cursor += 8
                  output_cursor += 32
                  next
                end
                output_cursor.value = (input_cursor + 1).value
                produced = history &+ 1
                raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > produced
                copy_match_disjoint(output, produced, distance, 15)
                input_cursor += 4
                output_cursor += 16
              elsif (token.to_i | (input_cursor[3].to_i << 8)) == 0x0404
                # Two zero-literal, eight-byte matches consume six input
                # bytes and 16 output bytes. Load the two tokens together
                # regardless of the first value to avoid a branch on the
                # match length. The second may use the first as history.
                first = input_cursor[1].to_i | (input_cursor[2].to_i << 8)
                second = input_cursor[4].to_i | (input_cursor[5].to_i << 8)
                history = (output_cursor - output_pointer).to_i32!
                if first == 0 || first > history || second == 0 || second > (history &+ 8)
                  raise CorruptPartError.new("invalid LZ4 match distance")
                end
                copy_match_disjoint(output, history, first, 8)
                copy_match_disjoint(output, history &+ 8, second, 8)
                input_cursor += 6
                output_cursor += 16
              elsif literal_length < 15
                # A short literal run and its distance end at offset 3..17.
                # Even a single extension byte fits the 18-byte input margin.
                # Validate against logical history, never speculative stores.
                next_input = input_cursor + 3 + literal_length
                distance = next_input[-2].to_i | (next_input[-1].to_i << 8)
                produced = (output_cursor - output_pointer).to_i32! &+ literal_length.to_i32
                raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > produced
                match_length = match_nibble.to_i32 &+ 4
                if match_nibble == 15
                  extension = next_input.value.to_i32
                  match_length = 19 + extension
                  # Leave continued or oversized lengths to the checked
                  # loop with both cursors still at the original sequence.
                  break if extension == 255 || match_length > expected_size.to_i32 - produced
                  next_input += 1
                end
                (input_cursor + 1).copy_to(output_cursor, 16)
                input_cursor = next_input
                output_cursor += literal_length.to_i32
                if distance >= 16
                  if match_nibble == 15
                    copy_match_wide(output, produced, distance, match_length)
                  else
                    # At distance >= 16 the first load is initialized and
                    # disjoint. The optional two bytes can use that store.
                    # Even 14 literals plus 18 bytes fit the output margin.
                    source = output_cursor - distance
                    source.copy_to(output_cursor, 16)
                    (source + 16).copy_to(output_cursor + 16, 2) if match_nibble > 12
                  end
                elsif distance == 1
                  output_cursor.fill(match_length, (output_cursor - 1).value)
                else
                  copy_match_disjoint(output, produced, distance, match_length)
                end
                output_cursor += match_length
              else
                # One extension byte covers runs of 15..269 literals. Stay
                # here only if both cursors are still within their limits
                # after the run. The distance, a match extension and the
                # rounded copies then fit the same margins as a short run.
                # Leave longer runs and the final one to the checked loop.
                extension = input_cursor[1]
                literals = 15 + extension.to_i32
                break if extension == 255 || literals > (input_limit - input_cursor) - 2 || literals > output_limit - output_cursor
                literal_source = input_cursor + 2
                next_input = literal_source + literals + 2
                distance = next_input[-2].to_i | (next_input[-1].to_i << 8)
                produced = (output_cursor - output_pointer).to_i32! &+ literals
                raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > produced
                match_length = match_nibble.to_i32 &+ 4
                if match_nibble == 15
                  extension = next_input.value.to_i32
                  match_length = 19 + extension
                  break if extension == 255 || match_length > expected_size.to_i32 - produced
                  next_input += 1
                end
                literal_source.copy_to(output_cursor, 32)
                copied = 32
                while copied < literals
                  (literal_source + copied).copy_to(output_cursor + copied, 16)
                  copied += 16
                end
                if distance >= 16
                  copy_match_wide(output, produced, distance, match_length)
                else
                  copy_match_disjoint(output, produced, distance, match_length)
                end
                input_cursor = next_input
                output_cursor += literals + match_length
              end
            end
            input_index = (input_cursor - input_pointer).to_i32
            output_index = (output_cursor - output_pointer).to_i32
            break if input_index == input.size
          end
        {% end %}
        {% if T == ExactOutput %}
          if input_index <= fast_input_end && fast_output_enabled && output_index <= fast_output_end
            token = input_pointer[input_index]
            literal_length = token >> 4
            match_nibble = token & 0x0f
            if token == 0x22_u8
              # Keep the stock operation order for potentially aliased input:
              # the literal copy may overwrite the distance field.
              copy_literals(input, input_index &+ 1, output, output_index, 2)
              distance_offset = input_index &+ 3
              distance = input_pointer[distance_offset].to_i | (input_pointer[distance_offset &+ 1].to_i << 8)
              input_index = distance_offset &+ 2
              output_index = output_index &+ 2
              raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > output_index

              if distance >= 6
                output_pointer = output.to_unsafe
                match_source = output_pointer + output_index - distance
                match_destination = output_pointer + output_index
                match_source.copy_to(match_destination, 4)
                (match_source + 4).copy_to(match_destination + 4, 2)
              else
                copy_match_exact(output, output_index, distance, 6)
              end
              output_index = output_index &+ 6
              next
            elsif token == 0_u8
              # No literals precede this four-byte match.
              distance_offset = input_index &+ 1
              distance = input_pointer[distance_offset].to_i | (input_pointer[distance_offset &+ 1].to_i << 8)
              input_index = distance_offset &+ 2
              raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > output_index
              copy_match_four(output, output_index, distance)
              output_index = output_index &+ 4
              next
            elsif literal_length < 15 && match_nibble < 15
              # Keep the stock copy primitive and operation order: copy literals
              # before reading a possibly aliased distance field.
              copy_literals(input, input_index &+ 1, output, output_index, literal_length)
              distance_offset = input_index &+ literal_length &+ 1
              distance = input_pointer[distance_offset].to_i | (input_pointer[distance_offset &+ 1].to_i << 8)
              input_index = distance_offset &+ 2
              output_index = output_index &+ literal_length
              raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > output_index

              match_length = match_nibble.to_i32 &+ 4
              copy_match_exact(output, output_index, distance, match_length)
              output_index = output_index &+ match_length
              next
            end
          end
        {% end %}

        token = input.unsafe_fetch(input_index)
        input_index += 1

        literal_length, input_index = length(input, input_index, token >> 4)
        ensure_input(input_index, literal_length, input.size)
        ensure_output(output_index, literal_length, expected_size)
        {% if T == PaddedOutput || T == DisjointPaddedOutput %}
          copy_literals_padded(input, input_index, output, output_index, literal_length)
        {% else %}
          copy_literals(input, input_index, output, output_index, literal_length)
        {% end %}
        input_index += literal_length
        output_index += literal_length

        break if input_index == input.size

        ensure_input(input_index, 2, input.size)
        distance = input.unsafe_fetch(input_index).to_i | (input.unsafe_fetch(input_index + 1).to_i << 8)
        input_index += 2
        raise CorruptPartError.new("invalid LZ4 match distance") if distance == 0 || distance > output_index

        match_length, input_index = length(input, input_index, token & 0x0f)
        match_length += 4
        ensure_output(output_index, match_length, expected_size)
        {% if T == DisjointPaddedOutput %}
          # For long matches, grow the initialized prefix geometrically
          # instead of chaining thousands of dependent word copies.
          if match_length >= 1024
            copy_match_exact(output, output_index, distance, match_length)
          elsif match_length >= 19 && distance >= 16
            copy_match_wide(output, output_index, distance, match_length)
          else
            copy_match_disjoint(output, output_index, distance, match_length)
          end
        {% elsif T == PaddedOutput %}
          copy_match_padded(output, output_index, distance, match_length)
        {% else %}
          copy_match_exact(output, output_index, distance, match_length)
        {% end %}
        output_index += match_length
      end
      {% if flag?(:read_rows_profile) %}
        lz4_finished = Time.instant
        ReadRowsProfile.current_worker?.try &.add_lz4(ReadRowsProfile.elapsed_ns_between(lz4_started, lz4_finished))
      {% end %}

      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.lz4_ns += NestedColumnarProfile.elapsed(prof_started)
          prof.lz4_calls += 1
          prof.lz4_bytes += expected_size.to_i64
        end
      {% end %}
      raise CorruptPartError.new("LZ4 output size mismatch") unless output_index == expected_size
      {% if T == PaddedOutput || T == DisjointPaddedOutput %}
        output[0, expected_size]
      {% else %}
        output
      {% end %}
    end

    @[AlwaysInline]
    private def self.copy_literals(input : Bytes, input_index : Int32, output : Bytes, output_index : Int32, length : Int32) : Nil
      return if length == 0

      source = input.to_unsafe + input_index
      destination = output.to_unsafe + output_index
      case length
      when 1
        source.copy_to(destination, 1)
      when 2
        source.copy_to(destination, 2)
      when 3
        source.copy_to(destination, 2)
        (source + 2).copy_to(destination + 2, 1)
      when 4
        source.copy_to(destination, 4)
      else
        source.copy_to(destination, length)
      end
      nil
    end

    @[AlwaysInline]
    private def self.copy_literals_padded(input : Bytes, input_index : Int32, output : Bytes, output_index : Int32, length : Int32) : Nil
      return if length == 0

      if length < 8 && input.size - input_index >= 8
        # The full load stays inside the compressed byte range. Bytes beyond
        # this literal run are speculative and will be replaced by later output.
        (input.to_unsafe + input_index).copy_to(output.to_unsafe + output_index, 8)
      else
        copy_literals(input, input_index, output, output_index, length)
      end
      nil
    end

    @[AlwaysInline]
    private def self.copy_match_four(output : Bytes, output_index : Int32, distance : Int32) : Nil
      if distance >= 4
        destination = output.to_unsafe + output_index
        (destination - distance).copy_to(destination, 4)
      else
        destination = output.to_unsafe + output_index
        source = destination - distance
        # Forward assignments allow each byte to read bytes written earlier.
        destination[0] = source[0]
        destination[1] = source[1]
        destination[2] = source[2]
        destination[3] = source[3]
      end
      nil
    end

    @[AlwaysInline]
    private def self.copy_match_disjoint(output : Bytes, output_index : Int32, distance : Int32, match_length : Int32) : Nil
      if distance >= 8
        destination = output.to_unsafe + output_index
        source = destination - distance
        remaining = match_length
        while remaining > 8
          source.copy_to(destination, 8)
          source += 8
          destination += 8
          remaining -= 8
        end
        # Each eight-byte source is initialized and disjoint. The final
        # store may use at most seven bytes of the caller's padding.
        source.copy_to(destination, 8)
      else
        copy_match_exact(output, output_index, distance, match_length)
      end
      nil
    end

    @[AlwaysInline]
    private def self.copy_match_wide(output : Bytes, output_index : Int32, distance : Int32, match_length : Int32) : Nil
      destination = output.to_unsafe + output_index
      source = destination - distance
      remaining = match_length
      # Each 16-byte source is initialized and disjoint from the store.
      # A final store can use at most seven bytes of destination padding.
      while remaining > 8
        source.copy_to(destination, 16)
        source += 16
        destination += 16
        remaining -= 16
      end
      source.copy_to(destination, 8) if remaining > 0
      nil
    end

    @[AlwaysInline]
    private def self.copy_match_padded(output : Bytes, output_index : Int32, distance : Int32, match_length : Int32) : Nil
      if distance >= 8 && match_length <= 8
        output_pointer = output.to_unsafe
        match_source = output_pointer + output_index - distance
        match_destination = output_pointer + output_index
        # The eight-byte source is initialized and disjoint when distance >= 8.
        # Short matches can overstore only into the caller's seven-byte pad.
        match_source.copy_to(match_destination, 8)
      else
        copy_match_exact(output, output_index, distance, match_length)
      end
      nil
    end

    @[AlwaysInline]
    private def self.copy_match_exact(output : Bytes, output_index : Int32, distance : Int32, match_length : Int32) : Nil
      output_pointer = output.to_unsafe
      match_start = output_index - distance
      match_source = output_pointer + match_start
      match_destination = output_pointer + output_index

      if distance >= match_length
        if match_length == 4
          match_source.copy_to(match_destination, 4)
        elsif match_length == 8
          match_source.copy_to(match_destination, 8)
        elsif match_length <= 7
          # Both four-byte copies stay within this non-overlapping match.
          match_source.copy_to(match_destination, 4)
          tail_offset = match_length - 4
          (match_source + tail_offset).copy_to(match_destination + tail_offset, 4)
        else
          match_source.copy_to(match_destination, match_length)
        end
      else
        if distance == 1 && match_length == 8
          # The previous byte is the complete repeating pattern for this match.
          match_destination.fill(8, match_source.value)
        else
          # Seed one period, then grow from the initialized prefix. Each copy is disjoint.
          match_source.copy_to(match_destination, distance)
          copied_length = distance
          while copied_length < match_length
            remaining_length = match_length - copied_length
            copy_length = copied_length < remaining_length ? copied_length : remaining_length
            match_destination.copy_to(match_destination + copied_length, copy_length)
            copied_length += copy_length
          end
        end
      end
      nil
    end

    @[AlwaysInline]
    private def self.length(input : Bytes, index : Int, nibble : UInt8) : {Int32, Int32}
      value = nibble.to_i
      return {value, index} unless value == 15

      total = 15
      current = index
      loop do
        ensure_input(current, 1, input.size)
        extension = input.unsafe_fetch(current).to_i
        current += 1
        total += extension
        break unless extension == 255
      end
      {total, current}
    end

    private def self.ensure_input(index : Int, length : Int, size : Int)
      raise CorruptPartError.new("truncated LZ4 input") if index < 0 || length < 0 || index > size - length
    end

    private def self.ensure_output(index : Int, length : Int, size : Int)
      raise CorruptPartError.new("LZ4 output exceeds declared size") if index < 0 || length < 0 || index > size - length
    end
  end
end

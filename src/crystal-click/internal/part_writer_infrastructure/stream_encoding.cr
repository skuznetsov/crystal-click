module CrystalClick
  module PartWriterInfrastructure
    # LZ4 and little-endian helpers shared by complete-part writers.
    # The literal path stays byte-for-byte aligned with the legacy Wide helper.
    class StreamEncoding
      private LZ4_MIN_RAW_BYTES = 4 * 1024
      # Only 22 bits are needed for positions in a 4 MiB raw block.
      private LZ4_MAX_RAW_BYTES = 1 << 22
      private LZ4_OFFSET_MASK   = LZ4_MAX_RAW_BYTES - 1
      private LZ4_MIN_MATCH     =      8
      private LZ4_LAST_LITERALS =      5
      private LZ4_MFLIMIT       =     12
      private LZ4_MAX_DISTANCE  = 65_535
      private LZ4_HASH_BITS     =     14
      # Larger blocks benefit from the tag filter on dense probes.
      private LZ4_COMPACT_LIMIT = 32 * 1024
      private LZ4_SIZE_MASK     = (1 << (LZ4_HASH_BITS - 1)) - 1
      private LZ4_SAMPLE_COUNT  = 4 * 1024
      private LZ4_SAMPLE_STEP   = 16

      # A single writer may borrow the returned frame until its next encode.
      # Never share the workspace between writers or retain a borrowed frame.
      class LZ4Workspace
        @storage = Bytes.empty
        @positions : Array(Int32)?

        def frame(raw : Bytes, size : Int32) : Bytes
          @storage = Bytes.new(size) if @storage.size < size
          frame = @storage[0, size]
          raise ArgumentError.new("LZ4 input overlaps frame scratch") if LZ4.overlapping_buffers?(raw, frame)
          frame
        end

        def check_source!(raw : Bytes) : Nil
          raise ArgumentError.new("LZ4 input overlaps frame scratch") if LZ4.overlapping_buffers?(raw, @storage)
          if table = @positions
            storage = table.to_unsafe.to_slice(table.size).to_unsafe_bytes
            raise ArgumentError.new("LZ4 input overlaps position scratch") if LZ4.overlapping_buffers?(raw, storage)
          end
        end

        private def position_storage(raw : Bytes, words : Int32) : Array(Int32)
          # Both widths use the same allocation. Reject borrowed input
          # before replacing, clearing or narrowing any part of it.
          if table = @positions
            storage = table.to_unsafe.to_slice(table.size).to_unsafe_bytes
            raise ArgumentError.new("LZ4 input overlaps position scratch") if LZ4.overlapping_buffers?(raw, storage)
            return table if table.size == words || table.size == (1 << LZ4_HASH_BITS)
          end
          @positions = Array(Int32).new(words, -1)
        end

        def reset_positions(raw : Bytes = Bytes.empty) : Array(Int32)
          position_storage(raw, 1 << LZ4_HASH_BITS).fill(-1)
        end

        def reset_compact_positions(raw : Bytes) : Slice(UInt16)
          raise ArgumentError.new("oversized compact LZ4 block") if raw.size > LZ4_COMPACT_LIMIT
          storage = position_storage(raw, 1 << (LZ4_HASH_BITS - 1))
          # Each aligned Int32 covers two UInt16 slots. A wider table
          # left by a previous block can lend its first half.
          storage.to_unsafe.as(UInt16*).to_slice(1 << LZ4_HASH_BITS).fill(UInt16::MAX)
        end
      end

      def self.encode_lz4_frame(raw : Bytes, workspace : LZ4Workspace? = nil) : Bytes
        raise ArgumentError.new("empty LZ4 blocks are unsupported") if raw.empty?
        literal_size = literal_payload_size(raw.size)
        compressed_size = CompressedBlock::HEADER_SIZE + literal_size
        if compressed_size > WidePart::MAX_FRAME_COMPRESSED_BYTES
          raise ArgumentError.new("compressed frame exceeds reader limit")
        end
        size = CompressedBlock::FRAME_HEADER_SIZE + literal_size
        frame = workspace ? workspace.frame(raw, size) : Bytes.new(size)
        write_literal_frame(raw, frame)
      end

      # The numeric path retains the long-match sample for high-entropy
      # data and sequential words. A String may have repeated short words
      # without any equal eight-byte sequences.
      def self.encode_lz4_match_frame(raw : Bytes, workspace : LZ4Workspace? = nil) : Bytes
        encode_matches(raw, workspace, sizes: false, short_words: false)
      end

      def self.encode_lz4_size_frame(raw : Bytes, workspace : LZ4Workspace) : Bytes
        raise ArgumentError.new("unaligned String size stream") unless raw.size % 8 == 0
        encode_matches(raw, workspace, sizes: true, short_words: false)
      end

      # T64 applies to the two UInt64 lanes of the String pair only.
      # The nested blocks have nine-byte headers and no CityHash prefix.
      # Keep T64 alone if LZ4 cannot recover its additional framing.
      def self.encode_wide_words(raw : Bytes, workspace : LZ4Workspace, *, keys : Bool) : Bytes
        raise ArgumentError.new("unaligned UInt64 stream") unless raw.size % 8 == 0
        workspace.check_source!(raw)
        if 512 <= raw.size <= LZ4_MAX_RAW_BYTES
          nested = T64.encode_nested(raw)
          packed = nested[CompressedBlock::HEADER_SIZE..]
          compressed = encode_matches(nested, workspace, sizes: false, short_words: true, planes: true)
          block = compressed[CompressedBlock::CHECKSUM_SIZE..]
          chain = 3 + block.size < packed.size
          payload_size = chain ? 3 + block.size : packed.size
          if payload_size < literal_payload_size(raw.size)
            frame = Bytes.new(CompressedBlock::FRAME_HEADER_SIZE + payload_size)
            payload = frame[CompressedBlock::FRAME_HEADER_SIZE..]
            if chain
              payload[0] = 2_u8
              payload[1] = CompressedBlock::METHOD_T64
              payload[2] = CompressedBlock::METHOD_LZ4
              block.copy_to(payload[3..])
              method = CompressedBlock::METHOD_MULTIPLE
            else
              packed.copy_to(payload)
              method = CompressedBlock::METHOD_T64
            end
            return finish_frame(frame, payload_size, raw.size, method)
          end
        end
        keys ? encode_lz4_key_frame(raw, workspace) : encode_lz4_size_frame(raw, workspace)
      end

      # All matches are proved against the input. A weak match cannot
      # increase the output beyond the literal frame.
      private def self.encode_matches(raw : Bytes, workspace : LZ4Workspace?, sizes : Bool, short_words : Bool, planes : Bool = false) : Bytes
        raise ArgumentError.new("empty LZ4 blocks are unsupported") if raw.empty?
        if raw.size < (planes ? 128 : LZ4_MIN_RAW_BYTES) || raw.size > LZ4_MAX_RAW_BYTES
          return encode_lz4_frame(raw, workspace)
        end

        if short_words && raw.size <= LZ4_COMPACT_LIMIT && workspace
          table = workspace.reset_compact_positions(raw)
          return encode_with_table(raw, workspace, table, sizes, short_words, planes)
        end
        positions = workspace ? workspace.reset_positions(raw) : Array(Int32).new(1 << LZ4_HASH_BITS, -1)
        encode_with_table(raw, workspace, positions.to_unsafe.to_slice(positions.size), sizes, short_words, planes)
      end

      private def self.encode_with_table(raw, workspace, table : Slice(T), sizes, short_words, planes) : Bytes forall T
        unless sizes || planes
          return encode_lz4_frame(raw, workspace) unless sampled_match_stream?(raw, table, short_words)
          table.fill(T.new!(-1))
        end

        literal_size = literal_payload_size(raw.size)
        size = CompressedBlock::FRAME_HEADER_SIZE + literal_size
        frame = workspace ? workspace.frame(raw, size) : Bytes.new(size)
        cursor = CompressedBlock::FRAME_HEADER_SIZE
        match_limit = raw.size - LZ4_LAST_LITERALS
        final_match_limit = {LZ4_MFLIMIT, LZ4_MIN_MATCH + LZ4_LAST_LITERALS}.max
        match_start_limit = raw.size - final_match_limit
        anchor = 0
        position = 0

        # The raw block is at most 4 MiB. Probe and match indices stay
        # within it, and the output cursor advances only after a capacity
        # check against the literal frame. These sums fit in Int32.
        while position <= match_start_limit
          if short_words
            position, reference = find_short_match(raw, table, position, match_start_limit)
            break if reference < 0
          elsif sizes
            # The two halves of the same bounded table index single
            # lengths and consecutive pairs. Prefer a proven pair over
            # the most recent isolated length. Keep all probes aligned.
            hash = hash8(raw, position) & LZ4_SIZE_MASK
            reference = table[hash].to_i
            table[hash] = T.new(position)
            if position + 16 <= match_limit
              pair_hash = (hash ^ (hash8(raw, position + 8) >> 1)) + LZ4_SIZE_MASK + 1
              pair = table[pair_hash].to_i
              table[pair_hash] = T.new(position)
              if pair >= 0 && position - pair <= LZ4_MAX_DISTANCE &&
                 same8?(raw, pair, position) && same8?(raw, pair + 8, position + 8)
                reference = pair
              end
            end
          else
            hash = hash8(raw, position)
            reference = table[hash].to_i
            table[hash] = T.new(position)
          end

          if short_words || (reference >= 0 && position &- reference <= LZ4_MAX_DISTANCE && same8?(raw, reference, position))
            match_length = extend_match(raw, reference, position, match_limit, short_words ? 5 : LZ4_MIN_MATCH)
            match_length &= ~7 if sizes
            # Probes can land inside a match. Extend only across
            # equal bytes in the pending literals. The distance and end of
            # the proven match stay fixed, including for overlapping copies.
            while position > anchor && reference > 0 && raw[position - 1] == raw[reference - 1]
              reference &-= 1
              position &-= 1
              match_length &+= 1
            end
            literals = position &- anchor
            # A token, at most 14 literals, a two-byte distance and at
            # most one match extension fit in 18 bytes. Both the source
            # and the destination also cover the 16-byte literal copy.
            # With less space the exact path decides whether it fits.
            if literals < 15 && match_length < 274 && frame.size - cursor >= 18 && raw.size - anchor >= 16
              destination = frame.to_unsafe + cursor
              code = {match_length - 4, 15}.min
              destination.value = ((literals << 4) | code).to_u8
              (raw.to_unsafe + anchor).copy_to(destination + 1, 16)
              distance = position &- reference
              destination[1 + literals] = (distance & 0xff).to_u8
              destination[2 + literals] = (distance >> 8).to_u8
              cursor &+= literals &+ 3
              if match_length >= 19
                destination[3 + literals] = (match_length - 19).to_u8
                cursor += 1
              end
            else
              required = sequence_size(literals, match_length - 4)
              return write_literal_frame(raw, frame) if required > frame.size - cursor
              cursor = write_match_sequence(frame, cursor, raw, anchor, position, reference, match_length)
            end
            anchor = position &+ match_length
            position = anchor
            # The last two bytes of the match can prefix the next word.
            if short_words && position <= match_start_limit
              hash, tag = tagged_hash5(raw, position &- 2)
              # The compact seed fits in UInt16. Only the high tag bits drop.
              table[hash] = T.new!((position &- 2) | tag)
            end
            next
          end

          # Length streams advance one UInt64.
          # Numeric misses still probe residues 0..4 modulo eight, which
          # intersect every shift of themselves, including odd distances.
          position += if sizes
                        8
                      elsif (position & 7) < 4
                        1
                      else
                        4
                      end
        end

        final_literals = raw.size - anchor
        required = final_literal_size(final_literals)
        return write_literal_frame(raw, frame) if required > frame.size - cursor

        cursor = write_final_literals(frame, cursor, raw, anchor, final_literals)
        payload_size = cursor - CompressedBlock::FRAME_HEADER_SIZE
        return write_literal_frame(raw, frame) if payload_size >= literal_size
        finish_lz4_frame(frame, payload_size, raw.size)
      end

      # Probe regular binary records. A sample only picks a candidate distance.
      # Every emitted match must be proved again from the actual input bytes.
      def self.encode_lz4_record_frame(raw : Bytes, workspace : LZ4Workspace) : Bytes
        if LZ4_MIN_RAW_BYTES <= raw.size <= LZ4_MAX_RAW_BYTES
          # A changing word can be in either half of a 16-byte record.
          # The largest probe ends at byte 264, inside the 4 KiB minimum.
          distance = 16
          while distance <= 128
            {0, 8}.each do |shift|
              if sampled_records?(raw, distance, shift)
                if frame = pack_records(raw, workspace, distance, shift)
                  return frame
                end
                return encode_lz4_match_frame(raw, workspace)
              end
            end
            distance += 16
          end
        end
        encode_matches(raw, workspace, sizes: false, short_words: true)
      end

      # Consecutive UInt64 keys often share the high four to seven bytes.
      # Each sequence repeats only those bytes at distance eight. Keep the
      # existing literal scan path on positive fixed-stride key ranges.
      def self.encode_lz4_key_frame(raw : Bytes, workspace : LZ4Workspace) : Bytes
        raise ArgumentError.new("unaligned key stream") unless raw.size % 8 == 0
        unless LZ4_MIN_RAW_BYTES <= raw.size <= LZ4_MAX_RAW_BYTES
          return encode_lz4_frame(raw, workspace)
        end
        first = word_at(raw, 0)
        stride = word_at(raw, 8) &- first
        if stride != 0
          offset = 16
          while offset < raw.size && word_at(raw, offset) &- word_at(raw, offset - 8) == stride
            offset += 8
          end
          return encode_lz4_frame(raw, workspace) if offset == raw.size
        end

        literal_size = literal_payload_size(raw.size)
        frame = workspace.frame(raw, CompressedBlock::FRAME_HEADER_SIZE + literal_size)
        cursor = CompressedBlock::FRAME_HEADER_SIZE
        anchor = 0
        position = 8
        # A final whole word stays literal. A match consumes at least
        # four bytes and starts at least twelve bytes before the end.
        while position <= raw.size - 16
          diff = word_at(raw, position) ^ word_at(raw, position - 8)
          if diff <= UInt32::MAX
            if anchor == position && 0 < diff <= 255
              return write_literal_frame(raw, frame) if frame.size - cursor < 4
              token = 0x0008_0013 | (raw[position].to_i << 8)
              IO::ByteFormat::LittleEndian.encode(token, frame[cursor, 4])
              cursor += 4
            else
              shared = diff.leading_zeros_count.to_i // 8
              start = position + 8 - shared
              required = sequence_size(start - anchor, shared - 4)
              return write_literal_frame(raw, frame) if required > frame.size - cursor
              cursor = write_match_sequence(frame, cursor, raw, anchor, start, start - 8, shared)
            end
            anchor = position + 8
          end
          position += 8
        end
        remaining = raw.size - anchor
        return write_literal_frame(raw, frame) if final_literal_size(remaining) >= frame.size - cursor
        cursor = write_final_literals(frame, cursor, raw, anchor, remaining)
        finish_lz4_frame(frame, cursor - CompressedBlock::FRAME_HEADER_SIZE, raw.size)
      end

      # Check the range before forming a pointer. Copy bytes into an
      # aligned local word. The input may start at any byte offset.
      @[AlwaysInline]
      private def self.word_at(raw : Bytes, offset : Int32) : UInt64
        raise IndexError.new("LZ4 word probe is out of bounds") if offset < 0 || offset > raw.size - 8
        value = 0_u64
        (raw.to_unsafe + offset).copy_to(pointerof(value).as(UInt8*), 8)
        {% if IO::ByteFormat::SystemEndian == IO::ByteFormat::LittleEndian %}
          value
        {% else %}
          value.byte_swap
        {% end %}
      end

      private def self.sampled_records?(raw : Bytes, distance : Int32, shift : Int32) : Bool
        position = distance + shift
        8.times do
          diff = word_at(raw, position) ^ word_at(raw, position - distance)
          return false if diff == 0 || diff > 0xffff
          return false unless same8?(raw, position + 8, position + 8 - distance)
          position += 16
        end
        true
      end

      # At a distance of at least one record, the unchanged high bytes
      # and the second word form one standard, non-overlapping LZ4 match.
      private def self.pack_records(raw : Bytes, workspace : LZ4Workspace, distance : Int32, shift : Int32) : Bytes?
        literal_size = literal_payload_size(raw.size)
        frame = workspace.frame(raw, CompressedBlock::FRAME_HEADER_SIZE + literal_size)
        cursor = CompressedBlock::FRAME_HEADER_SIZE
        anchor = 0
        position = distance + shift
        # Each match consumes 16 bytes with at most four changed bytes.
        # Even the first sequence (prefix <= 136, one extension byte)
        # fits in the consumed space. Leave 16..31 literal bytes so an
        # incomplete trailing record cannot spoil an otherwise good run.
        limit = raw.size - 32
        while position <= limit
          current = word_at(raw, position)
          previous = word_at(raw, position - distance)
          # A counter reset may reveal a long repeated cycle beyond the
          # sample. Let the general encoder try longer matches instead.
          return nil unless current > previous
          diff = current ^ previous
          return nil if diff > UInt32::MAX
          return nil unless same8?(raw, position + 8, position + 8 - distance)
          if anchor == position && diff <= 255
            # One literal and the two offset bytes, with no length extension.
            token = 0x1b | (raw[position].to_i << 8) | (distance << 16)
            IO::ByteFormat::LittleEndian.encode(token, frame[cursor, 4])
            cursor += 4
          else
            start = position + 8 - diff.leading_zeros_count // 8
            cursor = write_match_sequence(frame, cursor, raw, anchor, start, start - distance, position + 16 - start)
          end
          position += 16
          anchor = position
        end
        cursor = write_final_literals(frame, cursor, raw, anchor, raw.size - anchor)
        finish_lz4_frame(frame, cursor - CompressedBlock::FRAME_HEADER_SIZE, raw.size)
      end

      private def self.sampled_match_stream?(raw : Bytes, positions : Slice(T), short_words : Bool) : Bool forall T
        last = raw.size - LZ4_LAST_LITERALS - LZ4_MIN_MATCH
        step = {LZ4_SAMPLE_STEP, (raw.size // LZ4_SAMPLE_COUNT + 3) // 4 * 4}.max
        position = 0
        while position <= last
          return true if sampled_match?(raw, position, positions, short_words)
          return true if position + 4 <= last && sampled_match?(raw, position + 4, positions, short_words)
          position += step
        end
        false
      end

      private def self.sampled_match?(raw : Bytes, position : Int32, positions : Slice(T), short_words : Bool) : Bool forall T
        hash = short_words ? hash5(raw, position) : hash8(raw, position)
        reference = positions[hash].to_i
        positions[hash] = T.new(position)
        0 <= reference < position && position - reference <= LZ4_MAX_DISTANCE &&
          (short_words ? same5?(raw, reference, position) : same8?(raw, reference, position))
      end

      # Four adjacent five-byte prefixes fit in one checked word. Commit
      # probes in order, so collisions see previous lanes and a match
      # leaves no speculative updates in the skipped input.
      @[AlwaysInline]
      private def self.find_short_match(raw, table, position, limit) : {Int32, Int32}
        while position <= limit &- 3
          word = word_at(raw, position)
          {% for lane in 0...4 %}
            prefix = (word >> {{lane * 8}}) << 24
            reference = probe_short(raw, table, position &+ {{lane}}, prefix)
            return {position &+ {{lane}}, reference} if reference >= 0
          {% end %}
          position &+= 4
        end
        while position <= limit
          reference = probe_short(raw, table, position, word_at(raw, position) << 24)
          return {position, reference} if reference >= 0
          position &+= 1
        end
        {position, -1}
      end

      @[AlwaysInline]
      private def self.probe_short(raw, table : Slice(T), position, prefix) : Int32 forall T
        mixed = prefix &* 11_400_714_785_074_694_791_u64
        bucket = (mixed >> (64 - LZ4_HASH_BITS)).to_i
        entry = table[bucket]
        reference = 0
        {% if T == UInt16 %}
          # The final legal probe precedes 65535. No occupied slot
          # can equal the sentinel or be more than 65535 bytes old.
          table[bucket] = position.to_u16
          reference = entry.to_i
          return -1 if reference >= position
        {% else %}
          tag = (mixed >> (32 - LZ4_HASH_BITS)).to_i! & ~LZ4_OFFSET_MASK
          current = position | tag
          table[bucket] = current
          # The tag steps by 2^22, larger than any in-block gap. Widen
          # first so the empty UInt32::MAX never wraps to a short gap.
          gap = current.to_u32!.to_u64 &- entry.to_u32!.to_u64
          return -1 if gap &- 1_u64 >= LZ4_MAX_DISTANCE
          reference = entry & LZ4_OFFSET_MASK
        {% end %}
        (word_at(raw, reference) << 24) == prefix ? reference : -1
      end

      # Keep the same bucket and use the next ten hash bits to reject
      # misses without another load from the input. A tag match is only
      # a candidate. Distance and all five source bytes are still checked.
      @[AlwaysInline]
      private def self.tagged_hash5(raw : Bytes, position : Int32) : {Int32, Int32}
        mixed = (word_at(raw, position) << 24) &* 11_400_714_785_074_694_791_u64
        bucket = (mixed >> (64 - LZ4_HASH_BITS)).to_i
        tag = (mixed >> (32 - LZ4_HASH_BITS)).to_i! & ~LZ4_OFFSET_MASK
        {bucket, tag}
      end

      @[AlwaysInline]
      private def self.hash5(raw : Bytes, position : Int32) : Int32
        tagged_hash5(raw, position)[0]
      end

      @[AlwaysInline]
      private def self.same5?(raw : Bytes, left : Int32, right : Int32) : Bool
        ((word_at(raw, left) ^ word_at(raw, right)) << 24) == 0
      end

      @[AlwaysInline]
      private def self.hash8(raw : Bytes, position : Int32) : Int32
        value = word_at(raw, position)
        ((value &* 11_400_714_785_074_694_791_u64) >> (64 - LZ4_HASH_BITS)).to_i
      end

      @[AlwaysInline]
      private def self.same8?(raw : Bytes, left : Int32, right : Int32) : Bool
        word_at(raw, left) == word_at(raw, right)
      end

      # The caller proved a five- or eight-byte prefix. Stay on word probes
      # for the first four additional words. Most matches end before a
      # 256-byte slice comparison would pay off. The limit excludes the
      # required final literals, even when reference and position overlap.
      @[AlwaysInline]
      private def self.extend_match(raw : Bytes, reference : Int32, position : Int32, limit : Int32, length : Int32) : Int32
        available = limit - position
        while length <= available - 8
          diff = word_at(raw, reference + length) ^ word_at(raw, position + length)
          return length + (diff.trailing_zeros_count.to_i >> 3) unless diff == 0
          length += 8
          if length >= 5 + 4 * 8
            return extend_long_match(raw, reference, position, available, length)
          end
        end
        while length < available && raw[reference + length] == raw[position + length]
          length += 1
        end
        length
      end

      # Keep the bulk comparison out of the short-match loop. After the
      # first unequal chunk, locate the mismatch in that chunk or the tail.
      @[NoInline]
      private def self.extend_long_match(raw : Bytes, reference : Int32, position : Int32, available : Int32, length : Int32) : Int32
        while length <= available - 256 && raw[reference + length, 256] == raw[position + length, 256]
          length += 256
        end
        while length <= available - 8
          diff = word_at(raw, reference + length) ^ word_at(raw, position + length)
          return length + (diff.trailing_zeros_count.to_i >> 3) unless diff == 0
          length += 8
        end
        while length < available && raw[reference + length] == raw[position + length]
          length += 1
        end
        length
      end

      private def self.sequence_size(literal_length : Int32, match_code : Int32) : Int32
        1 + literal_length + extension_size(literal_length) + 2 + extension_size(match_code)
      end

      private def self.final_literal_size(literal_length : Int32) : Int32
        1 + literal_length + extension_size(literal_length)
      end

      private def self.extension_size(length : Int32) : Int32
        return 0 if length < 15
        ((length - 15) // 255) + 1
      end

      private def self.write_match_sequence(
        frame : Bytes,
        cursor : Int32,
        raw : Bytes,
        anchor : Int32,
        position : Int32,
        reference : Int32,
        match_length : Int32,
      ) : Int32
        literal_length = position - anchor
        match_code = match_length - 4
        frame[cursor] = (({literal_length, 15}.min << 4) | {match_code, 15}.min).to_u8
        cursor += 1
        cursor = write_length_extension(frame, cursor, literal_length - 15) if literal_length >= 15
        if literal_length > 0
          raw[anchor, literal_length].copy_to(frame[cursor, literal_length])
          cursor += literal_length
        end
        distance = position - reference
        frame[cursor] = (distance & 0xff).to_u8
        frame[cursor + 1] = (distance >> 8).to_u8
        cursor += 2
        cursor = write_length_extension(frame, cursor, match_code - 15) if match_code >= 15
        cursor
      end

      private def self.write_final_literals(
        frame : Bytes,
        cursor : Int32,
        raw : Bytes,
        anchor : Int32,
        literal_length : Int32,
      ) : Int32
        frame[cursor] = ({literal_length, 15}.min << 4).to_u8
        cursor += 1
        cursor = write_length_extension(frame, cursor, literal_length - 15) if literal_length >= 15
        if literal_length > 0
          raw[anchor, literal_length].copy_to(frame[cursor, literal_length])
          cursor += literal_length
        end
        cursor
      end

      private def self.write_length_extension(frame : Bytes, cursor : Int32, extension : Int32) : Int32
        remaining = extension
        while remaining >= 255
          frame[cursor] = 255_u8
          cursor += 1
          remaining -= 255
        end
        frame[cursor] = remaining.to_u8
        cursor + 1
      end

      private def self.literal_payload_size(raw_size : Int32) : Int32
        1 + extension_size(raw_size) + raw_size
      end

      private def self.write_literal_frame(raw : Bytes, frame : Bytes) : Bytes
        cursor = write_final_literals(frame, CompressedBlock::FRAME_HEADER_SIZE, raw, 0, raw.size)
        finish_lz4_frame(frame, cursor - CompressedBlock::FRAME_HEADER_SIZE, raw.size)
      end

      private def self.finish_lz4_frame(frame : Bytes, payload_size : Int32, raw_size : Int32) : Bytes
        finish_frame(frame, payload_size, raw_size, CompressedBlock::METHOD_LZ4)
      end

      private def self.finish_frame(frame : Bytes, payload_size : Int32, raw_size : Int32, method : UInt8) : Bytes
        compressed_size = CompressedBlock::HEADER_SIZE + payload_size
        raise ArgumentError.new("compressed frame exceeds reader limit") if compressed_size > WidePart::MAX_FRAME_COMPRESSED_BYTES

        header = CompressedBlock::CHECKSUM_SIZE
        frame[header] = method
        write_uint32_le(frame, header + 1, compressed_size.to_u32)
        write_uint32_le(frame, header + 5, raw_size.to_u32)
        checksum = CityHashV1.hash128(frame[header, compressed_size])
        write_hash128_le(frame, checksum)
        frame[0, CompressedBlock::FRAME_HEADER_SIZE + payload_size]
      end

      def self.write_hash128_le(io : IO, hash : {UInt64, UInt64}) : Nil
        write_uint64_le(io, hash[0])
        write_uint64_le(io, hash[1])
      end

      def self.write_hash128_le(bytes : Bytes, hash : {UInt64, UInt64}) : Nil
        write_uint64_le(bytes, 0, hash[0])
        write_uint64_le(bytes, 8, hash[1])
      end

      def self.write_uint64_le(io : IO, value : UInt64) : Nil
        8.times { |index| io.write_byte(((value >> (index * 8)) & 0xff_u64).to_u8) }
      end

      def self.write_var_uint(io : IO, value : UInt64) : Nil
        remaining = value
        while remaining >= 0x80_u64
          io.write_byte(((remaining & 0x7f_u64) | 0x80_u64).to_u8)
          remaining >>= 7
        end
        io.write_byte(remaining.to_u8)
      end

      def self.write_uint64_le(bytes : Bytes, offset : Int, value : UInt64) : Nil
        8.times { |index| bytes[offset + index] = ((value >> (index * 8)) & 0xff_u64).to_u8 }
      end

      def self.write_uint32_le(bytes : Bytes, offset : Int, value : UInt32) : Nil
        4.times { |index| bytes[offset + index] = ((value >> (index * 8)) & 0xff_u32).to_u8 }
      end

      def self.var_uint_size(value : UInt64) : Int64
        size = 1_i64
        remaining = value
        while remaining >= 0x80_u64
          remaining >>= 7
          size += 1_i64
        end
        size
      end
    end
  end
end

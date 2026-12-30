module CrystalClick
  module WidePartWriter
    private class LeafStreamWriter
      def self.write_uint64_stream(
        stage : String,
        column : String,
        values : Slice(UInt64),
        rows_per_mark : Int32,
        schedule : TupleLeafMarkSchedule? = nil,
        axis : TupleLeafMarkSchedule::Axis = TupleLeafMarkSchedule::Axis::Leaf,
        compress_marks : Bool = false,
        frame_bytes : Int = 4096,
        transport_budget : CompressedStreamBudget? = nil,
        encode_matches : Bool = false,
        pack_keys : Bool = false,
      ) : Array(ChecksumRecord)
        if current = schedule
          expected_count = if axis == TupleLeafMarkSchedule::Axis::Outer
                             current.row_count
                           else
                             current.leaf_count
                           end
          if expected_count != values.size
            raise ArgumentError.new("Tuple leaf stream differs from its mark schedule")
          end
        end
        base_name = StreamName.hash(column)
        data_name = "#{base_name}.bin"
        marks_name = "#{base_name}#{compress_marks ? ".cmrk2" : ".mrk2"}"
        data_path = File.join(stage, data_name)
        mark_path = File.join(stage, marks_name)
        data_hash = CityHashV1::FileHasher.new
        raw_hash = CityHashV1::FileHasher.new
        mark_bytes = IO::Memory.new
        data_size = 0_u64
        start_row = 0
        mark_index = 0

        # Keep the mark snapshot stable through the file write and both
        # hash updates. Only its populated prefix belongs to this frame.
        key_buffer = Bytes.empty
        key_workspace = StreamEncoding::LZ4Workspace.new if pack_keys
        File.open(data_path, "wb") do |data_file|
          while mark = TupleLeafMarkSchedule.scheduled_mark(
                  schedule, mark_index, start_row, values.size, rows_per_mark, axis
                )
            rows = mark.leaf_count
            byte_count = rows * 8
            key_buffer = Bytes.new(byte_count) if key_buffer.size < byte_count
            raw = key_buffer[0, byte_count]
            {% if IO::ByteFormat::SystemEndian == IO::ByteFormat::LittleEndian %}
              if encode_matches || pack_keys
                values[mark.leaf_start, rows].to_unsafe_bytes.copy_to(raw)
              else
                rows.times do |row|
                  StreamEncoding.write_uint64_le(raw, row * 8, values[mark.leaf_start + row])
                end
              end
            {% else %}
              rows.times do |row|
                StreamEncoding.write_uint64_le(raw, row * 8, values[mark.leaf_start + row])
              end
            {% end %}

            StreamEncoding.write_uint64_le(mark_bytes, data_size)
            StreamEncoding.write_uint64_le(mark_bytes, 0_u64)
            StreamEncoding.write_uint64_le(mark_bytes, mark.outer_rows.to_u64)

            unless rows == 0
              frame = if workspace = key_workspace
                        StreamEncoding.encode_wide_words(raw, workspace, keys: true)
                      elsif encode_matches
                        StreamEncoding.encode_lz4_match_frame(raw)
                      else
                        StreamEncoding.encode_lz4_frame(raw)
                      end
              raise ArgumentError.new("data stream exceeds reader limit") if data_size > MAX_DATA_FILE_BYTES.to_u64 - frame.size.to_u64
              data_file.write(frame)
              data_hash.update(frame)
              data_size += frame.size.to_u64
            end
            raw_hash.update(raw) unless raw.empty?
            start_row = mark.leaf_start + rows
            mark_index += 1
          end
        end

        StreamEncoding.write_uint64_le(mark_bytes, data_size)
        StreamEncoding.write_uint64_le(mark_bytes, 0_u64)
        StreamEncoding.write_uint64_le(mark_bytes, 0_u64)
        marks = mark_bytes.to_slice
        raise ArgumentError.new("mark stream exceeds reader limit") if marks.size.to_i64 > MAX_MARK_FILE_BYTES
        mark_hash = CityHashV1.file_hash(marks)
        physical_marks = if compress_marks
                           budget = transport_budget || raise ArgumentError.new("compressed marks require a shared write budget")
                           budget.ensure_direction(true)
                           encoded = CompressedMarkWriter.encode_all(marks, frame_bytes, budget)
                           if encoded.size.to_i64 > MAX_MARK_FILE_BYTES ||
                              encoded.size.to_i64 > budget.limits.max_mark_bytes
                             raise UnsupportedFormatError.new("compressed UInt64 key marks exceed their configured mark-size limit")
                           end
                           encoded
                         else
                           marks
                         end
        File.write(mark_path, physical_marks)

        mark_record = if compress_marks
                        ChecksumRecord.new(
                          marks_name,
                          physical_marks.size.to_u64,
                          CityHashV1.file_hash(physical_marks),
                          true,
                          marks.size.to_u64,
                          mark_hash,
                        )
                      else
                        ChecksumRecord.new(marks_name, marks.size.to_u64, mark_hash, false)
                      end

        [
          ChecksumRecord.new(data_name, data_size, data_hash.finish, true, values.size.to_u64 * 8_u64, raw_hash.finish),
          mark_record,
        ]
      end

      private def self.with_data_file(stage : String, name, lengths, &)
        File.open(File.join(stage, name), "wb") { |file| yield file }
      end

      {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        private def self.with_data_file(stage : PendingStage, name, lengths, &)
          file = PendingFile.new(stage, name, lengths)
          begin
            yield file
            file.open_file
          ensure
            file.close
          end
        end
      {% end %}

      # One per leased String worker, never shared with the key writer.
      # Grow geometrically only when a job needs the space. A large
      # mark borrows zeroed, job-local storage above the idle bound.
      class Scratch < StreamEncoding::LZ4Workspace
        private class Buffer
          @temporary = Bytes.empty
          @backing = Bytes.empty
          @used = 0

          def initialize(@limit : Int32)
          end

          private def release_temporary : Nil
            return if @temporary.empty?
            bytes = @temporary
            @temporary = Bytes.empty
            # Only whole Bytes.new allocations live here. Erase the source
            # before readback can reuse it, even under release optimization.
            Intrinsics.memset(bytes.to_unsafe.as(Void*), 0_u8, LibC::SizeT.new(bytes.size), true)
            GC.free(bytes.to_unsafe.as(Void*))
          end

          # A borrow is valid until the next borrow on this buffer or clear.
          # Only the worker borrows these bytes. It finishes the synchronous
          # write and both hash updates before growing either buffer. A job
          # always clears its scratch in ensure, including on cancellation.
          def borrow(size : Int32) : Bytes
            if size > @limit
              release_temporary
              return @temporary = Bytes.new(size)
            end
            if size > @backing.size
              clear
              capacity = 65536
              while capacity < size
                capacity *= 2
              end
              @backing = Bytes.new(Math.min(@limit, capacity))
            end
            @used = size if size > @used
            @backing[0, size]
          end

          def clear : Nil
            release_temporary
            @backing[0, @used].fill(0_u8)
            @used = 0
          end
        end

        # Keep at most 256 KiB of payload, plus literal expansion and
        # the frame header for its compressed counterpart.
        private LIMIT = 256 << 10
        @payload = Buffer.new(LIMIT)
        @frames = Buffer.new(LIMIT + LIMIT // 255 + 2 + CompressedBlock::FRAME_HEADER_SIZE)
        getter sizes = Bytes.new(8192 * sizeof(UInt64))

        def raw(size : Int32) : Bytes
          @payload.borrow(size)
        end

        # Avoid growing a large temporary to the literal bound when a
        # compressed mark fits in half the space. Reuse full capacity if
        # an earlier mark in this job has already paid for it.
        def compact_record_frame?(raw_size : Int32, full_size : Int32) : Bool
          raw_size >= 2 * LIMIT && @storage.size < full_size
        end

        def frame(raw : Bytes, size : Int32) : Bytes
          if @storage.size < size
            # Growth may scrub the old storage before the parent can check it.
            check_source!(raw)
            # Detach before growth can release the old frame or fail.
            @storage = Bytes.empty
            @storage = @frames.borrow(size)
          end
          super
        end

        def clear : Nil
          @storage = Bytes.empty
          @payload.clear
          @frames.clear
          @sizes.fill(0_u8)
          @positions.try &.fill(-1)
        end
      end

      def self.write_string_streams(
        stage,
        column : String,
        values : Slice(T),
        rows_per_mark : Int32,
        schedule : TupleLeafMarkSchedule? = nil,
        pack : Bool = false,
        scratch : Scratch? = nil,
      ) : Array(ChecksumRecord) forall T
        workspace = (scratch || StreamEncoding::LZ4Workspace.new) if pack
        # Own just the largest mark seen in this column. The encoder,
        # file writes and both hashers consume each slice synchronously.
        sizes_buffer = scratch.try(&.sizes) || Bytes.empty
        string_buffer = Bytes.empty
        if schedule && schedule.not_nil!.leaf_count != values.size
          raise ArgumentError.new("Tuple String stream differs from its mark schedule")
        end
        size_base = StreamName.hash("#{column}.size")
        value_base = StreamName.hash(column)
        size_data_name = "#{size_base}.bin"
        size_marks_name = "#{size_base}.mrk2"
        value_data_name = "#{value_base}.bin"
        value_marks_name = "#{value_base}.mrk2"
        size_data_hash = CityHashV1::FileHasher.new
        size_raw_hash = CityHashV1::FileHasher.new
        value_data_hash = CityHashV1::FileHasher.new
        value_raw_hash = CityHashV1::FileHasher.new
        size_mark_bytes = IO::Memory.new
        value_mark_bytes = IO::Memory.new
        size_data_size = 0_u64
        value_data_size = 0_u64
        total_raw_size = 0_u64
        start_row = 0
        mark_index = 0

        with_data_file(stage, size_data_name, true) do |size_data_file|
          with_data_file(stage, value_data_name, false) do |value_data_file|
            while mark = TupleLeafMarkSchedule.scheduled_mark(
                    schedule, mark_index, start_row, values.size, rows_per_mark
                  )
              rows = mark.leaf_count
              size_bytes = rows * sizeof(UInt64)
              sizes_buffer = Bytes.new(size_bytes) if sizes_buffer.size < size_bytes
              sizes_raw = sizes_buffer[0, size_bytes]
              string_raw_size = 0_i64
              rows.times do |row|
                value_size = typed_string_value(values[mark.leaf_start + row]).bytesize.to_i64
                if value_size > MAX_FRAME_RAW_BYTES.to_i64 - string_raw_size
                  raise ArgumentError.new("String payload granule exceeds decompressed frame limit")
                end
                string_raw_size += value_size
                IO::ByteFormat::LittleEndian.encode(value_size.to_u64, sizes_raw[row * 8, 8])
              end
              raise ArgumentError.new("String payload exceeds reader limit") if string_raw_size.to_u64 > MAX_DATA_FILE_BYTES.to_u64 - total_raw_size

              string_buffer = (scratch.try(&.raw(string_raw_size.to_i)) || Bytes.new(string_raw_size.to_i)) if string_buffer.size < string_raw_size
              string_raw = string_buffer[0, string_raw_size.to_i]
              string_offset = 0
              rows.times do |row|
                value = typed_string_value(values[mark.leaf_start + row])
                value_bytes = value.to_slice
                if value_bytes.size > 0
                  value_bytes.copy_to(string_raw[string_offset, value_bytes.size])
                  string_offset += value_bytes.size
                end
              end

              raise ArgumentError.new("String payload size changed during packing") unless string_offset == string_raw.size
              StreamEncoding.write_uint64_le(size_mark_bytes, size_data_size)
              StreamEncoding.write_uint64_le(size_mark_bytes, 0_u64)
              StreamEncoding.write_uint64_le(size_mark_bytes, mark.outer_rows.to_u64)
              StreamEncoding.write_uint64_le(value_mark_bytes, value_data_size)
              StreamEncoding.write_uint64_le(value_mark_bytes, 0_u64)
              StreamEncoding.write_uint64_le(value_mark_bytes, mark.outer_rows.to_u64)

              unless rows == 0
                size_frame = workspace ? StreamEncoding.encode_wide_words(sizes_raw, workspace, keys: false) : StreamEncoding.encode_lz4_frame(sizes_raw)
                raise ArgumentError.new("String size stream exceeds reader limit") if size_data_size > MAX_DATA_FILE_BYTES.to_u64 - size_frame.size.to_u64
                size_data_file.write(size_frame)
                size_data_hash.update(size_frame)
                size_raw_hash.update(sizes_raw)
                size_data_size += size_frame.size.to_u64
              end

              unless string_raw.empty?
                string_frame = workspace ? StreamEncoding.encode_lz4_record_frame(string_raw, workspace) : StreamEncoding.encode_lz4_frame(string_raw)
                raise ArgumentError.new("String data stream exceeds reader limit") if value_data_size > MAX_DATA_FILE_BYTES.to_u64 - string_frame.size.to_u64
                value_data_file.write(string_frame)
                value_data_hash.update(string_frame)
                value_data_size += string_frame.size.to_u64
              end
              value_raw_hash.update(string_raw)
              total_raw_size += string_raw.size.to_u64
              start_row = mark.leaf_start + rows
              mark_index += 1
            end
          end
        end

        StreamEncoding.write_uint64_le(size_mark_bytes, size_data_size)
        StreamEncoding.write_uint64_le(size_mark_bytes, 0_u64)
        StreamEncoding.write_uint64_le(size_mark_bytes, 0_u64)
        StreamEncoding.write_uint64_le(value_mark_bytes, value_data_size)
        StreamEncoding.write_uint64_le(value_mark_bytes, 0_u64)
        StreamEncoding.write_uint64_le(value_mark_bytes, 0_u64)
        size_marks = size_mark_bytes.to_slice
        value_marks = value_mark_bytes.to_slice
        raise ArgumentError.new("mark stream exceeds reader limit") if size_marks.size.to_i64 > MAX_MARK_FILE_BYTES
        raise ArgumentError.new("mark stream exceeds reader limit") if value_marks.size.to_i64 > MAX_MARK_FILE_BYTES
        directory = stage.is_a?(String) ? stage : stage.await_path
        File.write(File.join(directory, size_marks_name), size_marks)
        File.write(File.join(directory, value_marks_name), value_marks)

        [
          ChecksumRecord.new(size_data_name, size_data_size, size_data_hash.finish, true, values.size.to_u64 * 8_u64, size_raw_hash.finish),
          ChecksumRecord.new(size_marks_name, size_marks.size.to_u64, CityHashV1.file_hash(size_marks), false),
          ChecksumRecord.new(value_data_name, value_data_size, value_data_hash.finish, true, total_raw_size, value_raw_hash.finish),
          ChecksumRecord.new(value_marks_name, value_marks.size.to_u64, CityHashV1.file_hash(value_marks), false),
        ]
      end

      def self.typed_string_value(value : T) : String forall T
        {% if T.union_types.size == 2 && T.union_types.includes?(String) && T.union_types.includes?(Nil) %}
          value || ""
        {% elsif T == String %}
          value
        {% else %}
          raise UnsupportedFormatError.new("String stream requires String or Nullable(String) values")
        {% end %}
      end
    end
  end
end

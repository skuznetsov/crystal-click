module CrystalClick
  class EmbeddedMergeTreeTable
    # One decoded granule per source, regardless of total byte count.
    MAX_MERGE_INPUTS = 16

    # Merge adjacent immutable UInt64/String runs in stable block order.
    def merge_parts(names : Array(String), rows_per_mark : Int32 = 8192) : String
      validate_stream_request!(rows_per_mark)
      unless 2 <= names.size <= MAX_MERGE_INPUTS
        raise ArgumentError.new("streaming merge requires 2 to #{MAX_MERGE_INPUTS} parts")
      end
      sources = names.dup
      schema = WideMergeCursor::Schema.new(@key_name, @value_name)
      with_reader_lock do
        # This shared lock excludes inserts and reclamation. Other merges
        # may run, so reserve the stage and recheck the interval at commit.
        selected, stage = with_catalog_lock(LibC::FlockOp::EX) do
          active, _, _, count, markers, _ = inventory_unlocked(merge_sources: {names: sources, schema: schema})
          runs = select_runs(active, sources)
          preflight_new_part!(count, markers)
          {runs, WideMergeSink::Stage.new(PartWriterInfrastructure::PartDirectoryPublisher.create_stage(parts_path))}
        end
        published = false
        begin
          paths = selected.map(&.path)
          MergeSink.open(stage, @key_name, @value_name, rows_per_mark) do |sink|
            merge_sorted(paths, schema, sink)
          end
          {% if flag?(:crystal_click_test_failpoints) %}
            TestFailpoint.hit("merge_staged")
          {% end %}
          verify_stream(stage.path, paths, schema)
          with_catalog_lock(LibC::FlockOp::EX) do
            active, _, physical, count, markers, _ = inventory_unlocked(merge_sources: {names: sources, schema: schema})
            runs = select_runs(active, sources)
            preflight_new_part!(count - 1, markers) # The stage already occupies a slot.
            first = runs.first.info.min_block
            last = runs.last.info.max_block
            level = runs.max_of(&.info.level)
            physical.each do |part|
              if part.info.min_block == first && part.info.max_block == last
                level = {level, part.info.level}.max
              end
            end
            raise BoundsError.new("embedded merge level is exhausted") if level >= MergeTreePartInfo::MAX_LEVEL
            name = publish_stream(stage, canonical_part_name(first, last, level + 1_u32))
            published = true
            name
          end
        ensure
          # Publication consumed the stage by exclusive rename. Only an
          # interrupted merge can still own a directory to clean up.
          unless published
            with_catalog_lock(LibC::FlockOp::EX) { FileUtils.rm_r(stage.path) if stage.current? }
          end
        end
      end
    end

    # Compare staged bytes against the inputs without retaining the result.
    private def verify_stream(stage, paths, schema : WideMergeCursor::Schema = WideMergeCursor::Schema.new(@key_name, @value_name)) : Nil
      output = StagedComparison.new(stage, schema)
      begin
        merge_sorted(paths, schema, output)
        raise CorruptPartError.new("staged merge has trailing rows") unless output.done?
      ensure
        output.close
      end
    end

    # A batch borrows only the unused tails of the sink's current mark.
    # Nothing can resize or flush the mark until the batch is committed.
    private class MergeSink < WideMergeSink
      struct Batch
        getter offset = 0
        getter bytes = 0
        getter last : UInt64

        def initialize(@keys : Bytes, @sizes : Bytes, @values : Bytes, @last : UInt64)
        end

        @[AlwaysInline]
        def push?(key : UInt64, value : Bytes) : Bool
          return false if value.size > @values.size - @bytes
          raise ArgumentError.new("primary keys must be nondecreasing") if key < @last
          IO::ByteFormat::LittleEndian.encode(key, @keys[@offset, sizeof(UInt64)])
          IO::ByteFormat::LittleEndian.encode(value.size.to_u64, @sizes[@offset, sizeof(UInt64)])
          value.copy_to(@values[@bytes, value.size]) unless value.empty?
          @bytes += value.size
          @offset += sizeof(UInt64)
          @last = key
          true
        end

        @[AlwaysInline]
        def full? : Bool
          @offset == @keys.size
        end
      end

      # Only the first mark of each source has been decoded. Its counts
      # describe the entire merge only when there are no more source marks.
      def reserve_single_mark(inputs : Array(MergeSourceCursor)) : Nil
        rows = 0
        bytes = 0
        inputs.each do |input|
          return unless input.mark_rows.to_u64 == input.rows
          rows += input.mark_rows
          bytes += input.mark_value_bytes
          return if bytes > MAX_STRING_GRANULE_BYTES
        end
        if fits_mark?(rows, bytes)
          ensure_value_capacity(bytes)
        else
          {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
            if bytes >= 2 * MIN_PAIR_BYTES
              {% if flag?(:linux) %}
                # With only one schedulable CPU keep the single buffer.
                return if Crystal::System.effective_cpu_count < 2
                # Even a full Array of UInt64 file lengths fits in UInt128.
                @source_value_bytes = inputs.sum(0_u128) { |input| input.value_file_bytes.to_u128 }
              {% end %}
              @merge_totals = {rows.to_u64, bytes.to_u64}
            end
          {% end %}
        end
      end

      {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        private MIN_PAIR_BYTES = 512 * 1024
        private MAX_PAIR_BYTES = 4 * 1024 * 1024
        @merge_totals : Tuple(UInt64, UInt64)?
        @deferred_values : Bytes?
        {% if flag?(:linux) %}
          @source_value_bytes = 0_u128
        {% end %}

        # At most one full mark waits for its successor. Both are owned by
        # this sink. No job is live while rows are copied or a cursor advances.
        private def write_values(value_raw : Bytes, rows : UInt64) : Nil
          if totals = @merge_totals
            total_rows, total_bytes = totals
            if first = @deferred_values
              unless @rows == total_rows && @value_raw_size + first.size.to_u64 + value_raw.size.to_u64 == total_bytes
                raise CorruptPartError.new("Wide merge tail does not match decoded inputs")
              end
              frames = MergeStringFrames.new(first, value_raw)
              # Smaller frames increased GC time on the first macOS scan.
              # On Linux require both an observed compressible prefix and
              # a plausible tail. Reordering can still defeat either hint.
              {% if flag?(:linux) %}
                compact = @value_raw_size >= MIN_PAIR_BYTES &&
                          @value_data_size <= @value_raw_size // 2 &&
                          @source_value_bytes <= @value_data_size + (total_bytes - @value_raw_size) // 2
              {% else %}
                compact = false
              {% end %}
              if pair = WidePartWriter.try_encode_merge_pair(frames, @frame_workspace, compact: compact)
                emit_values(first, @rows_per_mark.to_u64, pair[0])
                @deferred_values = nil
                emit_values(value_raw, rows, pair[1])
                return
              end
              # A busy or unavailable worker has accepted neither frame.
              emit_values(first, @rows_per_mark.to_u64)
              @deferred_values = nil
            elsif rows == @rows_per_mark && @rows < total_rows && total_rows - @rows <= @rows_per_mark &&
                  MIN_PAIR_BYTES <= value_raw.size <= MAX_PAIR_BYTES
              remaining = total_bytes - @value_raw_size - value_raw.size.to_u64
              if MIN_PAIR_BYTES <= remaining <= MAX_PAIR_BYTES && @value_raw.size <= MAX_PAIR_BYTES
                @deferred_values = value_raw
                @value_raw = Bytes.new(remaining.to_i)
                return
              end
            end
          end
          super
        end

        protected def finish : Nil
          super
          raise CorruptPartError.new("Wide merge tail is absent") if @deferred_values
        end
      {% end %}

      def batch : Batch
        ensure_writable!
        offset = @rows_in_mark * sizeof(UInt64)
        Batch.new(@key_raw[offset..], @size_raw[offset..], @value_raw[@value_bytes_in_mark..], @last_key || 0_u64)
      end

      def commit(batch : Batch) : Nil
        commit(batch.offset // sizeof(UInt64), batch.bytes, batch.last) unless batch.offset == 0
      end

      def fits_mark?(rows : Int32, bytes : Int32) : Bool
        rows <= @rows_per_mark - @rows_in_mark && bytes <= MAX_STRING_GRANULE_BYTES - @value_bytes_in_mark
      end

      # A whole winning mark has already passed the adjacent-key checks.
      # Copy its three lanes directly, including when joining a partial mark.
      def consume_mark(rows : Int32, keys : Bytes, sizes : Bytes, values : Bytes) : Nil
        ensure_writable!
        if previous = @last_key
          raise ArgumentError.new("primary keys must be nondecreasing") if WideMergeCursor.read_u64(keys, 0) < previous
        end
        offset = @rows_in_mark * sizeof(UInt64)
        keys.copy_to(@key_raw[offset, keys.size])
        sizes.copy_to(@size_raw[offset, sizes.size])
        unless values.empty?
          ensure_value_capacity(@value_bytes_in_mark + values.size)
          values.copy_to(@value_raw[@value_bytes_in_mark, values.size])
        end
        commit(rows, values.size, WideMergeCursor.read_u64(keys, keys.size - sizeof(UInt64)))
      end

      private def commit(count : Int32, bytes : Int32, last : UInt64) : Nil
        raise ArgumentError.new("row count exceeds UInt64") if count.to_u64 > UInt64::MAX - @rows
        @first_key_in_mark ||= WideMergeCursor.read_u64(@key_raw, 0)
        @last_key = last
        @rows += count.to_u64
        @rows_in_mark += count
        @value_bytes_in_mark += bytes
        flush_mark if @rows_in_mark == @rows_per_mark
      end

      @[AlwaysInline]
      def consume(key : UInt64, value : Bytes) : Nil
        append(key, value)
      end
    end

    # Dedicated to the closed stage. Input rows drive the comparison, so
    # no staged String slice needs to survive between calls. Use the same
    # mark transitions, frame validation and final hashes as a row cursor.
    private class StagedComparison < WideMergeCursor
      # Compare in place, independently of the encoder. Length equality
      # is required even if adjacent rows have identical concatenated bytes.
      struct Batch
        getter offset = 0
        getter bytes = 0

        def initialize(@keys : Bytes, @sizes : Bytes, @values : Bytes, @previous : UInt64)
        end

        @[AlwaysInline]
        def push?(key : UInt64, value : Bytes) : Bool
          if key < @previous || WideMergeCursor.read_u64(@keys, @offset) != key ||
             WideMergeCursor.read_u64(@sizes, @offset) != value.size.to_u64 ||
             @values[@bytes, value.size] != value
            raise CorruptPartError.new("staged merge differs from the input rows")
          end
          @previous = key
          @offset += sizeof(UInt64)
          @bytes += value.size
          true
        end

        @[AlwaysInline]
        def full? : Bool
          @offset == @keys.size
        end
      end

      def batch : Batch
        raise CorruptPartError.new("staged merge differs from the input rows") if @done
        offset = @mark_row_offset.to_i * sizeof(UInt64)
        Batch.new(@key_raw[offset..], @size_raw[offset..], @value_raw[@value_offset..], @key)
      end

      def commit(batch : Batch) : Nil
        advance_window(batch.offset // sizeof(UInt64), batch.bytes)
      end

      def fits_mark?(rows : Int32, bytes : Int32) : Bool
        !@done && rows <= @mark_rows - @mark_row_offset.to_i && bytes <= @value_raw.size - @value_offset
      end

      # Equal lengths distinguish different String boundaries even when
      # concatenated bytes match. The identical key lane inherits the
      # checked ordering. Both cursors already checked their first key.
      def consume_mark(rows : Int32, keys : Bytes, sizes : Bytes, values : Bytes) : Nil
        offset = @mark_row_offset.to_i * sizeof(UInt64)
        unless @key_raw[offset, keys.size] == keys && @size_raw[offset, sizes.size] == sizes &&
               values.size <= @value_raw.size - @value_offset && @value_raw[@value_offset, values.size] == values
          raise CorruptPartError.new("staged merge differs from the input rows")
        end
        advance_window(rows, values.size)
      end

      @[AlwaysInline]
      def consume(key : UInt64, value : Bytes) : Nil
        offset = @mark_row_offset.to_i * sizeof(UInt64)
        if @done || key < @key || self.class.read_u64(@key_raw, offset) != key ||
           self.class.read_u64(@size_raw, offset) != value.size.to_u64 ||
           @value_raw[@value_offset, value.size] != value
          raise CorruptPartError.new("staged merge differs from the input rows")
        end
        @key = key
        if @mark_row_offset + 1_u64 < @mark_rows.to_u64
          @value_offset += value.size
          @mark_row_offset += 1_u64
        else
          advance_granule
        end
        nil
      end
    end

    # Append sorted rows incrementally. The sink copies each value before
    # append returns. A raised exception leaves no visible part.
    def insert_stream(rows_per_mark : Int32 = 8192, & : WideMergeSink ->) : String
      validate_stream_request!(rows_per_mark)
      with_writer_lock do
        active, _, physical, count, markers, _ = inventory
        raise BoundsError.new("embedded table exceeds part limit") if active.size >= MAX_PARTS
        preflight_new_part!(count, markers)
        last = physical.reduce(0_i64) { |n, part| {n, part.info.max_block}.max }
        raise BoundsError.new("embedded part block number is exhausted") if last == Int64::MAX
        stage = WideMergeSink::Stage.new(PartWriterInfrastructure::PartDirectoryPublisher.create_stage(parts_path))
        begin
          WideMergeSink.open(stage, @key_name, @value_name, rows_per_mark) { |sink| yield sink }
          cursor = WideMergeCursor.new(stage.path, @key_name, @value_name)
          begin
            until cursor.done?
              cursor.advance
            end
          ensure
            cursor.close
          end
          publish_stream(stage, canonical_part_name(last + 1, last + 1, 0_u32))
        ensure
          FileUtils.rm_r(stage.path) if stage.current?
        end
      end
    end

    private def validate_stream_request!(rows_per_mark : Int32) : Nil
      raise UnsupportedFormatError.new("streaming requires a UInt64/String table") unless @json_paths.empty?
      unless 1 <= rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("rows_per_mark is outside the writer limit")
      end
      # Both callers validate the layout in the locked inventory, before
      # allocating a stage or yielding to a writer.
      nil
    end

    # Both catalog snapshots must validate every active part. For selected
    # UInt64/String sources the cursor already requires the exact embedded
    # file set, schema, raw mark grid and monotone index, including hashes.
    # The general reader also probes literal names. A 32-character column
    # could alias a hashed stream, even on a case-insensitive filesystem.
    private def validate_merge_source!(part : PhysicalPart, schema : WideMergeCursor::Schema) : Nil
      if @key_name.bytesize == 32 || @value_name.bytesize == 32 ||
         part.path.bytesize > WidePartTable::MAX_PART_PATH_BYTES
        return validate_part!(part)
      end
      begin
        WideMergeCursor.inspect_part(part.path, schema)
      rescue ex : Error
        # Preserve the catalog's existing diagnostics on invalid inputs.
        validate_part!(part)
        raise ex
      end
      nil
    end

    private def publish_stream(stage : WideMergeSink::Stage, name : String) : String
      raise CorruptPartError.new("Wide merge stage changed before publication") unless stage.current?
      PartWriterInfrastructure::PartDirectoryPublisher.publish_exclusively(stage.path, File.join(parts_path, name))
      Dir.mkdir(File.join(committed_path, name))
      {% if flag?(:crystal_click_test_failpoints) %}
        TestFailpoint.hit("marker_created")
      {% end %}
      name
    end

    private def select_runs(active : Array(PhysicalPart), names : Array(String)) : Array(PhysicalPart)
      start = active.index { |part| part.name == names.first }
      unless start && names.size <= active.size - start && names.each_with_index.all? { |name, i| active[start + i].name == name }
        raise ArgumentError.new("merge inputs must be adjacent active parts in block order")
      end
      active[start, names.size]
    end

    # Local positions are valid only until a source needs another granule.
    # A window borrows the three already decoded lanes. It never reads ahead,
    # stores a row across a refill or treats any UInt64 key as a sentinel.
    private class MergeSourceCursor < WideMergeCursor
      # A single mark already owns all decoded bytes. Keep the File objects
      # for the path size checks at EOF, along with the ordinary hashes,
      # mark and primary index checks when the last row is consumed.
      def release_single_mark_files : Nil
        @data_files.each(&.close) if @layout.mark_count == 1_u64
      end

      def value_file_bytes : UInt64
        @layout.data_entries[2].physical_size
      end

      def mark_value_bytes : Int32
        @value_raw.size
      end

      # Only consume a prefix of whole winning marks. The first input
      # wins ties. A partial overlap or an output mark boundary
      # hands both streams to the normal stable merge at the exact heads.
      def self.consume_prefix(inputs : Array(MergeSourceCursor), output) : Nil
        loop do
          first = nil
          inputs.each_with_index do |input, i|
            next if input.done?
            first = i if first.nil? || input.key < inputs[first].key
          end
          break unless first && inputs[first].consume_leading_mark?(output, inputs, first)
        end
      end

      struct Window
        getter key : UInt64
        getter offset = 0
        getter bytes = 0

        def initialize(@keys : Bytes, @sizes : Bytes, @values : Bytes, @key : UInt64)
        end

        @[AlwaysInline]
        def shift : Bytes
          length = WideMergeCursor.read_u64(@sizes, @offset).to_i
          value = @values[@bytes, length]
          @bytes += length
          @offset += sizeof(UInt64)
          if @offset < @keys.size
            key = WideMergeCursor.read_u64(@keys, @offset)
            raise CorruptPartError.new("Wide merge source keys decrease") if key < @key
            @key = key
          end
          value
        end

        @[AlwaysInline]
        def empty? : Bool
          @offset == @keys.size
        end
      end

      def window : Window
        offset = @mark_row_offset.to_i * sizeof(UInt64)
        Window.new(@key_raw[offset..], @size_raw[offset..], @value_raw[@value_offset..], @key)
      end

      def consume(window : Window) : Nil
        # Rejoin the normal cursor at the last consumed row, including
        # cross-mark order, index, hash and EOF checks on every transition.
        advance_window(window.offset // sizeof(UInt64), window.bytes) unless window.offset == 0
      end
    end

    # Each pass constructs fresh windows. Advance only the winning pair and
    # break ties in original source order. Stop at the first input or
    # output boundary and commit all positions before borrowing again.
    private def merge_four(cursors : Array(MergeSourceCursor), output) : Nil
      first, second, third, fourth = cursors
      until first.done? || second.done? || third.done? || fourth.done?
        a, b, c, d = first.window, second.window, third.window, fourth.window
        batch = output.batch
        left = Math.min(a.key, b.key)
        right = Math.min(c.key, d.key)
        loop do
          if left <= right
            key = left
            value = a.key <= b.key ? a.shift : b.shift
            exhausted = a.empty? || b.empty?
            left = Math.min(a.key, b.key)
          else
            key = right
            value = c.key <= d.key ? c.shift : d.shift
            exhausted = c.empty? || d.empty?
            right = Math.min(c.key, d.key)
          end
          unless batch.push?(key, value)
            # The value lane needs to grow or the 16 MiB mark must end.
            # Commit the prefix before append can replace its buffer.
            output.commit(batch)
            output.consume(key, value)
            break
          end
          if exhausted || batch.full?
            output.commit(batch)
            break
          end
        end
        first.consume(a)
        second.consume(b)
        third.consume(c)
        fourth.consume(d)
      end
    end

    # Drain a sorted run until its head crosses the smaller of the heap
    # root's children. Disjoint runs need only one heap repair per part.
    private def merge_sorted(paths : Array(String), schema : WideMergeCursor::Schema, output) : Nil
      cursors = [] of MergeSourceCursor
      begin
        paths.each do |path|
          cursor = MergeSourceCursor.new(path, schema)
          cursors << cursor
          cursor.release_single_mark_files
        end
        output.reserve_single_mark(cursors) if output.is_a?(MergeSink)
        if cursors.size == 4 || output.is_a?(StagedComparison)
          MergeSourceCursor.consume_prefix(cursors, output)
        end
        if cursors.size == 4
          merge_four(cursors, output)
        end
        heap = (0...cursors.size).reject { |i| cursors[i].done? }
        (heap.size // 2 - 1).downto(0) { |i| sift_down(heap, cursors, i) }
        until heap.empty?
          first = heap[0]
          cursor = cursors[first]
          child = smaller_child_index(heap, cursors, 1)
          # Only the leader advances. Its nearest competitor and that
          # competitor's key stay constant for the entire winning run.
          challenger = child ? heap[child] : nil
          threshold = challenger ? cursors[challenger].key : 0_u64
          loop do
            output.consume(cursor.key, cursor.value)
            cursor.advance
            if cursor.done?
              last = heap.pop
              heap[0] = last unless heap.empty?
              sift_down(heap, cursors, 0) if heap.size > 1
              break
            end
            if child && challenger && (cursor.key > threshold || (cursor.key == threshold && first > challenger))
              # The winner of this comparison belongs at the root. Repair
              # only the subtree now occupied by the old leader.
              heap.swap(0, child)
              sift_down(heap, cursors, child)
              break
            end
          end
        end
      ensure
        cursors.each(&.close)
      end
    end

    private def before?(cursors, a, b) : Bool
      x = cursors[a].key
      y = cursors[b].key
      x < y || (x == y && a < b)
    end

    private def smaller_child_index(heap, cursors, left) : Int32?
      return nil if left >= heap.size
      if left + 1 < heap.size && before?(cursors, heap[left + 1], heap[left])
        left + 1
      else
        left
      end
    end

    private def sift_down(heap, cursors, parent) : Nil
      while index = smaller_child_index(heap, cursors, parent * 2 + 1)
        break unless before?(cursors, heap[index], heap[parent])
        heap.swap(parent, index)
        parent = index
      end
    end

    # writer.lock pins data for scans. The immutable manifest is a second,
    # short-lived advisory lock for inventory snapshots and publication.
    # Always take it after writer.lock and release before reader callbacks.
    private def with_catalog_lock(operation : LibC::FlockOp, &)
      {% if flag?(:darwin) || (flag?(:linux) && flag?(:gnu)) %}
        path = File.join(@root, MANIFEST_FILE)
        raise UnsupportedFormatError.new("embedded table manifest is missing") unless reject_symlink!(path, "manifest").try(&.file?)
        File.open(path, "r") do |file|
          acquire_advisory_lock(file, operation)
          yield
        end
      {% else %}
        raise UnsupportedFormatError.new("embedded inventory locks are unsupported on this platform")
      {% end %}
    end

    private def large_stream?(path : String) : Bool
      return false unless @json_paths.empty?
      return true if File.size(File.join(path, "primary.idx")) > (WidePartTable::MAX_MARKS_PER_READER + 1) * 8_i64
      return true if read_part_metadata(path, "count.txt").to_u64?.try { |n| n > WidePart::MAX_ROWS }
      {@key_name, "#{@value_name}.size", @value_name}.any? do |column|
        File.size(File.join(path, StreamName.hash(column) + ".bin")) > WidePart::MAX_DATA_FILE_BYTES
      end
    end

    private def scan_streams(parts, columns, batch_rows, & : WidePartTableBatch ->) : Nil
      types = columns.map { |column| embedded_column_type(column).not_nil! }
      select_key = columns.includes?(@key_name)
      select_value = columns.includes?(@value_name)
      source_row = 0_u64
      parts.each_with_index do |part, index|
        # Legacy parts can have larger String granules. A large neighbour
        # must not change the decoding limits for a previously readable part.
        unless large_stream?(part.path)
          table = WidePartTable.open_selected_typed([part.path], columns)
          table.scan_typed(batch_rows) do |batch|
            batch.rebase_coordinates!(index, source_row + batch.part_row_offset)
            yield batch
          end
          source_row += table.total_row_count
          next
        end

        cursor = WideMergeCursor.new(part.path, @key_name, @value_name)
        begin
          part_row = 0_u64
          until cursor.done?
            mark = cursor.mark_index
            offset = cursor.mark_row_offset
            keys = Array(UInt64).new(batch_rows)
            values = Array(String).new(batch_rows)
            count = 0
            while !cursor.done? && cursor.mark_index == mark && count < batch_rows
              keys << cursor.key if select_key
              values << String.new(cursor.value) if select_value
              count += 1
              cursor.advance
            end
            numeric = {} of String => WidePartNumericSlice
            strings = {} of String => Slice(String)
            numeric[@key_name] = keys.to_unsafe.to_slice(count) if select_key
            strings[@value_name] = values.to_unsafe.to_slice(count) if select_value
            yield WidePartTableBatch.new(index, part.name, part.path, mark, offset, part_row,
              source_row, columns, types, numeric, strings, {} of String => WidePartNullableSlice, count.to_u64)
            source_row += count.to_u64
            part_row += count.to_u64
          end
        ensure
          cursor.close
        end
      end
    end
  end
end

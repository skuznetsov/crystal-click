module CrystalClick
  class CompactPartTable
    # Select marks using an ordinary UInt64 column before reading the selected
    # MRK4 Advanced JSON root. Visit matching marks in physical order on the
    # caller's fiber. Each callback receives the full decoded mark and sorted
    # mark-local offsets of matching rows. Both views are borrowed for the
    # duration of the callback.
    #
    # The default scan authenticates the key frames used for filtering and
    # selected root JSON Copy and non-payload streams, while skipping redundant
    # path Data frames. Set `verify_copy_data: true` to compare Copy with Data
    # for each selected mark. A compressed frame can contain bytes from several
    # columns or marks.
    def scan_compact_json_filtered(
      filter_column : String,
      predicate : Proc(UInt64, Bool),
      workers : Int = 1,
      verify_copy_data : Bool = false,
      & : CompactJsonColumnarBatch, Slice(Int32) -> Nil
    ) : Nil
      scan_filtered_json(filter_column, predicate, workers, decode_selected_rows: false, verify_copy_data: verify_copy_data) { |batch, rows| yield batch, rows }
    end

    # Filter an ordinary UInt64 column and decode JSON into a packed batch
    # containing just the matching rows. The offsets are relative to the
    # physical mark. Batch index i corresponds to matching_rows[i] in that
    # mark, and the location fields describe the start of the physical mark.
    # Both views are borrowed for the callback on the caller's fiber.
    #
    # As in #scan_compact_json_filtered, the default scan skips redundant path
    # Data frames. Set `verify_copy_data: true` to compare Copy with Data for
    # each selected mark.
    def scan_compact_json_filtered_rows(
      filter_column : String,
      predicate : Proc(UInt64, Bool),
      workers : Int = 1,
      verify_copy_data : Bool = false,
      & : CompactJsonColumnarBatch, Slice(Int32) -> Nil
    ) : Nil
      scan_filtered_json(filter_column, predicate, workers, decode_selected_rows: true, verify_copy_data: verify_copy_data) { |batch, rows| yield batch, rows }
    end

    # :nodoc:
    # The caller must keep this lease across the full lifetime of every batch
    # and any serialization or validation that consumes its borrowed cells.
    def with_filtered_json_copy_workspace(&block : ObjectSharedAdvancedCopyWorkspace? -> T) : T forall T
      workspace = ObjectSharedAdvancedCopyWorkspace.try_acquire
      completed = false
      begin
        result = yield workspace
        completed = true
        result
      ensure
        if workspace
          ObjectSharedAdvancedCopyWorkspace.release(workspace, retain: completed)
        end
      end
    end

    private def scan_filtered_json(
      filter_column : String,
      predicate : Proc(UInt64, Bool),
      workers : Int,
      decode_selected_rows : Bool,
      verify_copy_data : Bool,
      & : CompactJsonColumnarBatch, Slice(Int32) -> Nil
    ) : Nil
      with_filtered_json_copy_workspace do |copy_workspace|
        scan_filtered_json_with_workspace(
          filter_column,
          predicate,
          workers,
          decode_selected_rows: decode_selected_rows,
          verify_copy_data: verify_copy_data,
          copy_workspace: copy_workspace,
        ) { |batch, rows| yield batch, rows }
      end
      nil
    end

    private def scan_filtered_json_with_workspace(
      filter_column : String,
      predicate : Proc(UInt64, Bool),
      workers : Int,
      decode_selected_rows : Bool,
      verify_copy_data : Bool,
      copy_workspace : ObjectSharedAdvancedCopyWorkspace?,
      & : CompactJsonColumnarBatch, Slice(Int32) -> Nil
    ) : Nil
      TypedPartTable.validate_parallel_workers!(workers)
      {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        if workers > 1
          raise UnsupportedFormatError.new(
            "parallel Compact JSON scan requires execution contexts; use Crystal 1.21+ without -Dwithout_mt or build legacy preview_mt with -Dexecution_context",
          )
        end
      {% end %}

      filtered = prepare_filtered_advanced_json_scan(
        filter_column,
        predicate,
        verify_copy_data: verify_copy_data,
        copy_workspace: copy_workspace,
      )
      unless plan = filtered.json_plan
        filtered.validate_source!
        return
      end
      plan.prepare_columnar_output!
      marks = filtered.mark_indices
      effective_workers = Math.min(workers, marks.size)
      workspace_limit = filtered_json_workspace_limit
      retained_bytes = filtered.retained_workspace_bytes
      if retained_bytes >= workspace_limit
        raise BoundsError.new("filtered Compact JSON scan leaves no workspace for output")
      end
      output_limit = plan.retained_workspace_bytes + (workspace_limit - retained_bytes) // effective_workers.to_u64
      {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        if effective_workers > 1
          return scan_filtered_json_parallel(filtered, plan, marks, effective_workers, output_limit, decode_selected_rows) do |batch, rows|
            yield batch, rows
          end
        end
      {% end %}

      budget = plan.new_decode_budget
      plan.prepare_decode_budget!(budget)
      output = plan.new_columnar_output(output_limit)
      marks.each do |mark|
        rows = filtered.row_indices_for(mark)
        scan_compact_json_columnar_mark_into(mark, plan, budget, output,
          part_row_offset: filtered.part_row_offset_for(mark),
          matching_rows: decode_selected_rows ? rows : nil)
        filtered.validate_source!
        yield output, rows
      end
      nil
    end

    # :nodoc:
    # Prepare an authenticated selection for callers that manage their own
    # reusable worker contexts and columnar outputs. Without `copy_workspace`,
    # prepared owners detach Copy bytes and may outlive this call. When supplied,
    # the caller must hold `with_filtered_json_copy_workspace` through every
    # worker join and the last callback or serialization that reads its batches.
    def prepare_filtered_advanced_json_scan(
      filter_column : String,
      predicate : Proc(UInt64, Bool),
      verify_copy_data : Bool = false,
      copy_workspace : ObjectSharedAdvancedCopyWorkspace? = nil,
    ) : CompactFilteredJsonPartPlan
      unless shared_advanced_json_scan_candidate? && @readers.size == 1 && @readers[0][0] == filter_column
        raise UnsupportedFormatError.new("filtered Compact JSON scan requires one Advanced JSON root and the ordinary UInt64 filter column")
      end

      workspace_limit = filtered_json_workspace_limit
      observer = ->(bytes : UInt64) do
        if bytes > workspace_limit
          raise BoundsError.new("filtered Compact JSON scan exceeds its materialization limit")
        end
        nil
      end
      @json_readers[0].prepare_filtered_advanced_json_scan(
        observer,
        filter_column,
        predicate,
        verify_copy_data: verify_copy_data,
        copy_workspace: copy_workspace,
      )
    end

    private def filtered_json_workspace_limit : UInt64
      limit = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      reader_bytes = @readers[0][3].retained_workspace_bytes
      if reader_bytes > limit
        raise BoundsError.new("filtered Compact JSON scan exceeds its materialization limit")
      end
      limit - reader_bytes
    end

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def scan_filtered_json_parallel(
        filtered : CompactFilteredJsonPartPlan,
        plan : CompactStaticJsonAdvancedPartPlan,
        marks : Array(Int32),
        workers : Int,
        output_limit : UInt64,
        decode_selected_rows : Bool,
        & : CompactJsonColumnarBatch, Slice(Int32) -> Nil
      ) : Nil
        outputs = Array(Channel(CompactJsonColumnarBatch)).new(workers) { Channel(CompactJsonColumnarBatch).new }
        acknowledgements = Array(Channel(Nil)).new(workers) { Channel(Nil).new }
        contexts = Array(Fiber::ExecutionContext::Isolated).new(workers)
        primary_error = nil.as(Exception?)
        begin
          workers.times do |worker|
            contexts << start_filtered_json_worker(filtered, plan, marks, workers, worker, output_limit,
              outputs[worker], acknowledgements[worker], decode_selected_rows)
          end
          marks.each_with_index do |mark, index|
            worker = index % workers
            unless batch = outputs[worker].receive?
              contexts[worker].wait
              raise CorruptPartError.new("parallel Compact JSON worker closed before emitting a matching mark")
            end
            filtered.validate_source!
            yield batch, filtered.row_indices_for(mark)
            acknowledgements[worker].send(nil)
          end
        rescue ex : Exception
          primary_error = ex
        ensure
          outputs.each(&.close)
          acknowledgements.each(&.close)
          contexts.each do |context|
            begin
              context.wait
            rescue ex : Exception
              primary_error ||= ex
            end
          end
        end
        if error = primary_error
          raise error
        end
        nil
      end

      private def start_filtered_json_worker(
        filtered : CompactFilteredJsonPartPlan,
        plan : CompactStaticJsonAdvancedPartPlan,
        marks : Array(Int32),
        workers : Int,
        worker : Int,
        output_limit : UInt64,
        output : Channel(CompactJsonColumnarBatch),
        acknowledgement : Channel(Nil),
        decode_selected_rows : Bool,
      ) : Fiber::ExecutionContext::Isolated
        Fiber::ExecutionContext::Isolated.new("crystal-click filtered Compact JSON worker #{worker}") do
          budget = plan.new_decode_budget
          plan.prepare_decode_budget!(budget)
          batch = plan.new_columnar_output(output_limit)
          index = worker
          while index < marks.size
            mark = marks[index]
            scan_compact_json_columnar_mark_into(mark, plan, budget, batch,
              part_row_offset: filtered.part_row_offset_for(mark),
              matching_rows: decode_selected_rows ? filtered.row_indices_for(mark) : nil)
            output.send(batch)
            acknowledgement.receive
            index += workers
          end
        rescue Channel::ClosedError
          # The coordinator stopped delivery and released all borrowed batches.
        ensure
          output.close
        end
      end
    {% end %}
  end
end

module CrystalClick
  class TypedPartTable
    MAX_PARALLEL_SCAN_WORKERS = 32
    private alias ParallelScanPartSource = {String, Bool, CompressedStreamBudget?, CompactPartPhysicalContext?, CompactPartTable?, WidePartTable?, Bool}
    private alias ParallelLowCardinalityWorkspaceBounds = NamedTuple(
      reader_index: Int32,
      plan_bytes: UInt64,
      build_bytes: UInt64,
      shared_reader_bytes: UInt64,
      worker_fixed_bytes: UInt64,
      worker_slab_bytes: UInt64,
      worker_decode_bytes: UInt64,
      worker_mark_bytes: UInt64,
    )

    private struct ParallelScanMark
      getter part_index : Int32
      getter mark_index : Int32
      getter worker_index : Int32
      getter part_row_offset : UInt64
      getter row_count : UInt64

      def initialize(
        @part_index : Int32,
        @mark_index : Int32,
        @worker_index : Int32,
        @part_row_offset : UInt64,
        @row_count : UInt64,
      )
      end
    end

    # Shared worker-bound validation for TypedPartTable and OfflineTable
    # entrypoints. One to 32 workers bounds execution contexts and queues.
    def self.validate_parallel_workers!(workers : Int) : Nil
      if workers < 1 || workers > MAX_PARALLEL_SCAN_WORKERS
        raise BoundsError.new("parallel worker count is out of range")
      end
      nil
    end

    # Scan physical marks on isolated worker contexts. Marks or bounded groups
    # of marks are assigned round-robin. Each worker opens one independent
    # reader per touched part except admitted ordinary
    # Compact UInt64, Compact UInt64 plus Array(Nullable(UInt64)), Compact
    # Advanced JSON, Compact LowCardinality(String), and Wide primitive numeric
    # tables, whose per-part bindings are shared.
    # Compact workers share a synchronized budget per part, seeded with
    # admission charges for LowCardinality. For one worker, Wide numeric parts
    # reuse one scan-scoped read-only image per part; other layouts use the
    # ordinary serial API. A request with at most one nonempty mark uses the
    # same serial path when execution contexts exist.
    # True parallel mode admits direct primitive numeric selections, Compact
    # Advanced root JSON, root LowCardinality(String) with optional UInt64, or
    # the exact ordinary Compact UInt64/Array(Nullable(UInt64)) MRK4 pair.
    #
    # Callbacks run serially on the caller in selected part and row order. A
    # batch's slices borrow reader-owned storage and are valid only until its
    # callback returns. Worker count is limited to 32. Each worker has at most
    # one queued batch or, for the admitted Compact nullable-array pair, one
    # bounded group. Every dispatched job reaches a terminal before return or
    # re-raise. The admitted Wide UInt64 cohort may remain idle.
    def scan_typed_parallel(
      workers : Int,
      batch_rows : Int = WidePartTable::DEFAULT_BATCH_ROWS,
      & : WidePartTableBatch -> Nil
    ) : Nil
      scan_typed_parallel_dispatch(workers, batch_rows, nil) { |batch| yield batch }
    end

    protected def scan_typed_parallel_dispatch(
      workers : Int,
      batch_rows : Int,
      retained_mapping_provider : CompactRetainedDataMappingProvider?,
      & : WidePartTableBatch -> Nil
    ) : Nil
      self.class.validate_parallel_workers!(workers)
      validate_batch_rows(batch_rows)
      if workers == 1
        if parallel_direct_wide_uint64_scan? && @part_mark_row_counts.any? { |marks| marks.any? { |rows| rows > 0_u64 } }
          return scan_typed_wide_uint64_serial(batch_rows) { |batch| yield batch }
        end
        return scan_typed_with_shared_wide_mmaps(batch_rows, retained_mapping_provider) { |batch| yield batch }
      end

      {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        raise UnsupportedFormatError.new(
          "parallel typed scan requires execution contexts; use Crystal 1.21+ without -Dwithout_mt or build legacy preview_mt with -Dexecution_context",
        )
      {% else %}
        positive_mark_count = 0
        @part_mark_row_counts.each do |marks|
          marks.each { |rows| positive_mark_count += 1 if rows > 0_u64 }
        end
        if positive_mark_count == 0
          raise CorruptPartError.new("typed table has no nonempty marks")
        end

        effective_workers = workers < positive_mark_count ? workers : positive_mark_count
        if effective_workers <= 1
          if parallel_direct_wide_uint64_scan?
            return scan_typed_wide_uint64_serial(batch_rows) { |batch| yield batch }
          end
          return scan_typed_with_shared_wide_mmaps(batch_rows, retained_mapping_provider) { |batch| yield batch }
        end

        if @projection_selected
          raise UnsupportedFormatError.new("parallel typed scan does not admit projection selections")
        end
        direct_numeric = direct_primitive_numeric_sources?
        shared_nullable_pair = !direct_numeric && parallel_nullable_pair_scan_candidate?
        shared_advanced_json = !direct_numeric && !shared_nullable_pair && @entries.all? do |entry|
          entry.reader.as?(CompactPartTable).try(&.shared_advanced_json_scan_candidate?)
        end
        shared_low_cardinality = !direct_numeric && !shared_nullable_pair && !shared_advanced_json && @entries.all? do |entry|
          entry.reader.as?(CompactPartTable).try(&.parallel_low_cardinality_string_scan_candidate?)
        end
        unless direct_numeric || shared_nullable_pair || shared_advanced_json || shared_low_cardinality
          raise UnsupportedFormatError.new("parallel typed scan requires direct primitive numeric columns, Compact Advanced root JSON with ordinary UInt64 columns, an admitted root Compact LowCardinality(String) selection, or an exact ordinary Compact UInt64 and Array(Nullable(UInt64)) MRK4 selection")
        end

        if shared_nullable_pair
          return scan_typed_parallel_nullable_pair(effective_workers, positive_mark_count, batch_rows) { |batch| yield batch }
        end

        direct_wide_uint64 = parallel_direct_wide_uint64_scan?
        # Complete backend admission before dispatch. Where admitted, workers
        # share the published plan without repeating the JSON schedule checks.
        advanced_json_plans = if shared_low_cardinality
                                nil
                              else
                                preflight_backends!(retain_compact_json_plans: shared_advanced_json)
                              end
        if shared_advanced_json && !advanced_json_plans.try { |plans| plans.all? { |plan| !plan.nil? } }
          raise UnsupportedFormatError.new("parallel Compact JSON scan requires an admitted Advanced plan for every part within the shared workspace limit")
        end
        low_cardinality_plans = if shared_low_cardinality
                                  prepare_parallel_low_cardinality_scan_plans!(effective_workers, retained_mapping_provider)
                                else
                                  nil
                                end
        schedule, worker_marks = parallel_scan_plan(effective_workers, positive_mark_count)
        part_sources = Array(ParallelScanPartSource).new(@entries.size)
        part_starts = Array(UInt64).new(@entries.size)
        source_row_offset = 0_u64
        @entries.each_with_index do |entry, part_index|
          compact_reader = entry.reader.as?(CompactPartTable)
          transport_budget = if reader = compact_reader
                               if plans = low_cardinality_plans
                                 budget = plans[part_index].try(&.transport_budget) ||
                                          raise(CorruptPartError.new("parallel Compact LowCardinality plan lost its scan budget"))
                                 budget.enable_synchronization!
                                 budget
                               else
                                 reader.parallel_scan_transport_budget!
                               end
                             else
                               nil
                             end
          scan_context = if shared_low_cardinality
                           compact_reader.try(&.parallel_low_cardinality_scan_context)
                         else
                           compact_reader.try(&.parallel_uint64_scan_context)
                         end
          admitted_reader = scan_context || shared_advanced_json || shared_low_cardinality ? compact_reader : nil
          admitted_wide_reader = entry.reader.as?(WidePartTable).try(&.parallel_primitive_numeric_scan_context)
          part_sources << {entry.path, !compact_reader.nil?, transport_budget, scan_context, admitted_reader, admitted_wide_reader, direct_wide_uint64}
          part_starts << source_row_offset
          source_row_offset = checked_add_rows(source_row_offset, entry.row_count)
        end
        raise CorruptPartError.new("source row count mismatch") unless source_row_offset == @total_row_count

        expected_scan_image_users = Array(Int32).new(@entries.size, 0_i32)
        worker_marks.each do |parts|
          parts.each_with_index do |marks, part_index|
            expected_scan_image_users[part_index] += 1 unless marks.empty?
          end
        end
        scan_image_registry = CompactUInt64ScanImageRegistry.new(
          part_sources.map { |source| source[3] },
          part_sources.map { |source| source[2] },
          expected_scan_image_users,
          low_cardinality_plans,
        )
        wide_scan_image_registry = WideScanImageRegistry.new(
          part_sources.map { |source| source[5] },
          expected_scan_image_users,
        )

        if direct_wide_uint64 && workers <= TypedParallelScanWorkerPool::MAX_WORKERS
          retained_workers = TypedParallelScanWorkerPool.global
          if retained_workers.try_acquire(effective_workers)
            primary_error = nil.as(Exception?)
            begin
              run_retained_parallel_workers(
                retained_workers,
                effective_workers,
                schedule,
                worker_marks,
                part_sources.map { |source| source[5] },
                wide_scan_image_registry,
                part_starts,
                batch_rows,
              ) { |batch| yield batch }
            rescue ex : Exception
              primary_error = ex
            ensure
              cleanup_error = nil.as(Error?)
              begin
                scan_image_registry.close_all
              rescue ex : Error
                cleanup_error ||= ex
              end
              begin
                wide_scan_image_registry.close_all
              rescue ex : Error
                cleanup_error ||= ex
              end
              retained_workers.release
              if cleanup = cleanup_error
                if error = primary_error
                  primary_error = MMapCleanupError.new(error, cleanup)
                else
                  raise cleanup
                end
              end
            end
            raise primary_error.not_nil! if primary_error
            return nil
          end
        end

        outputs = Array(Channel(WidePartTableBatch)).new(effective_workers) do
          Channel(WidePartTableBatch).new(1)
        end
        acknowledgements = Array(Channel(Nil)).new(effective_workers) do
          Channel(Nil).new
        end
        contexts = [] of Fiber::ExecutionContext::Isolated
        primary_error = nil.as(Exception?)

        begin
          effective_workers.times do |worker_index|
            contexts << start_parallel_worker(
              worker_index,
              worker_marks[worker_index],
              part_sources,
              scan_image_registry,
              wide_scan_image_registry,
              advanced_json_plans,
              low_cardinality_plans,
              batch_rows,
              outputs[worker_index],
              acknowledgements[worker_index],
            )
          end

          consume_parallel_worker_batches!(schedule, contexts, outputs, acknowledgements, batch_rows) do |batch, part_index|
            # Batch production can run ahead of delivery. Authenticate the
            # current source after the preceding callback has returned.
            if low_cardinality_plan = low_cardinality_plans.try(&.[part_index])
              reader = @entries[part_index].reader.as(CompactPartTable)
              reader.validate_parallel_low_cardinality_scan_source!(low_cardinality_plan)
            end
            advanced_json_plans.try(&.[part_index]).try(&.validate_source!)
            yield rebase_batch!(batch, part_index, part_starts[part_index])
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
          cleanup_error = nil.as(Error?)
          begin
            scan_image_registry.close_all
          rescue ex : Error
            cleanup_error ||= ex
          end
          begin
            wide_scan_image_registry.close_all
          rescue ex : Error
            cleanup_error ||= ex
          end
          if cleanup = cleanup_error
            if error = primary_error
              primary_error = MMapCleanupError.new(error, cleanup)
            else
              raise cleanup
            end
          end
        end

        if error = primary_error
          raise error
        end
        nil
      {% end %}
    end

    private def validate_parallel_scan_batch!(
      batch : WidePartTableBatch,
      mark : ParallelScanMark,
      rows_seen : UInt64,
      batch_rows : Int,
    ) : UInt64
      emitted_rows = batch.row_count || raise(CorruptPartError.new("parallel worker emitted a batch without a row count"))
      expected_rows = batch_rows.to_u64 < mark.row_count - rows_seen ? batch_rows.to_u64 : mark.row_count - rows_seen
      unless batch.part_index == 0 && batch.mark_index == mark.mark_index &&
             batch.part_row_offset == mark.part_row_offset + rows_seen &&
             batch.mark_row_offset == rows_seen && emitted_rows == expected_rows
        raise CorruptPartError.new("parallel worker emitted rows outside its assigned mark")
      end
      emitted_rows
    end

    private def direct_primitive_numeric_sources? : Bool
      return false unless @column_types.size == @column_sources.size
      @column_types.each_with_index.all? do |typed_column, index|
        column, type = typed_column
        source = @column_sources[index]
        WidePart.supports_numeric_type?(type) &&
          source[0] == column && source[1] == column && source[2] == type
      end
    end

    private def parallel_nullable_pair_scan_candidate? : Bool
      return false if @projection_selected || @entries.empty?
      @entries.all? do |entry|
        entry.reader.as?(CompactPartTable).try(&.parallel_nullable_pair_scan_context) != nil
      end
    end

    # :nodoc:
    # Narrow admission shared with OfflineTable's W1 convenience path.
    def parallel_direct_wide_uint64_scan? : Bool
      return false if @projection_selected || @entries.empty?
      return false unless @column_types.size == @column_sources.size && @column_types.size == @columns.size
      return false unless @column_types.each_with_index.all? do |typed_column, index|
                            column, type = typed_column
                            source = @column_sources[index]
                            type == "UInt64" && source == {column, column, "UInt64"}
                          end

      @entries.all? do |entry|
        wide_reader = entry.reader.as?(WidePartTable)
        wide_reader && !wide_reader.parallel_uint64_scan_context.nil?
      end
    end

    private def scan_typed_wide_uint64_serial(
      batch_rows : Int,
      & : WidePartTableBatch -> Nil
    ) : Nil
      preflight_backends!
      positive_mark_count = 0
      @part_mark_row_counts.each do |marks|
        marks.each { |rows| positive_mark_count += 1 if rows > 0_u64 }
      end
      return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch } if positive_mark_count == 0

      schedule, worker_marks = parallel_scan_plan(1, positive_mark_count)
      part_starts = Array(UInt64).new(@entries.size)
      source_row_offset = 0_u64
      @entries.each do |entry|
        part_starts << source_row_offset
        source_row_offset = checked_add_rows(source_row_offset, entry.row_count)
      end
      raise CorruptPartError.new("source row count mismatch") unless source_row_offset == @total_row_count
      raise CorruptPartError.new("parallel Wide UInt64 schedule has an unexpected worker") unless schedule.all? { |mark| mark.worker_index == 0 }

      pool = WideUInt64ScanWorkspacePool.global
      workspace = pool.try_acquire(0, @columns.size) || WideUInt64ScanWorkspace.new(@columns.size)
      begin
        @entries.each_with_index do |entry, part_index|
          marks = worker_marks[0][part_index]
          next if marks.empty?
          reader = entry.reader.as(WidePartTable)
          with_wide_scan_image(reader) do |image|
            reader.scan_typed_uint64_mark_indices(marks, batch_rows, image, workspace) do |batch|
              yield rebase_batch!(batch, part_index, part_starts[part_index])
            end
          end
        end
      ensure
        pool.release(0, workspace)
      end
      nil
    end

    private def with_wide_scan_image(
      reader : WidePartTable,
      & : WideScanImage -> Nil
    ) : Nil
      image = reader.open_parallel_scan_image
      primary_error = nil.as(Exception?)
      begin
        yield image
      rescue ex : Exception
        primary_error = ex
      ensure
        begin
          image.close
        rescue cleanup_error : Error
          if error = primary_error
            raise MMapCleanupError.new(error, cleanup_error)
          else
            raise cleanup_error
          end
        end
      end
      raise primary_error.not_nil! if primary_error
      nil
    end

    private def prepare_parallel_low_cardinality_scan_plans!(
      worker_count : Int,
      retained_mapping_provider : CompactRetainedDataMappingProvider? = nil,
    ) : Array(CompactLowCardinalityStringParallelScanPlan?)
      limit = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      bounds_by_part = Array(ParallelLowCardinalityWorkspaceBounds).new(@entries.size)
      shared_reader_bytes = 0_u64
      max_worker_fixed_bytes = 0_u64
      max_worker_slab_bytes = 0_u64
      max_worker_decode_bytes = 0_u64
      max_worker_mark_bytes = 0_u64

      @entries.each do |entry|
        reader = entry.reader.as?(CompactPartTable) ||
                 raise(UnsupportedFormatError.new("parallel Compact LowCardinality scan requires ordinary Compact parts"))
        bounds = reader.parallel_low_cardinality_scan_workspace_bounds
        bounds_by_part << bounds
        shared_reader_bytes = parallel_workspace_add(shared_reader_bytes, bounds[:shared_reader_bytes])
        max_worker_fixed_bytes = bounds[:worker_fixed_bytes] if bounds[:worker_fixed_bytes] > max_worker_fixed_bytes
        max_worker_slab_bytes = bounds[:worker_slab_bytes] if bounds[:worker_slab_bytes] > max_worker_slab_bytes
        max_worker_decode_bytes = bounds[:worker_decode_bytes] if bounds[:worker_decode_bytes] > max_worker_decode_bytes
        max_worker_mark_bytes = bounds[:worker_mark_bytes] if bounds[:worker_mark_bytes] > max_worker_mark_bytes
      end

      worker_peak = parallel_workspace_add(max_worker_fixed_bytes, max_worker_slab_bytes)
      worker_peak = parallel_workspace_add(worker_peak, max_worker_decode_bytes)
      worker_peak = parallel_workspace_add(worker_peak, max_worker_mark_bytes)
      worker_total = parallel_workspace_multiply(worker_peak, worker_count.to_u64)

      plans = Array(CompactLowCardinalityStringParallelScanPlan?).new(@entries.size, nil)
      retained_plan_bytes = 0_u64
      bounds_by_part.each_with_index do |bounds, part_index|
        live_base = parallel_workspace_add(shared_reader_bytes, retained_plan_bytes)
        available_workspace = if live_base < limit
                                limit - live_base
                              else
                                0_u64
                              end
        if bounds[:build_bytes] > available_workspace
          raise UnsupportedFormatError.new("parallel Compact LowCardinality plan build exceeds the shared workspace limit")
        end

        reader = @entries[part_index].reader.as(CompactPartTable)
        scan_budget = reader.parallel_low_cardinality_scan_transport_budget
        plan = reader.prepare_parallel_low_cardinality_string_scan_plan(
          available_workspace,
          scan_budget,
          bounds,
          retained_mapping_provider,
        )
        retained_plan_bytes = parallel_workspace_add(retained_plan_bytes, plan.retained_workspace_bytes)
        if parallel_workspace_add(shared_reader_bytes, retained_plan_bytes) > limit
          raise UnsupportedFormatError.new("parallel Compact LowCardinality plans exceed the shared workspace limit")
        end
        plans[part_index] = plan
      end

      total_workspace = parallel_workspace_add(shared_reader_bytes, retained_plan_bytes)
      total_workspace = parallel_workspace_add(total_workspace, worker_total)
      if total_workspace > limit
        raise UnsupportedFormatError.new("parallel Compact LowCardinality workers exceed the shared workspace limit")
      end
      plans
    end

    private def parallel_workspace_add(left : UInt64, right : UInt64) : UInt64
      if right > UInt64::MAX - left
        raise UnsupportedFormatError.new("parallel Compact LowCardinality workspace estimate overflows")
      end
      left + right
    end

    private def parallel_workspace_multiply(left : UInt64, right : UInt64) : UInt64
      if left > 0_u64 && right > UInt64::MAX // left
        raise UnsupportedFormatError.new("parallel Compact LowCardinality workspace estimate overflows")
      end
      left * right
    end

    private def parallel_scan_plan(
      worker_count : Int,
      positive_mark_count : Int,
    ) : {Array(ParallelScanMark), Array(Array(Array(Int32)))}
      schedule = [] of ParallelScanMark
      worker_marks = Array(Array(Array(Int32))).new(worker_count) do
        Array(Array(Int32)).new(@entries.size) { [] of Int32 }
      end
      worker_index = 0
      @part_mark_row_counts.each_with_index do |marks, part_index|
        part_row_offset = 0_u64
        marks.each_with_index do |rows, mark_index|
          if rows > 0_u64
            raise CorruptPartError.new("parallel mark partition exceeds its worker count") if worker_index >= worker_count
            worker_marks[worker_index][part_index] << mark_index.to_i32
            schedule << ParallelScanMark.new(part_index.to_i32, mark_index.to_i32, worker_index.to_i32, part_row_offset, rows)
            worker_index += 1
            worker_index = 0 if worker_index == worker_count
          end
          part_row_offset = checked_add_rows(part_row_offset, rows)
        end
        raise CorruptPartError.new("part mark rows differ from the selected row count") unless part_row_offset == @entries[part_index].row_count
      end

      unless schedule.size == positive_mark_count && worker_marks.all? { |parts| parts.any? { |marks| !marks.empty? } }
        raise CorruptPartError.new("parallel mark partition did not cover every worker")
      end
      {schedule, worker_marks}
    end

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def consume_parallel_worker_batches!(
        schedule : Array(ParallelScanMark),
        contexts : Array(Fiber::ExecutionContext::Isolated),
        outputs : Array(Channel(WidePartTableBatch)),
        acknowledgements : Array(Channel(Nil)),
        batch_rows : Int,
        & : WidePartTableBatch, Int32 -> Nil
      ) : Nil
        schedule.each do |mark|
          rows_seen = 0_u64
          output = outputs[mark.worker_index]
          while rows_seen < mark.row_count
            batch = output.receive?
            unless batch
              contexts[mark.worker_index].wait
              raise CorruptPartError.new("parallel worker closed before completing a selected mark")
            end

            emitted_rows = validate_parallel_scan_batch!(batch, mark, rows_seen, batch_rows)
            yield batch, mark.part_index
            acknowledgements[mark.worker_index].send(nil)
            rows_seen = checked_add_rows(rows_seen, emitted_rows)
          end
        end

        # No further acknowledgements are needed: every expected row batch has
        # been consumed. Draining once more detects backend over-emission.
        acknowledgements.each(&.close)
        outputs.each do |output|
          raise CorruptPartError.new("parallel worker left an unconsumed batch") unless output.receive?.nil?
        end
        contexts.each(&.wait)
        nil
      end

      private def start_parallel_worker(
        worker_index : Int,
        part_marks : Array(Array(Int32)),
        part_sources : Array(ParallelScanPartSource),
        scan_image_registry : CompactUInt64ScanImageRegistry,
        wide_scan_image_registry : WideScanImageRegistry,
        advanced_json_plans : Array(CompactStaticJsonAdvancedPartPlan?)?,
        low_cardinality_plans : Array(CompactLowCardinalityStringParallelScanPlan?)?,
        batch_rows : Int,
        output : Channel(WidePartTableBatch),
        acknowledgement : Channel(Nil),
      ) : Fiber::ExecutionContext::Isolated
        name = "crystal-click typed scan worker #{worker_index}"
        Fiber::ExecutionContext::Isolated.new(name) do
          run_parallel_worker(worker_index, part_marks, part_sources, scan_image_registry, wide_scan_image_registry,
            advanced_json_plans, low_cardinality_plans, batch_rows, output, acknowledgement)
        end
      end

      private def run_parallel_worker(
        worker_index : Int,
        part_marks : Array(Array(Int32)),
        part_sources : Array(ParallelScanPartSource),
        scan_image_registry : CompactUInt64ScanImageRegistry,
        wide_scan_image_registry : WideScanImageRegistry,
        advanced_json_plans : Array(CompactStaticJsonAdvancedPartPlan?)?,
        low_cardinality_plans : Array(CompactLowCardinalityStringParallelScanPlan?)?,
        batch_rows : Int,
        output : Channel(WidePartTableBatch),
        acknowledgement : Channel(Nil),
      ) : Nil
        scan_workspace = nil.as(CompactUInt64ScanWorkspace?)
        wide_uint64_workspace = nil.as(WideUInt64ScanWorkspace?)
        part_marks.each_with_index do |marks, part_index|
          next if marks.empty?
          path, compact, transport_budget, scan_context, admitted_reader, admitted_wide_reader, direct_wide_uint64 = part_sources[part_index]
          if compact
            reader = admitted_reader || begin
              budget = transport_budget || raise(CorruptPartError.new("parallel Compact part lost its transport budget"))
              CompactPartTable.open_selected_typed_with_transport_budget([path], @columns, budget, scan_context)
            end
            if low_cardinality_plan = low_cardinality_plans.try(&.[part_index])
              if low_cardinality_plan.direct_uint64_column_count > 0
                scan_context || raise(CorruptPartError.new("parallel Compact LowCardinality UInt64 companions lost their admitted scan context"))
                scan_workspace ||= CompactUInt64ScanWorkspace.new
                image = scan_image_registry.acquire(part_index, low_cardinality_plan.source_info)
                begin
                  reader.scan_typed_mark_indices_with_workspace(
                    marks,
                    batch_rows,
                    scan_workspace,
                    image,
                    low_cardinality_plan: low_cardinality_plan,
                    guard_delivery: false,
                  ) do |batch|
                    send_parallel_batch!(batch, output, acknowledgement)
                  end
                ensure
                  scan_image_registry.release(part_index)
                end
              else
                reader.scan_typed_mark_indices_with_workspace(
                  marks,
                  batch_rows,
                  nil,
                  nil,
                  low_cardinality_plan: low_cardinality_plan,
                  guard_delivery: false,
                ) do |batch|
                  send_parallel_batch!(batch, output, acknowledgement)
                end
              end
            elsif plan = advanced_json_plans.try(&.[part_index])
              reader.scan_shared_advanced_json_mark_indices(marks, batch_rows, plan, guard_delivery: false) do |batch|
                send_parallel_batch!(batch, output, acknowledgement)
              end
            elsif reader.reusable_uint64_scan?
              scan_workspace ||= CompactUInt64ScanWorkspace.new
              if scan_context
                image = scan_image_registry.acquire(part_index)
                begin
                  reader.scan_typed_mark_indices_with_workspace(marks, batch_rows, scan_workspace, image) do |batch|
                    send_parallel_batch!(batch, output, acknowledgement)
                  end
                ensure
                  scan_image_registry.release(part_index)
                end
              else
                reader.scan_typed_mark_indices_with_workspace(marks, batch_rows, scan_workspace) do |batch|
                  send_parallel_batch!(batch, output, acknowledgement)
                end
              end
            else
              reader.scan_typed_mark_indices(marks, batch_rows) do |batch|
                send_parallel_batch!(batch, output, acknowledgement)
              end
            end
          else
            if reader = admitted_wide_reader
              image = wide_scan_image_registry.acquire(part_index)
              begin
                if direct_wide_uint64
                  workspace = wide_uint64_workspace || begin
                    pool = WideUInt64ScanWorkspacePool.global
                    created = pool.try_acquire(worker_index, @columns.size) || WideUInt64ScanWorkspace.new(@columns.size)
                    wide_uint64_workspace = created
                    created
                  end
                  reader.scan_typed_uint64_mark_indices(marks, batch_rows, image, workspace) do |batch|
                    send_parallel_batch!(batch, output, acknowledgement)
                  end
                else
                  reader.scan_typed_mark_indices(marks, batch_rows, image) do |batch|
                    send_parallel_batch!(batch, output, acknowledgement)
                  end
                end
              ensure
                wide_scan_image_registry.release(part_index)
              end
            else
              reader = WidePartTable.open_selected_typed([path], @columns)
              reader.scan_typed_mark_indices(marks, batch_rows) do |batch|
                send_parallel_batch!(batch, output, acknowledgement)
              end
            end
          end
        end
      rescue ex : Channel::ClosedError
        # Closing the acknowledgement channel cancels any outstanding batch.
      ensure
        begin
          # No callback can still observe this worker's borrowed slices after
          # its final acknowledgement or cancellation. The outer scan still
          # joins all contexts before it returns or closes residual mappings.
          if workspace = wide_uint64_workspace
            WideUInt64ScanWorkspacePool.global.release(worker_index, workspace)
          end
        ensure
          output.close
        end
      end

      private def send_parallel_batch!(
        batch : WidePartTableBatch,
        output : Channel(WidePartTableBatch),
        acknowledgement : Channel(Nil),
      ) : Nil
        output.send(batch)
        acknowledgement.receive
        nil
      end
    {% end %}
  end
end

require "./typed_part_table_parallel_nullable_pair_scan"

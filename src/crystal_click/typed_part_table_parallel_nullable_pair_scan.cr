module CrystalClick
  # :nodoc:
  # A caller-ordered group of consecutive positive marks in one part.
  struct CompactNullablePairGroupTask
    getter part_index : Int32
    getter worker_index : Int32
    getter marks : Array(CompactNullablePairMarkSelection)

    def initialize(
      @part_index : Int32,
      @worker_index : Int32,
      @marks : Array(CompactNullablePairMarkSelection),
    )
    end
  end

  class TypedPartTable
    MAX_NULLABLE_PAIR_GROUP_MARKS = 4

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def scan_typed_parallel_nullable_pair(
        worker_count : Int,
        positive_mark_count : Int,
        batch_rows : Int,
        & : WidePartTableBatch -> Nil
      ) : Nil
        workspace_limit = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        part_bounds = Array(CompactNullablePairGroupWorkspaceBounds).new(@entries.size)
        shared_reader_bytes = 0_u64
        callback_batch_bytes = 0_u64
        part_index = 0
        while part_index < @entries.size
          reader = @entries[part_index].reader.as?(CompactPartTable) ||
                   raise(UnsupportedFormatError.new("parallel Compact nullable-pair scan requires ordinary Compact parts"))
          bounds = reader.parallel_nullable_pair_group_scan_bounds ||
                   return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch }
          part_bounds << bounds

          part_shared_bytes = bounds.part_shared_retained_bytes
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch } if part_shared_bytes == UInt64::MAX
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch } if part_shared_bytes > workspace_limit - shared_reader_bytes
          shared_reader_bytes += part_shared_bytes

          part_callback_bytes = reader.parallel_nullable_pair_callback_batch_workspace_bytes
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch } if part_callback_bytes == UInt64::MAX
          callback_batch_bytes = part_callback_bytes if part_callback_bytes > callback_batch_bytes
          part_index += 1
        end

        unless CompactUInt64ScanImage.supports_source_change_guard?
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch }
        end

        coordinator_bytes = parallel_nullable_pair_coordinator_workspace_bytes(worker_count, @entries.size)
        coordinator_bytes = parallel_nullable_pair_plan_add(
          coordinator_bytes,
          parallel_nullable_pair_array_bytes(@entries.size.to_u64, sizeof(CompactNullablePairGroupWorkspaceBounds).to_u64),
        )
        target_group_width = MAX_NULLABLE_PAIR_GROUP_MARKS
        admitted_width = nil.as(Int32?)
        while target_group_width >= 1
          group_width = target_group_width < positive_mark_count ? target_group_width : positive_mark_count
          group_count = parallel_nullable_pair_group_count(part_bounds, group_width)
          if group_count >= worker_count
            plan_bytes = parallel_nullable_pair_group_plan_workspace_bytes(group_count, group_width, worker_count)
            worker_peak_bytes = 0_u64
            part_index = 0
            while part_index < @entries.size
              reader = @entries[part_index].reader.as(CompactPartTable)
              peak = reader.parallel_nullable_pair_group_worker_peak_bytes(group_width, part_bounds[part_index])
              worker_peak_bytes = peak if peak > worker_peak_bytes
              part_index += 1
            end

            total_bytes = parallel_nullable_pair_plan_add(shared_reader_bytes, coordinator_bytes)
            total_bytes = parallel_nullable_pair_plan_add(total_bytes, plan_bytes)
            total_bytes = parallel_nullable_pair_plan_add(total_bytes, callback_batch_bytes)
            total_bytes = parallel_nullable_pair_plan_add(total_bytes,
              parallel_nullable_pair_plan_multiply(worker_peak_bytes, worker_count.to_u64))
            if total_bytes <= workspace_limit
              admitted_width = group_width
              break
            end
          end
          target_group_width //= 2
        end

        width = admitted_width || return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch }
        group_count = parallel_nullable_pair_group_count(part_bounds, width)
        schedule, worker_groups = parallel_nullable_pair_group_plan(worker_count, positive_mark_count, width, group_count)

        part_starts = Array(UInt64).new(@entries.size)
        source_row_offset = 0_u64
        @entries.each do |entry|
          part_starts << source_row_offset
          source_row_offset = checked_add_rows(source_row_offset, entry.row_count)
        end
        raise CorruptPartError.new("source row count mismatch") unless source_row_offset == @total_row_count

        images = Array(CompactUInt64ScanImage?).new(@entries.size, nil)
        primary_error = nil.as(Exception?)

        begin
          @entries.each_with_index do |entry, part_index|
            reader = entry.reader.as?(CompactPartTable) ||
                     raise(CorruptPartError.new("parallel Compact nullable-pair reader changed after admission"))
            context = reader.parallel_nullable_pair_scan_context ||
                      raise(CorruptPartError.new("parallel Compact nullable-pair context changed after admission"))
            images[part_index] = CompactUInt64ScanImage.new(
              context,
              reader.parallel_scan_transport_budget!,
              guard_source_changes: true,
            )
          end

          each_parallel_nullable_pair_group(
            schedule,
            worker_groups,
            images,
            part_bounds,
            batch_rows,
            shared_reader_bytes,
            worker_count,
          ) do |task, result|
            validate_nullable_pair_group!(task, result.marks, result.error)
            result.marks.each_with_index do |decoded_mark, mark_cursor|
              selection = task.marks[mark_cursor]
              public_mark = ParallelScanMark.new(
                task.part_index,
                selection.mark_index,
                task.worker_index,
                selection.part_row_offset,
                selection.row_count,
              )
              rows_seen = 0_u64
              reader = @entries[task.part_index].reader.as(CompactPartTable)
              image = images[task.part_index] ||
                      raise(CorruptPartError.new("parallel Compact nullable-pair image was not opened"))
              reader.emit_parallel_nullable_pair_mark_batches(decoded_mark, batch_rows) do |batch|
                emitted_rows = validate_parallel_scan_batch!(batch, public_mark, rows_seen, batch_rows)
                image.validate_unchanged_source!
                yield rebase_batch!(batch, task.part_index, part_starts[task.part_index])
                rows_seen = checked_add_rows(rows_seen, emitted_rows)
              end
              unless rows_seen == selection.row_count
                raise CorruptPartError.new("parallel nullable-pair worker did not emit a complete public mark")
              end
            end
          end
        rescue ex : Exception
          primary_error = ex
        ensure
          cleanup_error = nil.as(Error?)
          images.each do |image|
            next unless image
            begin
              image.close
            rescue ex : Error
              cleanup_error ||= ex
            end
          end
          if cleanup = cleanup_error
            if error = primary_error
              raise MMapCleanupError.new(error, cleanup)
            else
              raise cleanup
            end
          end
        end

        raise primary_error.not_nil! if primary_error
        nil
      end
    {% end %}

    private def parallel_nullable_pair_group_count(
      part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
      group_width : Int,
    ) : Int
      return 0 if group_width < 1
      total = 0
      part_bounds.each do |bounds|
        positive = bounds.positive_mark_count
        total += positive // group_width
        total += 1 if positive % group_width > 0
      end
      total
    end

    private def parallel_nullable_pair_group_plan_workspace_bytes(
      group_count : Int,
      group_width : Int,
      worker_count : Int,
    ) : UInt64
      groups = group_count.to_u64
      workers = worker_count.to_u64
      width = group_width.to_u64
      task_bytes = sizeof(CompactNullablePairGroupTask).to_u64
      selection_bytes = sizeof(CompactNullablePairMarkSelection).to_u64

      schedule = parallel_nullable_pair_array_bytes(groups, task_bytes)
      worker_outer = parallel_nullable_pair_array_bytes(workers, sizeof(Array(CompactNullablePairGroupTask)).to_u64)
      worker_inner_headers = parallel_nullable_pair_plan_multiply(workers, instance_sizeof(Array(CompactNullablePairGroupTask)).to_u64)
      worker_tasks = parallel_nullable_pair_array_bytes(groups, task_bytes)
      mark_arrays = parallel_nullable_pair_plan_multiply(groups, instance_sizeof(Array(CompactNullablePairMarkSelection)).to_u64)
      mark_slots = parallel_nullable_pair_plan_multiply(parallel_nullable_pair_plan_multiply(groups, width), selection_bytes)

      total = parallel_nullable_pair_plan_add(schedule, worker_outer)
      total = parallel_nullable_pair_plan_add(total, worker_inner_headers)
      total = parallel_nullable_pair_plan_add(total, worker_tasks)
      total = parallel_nullable_pair_plan_add(total, mark_arrays)
      parallel_nullable_pair_plan_add(total, mark_slots)
    rescue ex : Error
      UInt64::MAX
    end

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def parallel_nullable_pair_coordinator_workspace_bytes(worker_count : Int, part_count : Int) : UInt64
        workers = worker_count.to_u64
        parts = part_count.to_u64
        images = parallel_nullable_pair_array_bytes(parts, sizeof(CompactUInt64ScanImage?).to_u64)
        images = parallel_nullable_pair_plan_add(images,
          parallel_nullable_pair_plan_multiply(parts, instance_sizeof(CompactUInt64ScanImage).to_u64))
        outputs = parallel_nullable_pair_array_bytes(workers, sizeof(Channel(CompactNullablePairGroupResult)).to_u64)
        outputs = parallel_nullable_pair_plan_add(outputs,
          parallel_nullable_pair_plan_multiply(workers, instance_sizeof(Channel(CompactNullablePairGroupResult)).to_u64))
        outputs = parallel_nullable_pair_plan_add(outputs,
          parallel_nullable_pair_plan_multiply(workers, sizeof(CompactNullablePairGroupResult).to_u64))
        acknowledgements = parallel_nullable_pair_array_bytes(workers, sizeof(Channel(Nil)).to_u64)
        acknowledgements = parallel_nullable_pair_plan_add(acknowledgements,
          parallel_nullable_pair_plan_multiply(workers, instance_sizeof(Channel(Nil)).to_u64))
        contexts = parallel_nullable_pair_array_bytes(workers, sizeof(Fiber::ExecutionContext::Isolated).to_u64)
        contexts = parallel_nullable_pair_plan_add(contexts,
          parallel_nullable_pair_plan_multiply(workers, instance_sizeof(Fiber::ExecutionContext::Isolated).to_u64))
        total = parallel_nullable_pair_plan_add(images, outputs)
        total = parallel_nullable_pair_plan_add(total, acknowledgements)
        total = parallel_nullable_pair_plan_add(total, contexts)
        starts = parallel_nullable_pair_array_bytes(parts, sizeof(UInt64).to_u64)
        parallel_nullable_pair_plan_add(total, starts)
      rescue ex : Error
        UInt64::MAX
      end
    {% end %}

    private def parallel_nullable_pair_array_bytes(count : UInt64, element_bytes : UInt64) : UInt64
      parallel_nullable_pair_plan_add(
        instance_sizeof(Array(UInt8)).to_u64,
        parallel_nullable_pair_plan_multiply(count, element_bytes),
      )
    end

    private def parallel_nullable_pair_group_plan(
      worker_count : Int,
      positive_mark_count : Int,
      group_width : Int,
      group_count : Int,
    ) : {Array(CompactNullablePairGroupTask), Array(Array(CompactNullablePairGroupTask))}
      schedule = Array(CompactNullablePairGroupTask).new(group_count)
      worker_groups = Array(Array(CompactNullablePairGroupTask)).new(worker_count) do |worker_index|
        count = group_count // worker_count + (worker_index < group_count % worker_count ? 1 : 0)
        Array(CompactNullablePairGroupTask).new(count)
      end
      worker_index = 0
      @part_mark_row_counts.each_with_index do |mark_rows, part_index|
        part_row_offset = 0_u64
        selected_marks = Array(CompactNullablePairMarkSelection).new(group_width)
        mark_rows.each_with_index do |rows, mark_index|
          if rows > 0_u64
            selected_marks << CompactNullablePairMarkSelection.new(mark_index.to_i32, part_row_offset, rows)
            if selected_marks.size == group_width
              task = CompactNullablePairGroupTask.new(part_index.to_i32, worker_index.to_i32, selected_marks)
              schedule << task
              worker_groups[worker_index] << task
              selected_marks = Array(CompactNullablePairMarkSelection).new(group_width)
              worker_index += 1
              worker_index = 0 if worker_index == worker_count
            end
          end
          part_row_offset = checked_add_rows(part_row_offset, rows)
        end
        raise CorruptPartError.new("part mark rows differ from the selected row count") unless part_row_offset == @entries[part_index].row_count
        unless selected_marks.empty?
          task = CompactNullablePairGroupTask.new(part_index.to_i32, worker_index.to_i32, selected_marks)
          schedule << task
          worker_groups[worker_index] << task
          worker_index += 1
          worker_index = 0 if worker_index == worker_count
        end
      end

      unless schedule.size == group_count && schedule.sum(&.marks.size) == positive_mark_count &&
             worker_groups.all? { |groups| !groups.empty? }
        raise CorruptPartError.new("parallel nullable-pair group plan did not cover every worker and mark")
      end
      {schedule, worker_groups}
    end

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def start_parallel_nullable_pair_worker(
        worker_index : Int,
        worker_groups : Array(Array(CompactNullablePairGroupTask)),
        images : Array(CompactUInt64ScanImage?),
        part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
        batch_rows : Int,
        shared_bytes : UInt64,
        output : Channel(CompactNullablePairGroupResult),
        acknowledgement : Channel(Nil),
        worker_snapshot_owners : Array(CompactNullablePairSnapshotImage)? = nil,
      ) : Fiber::ExecutionContext::Isolated
        Fiber::ExecutionContext::Isolated.new("crystal-click nullable-pair group worker #{worker_index}") do
          run_parallel_nullable_pair_worker(
            worker_index,
            worker_groups,
            images,
            part_bounds,
            batch_rows,
            shared_bytes,
            output,
            acknowledgement,
            worker_snapshot_owners,
          )
        end
      end

      private def run_parallel_nullable_pair_worker(
        worker_index : Int,
        worker_groups : Array(Array(CompactNullablePairGroupTask)),
        images : Array(CompactUInt64ScanImage?),
        part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
        batch_rows : Int,
        shared_bytes : UInt64,
        output : Channel(CompactNullablePairGroupResult),
        acknowledgement : Channel(Nil),
        worker_snapshot_owners : Array(CompactNullablePairSnapshotImage)? = nil,
      ) : Nil
        workspace = nil.as(CompactUInt64ScanWorkspace?)
        worker_snapshot_image = nil.as(CompactUInt64ScanImage?)
        active_part_index = -1_i32
        begin
          worker_groups[worker_index].each do |task|
            if active_part_index != task.part_index
              worker_snapshot_image.try(&.close)
              worker_snapshot_image = nil
              workspace.try(&.release_slab!)
              workspace = CompactUInt64ScanWorkspace.new
              active_part_index = task.part_index
              if owners = worker_snapshot_owners
                owner = owners[task.part_index]
                worker_snapshot_image = owner.new_scan_image(false) if owner.worker_local_budget_safe?
              end
            end
            reader = @entries[task.part_index].reader.as(CompactPartTable)
            image = worker_snapshot_image || images[task.part_index] ||
                    raise(CorruptPartError.new("parallel Compact nullable-pair worker lost its scan image"))
            bounds = part_bounds[task.part_index]
            max_decode_bytes = nullable_pair_bound_decode_bytes(bounds.decoder_bytes)
            decoded_marks = Array(CompactNullablePairScanMark).new(task.marks.size)
            group_error = nil.as(Exception?)
            begin
              reader.scan_parallel_nullable_pair_mark_indices(
                task.marks,
                batch_rows,
                workspace.not_nil!,
                image,
                shared_bytes,
                bounds.semantic_mark_limit,
                max_decode_bytes,
              ) { |mark| decoded_marks << mark }
            rescue ex : Exception
              group_error = ex
            end

            result = CompactNullablePairGroupResult.new(decoded_marks, workspace.not_nil!, group_error)
            send_parallel_nullable_pair_group!(result, output, acknowledgement)
            return if group_error
          end
        rescue ex : Channel::ClosedError
          # Closing the acknowledgement channel cancels an outstanding group.
        ensure
          worker_snapshot_image.try(&.close)
          workspace.try(&.release_slab!)
          output.close
        end
        nil
      end

      private def send_parallel_nullable_pair_group!(
        result : CompactNullablePairGroupResult,
        output : Channel(CompactNullablePairGroupResult),
        acknowledgement : Channel(Nil),
      ) : Nil
        output.send(result)
        acknowledgement.receive
        nil
      end

      # Shared result/ACK coordinator for mutable callbacks and private
      # snapshot batches. Route-specific validation and delivery run while the
      # worker holds its decoded group; ACK follows the callback, then any
      # worker decode error is re-raised with the validated prefix preserved.
      private def each_parallel_nullable_pair_group(
        schedule : Array(CompactNullablePairGroupTask),
        worker_groups : Array(Array(CompactNullablePairGroupTask)),
        images : Array(CompactUInt64ScanImage?),
        part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
        batch_rows : Int,
        shared_bytes : UInt64,
        worker_count : Int,
        worker_snapshot_owners : Array(CompactNullablePairSnapshotImage)? = nil,
        & : CompactNullablePairGroupTask, CompactNullablePairGroupResult -> Nil
      ) : Nil
        outputs = Array(Channel(CompactNullablePairGroupResult)).new(worker_count) do
          Channel(CompactNullablePairGroupResult).new(1)
        end
        acknowledgements = Array(Channel(Nil)).new(worker_count) { Channel(Nil).new }
        contexts = Array(Fiber::ExecutionContext::Isolated).new(worker_count)
        primary_error = nil.as(Exception?)

        begin
          worker_count.times do |worker_index|
            contexts << start_parallel_nullable_pair_worker(
              worker_index,
              worker_groups,
              images,
              part_bounds,
              batch_rows,
              shared_bytes,
              outputs[worker_index],
              acknowledgements[worker_index],
              worker_snapshot_owners,
            )
          end

          schedule.each do |task|
            result = outputs[task.worker_index].receive?
            unless result
              contexts[task.worker_index].wait
              raise CorruptPartError.new("parallel nullable-pair worker closed before completing a group")
            end
            unless result.marks.empty? || result.workspace.retained_slab_bytes > 0_u64
              raise CorruptPartError.new("parallel nullable-pair worker returned an unprepared key slab")
            end

            yield task, result
            acknowledgements[task.worker_index].send(nil)
            raise result.error.not_nil! if result.error
          end

          acknowledgements.each(&.close)
          outputs.each do |output|
            raise CorruptPartError.new("parallel nullable-pair worker left an unconsumed group") unless output.receive?.nil?
          end
          contexts.each(&.wait)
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

        raise primary_error.not_nil! if primary_error
        nil
      end
    {% end %}

    private def nullable_pair_bound_decode_bytes(decoder_bytes : UInt64) : UInt64
      parallel_nullable_pair_plan_multiply(decoder_bytes, 2_u64)
    end

    private def parallel_nullable_pair_plan_add(left : UInt64, right : UInt64) : UInt64
      return UInt64::MAX if right > UInt64::MAX - left
      left + right
    end

    private def parallel_nullable_pair_plan_multiply(left : UInt64, right : UInt64) : UInt64
      return UInt64::MAX if left > 0_u64 && right > UInt64::MAX // left
      left * right
    end

    private def nullable_pair_snapshot_persistent_workspace_bytes(
      part_count : Int,
      snapshot_storage_bytes : UInt64,
      shared_reader_bytes : UInt64,
    ) : UInt64
      parts = part_count.to_u64
      retained = parallel_nullable_pair_plan_add(snapshot_storage_bytes, shared_reader_bytes)
      owner_refs = parallel_nullable_pair_array_bytes(
        parts,
        sizeof(Pointer(CompactNullablePairSnapshotImage)).to_u64,
      )
      bounds = parallel_nullable_pair_array_bytes(
        parts,
        sizeof(CompactNullablePairGroupWorkspaceBounds).to_u64,
      )
      retained = parallel_nullable_pair_plan_add(retained, owner_refs)
      retained = parallel_nullable_pair_plan_add(retained, bounds)
      retained = parallel_nullable_pair_plan_add(retained, instance_sizeof(CompactNullablePairSnapshotSession).to_u64)
      parallel_nullable_pair_plan_add(retained, instance_sizeof(TypedPartTable).to_u64)
    rescue ex : Error
      UInt64::MAX
    end

    private def nullable_pair_snapshot_serial_coordinator_workspace_bytes(part_count : Int) : UInt64
      parts = part_count.to_u64
      images = parallel_nullable_pair_array_bytes(parts, sizeof(CompactUInt64ScanImage?).to_u64)
      images = parallel_nullable_pair_plan_add(images,
        parallel_nullable_pair_plan_multiply(parts, instance_sizeof(CompactUInt64ScanImage).to_u64))
      starts = parallel_nullable_pair_array_bytes(parts, sizeof(UInt64).to_u64)
      parallel_nullable_pair_plan_add(images, starts)
    rescue ex : Error
      UInt64::MAX
    end

    private def nullable_pair_snapshot_worker_local_image_workspace_bytes(worker_count : Int) : UInt64
      # Follow the existing logical workspace census: object sizes and held
      # references, without allocator-capacity or RSS estimates.
      per_worker = instance_sizeof(CompactUInt64ScanImage).to_u64
      per_worker = parallel_nullable_pair_plan_add(per_worker, instance_sizeof(CompressedStreamBudget).to_u64)
      per_worker = parallel_nullable_pair_plan_add(per_worker, sizeof(Pointer(CompactUInt64ScanImage)).to_u64)
      per_worker = parallel_nullable_pair_plan_add(per_worker, sizeof(Pointer(CompactNullablePairSnapshotImage)).to_u64)
      parallel_nullable_pair_plan_multiply(worker_count.to_u64, per_worker)
    rescue ex : Error
      UInt64::MAX
    end

    # Scan the captured owners without reopening any source pathname. Bounds
    # are cached by the lexical session; worker-dependent workspace is fully
    # admitted here before scan images, workers, or callbacks are created.
    protected def scan_typed_compact_nullable_pair_snapshot(
      snapshot_owners : Array(CompactNullablePairSnapshotImage),
      part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
      snapshot_storage_bytes : UInt64,
      workers : Int,
      batch_rows : Int,
      & : CompactNullablePairBatch -> Nil
    ) : Nil
      self.class.validate_parallel_workers!(workers)
      validate_batch_rows(batch_rows)
      unless snapshot_owners.size == @entries.size && part_bounds.size == @entries.size
        raise CorruptPartError.new("Compact nullable-pair snapshot session lost its selected parts")
      end

      positive_mark_count = 0
      shared_reader_bytes = 0_u64
      part_bounds.each do |bounds|
        positive_mark_count += bounds.positive_mark_count
        shared_reader_bytes = parallel_nullable_pair_plan_add(
          shared_reader_bytes,
          bounds.part_shared_retained_bytes,
        )
      end
      raise CorruptPartError.new("typed table has no nonempty nullable-pair marks") if positive_mark_count == 0
      effective_workers = workers < positive_mark_count ? workers : positive_mark_count

      {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        if effective_workers > 1
          raise UnsupportedFormatError.new("parallel Compact nullable-pair snapshot scan requires execution contexts")
        end
      {% end %}

      persistent_bytes = nullable_pair_snapshot_persistent_workspace_bytes(
        @entries.size,
        snapshot_storage_bytes,
        shared_reader_bytes,
      )
      callback_batch_bytes = sizeof(CompactNullablePairBatch).to_u64
      workspace_limit = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      coordinator_bytes = {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
                            nullable_pair_snapshot_serial_coordinator_workspace_bytes(@entries.size)
                          {% else %}
                            if effective_workers > 1
                              parallel_nullable_pair_coordinator_workspace_bytes(effective_workers, @entries.size)
                            else
                              nullable_pair_snapshot_serial_coordinator_workspace_bytes(@entries.size)
                            end
                          {% end %}
      coordinator_bytes = parallel_nullable_pair_plan_add(
        coordinator_bytes,
        parallel_nullable_pair_plan_multiply(@entries.size.to_u64, instance_sizeof(CompressedStreamBudget).to_u64),
      )
      target_group_width = MAX_NULLABLE_PAIR_GROUP_MARKS
      admitted_width = nil.as(Int32?)
      admitted_total_bytes = UInt64::MAX
      while target_group_width >= 1
        group_width = target_group_width < positive_mark_count ? target_group_width : positive_mark_count
        group_count = parallel_nullable_pair_group_count(part_bounds, group_width)
        if group_count >= effective_workers
          plan_bytes = parallel_nullable_pair_group_plan_workspace_bytes(group_count, group_width, effective_workers)
          worker_peak_bytes = 0_u64
          @entries.each_with_index do |entry, part_index|
            reader = entry.reader.as?(CompactPartTable) ||
                     raise(CorruptPartError.new("Compact nullable-pair snapshot reader changed after capture"))
            peak = reader.parallel_nullable_pair_group_worker_peak_bytes(group_width, part_bounds[part_index])
            worker_peak_bytes = peak if peak > worker_peak_bytes
          end

          total_bytes = parallel_nullable_pair_plan_add(persistent_bytes, coordinator_bytes)
          total_bytes = parallel_nullable_pair_plan_add(total_bytes, plan_bytes)
          total_bytes = parallel_nullable_pair_plan_add(total_bytes, callback_batch_bytes)
          total_bytes = parallel_nullable_pair_plan_add(
            total_bytes,
            parallel_nullable_pair_plan_multiply(worker_peak_bytes, effective_workers.to_u64),
          )
          if total_bytes <= workspace_limit
            admitted_width = group_width
            admitted_total_bytes = total_bytes
            break
          end
        end
        target_group_width //= 2
      end

      width = admitted_width ||
              raise(BoundsError.new("Compact nullable-pair snapshot and grouped scan exceed their workspace limit"))

      worker_local_budget_images = false
      if effective_workers > 1 && snapshot_owners.any?(&.worker_local_budget_safe?)
        extra_image_bytes = nullable_pair_snapshot_worker_local_image_workspace_bytes(effective_workers)
        if extra_image_bytes <= workspace_limit - admitted_total_bytes
          worker_local_budget_images = true
          admitted_total_bytes = parallel_nullable_pair_plan_add(admitted_total_bytes, extra_image_bytes)
        end
      end

      # The cache is optional and may consume only workspace left after the
      # unchanged normal scan plan has been admitted. Its full slot/entry and
      # maximum decoded-payload bound are reserved before any cache is created.
      cache_reservation_bytes = 0_u64
      snapshot_owners.each do |owner|
        part_cache_bytes = owner.nullable_lane_cache_reservation_bytes
        if part_cache_bytes == UInt64::MAX || part_cache_bytes > UInt64::MAX - cache_reservation_bytes
          cache_reservation_bytes = UInt64::MAX
          break
        end
        cache_reservation_bytes += part_cache_bytes
      end
      if cache_reservation_bytes != UInt64::MAX &&
         cache_reservation_bytes <= workspace_limit - admitted_total_bytes
        snapshot_owners.each(&.enable_nullable_lane_cache!)
        persistent_bytes = parallel_nullable_pair_plan_add(persistent_bytes, cache_reservation_bytes)
      else
        snapshot_owners.each(&.disable_nullable_lane_cache!)
      end

      group_count = parallel_nullable_pair_group_count(part_bounds, width)
      schedule, worker_groups = parallel_nullable_pair_group_plan(
        effective_workers,
        positive_mark_count,
        width,
        group_count,
      )
      part_starts = Array(UInt64).new(@entries.size)
      source_row_offset = 0_u64
      @entries.each do |entry|
        part_starts << source_row_offset
        source_row_offset = checked_add_rows(source_row_offset, entry.row_count)
      end
      raise CorruptPartError.new("source row count mismatch") unless source_row_offset == @total_row_count

      scan_images = Array(CompactUInt64ScanImage?).new(@entries.size, nil)
      primary_error = nil.as(Exception?)
      begin
        snapshot_owners.each_with_index do |owner, part_index|
          reader = @entries[part_index].reader.as?(CompactPartTable) ||
                   raise(CorruptPartError.new("Compact nullable-pair snapshot reader changed after admission"))
          reader.parallel_nullable_pair_scan_context ||
            raise(CorruptPartError.new("Compact nullable-pair context changed after snapshot admission"))
          scan_images[part_index] = owner.new_scan_image(effective_workers > 1)
        end

        if effective_workers == 1
          scan_nullable_pair_snapshot_groups_serial!(
            schedule,
            part_bounds,
            scan_images,
            batch_rows,
            persistent_bytes,
            part_starts,
          ) { |batch| yield batch }
        else
          {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
            raise UnsupportedFormatError.new("parallel Compact nullable-pair snapshot scan requires execution contexts")
          {% else %}
            scan_nullable_pair_snapshot_groups_parallel!(
              schedule,
              worker_groups,
              part_bounds,
              scan_images,
              batch_rows,
              persistent_bytes,
              part_starts,
              effective_workers,
              worker_local_budget_images ? snapshot_owners : nil,
            ) { |batch| yield batch }
          {% end %}
        end
      rescue ex : Exception
        primary_error = ex
      ensure
        cleanup_error = nil.as(Error?)
        scan_images.each do |image|
          next unless image
          begin
            image.close
          rescue ex : Error
            cleanup_error ||= ex
          end
        end
        if cleanup = cleanup_error
          if error = primary_error
            raise MMapCleanupError.new(error, cleanup)
          else
            raise cleanup
          end
        end
      end

      raise primary_error.not_nil! if primary_error
      nil
    end

    private def validate_nullable_pair_group!(
      task : CompactNullablePairGroupTask,
      marks : Array(CompactNullablePairScanMark),
      group_error : Exception?,
    ) : Nil
      if marks.empty?
        raise CorruptPartError.new("Compact nullable-pair snapshot worker returned an empty group") unless group_error
        return nil
      end
      raise CorruptPartError.new("Compact nullable-pair snapshot worker returned too many marks") if marks.size > task.marks.size
      marks.each_with_index do |mark, index|
        selection = task.marks[index]?
        unless selection && mark.mark_index == selection.mark_index &&
               mark.mark_start == selection.part_row_offset && mark.row_count == selection.row_count
          raise CorruptPartError.new("Compact nullable-pair snapshot worker returned marks outside its group")
        end
      end
      if group_error.nil? && marks.size != task.marks.size
        raise CorruptPartError.new("Compact nullable-pair snapshot worker omitted a mark")
      end
      nil
    end

    private def emit_nullable_pair_snapshot_group_batches(
      marks : Array(CompactNullablePairScanMark),
      part_index : Int32,
      part_start : UInt64,
      batch_rows : Int,
      & : CompactNullablePairBatch -> Nil
    ) : Nil
      return nil if marks.empty?
      group_rows = 0_u64
      expected_part_offset = marks.first.mark_start
      expected_key_address = nil.as(UInt64?)
      marks.each do |mark|
        unless mark.row_count == mark.key_values.size.to_u64 &&
               mark.row_count == mark.nullable_values.row_count.to_u64 &&
               mark.row_count > 0_u64 && mark.mark_start == expected_part_offset
          raise CorruptPartError.new("Compact nullable-pair snapshot group is not a contiguous row window")
        end
        key_address = mark.key_values.to_unsafe.address.to_u64
        if expected_key_address && key_address != expected_key_address
          raise CorruptPartError.new("Compact nullable-pair snapshot group key slab is not contiguous")
        end
        key_bytes = parallel_nullable_pair_plan_multiply(mark.row_count, sizeof(UInt64).to_u64)
        if key_bytes > UInt64::MAX - key_address
          raise CorruptPartError.new("Compact nullable-pair snapshot key slab address overflows")
        end
        expected_key_address = key_address + key_bytes
        group_rows = parallel_nullable_pair_plan_add(group_rows, mark.row_count)
        if group_rows == UInt64::MAX || group_rows > Int32::MAX.to_u64
          raise CorruptPartError.new("Compact nullable-pair snapshot group exceeds its in-memory bound")
        end
        expected_part_offset = checked_add_rows(expected_part_offset, mark.row_count)
      end

      cursor = 0_u64
      while cursor < group_rows
        row_count = (group_rows - cursor) < batch_rows.to_u64 ? group_rows - cursor : batch_rows.to_u64
        first_mark = marks.first
        key_pointer = first_mark.key_values.to_unsafe + cursor.to_i
        key_slice = Slice.new(key_pointer, row_count.to_i, read_only: true)
        batch_part_offset = checked_add_rows(first_mark.mark_start, cursor)
        batch_source_offset = checked_add_rows(part_start, batch_part_offset)
        batch = CompactNullablePairBatch.new(
          marks,
          key_slice,
          cursor.to_i32,
          row_count.to_i32,
          part_index,
          batch_part_offset,
          batch_source_offset,
        )
        yield batch
        cursor = checked_add_rows(cursor, row_count)
      end
      nil
    end

    private def scan_nullable_pair_snapshot_groups_serial!(
      schedule : Array(CompactNullablePairGroupTask),
      part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
      images : Array(CompactUInt64ScanImage?),
      batch_rows : Int,
      shared_bytes : UInt64,
      part_starts : Array(UInt64),
      & : CompactNullablePairBatch -> Nil
    ) : Nil
      workspace = CompactUInt64ScanWorkspace.new
      active_part_index = -1_i32
      begin
        schedule.each do |task|
          if active_part_index != task.part_index
            workspace.release_slab!
            workspace = CompactUInt64ScanWorkspace.new
            active_part_index = task.part_index
          end
          reader = @entries[task.part_index].reader.as(CompactPartTable)
          image = images[task.part_index] ||
                  raise(CorruptPartError.new("Compact nullable-pair snapshot image was not opened"))
          bounds = part_bounds[task.part_index]
          decoded_marks = Array(CompactNullablePairScanMark).new(task.marks.size)
          group_error = nil.as(Exception?)
          begin
            reader.scan_parallel_nullable_pair_mark_indices(
              task.marks,
              batch_rows,
              workspace,
              image,
              shared_bytes,
              bounds.semantic_mark_limit,
              nullable_pair_bound_decode_bytes(bounds.decoder_bytes),
            ) { |mark| decoded_marks << mark }
          rescue ex : Exception
            group_error = ex
          end

          validate_nullable_pair_group!(task, decoded_marks, group_error)
          image.validate_unchanged_source!
          emit_nullable_pair_snapshot_group_batches(
            decoded_marks,
            task.part_index,
            part_starts[task.part_index],
            batch_rows,
          ) { |batch| yield batch }
          raise group_error.not_nil! if group_error
        end
      ensure
        workspace.release_slab!
      end
      nil
    end

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def scan_nullable_pair_snapshot_groups_parallel!(
        schedule : Array(CompactNullablePairGroupTask),
        worker_groups : Array(Array(CompactNullablePairGroupTask)),
        part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
        images : Array(CompactUInt64ScanImage?),
        batch_rows : Int,
        shared_bytes : UInt64,
        part_starts : Array(UInt64),
        worker_count : Int,
        worker_snapshot_owners : Array(CompactNullablePairSnapshotImage)? = nil,
        & : CompactNullablePairBatch -> Nil
      ) : Nil
        each_parallel_nullable_pair_group(
          schedule,
          worker_groups,
          images,
          part_bounds,
          batch_rows,
          shared_bytes,
          worker_count,
          worker_snapshot_owners,
        ) do |task, result|
          validate_nullable_pair_group!(task, result.marks, result.error)
          image = images[task.part_index] ||
                  raise(CorruptPartError.new("Compact nullable-pair snapshot image was not opened"))
          image.validate_unchanged_source!
          emit_nullable_pair_snapshot_group_batches(
            result.marks,
            task.part_index,
            part_starts[task.part_index],
            batch_rows,
          ) { |batch| yield batch }
        end
        nil
      end
    {% end %}
  end
end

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
    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      MAX_NULLABLE_PAIR_GROUP_MARKS = 4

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
        coordinator_bytes = parallel_nullable_pair_plan_add(
          coordinator_bytes,
          parallel_nullable_pair_array_bytes(@entries.size.to_u64, sizeof(UInt64).to_u64),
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
        outputs = Array(Channel(CompactNullablePairGroupResult)).new(worker_count) do
          Channel(CompactNullablePairGroupResult).new(1)
        end
        acknowledgements = Array(Channel(Nil)).new(worker_count) do
          Channel(Nil).new
        end
        contexts = Array(Fiber::ExecutionContext::Isolated).new(worker_count)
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

          worker_count.times do |worker_index|
            contexts << start_parallel_nullable_pair_worker(
              worker_index,
              worker_groups,
              images,
              part_bounds,
              batch_rows,
              shared_reader_bytes,
              outputs[worker_index],
              acknowledgements[worker_index],
            )
          end

          schedule.each do |task|
            output = outputs[task.worker_index]
            result = output.receive?
            unless result
              contexts[task.worker_index].wait
              raise CorruptPartError.new("parallel nullable-pair worker closed before completing a group")
            end
            unless result.marks.empty? || result.workspace.retained_slab_bytes > 0_u64
              raise CorruptPartError.new("parallel nullable-pair worker returned an unprepared key slab")
            end

            mark_cursor = 0
            result.marks.each do |decoded_mark|
              selection = task.marks[mark_cursor]?
              unless selection && decoded_mark.mark_index == selection.mark_index &&
                     decoded_mark.mark_start == selection.part_row_offset &&
                     decoded_mark.row_count == selection.row_count
                raise CorruptPartError.new("parallel nullable-pair worker returned marks outside its group")
              end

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
              mark_cursor += 1
            end

            if error = result.error
              acknowledgements[task.worker_index].send(nil)
              raise error
            end
            unless mark_cursor == task.marks.size
              raise CorruptPartError.new("parallel nullable-pair worker omitted a mark from its group")
            end
            acknowledgements[task.worker_index].send(nil)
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
        parallel_nullable_pair_plan_add(total, contexts)
      rescue ex : Error
        UInt64::MAX
      end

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

      private def start_parallel_nullable_pair_worker(
        worker_index : Int,
        worker_groups : Array(Array(CompactNullablePairGroupTask)),
        images : Array(CompactUInt64ScanImage?),
        part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
        batch_rows : Int,
        shared_bytes : UInt64,
        output : Channel(CompactNullablePairGroupResult),
        acknowledgement : Channel(Nil),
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
      ) : Nil
        workspace = nil.as(CompactUInt64ScanWorkspace?)
        active_part_index = -1_i32
        begin
          worker_groups[worker_index].each do |task|
            if active_part_index != task.part_index
              workspace.try(&.release_slab!)
              workspace = CompactUInt64ScanWorkspace.new
              active_part_index = task.part_index
            end
            reader = @entries[task.part_index].reader.as(CompactPartTable)
            image = images[task.part_index] ||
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
    {% end %}
  end
end

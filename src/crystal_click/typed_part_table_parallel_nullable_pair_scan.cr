module CrystalClick
  class TypedPartTable
    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      private def scan_typed_parallel_nullable_pair(
        worker_count : Int,
        positive_mark_count : Int,
        batch_rows : Int,
        & : WidePartTableBatch -> Nil
      ) : Nil
        workspace_limit = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        max_worker_peak_bytes = 0_u64
        shared_reader_bytes = 0_u64
        part_index = 0
        while part_index < @entries.size
          entry = @entries[part_index]
          reader = entry.reader.as?(CompactPartTable) ||
                   raise(UnsupportedFormatError.new("parallel Compact nullable-pair scan requires ordinary Compact parts"))
          peak_bytes = reader.parallel_nullable_pair_worker_peak_bytes
          max_worker_peak_bytes = peak_bytes if peak_bytes > max_worker_peak_bytes
          part_shared_bytes = reader.parallel_nullable_pair_shared_retained_bytes
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch } if part_shared_bytes > workspace_limit - shared_reader_bytes
          shared_reader_bytes += part_shared_bytes
          part_index += 1
        end

        available_worker_bytes = (workspace_limit - shared_reader_bytes) // worker_count.to_u64
        if max_worker_peak_bytes == 0_u64 || max_worker_peak_bytes > available_worker_bytes
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch }
        end

        # The serial path remains available on platforms where source identity
        # cannot be checked against the same-mtime replacement case.
        unless CompactUInt64ScanImage.supports_source_change_guard?
          return scan_typed_with_shared_wide_mmaps(batch_rows) { |batch| yield batch }
        end

        schedule, worker_marks = parallel_scan_plan(worker_count, positive_mark_count)
        part_starts = Array(UInt64).new(@entries.size)
        source_row_offset = 0_u64
        @entries.each do |entry|
          part_starts << source_row_offset
          source_row_offset = checked_add_rows(source_row_offset, entry.row_count)
        end
        raise CorruptPartError.new("source row count mismatch") unless source_row_offset == @total_row_count

        images = Array(CompactUInt64ScanImage?).new(@entries.size, nil)
        outputs = Array(Channel(WidePartTableBatch)).new(worker_count) do
          Channel(WidePartTableBatch).new(1)
        end
        acknowledgements = Array(Channel(Nil)).new(worker_count) do
          Channel(Nil).new
        end
        contexts = [] of Fiber::ExecutionContext::Isolated
        primary_error = nil.as(Exception?)

        begin
          @entries.each_with_index do |entry, part_index|
            reader = entry.reader.as?(CompactPartTable) ||
                     raise(CorruptPartError.new("parallel Compact nullable-pair reader changed after admission"))
            context = reader.parallel_nullable_pair_scan_context ||
                      raise(CorruptPartError.new("parallel Compact nullable-pair context changed after admission"))
            budget = reader.parallel_scan_transport_budget!
            images[part_index] = CompactUInt64ScanImage.new(
              context,
              budget,
              guard_source_changes: true,
            )
          end

          worker_count.times do |worker_index|
            contexts << start_parallel_nullable_pair_worker(
              worker_index,
              worker_marks[worker_index],
              images,
              batch_rows,
              outputs[worker_index],
              acknowledgements[worker_index],
            )
          end

          consume_parallel_worker_batches!(schedule, contexts, outputs, acknowledgements, batch_rows) do |batch, part_index|
            image = images[part_index] ||
                    raise(CorruptPartError.new("parallel Compact nullable-pair image was not opened"))
            image.validate_unchanged_source!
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

      private def start_parallel_nullable_pair_worker(
        worker_index : Int,
        part_marks : Array(Array(Int32)),
        images : Array(CompactUInt64ScanImage?),
        batch_rows : Int,
        output : Channel(WidePartTableBatch),
        acknowledgement : Channel(Nil),
      ) : Fiber::ExecutionContext::Isolated
        name = "crystal-click typed nullable-pair worker #{worker_index}"
        Fiber::ExecutionContext::Isolated.new(name) do
          run_parallel_nullable_pair_worker(part_marks, images, batch_rows, output, acknowledgement)
        end
      end

      private def run_parallel_nullable_pair_worker(
        part_marks : Array(Array(Int32)),
        images : Array(CompactUInt64ScanImage?),
        batch_rows : Int,
        output : Channel(WidePartTableBatch),
        acknowledgement : Channel(Nil),
      ) : Nil
        part_marks.each_with_index do |marks, part_index|
          next if marks.empty?

          reader = @entries[part_index].reader.as(CompactPartTable)
          image = images[part_index] ||
                  raise(CorruptPartError.new("parallel Compact nullable-pair worker lost its scan image"))

          # The pair's decode workspace can retain a part-specific high-water
          # allocation. Scope one workspace per part so the admitted maximum
          # peak remains valid across a worker's ordered part loop.
          workspace = CompactUInt64ScanWorkspace.new
          begin
            reader.scan_parallel_nullable_pair_mark_indices(marks, batch_rows, workspace, image) do |batch|
              send_parallel_batch!(batch, output, acknowledgement)
            end
          ensure
            workspace.release_slab!
          end
        end
      rescue ex : Channel::ClosedError
        # Closing the acknowledgement channel cancels any outstanding batch.
      ensure
        output.close
      end
    {% end %}
  end
end

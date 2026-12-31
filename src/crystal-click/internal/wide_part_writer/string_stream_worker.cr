module CrystalClick
  private record MergeStringFrames, first : Bytes, last : Bytes

  module WidePartWriter
    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      # Do not queue behind another part or grow a pool with the writer count.
      @@string_worker_busy = Atomic(Int32).new(0)

      @@string_worker : StringStreamWorker?

      private def self.string_worker : StringStreamWorker?
        worker = @@string_worker
        return worker if worker && worker.pid == Process.pid

        # Only startup can fall back. No work has been submitted yet.
        begin
          @@string_worker = StringStreamWorker.new
        rescue RuntimeError
          nil
        end
      end

      # :nodoc:
      # Both inputs belong to the merge sink. Only the caller uses its
      # workspace. The first frame has fresh storage owned by this job.
      def self.try_encode_merge_pair(frames : MergeStringFrames, workspace : PartWriterInfrastructure::StreamEncoding::LZ4Workspace, *, compact : Bool = false) : Tuple(Bytes, Bytes)?
        return nil unless @@string_worker_busy.compare_and_set(0, 1)[1]
        begin
          workspace.check_source!(frames.first)
          workspace.check_source!(frames.last)
          return nil unless (worker = string_worker) && worker.dispatch_frame(frames.first, compact)
          begin
            last_frame = PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(frames.last, workspace)
          ensure
            # Never release the lease or replay a job before it has drained.
            # A failure in the earlier frame takes precedence.
            first_frame = worker.drain_frame
          end
          {first_frame, last_frame}
        ensure
          @@string_worker_busy.set(0)
        end
      end

      # Crystal 1.22.3 wraps condition waits in GC.syscall. On Apple
      # silicon with Homebrew libgc 8.2.12, collection during that wait
      # can miss live references in the caller's saved registers. Use
      # the same atomic pthread wait while keeping this thread visible
      # to the collector, including the writer's metadata and paths.
      {% if flag?(:darwin) && flag?(:aarch64) %}
        private class StringStreamCondition < Thread::ConditionVariable
          def wait(mutex : Thread::Mutex) : Nil
            result = LibC.pthread_cond_wait(self, mutex)
            raise RuntimeError.from_os_error("pthread_cond_wait", Errno.new(result)) unless result == 0
          end
        end
      {% else %}
        private alias StringStreamCondition = Thread::ConditionVariable
      {% end %}

      # One-shot handoff. The worker only sees a path after the caller
      # has admitted the live catalog and created the exclusive stage.
      private class PendingStage
        getter worker : StringStreamWorker
        @lock = Thread::Mutex.new
        @ready = StringStreamCondition.new
        @path : String?
        @cancelled = false

        def initialize(@worker : StringStreamWorker)
        end

        def release(path : String) : Nil
          @lock.synchronize do
            @path = path
            @ready.signal
          end
        end

        def cancel : Bool
          @lock.synchronize do
            return false if @path
            @cancelled = true
            @ready.signal
            true
          end
        end

        def await_path : String
          @lock.synchronize do
            until path = @path
              raise IO::Error.new("String stage cancelled") if @cancelled
              @ready.wait(@lock)
            end
            path
          end
        end
      end

      # Delay the first length write so the payload can be compressed
      # before admission finishes. Own it across workspace reuse.
      private class PendingFile
        @file : File?
        @first : Bytes?

        def initialize(@stage : PendingStage, @name : String, @lengths : Bool)
        end

        def write(frame : Bytes) : Nil
          if @lengths && !@first && !@file
            @first = frame.dup
          else
            open_file.write(frame)
          end
        end

        def open_file : File
          if f = @file
            return f
          end
          f = File.open(File.join(@stage.await_path, @name), "wb")
          @file = f
          if first = @first
            f.write(first)
            @first = nil
          end
          f
        end

        def close : Nil
          @file.try &.close
        end
      end

      # An isolated context that opens files owns an event loop. Reuse it
      # across parts so its descriptors stay bounded even on long-lived tables.
      private class StringStreamWorker
        getter pid = Process.pid
        @scratch = LeafStreamWriter::Scratch.new
        @lock = Thread::Mutex.new
        @ready = StringStreamCondition.new
        @finished = StringStreamCondition.new
        private record FrameJob, raw : Bytes, compact : Bool
        private record KeyReadback, stage : String, column : String, keys : Slice(UInt64), rows : Array(UInt64)
        private enum Readback
          Verified
        end

        @pending : Tuple(String | PendingStage, String, Slice(String), Int32) | KeyReadback | FrameJob | Nil
        @stopped : Exception?
        @result : Array(ChecksumRecord) | Exception | Readback | Bytes | Nil

        def initialize
          Fiber::ExecutionContext::Isolated.new("wide-strings") do
            serve
          end
        end

        def dispatch(stage, value_name, values, rows_per_mark) : Bool
          submit({stage, value_name, values, rows_per_mark})
        end

        def dispatch_keys(stage, column, keys, rows) : Bool
          submit(KeyReadback.new(stage, column, keys, rows))
        end

        def dispatch_frame(raw : Bytes, compact : Bool) : Bool
          submit(FrameJob.new(raw, compact))
        end

        private def submit(input) : Bool
          @lock.synchronize do
            # Never mix a new request with an undrained result.
            return false if @stopped || @pending || @result
            @pending = input
            @ready.signal
            true
          end
        end

        # A conservative collector can see stale String pointers in the
        # stack space reused by the next condition wait (observed on ARM64).
        # Clear a bounded local array after the encoder returns. Volatile
        # prevents dead-store removal. Correctness never depends on collection.
        @[NoInline]
        private def clear_transient_stack : Nil
          scratch = uninitialized UInt8[16384]
          Intrinsics.memset(scratch.to_unsafe.as(Void*), 0_u8, LibC::SizeT.new(sizeof(typeof(scratch))), true)
        end

        private def serve : Nil
          loop do
            @lock.synchronize do
              until @pending
                @ready.wait(@lock)
              end
            end
            finish(run_one)
          end
        rescue ex
          # An unexpected loop exit must also wake an accepted insert.
          @lock.synchronize do
            @pending = nil
            @stopped = ex
            @finished.signal
          end
        end

        # The first mark has fresh per-job storage. Use the existing
        # sampled half-size attempt and exact full-size retry.
        private class MergeFrameWorkspace < PartWriterInfrastructure::StreamEncoding::LZ4Workspace
          def initialize(@compact : Bool)
          end

          def compact_record_frame?(raw_size : Int32, full_size : Int32) : Bool
            @compact && raw_size >= (512 << 10) && @storage.size < full_size
          end
        end

        # The single lease excludes redispatch until drain. Keep the input
        # and all per-job locals off the stack frame parked between jobs.
        @[NoInline]
        private def run_one : Array(ChecksumRecord) | Exception | Readback | Bytes
          input = @pending.not_nil!
          if input.is_a?(FrameJob)
            PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(input.raw, MergeFrameWorkspace.new(input.compact))
          elsif input.is_a?(KeyReadback)
            StagedTypedStringPartValidator.validate_keys(input.stage, input.column, input.keys, input.rows)
            Readback::Verified
          else
            begin
              LeafStreamWriter.write_string_streams(*input, pack: true, scratch: @scratch)
            ensure
              @scratch.clear
            end
          end
        rescue ex
          ex
        end

        private def finish(result) : Nil
          clear_transient_stack
          @lock.synchronize do
            @pending = nil
            @result = result
            @finished.signal
          end
        end

        # The isolated worker can finish without running the caller's
        # scheduler. Keep the result and the lease until that handoff.
        def drain : Array(ChecksumRecord) | Exception
          receive_result.as(Array(ChecksumRecord) | Exception)
        end

        def drain_frame : Bytes
          result = receive_result
          raise result if result.is_a?(Exception)
          result.as(Bytes)
        end

        def drain_keys : Nil
          result = receive_result
          raise result if result.is_a?(Exception)
          raise "unexpected key verification result" unless result == Readback::Verified
        end

        private def receive_result
          @lock.synchronize do
            until result = @result || @stopped
              @finished.wait(@lock)
            end
            @result = nil
            result
          end
        end
      end
    {% end %}
  end
end

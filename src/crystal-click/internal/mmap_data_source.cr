module CrystalClick
  class MMapCleanupError < Error
    getter callback_error : Exception
    getter cleanup_error : Error

    def initialize(@callback_error : Exception, @cleanup_error : Error)
      super("mmap cleanup failed after callback error: #{callback_error.message || callback_error.class}; #{cleanup_error.message || cleanup_error.class}")
    end
  end

  # Opens read-only mappings for bounded scan operations.
  module MMapDataSource
    {% if flag?(:unix) %}
      # :nodoc:
      # Scoped ownership for the fresh descriptor used by retained mmap reads.
      # It avoids constructing an IO wrapper while keeping close inside the
      # caller's mapping scope.
      struct ScopedDescriptor
        getter fd : Crystal::System::FileDescriptor::Handle

        def initialize(@fd : Crystal::System::FileDescriptor::Handle)
        end

        def info : File::Info
          Crystal::System::FileDescriptor.system_info(@fd)
        end

        def close : Nil
          if LibC.close(@fd) != 0
            case Errno.value
            when Errno::EINTR, Errno::EINPROGRESS
              # The descriptor may already be closed; do not retry its number.
            else
              raise IO::Error.from_errno("Error closing file")
            end
          end
          nil
        end
      end

      alias OpenDescriptor = IO::FileDescriptor | ScopedDescriptor

      # :nodoc:
      # Map the checked no-follow descriptor for an immutable Compact scan.
      def self.open_mapped_file_without_following(
        path : String, expected_size : Int64, max_size : Int64,
        & : File::Info -> Nil
      ) : MappedFile
        file, opened_info = open_regular_file_without_following(path, expected_size, max_size)
        mapping = nil.as(MappedFile?)
        callback_error = nil.as(Exception?)
        begin
          begin
            yield opened_info
            mapping = map_shared_file(file, expected_size) || raise(CorruptPartError.new("cannot map data file"))
          rescue ex
            callback_error = ex
            raise ex
          ensure
            begin
              file.close
            rescue ex : IO::Error
              cleanup_error = CorruptPartError.new(ex.message || "cannot close mapped data file")
              if original = callback_error
                raise MMapCleanupError.new(original, cleanup_error)
              end
              raise cleanup_error
            end
          end
          mapping.not_nil!
        rescue ex
          if owned = mapping
            begin
              owned.close
            rescue cleanup_error : Error
              raise MMapCleanupError.new(ex, cleanup_error)
            end
          end
          raise ex
        end
      end

      private struct NativeBackend
        def map(file : OpenDescriptor, size : UInt64, offset : Int64) : Pointer(Void)
          {% if flag?(:read_rows_profile) %}
            started = Time.instant
          {% end %}
          pointer = LibC.mmap(nil, size, LibC::PROT_READ, LibC::MAP_PRIVATE, file.fd, offset)
          {% if flag?(:read_rows_profile) %}
            finished = Time.instant
            if worker = ReadRowsProfile.current_worker?
              worker.add_mapping(ReadRowsProfile.elapsed_ns_between(started, finished), size, pointer != LibC::MAP_FAILED)
            end
          {% end %}
          pointer
        end

        def unmap(file : OpenDescriptor, pointer : Pointer(Void), size : UInt64) : Int32
          {% if flag?(:read_rows_profile) %}
            started = Time.instant
          {% end %}
          result = LibC.munmap(pointer, size)
          {% if flag?(:read_rows_profile) %}
            finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_unmapping(ReadRowsProfile.elapsed_ns_between(started, finished))
          {% end %}
          result
        end
      end

      # :nodoc:
      # Explicit owner for callers that retain a read-only mapping across
      # scans or share it among isolated workers. The file descriptor is
      # closed after mmap succeeds. The owner closes the mapping after users
      # finish. By default mappings are private. A shared mapping exposes
      # writes to the same file through the read-only view.
      class MappedFile
        getter bytes : Bytes

        @pointer : Pointer(Void)
        @size : UInt64
        @closed : Bool

        def initialize(pointer : Pointer(Void), size : UInt64)
          @pointer = pointer
          @size = size
          @closed = false
          @bytes = Bytes.new(pointer.as(UInt8*), size.to_i, read_only: true)
        end

        def close : Nil
          return nil if @closed
          @closed = true
          {% if flag?(:read_rows_profile) %}
            started = Time.instant
          {% end %}
          result = LibC.munmap(@pointer, @size)
          {% if flag?(:read_rows_profile) %}
            finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_unmapping(ReadRowsProfile.elapsed_ns_between(started, finished))
          {% end %}
          if result != 0
            raise CorruptPartError.new("cannot unmap data file")
          end
          nil
        end
      end

      def self.open_mapped_file(path : String, expected_size : Int64, max_size : Int64, shared : Bool = false) : MappedFile
        open_mapped_file(path, expected_size, max_size, shared: shared) { |_info| nil }
      end

      # Yields the identity of the opened descriptor before mmap. Callers that
      # bind a mapping to an earlier authenticated source can reject a path
      # replacement before any mapped bytes are exposed.
      def self.open_mapped_file(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        shared : Bool = false,
        & : File::Info -> Nil
      ) : MappedFile
        file, opened_info = open_regular_file(path, expected_size, max_size)

        pointer = Pointer(Void).null
        mapped_size = 0_u64
        mapped = false
        begin
          yield opened_info
          if expected_size > Int32::MAX
            raise CorruptPartError.new("data file exceeds supported in-memory domain")
          end
          size = expected_size.to_u64
          flags = shared ? LibC::MAP_SHARED : LibC::MAP_PRIVATE
          {% if flag?(:read_rows_profile) %}
            started = Time.instant
          {% end %}
          pointer = LibC.mmap(nil, size, LibC::PROT_READ, flags, file.fd, 0_i64)
          {% if flag?(:read_rows_profile) %}
            finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_mapping(ReadRowsProfile.elapsed_ns_between(started, finished), size, pointer != LibC::MAP_FAILED)
          {% end %}
          raise CorruptPartError.new("cannot map data file") if pointer == LibC::MAP_FAILED
          mapped_size = size
          mapped = true

          begin
            file.close
          rescue ex : IO::Error
            cleanup_error = nil.as(Error?)
            if LibC.munmap(pointer, size) != 0
              cleanup_error = CorruptPartError.new("cannot unmap data file after descriptor-close failure")
            end
            mapped = false
            close_error = CorruptPartError.new(ex.message || "cannot close mapped data file")
            if cleanup = cleanup_error
              raise MMapCleanupError.new(close_error, cleanup)
            end
            raise close_error
          end

          MappedFile.new(pointer, size)
        rescue ex
          if mapped && LibC.munmap(pointer, mapped_size) != 0
            raise MMapCleanupError.new(ex, CorruptPartError.new("cannot unmap data file after mapping failure"))
          end
          raise ex
        ensure
          file.close unless file.closed?
        end
      end

      def self.with_file(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
        & : Bytes ->
      ) : Nil
        with_file_using_backend(path, expected_size, max_size, NativeBackend.new, retained_mapping_cache) do |bytes|
          yield bytes
        end
      end

      # Map the exact already-opened read descriptor as shared pages. The caller
      # owns the returned mapping and the File remains open until its normal
      # with_file ensure closes it.
      # :nodoc:
      def self.map_shared_file(file : File, expected_size : Int64) : MappedFile?
        map_shared_file_fd(file.fd, expected_size)
      end

      # :nodoc:
      def self.map_shared_file(file : OpenDescriptor, expected_size : Int64) : MappedFile?
        map_shared_file_fd(file.fd, expected_size)
      end

      private def self.map_shared_file_fd(fd : Crystal::System::FileDescriptor::Handle, expected_size : Int64) : MappedFile?
        if expected_size <= 0 || expected_size > Int32::MAX
          raise CorruptPartError.new("data file exceeds supported in-memory domain")
        end
        size = expected_size.to_u64
        {% if flag?(:read_rows_profile) %}
          map_started = Time.instant
        {% end %}
        pointer = LibC.mmap(nil, size, LibC::PROT_READ, LibC::MAP_SHARED, fd, 0_i64)
        {% if flag?(:read_rows_profile) %}
          map_finished = Time.instant
          ReadRowsProfile.current_worker?.try &.add_mapping(
            ReadRowsProfile.elapsed_ns_between(map_started, map_finished),
            size,
            pointer != LibC::MAP_FAILED,
          )
        {% end %}
        return nil if pointer == LibC::MAP_FAILED
        MappedFile.new(pointer, size)
      end

      # Internal/test-only backend injection. Mapped bytes remain callback-scoped.
      private def self.with_file_using_backend(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        backend : NativeBackend,
        retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
        & : Bytes ->
      ) : Nil
        if cache = retained_mapping_cache
          file, opened_info = open_regular_file_without_following(path, expected_size, max_size)
          with_opened_file(file, opened_info, path, expected_size, backend, cache) { |bytes| yield bytes }
        else
          file, opened_info = open_regular_file(path, expected_size, max_size)
          with_opened_file(file, opened_info, path, expected_size, backend, nil) { |bytes| yield bytes }
        end
      end

      private def self.with_file_using_backend(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        backend,
        retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
        & : Bytes ->
      ) : Nil
        file, opened_info = open_regular_file(path, expected_size, max_size)
        with_opened_file(file, opened_info, path, expected_size, backend, retained_mapping_cache) { |bytes| yield bytes }
      end

      private def self.with_opened_file(
        file : T,
        opened_info : File::Info,
        path : String,
        expected_size : Int64,
        backend,
        retained_mapping_cache : CompactRetainedDataMappingCache?,
        & : Bytes ->
      ) : Nil forall T
        begin
          if cache = retained_mapping_cache
            if cached = cache.checked_or_create(path, expected_size, file, opened_info)
              yield cached
              return nil
            end
          end

          size = expected_size.to_u64
          pointer = backend.map(file, size, 0_i64)
          raise CorruptPartError.new("cannot map data file") if pointer == LibC::MAP_FAILED

          callback_error : Exception? = nil
          begin
            bytes = Bytes.new(pointer.as(UInt8*), expected_size.to_i, read_only: true)
            yield bytes
          rescue ex
            callback_error = ex
            raise ex
          ensure
            if backend.unmap(file, pointer, size) != 0
              cleanup_error = CorruptPartError.new("cannot unmap data file")
              if callback_error.nil?
                raise cleanup_error
              else
                raise MMapCleanupError.new(callback_error.not_nil!, cleanup_error)
              end
            end
          end
        ensure
          {% if flag?(:read_rows_profile) %}
            close_started = Time.instant
          {% end %}
          file.close
          {% if flag?(:read_rows_profile) %}
            close_finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_file_close(ReadRowsProfile.elapsed_ns_between(close_started, close_finished))
          {% end %}
        end
      end

      private def self.open_regular_file(path : String, expected_size : Int64, max_size : Int64) : {File, File::Info}
        open_regular_file(path, expected_size, max_size) { File.open(path, "rb") }
      end

      private def self.open_regular_file_without_following(
        path : String,
        expected_size : Int64,
        max_size : Int64,
      ) : {ScopedDescriptor, File::Info}
        open_regular_file(path, expected_size, max_size) { open_descriptor_without_following(path) }
      end

      private def self.open_regular_file(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        &block : -> T
      ) : {T, File::Info} forall T
        validate_file_size_request!(expected_size, max_size)

        file = begin
          {% if flag?(:read_rows_profile) %}
            open_started = Time.instant
          {% end %}
          opened = yield
          {% if flag?(:read_rows_profile) %}
            open_finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_file_open(ReadRowsProfile.elapsed_ns_between(open_started, open_finished))
          {% end %}
          opened
        rescue ex : IO::Error
          raise CorruptPartError.new(ex.message || "cannot open data file")
        end

        begin
          info = opened_regular_file_info(file, expected_size, max_size)
          {file, info}
        rescue ex
          file.close
          raise ex
        end
      end

      private def self.validate_file_size_request!(expected_size : Int64, max_size : Int64) : Nil
        raise CorruptPartError.new("data file size is invalid") if expected_size <= 0 || expected_size > max_size
      end

      private def self.opened_regular_file_info(
        file : OpenDescriptor,
        expected_size : Int64,
        max_size : Int64,
      ) : File::Info
        info = begin
          {% if flag?(:read_rows_profile) %}
            stat_started = Time.instant
          {% end %}
          result = file.info
          {% if flag?(:read_rows_profile) %}
            stat_finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_file_stat(ReadRowsProfile.elapsed_ns_between(stat_started, stat_finished))
          {% end %}
          result
        rescue ex : IO::Error
          raise CorruptPartError.new(ex.message || "cannot stat data file")
        end
        raise CorruptPartError.new("data file is not a regular file") unless info.file?
        actual_size = info.size
        raise CorruptPartError.new("data file size changed") unless actual_size == expected_size
        raise CorruptPartError.new("data file size is invalid") if actual_size <= 0 || actual_size > max_size
        info
      end

      private def self.open_descriptor_without_following(path : String) : ScopedDescriptor
        flags = LibC::O_RDONLY | LibC::O_NOFOLLOW | LibC::O_NONBLOCK
        case result = Crystal::EventLoop.current.open(path, flags, File::Permissions.new(0), true)
        in Tuple(Crystal::System::FileDescriptor::Handle, Bool)
          ScopedDescriptor.new(result[0])
        in Errno
          raise File::Error.from_os_error("Error opening file with mode 'rb'", result, file: path)
        end
      end
    {% else %}
      alias OpenDescriptor = File

      class MappedFile
        getter bytes : Bytes

        private def initialize(@bytes : Bytes)
        end

        def close : Nil
          nil
        end
      end

      def self.open_mapped_file(path : String, expected_size : Int64, max_size : Int64, shared : Bool = false) : MappedFile
        raise UnsupportedFormatError.new("mmap data source is unsupported on this platform")
      end

      def self.open_mapped_file(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        shared : Bool = false,
        & : File::Info -> Nil
      ) : MappedFile
        raise UnsupportedFormatError.new("mmap data source is unsupported on this platform")
      end

      def self.with_file(
        path : String,
        expected_size : Int64,
        max_size : Int64,
        retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
        & : Bytes ->
      ) : Nil
        raise UnsupportedFormatError.new("mmap data source is unsupported on this platform")
      end

      # :nodoc:
      def self.map_shared_file(file : File, expected_size : Int64) : MappedFile?
        nil
      end
    {% end %}
  end
end

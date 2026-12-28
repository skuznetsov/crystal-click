module CrystalClick
  class WidePart
    # Reuse the admitted schema, marks and one read-only mapping of an
    # **immutable, offline** Wide part for the lifetime of the block on Unix.
    # Select one direct Int, UInt (8/16/32/64) or Float (32/64) column.
    #
    # ```
    # CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
    #   values = Slice(UInt64).new(reader.row_count.to_i)
    #   reader.read_numeric_mark_range_into("value", 0, reader.mark_count, values)
    #   reader.read_numeric_mark_range("value", 0, 1, UInt64)
    # end
    # ```
    #
    # Keep the entire directory immutable, including during admission.
    # Never race a writer or truncate a mapped file. File identity checks
    # catch ordinary changes between reads but cannot synchronize writers.
    # Each read verifies the compressed frames it touches, without verifying
    # whole-file hashes in checksums.txt. Reopen after any source change.
    # Repeated ranges can retain up to 1 MiB of decoded data and 128 KiB
    # of additional encoded bytes privately until invalidation or block exit.
    # Each hit compares the entire live frame to a checksum-verified copy.
    # Only the calling fiber may read. The block result can own values,
    # but the reader itself expires on every block exit, including errors.
    def self.open_reusable_numeric(path : String, column : String, & : ReusableNumericReader -> T) : T forall T
      # Anchor relative names to the opening directory, but let the kernel
      # interpret ".." after a symlink. Strip trailing separators so lstat
      # still sees a symlink at the final component.
      path = path.rstrip('/')
      raise InvalidPartError.new("expected a Wide part directory") if path.empty?
      path = File.join(Dir.current, path) unless Path[path].absolute?
      source = ReuseSource.new(path)
      reader = begin
        metadata = WidePartSharedPrimitiveNumericMetadata.try_open(path, [column]) ||
                   raise UnsupportedFormatError.new("reuse requires a direct primitive numeric column")
        new(path, column, :typed, verify_data_checksums: true,
          shared_primitive_metadata: metadata, reuse_source: source)
      rescue ex : IO::Error
        raise InvalidPartError.new(ex.message || "cannot read part")
      end
      image = WideScanImage.open_bound(reader.data_path, source.data_info(reader.data_path))
      primary = nil.as(Exception?)
      begin
        source.with_directory do
          source.validate!
          yield ReusableNumericReader.new(reader, image, source)
        end
      rescue ex
        primary = ex
        raise ex
      ensure
        source.invalidate!
        begin
          image.close
        rescue cleanup : Error
          if original = primary
            raise MMapCleanupError.new(original, cleanup)
          end
          raise cleanup
        end
      end
    end

    {% if flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64)) || flag?(:darwin) && flag?(:aarch64) %}
      private lib DirectoryStatus
        fun fstatat(fd : LibC::Int, path : LibC::Char*, stat : LibC::Stat*, flags : LibC::Int) : LibC::Int
      end
    {% end %}

    # One admitted numeric stream per reader. Own both representations,
    # never a view of the mapping or caller storage.
    # Entry limits also bound overhead for streams with many tiny frames.
    private class ReuseFrames
      MAX_ENTRIES = 32
      MAX_ENCODED = 128 * 1024
      MAX_DECODED = 1024 * 1024

      @frames = {} of Int64 => Tuple(Bytes, CompressedBlock::Frame)
      property admitting = false
      @encoded = 0
      @decoded = 0

      # Exact equality to a privately checksum-verified frame proves that
      # the live checksum, header and payload are all still valid. Recheck
      # mismatches to distinguish corruption from a valid replacement.
      def lookup(data : Bytes, offset : Int64, &) : CompressedBlock::Frame?
        if entry = @frames[offset]?
          encoded, frame = entry
          if offset >= 0 && offset <= data.size.to_i64 - encoded.size && data[offset.to_i, encoded.size] == encoded
            return frame
          end
          raise CorruptPartError.new("compressed frame checksum mismatch") unless yield
          raise CorruptPartError.new("reusable Wide frame changed")
        end
      end

      def remember(data : Bytes, offset : Int64, frame : CompressedBlock::Frame, &) : Nil
        return unless admitting
        length = (frame.end_offset - offset).to_i
        size = frame.output.size
        return if @frames.size >= MAX_ENTRIES || size > MAX_DECODED - @decoded
        # Literal frames can store their decoded bytes once. Prove the
        # suffix equality instead of assuming a codec or writer layout.
        # Charge shared bytes to the decoded budget and the rest to encoded.
        encoded = data[offset.to_i, length]
        shared = length >= CompressedBlock::FRAME_HEADER_SIZE + size && encoded[length - size, size] == frame.output
        extra = shared ? length - size : length
        return if extra > MAX_ENCODED - @encoded
        # Verify the owned snapshot itself before using it as a witness.
        copy = encoded.dup
        raise CorruptPartError.new("compressed frame checksum mismatch") unless yield copy
        output = shared ? copy[extra, size] : frame.output.dup
        @frames[offset] = {copy, CompressedBlock::Frame.new(frame.end_offset, output)}
        @encoded += extra
        @decoded += size
      end
    end

    # The directory stamp guards the name set, including absent optional
    # metadata, alternate stream names and competing mark extensions.
    # Capture the actual resolved pair before the reader parses its marks.
    private class ReuseSource
      @directory : PartScanSourceStamp
      @sources = {} of String => PartScanSourceStamp
      @children = [] of Tuple(String, PartScanSourceStamp)
      @directory_fd : Int32?
      @owner = Fiber.current
      @valid = true
      @last_range : Tuple(Mark, Mark)?
      @repeats = 0
      @frames : ReuseFrames?

      def initialize(@path : String)
        @directory = directory_stamp
        {"columns.txt", "count.txt", "default_compression_codec.txt", "columns_substreams.txt"}.each do |name|
          file = File.join(@path, name)
          next if name == "columns_substreams.txt" && !File.info?(file, follow_symlinks: false)
          @sources[file] = file_stamp(file)
        end
      end

      def watch_stream(data : String, marks : String) : Nil
        @sources[marks] = file_stamp(marks)
        @sources[data] = file_stamp(data)
      end

      def data_info(path : String) : File::Info
        @sources.fetch(path) { raise CorruptPartError.new("unbound Wide data path") }.info
      end

      # Keep resolving the part path on every read. Only direct children
      # can use the shorter lookup relative to this verified directory.
      def with_directory(&)
        {% if flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64)) || flag?(:darwin) && flag?(:aarch64) %}
          @sources.each do |path, stamp|
            name = File.basename(path)
            return yield unless path == File.join(@path, name)
            @children << {name, stamp}
          end
          flags = LibC::O_RDONLY | LibC::O_NOFOLLOW | LibC::O_NONBLOCK | LibC::O_CLOEXEC
          fd = LibC.open(@path, flags)
          # Preserve the path-based guard on search-only directories or
          # when no extra descriptor is available.
          return yield if fd < 0
          primary = nil.as(Exception?)
          begin
            unless LibC.fstat(fd, out stat) == 0 && @directory.matches?(
                     PartScanSourceStamp.from_stat(stat, directory: true, label: "Wide part"))
              raise CorruptPartError.new("reusable Wide source changed")
            end
            @directory_fd = fd
            yield
          rescue ex
            primary = ex
            raise ex
          ensure
            @directory_fd = nil
            begin
              MMapDataSource::ScopedDescriptor.new(fd).close
            rescue ex : IO::Error
              cleanup = CorruptPartError.new(ex.message || "cannot close Wide part directory")
              if original = primary
                raise MMapCleanupError.new(original, cleanup)
              end
              raise cleanup
            end
          end
        {% else %}
          yield
        {% end %}
      end

      # Avoid retaining decoded data for one-off or sequential scans.
      # Admit after three consecutive visits to the same range.
      def frames_for(first : Mark, last : Mark) : ReuseFrames?
        if @last_range == {first, last}
          @repeats += 1 if @repeats < 2
          @frames ||= ReuseFrames.new if @repeats == 2
        else
          @last_range = {first, last}
          @repeats = 0
        end
        @frames.try &.admitting = (@repeats == 2)
        @frames
      end

      def invalidate! : Nil
        @valid = false
        @frames = nil
      end

      def check_open! : Nil
        raise ArgumentError.new("reusable Wide reader belongs to a different fiber") unless @owner.same?(Fiber.current)
        raise CorruptPartError.new("reusable Wide reader is closed or invalid") unless @valid
      end

      def validate! : Nil
        check_open!
        unless @directory.matches?(directory_stamp) && files_match?
          raise CorruptPartError.new("reusable Wide source changed")
        end
      end

      def checked_read(&)
        validate!
        yield
      rescue ex : CorruptPartError
        invalidate!
        raise ex
      end

      private def files_match? : Bool
        {% if flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64)) || flag?(:darwin) && flag?(:aarch64) %}
          if fd = @directory_fd
            return @children.all? do |name, stamp|
              DirectoryStatus.fstatat(fd, name, out stat, LibC::AT_SYMLINK_NOFOLLOW) == 0 &&
                stamp.matches?(PartScanSourceStamp.from_stat(stat, label: "Wide source file"))
            end
          end
        {% end %}
        @sources.all? { |path, stamp| stamp.matches?(file_stamp(path)) }
      end

      private def directory_stamp
        PartScanSourceStamp.read(@path, directory: true, label: "Wide part")
      end

      private def file_stamp(path)
        PartScanSourceStamp.read(path, label: "Wide source file")
      end
    end

    # A scoped, single-fiber numeric reader. Obtain it from
    # `WidePart.open_reusable_numeric`. It exposes no mapped slices.
    class ReusableNumericReader
      # :nodoc:
      def initialize(@reader : WidePart, @image : WideScanImage, @source : ReuseSource)
      end

      # Number of rows across all marks.
      def row_count : UInt64
        @source.check_open!
        @reader.row_count
      end

      # Exact ClickHouse scalar type of the admitted stream.
      def column_type : String
        @source.check_open!
        @reader.column_type
      end

      # Number of data marks, excluding the end sentinel.
      def mark_count : Int32
        @source.check_open!
        @reader.mark_count
      end

      # An independent copy of the row count for each mark.
      def mark_row_counts : Array(UInt64)
        @source.check_open!
        @reader.mark_row_counts
      end

      # Read a nonempty, zero-based range into an independent array.
      # Source drift or a corrupt frame permanently invalidates this reader.
      def read_numeric_mark_range(column : String, first_mark : Int, mark_count : Int, type : T.class) : Array(T) forall T
        @source.checked_read do
          @reader.read_numeric_mark_range(column, first_mark, mark_count, type, @image)
        end
      end

      # Fill an exact-size, writable, caller-owned slice. Discard its
      # contents on error. No destination reference survives the call.
      def read_numeric_mark_range_into(column : String, first_mark : Int, mark_count : Int, destination : Slice(T)) : Nil forall T
        @source.checked_read do
          @reader.read_numeric_mark_range_into(column, first_mark, mark_count, destination, @image)
        end
      end
    end
  end
end

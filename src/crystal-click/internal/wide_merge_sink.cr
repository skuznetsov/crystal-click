module CrystalClick
  # Writes a UInt64/String Wide part from a sorted row stream without retaining
  # completed marks or part-sized buffers. A mark holds at most 16 MiB of
  # String bytes. One reusable output frame also covers literal expansion.
  class WideMergeSink
    MAX_STRING_GRANULE_BYTES = 16 * 1024 * 1024
    MAX_ROWS_PER_MARK        = 65_536
    MAX_COLUMN_NAME_BYTES    =    128

    SERIALIZATION_METADATA = %({"columns":[],"propagate_types_serialization_versions_to_nested_types":true,"types_serialization_versions":{"string":1},"version":1})
    CODEC_METADATA         = "CODEC(LZ4)"

    getter rows : UInt64

    private RELATIVE_IO = {{ (flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64))) || (flag?(:darwin) && flag?(:aarch64)) }}
    {% if RELATIVE_IO %}
      private lib DirectoryIO
        fun openat(fd : LibC::Int, name : LibC::Char*, flags : LibC::Int, ...) : LibC::Int
      end
    {% end %}

    # :nodoc:
    # Carry the identity of this particular stage through verification,
    # publication and error cleanup. Never cache file contents here.
    struct Stage
      getter path : String
      @identity : File::Info

      def initialize(path : String)
        @path = File.expand_path(path)
        info = File.info?(path, follow_symlinks: false)
        raise ArgumentError.new("stage must be a non-symlink directory") unless info && info.directory?
        @identity = info
        if @path != path && !current?
          raise ArgumentError.new("Wide merge stage path resolves to a different directory")
        end
      end

      def current? : Bool
        info = File.info?(@path, follow_symlinks: false)
        !!(info && info.directory? && info.same_file?(@identity))
      end

      # An empty directory proves absence for the entire preflight. On a
      # nonempty stage retain the individual no-follow checks, including
      # filesystem-specific aliases. Unix creation is independently exclusive.
      def with_directory(&)
        {% if RELATIVE_IO %}
          handle = Crystal::System::Dir.open(@path)
          begin
            fd = LibC.dirfd(handle)
            unless fd >= 0 && Crystal::System::Dir.info(handle, @path).same_file?(@identity)
              raise ArgumentError.new("Wide merge stage changed while opening")
            end
            empty = true
            while name = Crystal::System::Dir.next(handle, @path)
              next if name == "." || name == ".."
              empty = false
              break
            end
            yield fd, empty
          ensure
            Crystal::System::Dir.close(handle, @path)
          end
        {% else %}
          yield -1, false
        {% end %}
      end
    end

    @stage : String
    @stage_fd : Int32
    @key_name : String
    @value_name : String
    @key_base : String
    @size_base : String
    @value_base : String
    @rows_per_mark : Int32
    @key_data_file : IO::FileDescriptor?
    @key_marks_file : IO::FileDescriptor?
    @size_data_file : IO::FileDescriptor?
    @size_marks_file : IO::FileDescriptor?
    @value_data_file : IO::FileDescriptor?
    @value_marks_file : IO::FileDescriptor?
    @primary_index_file : IO::FileDescriptor?
    @files : Array(IO::FileDescriptor)

    @key_data_hash : CityHashV1::FileHasher
    @key_raw_hash : CityHashV1::FileHasher
    @key_marks_hash : CityHashV1::FileHasher
    @size_data_hash : CityHashV1::FileHasher
    @size_raw_hash : CityHashV1::FileHasher
    @size_marks_hash : CityHashV1::FileHasher
    @value_data_hash : CityHashV1::FileHasher
    @value_raw_hash : CityHashV1::FileHasher
    @value_marks_hash : CityHashV1::FileHasher
    @primary_index_hash : CityHashV1::FileHasher

    @frame_workspace = PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    @key_raw : Bytes
    @size_raw : Bytes
    @value_raw : Bytes
    @mark_scratch : Bytes
    @index_scratch : Bytes

    @rows : UInt64
    @rows_in_mark : Int32
    @mark_count : UInt64
    @value_bytes_in_mark : Int32
    @key_data_size : UInt64
    @size_data_size : UInt64
    @value_data_size : UInt64
    @key_raw_size : UInt64
    @size_raw_size : UInt64
    @value_raw_size : UInt64
    @primary_index_size : UInt64
    @first_key_in_mark : UInt64?
    @last_key : UInt64?
    @closed : Bool
    @finished : Bool

    private def initialize(
      @stage : String,
      @stage_fd : Int32,
      bases : Tuple(String, String, String),
      @key_name : String,
      @value_name : String,
      @rows_per_mark : Int32,
    )
      @key_base, @size_base, @value_base = bases
      @files = Array(IO::FileDescriptor).new(7)
      @key_data_file = nil
      @key_marks_file = nil
      @size_data_file = nil
      @size_marks_file = nil
      @value_data_file = nil
      @value_marks_file = nil
      @primary_index_file = nil
      @rows = 0_u64
      @rows_in_mark = 0
      @mark_count = 0_u64
      @value_bytes_in_mark = 0
      @key_data_size = 0_u64
      @size_data_size = 0_u64
      @value_data_size = 0_u64
      @key_raw_size = 0_u64
      @size_raw_size = 0_u64
      @value_raw_size = 0_u64
      @primary_index_size = 0_u64
      @first_key_in_mark = nil
      @last_key = nil
      @closed = false
      @finished = false

      @key_data_hash = CityHashV1::FileHasher.new
      @key_raw_hash = CityHashV1::FileHasher.new
      @key_marks_hash = CityHashV1::FileHasher.new
      @size_data_hash = CityHashV1::FileHasher.new
      @size_raw_hash = CityHashV1::FileHasher.new
      @size_marks_hash = CityHashV1::FileHasher.new
      @value_data_hash = CityHashV1::FileHasher.new
      @value_raw_hash = CityHashV1::FileHasher.new
      @value_marks_hash = CityHashV1::FileHasher.new
      @primary_index_hash = CityHashV1::FileHasher.new

      @key_raw = Bytes.new(@rows_per_mark * sizeof(UInt64), 0_u8)
      @size_raw = Bytes.new(@rows_per_mark * sizeof(UInt64), 0_u8)
      @value_raw = Bytes.new(0)
      @mark_scratch = Bytes.new(WidePart::MARK_SIZE, 0_u8)
      @index_scratch = Bytes.new(sizeof(UInt64), 0_u8)

      begin
        @key_data_file = open_tracked("#{@key_base}.bin")
        @key_marks_file = open_tracked("#{@key_base}.mrk2")
        @size_data_file = open_tracked("#{@size_base}.bin")
        @size_marks_file = open_tracked("#{@size_base}.mrk2")
        @value_data_file = open_tracked("#{@value_base}.bin")
        @value_marks_file = open_tracked("#{@value_base}.mrk2")
        @primary_index_file = open_tracked("primary.idx")
      rescue ex
        close_suppressing_errors
        raise ex
      end
    end

    # Yields a bounded writer, finalizes metadata on normal exit, and closes
    # every opened file on both success and failure. The block's return value
    # is returned after the part files have been finalized.
    def self.open(
      stage : String | Stage,
      key_name : String,
      value_name : String,
      rows_per_mark : Int32,
      &block : self -> T
    ) : T forall T
      directory = stage.is_a?(String) ? Stage.new(stage) : stage
      bases = validate_inputs(key_name, value_name, rows_per_mark)
      directory.with_directory do |fd, empty|
        unless empty
          output_names(*bases).each do |name|
            if File.info?(File.join(directory.path, name), follow_symlinks: false)
              raise ArgumentError.new("Wide merge sink output already exists: #{name}")
            end
          end
        end

        sink = new(directory.path, fd, bases, key_name, value_name, rows_per_mark)
        completed = false
        begin
          result = yield sink
          {% unless RELATIVE_IO %}
            raise ArgumentError.new("Wide merge stage changed during write") unless directory.current?
          {% end %}
          sink.finish
          completed = true
        ensure
          if completed
            sink.close
          else
            sink.close_suppressing_errors
          end
        end
        raise ArgumentError.new("Wide merge stage changed during write") unless directory.current?
        result
      end
    end

    # Appends a borrowed String payload. The bytes are copied into the bounded
    # current-mark buffer before this method returns.
    @[AlwaysInline]
    def append(key : UInt64, value : Bytes) : Nil
      ensure_writable!
      if value.size > MAX_STRING_GRANULE_BYTES
        raise ArgumentError.new("String value exceeds the 16 MiB merge granule limit")
      end
      if previous = @last_key
        raise ArgumentError.new("primary keys must be nondecreasing") if key < previous
      end
      raise ArgumentError.new("row count exceeds UInt64") if @rows == UInt64::MAX

      if @rows_in_mark > 0 && value.size > MAX_STRING_GRANULE_BYTES - @value_bytes_in_mark
        flush_mark
      end

      offset = @rows_in_mark * sizeof(UInt64)
      IO::ByteFormat::LittleEndian.encode(key, @key_raw[offset, sizeof(UInt64)])
      IO::ByteFormat::LittleEndian.encode(value.size.to_u64, @size_raw[offset, sizeof(UInt64)])
      if value.size > 0
        ensure_value_capacity(@value_bytes_in_mark + value.size)
        value.copy_to(@value_raw[@value_bytes_in_mark, value.size])
        @value_bytes_in_mark += value.size
      end

      @first_key_in_mark ||= key
      @last_key = key
      @rows += 1_u64
      @rows_in_mark += 1
      flush_mark if @rows_in_mark == @rows_per_mark
      nil
    end

    protected def finish : Nil
      ensure_writable!
      raise ArgumentError.new("Wide merge sink requires at least one row") if @rows == 0_u64

      flush_mark unless @rows_in_mark == 0
      write_index_key(@last_key || raise "final key is absent")
      write_mark(key_marks_file, @key_marks_hash, @key_data_size, 0_u64, 0_u64)
      write_mark(size_marks_file, @size_marks_hash, @size_data_size, 0_u64, 0_u64)
      write_mark(value_marks_file, @value_marks_hash, @value_data_size, 0_u64, 0_u64)
      write_metadata
      @finished = true
      nil
    end

    private def flush_mark : Nil
      return if @rows_in_mark == 0
      first_key = @first_key_in_mark || raise "mark first key is absent"
      row_bytes = @rows_in_mark * sizeof(UInt64)
      key_raw = @key_raw[0, row_bytes]
      size_raw = @size_raw[0, row_bytes]
      # Consume a borrowed frame completely before encoding the next lane.
      key_mark_offset = @key_data_size
      size_mark_offset = @size_data_size

      key_frame = PartWriterInfrastructure::StreamEncoding.encode_wide_words(key_raw, @frame_workspace, keys: true)
      next_key_data_size = checked_add(@key_data_size, key_frame.size.to_u64, "key data file")
      key_data_file.write(key_frame)
      @key_data_hash.update(key_frame)
      @key_raw_hash.update(key_raw)
      @key_data_size = next_key_data_size
      @key_raw_size = checked_add(@key_raw_size, row_bytes.to_u64, "key raw size")

      size_frame = PartWriterInfrastructure::StreamEncoding.encode_wide_words(size_raw, @frame_workspace, keys: false)
      next_size_data_size = checked_add(@size_data_size, size_frame.size.to_u64, "String size data file")
      size_data_file.write(size_frame)
      @size_data_hash.update(size_frame)
      @size_raw_hash.update(size_raw)
      @size_data_size = next_size_data_size
      @size_raw_size = checked_add(@size_raw_size, row_bytes.to_u64, "String size raw size")

      write_values(@value_raw[0, @value_bytes_in_mark], @rows_in_mark.to_u64)
      write_index_key(first_key)
      row_count = @rows_in_mark.to_u64
      write_mark(key_marks_file, @key_marks_hash, key_mark_offset, 0_u64, row_count)
      write_mark(size_marks_file, @size_marks_hash, size_mark_offset, 0_u64, row_count)

      @mark_count = checked_add(@mark_count, 1_u64, "mark count")
      @rows_in_mark = 0
      @value_bytes_in_mark = 0
      @first_key_in_mark = nil
      nil
    end

    private def write_values(value_raw : Bytes, rows : UInt64) : Nil
      emit_values(value_raw, rows)
    end

    private def emit_values(value_raw : Bytes, rows : UInt64, encoded : Bytes? = nil) : Nil
      # Empty marks point to the current end and have no data frame.
      value_mark_offset = @value_data_size
      unless value_raw.empty?
        value_frame = encoded || PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(value_raw, @frame_workspace)
        next_value_data_size = checked_add(@value_data_size, value_frame.size.to_u64, "String data file")
        value_data_file.write(value_frame)
        @value_data_hash.update(value_frame)
        @value_raw_hash.update(value_raw)
        @value_data_size = next_value_data_size
      end
      @value_raw_size = checked_add(@value_raw_size, value_raw.size.to_u64, "String raw size")
      write_mark(value_marks_file, @value_marks_hash, value_mark_offset, 0_u64, rows)
    end

    private def ensure_value_capacity(required : Int32) : Nil
      return if required <= @value_raw.size
      target = if @value_raw.empty?
                 {64 * 1024, required}.max
               else
                 {@value_raw.size * 2, required}.max
               end
      target = MAX_STRING_GRANULE_BYTES if target > MAX_STRING_GRANULE_BYTES
      expanded = Bytes.new(target, 0_u8)
      unless @value_bytes_in_mark == 0
        @value_raw[0, @value_bytes_in_mark].copy_to(expanded[0, @value_bytes_in_mark])
      end
      @value_raw = expanded
      nil
    end

    private def write_mark(file : IO::FileDescriptor, hash : CityHashV1::FileHasher, compressed_offset : UInt64, decompressed_offset : UInt64, rows : UInt64) : Nil
      PartWriterInfrastructure::StreamEncoding.write_uint64_le(@mark_scratch, 0, compressed_offset)
      PartWriterInfrastructure::StreamEncoding.write_uint64_le(@mark_scratch, 8, decompressed_offset)
      PartWriterInfrastructure::StreamEncoding.write_uint64_le(@mark_scratch, 16, rows)
      file.write(@mark_scratch)
      hash.update(@mark_scratch)
      nil
    end

    private def write_index_key(key : UInt64) : Nil
      PartWriterInfrastructure::StreamEncoding.write_uint64_le(@index_scratch, 0, key)
      next_size = checked_add(@primary_index_size, sizeof(UInt64).to_u64, "primary index")
      primary_index_file.write(@index_scratch)
      @primary_index_hash.update(@index_scratch)
      @primary_index_size = next_size
      nil
    end

    private def write_metadata : Nil
      records = [] of PartWriterInfrastructure::ChecksumRecord
      records << PartWriterInfrastructure::ChecksumRecord.new(
        physical_name("key", ".bin"), @key_data_size, @key_data_hash.finish, true,
        @key_raw_size, @key_raw_hash.finish,
      )
      records << PartWriterInfrastructure::ChecksumRecord.new(
        physical_name("key", ".mrk2"), mark_file_size(@mark_count), @key_marks_hash.finish, false,
      )
      records << PartWriterInfrastructure::ChecksumRecord.new(
        physical_name("size", ".bin"), @size_data_size, @size_data_hash.finish, true,
        @size_raw_size, @size_raw_hash.finish,
      )
      records << PartWriterInfrastructure::ChecksumRecord.new(
        physical_name("size", ".mrk2"), mark_file_size(@mark_count), @size_marks_hash.finish, false,
      )
      records << PartWriterInfrastructure::ChecksumRecord.new(
        physical_name("value", ".bin"), @value_data_size, @value_data_hash.finish, true,
        @value_raw_size, @value_raw_hash.finish,
      )
      records << PartWriterInfrastructure::ChecksumRecord.new(
        physical_name("value", ".mrk2"), mark_file_size(@mark_count), @value_marks_hash.finish, false,
      )
      records << PartWriterInfrastructure::ChecksumRecord.new(
        "primary.idx", @primary_index_size, @primary_index_hash.finish, false,
      )
      records << write_checksummed_file("count.txt", @rows.to_s)
      records << write_checksummed_file("serialization.json", SERIALIZATION_METADATA)

      write_plain_file("columns.txt", "columns format version: 1\n2 columns:\n`#{@key_name}` UInt64\n`#{@value_name}` String\n")
      write_plain_file("default_compression_codec.txt", CODEC_METADATA)
      write_plain_file("metadata_version.txt", "0")
      write_plain_file(
        "columns_substreams.txt",
        "columns substreams version: 1\n2 columns:\n1 substreams for column `#{@key_name}`:\n\t#{@key_name}\n" +
        "2 substreams for column `#{@value_name}`:\n\t#{@value_name}.size\n\t#{@value_name}\n",
      )
      write_plain_file("checksums.txt", PartWriterInfrastructure::PartChecksumsWriter.encode(records))
      nil
    end

    private def write_checksummed_file(name : String, content : String) : PartWriterInfrastructure::ChecksumRecord
      write_plain_file(name, content)
      bytes = content.to_slice
      PartWriterInfrastructure::ChecksumRecord.new(name, bytes.size.to_u64, CityHashV1.file_hash(bytes), false)
    end

    private def write_plain_file(name : String, content : String | Bytes) : Nil
      file = create_output(name)
      begin
        # Each metadata file is a single complete, bounded payload.
        file.sync = true
        file.write(content.to_slice)
      ensure
        file.close
      end
      nil
    end

    private def physical_name(stream : String, suffix : String) : String
      base = case stream
             when "key"
               @key_base
             when "size"
               @size_base
             when "value"
               @value_base
             else
               raise "unknown stream"
             end
      "#{base}#{suffix}"
    end

    private def mark_file_size(mark_count : UInt64) : UInt64
      raise ArgumentError.new("mark count exceeds UInt64") if mark_count == UInt64::MAX
      entries = mark_count + 1_u64
      mark_size = WidePart::MARK_SIZE.to_u64
      raise ArgumentError.new("mark file size exceeds UInt64") if entries > UInt64::MAX // mark_size
      entries * mark_size
    end

    # Only schema-derived basenames reach this method. A collision after
    # preflight must never truncate an existing file or follow a link.
    private def create_output(name : String) : IO::FileDescriptor
      {% if flag?(:unix) %}
        flags = LibC::O_WRONLY | LibC::O_CREAT | LibC::O_EXCL | LibC::O_NOFOLLOW | LibC::O_CLOEXEC
        mode = File::DEFAULT_CREATE_PERMISSIONS.value.to_i32
        {% if RELATIVE_IO %}
          fd = DirectoryIO.openat(@stage_fd, name, flags, mode)
        {% else %}
          fd = LibC.open(File.join(@stage, name), flags, mode)
        {% end %}
        if fd < 0
          if Errno.value == Errno::EEXIST
            raise ArgumentError.new("Wide merge sink output already exists: #{name}")
          end
          raise IO::Error.from_errno("cannot create Wide merge output #{name}")
        end
        # A newly created regular file already has a blocking descriptor.
        IO::FileDescriptor.new(handle: fd, blocking: true)
      {% else %}
        File.open(File.join(@stage, name), "wb")
      {% end %}
    end

    private def open_tracked(name : String) : IO::FileDescriptor
      file = create_output(name)
      @files << file
      file
    end

    private def key_data_file : IO::FileDescriptor
      @key_data_file || raise "key data file is not open"
    end

    private def key_marks_file : IO::FileDescriptor
      @key_marks_file || raise "key marks file is not open"
    end

    private def size_data_file : IO::FileDescriptor
      @size_data_file || raise "String size data file is not open"
    end

    private def size_marks_file : IO::FileDescriptor
      @size_marks_file || raise "String size marks file is not open"
    end

    private def value_data_file : IO::FileDescriptor
      @value_data_file || raise "String data file is not open"
    end

    private def value_marks_file : IO::FileDescriptor
      @value_marks_file || raise "String marks file is not open"
    end

    private def primary_index_file : IO::FileDescriptor
      @primary_index_file || raise "primary index file is not open"
    end

    protected def close : Nil
      return if @closed
      @closed = true
      first_error : Exception? = nil
      @files.each do |file|
        begin
          file.close
        rescue ex : Exception
          first_error ||= ex
        end
      end
      @files.clear
      raise first_error if first_error
      nil
    end

    protected def close_suppressing_errors : Nil
      begin
        close
      rescue Exception
        nil
      end
      nil
    end

    private def ensure_writable! : Nil
      raise ArgumentError.new("Wide merge sink is closed") if @closed
      raise ArgumentError.new("Wide merge sink is already finished") if @finished
      nil
    end

    private def checked_add(left : UInt64, right : UInt64, label : String) : UInt64
      raise ArgumentError.new("#{label} exceeds UInt64") if right > UInt64::MAX - left
      left + right
    end

    private def self.validate_inputs(key_name : String, value_name : String, rows_per_mark : Int32) : Tuple(String, String, String)
      validate_column_name(key_name)
      validate_column_name(value_name)
      raise ArgumentError.new("column names must be distinct") if key_name == value_name
      raise ArgumentError.new("rows_per_mark must be positive") if rows_per_mark <= 0
      if rows_per_mark > MAX_ROWS_PER_MARK
        raise ArgumentError.new("rows_per_mark exceeds 65536")
      end

      key = StreamName.hash(key_name)
      size = StreamName.hash("#{value_name}.size")
      value = StreamName.hash(value_name)
      raise ArgumentError.new("physical stream names must be distinct") if key == size || key == value || size == value
      {key, size, value}
    end

    private def self.validate_column_name(name : String) : Nil
      unless name.bytesize > 0 && name.bytesize <= MAX_COLUMN_NAME_BYTES && /\A[A-Za-z_][A-Za-z0-9_]*\z/.matches?(name)
        raise ArgumentError.new("column name must be a bounded ASCII identifier")
      end
      nil
    end

    private def self.output_names(key_base : String, size_base : String, value_base : String) : Array(String)
      [
        "#{key_base}.bin", "#{key_base}.mrk2",
        "#{size_base}.bin", "#{size_base}.mrk2",
        "#{value_base}.bin", "#{value_base}.mrk2",
        "primary.idx", "count.txt", "serialization.json", "columns.txt",
        "default_compression_codec.txt", "metadata_version.txt",
        "columns_substreams.txt", "checksums.txt",
      ] of String
    end
  end
end

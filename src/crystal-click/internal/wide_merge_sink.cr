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

    @stage : String
    @key_name : String
    @value_name : String
    @key_base : String
    @size_base : String
    @value_base : String
    @rows_per_mark : Int32
    @key_data_file : File?
    @key_marks_file : File?
    @size_data_file : File?
    @size_marks_file : File?
    @value_data_file : File?
    @value_marks_file : File?
    @primary_index_file : File?
    @files : Array(File)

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
      @key_name : String,
      @value_name : String,
      @rows_per_mark : Int32,
    )
      @key_base = StreamName.hash(key_name)
      @size_base = StreamName.hash("#{value_name}.size")
      @value_base = StreamName.hash(value_name)

      @files = [] of File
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
      stage : String,
      key_name : String,
      value_name : String,
      rows_per_mark : Int32,
      &block : WideMergeSink -> T
    ) : T forall T
      validate_inputs(stage, key_name, value_name, rows_per_mark)
      names = output_names(key_name, value_name)
      names.each do |name|
        path = File.join(stage, name)
        if File.info?(path, follow_symlinks: false)
          raise ArgumentError.new("Wide merge sink output already exists: #{name}")
        end
      end

      sink = new(File.expand_path(stage), key_name, value_name, rows_per_mark)
      completed = false
      begin
        result = yield sink
        sink.finish
        completed = true
        result
      ensure
        if completed
          sink.close
        else
          sink.close_suppressing_errors
        end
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
      value_mark_offset = @value_data_size

      key_frame = PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(key_raw, @frame_workspace)
      next_key_data_size = checked_add(@key_data_size, key_frame.size.to_u64, "key data file")
      key_data_file.write(key_frame)
      @key_data_hash.update(key_frame)
      @key_raw_hash.update(key_raw)
      @key_data_size = next_key_data_size
      @key_raw_size = checked_add(@key_raw_size, row_bytes.to_u64, "key raw size")

      size_frame = PartWriterInfrastructure::StreamEncoding.encode_lz4_match_frame(size_raw, @frame_workspace)
      next_size_data_size = checked_add(@size_data_size, size_frame.size.to_u64, "String size data file")
      size_data_file.write(size_frame)
      @size_data_hash.update(size_frame)
      @size_raw_hash.update(size_raw)
      @size_data_size = next_size_data_size
      @size_raw_size = checked_add(@size_raw_size, row_bytes.to_u64, "String size raw size")

      unless @value_bytes_in_mark == 0
        value_raw = @value_raw[0, @value_bytes_in_mark]
        value_frame = PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(value_raw, @frame_workspace)
        next_value_data_size = checked_add(@value_data_size, value_frame.size.to_u64, "String data file")
        value_data_file.write(value_frame)
        @value_data_hash.update(value_frame)
        @value_raw_hash.update(value_raw)
        @value_data_size = next_value_data_size
      end
      @value_raw_size = checked_add(@value_raw_size, @value_bytes_in_mark.to_u64, "String raw size")

      write_index_key(first_key)
      row_count = @rows_in_mark.to_u64
      write_mark(key_marks_file, @key_marks_hash, key_mark_offset, 0_u64, row_count)
      write_mark(size_marks_file, @size_marks_hash, size_mark_offset, 0_u64, row_count)
      # Empty String marks have no value frame and point at the current end;
      # nonempty marks point at the start saved before the frame was written.
      write_mark(value_marks_file, @value_marks_hash, value_mark_offset, 0_u64, row_count)

      @mark_count = checked_add(@mark_count, 1_u64, "mark count")
      @rows_in_mark = 0
      @value_bytes_in_mark = 0
      @first_key_in_mark = nil
      nil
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

    private def write_mark(file : File, hash : CityHashV1::FileHasher, compressed_offset : UInt64, decompressed_offset : UInt64, rows : UInt64) : Nil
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
      PartWriterInfrastructure::PartChecksumsWriter.write(@stage, records)
      nil
    end

    private def write_checksummed_file(name : String, content : String) : PartWriterInfrastructure::ChecksumRecord
      write_plain_file(name, content)
      bytes = content.to_slice
      PartWriterInfrastructure::ChecksumRecord.new(name, bytes.size.to_u64, CityHashV1.file_hash(bytes), false)
    end

    private def write_plain_file(name : String, content : String) : Nil
      File.write(File.join(@stage, name), content)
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

    private def open_tracked(name : String) : File
      file = File.open(File.join(@stage, name), "wb")
      @files << file
      file
    end

    private def key_data_file : File
      @key_data_file || raise "key data file is not open"
    end

    private def key_marks_file : File
      @key_marks_file || raise "key marks file is not open"
    end

    private def size_data_file : File
      @size_data_file || raise "String size data file is not open"
    end

    private def size_marks_file : File
      @size_marks_file || raise "String size marks file is not open"
    end

    private def value_data_file : File
      @value_data_file || raise "String data file is not open"
    end

    private def value_marks_file : File
      @value_marks_file || raise "String marks file is not open"
    end

    private def primary_index_file : File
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

    private def self.validate_inputs(stage : String, key_name : String, value_name : String, rows_per_mark : Int32) : Nil
      raise ArgumentError.new("stage must be a non-symlink directory") unless File.info?(stage, follow_symlinks: false).try(&.directory?)
      validate_column_name(key_name)
      validate_column_name(value_name)
      raise ArgumentError.new("column names must be distinct") if key_name == value_name
      raise ArgumentError.new("rows_per_mark must be positive") if rows_per_mark <= 0
      if rows_per_mark > MAX_ROWS_PER_MARK
        raise ArgumentError.new("rows_per_mark exceeds 65536")
      end

      bases = [StreamName.hash(key_name), StreamName.hash("#{value_name}.size"), StreamName.hash(value_name)]
      raise ArgumentError.new("physical stream names must be distinct") unless bases.uniq.size == bases.size
      nil
    end

    private def self.validate_column_name(name : String) : Nil
      unless name.bytesize > 0 && name.bytesize <= MAX_COLUMN_NAME_BYTES && /\A[A-Za-z_][A-Za-z0-9_]*\z/.matches?(name)
        raise ArgumentError.new("column name must be a bounded ASCII identifier")
      end
      nil
    end

    private def self.output_names(key_name : String, value_name : String) : Array(String)
      key_base = StreamName.hash(key_name)
      size_base = StreamName.hash("#{value_name}.size")
      value_base = StreamName.hash(value_name)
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

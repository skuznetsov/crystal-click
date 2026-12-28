module CrystalClick
  # Sequential, bounded reader for the UInt64/String Wide profile emitted by
  # `WidePartWriter.write_uint64_string_pair`. String bytes are borrowed from
  # the current granule and remain valid until the next call to `advance`.
  class WideMergeCursor
    MAX_ROWS_PER_MARK     = 65_536_u64
    MAX_VALUE_FRAME_BYTES = 16 * 1024 * 1024
    MAX_KEY_FRAME_BYTES   = MAX_ROWS_PER_MARK.to_i * sizeof(UInt64)
    # LZ4 literal-length expansion can exceed 64 KiB at the 16 MiB raw cap.
    MAX_KEY_COMPRESSED_BYTES   = MAX_KEY_FRAME_BYTES + MAX_KEY_FRAME_BYTES // 255 + 64
    MAX_VALUE_COMPRESSED_BYTES = MAX_VALUE_FRAME_BYTES + MAX_VALUE_FRAME_BYTES // 255 + 64
    SERIALIZATION_METADATA     = "{\"columns\":[],\"propagate_types_serialization_versions_to_nested_types\":true,\"types_serialization_versions\":{\"string\":1},\"version\":1}"

    getter rows : UInt64
    getter key : UInt64
    getter value : Bytes
    getter mark_index : Int32
    getter mark_row_offset : UInt64
    getter mark_rows : Int32

    # An advisory sliding window over the String lane. Only the ordinary
    # read below supplies bytes to the validators. A refused hint disables
    # further advice for this cursor, without changing its file position.
    private struct ReadAhead
      CHUNK  = 256_u64 * 1024
      WINDOW = 8_u64 * 1024 * 1024

      @next_offset = 0_u64
      @limit : UInt64

      def initialize(size : UInt64)
        @limit = 4 * WINDOW <= size <= Int64::MAX.to_u64 ? size : 0_u64
      end

      def through(frame_end : UInt64, & : Int64, Int64 -> Int32) : Nil
        return if @next_offset >= @limit
        # Frame ranges have already been bounded by Int64::MAX.
        target = {frame_end + WINDOW, @limit}.min
        target -= target % CHUNK if target < @limit
        while @next_offset < target
          length = {CHUNK, target - @next_offset}.min
          if (yield @next_offset.to_i64, length.to_i64) != 0
            @limit = 0_u64
            return
          end
          @next_offset += length
        end
      end
    end

    {% if flag?(:linux) && flag?(:gnu) && (flag?(:x86_64) || flag?(:aarch64)) %}
      private lib LibMergeAdvice
        POSIX_FADV_WILLNEED = 3
        fun posix_fadvise(fd : Int32, offset : Int64, len : Int64, advice : Int32) : Int32
      end

      @read_ahead = ReadAhead.new(0_u64)
    {% end %}

    private struct Mark
      getter offset : UInt64
      getter decompressed_offset : UInt64
      getter rows : UInt64

      def initialize(@offset : UInt64, @decompressed_offset : UInt64, @rows : UInt64)
      end
    end

    # :nodoc:
    # Only deterministic schema expectations are shared by the catalog
    # and both merge passes. No paths, file bytes or observations live here.
    class Schema
      getter data_names : Tuple(String, String, String)
      getter mark_names : Tuple(String, String, String)
      getter columns : String
      getter substreams : String
      @checksums : Array(String)
      @children : Array(String)

      def initialize(key_name : String, value_name : String)
        validate_column_name(key_name)
        validate_column_name(value_name)
        raise ArgumentError.new("Wide merge key and value names must differ") if key_name == value_name
        key = StreamName.hash(key_name)
        size = StreamName.hash("#{value_name}.size")
        value = StreamName.hash(value_name)
        @data_names = {"#{key}.bin", "#{size}.bin", "#{value}.bin"}
        @mark_names = {"#{key}.mrk2", "#{size}.mrk2", "#{value}.mrk2"}
        @checksums = (["count.txt", "primary.idx", "serialization.json"] + @data_names.to_a + @mark_names.to_a).sort!
        @children = (@checksums + [
          "checksums.txt", "columns.txt", "columns_substreams.txt",
          "default_compression_codec.txt", "metadata_version.txt",
        ]).sort!
        @columns = "columns format version: 1\n2 columns:\n`#{key_name}` UInt64\n`#{value_name}` String\n"
        @substreams = "columns substreams version: 1\n2 columns:\n1 substreams for column `#{key_name}`:\n\t#{key_name}\n2 substreams for column `#{value_name}`:\n\t#{value_name}.size\n\t#{value_name}\n"
      end

      def check_inventory(children : Array(String)) : Nil
        unless children.sort! == @children
          raise CorruptPartError.new("Wide merge part file inventory does not match UInt64/String layout")
        end
      end

      def check_entries(checksums : PartChecksums) : Nil
        unless checksums.entries.keys.sort! == @checksums
          raise CorruptPartError.new("Wide merge checksum inventory does not match UInt64/String layout")
        end
      end

      private def validate_column_name(name : String) : Nil
        unless name.bytesize > 0 && name.bytesize <= 128 && /\A[A-Za-z_][A-Za-z0-9_]*\z/.matches?(name)
          raise ArgumentError.new("Wide merge column name must be a bounded ASCII identifier")
        end
        nil
      end
    end

    private RELATIVE_IO = {{ (flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64))) || (flag?(:darwin) && flag?(:aarch64)) }}
    {% if RELATIVE_IO %}
      private lib DirectoryIO
        fun fstatat(fd : LibC::Int, name : LibC::Char*, stat : LibC::Stat*, flags : LibC::Int) : LibC::Int
        fun openat(fd : LibC::Int, name : LibC::Char*, flags : LibC::Int, ...) : LibC::Int
      end
    {% end %}

    # Borrow the directory used for enumeration only within this inspection.
    # Child names are fixed schema basenames, never strings from the part.
    private struct PartDirectory
      getter path : String

      private def initialize(@path : String, @fd : Int32)
      end

      def self.open(path : String, &)
        before = File.info?(path, follow_symlinks: false)
        raise CorruptPartError.new("Wide merge part directory must not be a symbolic link") if before.try(&.type.symlink?)
        raise CorruptPartError.new("Wide merge part path is not a directory") unless before && before.directory?
        {% if RELATIVE_IO %}
          handle = Crystal::System::Dir.open(path)
          begin
            fd = LibC.dirfd(handle)
            unless fd >= 0 && Crystal::System::Dir.info(handle, path).same_file?(before)
              raise CorruptPartError.new("Wide merge directory changed while opening")
            end
            names = Array(String).new(14)
            while name = Crystal::System::Dir.next(handle, path)
              next if name == "." || name == ".."
              raise CorruptPartError.new("Wide merge part file inventory does not match UInt64/String layout") if names.size >= 14
              names << name
            end
            result = yield new(path, fd), names
            check_path(path, before)
            result
          ensure
            Crystal::System::Dir.close(handle, path)
          end
        {% else %}
          result = yield new(path, -1), Dir.children(path)
          check_path(path, before)
          result
        {% end %}
      end

      private def self.check_path(path, before) : Nil
        after = File.info?(path, follow_symlinks: false)
        unless after && after.directory? && after.same_file?(before)
          raise CorruptPartError.new("Wide merge directory changed during inspection")
        end
      end

      def info(name : String) : File::Info
        {% if RELATIVE_IO %}
          unless DirectoryIO.fstatat(@fd, name, out stat, LibC::AT_SYMLINK_NOFOLLOW) == 0
            raise CorruptPartError.new("cannot inspect Wide merge file")
          end
          File::Info.new(stat)
        {% else %}
          File.info(File.join(@path, name), follow_symlinks: false)
        {% end %}
      end

      {% if flag?(:unix) %}
        def open_metadata(name : String) : Int32
          flags = LibC::O_RDONLY | LibC::O_NOFOLLOW | LibC::O_NONBLOCK | LibC::O_CLOEXEC
          {% if RELATIVE_IO %}
            DirectoryIO.openat(@fd, name, flags)
          {% else %}
            LibC.open(File.join(@path, name), flags)
          {% end %}
        end
      {% end %}
    end

    private struct Layout
      getter path : String
      getter rows : UInt64
      getter mark_count : UInt64
      getter data_names : Array(String)
      getter mark_names : Array(String)
      getter data_entries : Array(PartChecksums::Entry)
      getter mark_entries : Array(PartChecksums::Entry)
      getter index_entry : PartChecksums::Entry

      def initialize(
        @path : String,
        @rows : UInt64,
        @mark_count : UInt64,
        @data_names : Array(String),
        @mark_names : Array(String),
        @data_entries : Array(PartChecksums::Entry),
        @mark_entries : Array(PartChecksums::Entry),
        @index_entry : PartChecksums::Entry,
      )
      end
    end

    # Only a single cursor construction can own these four small streams.
    # The grid inspection and row cursor read the same descriptor separately.
    # Neither files nor validation results cross cursor boundaries.
    private class PendingMetadata
      LIMIT = 4096

      {% if flag?(:unix) %}
        record Held, path : String, observed : File::Info, file : MMapDataSource::ScopedDescriptor, bytes : Bytes

        @files = Array(Held).new(4)

        def retain(path, observed, file, bytes) : Nil
          @files << Held.new(path, observed, file, bytes)
        end

        def self.read_descriptor(fd : Int32, expected : Int32) : Bytes
          bytes = Bytes.new(expected + 1)
          used = 0
          while used < bytes.size
            remaining = bytes[used..]
            n = LibC.pread(fd, remaining.to_unsafe, remaining.size, LibC::OffT.new(used))
            break if n == 0
            if n < 0
              next if Errno.value == Errno::EINTR
              raise CorruptPartError.new("cannot read Wide merge metadata")
            end
            used += n.to_i
          end
          raise CorruptPartError.new("Wide merge metadata changed size while reading") unless used == expected
          bytes[0, used]
        end

        def close : Nil
          # Close every descriptor even if an earlier close failed.
          failure = nil
          while held = @files.pop?
            begin
              held.file.close
            rescue ex : IO::Error
              failure ||= ex
            end
          end
          raise failure if failure
        end
      {% else %}
        def close : Nil
        end
      {% end %}

      def buffered?(size : UInt64) : Bool
        {% if flag?(:unix) %}
          size <= LIMIT
        {% else %}
          false
        {% end %}
      end

      # Bind each lane at its original read point, after the data files
      # have opened. A pathname or timestamp alone cannot prove freshness.
      def open(path : String, size : UInt64) : IO
        {% if flag?(:unix) %}
          if buffered?(size)
            held = @files.find { |entry| entry.path == path } || raise CorruptPartError.new("Wide merge metadata was not retained")
            current = File.info(path, follow_symlinks: false)
            unless current.file? && current.size == held.observed.size && current.same_file?(held.observed)
              raise CorruptPartError.new("Wide merge metadata replaced after inspection")
            end
            bytes = self.class.read_descriptor(held.file.fd, held.bytes.size)
            raise CorruptPartError.new("Wide merge metadata changed after inspection") unless bytes == held.bytes
            return IO::Memory.new(bytes)
          end
        {% end %}
        File.open(path, "rb")
      end
    end

    private class MarkReader
      getter current : Mark
      getter following : Mark?
      getter index : UInt64

      @io : IO
      @hasher : CityHashV1::FileHasher
      @read_count : UInt64
      @data_size : UInt64

      def initialize(
        @path : String,
        @io : IO,
        @index : UInt64,
        @mark_count : UInt64,
        @entry : PartChecksums::Entry,
        @data_size : UInt64,
      )
        @hasher = CityHashV1::FileHasher.new
        @read_count = 0_u64
        @current = Mark.new(0_u64, 0_u64, 0_u64)
        begin
          @current = read_mark
          @following = read_mark
        rescue ex
          @io.close unless @io.closed?
          raise ex
        end
      end

      def advance : Nil
        raise CorruptPartError.new("Wide merge mark cursor advanced past its final granule") if @index + 1_u64 >= @mark_count
        @current = @following || raise(CorruptPartError.new("Wide merge mark cursor lost its lookahead"))
        @index += 1_u64
        @following = read_mark
        nil
      end

      def finish : Nil
        sentinel = @following || raise(CorruptPartError.new("Wide merge mark sentinel is missing"))
        unless @index + 1_u64 == @mark_count && sentinel.rows == 0_u64 &&
               sentinel.decompressed_offset == 0_u64 && sentinel.offset == @data_size
          raise CorruptPartError.new("Wide merge mark sentinel is invalid")
        end
        unless @read_count == @mark_count + 1_u64 && @hasher.finish == @entry.file_hash
          raise CorruptPartError.new("Wide merge mark hash or record count does not match checksums.txt")
        end
        unless File.size(@path).to_u64 == @entry.physical_size
          raise CorruptPartError.new("Wide merge mark file changed size while reading")
        end
        nil
      end

      def close : Nil
        @io.close unless @io.closed?
        nil
      end

      private def read_mark : Mark
        bytes = Bytes.new(WidePart::MARK_SIZE)
        @io.read_fully(bytes)
        @hasher.update(bytes)
        @read_count += 1_u64
        Mark.new(WideMergeCursor.read_u64(bytes, 0), WideMergeCursor.read_u64(bytes, 8), WideMergeCursor.read_u64(bytes, 16))
      rescue ex : IO::Error
        raise CorruptPartError.new(ex.message || "cannot read Wide merge mark")
      end
    end

    @layout : Layout
    @data_files : Array(File)
    @mark_readers : Array(MarkReader)
    @primary_index : IO?
    @primary_hasher : CityHashV1::FileHasher
    @data_hashers : Array(CityHashV1::FileHasher)
    @raw_hashers : Array(CityHashV1::FileHasher)
    @raw_sizes : Array(UInt64)
    @data_sizes : Array(UInt64)
    @key_raw : Bytes
    @size_raw : Bytes
    @value_raw : Bytes
    # The last lane may borrow literal bytes directly from @compressed
    # until the next granule. The earlier lanes always have separate storage.
    @decoded = Array(CompressedBlock::DecodeWorkspace).new(3) { CompressedBlock::DecodeWorkspace.new }
    @compressed = Bytes.empty
    @value_offset : Int32
    @loaded_rows : UInt64
    @mark_count_seen : UInt64
    @done : Bool
    @closed : Bool

    def initialize(path : String, key_name : String, value_name : String)
      initialize(path, Schema.new(key_name, value_name))
    end

    # :nodoc:
    def initialize(path : String, schema : Schema)
      pending = PendingMetadata.new
      @layout = self.class.validated_layout(path, schema, pending)
      if @layout.mark_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Wide merge cursor mark index exceeds Int32 range")
      end
      {% if flag?(:linux) && flag?(:gnu) && (flag?(:x86_64) || flag?(:aarch64)) %}
        @read_ahead = ReadAhead.new(@layout.data_entries[2].physical_size)
      {% end %}
      @rows = @layout.rows
      @key = 0_u64
      @value = Bytes.empty
      @mark_index = 0
      @mark_row_offset = 0_u64
      @mark_rows = 0
      @value_offset = 0_i32
      @data_files = [] of File
      @mark_readers = [] of MarkReader
      @primary_index = nil
      @primary_hasher = CityHashV1::FileHasher.new
      @data_hashers = Array(CityHashV1::FileHasher).new(3) { CityHashV1::FileHasher.new }
      @raw_hashers = Array(CityHashV1::FileHasher).new(3) { CityHashV1::FileHasher.new }
      @raw_sizes = Array(UInt64).new(3, 0_u64)
      @data_sizes = Array(UInt64).new(3, 0_u64)
      @key_raw = Bytes.empty
      @size_raw = Bytes.empty
      @value_raw = Bytes.empty
      @loaded_rows = 0_u64
      @mark_count_seen = 0_u64
      @done = false
      @closed = false

      begin
        open_data_files
        @layout.mark_names.each_with_index do |name, index|
          mark_path = File.join(@layout.path, name)
          @mark_readers << MarkReader.new(
            mark_path, pending.open(mark_path, @layout.mark_entries[index].physical_size), 0_u64, @layout.mark_count,
            @layout.mark_entries[index], @layout.data_entries[index].physical_size
          )
        end
        unless pending.buffered?(@layout.index_entry.physical_size)
          @primary_index = File.open(File.join(@layout.path, "primary.idx"), "rb")
        end
        load_granule(pending)
        pending.close
        expose_current_row
      rescue ex
        close
        raise ex
      end
    ensure
      pending.try &.close
    end

    private def open_data_files : Nil
      @layout.data_names.each { |name| @data_files << File.open(File.join(@layout.path, name), "rb") }
      # Each nonempty lane in a single granule has exactly one bounded
      # read_fully. Avoid a second IO buffer without moving that read.
      @data_files.each { |io| io.read_buffering = false } if @layout.mark_count == 1_u64
    end

    def done? : Bool
      @done
    end

    # The last call verifies all physical and raw hashes, frame checksums,
    # mark sentinels, the primary index, row order, and the declared row count.
    @[AlwaysInline]
    def advance : Nil
      raise IO::Error.new("Wide merge cursor is closed") if @closed
      return if @done

      if @mark_row_offset + 1_u64 < @mark_rows.to_u64
        @value_offset += @value.size
        @mark_row_offset += 1_u64
        expose_current_row
      else
        advance_granule
      end
      nil
    end

    # The last key is only a candidate bound until every adjacent pair
    # has been checked. On a tie the earlier input owns the whole run.
    protected def consume_leading_mark?(output, inputs : Array(WideMergeCursor), first : Int32) : Bool
      return false if @done || @mark_row_offset != 0
      raise IO::Error.new("Wide merge cursor is closed") if @closed
      return false unless output.fits_mark?(@mark_rows, @value_raw.size)
      last = self.class.read_u64(@key_raw, (@mark_rows - 1) * sizeof(UInt64))
      inputs.each_with_index do |other, i|
        next if first == i || other.done?
        return false if last > other.key || (last == other.key && first > i)
      end

      previous = @key
      1.upto(@mark_rows - 1) do |row|
        key = self.class.read_u64(@key_raw, row * sizeof(UInt64))
        raise CorruptPartError.new("Wide merge source keys decrease") if key < previous
        previous = key
      end
      output.consume_mark(@mark_rows, @key_raw, @size_raw, @value_raw)
      advance_window(@mark_rows, @value_raw.size)
      true
    end

    # Position the cursor on the last matched row, then take the ordinary
    # transition, including cross-mark ordering, sentinels and EOF hashes.
    protected def advance_window(rows : Int32, bytes : Int32) : Nil
      @mark_row_offset += (rows - 1).to_u64
      @value_offset += bytes - self.class.read_u64(@size_raw, @mark_row_offset.to_i * sizeof(UInt64)).to_i
      expose_current_row
      advance
    end

    # Only cross a mark after its final row. The newly read grid is
    # checked against both totals, independently of the catalog snapshot.
    private def advance_granule : Nil
      if @loaded_rows == @rows
        verify_eof!
        @done = true
        return
      end
      @mark_index += 1
      @mark_readers.each(&.advance)
      load_granule
      expose_current_row
      nil
    end

    def close : Nil
      return if @closed
      @data_files.each { |io| io.close unless io.closed? }
      @mark_readers.each(&.close)
      if io = @primary_index
        io.close unless io.closed?
      end
      @closed = true
      nil
    end

    # Scans bounded metadata, mark and primary-index files, never the data
    # lanes, and returns the declared UInt64 row count.
    def self.inspect_part(path : String, key_name : String, value_name : String) : UInt64
      inspect_part(path, Schema.new(key_name, value_name))
    end

    # :nodoc:
    def self.inspect_part(path : String, schema : Schema) : UInt64
      validated_layout(path, schema).rows
    end

    def self.validated_layout(path : String, key_name : String, value_name : String) : Layout
      validated_layout(path, Schema.new(key_name, value_name))
    end

    def self.validated_layout(path : String, schema : Schema, pending : PendingMetadata? = nil) : Layout
      PartDirectory.open(path) do |directory, children|
        schema.check_inventory(children)
        inspect_layout(directory, schema, pending)
      end
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot inspect Wide merge part")
    end

    private def self.inspect_layout(directory : PartDirectory, schema : Schema, pending : PendingMetadata?) : Layout
      path = directory.path
      data_names = schema.data_names.to_a
      mark_names = schema.mark_names.to_a
      checksum_info = directory.info("checksums.txt")
      raise CorruptPartError.new("Wide merge checksums must be a regular file") unless checksum_info.type.file?
      if checksum_info.size > EmbeddedMergeTreeTable::MAX_CHECKSUMS_BYTES
        raise CorruptPartError.new("Wide merge checksum metadata exceeds the embedded limit")
      end
      checksums = PartChecksums.parse(read_observed_metadata(directory, "checksums.txt", checksum_info))
      schema.check_entries(checksums)
      # Metadata, marks and index are checked at their individual reads.
      # The three data lanes are not opened during catalog inspection.
      data_names.each do |name|
        info = directory.info(name)
        raise CorruptPartError.new("selected checksum file must not be a symbolic link") if info.type.symlink?
        raise CorruptPartError.new("selected checksum file is missing") unless info.file?
        raise CorruptPartError.new("selected checksum file size does not match") unless info.size.to_u64 == checksums.entries[name].physical_size
      end

      count_size = checksums.entries["count.txt"].physical_size
      unless 1_u64 <= count_size <= 20_u64
        raise CorruptPartError.new("Wide merge count.txt size is invalid")
      end
      count_bytes = read_metadata(directory, "count.txt", count_size.to_i)
      rows = parse_count(count_bytes)
      raise CorruptPartError.new("Wide merge part must contain at least one row") if rows == 0_u64

      first_mark_entry = checksums.entry(mark_names[0]) || raise(CorruptPartError.new("Wide merge mark checksum entry is missing"))
      unless first_mark_entry.physical_size >= (2 * WidePart::MARK_SIZE).to_u64 &&
             first_mark_entry.physical_size % WidePart::MARK_SIZE.to_u64 == 0_u64
        raise CorruptPartError.new("Wide merge mark file size is invalid")
      end
      mark_count = first_mark_entry.physical_size // WidePart::MARK_SIZE.to_u64 - 1_u64
      if mark_count > Int32::MAX.to_u64 || rows < mark_count || rows > mark_count * MAX_ROWS_PER_MARK
        raise CorruptPartError.new("Wide merge mark count is inconsistent with row count")
      end
      expected_mark_size = first_mark_entry.physical_size
      raise CorruptPartError.new("Wide merge UInt64 raw size overflows") if rows > UInt64::MAX // sizeof(UInt64).to_u64
      expected_fixed_raw_size = rows * sizeof(UInt64).to_u64

      validate_plain_checksum(checksums, "count.txt", count_bytes.to_slice)
      serialization = read_metadata(directory, "serialization.json", SERIALIZATION_METADATA.bytesize)
      raise CorruptPartError.new("Wide merge serialization metadata is not String v1") unless serialization == SERIALIZATION_METADATA
      validate_plain_checksum(checksums, "serialization.json", serialization.to_slice)

      expected_columns = schema.columns
      expected_substreams = schema.substreams
      raise CorruptPartError.new("Wide merge columns metadata differs") unless read_metadata(directory, "columns.txt", expected_columns.bytesize) == expected_columns
      raise CorruptPartError.new("Wide merge substream metadata differs") unless read_metadata(directory, "columns_substreams.txt", expected_substreams.bytesize) == expected_substreams
      raise CorruptPartError.new("Wide merge codec metadata is not LZ4") unless read_metadata(directory, "default_compression_codec.txt", "CODEC(LZ4)".bytesize) == "CODEC(LZ4)"
      raise CorruptPartError.new("Wide merge metadata version is not zero") unless read_metadata(directory, "metadata_version.txt", 1) == "0"

      data_entries = data_names.map do |name|
        entry = checksums.entry(name) || raise(CorruptPartError.new("Wide merge data checksum entry is missing"))
        unless entry.compressed && entry.uncompressed_size && entry.uncompressed_hash
          raise CorruptPartError.new("Wide merge data stream lacks compressed checksum metadata")
        end
        entry
      end
      unless data_entries[0].uncompressed_size == expected_fixed_raw_size && data_entries[1].uncompressed_size == expected_fixed_raw_size
        raise CorruptPartError.new("Wide merge UInt64 or String-size raw length disagrees with count.txt")
      end
      maximum_value_bytes = mark_count * MAX_VALUE_FRAME_BYTES.to_u64
      if data_entries[2].uncompressed_size.not_nil! > maximum_value_bytes
        raise CorruptPartError.new("Wide merge String raw length exceeds the per-mark bound")
      end

      mark_entries = mark_names.map do |name|
        entry = checksums.entry(name) || raise(CorruptPartError.new("Wide merge mark checksum entry is missing"))
        unless !entry.compressed && entry.uncompressed_size.nil? && entry.uncompressed_hash.nil?
          raise CorruptPartError.new("Wide merge marks must use raw .mrk2 checksum metadata")
        end
        raise CorruptPartError.new("Wide merge mark file sizes disagree") unless entry.physical_size == expected_mark_size
        entry
      end
      index_entry = checksums.entry("primary.idx") || raise(CorruptPartError.new("Wide merge primary index checksum entry is missing"))
      unless !index_entry.compressed && index_entry.uncompressed_size.nil? && index_entry.uncompressed_hash.nil? &&
             index_entry.physical_size == (mark_count + 1_u64) * sizeof(UInt64).to_u64
        raise CorruptPartError.new("Wide merge primary.idx must be a raw one-key-per-mark index")
      end

      validate_mark_grid(directory, mark_names, data_entries, mark_entries, rows, mark_count, pending)
      validate_primary_index(directory, mark_count, index_entry, pending)
      Layout.new(path, rows, mark_count, data_names, mark_names, data_entries, mark_entries, index_entry)
    end

    private def self.read_metadata(directory : PartDirectory, name : String, expected_size : Int) : String
      info = directory.info(name)
      raise CorruptPartError.new("Wide merge metadata must be a regular file") unless info.type.file?
      raise CorruptPartError.new("Wide merge metadata size differs") unless info.size == expected_size
      String.new(read_observed_metadata(directory, name, info))
    end

    # Read the whole small file, with one extra byte to detect growth.
    # Never allocate from an unchecked size or follow a replacement symlink.
    private def self.read_observed_metadata(directory : PartDirectory, name : String, observed : File::Info, pending : PendingMetadata? = nil) : Bytes
      unless observed.file? && 0 <= observed.size <= EmbeddedMergeTreeTable::MAX_CHECKSUMS_BYTES
        raise CorruptPartError.new("Wide merge metadata is not a bounded regular file")
      end
      expected = observed.size.to_i
      {% if flag?(:unix) %}
        fd = directory.open_metadata(name)
        raise CorruptPartError.new("cannot open Wide merge metadata") if fd < 0
        file = MMapDataSource::ScopedDescriptor.new(fd)
        retained = false
        begin
          opened = file.info
          unless opened.file? && opened.size == expected && opened.same_file?(observed)
            raise CorruptPartError.new("Wide merge metadata changed before opening")
          end
          bytes = PendingMetadata.read_descriptor(fd, expected)
          if pending
            pending.retain(File.join(directory.path, name), observed, file, bytes)
            retained = true
          end
          bytes
        ensure
          file.close unless retained
        end
      {% else %}
        File.open(File.join(directory.path, name), "rb") do |file|
          opened = file.info
          unless opened.file? && opened.size == expected && opened.same_file?(observed)
            raise CorruptPartError.new("Wide merge metadata changed before opening")
          end
          bytes = Bytes.new(expected)
          file.read_fully(bytes)
          raise CorruptPartError.new("Wide merge metadata changed size while reading") if file.read_byte
          bytes
        end
      {% end %}
    end

    private def self.parse_count(bytes : String) : UInt64
      raise CorruptPartError.new("Wide merge count.txt is empty") if bytes.empty?
      value = 0_u64
      bytes.each_byte do |byte|
        unless byte >= '0'.ord.to_u8 && byte <= '9'.ord.to_u8
          raise CorruptPartError.new("Wide merge count.txt is not an unsigned decimal integer")
        end
        digit = (byte - '0'.ord.to_u8).to_u64
        raise CorruptPartError.new("Wide merge row count overflows UInt64") if value > (UInt64::MAX - digit) // 10_u64
        value = value * 10_u64 + digit
      end
      value
    end

    private def self.validate_plain_checksum(checksums : PartChecksums, name : String, bytes : Bytes) : Nil
      entry = checksums.entry(name) || raise(CorruptPartError.new("Wide merge metadata checksum entry is missing"))
      unless !entry.compressed && entry.uncompressed_size.nil? && entry.uncompressed_hash.nil? &&
             entry.physical_size == bytes.size.to_u64 && entry.file_hash == CityHashV1.file_hash(bytes)
        raise CorruptPartError.new("Wide merge metadata hash does not match checksums.txt")
      end
      nil
    end

    private def self.inspection_stream(directory : PartDirectory, name : String, expected : UInt64, pending : PendingMetadata?) : File | IO::Memory
      info = directory.info(name)
      unless info.file? && info.size.to_u64 == expected
        raise CorruptPartError.new("Wide merge mark or index type or size differs")
      end
      return File.open(File.join(directory.path, name), "rb") if expected > PendingMetadata::LIMIT
      IO::Memory.new(read_observed_metadata(directory, name, info, pending))
    end

    private def self.validate_mark_grid(
      directory : PartDirectory,
      mark_names : Array(String),
      data_entries : Array(PartChecksums::Entry),
      mark_entries : Array(PartChecksums::Entry),
      rows : UInt64,
      mark_count : UInt64,
      pending : PendingMetadata?,
    ) : Nil
      ios = [] of (File | IO::Memory)
      hashers = Array(CityHashV1::FileHasher).new(3) { CityHashV1::FileHasher.new }
      total_rows = 0_u64
      previous_offsets = [0_u64, 0_u64, 0_u64]
      data_sizes = data_entries.map(&.physical_size)

      begin
        mark_names.each_with_index { |file, lane| ios << inspection_stream(directory, file, mark_entries[lane].physical_size, pending) }
        bytes = Bytes.new(WidePart::MARK_SIZE)
        marks = Array(Mark).new(3)
        mark_count.times do |ordinal|
          marks.clear
          3.times do |lane|
            ios[lane].read_fully(bytes)
            hashers[lane].update(bytes)
            marks << Mark.new(read_u64(bytes, 0), read_u64(bytes, 8), read_u64(bytes, 16))
          end
          mark_rows = marks[0].rows
          unless mark_rows > 0_u64 && mark_rows <= MAX_ROWS_PER_MARK &&
                 marks[1].rows == mark_rows && marks[2].rows == mark_rows
            raise CorruptPartError.new("Wide merge mark row counts are invalid or differ")
          end
          raise CorruptPartError.new("Wide merge mark rows exceed count.txt") if mark_rows > rows - total_rows
          total_rows += mark_rows

          3.times do |lane|
            mark = marks[lane]
            unless mark.decompressed_offset == 0_u64 && mark.offset <= data_sizes[lane]
              raise CorruptPartError.new("Wide merge mark offset is invalid")
            end
            if ordinal == 0_u64
              raise CorruptPartError.new("Wide merge first mark does not begin at data offset zero") unless mark.offset == 0_u64
            elsif mark.offset < previous_offsets[lane]
              raise CorruptPartError.new("Wide merge mark offsets decrease")
            elsif lane < 2 && mark.offset == previous_offsets[lane]
              raise CorruptPartError.new("Wide merge fixed-width mark has an empty frame")
            end
            max_frame = lane == 2 ? MAX_VALUE_COMPRESSED_BYTES : MAX_KEY_COMPRESSED_BYTES
            if mark.offset - previous_offsets[lane] > max_frame.to_u64
              raise CorruptPartError.new("Wide merge mark frame exceeds its compressed bound")
            end
            previous_offsets[lane] = mark.offset
          end
        end

        3.times do |lane|
          ios[lane].read_fully(bytes)
          hashers[lane].update(bytes)
          sentinel = Mark.new(read_u64(bytes, 0), read_u64(bytes, 8), read_u64(bytes, 16))
          unless sentinel.offset == data_sizes[lane] && sentinel.decompressed_offset == 0_u64 && sentinel.rows == 0_u64
            raise CorruptPartError.new("Wide merge final mark sentinel is invalid")
          end
          if sentinel.offset < previous_offsets[lane]
            raise CorruptPartError.new("Wide merge final mark offset decreases")
          end
          if lane < 2 && sentinel.offset == previous_offsets[lane]
            raise CorruptPartError.new("Wide merge final fixed-width mark has an empty frame")
          end
          max_frame = lane == 2 ? MAX_VALUE_COMPRESSED_BYTES : MAX_KEY_COMPRESSED_BYTES
          if sentinel.offset - previous_offsets[lane] > max_frame.to_u64
            raise CorruptPartError.new("Wide merge final frame exceeds its compressed bound")
          end
          unless hashers[lane].finish == mark_entries[lane].file_hash
            raise CorruptPartError.new("Wide merge mark file hash does not match checksums.txt")
          end
          info = directory.info(mark_names[lane])
          unless info.file? && info.size.to_u64 == mark_entries[lane].physical_size
            raise CorruptPartError.new("Wide merge mark file changed size while inspecting")
          end
        end
        raise CorruptPartError.new("Wide merge mark rows do not equal count.txt") unless total_rows == rows
      ensure
        ios.each { |io| io.close unless io.closed? }
      end
      nil
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot validate Wide merge mark grid")
    end

    private def self.validate_primary_index(directory : PartDirectory, mark_count : UInt64, entry : PartChecksums::Entry, pending : PendingMetadata?) : Nil
      hasher = CityHashV1::FileHasher.new
      io = inspection_stream(directory, "primary.idx", entry.physical_size, pending)
      previous : UInt64? = nil
      begin
        bytes = Bytes.new(sizeof(UInt64))
        (mark_count + 1_u64).times do
          io.read_fully(bytes)
          hasher.update(bytes)
          key = read_u64(bytes, 0)
          if prior = previous
            raise CorruptPartError.new("Wide merge primary index keys decrease") if key < prior
          end
          previous = key
        end
        raise CorruptPartError.new("Wide merge primary index hash does not match checksums.txt") unless hasher.finish == entry.file_hash
        info = directory.info("primary.idx")
        raise CorruptPartError.new("Wide merge primary index changed size while inspecting") unless info.file? && info.size.to_u64 == entry.physical_size
      ensure
        io.close unless io.closed?
      end
      nil
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot validate Wide merge primary index")
    end

    # Shared by the small nested MarkReader and the metadata validator.
    def self.read_u64(bytes : Bytes, offset : Int) : UInt64
      IO::ByteFormat::LittleEndian.decode(UInt64, bytes[offset, sizeof(UInt64)])
    end

    private def read_u32(bytes : Bytes, offset : Int) : UInt32
      IO::ByteFormat::LittleEndian.decode(UInt32, bytes[offset, sizeof(UInt32)])
    end

    private def load_granule(pending : PendingMetadata? = nil) : Nil
      raise CorruptPartError.new("Wide merge cursor loaded too many granules") if @mark_count_seen >= @layout.mark_count
      key_mark = @mark_readers[0].current
      size_mark = @mark_readers[1].current
      value_mark = @mark_readers[2].current
      mark_rows = key_mark.rows
      unless mark_rows > 0_u64 && mark_rows <= MAX_ROWS_PER_MARK &&
             size_mark.rows == mark_rows && value_mark.rows == mark_rows
        raise CorruptPartError.new("Wide merge mark row counts differ while streaming")
      end
      if mark_rows > @rows - @loaded_rows ||
         (mark_rows == @rows - @loaded_rows) != (@mark_count_seen + 1_u64 == @layout.mark_count)
        raise CorruptPartError.new("Wide merge streaming mark rows disagree with count.txt")
      end
      key_end = @mark_readers[0].following.not_nil!.offset
      size_end = @mark_readers[1].following.not_nil!.offset
      value_end = @mark_readers[2].following.not_nil!.offset

      expected_key_bytes = checked_mul(mark_rows, sizeof(UInt64).to_u64).to_i
      @key_raw = read_wide_frame(0, key_mark.offset, key_end, expected_key_bytes, MAX_KEY_COMPRESSED_BYTES)
      @size_raw = read_wide_frame(1, size_mark.offset, size_end, expected_key_bytes, MAX_KEY_COMPRESSED_BYTES)

      @value_offset = 0_i32
      string_bytes = checked_string_bytes(mark_rows)
      @value_raw = if string_bytes == 0_u64
                     unless value_mark.offset == value_end
                       raise CorruptPartError.new("empty Wide merge String granule has a physical frame")
                     end
                     Bytes.empty
                   else
                     read_wide_frame(2, value_mark.offset, value_end, string_bytes.to_i, MAX_VALUE_COMPRESSED_BYTES)
                   end
      unless @value_raw.size.to_u64 == string_bytes
        raise CorruptPartError.new("Wide merge String frame length disagrees with its size stream")
      end

      first_key = self.class.read_u64(@key_raw, 0)
      # As with a buffered File, fetch index bytes only at the first
      # indexed key, after decoding the data lanes of the first granule.
      if pending && !@primary_index
        @primary_index = pending.open(File.join(@layout.path, "primary.idx"), @layout.index_entry.physical_size)
      end
      indexed_key = read_primary_key
      raise CorruptPartError.new("Wide merge primary index mark key disagrees with data") unless indexed_key == first_key
      @mark_rows = mark_rows.to_i
      @mark_row_offset = 0_u64
      @loaded_rows += mark_rows
      @mark_count_seen += 1_u64
      nil
    end

    # The decoded size lane contains exactly one UInt64 per row. Comparing
    # it with itself shifted by one word checks every adjacent pair, even
    # the last one. Only a uniform lane can use a single bounded product.
    private def checked_string_bytes(mark_rows : UInt64) : UInt64
      width = sizeof(UInt64)
      if @size_raw[width..] == @size_raw[0, @size_raw.size - width]
        size = self.class.read_u64(@size_raw, 0)
        if size > MAX_VALUE_FRAME_BYTES.to_u64 // mark_rows
          raise CorruptPartError.new("Wide merge String granule exceeds 16 MiB")
        end
        return size * mark_rows
      end

      string_bytes = 0_u64
      mark_rows.to_i.times do |row|
        size = self.class.read_u64(@size_raw, row * sizeof(UInt64))
        if size > MAX_VALUE_FRAME_BYTES.to_u64 - string_bytes
          raise CorruptPartError.new("Wide merge String granule exceeds 16 MiB")
        end
        string_bytes += size
      end
      string_bytes
    end

    private def read_wide_frame(lane : Int, start : UInt64, finish : UInt64, expected_bytes : Int32, max_compressed_bytes : Int) : Bytes
      if finish <= start || finish - start > max_compressed_bytes.to_u64 || finish > Int64::MAX.to_u64
        raise CorruptPartError.new("Wide merge frame range is empty, reversed, or over its bound")
      end
      length = (finish - start).to_i
      @compressed = Bytes.new(length) if length > @compressed.size
      bytes = @compressed[0, length]
      io = @data_files[lane]
      raise CorruptPartError.new("Wide merge data is not contiguous") unless start == @data_sizes[lane]
      {% if flag?(:linux) && flag?(:gnu) && (flag?(:x86_64) || flag?(:aarch64)) %}
        if lane == 2
          @read_ahead.through(finish) do |offset, count|
            LibMergeAdvice.posix_fadvise(io.fd, offset, count, LibMergeAdvice::POSIX_FADV_WILLNEED)
          end
        end
      {% end %}
      io.read_fully(bytes)

      raise CorruptPartError.new("truncated Wide merge frame") if bytes.size < CompressedBlock::FRAME_HEADER_SIZE
      method = bytes[CompressedBlock::CHECKSUM_SIZE]
      unless method == CompressedBlock::METHOD_LZ4 ||
             (lane < 2 && (method == CompressedBlock::METHOD_T64 ||
             (method == CompressedBlock::METHOD_MULTIPLE && CompressedBlock.t64_chain?(bytes[CompressedBlock::FRAME_HEADER_SIZE..]))))
        raise CorruptPartError.new("unsupported Wide merge lane codec")
      end
      compressed_size = read_u32(bytes, CompressedBlock::CHECKSUM_SIZE + 1).to_u64
      unless compressed_size >= CompressedBlock::HEADER_SIZE.to_u64 &&
             compressed_size + CompressedBlock::CHECKSUM_SIZE.to_u64 == bytes.size.to_u64
        raise CorruptPartError.new("Wide merge frame size disagrees with mark offsets")
      end
      expected_checksum = {self.class.read_u64(bytes, 0), self.class.read_u64(bytes, 8)}
      actual_checksum = CityHashV1.hash128(bytes[CompressedBlock::CHECKSUM_SIZE, compressed_size.to_i])
      raise CorruptPartError.new("Wide merge compressed frame checksum does not match") unless actual_checksum == expected_checksum

      # Expected lengths were bounded by the mark grid and the checked
      # String length sum before any allocation or literal borrowing.
      unless read_u32(bytes, CompressedBlock::CHECKSUM_SIZE + 5) == expected_bytes
        raise CorruptPartError.new("Wide merge frame length disagrees with its mark")
      end
      output = borrow_literal_payload(bytes, expected_bytes) if lane == 2
      unless output
        frame = if method == CompressedBlock::METHOD_LZ4
                  padded = expected_bytes + LZ4::PADDING_SIZE
                  target = @decoded[lane].buffer_for(padded)[0, padded]
                  CompressedBlock.decode_frame_into_disjoint_padded_destination(
                    bytes, 0_i64, target, max_compressed_bytes.to_i64, expected_bytes.to_i64)
                else
                  # The exact outer length was checked above. A full-width
                  # intermediate can include one partial matrix and headers.
                  CompressedBlock.decode_frame_into(bytes, 0_i64, @decoded[lane],
                    max_compressed_bytes.to_i64, MAX_KEY_FRAME_BYTES.to_i64 + 26)
                end
        raise CorruptPartError.new("Wide merge compressed frame did not consume its mark range") unless frame.end_offset == bytes.size.to_i64
        output = frame.output
      end
      @data_hashers[lane].update(bytes)
      @data_sizes[lane] = checked_add(@data_sizes[lane], bytes.size.to_u64)
      @raw_hashers[lane].update(output)
      @raw_sizes[lane] = checked_add(@raw_sizes[lane], output.size.to_u64)
      output
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot read Wide merge data frame")
    end

    # Recognize only a complete, canonical final literal sequence. Derive
    # the prefix from the bounded output size, never from an untrusted run
    # of extension bytes. Anything else goes through the full LZ4 decoder.
    private def borrow_literal_payload(frame : Bytes, size : Int32) : Bytes?
      cursor = CompressedBlock::FRAME_HEADER_SIZE
      extensions = size < 15 ? 0 : (size - 15) // 255 + 1
      return nil unless frame.size == cursor + 1 + extensions + size
      return nil unless frame[cursor] == ({size, 15}.min << 4)
      cursor += 1
      if extensions > 0
        (extensions - 1).times do
          return nil unless frame[cursor] == 255
          cursor += 1
        end
        return nil unless frame[cursor] == (size - 15) % 255
        cursor += 1
      end
      frame[cursor, size]
    end

    private def read_primary_key : UInt64
      bytes = Bytes.new(sizeof(UInt64))
      (@primary_index || raise(CorruptPartError.new("Wide merge primary index is closed"))).read_fully(bytes)
      @primary_hasher.update(bytes)
      self.class.read_u64(bytes, 0)
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot read Wide merge primary index")
    end

    @[AlwaysInline]
    private def expose_current_row : Nil
      offset = @mark_row_offset.to_i
      key = self.class.read_u64(@key_raw, offset * sizeof(UInt64))
      raise CorruptPartError.new("Wide merge source keys decrease") if key < @key
      @key = key

      byte_length = self.class.read_u64(@size_raw, offset * sizeof(UInt64)).to_i
      if @value_offset.to_i > @value_raw.size - byte_length
        raise CorruptPartError.new("Wide merge String sizes exceed their frame")
      end
      @value = @value_raw[@value_offset.to_i, byte_length]
      nil
    end

    private def verify_eof! : Nil
      raise CorruptPartError.new("Wide merge cursor did not consume every mark") unless @mark_count_seen == @layout.mark_count
      sentinel_key = read_primary_key
      raise CorruptPartError.new("Wide merge primary index final key disagrees with data") unless sentinel_key == @key
      index_entry = @layout.index_entry
      raise CorruptPartError.new("Wide merge primary index is closed") unless @primary_index
      unless @primary_hasher.finish == index_entry.file_hash && File.size(File.join(@layout.path, "primary.idx")).to_u64 == index_entry.physical_size
        raise CorruptPartError.new("Wide merge primary index hash or size does not match checksums.txt")
      end

      3.times do |lane|
        data_entry = @layout.data_entries[lane]
        unless @data_sizes[lane] == data_entry.physical_size && @data_hashers[lane].finish == data_entry.file_hash &&
               @raw_sizes[lane] == data_entry.uncompressed_size.not_nil! &&
               @raw_hashers[lane].finish == data_entry.uncompressed_hash.not_nil!
          raise CorruptPartError.new("Wide merge data or raw hash does not match checksums.txt")
        end
        unless File.size(@data_files[lane].path).to_u64 == data_entry.physical_size
          raise CorruptPartError.new("Wide merge data file changed size while reading")
        end
      end
      @mark_readers.each(&.finish)
      nil
    end

    private def checked_mul(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Wide merge size arithmetic overflows") if right != 0_u64 && left > UInt64::MAX // right
      left * right
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Wide merge size arithmetic overflows") if left > UInt64::MAX - right
      left + right
    end
  end
end

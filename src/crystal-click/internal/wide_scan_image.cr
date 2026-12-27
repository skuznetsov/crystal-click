module CrystalClick
  # Owns read-only mappings for the selected ordinary Wide numeric streams in
  # one part for a scan session. Readers borrow the mappings and the caller
  # manages their lifetime across scans.
  class WideScanImage
    getter mapping_count : UInt64
    getter mapped_bytes : UInt64

    @files : Hash(String, MMapDataSource::MappedFile)
    @closed : Bool

    def self.open(
      paths : Array(String),
      max_size : Int64 = WidePart::MAX_DATA_FILE_BYTES,
      shared : Bool = false,
    ) : WideScanImage
      new(paths, max_size, shared)
    end

    # :nodoc:
    # Bind one immutable data file to its admission identity. Check the
    # descriptor itself before mmap, including a no-follow open on Unix.
    def self.open_bound(path : String, expected : File::Info) : WideScanImage
      new([path], WidePart::MAX_DATA_FILE_BYTES, true, expected)
    end

    private def initialize(paths : Array(String), max_size : Int64, shared : Bool, expected : File::Info? = nil)
      @files = Hash(String, MMapDataSource::MappedFile).new
      @closed = false
      @mapping_count = 0_u64
      @mapped_bytes = 0_u64
      begin
        paths.each { |path| map_file(path, max_size, shared, expected) }
      rescue ex
        begin
          close
        rescue cleanup_error : Error
          raise MMapCleanupError.new(ex, cleanup_error)
        end
        raise ex
      end
    end

    # Returns the exact-size read-only data bytes for a stream preopened by
    # `open`. Concurrent consumers only read the sealed hash and the mmap.
    def bytes_for(path : String) : Bytes
      raise CorruptPartError.new("Wide scan image is closed") if @closed
      @files[path]?.try(&.bytes) || raise(CorruptPartError.new("Wide scan image does not contain the selected stream"))
    end

    def close : Nil
      return nil if @closed
      @closed = true
      first_error = nil.as(Error?)
      @files.each_value do |file|
        begin
          file.close
        rescue ex : Error
          first_error ||= ex
        end
      end
      @files.clear
      raise first_error.not_nil! if first_error
      nil
    end

    private def map_file(path : String, max_size : Int64, shared : Bool, expected : File::Info?) : Nil
      raise CorruptPartError.new("Wide scan image is closed") if @closed
      return nil if @files.has_key?(path)

      size = expected.try(&.size) || File.size(path)
      raise CorruptPartError.new("data file exceeds limit") if size <= 0 || size > max_size
      file = if expected
               {% if flag?(:unix) %}
                 MMapDataSource.open_mapped_file_without_following(path, size, max_size) do |opened|
                   unless expected.same_file?(opened) && expected.modification_time == opened.modification_time
                     raise CorruptPartError.new("Wide data source changed before mmap")
                   end
                 end
               {% else %}
                 raise UnsupportedFormatError.new("Bound Wide mappings require Unix")
               {% end %}
             else
               MMapDataSource.open_mapped_file(path, size, max_size, shared: shared)
             end
      @files[path] = file
      @mapping_count += 1_u64
      @mapped_bytes += file.bytes.size.to_u64
      nil
    end
  end
end

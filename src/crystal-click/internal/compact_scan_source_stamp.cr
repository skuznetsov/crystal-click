module CrystalClick
  # :nodoc:
  # A file identity sampled in one lstat. Change time detects ordinary
  # in-place writes even when the writer restores the previous mtime.
  struct PartScanSourceStamp
    getter info : File::Info

    def initialize(@info : File::Info, @change_time : {Int64, Int64})
    end

    def self.read(path : String, *, directory : Bool = false, label : String = "Compact data file") : self
      {% if flag?(:unix) %}
        unless LibC.lstat(path, out stat) == 0
          raise CorruptPartError.new("#{label} is missing or inaccessible")
        end
        info = File::Info.new(stat)
        unless directory ? info.directory? : info.file?
          raise CorruptPartError.new(directory ? "#{label} is not a directory" : "#{label} is not a regular file")
        end
        time = {% if flag?(:darwin) %}
                 stat.st_ctimespec
               {% else %}
                 stat.st_ctim
               {% end %}
        new(info, {time.tv_sec.to_i64, time.tv_nsec.to_i64})
      {% else %}
        raise UnsupportedFormatError.new("Part scan source stamps require Unix file status")
      {% end %}
    end

    def matches?(other : self) : Bool
      @change_time == other.@change_time && @info.same_file?(other.info) &&
        @info.size == other.info.size && @info.modification_time == other.info.modification_time
    end
  end

  # :nodoc:
  alias CompactScanSourceStamp = PartScanSourceStamp
end

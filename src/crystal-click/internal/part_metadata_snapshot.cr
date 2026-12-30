module CrystalClick
  # A fresh, bounded image for one metadata observation. The caller supplies
  # the no-follow stat and its own format limit. Never retry a changed image
  # by reopening the path, even when the observed length still matches.
  private module PartMetadataSnapshot
    def self.read!(path : String, stamp : File::Info, limit : Int64) : Bytes
      read?(path, stamp, limit) || raise CorruptPartError.new("#{File.basename(path)} changed while reading")
    end

    def self.read?(path : String, stamp : File::Info, limit : Int64) : Bytes?
      return unless stamp.file? && 0 <= stamp.size <= limit && stamp.size < Int32::MAX
      {% if flag?(:linux) || flag?(:darwin) %}
        # Catalog checks run on short-lived isolated workers. A blocking
        # regular-file open must not create a per-worker event loop.
        # Keep O_NONBLOCK for a FIFO substituted after the path check.
        path.check_no_null_byte
        flags = LibC::O_RDONLY | LibC::O_NOFOLLOW | LibC::O_NONBLOCK | LibC::O_CLOEXEC
        fd, error = Fiber.syscall do
          result = LibC.open(path, flags)
          {result, Errno.value}
        end
        raise File::Error.from_os_error("Error opening file with mode 'r'", error, file: path) if fd == -1
        file = MMapDataSource::ScopedDescriptor.new(fd)
        begin
          info = file.info
          return unless info.file? && info.same_file?(stamp) && info.size == stamp.size &&
                        info.modification_time == stamp.modification_time
          read_exact(file.fd, stamp.size.to_i)
        ensure
          file.close
        end
      {% else %}
        info = File.info?(path, follow_symlinks: false)
        return unless info && info.file? && info.same_file?(stamp) && info.size == stamp.size &&
                      info.modification_time == stamp.modification_time
        File.open(path, "rb") do |file|
          opened = file.info
          return unless opened.file? && opened.same_file?(stamp) && opened.size == stamp.size &&
                        opened.modification_time == stamp.modification_time
          bytes = Bytes.new(stamp.size.to_i)
          file.read_fully(bytes)
          bytes if file.read_byte.nil?
        end
      {% end %}
    end

    {% if flag?(:linux) || flag?(:darwin) %}
      def self.read_exact(fd : Int32, size : Int32) : Bytes?
        return unless 0 <= size < Int32::MAX
        # Leave one byte for an EOF probe, including empty metadata.
        buffer = Bytes.new(size + 1)
        offset = 0
        loop do
          rest = buffer[offset..]
          n = LibC.read(fd, rest.to_unsafe, rest.size)
          if n < 0
            next if Errno.value == Errno::EINTR
            raise IO::Error.from_errno("Error reading metadata")
          end
          return offset == size ? buffer[0, size] : nil if n == 0
          offset += n.to_i
          return if offset > size
        end
      end
    {% end %}
  end
end

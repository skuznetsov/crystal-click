module CrystalClick
  private class WidePartMetadataFiles
    private def self.metadata_info(file : String, name : String) : File::Info
      info = File.info(file, follow_symlinks: false)
      raise CorruptPartError.new("#{name} must not be a symbolic link") if info.symlink?
      raise CorruptPartError.new("#{name} is not a regular file") unless info.file?
      info
    end

    def self.read_metadata_file(path : String, name : String, require_regular : Bool = false) : String
      file = File.join(path, name)
      stamp = if require_regular
                info = File.info?(file, follow_symlinks: false) || raise(InvalidPartError.new("#{name} is missing or inaccessible"))
                raise CorruptPartError.new("#{name} must not be a symbolic link") if info.type.symlink?
                raise CorruptPartError.new("#{name} is not a regular file") unless info.type.file?
                info
              else
                metadata_info(file, name)
              end
      size = stamp.size
      raise UnsupportedFormatError.new("#{name} exceeds metadata limit") if size > WidePart::MAX_METADATA_FILE_BYTES
      text = String.new(PartMetadataSnapshot.read!(file, stamp, WidePart::MAX_METADATA_FILE_BYTES))
      raise UnsupportedFormatError.new("#{name} must end with LF") if text.empty? || text.bytesize != size || text.byte_at(text.bytesize - 1) != 10
      text
    end

    def self.read_default_codec(path : String) : String
      file = File.join(path, "default_compression_codec.txt")
      stamp = metadata_info(file, "default_compression_codec.txt")
      size = stamp.size
      raise UnsupportedFormatError.new("default codec exceeds metadata limit") if size > WidePart::MAX_CODEC_FILE_BYTES
      codec = String.new(PartMetadataSnapshot.read!(file, stamp, WidePart::MAX_CODEC_FILE_BYTES))
      unless codec.bytesize == size && (codec == "CODEC(LZ4)" || codec == "CODEC(ZSTD(1))")
        raise UnsupportedFormatError.new("only CODEC(LZ4) and CODEC(ZSTD(1)) are supported")
      end
      codec
    end

    def self.parse_count_file(path : String, name : String) : UInt64
      file = File.join(path, name)
      stamp = metadata_info(file, name)
      size = stamp.size
      raise CorruptPartError.new("invalid row count") if size == 0 || size > 32
      text = String.new(PartMetadataSnapshot.read!(file, stamp, 32_i64))
      raise CorruptPartError.new("invalid row count") unless text.bytesize == size
      WidePart.parse_count_metadata(text, UInt64::MAX)
    end
  end
end

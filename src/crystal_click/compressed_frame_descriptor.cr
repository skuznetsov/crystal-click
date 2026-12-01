module CrystalClick
  # Header-indexed frame metadata. The payload checksum is intentionally
  # verified only when a consumer touches this frame.
  struct CompressedFrameDescriptor
    getter compressed_offset : Int64
    getter end_offset : Int64
    getter logical_start : Int64
    getter logical_end : Int64

    # Store the method byte in the low eight bits. Bit 8 marks unsupported
    # descriptor methods, so direct word/header equality also proves support.
    @method_word : UInt16

    def initialize(
      @compressed_offset : Int64,
      @end_offset : Int64,
      @logical_start : Int64,
      @logical_end : Int64,
      method : UInt8,
    )
      valid_method = method == CompressedBlock::METHOD_LZ4 ||
                     method == CompressedBlock::METHOD_ZSTD ||
                     method == CompressedBlock::METHOD_MULTIPLE
      @method_word = valid_method ? method.to_u16 : (method.to_u16 | 0x0100_u16)
    end

    def method : UInt8
      @method_word.to_u8!
    end

    # :nodoc:
    # Combines exact method equality with the unsupported-method marker.
    def live_method_mismatch(method : UInt8) : Int64
      (@method_word ^ method.to_u16).to_i64
    end

    def compressed_size : Int64
      end_offset - compressed_offset - CompressedBlock::CHECKSUM_SIZE
    end

    def decompressed_size : Int64
      logical_end - logical_start
    end
  end
end

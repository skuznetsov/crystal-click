module CrystalClick
  # Header-indexed frame metadata. The payload checksum is intentionally
  # verified only when a consumer touches this frame.
  struct CompressedFrameDescriptor
    # :nodoc:
    private PACKED_SIZE_BITS = 27
    # :nodoc:
    private PACKED_METHOD_SHIFT = PACKED_SIZE_BITS * 2
    # :nodoc:
    private PACKED_REPRESENTABLE_BIT = 1_u64 << 63
    # :nodoc:
    private PACKED_MAX_FRAME_SIZE = CompressedStreamLimits::DEFAULT_MAX_FRAME_COMPRESSED_BYTES

    getter compressed_offset : Int64
    getter end_offset : Int64
    getter logical_start : Int64
    getter logical_end : Int64

    # This UInt64 occupies the same eight-byte aligned slot as the previous
    # UInt16 method word. It stores two exact 27-bit sizes, the method byte,
    # an unsupported-method marker, and a representability marker.
    @frame_word : UInt64

    def initialize(
      @compressed_offset : Int64,
      @end_offset : Int64,
      @logical_start : Int64,
      @logical_end : Int64,
      method : UInt8,
    )
      valid_method = method == CompressedBlock::METHOD_LZ4 ||
                     method == CompressedBlock::METHOD_ZSTD ||
                     method == CompressedBlock::METHOD_MULTIPLE || method == CompressedBlock::METHOD_T64
      method_word = valid_method ? method.to_u16 : (method.to_u16 | 0x0100_u16)
      word = method_word.to_u64 << PACKED_METHOD_SHIFT

      # Endpoints are public constructor inputs. Compute their deltas in a
      # wider signed type so malformed Int64 extrema never wrap into an
      # apparently valid packed size.
      compressed_size = @end_offset.to_i128 - @compressed_offset.to_i128 - CompressedBlock::CHECKSUM_SIZE.to_i128
      decompressed_size = @logical_end.to_i128 - @logical_start.to_i128
      representable =
        compressed_size >= CompressedBlock::HEADER_SIZE.to_i128 &&
          compressed_size <= PACKED_MAX_FRAME_SIZE.to_i128 &&
          decompressed_size >= 1_i128 &&
          decompressed_size <= PACKED_MAX_FRAME_SIZE.to_i128

      if representable
        # The 64 MiB maximum is 2^26, exactly within each 27-bit field.
        word |= compressed_size.to_u64
        word |= decompressed_size.to_u64 << PACKED_SIZE_BITS
        word |= PACKED_REPRESENTABLE_BIT
      end
      @frame_word = word
    end

    def method : UInt8
      packed_method_word.to_u8!
    end

    # :nodoc:
    # Exact size/method mismatch for the live geometry fast path. The high-bit
    # guard prevents wider custom-limit headers from aliasing the packed fields.
    def live_frame_word_mismatch(method : UInt8, compressed_size : Int64, decompressed_size : Int64) : UInt64
      return UInt64::MAX if compressed_size < 0 || decompressed_size < 0

      live_word = compressed_size.to_u64 |
                  (decompressed_size.to_u64 << PACKED_SIZE_BITS) |
                  (method.to_u64 << PACKED_METHOD_SHIFT) |
                  PACKED_REPRESENTABLE_BIT
      high_size_bits = ((compressed_size | decompressed_size) >> PACKED_SIZE_BITS).to_u64
      (@frame_word ^ live_word) | high_size_bits
    end

    def compressed_size : Int64
      end_offset - compressed_offset - CompressedBlock::CHECKSUM_SIZE
    end

    def decompressed_size : Int64
      logical_end - logical_start
    end

    private def packed_method_word : UInt16
      ((@frame_word >> PACKED_METHOD_SHIFT) & 0x01ff_u64).to_u16
    end
  end
end

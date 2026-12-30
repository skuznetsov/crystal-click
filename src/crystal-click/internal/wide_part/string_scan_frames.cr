module CrystalClick
  class WidePart
    # Only the synchronous staged comparison can own this allocation.
    # Remember one whole padded allocation, never a mark slice or mapping.
    private class StagedStringBuffer
      @bytes = Bytes.empty

      def allocate(size : Int32) : Bytes
        bytes = Bytes.new(size)
        @bytes = bytes if @bytes.empty? && size > (256 << 10)
        bytes
      end

      def release : Nil
        bytes = @bytes
        return if bytes.empty?
        @bytes = Bytes.empty
        Intrinsics.memset(bytes.to_unsafe.as(Void*), 0_u8, LibC::SizeT.new(bytes.size), true)
        GC.free(bytes.to_unsafe.as(Void*))
      end
    end

    # An ordinary range also decodes the frame at the next mark, even
    # when none of its output belongs to this mark. Preserve that check.
    # Each stream owns one bounded lookahead for the duration of one part.
    # Neither the mapping nor reusable decoder storage may escape to a batch.
    private class StringScanFrames
      private MAX_INPUT  = 2 * 1024 * 1024
      private MAX_OUTPUT = 4 * 1024 * 1024

      @pending : Tuple(Int64, Bytes, CompressedBlock::Frame)?
      @owned = Bytes.empty
      @workspace : CompressedBlock::DecodeWorkspace?
      @mapping : CompactRetainedDataMappingCache?

      def initialize(@staged : StagedStringBuffer? = nil)
      end

      def self.open(staged : StagedStringBuffer? = nil, & : self -> Nil) : Nil
        frames = new(staged)
        callback_error = nil.as(Exception?)
        begin
          yield frames
        rescue ex
          callback_error = ex
          raise ex
        ensure
          begin
            frames.close
          rescue cleanup_error : Error
            raise MMapCleanupError.new(callback_error, cleanup_error) if callback_error
            raise cleanup_error
          end
        end
      end

      # The shared mapping owner reopens the path without following symlinks
      # and checks the descriptor, size, inode and mtime on every mark.
      def mapping(path : String, size : Int64) : CompactRetainedDataMappingCache
        @mapping ||= CompactRetainedDataMappingCache.new(path, size)
      end

      def close : Nil
        @mapping.try &.close
      end

      # A writable batch must never alias a frame still needed by the
      # next mark, even if the current selection spans its entire output.
      def transfer?(bytes : Bytes) : Bool
        return false if @pending || @owned.size != bytes.size || @owned.to_unsafe != bytes.to_unsafe
        @owned = Bytes.empty
        true
      end

      def decode?(data : Bytes, offset : Int64, retain : Bool) : CompressedBlock::Frame?
        pending = @pending
        @pending = nil
        @owned = Bytes.empty
        if pending && pending[0] == offset
          _, encoded, frame = pending
          if offset <= data.size.to_i64 - encoded.size && data[offset.to_i, encoded.size] == encoded
            @pending = pending if retain
            @owned = frame.output
            return frame
          end
        end

        # The generic decoder handles other codecs, large frames and bad
        # bounds. Never size an allocation from an unchecked frame header.
        return unless 0 <= offset <= data.size.to_i64 - CompressedBlock::FRAME_HEADER_SIZE
        header = offset.to_i + CompressedBlock::CHECKSUM_SIZE
        method = data[header]
        lz4 = method == CompressedBlock::METHOD_LZ4
        return unless lz4 || method == CompressedBlock::METHOD_T64 || method == CompressedBlock::METHOD_MULTIPLE
        compressed = IO::ByteFormat::LittleEndian.decode(UInt32, data[header + 1, 4])
        size = IO::ByteFormat::LittleEndian.decode(UInt32, data[header + 5, 4])
        return unless CompressedBlock::HEADER_SIZE <= compressed <= MAX_INPUT - CompressedBlock::CHECKSUM_SIZE
        length = CompressedBlock::CHECKSUM_SIZE + compressed.to_i
        return unless length <= data.size - offset && 0 < size <= MAX_OUTPUT

        # Decode the private snapshot itself. Reopen the live stream at
        # each mark and compare the entire frame before consuming it again.
        encoded = data[offset.to_i, length]
        encoded = encoded.dup if retain
        decoded = if lz4
                    capacity = size.to_i + LZ4::PADDING_SIZE
                    buffer = @staged.try(&.allocate(capacity)) || Bytes.new(capacity)
                    CompressedBlock.decode_frame_into_disjoint_padded_destination(
                      encoded, 0_i64, buffer, MAX_FRAME_COMPRESSED_BYTES, MAX_FRAME_DECOMPRESSED_BYTES)
                  else
                    workspace = @workspace ||= CompressedBlock::DecodeWorkspace.new(padded_lz4: true)
                    workspace.decode_owned(encoded, MAX_FRAME_COMPRESSED_BYTES, MAX_FRAME_DECOMPRESSED_BYTES)
                  end
        frame = CompressedBlock::Frame.new(offset + decoded.end_offset, decoded.output)
        @owned = frame.output
        @pending = {offset, encoded, frame} if retain
        frame
      end
    end
  end
end

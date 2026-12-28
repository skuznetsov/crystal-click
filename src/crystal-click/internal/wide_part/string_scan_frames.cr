module CrystalClick
  class WidePart
    # An ordinary range also decodes the frame at the next mark, even
    # when none of its output belongs to this mark. Preserve that check.
    # Keep at most one such LZ4 frame for this raw stream and this scan.
    private class StringScanFrames
      private MAX_INPUT  = 2 * 1024 * 1024
      private MAX_OUTPUT = 4 * 1024 * 1024

      @pending : Tuple(Int64, Bytes, CompressedBlock::Frame)?
      @owned = Bytes.empty

      # Only complete, privately decoded buffers survive workspace reuse.
      def owns?(bytes : Bytes) : Bool
        @owned.size == bytes.size && @owned.to_unsafe == bytes.to_unsafe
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
        return unless data[header] == CompressedBlock::METHOD_LZ4
        compressed = IO::ByteFormat::LittleEndian.decode(UInt32, data[header + 1, 4])
        size = IO::ByteFormat::LittleEndian.decode(UInt32, data[header + 5, 4])
        return unless CompressedBlock::HEADER_SIZE <= compressed <= MAX_INPUT - CompressedBlock::CHECKSUM_SIZE
        length = CompressedBlock::CHECKSUM_SIZE + compressed.to_i
        return unless length <= data.size - offset && 0 < size <= MAX_OUTPUT

        # Decode the private snapshot itself. Reopen the live stream at
        # each mark and compare the entire frame before consuming it again.
        encoded = data[offset.to_i, length]
        encoded = encoded.dup if retain
        buffer = Bytes.new(size.to_i + LZ4::PADDING_SIZE)
        decoded = CompressedBlock.decode_frame_into_disjoint_padded_destination(
          encoded, 0_i64, buffer, MAX_FRAME_COMPRESSED_BYTES, MAX_FRAME_DECOMPRESSED_BYTES)
        frame = CompressedBlock::Frame.new(offset + decoded.end_offset, decoded.output)
        @owned = frame.output
        @pending = {offset, encoded, frame} if retain
        frame
      end
    end
  end
end

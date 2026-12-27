module CrystalClick
  # :nodoc:
  # Shared boundary-frame decoder. Callers supply their checked index.
  module CompactScanFrameDecoder
    private def result_storage(size : Int32) : Bytes
      Bytes.new(size)
    end

    private def read_bound(data : Bytes, index : CompressedFrameIndex, start : Int64, finish : Int64, budget : CompressedStreamBudget) : Bytes
      if finish > index.logical_size
        raise ArgumentError.new("logical range is outside the decompressed stream")
      end
      bounds = index.touched_frame_bounds(start, finish)
      hit = nil.as(CompressedFrameFingerprint?)
      if expected = @fingerprint
        if bounds[0] < bounds[1]
          frame = index.frames[bounds[0]]
          if CompressedMarkReader.fingerprint_matches_frame?(expected, frame)
            checksum = CompressedMarkReader.verify_frame_checksum!(data, frame)
            hit = expected if checksum == expected.checksum
          end
        end
      end

      decoded_work = 0_i64
      padded_destination = false
      frame_index = bounds[0]
      while frame_index < bounds[1]
        frame = index.frames[frame_index]
        unless hit && frame_index == bounds[0]
          decoded_work = CompressedMarkReader.checked_add(decoded_work, frame.decompressed_size, "decoded work")
          if frame.method == CompressedBlock::METHOD_LZ4 &&
             frame.logical_start >= start && frame.logical_end <= finish
            padded_destination = true
          end
          if frame.method == CompressedBlock::METHOD_MULTIPLE
            nested = CompressedMarkReader.multiple_nested_size(data, frame, budget.limits)
            decoded_work = CompressedMarkReader.checked_add(decoded_work, nested, "nested decoded work")
          end
        end
        frame_index += 1
      end
      budget.reserve_decoded_bytes(decoded_work)
      budget.reserve_result_bytes(finish - start)
      size = (finish - start).to_i
      # The transport charges logical result bytes. The extra seven private
      # bytes are physical padding, allocated only for eligible LZ4 frames.
      padded_destination = false if size > Int32::MAX - LZ4::PADDING_SIZE
      {% if flag?(:nested_columnar_profile) %}
        storage_started = Time.instant
      {% end %}
      storage = result_storage(size + (padded_destination ? LZ4::PADDING_SIZE : 0))
      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.storage_ns += NestedColumnarProfile.elapsed(storage_started)
          prof.storage_calls += 1
        end
      {% end %}
      result = storage[0, size]
      next_fingerprint = nil.as(CompressedFrameFingerprint?)
      next_decoded = nil.as(Bytes?)
      keep_previous = false
      workspace = nil.as(CompressedBlock::DecodeWorkspace?)
      frame_index = bounds[0]
      while frame_index < bounds[1]
        frame = index.frames[frame_index]
        if hit && frame_index == bounds[0]
          decoded = @decoded || raise CorruptPartError.new("Compact scan frame cursor lost its decoded frame")
          CompressedMarkReader.copy_interval(decoded, frame, start, finish, result, -start)
          keep_previous = true if frame.logical_end > finish
        else
          checksum = CompressedMarkReader.verify_frame_checksum!(data, frame)
          fingerprint = CompressedFrameFingerprint.from_authenticated_frame(frame, checksum)
          if frame.logical_end > finish && CompressedMarkReader.supports_frame_destination?(frame)
            decoded = Bytes.new(frame.decompressed_size.to_i)
            CompressedMarkReader.decode_indexed_frame(data, frame, nil, budget.limits, decoded)
            CompressedMarkReader.copy_interval(decoded, frame, start, finish, result, -start)
            next_fingerprint = fingerprint
            next_decoded = decoded
          elsif frame.logical_start >= start && frame.logical_end <= finish && CompressedMarkReader.supports_frame_destination?(frame)
            {% if flag?(:nested_columnar_profile) %}
              if prof = NestedColumnarProfile.current?
                prof.direct_decode_calls += 1
                prof.direct_decode_bytes += frame.decompressed_size
              end
            {% end %}
            offset = (frame.logical_start - start).to_i
            frame_size = frame.decompressed_size.to_i
            if padded_destination && frame.method == CompressedBlock::METHOD_LZ4
              # The private extent cannot alias the mapped input. Frames are
              # visited in ascending order, so any padding within the result
              # is overwritten by subsequent frames before publication.
              CompressedMarkReader.decode_indexed_frame(
                data, frame, nil, budget.limits, storage[offset, frame_size + LZ4::PADDING_SIZE],
                disjoint_padded: true,
              )
            else
              CompressedMarkReader.decode_indexed_frame(data, frame, nil, budget.limits, result[offset, frame_size])
            end
          else
            workspace ||= CompressedBlock::DecodeWorkspace.new
            decoded = CompressedMarkReader.decode_indexed_frame(data, frame, workspace, budget.limits)
            CompressedMarkReader.copy_interval(decoded, frame, start, finish, result, -start)
          end
        end
        frame_index += 1
      end
      unless keep_previous
        @fingerprint = next_fingerprint
        @decoded = next_decoded
      end
      result
    end
  end
end

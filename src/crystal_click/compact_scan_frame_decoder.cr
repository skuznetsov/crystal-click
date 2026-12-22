module CrystalClick
  # :nodoc:
  # Shared boundary-frame decoder. Callers supply their checked index.
  module CompactScanFrameDecoder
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
      frame_index = bounds[0]
      while frame_index < bounds[1]
        frame = index.frames[frame_index]
        unless hit && frame_index == bounds[0]
          decoded_work = CompressedMarkReader.checked_add(decoded_work, frame.decompressed_size, "decoded work")
          if frame.method == CompressedBlock::METHOD_MULTIPLE
            nested = CompressedMarkReader.multiple_nested_size(data, frame, budget.limits)
            decoded_work = CompressedMarkReader.checked_add(decoded_work, nested, "nested decoded work")
          end
        end
        frame_index += 1
      end
      budget.reserve_decoded_bytes(decoded_work)
      budget.reserve_result_bytes(finish - start)
      result = Bytes.new((finish - start).to_i)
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
            CompressedMarkReader.decode_indexed_frame(data, frame, nil, budget.limits, result[(frame.logical_start - start).to_i, frame.decompressed_size.to_i])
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

module CrystalClick
  # :nodoc:
  # Consecutive disjoint marks can share only the final frame of the prior
  # range. Keep one owned decoded frame, never a view into a live mapping.
  class CompactScanFrameCursor
    @index : CompressedFrameIndex?
    @fingerprint : CompressedFrameFingerprint?
    @decoded : Bytes?

    def initialize(@budget : CompressedStreamBudget)
      @index = nil
      @fingerprint = nil
      @decoded = nil
    end

    # The caller supplies the current live mapping. Cached bytes never escape
    # this object; each result is a detached allocation.
    def read(data : Bytes, start : Int64, finish : Int64, budget : CompressedStreamBudget) : Bytes
      unless @budget.same?(budget)
        raise ArgumentError.new("Compact scan frame cursor requires its original transport budget")
      end
      previous = @index
      same_geometry = if previous
                        begin
                          previous.validate_data_geometry_readonly!(data, budget.limits)
                          true
                        rescue CorruptPartError
                          false
                        end
                      else
                        false
                      end
      index = if previous && same_geometry
                previous.validate_data_geometry!(data, budget.limits, budget)
                previous
              else
                fresh = CompressedFrameIndex.new(data, budget.limits, budget)
                @index = fresh
                fresh
              end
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

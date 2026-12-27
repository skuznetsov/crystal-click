module CrystalClick
  # :nodoc:
  # Session-owned cache for the raw decoded bytes of one complete event frame
  # per MRK4 mark. The cache owns the exact authenticated image it indexes and
  # never retains a normalized view or public typed result.
  class CompactEventSnapshotRangeCache
    MAX_RANGE_BYTES = 256 * 1024
    MAX_CACHE_BYTES = 4 * 1024 * 1024

    def self.cacheable_range?(index : CompressedFrameIndex, start : Int64, finish : Int64) : Bool
      return false if start < 0 || finish <= start
      return false if finish - start > MAX_RANGE_BYTES
      CompressedMarkReader.cacheable_single_frame_range?(index, start, finish)
    end

    struct Entry
      getter fingerprint : CompressedFrameFingerprint
      getter payload : Bytes

      def initialize(@fingerprint : CompressedFrameFingerprint, payload : Bytes)
        @payload = Bytes.new(payload.to_unsafe, payload.size, read_only: true)
      end

      def start : Int64
        @fingerprint.logical_start
      end

      def finish : Int64
        @fingerprint.logical_end
      end
    end

    getter snapshot : CompactAuthenticatedDataSnapshot

    @column_name : String
    @entries : Slice(Entry?)
    @payload_bound : UInt64
    @stored_payload_bytes : UInt64

    def self.prospective_workspace_bytes(
      mark_count : Int,
      eligible_count : Int,
      column_name_bytes : Int32,
      payload_bound : UInt64,
    ) : UInt64
      return UInt64::MAX if mark_count <= 0 || eligible_count <= 0 || eligible_count > mark_count || column_name_bytes < 0

      bytes = instance_sizeof(self).to_u128
      bytes += instance_sizeof(String).to_u128 + column_name_bytes.to_u128 + 1_u128
      bytes += mark_count.to_u128 * sizeof(Entry?).to_u128
      bytes += payload_bound.to_u128
      return UInt64::MAX if bytes > MAX_CACHE_BYTES.to_u128 || bytes > UInt64::MAX.to_u128
      bytes.to_u64
    end

    def initialize(
      column_name : String,
      mark_count : Int,
      eligible_count : Int,
      @payload_bound : UInt64,
      @snapshot : CompactAuthenticatedDataSnapshot,
    )
      unless mark_count > 0 && eligible_count > 0 && eligible_count <= mark_count
        raise ArgumentError.new("event snapshot range cache shape is invalid")
      end
      if self.class.prospective_workspace_bytes(mark_count, eligible_count, column_name.bytesize, @payload_bound) == UInt64::MAX
        raise ArgumentError.new("event snapshot range cache workspace exceeds its configured limit")
      end

      @column_name = String.new(column_name.to_slice)
      @entries = Slice(Entry?).new(mark_count, nil.as(Entry?))
      @stored_payload_bytes = 0_u64
    end

    def read(
      mark_index : Int,
      column_name : String,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      workspace : CompressedBlock::DecodeWorkspace?,
    ) : Bytes
      unless column_name == @column_name
        raise CorruptPartError.new("Compact event snapshot raw-range cache column differs from its binding")
      end
      data = @snapshot.data
      index = @snapshot.context.frame_index
      if entry = @entries[mark_index]?
        unless entry.start == start && entry.finish == finish && entry.payload.size.to_i64 == finish - start
          raise CorruptPartError.new("Compact event snapshot raw-range cache payload differs from its fingerprint")
        end
        unless CompressedMarkReader.verify_single_range_cached(data, index, start, finish, budget, entry.fingerprint)
          raise CorruptPartError.new("compressed frame checksum mismatch")
        end
        return entry.payload
      end

      fingerprint = nil.as(CompressedFrameFingerprint?)
      fingerprint_output = pointerof(fingerprint) if self.class.cacheable_range?(index, start, finish)
      payload = CompressedMarkReader.read_single_range_indexed(
        data, index, start, finish, budget, workspace, fingerprint_output,
      )
      if observed = fingerprint
        store(mark_index, start, finish, payload, observed)
      end
      payload
    end

    private def store(
      mark_index : Int,
      start : Int64,
      finish : Int64,
      payload : Bytes,
      fingerprint : CompressedFrameFingerprint,
    ) : Nil
      return nil if mark_index < 0 || mark_index >= @entries.size
      expected_bytes = finish - start
      unless start >= 0 && expected_bytes > 0 && expected_bytes <= MAX_RANGE_BYTES &&
             expected_bytes.to_u64 == payload.size.to_u64 &&
             fingerprint.logical_start == start && fingerprint.logical_end == finish
        raise CorruptPartError.new("Compact event snapshot raw-range cache entry differs from its admitted extent")
      end
      return nil if payload.size.to_u64 > @payload_bound - @stored_payload_bytes

      @entries[mark_index] = Entry.new(fingerprint, payload)
      @stored_payload_bytes += payload.size.to_u64
      nil
    end
  end
end

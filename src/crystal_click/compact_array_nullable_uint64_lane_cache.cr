module CrystalClick
  # Snapshot-local cache for one exact coalesced nullable-array payload per
  # mark. Atomic slots let disjoint worker-owned marks publish without a
  # shared hot mutex. A slot appears only after complete mark validation.
  class CompactArrayNullableUInt64LaneCache
    class Entry
      getter fingerprint : CompressedFrameFingerprint
      getter lanes : CompactArrayNullableUInt64Lanes

      def initialize(@fingerprint : CompressedFrameFingerprint, @lanes : CompactArrayNullableUInt64Lanes)
      end

      def start : Int64
        @fingerprint.logical_start
      end

      def finish : Int64
        @fingerprint.logical_end
      end
    end

    @slots : Array(Atomic(Entry?))

    # Reserve every possible slot and entry plus a conservative upper bound
    # for all retained payload bytes. MRK4 mark ranges are ordered and
    # non-overlapping, so their complete-frame payload sum cannot exceed the
    # already admitted logical stream size.
    def self.prospective_bytes(mark_count : Int, payload_bound : Int64, column_name_bytes : Int32) : UInt64
      return UInt64::MAX if mark_count < 0 || payload_bound < 0 || column_name_bytes < 0
      marks = mark_count.to_u128
      bytes = instance_sizeof(self).to_u128
      bytes += instance_sizeof(Array(Atomic(Entry?))).to_u128
      # Array's backing storage contains Atomic values inline, not pointers to
      # separately allocated Atomic objects.
      bytes += marks * sizeof(Atomic(Entry?)).to_u128
      bytes += marks * instance_sizeof(Entry).to_u128
      bytes += marks * instance_sizeof(CompactArrayNullableUInt64LaneOwner).to_u128
      bytes += marks * (instance_sizeof(String).to_u128 + column_name_bytes.to_u128 + 1_u128)
      bytes += payload_bound.to_u64.to_u128
      return UInt64::MAX if bytes > UInt64::MAX.to_u128
      bytes.to_u64
    end

    def initialize(mark_count : Int, @payload_bound : UInt64)
      raise ArgumentError.new("nullable lane cache mark count must be nonnegative") if mark_count < 0
      @slots = Array(Atomic(Entry?)).new(mark_count) { Atomic(Entry?).new(nil) }
    end

    def lookup(mark_index : Int) : Entry?
      return nil if mark_index < 0 || mark_index >= @slots.size
      slot = @slots.to_unsafe + mark_index
      slot.value.get
    end

    def store(
      mark_index : Int,
      lanes : CompactArrayNullableUInt64Lanes,
      fingerprint : CompressedFrameFingerprint,
    ) : Nil
      return nil if mark_index < 0 || mark_index >= @slots.size
      slot = @slots.to_unsafe + mark_index
      # Avoid allocating an Entry on a warm mark. The indexed Array accessor
      # returns an Atomic value copy on this Crystal version; mutate the
      # addressable slot lvalue instead.
      return nil if slot.value.get
      return nil if fingerprint.logical_end < fingerprint.logical_start
      return nil if (fingerprint.logical_end - fingerprint.logical_start).to_u64 > @payload_bound
      entry = Entry.new(fingerprint, lanes)
      slot.value.compare_and_set(nil, entry)
      nil
    end
  end
end

module CrystalClick
  # :nodoc:
  # The nullable-pair-specific proof over a common authenticated data image.
  # Its worker-local transport argument remains deliberately separate from
  # the event snapshot session's whole-frame admission.
  class CompactNullablePairSnapshotImage
    protected getter? worker_local_budget_safe : Bool

    private def initialize(
      @snapshot : CompactAuthenticatedDataSnapshot,
      @worker_local_budget_safe : Bool,
      @cache_mark_count : Int32,
      @cache_payload_bound : Int64,
      @cache_column_name_bytes : Int32,
    )
      @nullable_lane_cache = nil.as(CompactArrayNullableUInt64LaneCache?)
    end

    @nullable_lane_cache : CompactArrayNullableUInt64LaneCache?

    protected def nullable_lane_cache_reservation_bytes : UInt64
      CompactArrayNullableUInt64LaneCache.prospective_bytes(
        @cache_mark_count,
        @cache_payload_bound,
        @cache_column_name_bytes,
      )
    end

    protected def enable_nullable_lane_cache! : Nil
      @nullable_lane_cache ||= CompactArrayNullableUInt64LaneCache.new(
        @cache_mark_count,
        @cache_payload_bound.to_u64,
      )
      nil
    end

    protected def disable_nullable_lane_cache! : Nil
      @nullable_lane_cache = nil
      nil
    end

    protected def nullable_lane_cache_enabled? : Bool
      !@nullable_lane_cache.nil?
    end

    protected def self.storage_bytes(data_size : Int64) : UInt64
      data_size.to_u64 +
        instance_sizeof(CompactAuthenticatedDataSnapshot).to_u64 +
        instance_sizeof(self).to_u64
    end

    protected def self.capture(
      context : CompactPartPhysicalContext,
      admission_charges : CompressedStreamBudget::ChargeSnapshot,
      nullable_column_name_bytes : Int32,
    ) : self
      snapshot = CompactAuthenticatedDataSnapshot.capture(context, admission_charges)
      new(
        snapshot,
        worker_local_budget_safe?(context, context.transport_budget.limits, snapshot.prepared_charges),
        context.granule_count.to_i32,
        context.frame_index.logical_size,
        nullable_column_name_bytes,
      )
    end

    protected def new_scan_image(parallel : Bool) : CompactUInt64ScanImage
      budget = @snapshot.new_scan_budget
      budget.enable_synchronization! if parallel
      CompactUInt64ScanImage.from_authenticated_snapshot(@snapshot, budget, @nullable_lane_cache)
    end

    # Prove that a fresh private budget on any subset of this exact snapshot's
    # scan remains within the same limits as one shared whole-part budget.
    # The captured MRK4 geometry and exact key/nullable slot profile establish
    # disjoint indexed ranges across marks and streams, so selected result
    # bytes sum to at most the logical stream size. Each mark may touch at most
    # four indexed ranges, each with two partial edge frames; direct LZ4/ZSTD
    # codecs have no nested decode charge. MULTIPLE and other methods therefore
    # stay on the shared-budget route.
    private def self.worker_local_budget_safe?(
      context : CompactPartPhysicalContext,
      limits : CompressedStreamLimits,
      prepared : CompressedStreamBudget::ChargeSnapshot,
    ) : Bool
      index = context.frame_index
      marks = context.granule_count.to_i128
      return false if marks * 12 > limits.max_records - prepared.records
      return false if index.logical_size > limits.max_result_bytes - prepared.result_bytes

      frame_peak = 0_i64
      index.frames.each do |frame|
        return false unless frame.method == CompressedBlock::METHOD_LZ4 || frame.method == CompressedBlock::METHOD_ZSTD
        frame_peak = frame.decompressed_size if frame.decompressed_size > frame_peak
      end
      decoded_bound = index.logical_size.to_i128 + marks * 8 * frame_peak
      decoded_bound <= limits.max_decoded_bytes - prepared.decoded_bytes
    end
  end
end

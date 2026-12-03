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
    )
    end

    protected def self.storage_bytes(data_size : Int64) : UInt64
      data_size.to_u64 +
        instance_sizeof(CompactAuthenticatedDataSnapshot).to_u64 +
        instance_sizeof(self).to_u64
    end

    protected def self.capture(
      context : CompactPartPhysicalContext,
      admission_charges : CompressedStreamBudget::ChargeSnapshot,
    ) : self
      snapshot = CompactAuthenticatedDataSnapshot.capture(context, admission_charges)
      new(snapshot, worker_local_budget_safe?(context, context.transport_budget.limits, snapshot.prepared_charges))
    end

    protected def new_scan_image(parallel : Bool) : CompactUInt64ScanImage
      budget = @snapshot.new_scan_budget
      budget.enable_synchronization! if parallel
      CompactUInt64ScanImage.from_authenticated_snapshot(@snapshot, budget)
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

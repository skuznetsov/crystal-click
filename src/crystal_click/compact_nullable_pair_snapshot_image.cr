module CrystalClick
  # :nodoc:
  # The owned compressed bytes and the charges for authenticating them. Each
  # scan borrows the bytes with its own cumulative transport budget.
  class CompactNullablePairSnapshotImage
    protected getter context : CompactPartPhysicalContext
    protected getter data : Bytes
    protected getter source_info : File::Info
    protected getter? worker_local_budget_safe : Bool

    private def initialize(
      @context : CompactPartPhysicalContext,
      @data : Bytes,
      @source_info : File::Info,
      @prepared_charges : CompressedStreamBudget::ChargeSnapshot,
      @worker_local_budget_safe : Bool,
    )
    end

    protected def self.storage_bytes(data_size : Int64) : UInt64
      data_size.to_u64 + instance_sizeof(self).to_u64
    end

    protected def self.capture(
      context : CompactPartPhysicalContext,
      admission_charges : CompressedStreamBudget::ChargeSnapshot,
    ) : self
      path = context.data_path
      size = context.data_size
      unless size > 0 && storage_bytes(size) <= WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        raise BoundsError.new("Compact snapshot data exceeds its retained workspace limit")
      end

      info = File.info?(path, follow_symlinks: false)
      unless info && info.file? && info.size == size
        raise CorruptPartError.new("Compact snapshot requires its admitted regular data file")
      end

      budget = CompressedStreamBudget.with_initial_charges(context.transport_budget.limits, admission_charges)
      budget.reserve_file_bytes(size)
      bytes = Bytes.new(size.to_i)
      File.open(path, "rb") do |file|
        opened = file.info
        unless opened.file? && opened.size == size && opened.same_file?(info)
          raise CorruptPartError.new("Compact snapshot data file changed before capture")
        end
        file.read_fully(bytes)
        unless file.read_byte.nil? && file.info.size == size
          raise CorruptPartError.new("Compact snapshot data file size changed during capture")
        end
      end

      unless CityHashV1.file_hash(bytes) == context.data_file_hash
        raise CorruptPartError.new("Compact snapshot data file hash differs from the admitted checksums.txt")
      end
      context.frame_index.validate_data_geometry!(bytes, budget.limits, budget)
      charges = budget.charge_snapshot
      new(
        context,
        Bytes.new(bytes.to_unsafe, bytes.size, read_only: true),
        info,
        charges,
        worker_local_budget_safe?(context, budget.limits, charges),
      )
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot capture Compact snapshot data")
    end

    protected def new_scan_image(parallel : Bool) : CompactUInt64ScanImage
      budget = CompressedStreamBudget.with_initial_charges(@context.transport_budget.limits, @prepared_charges)
      budget.enable_synchronization! if parallel
      CompactUInt64ScanImage.from_nullable_pair_snapshot(self, budget)
    end

    # Prove that a fresh private budget on any subset of this exact snapshot's
    # scan remains within the same limits as one shared whole-part budget.
    # The captured MRK4 geometry and exact key/nullable slot profile establish
    # disjoint indexed ranges across marks and streams, so selected result bytes
    # sum to at most the logical stream size. Each mark may touch at most four
    # indexed ranges, each with two partial edge frames; direct LZ4/ZSTD codecs
    # have no nested decode charge. MULTIPLE and other methods therefore stay
    # on the shared-budget route.
    private def self.worker_local_budget_safe?(
      context : CompactPartPhysicalContext,
      limits : CompressedStreamLimits,
      prepared : CompressedStreamBudget::ChargeSnapshot,
    ) : Bool
      index = context.frame_index
      marks = context.granule_count.to_i128
      # Each mark charges two key records and ten array records, including the
      # generic three-lane nullable fallback. The checked mark index and exact
      # slot profile certify that the selected intervals do not overlap.
      return false if marks * 12 > limits.max_records - prepared.records
      return false if index.logical_size > limits.max_result_bytes - prepared.result_bytes

      frame_peak = 0_i64
      index.frames.each do |frame|
        # A nested codec can charge additional decoded bytes outside the range.
        return false unless frame.method == CompressedBlock::METHOD_LZ4 || frame.method == CompressedBlock::METHOD_ZSTD
        frame_peak = frame.decompressed_size if frame.decompressed_size > frame_peak
      end
      # Each of at most four ranges per mark may reread two bounding frames.
      decoded_bound = index.logical_size.to_i128 + marks * 8 * frame_peak
      decoded_bound <= limits.max_decoded_bytes - prepared.decoded_bytes
    end
  end
end

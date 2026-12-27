module CrystalClick
  # :nodoc:
  # One owned data.bin image authenticated against an already admitted
  # Compact context. Scan budgets start from the immutable charges recorded
  # after table admission, then account for the detached image and geometry
  # validation performed here.
  class CompactAuthenticatedDataSnapshot
    protected getter context : CompactPartPhysicalContext
    protected getter data : Bytes
    protected getter source_info : File::Info
    protected getter prepared_charges : CompressedStreamBudget::ChargeSnapshot

    private def initialize(
      @context : CompactPartPhysicalContext,
      @data : Bytes,
      @source_info : File::Info,
      @prepared_charges : CompressedStreamBudget::ChargeSnapshot,
    )
    end

    protected def self.storage_bytes(data_size : Int64) : UInt64
      return UInt64::MAX if data_size < 0
      data_size.to_u64 + instance_sizeof(self).to_u64
    rescue ex : OverflowError
      UInt64::MAX
    end

    protected def self.capture(
      context : CompactPartPhysicalContext,
      admission_charges : CompressedStreamBudget::ChargeSnapshot,
    ) : self
      path = context.data_path
      size = context.data_size
      unless size > 0 && size <= Int32::MAX &&
             storage_bytes(size) <= WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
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
      new(
        context,
        Bytes.new(bytes.to_unsafe, bytes.size, read_only: true),
        info,
        budget.charge_snapshot,
      )
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot capture Compact snapshot data")
    end

    protected def new_scan_budget : CompressedStreamBudget
      CompressedStreamBudget.with_initial_charges(@context.transport_budget.limits, @prepared_charges)
    end
  end
end

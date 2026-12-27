module CrystalClick
  # Read-only plan binding published before parallel workers start. The plan
  # owns its normalized bytes; the source identity binds those bytes to the
  # physical part used by indexed companion reads.
  class CompactLowCardinalityStringParallelScanPlan
    getter plan : BinaryLowCardinalityStringScanPlan
    getter source_info : File::Info
    getter reader_index : Int32
    getter direct_uint64_column_count : Int32
    getter transport_budget : CompressedStreamBudget
    getter retained_mapping : CompactRetainedDataMapping?

    def initialize(
      @plan : BinaryLowCardinalityStringScanPlan,
      @source_info : File::Info,
      @reader_index : Int32,
      @direct_uint64_column_count : Int32,
      @transport_budget : CompressedStreamBudget,
      @retained_mapping : CompactRetainedDataMapping? = nil,
    )
    end

    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactLowCardinalityStringParallelScanPlan).to_u64
      bytes = checked_add(bytes, @plan.retained_workspace_bytes)
      bytes
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact LowCardinality parallel plan workspace overflows") if right > UInt64::MAX - left
      left + right
    end
  end
end

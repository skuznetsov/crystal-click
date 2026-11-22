module CrystalClick
  # :nodoc:
  # Mutable scan-local owner. A fresh instance is created for each part scan so
  # validated dictionary state never escapes the source snapshot it describes.
  class CompactLowCardinalityStringScanCache
    getter reader_index : Int32
    getter max_materialized_rows : UInt64
    getter plan : BinaryLowCardinalityStringScanPlan?
    getter source_info : File::Info?
    getter disabled : Bool
    getter scan_image : CompactUInt64ScanImage?
    getter retained_mapping : CompactRetainedDataMapping?

    def initialize(@reader_index : Int32, @max_materialized_rows : UInt64)
      @plan = nil
      @source_info = nil
      @disabled = false
      @scan_image = nil
      @retained_mapping = nil
    end

    def publish!(plan : BinaryLowCardinalityStringScanPlan, source_info : File::Info) : Nil
      raise CorruptPartError.new("Compact LowCardinality scan plan was published twice") if @plan
      @plan = plan
      @source_info = source_info
      nil
    end

    def disable! : Nil
      raise CorruptPartError.new("published Compact LowCardinality scan plan cannot be disabled") if @plan
      @disabled = true
      nil
    end

    def bind_scan_image!(image : CompactUInt64ScanImage) : Nil
      raise CorruptPartError.new("Compact LowCardinality scan image was bound twice") if @scan_image
      @scan_image = image
      nil
    end

    def bind_retained_mapping!(mapping : CompactRetainedDataMapping) : Nil
      raise CorruptPartError.new("Compact retained data mapping was bound twice") if @retained_mapping
      @retained_mapping = mapping
      nil
    end

    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactLowCardinalityStringScanCache).to_u64
      bytes += @plan.try(&.retained_workspace_bytes) || 0_u64
      bytes
    end
  end
end

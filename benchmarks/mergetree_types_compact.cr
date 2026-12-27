# Compose the public Compact physical reader, normalizer and BinaryBulk
# decoder for static types outside the typed-batch adapter's narrower profile.
class MergeTreeCompactNormalizedReader
  getter row_count : UInt64
  getter mark_count : Int32

  @context : CrystalClick::CompactPartPhysicalContext
  @normalizer : CrystalClick::CompactBinaryBulkNormalizer
  @profile : CrystalClick::BinaryBulkProfile

  def initialize(part : String, @column : String, @type : CrystalClick::BinaryDataType)
    transport = CrystalClick::CompressedStreamBudget.read_default
    @context = CrystalClick::CompactPartPhysicalContext.open(part, transport)
    @row_count = @context.row_count
    @mark_count = @context.granule_count
    unless @context.physical_column_type_matches?(@column, @type.name)
      raise CrystalClick::CorruptPartError.new("Compact selected declaration differs from columns.txt")
    end
    profile = CrystalClick::CompactSerializationProfile.open(part, @context.columns, @column, @type, @row_count, transport)
    @profile = profile.ordinary_profile
    @normalizer = CrystalClick::CompactBinaryBulkNormalizer.new(@type, @column, @profile)
  end

  def read_marks(first_mark : Int, mark_count : Int) : Array(Array(CrystalClick::BinaryValue))
    budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS)
    window = if @type.contains_low_cardinality?
               @context.read_low_cardinality_scan_window(@column, first_mark, mark_count, CrystalClick::CompressedStreamBudget.read_default)
             else
               @context.read_window(@column, first_mark, mark_count)
             end
    streams, rows = @normalizer.normalize(window, budget)
    CrystalClick::BinaryBulkDecoder.decode(@type, streams, rows, budget, 0, mark_count, @profile)
  end
end

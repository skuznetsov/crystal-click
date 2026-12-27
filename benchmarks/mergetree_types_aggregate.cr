# Read the static AggregateFunction profiles in the S9 matrix through the
# public physical cursor and BinaryBulk decoder. The generic Compact
# normalizer currently admits a narrower aggregate projection profile.
class MergeTreeCompactAggregateReader
  getter row_count : UInt64
  getter mark_count : Int32

  @context : CrystalClick::CompactPartPhysicalContext
  @profile : CrystalClick::BinaryBulkProfile
  @leaf : CrystalClick::BinaryDataType
  @size_role : String?
  @data_role : String
  @callback_names : Hash(String, String)
  @roles : Array(String)

  def initialize(part : String, @column : String, @type : CrystalClick::BinaryDataType)
    @size_role = nil
    @leaf = @type
    path = "root"
    if @leaf.tag == CrystalClick::BinaryDataType::TAG_ARRAY
      @size_role = "#{path}.sizes"
      path = "#{path}.elements"
      @leaf = @leaf.child_at(0)
    end
    unless @leaf.tag == CrystalClick::BinaryDataType::TAG_AGGREGATE_FUNCTION
      raise ArgumentError.new("Compact aggregate benchmark requires a static aggregate leaf")
    end
    @data_role = "#{path}.data"
    @roles = [] of String
    @roles << @size_role.not_nil! if @size_role
    @roles << @data_role

    transport = CrystalClick::CompressedStreamBudget.read_default
    @context = CrystalClick::CompactPartPhysicalContext.open(part, transport)
    @row_count = @context.row_count
    @mark_count = @context.granule_count
    unless @context.physical_column_type_matches?(@column, @type.name)
      raise CrystalClick::CorruptPartError.new("Compact selected declaration differs from columns.txt")
    end
    serialization = CrystalClick::CompactSerializationProfile.open(
      part, @context.columns, @column, @type, @row_count, transport
    )
    @profile = serialization.ordinary_profile
    plan = CrystalClick::BinaryBulkPhysicalPlan.new(@type, @column, @profile)
    unless plan.stream_names.keys.sort == @roles.sort
      raise CrystalClick::CorruptPartError.new("Compact aggregate physical roles differ from the selected shape")
    end
    @callback_names = @roles.to_h { |role| {role, plan.stream_name_for(role)} }
  end

  def read_marks(first_mark : Int, mark_count : Int) : Array(Array(CrystalClick::BinaryValue))
    limits = CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS
    framing_budget = CrystalClick::BinaryCodecBudget.new(limits)
    window = @context.read_window(@column, first_mark, mark_count)
    buffers = @roles.to_h { |role| {role, IO::Memory.new} }
    offsets = @roles.to_h { |role| {role, [0_u64]} }
    names = @roles.map { |role| @callback_names[role] }
    rows = [] of UInt64
    window.granules.each do |granule|
      rows << granule.row_count
      cursor = CrystalClick::CompactBinaryBulkGranuleCursor.new(window.mode, granule.shards, names)
      cursor.charge_complete_wire_input!(framing_budget)
      count = granule.row_count
      if size_role = @size_role
        if count > limits.max_bytes.to_u64 // 8_u64
          raise CrystalClick::CorruptPartError.new("Compact aggregate size callback exceeds its byte bound")
        end
        cursor.begin_event(@callback_names[size_role])
        sizes = cursor.read_exact((count * 8_u64).to_i32)
        cursor.finish_event
        count = 0_u64
        (sizes.size // 8).times do |index|
          size = IO::ByteFormat::LittleEndian.decode(UInt64, sizes[index * 8, 8])
          if size > limits.max_elements.to_u64 - count
            raise CrystalClick::CorruptPartError.new("Compact aggregate array exceeds its element bound")
          end
          count += size
        end
        buffers[size_role].write(sizes)
      end
      cursor.begin_event(@callback_names[@data_role])
      state_start = cursor.position
      # MRK4 names and bounds each complete callback, so BinaryBulk can
      # validate its states directly without a second pass. MRK3 shares a
      # tape and needs the bounded state grammar to locate the next callback.
      states = if cursor.mrk4?
                 cursor.read_exact(cursor.remaining)
               else
                 state_start = cursor.position
                 state_context = CrystalClick::BinaryCodecContext.new(
                   limits, cursor.remaining_slice, budget: framing_budget, account_input_bytes: false
                 )
                 if @leaf.aggregate_count_type
                   count.times { CrystalClick::BinaryAggregateCountStateCodec.read(state_context) }
                 else
                   count.times { CrystalClick::BinaryAggregateFunctionStateCodec.read(@leaf, state_context) }
                 end
                 cursor.advance_borrowed_prefix(state_context.input_offset)
                 cursor.consumed_slice(state_start)
               end
      cursor.finish_event
      buffers[@data_role].write(states)
      cursor.finish_granule
      @roles.each { |role| offsets[role] << buffers[role].size.to_u64 }
    end
    streams = @roles.to_h do |role|
      {role, CrystalClick::BinaryBulkStream.new(buffers[role].to_slice, offsets[role])}
    end
    budget = CrystalClick::BinaryCodecBudget.new(limits)
    CrystalClick::BinaryBulkDecoder.decode(
      @type, CrystalClick::BinaryBulkStreams.new(rows.size, streams), rows, budget, 0, rows.size, @profile
    )
  end
end

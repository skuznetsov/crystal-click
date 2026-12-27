# Compose the public Compact physical cursor and BinaryBulk decoder for the
# three static QBit shapes in the S9 matrix. The general Compact normalizer
# currently does not traverse QBit plane callbacks.
class MergeTreeCompactQBitReader
  getter row_count : UInt64
  getter mark_count : Int32

  @context : CrystalClick::CompactPartPhysicalContext
  @profile : CrystalClick::BinaryBulkProfile
  @qbit : CrystalClick::QBitType
  @roles : Array(String)
  @plane_roles : Array(String)
  @callback_names : Hash(String, String)
  @size_role : String?
  @null_role : String?

  def initialize(part : String, @column : String, @type : CrystalClick::BinaryDataType)
    @size_role = nil
    @null_role = nil
    leaf = @type
    path = "root"
    if leaf.tag == CrystalClick::BinaryDataType::TAG_ARRAY
      @size_role = "#{path}.sizes"
      path = "#{path}.elements"
      leaf = leaf.child_at(0)
    end
    if leaf.tag == CrystalClick::BinaryDataType::TAG_NULLABLE
      @null_role = "#{path}.nulls"
      path = "#{path}.nested"
      leaf = leaf.child_at(0)
    end
    if @size_role && @null_role
      raise ArgumentError.new("Compact QBit benchmark does not admit nullable array elements")
    end
    unless leaf.tag == CrystalClick::BinaryDataType::TAG_QBIT
      raise ArgumentError.new("Compact QBit benchmark requires a static QBit leaf")
    end
    @qbit = leaf.qbit_type || raise ArgumentError.new("missing QBit descriptor")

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
    @plane_roles = Array(String).new(@qbit.plane_count) do |plane|
      CrystalClick::BinaryQBitBulkCodec.plane_role(path, plane)
    end
    @roles = [] of String
    @roles << @size_role.not_nil! if @size_role
    @roles << @null_role.not_nil! if @null_role
    @roles.concat(@plane_roles)
    @callback_names = @roles.to_h { |role| {role, plan.stream_name_for(role)} }
    unless plan.stream_names.keys.sort == @roles.sort
      raise CrystalClick::CorruptPartError.new("Compact QBit physical roles differ from the selected shape")
    end
  end

  def read_marks(first_mark : Int, mark_count : Int) : Array(Array(CrystalClick::BinaryValue))
    budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS)
    window = @context.read_window(@column, first_mark, mark_count)
    buffers = @roles.to_h { |role| {role, IO::Memory.new} }
    offsets = @roles.to_h { |role| {role, [0_u64]} }
    rows = [] of UInt64
    names = @roles.map { |role| @callback_names[role] }
    window.granules.each do |granule|
      rows << granule.row_count
      cursor = CrystalClick::CompactBinaryBulkGranuleCursor.new(window.mode, granule.shards, names)
      count = granule.row_count
      if size_role = @size_role
        bytes = read_event(cursor, size_role, count, 8_u64, budget)
        count = 0_u64
        (bytes.size // 8).times do |index|
          size = IO::ByteFormat::LittleEndian.decode(UInt64, bytes[index * 8, 8])
          if size > budget.limits.max_elements.to_u64 - count
            raise CrystalClick::CorruptPartError.new("Compact QBit array exceeds its element bound")
          end
          count += size
        end
        buffers[size_role].write(bytes)
      end
      if null_role = @null_role
        bytes = read_event(cursor, null_role, count, 1_u64, budget)
        unless bytes.all? { |byte| byte == 0_u8 || byte == 1_u8 }
          raise CrystalClick::CorruptPartError.new("Compact QBit null map is invalid")
        end
        buffers[null_role].write(bytes)
      end
      @plane_roles.each do |role|
        buffers[role].write(read_event(cursor, role, count, @qbit.plane_width.to_u64, budget))
      end
      cursor.finish_granule
      @roles.each { |role| offsets[role] << buffers[role].size.to_u64 }
    end
    streams = @roles.to_h do |role|
      {role, CrystalClick::BinaryBulkStream.new(buffers[role].to_slice, offsets[role])}
    end
    CrystalClick::BinaryBulkDecoder.decode(
      @type, CrystalClick::BinaryBulkStreams.new(rows.size, streams), rows, budget, 0, rows.size, @profile
    )
  end

  private def read_event(cursor : CrystalClick::CompactBinaryBulkGranuleCursor, role : String, count : UInt64, width : UInt64, budget : CrystalClick::BinaryCodecBudget) : Bytes
    limit = budget.limits.max_bytes.to_u64
    if count > limit // width
      raise CrystalClick::CorruptPartError.new("Compact QBit callback exceeds its byte bound")
    end
    size = count * width
    budget.charge_wire_bytes(size)
    cursor.begin_event(@callback_names[role])
    bytes = cursor.read_exact(size.to_i32)
    cursor.finish_event
    bytes
  end
end

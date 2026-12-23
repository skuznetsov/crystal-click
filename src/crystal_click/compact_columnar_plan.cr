module CrystalClick
  enum CompactColumnarNodeKind
    Array
    Tuple
    Nullable
    Numeric
    String
  end

  # A linear RowBinary program. Tuple nodes emit no instructions.
  enum CompactRowOp
    Numeric
    String
    Nullable
    NullableNumeric
    ArrayStart
    ArrayNext
    NumericArray
    ScalarRunArray
  end

  # Each instruction addresses the occurrence at its array nesting level.
  # Numeric uses (lane, width), String uses (node, lane), and NumericArray
  # uses (array node, child node). NullableNumeric stores its null and data
  # lanes in slot and aux, reusing the otherwise unused jump for the width.
  struct CompactRowInstruction
    getter op : CompactRowOp
    getter slot : Int32
    getter aux : Int32
    getter register : Int32
    getter jump : Int32

    def initialize(@op, @slot, @aux, @register, @jump = 0_i32)
    end
  end

  # Bound role layout for one deliberately narrow recursive Compact columnar
  # profile. Nodes and role indexes are built once and are immutable after
  # construction; per-mark decode never renders child paths or builds a role
  # hash.
  struct CompactColumnarPlanNode
    getter kind : CompactColumnarNodeKind
    getter child_start : Int32
    getter child_count : Int32
    getter data_slot : Int32
    getter sizes_slot : Int32
    getter string_sizes_slot : Int32
    getter nulls_slot : Int32
    getter width : Int32

    def initialize(
      @kind : CompactColumnarNodeKind,
      @child_start : Int32,
      @child_count : Int32,
      @data_slot : Int32,
      @sizes_slot : Int32,
      @string_sizes_slot : Int32,
      @nulls_slot : Int32,
      @width : Int32,
    )
    end
  end

  class CompactColumnarPlan
    getter type : BinaryDataType
    getter limits : BinaryCodecLimits

    @profile : BinaryBulkProfile
    @nodes : Array(CompactColumnarPlanNode)
    @children : Array(Int32)
    @roles : Array(String)
    @row_program : Array(CompactRowInstruction)
    @row_register_count : Int32
    @has_scalar_runs : Bool
    @minimum_nodes_per_row : UInt64
    @minimum_edges_per_row : UInt64

    def initialize(
      @type : BinaryDataType,
      @profile : BinaryBulkProfile,
      @limits : BinaryCodecLimits,
    )
      validate_type_tree!
      admit_type!(@type, @profile)
      minimum_cost = BinaryBulkDefaultValue.measure_excluding_low_cardinality(@type, @profile)
      @minimum_nodes_per_row = minimum_cost.nodes
      @minimum_edges_per_row = minimum_cost.edges

      role_plan = BinaryBulkTypePlan.new(@type, @profile, nil, @limits, false)
      @roles = role_plan.roles
      raise UnsupportedFormatError.new("Compact columnar type has no physical lanes") if @roles.empty?

      role_slots = Hash(String, Int32).new(initial_capacity: @roles.size)
      @roles.each_with_index do |role, index|
        if role_slots.has_key?(role)
          raise UnsupportedFormatError.new("Compact columnar type produces duplicate physical roles")
        end
        role_slots[role] = index.to_i32
      end
      bound_roles = Array(Bool).new(@roles.size, false)
      @nodes = [] of CompactColumnarPlanNode
      @children = [] of Int32
      append_node(@type, "root", role_slots, bound_roles)
      @row_program = [] of CompactRowInstruction
      @row_register_count = 1_i32
      @has_scalar_runs = false
      compile_row_node(0_i32, 0_i32)
      unless bound_roles.all?
        raise UnsupportedFormatError.new("Compact columnar descriptor does not bind every planned role")
      end
    end

    protected def row_program : Slice(CompactRowInstruction)
      Slice.new(@row_program.to_unsafe, @row_program.size, read_only: true)
    end

    protected def has_scalar_runs? : Bool
      @has_scalar_runs
    end

    protected def row_register_count : Int32
      @row_register_count
    end

    def node_count : Int32
      @nodes.size
    end

    def role_count : Int32
      @roles.size
    end

    # :nodoc:
    # The authenticated normalizer may borrow lane events only when it receives
    # this exact already-admitted descriptor/profile/limit proof. Keeping the
    # profile owner here avoids a second recursive admission walk.
    protected def matches_normalizer?(type : BinaryDataType, profile : BinaryBulkProfile, limits : BinaryCodecLimits) : Bool
      @type.same?(type) && @profile.same?(profile) && @limits.same?(limits)
    end

    # :nodoc:
    protected def minimum_nodes_per_row : UInt64
      @minimum_nodes_per_row
    end

    # :nodoc:
    protected def minimum_edges_per_row : UInt64
      @minimum_edges_per_row
    end

    # :nodoc:
    # Retained plan census excludes the shared schema/profile/limits owners.
    protected def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactColumnarPlan).to_u64
      bytes = checked_add(bytes, instance_sizeof(Array(CompactRowInstruction)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@row_program.size.to_u64, sizeof(CompactRowInstruction).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(CompactColumnarPlanNode)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@nodes.size.to_u64, sizeof(CompactColumnarPlanNode).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(Int32)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@children.size.to_u64, sizeof(Int32).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(String)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@roles.size.to_u64, sizeof(Pointer(String)).to_u64))
      @roles.each do |role|
        bytes = checked_add(bytes, instance_sizeof(String).to_u64)
        bytes = checked_add(bytes, role.bytesize.to_u64 + 1_u64)
      end
      bytes
    end

    # :nodoc:
    # Small immutable records are returned by value to the mark/view owner.
    protected def node_at(index : Int) : CompactColumnarPlanNode
      @nodes[index]
    end

    # :nodoc:
    protected def child_at(node_index : Int, child_index : Int) : Int32
      node = @nodes[node_index]
      @children[node.child_start + child_index]
    end

    # :nodoc:
    protected def role_at(index : Int) : String
      @roles[index]
    end

    protected def decode_mark(
      streams : BinaryBulkStreams,
      row_count : UInt64,
      budget : BinaryCodecBudget,
      workspace : CompactColumnarScanWorkspace? = nil,
    ) : CompactColumnarMark
      CompactColumnarMark.new(self, streams, row_count, budget, workspace: workspace)
    end

    protected def decode_mark(
      lanes : Array(Bytes),
      owner : CompactPartPhysicalWindow | CompactColumnarLaneRoster,
      row_count : UInt64,
      budget : BinaryCodecBudget,
      workspace : CompactColumnarScanWorkspace? = nil,
    ) : CompactColumnarMark
      CompactColumnarMark.new(self, lanes, row_count, budget, owner, workspace)
    end

    private def compile_row_node(index : Int32, register : Int32) : Nil
      node = @nodes[index]
      case node.kind
      when .tuple?
        node.child_count.times do |i|
          compile_row_node(@children[node.child_start + i], register)
        end
      when .nullable?
        child_index = @children[node.child_start]
        child = @nodes[child_index]
        if child.kind.numeric?
          @row_program << CompactRowInstruction.new(CompactRowOp::NullableNumeric, node.nulls_slot, child.data_slot, register, child.width)
          return
        end
        at = @row_program.size
        @row_program << CompactRowInstruction.new(CompactRowOp::Nullable, node.nulls_slot, 0_i32, register)
        compile_row_node(@children[node.child_start], register)
        @row_program[at] = CompactRowInstruction.new(CompactRowOp::Nullable, node.nulls_slot, 0_i32, register, @row_program.size)
      when .array?
        child_index = @children[node.child_start]
        child = @nodes[child_index]
        if child.kind.numeric?
          # The entire numeric child span is contiguous in its lane.
          @row_program << CompactRowInstruction.new(CompactRowOp::NumericArray, index, child_index, register)
        else
          at = @row_program.size
          @row_program << CompactRowInstruction.new(CompactRowOp::ArrayStart, index, 0_i32, register)
          @row_register_count = Math.max(@row_register_count, register + 2)
          compile_row_node(child_index, register + 1)
          @row_program << CompactRowInstruction.new(CompactRowOp::ArrayNext, 0_i32, 0_i32, register, at + 1)
          scalar_count = @row_program.size - at - 2
          if scalar_run?(at + 1, scalar_count, register + 1)
            @has_scalar_runs = true
            @row_program[at] = CompactRowInstruction.new(CompactRowOp::ScalarRunArray, index, scalar_count, register, @row_program.size)
          else
            @row_program[at] = CompactRowInstruction.new(CompactRowOp::ArrayStart, index, 0_i32, register, @row_program.size)
          end
        end
      when .string?
        @row_program << CompactRowInstruction.new(CompactRowOp::String, index, node.data_slot, register)
      when .numeric?
        @row_program << CompactRowInstruction.new(CompactRowOp::Numeric, node.data_slot, node.width, register)
      end
      nil
    end

    # Tuples emit no instructions. Only straight-line numeric fields on the
    # same child coordinate may bypass the interpreter's inner array loop.
    private def scalar_run?(start : Int32, count : Int32, register : Int32) : Bool
      return false if count == 0
      count.times do |i|
        leaf = @row_program[start + i]
        return false unless (leaf.op.numeric? || leaf.op.nullable_numeric?) && leaf.register == register
      end
      true
    end

    private def validate_type_tree! : Nil
      budget = BinaryCodecBudget.new(@limits)
      context = BinaryCodecContext.new(@limits, nil, false, budget, false, false)
      context.validate_type_tree(@type)
      nil
    end

    private def admit_type!(type : BinaryDataType, profile : BinaryBulkProfile) : Nil
      case type.tag
      when BinaryDataType::TAG_ARRAY
        unless type.child_count == 1
          raise UnsupportedFormatError.new("Compact columnar Array must have exactly one child")
        end
        admit_type!(type.child_at(0), profile)
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        if type.child_count == 0
          raise UnsupportedFormatError.new("Compact columnar Tuple must be non-empty")
        end
        type.child_count.times do |index|
          admit_type!(type.child_at(index), profile)
        end
      when BinaryDataType::TAG_NULLABLE
        unless type.child_count == 1
          raise UnsupportedFormatError.new("Compact columnar Nullable must have exactly one child")
        end
        child = type.child_at(0)
        if child.tag == BinaryDataType::TAG_ARRAY || child.tag == BinaryDataType::TAG_NULLABLE
          raise UnsupportedFormatError.new("Compact columnar Nullable child is not a valid direct Nullable child")
        end
        admit_type!(child, profile)
      when BinaryDataType::TAG_STRING
        unless type.child_count == 0
          raise UnsupportedFormatError.new("Compact columnar String must be a leaf")
        end
        unless profile.with_size_stream?
          raise UnsupportedFormatError.new("Compact columnar String requires the WithSizeStream profile")
        end
      when BinaryDataType::TAG_UINT8, BinaryDataType::TAG_UINT16,
           BinaryDataType::TAG_UINT32, BinaryDataType::TAG_UINT64,
           BinaryDataType::TAG_INT8, BinaryDataType::TAG_INT16,
           BinaryDataType::TAG_INT32, BinaryDataType::TAG_INT64,
           BinaryDataType::TAG_FLOAT32, BinaryDataType::TAG_FLOAT64
        unless type.child_count == 0 && type.fixed_width
          raise UnsupportedFormatError.new("Compact columnar numeric leaf has an invalid descriptor")
        end
      else
        raise UnsupportedFormatError.new("DataType is outside the Compact columnar profile")
      end
      nil
    end

    private def append_node(
      type : BinaryDataType,
      path : String,
      role_slots : Hash(String, Int32),
      bound_roles : Array(Bool),
    ) : Int32
      node_index = @nodes.size.to_i32
      @nodes << CompactColumnarPlanNode.new(
        CompactColumnarNodeKind::Numeric,
        0_i32,
        0_i32,
        -1_i32,
        -1_i32,
        -1_i32,
        -1_i32,
        0_i32,
      )

      kind = CompactColumnarNodeKind::Numeric
      data_slot = -1_i32
      sizes_slot = -1_i32
      string_sizes_slot = -1_i32
      nulls_slot = -1_i32
      width = 0_i32
      child_indexes = [] of Int32

      case type.tag
      when BinaryDataType::TAG_ARRAY
        kind = CompactColumnarNodeKind::Array
        sizes_slot = bind_role("#{path}.sizes", role_slots, bound_roles)
        child_indexes << append_node(type.child_at(0), "#{path}.elements", role_slots, bound_roles)
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        kind = CompactColumnarNodeKind::Tuple
        type.child_count.times do |index|
          child_indexes << append_node(type.child_at(index), "#{path}.field.#{index}", role_slots, bound_roles)
        end
      when BinaryDataType::TAG_NULLABLE
        kind = CompactColumnarNodeKind::Nullable
        nulls_slot = bind_role("#{path}.nulls", role_slots, bound_roles)
        child_indexes << append_node(type.child_at(0), "#{path}.nested", role_slots, bound_roles)
      when BinaryDataType::TAG_STRING
        kind = CompactColumnarNodeKind::String
        data_slot = bind_role("#{path}.data", role_slots, bound_roles)
        string_sizes_slot = bind_role("#{path}.string_sizes", role_slots, bound_roles)
      else
        kind = CompactColumnarNodeKind::Numeric
        width = type.fixed_width || raise(UnsupportedFormatError.new("Compact columnar numeric leaf has no fixed width"))
        data_slot = bind_role("#{path}.data", role_slots, bound_roles)
      end

      child_start = @children.size.to_i32
      child_indexes.each { |child_index| @children << child_index }
      @nodes[node_index] = CompactColumnarPlanNode.new(
        kind,
        child_start,
        child_indexes.size.to_i32,
        data_slot,
        sizes_slot,
        string_sizes_slot,
        nulls_slot,
        width,
      )
      node_index
    end

    private def bind_role(role : String, role_slots : Hash(String, Int32), bound_roles : Array(Bool)) : Int32
      slot = role_slots[role]? || raise(UnsupportedFormatError.new("Compact columnar role is not in the canonical lane plan"))
      if bound_roles[slot]
        raise UnsupportedFormatError.new("Compact columnar role is bound more than once")
      end
      bound_roles[slot] = true
      slot
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      if left > UInt64::MAX - right
        raise CorruptPartError.new("Compact columnar retained plan size overflows UInt64")
      end
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      if right != 0_u64 && left > UInt64::MAX // right
        raise CorruptPartError.new("Compact columnar retained plan size overflows UInt64")
      end
      left * right
    end
  end
end

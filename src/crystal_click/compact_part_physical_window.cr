module CrystalClick
  # Detached logical window of Compact physical shards; this is not a decoded
  # column value or a serializer result.
  class CompactPartPhysicalWindow
    getter mode : CompactMarkFormat
    getter column : String
    getter first_mark : Int32
    getter row_offset : UInt64

    @granules : Array(CompactPartPhysicalGranule)

    def initialize(
      mode : CompactMarkFormat,
      column : String,
      first_mark : Int32,
      row_offset : UInt64,
      granules : Array(CompactPartPhysicalGranule),
    )
      initialize(mode, column, first_mark, row_offset, granules, false)
    end

    private def initialize(
      @mode : CompactMarkFormat,
      column : String,
      @first_mark : Int32,
      @row_offset : UInt64,
      granules : Array(CompactPartPhysicalGranule),
      take_ownership : Bool,
    )
      raise ArgumentError.new("first mark must be nonnegative") if @first_mark < 0
      @column = String.new(column.to_slice)
      @granules = take_ownership ? granules : granules.map(&.detached_copy)
    end

    # Takes ownership of the private roster assembled by a checked window read.
    protected def self.from_owned_granules(
      mode : CompactMarkFormat,
      column : String,
      first_mark : Int32,
      row_offset : UInt64,
      granules : Array(CompactPartPhysicalGranule),
    ) : CompactPartPhysicalWindow
      new(mode, column, first_mark, row_offset, granules, true)
    end

    def granules : Array(CompactPartPhysicalGranule)
      @granules.map(&.detached_copy)
    end

    # Internal readers may borrow the retained granule owners while they keep
    # this window alive. The roster itself is detached; public snapshots above
    # continue to copy every shard payload.
    protected def granules_for_authenticated_reader : Array(CompactPartPhysicalGranule)
      @granules.dup
    end

    # Borrow the three exact Array(Nullable(UInt64)) callback payloads after
    # validating the complete ordered MRK4 roster. The caller retains this
    # window for the lifetime of every returned read-only slice.
    protected def authenticated_array_nullable_uint64_lanes(
      mark_index : Int32,
      observed_callback_roster : Array(String),
      slot_indexes : {Int32, Int32, Int32},
    ) : {UInt64, Bytes, Bytes, Bytes}
      unless @mode.mrk4? && @granules.size == 1 && @first_mark == mark_index &&
             observed_callback_roster.size == 3
        raise ArgumentError.new("authenticated nullable-array lanes require one admitted MRK4 mark")
      end

      granule = retained_granule_at(mark_index)
      if granule.row_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact parent rows exceed the BinaryBulk in-memory domain")
      end
      shards = granule.shard_view_for_authenticated_reader
      lane_sizes = nil.as(Bytes?)
      lane_nulls = nil.as(Bytes?)
      lane_values = nil.as(Bytes?)

      # Mirror the complete-window cursor's descriptor-check order: reject a
      # missing name, duplicate name, or omitted payload before comparing the
      # complete observed roster. A present zero-byte payload stays distinct
      # from an omitted zero-span lane.
      shards.each_with_index do |shard, index|
        name = shard.stream_name ||
               raise(CorruptPartError.new("Compact mrk4 callback has no stream name"))
        index.times do |prior_index|
          if shards[prior_index].stream_name == name
            raise CorruptPartError.new("Compact mrk4 callback roster duplicates a stream name")
          end
        end
        unless shard.payload_available?
          raise CorruptPartError.new("Compact shard payload was not read or authenticated")
        end

        bytes = shard.bytes_for_authenticated_reader
        readonly = Bytes.new(bytes.to_unsafe, bytes.size, read_only: true)
        case index
        when 0
          lane_sizes = readonly
        when 1
          lane_nulls = readonly
        when 2
          lane_values = readonly
        end
      end

      unless shards.size == observed_callback_roster.size
        raise CorruptPartError.new("Compact mrk4 callbacks differ from the selected serializer roster")
      end
      shards.each_with_index do |shard, index|
        unless shard.stream_name == observed_callback_roster[index]
          raise CorruptPartError.new("Compact mrk4 callbacks differ from the selected serializer roster")
        end
      end
      unless shards[0]?.try(&.slot_index) == slot_indexes[0] &&
             shards[1]?.try(&.slot_index) == slot_indexes[1] &&
             shards[2]?.try(&.slot_index) == slot_indexes[2]
        raise CorruptPartError.new("Compact physical callback slots differ from the admitted nullable-array bindings")
      end

      {
        granule.row_count,
        lane_sizes || raise(CorruptPartError.new("Compact mrk4 size callback is missing")),
        lane_nulls || raise(CorruptPartError.new("Compact mrk4 null callback is missing")),
        lane_values || raise(CorruptPartError.new("Compact mrk4 data callback is missing")),
      }
    end

    # Borrow the four exact Array(Tuple(UInt64, String)) callback payloads
    # after validating the complete ordered MRK4 roster. The caller retains
    # this window for the lifetime of every read-only lane slice.
    protected def authenticated_array_tuple_uint64_string_lanes(
      mark_index : Int32,
      observed_callback_roster : Array(String),
      slot_indexes : {Int32, Int32, Int32, Int32},
    ) : {UInt64, Bytes, Bytes, Bytes, Bytes}
      unless @mode.mrk4? && @granules.size == 1 && @first_mark == mark_index &&
             observed_callback_roster.size == 4
        raise ArgumentError.new("authenticated Array(Tuple) lanes require one admitted MRK4 mark")
      end

      granule = retained_granule_at(mark_index)
      if granule.row_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact parent rows exceed the BinaryBulk in-memory domain")
      end

      shards = granule.shard_view_for_authenticated_reader
      # Mirror the complete-window cursor's descriptor and payload order. A
      # present empty payload stays distinct from an omitted zero-span lane.
      shards.each_with_index do |shard, index|
        name = shard.stream_name ||
               raise(CorruptPartError.new("Compact mrk4 callback has no stream name"))
        index.times do |prior_index|
          if shards[prior_index].stream_name == name
            raise(CorruptPartError.new("Compact mrk4 callback roster duplicates a stream name"))
          end
        end
        unless shard.payload_available?
          raise(CorruptPartError.new("Compact shard payload was not read or authenticated"))
        end
      end

      unless shards.size == observed_callback_roster.size
        raise CorruptPartError.new("Compact mrk4 callbacks differ from the selected serializer roster")
      end
      shards.each_with_index do |shard, index|
        unless shard.stream_name == observed_callback_roster[index]
          raise CorruptPartError.new("Compact mrk4 callbacks differ from the selected serializer roster")
        end
      end
      unless shards[0]?.try(&.slot_index) == slot_indexes[0] &&
             shards[1]?.try(&.slot_index) == slot_indexes[1] &&
             shards[2]?.try(&.slot_index) == slot_indexes[2] &&
             shards[3]?.try(&.slot_index) == slot_indexes[3]
        raise CorruptPartError.new("Compact physical callback slots differ from the admitted Array(Tuple) bindings")
      end

      size_shard = shards[0]? || raise(CorruptPartError.new("Compact mrk4 size callback is missing"))
      uint64_shard = shards[1]? || raise(CorruptPartError.new("Compact mrk4 UInt64 callback is missing"))
      string_size_shard = shards[2]? || raise(CorruptPartError.new("Compact mrk4 String size callback is missing"))
      string_data_shard = shards[3]? || raise(CorruptPartError.new("Compact mrk4 String data callback is missing"))
      size_bytes = size_shard.bytes_for_authenticated_reader
      uint64_bytes = uint64_shard.bytes_for_authenticated_reader
      string_size_bytes = string_size_shard.bytes_for_authenticated_reader
      string_data_bytes = string_data_shard.bytes_for_authenticated_reader

      {
        granule.row_count,
        Bytes.new(size_bytes.to_unsafe, size_bytes.size, read_only: true),
        Bytes.new(uint64_bytes.to_unsafe, uint64_bytes.size, read_only: true),
        Bytes.new(string_size_bytes.to_unsafe, string_size_bytes.size, read_only: true),
        Bytes.new(string_data_bytes.to_unsafe, string_data_bytes.size, read_only: true),
      }
    end

    # Nonallocating descriptor count for workspace preflight before asking for
    # an owned granule snapshot.
    def mark_count : Int32
      @granules.size
    end

    # Checks a caller's detached shards against the private captured granule
    # without returning the trusted shard owners.
    def matches_shards_at?(mark : Int, shards : Array(CompactPartPhysicalShard)) : Bool
      return false if mark < @first_mark || mark - @first_mark >= @granules.size
      granule = retained_granule_at(mark)
      granule.try(&.matches_shards?(shards)) || false
    end

    def granule_at(mark : Int) : CompactPartPhysicalGranule
      retained_granule_at(mark).detached_copy
    end

    def shard_count_at(mark : Int) : Int32
      retained_granule_at(mark).shard_count
    end

    def shard_bytes_at(mark : Int, slot_index : Int) : Bytes
      retained_granule_at(mark).shard_bytes_at(slot_index)
    end

    # Internal readers may borrow authenticated payload bytes while retaining
    # this window. Public shard_bytes_at continues to return a detached copy.
    protected def shard_bytes_for_authenticated_reader(mark : Int, slot_index : Int) : Bytes
      retained_granule_at(mark).shard_view_for_authenticated_reader[slot_index].bytes_for_authenticated_reader
    end

    def row_offset_at(mark : Int) : UInt64
      retained_granule_at(mark).row_offset
    end

    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactPartPhysicalWindow).to_u64
      bytes = checked_add(bytes, string_owner_bytes(@column))
      bytes = checked_add(bytes, instance_sizeof(Array(CompactPartPhysicalGranule)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(@granules.size.to_u64, sizeof(Pointer(CompactPartPhysicalGranule)).to_u64))
      @granules.each { |granule| bytes = checked_add(bytes, granule.retained_workspace_bytes) }
      bytes
    end

    # Internal readers must retain the window while borrowing a granule.
    protected def retained_granule_at(mark : Int) : CompactPartPhysicalGranule
      unless mark >= @first_mark && mark - @first_mark < @granules.size
        raise ArgumentError.new("Compact window mark is outside its captured grid")
      end
      @granules[(mark - @first_mark).to_i]
    end

    private def string_owner_bytes(value : String) : UInt64
      checked_add(instance_sizeof(String).to_u64, value.bytesize.to_u64 + 1_u64)
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact physical window workspace overflows") if right > UInt64::MAX - left
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact physical window workspace overflows") if left > 0_u64 && right > UInt64::MAX // left
      left * right
    end
  end
end

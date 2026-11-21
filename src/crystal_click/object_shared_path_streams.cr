module CrystalClick
  # Detached owner for one exact path/chunk Data slice and its getter tape.
  class ObjectSharedPathStreams
    @data : Bytes?
    @logical_data_size : Int32
    @events : Array(ObjectSharedPathSubstreamEvent)
    @coordinate_context : ObjectSharedInlineCoordinateContext?
    @callback_relocations : Array(ObjectSharedInlineCallbackRelocation)

    def initialize(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      @coordinate_context : ObjectSharedInlineCoordinateContext? = nil,
      callback_relocations : Array(ObjectSharedInlineCallbackRelocation) = [] of ObjectSharedInlineCallbackRelocation,
      provenance_budget : BinaryCodecBudget? = nil,
    )
      initialize(data, data.size, events, @coordinate_context, callback_relocations, provenance_budget)
    end

    # Name-only owners are internal to Compact Advanced filtered scans. They
    # retain authenticated logical extents and getter offsets without
    # manufacturing an empty or readable Data payload.
    # :nodoc:
    def self.without_data(
      logical_data_size : Int32,
      events : Array(ObjectSharedPathSubstreamEvent),
      coordinate_context : ObjectSharedInlineDataCoordinateContext,
      provenance_budget : BinaryCodecBudget,
    ) : ObjectSharedPathStreams
      coordinate_context.validate_unread_path_interval!(0_u64, logical_data_size.to_u64)
      new(nil, logical_data_size, events, coordinate_context, [] of ObjectSharedInlineCallbackRelocation, provenance_budget)
    end

    private def initialize(
      data : Bytes?,
      @logical_data_size : Int32,
      events : Array(ObjectSharedPathSubstreamEvent),
      @coordinate_context : ObjectSharedInlineCoordinateContext?,
      callback_relocations : Array(ObjectSharedInlineCallbackRelocation),
      provenance_budget : BinaryCodecBudget?,
    )
      if @logical_data_size < 0
        raise ArgumentError.new("Object shared path Data extent must be nonnegative")
      end
      if context = @coordinate_context
        budget = provenance_budget || raise(ArgumentError.new("authenticated path streams require their operation budget"))
        unless context.path_data_size == @logical_data_size
          raise ArgumentError.new("Object shared path coordinate context does not match the detached Data extent")
        end
        if payload = data
          unless payload.size == @logical_data_size
            raise ArgumentError.new("Object shared path payload differs from its logical Data extent")
          end
          context.validate_path_bytes!(0_u64, payload, budget)
        else
          context.validate_unread_path_interval!(0_u64, @logical_data_size.to_u64)
        end
      elsif data.try(&.size) != @logical_data_size
        raise ArgumentError.new("Object shared path payload differs from its logical Data extent")
      end
      @data = data.try(&.dup)
      @callback_relocations = callback_relocations.dup
      # Events are immutable and own their names; duplicating the array
      # is sufficient to detach the mutable collection boundary.
      @events = events.dup
    end

    def data : Bytes
      (@data || raise(CorruptPartError.new("Object shared path Data payload was not read or authenticated"))).dup
    end

    # :nodoc:
    # Read-only internal view into the detached Data owner. Callers retaining
    # this slice must retain this ObjectSharedPathStreams instance as well.
    def data_view : Bytes
      data = @data || raise(CorruptPartError.new("Object shared path Data payload was not read or authenticated"))
      Bytes.new(data.to_unsafe, data.size, read_only: true)
    end

    def events : Array(ObjectSharedPathSubstreamEvent)
      @events.dup
    end

    # Non-allocating inspection lets outer physical owners preflight aggregate
    # work before requesting detached Data or tape snapshots.
    def data_size : Int32
      @logical_data_size
    end

    def data_available? : Bool
      !@data.nil?
    end

    def event_count : Int32
      @events.size
    end

    def data_byte_at(index : Int) : UInt8
      (@data || raise(CorruptPartError.new("Object shared path Data payload was not read or authenticated")))[index]
    end

    def event_at(index : Int) : ObjectSharedPathSubstreamEvent
      @events[index]
    end

    # Retains the authenticated physical Data resolver and exact path interval
    # alongside the detached Data bytes. Ordinary/encoder-created streams do
    # not have physical provenance and therefore return nil.
    def coordinate_context : ObjectSharedInlineCoordinateContext?
      @coordinate_context
    end

    def callback_relocation_count : Int32
      @callback_relocations.size
    end

    def callback_relocation_at(index : Int) : ObjectSharedInlineCallbackRelocation
      @callback_relocations[index]
    end

    def callback_relocations : Array(ObjectSharedInlineCallbackRelocation)
      @callback_relocations.dup
    end
  end
end

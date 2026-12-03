module CrystalClick
  # Lexically owns an authenticated Compact data image for repeated exact
  # MRK4 UInt64 + Array(Tuple(UInt64, String)) event-view scans. The session is
  # fiber-bound, admits one active scan, and releases its bytes at scope exit.
  class CompactEventSnapshotSession
    @table : TypedPartTable
    @owner_fiber : Fiber
    @snapshot : CompactAuthenticatedDataSnapshot?
    @snapshot_workspace_bytes : UInt64
    @scanning : Bool
    @closed : Bool

    private def initialize(
      @table : TypedPartTable,
      snapshot : CompactAuthenticatedDataSnapshot,
      @snapshot_workspace_bytes : UInt64,
    )
      @owner_fiber = Fiber.current
      @snapshot = snapshot
      @scanning = false
      @closed = false
    end

    def self.with(
      table : TypedPartTable,
      &block : CompactEventSnapshotSession -> T
    ) : T forall T
      snapshot, workspace_bytes = table.prepare_compact_event_snapshot!
      session = new(table, snapshot, workspace_bytes)
      begin
        yield session
      ensure
        session.close_from_scope!
      end
    end

    # Each scan gets a fresh indexed image, UInt64 workspace, and transport
    # budget. A failed callback releases scan-local state without spending the
    # table's live reader counters, so the same captured image can be retried.
    def scan(& : WidePartTableBatch -> Nil) : Nil
      ensure_owner!
      raise ArgumentError.new("Compact event snapshot session is closed") if @closed
      raise ArgumentError.new("Compact event snapshot session is already scanning") if @scanning

      @scanning = true
      begin
        snapshot = @snapshot || raise(CorruptPartError.new("Compact event snapshot lost its captured image"))
        @table.scan_typed_compact_event_snapshot(snapshot, @snapshot_workspace_bytes) { |batch| yield batch }
      ensure
        @scanning = false
      end
      nil
    end

    protected def close_from_scope! : Nil
      ensure_owner!
      raise ArgumentError.new("Compact event snapshot session is already scanning") if @scanning
      return nil if @closed

      @closed = true
      @snapshot = nil
      @table.release_compact_event_snapshot!
      nil
    end

    private def ensure_owner! : Nil
      unless Fiber.current.same?(@owner_fiber)
        raise ArgumentError.new("Compact event snapshot session must be used by its owner fiber")
      end
      nil
    end
  end

  class TypedPartTable
    # Capture the exact ordinary Compact MRK4 event pair into an owner-fiber
    # lexical scope. This remains opt-in; scan_typed_event_views stays live.
    def with_compact_event_snapshot(
      &block : CompactEventSnapshotSession -> T
    ) : T forall T
      CompactEventSnapshotSession.with(self) do |session|
        yield session
      end
    end

    protected def prepare_compact_event_snapshot! : {CompactAuthenticatedDataSnapshot, UInt64}
      unless singleton_compact_backend?
        raise UnsupportedFormatError.new("Compact event snapshot requires one selected Compact part")
      end
      reader = @entries[0].reader.as?(CompactPartTable) ||
               raise(UnsupportedFormatError.new("Compact event snapshot requires one selected Compact part"))
      reader.capture_compact_event_snapshot
    end

    # :nodoc:
    # Test-visible identity guard for the key/event reader bindings admitted
    # for this exact two-column profile.
    def compact_event_snapshot_contexts_same? : Bool
      return false unless singleton_compact_backend?
      reader = @entries[0].reader.as?(CompactPartTable) || return false
      reader.compact_event_snapshot_contexts_same?
    end

    protected def release_compact_event_snapshot! : Nil
      return nil unless singleton_compact_backend?
      reader = @entries[0].reader.as?(CompactPartTable) || return nil
      reader.release_compact_event_snapshot
      nil
    end

    protected def scan_typed_compact_event_snapshot(
      snapshot : CompactAuthenticatedDataSnapshot,
      snapshot_workspace_bytes : UInt64,
      & : WidePartTableBatch -> Nil
    ) : Nil
      unless singleton_compact_backend?
        raise CorruptPartError.new("Compact event snapshot table changed its selected backend")
      end
      reader = @entries[0].reader.as?(CompactPartTable) ||
               raise(CorruptPartError.new("Compact event snapshot lost its Compact backend"))
      reader.scan_typed_compact_event_snapshot(snapshot, snapshot_workspace_bytes) do |batch|
        yield rebase_batch!(batch, 0, 0_u64)
      end
      nil
    end
  end
end

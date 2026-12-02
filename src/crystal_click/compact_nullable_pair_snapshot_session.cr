module CrystalClick
  # Lexically owns the detached compressed data images used by repeated exact
  # Compact nullable-pair scans. The session is bound to its creating fiber,
  # permits one active scan, and releases every image when the scope exits.
  class CompactNullablePairSnapshotSession
    @table : TypedPartTable
    @owner_fiber : Fiber
    @images : Array(CompactNullablePairSnapshotImage)
    @part_bounds : Array(CompactNullablePairGroupWorkspaceBounds)
    @snapshot_storage_bytes : UInt64
    @scanning : Bool
    @closed : Bool

    private def initialize(
      @table : TypedPartTable,
      @images : Array(CompactNullablePairSnapshotImage),
      @part_bounds : Array(CompactNullablePairGroupWorkspaceBounds),
      @snapshot_storage_bytes : UInt64,
    )
      @owner_fiber = Fiber.current
      @scanning = false
      @closed = false
    end

    def self.with(
      table : TypedPartTable,
      &block : CompactNullablePairSnapshotSession -> T
    ) : T forall T
      images, part_bounds, snapshot_storage_bytes = table.prepare_compact_nullable_pair_snapshot!
      session = new(table, images, part_bounds, snapshot_storage_bytes)
      begin
        yield session
      ensure
        session.close_from_scope!
      end
    end

    # Scan the immutable snapshot in source order. The key slice borrows the
    # per-group slab through the callback. A copied payload row keeps its mark
    # owner. Each scan uses a fresh transport budget over the captured bytes.
    # The session reuses those bytes until its scope exits.
    def scan(
      workers : Int,
      batch_rows : Int = WidePartTable::DEFAULT_BATCH_ROWS,
      & : CompactNullablePairBatch -> Nil
    ) : Nil
      ensure_owner!
      raise ArgumentError.new("Compact nullable-pair snapshot session is closed") if @closed
      raise ArgumentError.new("Compact nullable-pair snapshot session is already scanning") if @scanning

      @scanning = true
      begin
        @table.scan_typed_compact_nullable_pair_snapshot(
          @images,
          @part_bounds,
          @snapshot_storage_bytes,
          workers,
          batch_rows,
        ) { |batch| yield batch }
      ensure
        @scanning = false
      end
      nil
    end

    protected def close_from_scope! : Nil
      ensure_owner!
      raise ArgumentError.new("Compact nullable-pair snapshot session is already scanning") if @scanning
      return nil if @closed

      @closed = true
      @images.clear
      @part_bounds.clear
      nil
    end

    private def ensure_owner! : Nil
      unless Fiber.current.same?(@owner_fiber)
        raise ArgumentError.new("Compact nullable-pair snapshot session must be used by its owner fiber")
      end
      nil
    end
  end

  class TypedPartTable
    # Capture the exact ordinary MRK4 UInt64 plus
    # Array(Nullable(UInt64)) selection into an owner-fiber lexical scope.
    # Scans use the captured bytes for the lifetime of the block.
    def with_compact_nullable_pair_snapshot(
      &block : CompactNullablePairSnapshotSession -> T
    ) : T forall T
      CompactNullablePairSnapshotSession.with(self) do |session|
        yield session
      end
    end

    # Compute one bound census per part, admit the retained bytes and shared
    # readers together, then capture every part before exposing the session.
    # Worker-dependent workspace is admitted again by each scan before it
    # creates scan images or publishes callbacks.
    protected def prepare_compact_nullable_pair_snapshot! : {Array(CompactNullablePairSnapshotImage), Array(CompactNullablePairGroupWorkspaceBounds), UInt64}
      unless parallel_nullable_pair_scan_candidate?
        raise UnsupportedFormatError.new("Compact nullable-pair snapshot requires exact ordinary MRK4 UInt64 and Array(Nullable(UInt64)) selections")
      end

      storage_bytes = 0_u64
      shared_reader_bytes = 0_u64
      part_bounds = Array(CompactNullablePairGroupWorkspaceBounds).new(@entries.size)
      @entries.each do |entry|
        reader = entry.reader.as(CompactPartTable)
        bounds = reader.parallel_nullable_pair_group_scan_bounds ||
                 raise UnsupportedFormatError.new("Compact nullable-pair snapshot has no bounded exact mark plan")
        part_storage = reader.nullable_pair_snapshot_storage_bytes
        if part_storage == UInt64::MAX || part_storage > UInt64::MAX - storage_bytes
          raise BoundsError.new("Compact nullable-pair snapshot storage exceeds its retained workspace limit")
        end
        storage_bytes += part_storage
        if bounds.part_shared_retained_bytes == UInt64::MAX ||
           bounds.part_shared_retained_bytes > UInt64::MAX - shared_reader_bytes
          raise BoundsError.new("Compact nullable-pair shared reader state exceeds its retained workspace limit")
        end
        shared_reader_bytes += bounds.part_shared_retained_bytes
        part_bounds << bounds
      end

      cap = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      admission_bytes = nullable_pair_snapshot_persistent_workspace_bytes(
        @entries.size,
        storage_bytes,
        shared_reader_bytes,
      )
      if admission_bytes > cap
        raise BoundsError.new("Compact nullable-pair snapshot and shared readers exceed their retained workspace limit")
      end

      images = Array(CompactNullablePairSnapshotImage).new(@entries.size)
      @entries.each do |entry|
        reader = entry.reader.as(CompactPartTable)
        images << reader.capture_nullable_pair_snapshot
      end
      {images, part_bounds, storage_bytes}
    end
  end
end

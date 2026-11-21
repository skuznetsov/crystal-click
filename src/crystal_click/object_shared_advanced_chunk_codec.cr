module CrystalClick
  # Composes the independent whole-object Copy representation with the
  # per-path Dynamic columns for one exact logical Object chunk.
  module ObjectSharedAdvancedChunkCodec
    DYNAMIC_TYPE             = BinaryDataType.dynamic(max_types: 0)
    JSON_DYNAMIC_MAX_TYPES   = DynamicStructure::MAX_ORDINARY_TYPES
    EMPTY_DYNAMIC_STRUCTURE  = DynamicStructure.new([] of BinaryDataType)
    EMPTY_DYNAMIC_STRUCTURES = {"root" => EMPTY_DYNAMIC_STRUCTURE}

    private struct PathCursor
      getter name : String
      getter bucket : Int32

      def initialize(@name : String, @bucket : Int32)
      end

      def name_byte_size : Int32
        @name.bytesize
      end
    end

    def self.encode(
      rows : Array(ObjectSharedMapRow),
      bucket_count : Int32,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile = ObjectSharedPathCodec::COMPACT_PROFILE,
      shared_json_policy : ObjectSharedAdvancedJsonWritePolicy? = nil,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
    ) : ObjectSharedAdvancedChunk
      unless budget.writing?
        raise ArgumentError.new("Object shared advanced chunk encode requires a write-direction budget")
      end
      if shared_json_policy && (!nested_context || !nested_context.not_nil!.writing?)
        raise ArgumentError.new("shared JSON path encoding requires an inherited write context")
      end
      unless 1 <= bucket_count <= ObjectSharedBucketLayout::MAX_BUCKET_COUNT.to_i
        raise UnsupportedFormatError.new("Object shared advanced chunk bucket count must be between 1 and 256")
      end
      if rows.size > Int32::MAX
        raise UnsupportedFormatError.new("Object shared advanced chunk row count exceeds Int32")
      end

      row_count = rows.size.to_u64
      total_entries, _referenced_path_bytes = preflight_input_rows(rows, budget)
      unique_paths = collect_paths(rows, bucket_count, total_entries, budget)
      ordered_paths = sort_paths(unique_paths, budget)
      structures = bucket_structures(ordered_paths, bucket_count, row_count, budget)

      # Copy is one exact chunk and retains the original per-row path order.
      # The same budget then continues through all full-cardinality path rows.
      copy_streams = ObjectSharedCopyCodec.encode_with_budget(rows, structures, budget)
      chunks = encode_path_chunks(
        rows,
        ordered_paths,
        bucket_count,
        row_count,
        budget,
        profile,
        shared_json_policy,
        nested_context,
      )
      ObjectSharedAdvancedChunk.new(row_count, copy_streams, chunks)
    end

    def self.decode(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      copy : ObjectSharedCopyStreams,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile = ObjectSharedPathCodec::COMPACT_PROFILE,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
    ) : Array(ObjectSharedMapRow)
      if budget.writing?
        raise ArgumentError.new("Object shared advanced chunk decode requires a read-direction budget")
      end
      unless 1 <= bucket_chunks.size <= ObjectSharedBucketLayout::MAX_BUCKET_COUNT
        raise CorruptPartError.new("Object shared advanced chunk has an invalid bucket count")
      end
      preflight_stream_snapshots!(bucket_chunks, copy, budget)

      row_count = bucket_chunks[0].row_count
      if row_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Object shared advanced chunk row count exceeds Int32")
      end
      path_count, path_bytes = preflight_bucket_chunks(bucket_chunks, row_count, budget)
      structures = structures_from_chunks(bucket_chunks, row_count, path_count, path_bytes, budget)

      rows = ObjectSharedCopyCodec.decode_with_budget(
        copy.sizes,
        copy.indexes,
        copy.values,
        structures,
        budget,
      )
      unless rows.size.to_u64 == row_count
        raise CorruptPartError.new("Object shared Copy row count disagrees with its per-path chunks")
      end

      ordered_paths = order_physical_paths(bucket_chunks, path_count, path_bytes, budget)
      verify_path_values(rows, ordered_paths, budget, profile, nested_context)
      rows
    end

    # Direct SharedData decode for Compact Advanced JSON. Copy values are
    # appended to their pre-bound sparse columns while parsing; no per-row
    # ObjectSharedMapRow or entry arrays are created for this lane.
    def self.decode_into_columns(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      copy : ObjectSharedCopyStreams,
      budget : BinaryCodecBudget,
      output : CompactJsonColumnarBatch,
      row_offset : Int32,
      profile : BinaryBulkProfile = ObjectSharedPathCodec::COMPACT_PROFILE,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
      verify_copy_data : Bool = true,
      &validate_path : String -> Nil
    ) : UInt64
      if budget.writing?
        raise ArgumentError.new("Object shared advanced chunk decode requires a read-direction budget")
      end
      unless 1 <= bucket_chunks.size <= ObjectSharedBucketLayout::MAX_BUCKET_COUNT
        raise CorruptPartError.new("Object shared advanced chunk has an invalid bucket count")
      end
      preflight_stream_snapshots!(bucket_chunks, copy, budget, verify_copy_data)

      row_count = bucket_chunks[0].row_count
      if row_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Object shared advanced chunk row count exceeds Int32")
      end
      path_count, path_bytes = preflight_bucket_chunks(bucket_chunks, row_count, budget)
      structures = structures_from_chunks(bucket_chunks, row_count, path_count, path_bytes, budget)
      columns_by_index = bind_columns_by_dictionary_index(bucket_chunks, path_count, budget, output) do |name|
        yield name
      end

      decoded_rows = if output.selected_mark? && verify_copy_data
                       copy.decode_selected_references_with_budget(
                         structures,
                         output,
                         row_offset,
                         budget,
                       )
                       values_lane = copy.selected_values_view
                       values_context = BinaryCodecContext.new(
                         budget.limits,
                         values_lane,
                         false,
                         budget,
                         false,
                       )
                       verify_selected_path_values_in_columns(
                         bucket_chunks,
                         columns_by_index,
                         values_context,
                         values_lane,
                         output,
                         row_offset,
                         row_count.to_i,
                         budget,
                         profile,
                         nested_context,
                       )
                       row_count
                     else
                       copy.decode_into_columns_with_budget(
                         structures,
                         columns_by_index,
                         output,
                         row_offset,
                         budget,
                       )
                     end
      unless decoded_rows == row_count
        raise CorruptPartError.new("Object shared Copy row count disagrees with its per-path chunks")
      end

      if verify_copy_data && !output.selected_mark?
        verify_path_values_in_columns(
          bucket_chunks,
          columns_by_index,
          output,
          row_offset,
          row_count.to_i,
          budget,
          profile,
          nested_context,
        )
      end
      row_count
    end

    private def self.preflight_input_rows(
      rows : Array(ObjectSharedMapRow),
      budget : BinaryCodecBudget,
    ) : Tuple(UInt64, UInt64)
      entry_count = 0_u64
      path_bytes = 0_u64
      rows.each do |row|
        count = row.entry_count.to_u64
        if count > Int32::MAX.to_u64 - entry_count
          raise UnsupportedFormatError.new("Object shared advanced chunk entry count exceeds Int32")
        end
        entry_count += count
        row.entry_count.times do |index|
          entry = row.entry_at(index)
          if entry.value.is_null?
            raise UnsupportedFormatError.new("Object shared advanced Copy omits top-level NULL values")
          end
          size = entry.path_byte_size.to_u64
          if size > UInt64::MAX - path_bytes
            raise UnsupportedFormatError.new("Object shared advanced path work overflows UInt64")
          end
          path_bytes += size
        end
      end
      # Charge the borrowed path-byte comparisons and one entry visit before
      # building any retained path keys or arrays proportional to input rows.
      budget.preflight_children(entry_count)
      budget.charge_elements(path_bytes)
      {entry_count, path_bytes}
    end

    private def self.collect_paths(
      rows : Array(ObjectSharedMapRow),
      bucket_count : Int32,
      total_entries : UInt64,
      budget : BinaryCodecBudget,
    ) : Hash(String, Int32)
      unique = Hash(String, Int32).new
      rows.each do |row|
        row.entry_count.times do |index|
          entry = row.entry_at(index)
          name = String.build(entry.path_byte_size) do |io|
            entry.path_byte_size.times { |byte_index| io.write_byte(entry.path_byte_at(byte_index)) }
          end
          bucket = ObjectSharedBucketLayout.bucket_for(name, bucket_count)
          existing = unique[name]?
          if existing && existing != bucket
            raise UnsupportedFormatError.new("Object shared path has inconsistent hash-bucket ownership")
          end
          unique[name] = bucket unless existing
          budget.charge_node
        end
      end
      unless unique.size.to_u64 <= total_entries
        raise UnsupportedFormatError.new("Object shared path dictionary exceeds its entry domain")
      end
      unique
    end

    private def self.sort_paths(
      unique_paths : Hash(String, Int32),
      budget : BinaryCodecBudget,
    ) : Array(PathCursor)
      count = unique_paths.size.to_u64
      budget.preflight_children(count)
      paths = Array(PathCursor).new(unique_paths.size)
      unique_paths.each do |name, bucket|
        detached = String.new(name.to_slice)
        paths << PathCursor.new(detached, bucket)
        budget.charge_node
      end
      path_bytes = 0_u64
      paths.each do |path|
        path_size = path.name_byte_size.to_u64
        if path_size > UInt64::MAX - path_bytes
          raise UnsupportedFormatError.new("Object shared dictionary path work overflows UInt64")
        end
        path_bytes += path_size
      end
      comparisons = sort_depth(count)
      budget.charge_elements(checked_multiply(path_bytes, comparisons, true, "path sort work"))
      paths.sort! do |left, right|
        ObjectSharedChunkStructure.compare_paths(left.name, right.name)
      end
      paths
    end

    private def self.bucket_structures(
      paths : Array(PathCursor),
      bucket_count : Int32,
      row_count : UInt64,
      budget : BinaryCodecBudget,
    ) : Array(ObjectSharedChunkStructure)
      edge_count = bucket_count.to_u64 + paths.size.to_u64
      budget.preflight_children(edge_count)
      path_bytes = 0_u64
      paths.each do |path|
        size = path.name_byte_size.to_u64
        if size > UInt64::MAX - path_bytes
          raise UnsupportedFormatError.new("Object shared dictionary path work overflows UInt64")
        end
        path_bytes += size
      end
      budget.charge_elements(path_bytes)
      grouped = Array(Array(String)).new(bucket_count) { [] of String }
      paths.each do |path|
        grouped[path.bucket] << path.name
        budget.charge_node
      end
      structures = Array(ObjectSharedChunkStructure).new(bucket_count)
      grouped.each do |names|
        structures << ObjectSharedChunkStructure.new(
          row_count,
          names,
          {0_u64, 0_u64},
          {0_u64, 0_u64},
          {0_u64, 0_u64},
        )
        budget.charge_node
      end
      structures
    end

    private def self.encode_path_chunks(
      rows : Array(ObjectSharedMapRow),
      paths : Array(PathCursor),
      bucket_count : Int32,
      row_count : UInt64,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      shared_json_policy : ObjectSharedAdvancedJsonWritePolicy?,
      nested_context : ObjectSharedNestedSerializationContext?,
    ) : Array(ObjectSharedPhysicalChunk)
      slots = checked_multiply(paths.size.to_u64, row_count, true, "per-path row slots")
      budget.preflight_children(slots)
      # Reserve every per-path row reference before materializing the first
      # Array, so path-count x chunk-rows cannot fail only after partial output.
      budget.charge_elements(slots)
      cursors = Array(Int32).new(rows.size, 0)
      path_records = Array(Array(ObjectSharedPhysicalPath)).new(bucket_count) { [] of ObjectSharedPhysicalPath }
      paths.each do |path|
        streams = if policy = shared_json_policy
                    json_context = nested_context.not_nil!
                    budget.preflight_children(row_count)
                    budget.charge_elements(row_count)
                    path_values = Array(BinaryValue?).new(rows.size)
                    budget.preflight_children(row_count)
                    observed_json_types = Array(BinaryDataType).new(rows.size)
                    rows.each_with_index do |row, row_index|
                      cursor = cursors[row_index]
                      value : BinaryValue? = nil
                      if cursor < row.entry_count
                        entry = row.entry_at(cursor)
                        comparison = compare_entry_path(entry, path.name, budget)
                        if comparison < 0
                          raise UnsupportedFormatError.new("Object shared path cursor skipped an input entry")
                        elsif comparison == 0
                          value = entry.value
                          cursors[row_index] = cursor + 1
                        end
                      end
                      if actual = value
                        if actual.type.contains_json? && !observed_json_types.any? { |existing| existing == actual.type }
                          observed_json_types << actual.type
                        end
                      end
                      path_values << value
                    end
                    ordinary_types = policy.ordinary_types_for(observed_json_types, budget)
                    if ordinary_types.empty?
                      path_rows = Array(BinaryValue).new(rows.size)
                      path_values.each do |value|
                        path_rows << BinaryValue.dynamic(DYNAMIC_TYPE, value)
                        budget.charge_node
                      end
                      ObjectSharedPathCodec.encode_with_budget(
                        DYNAMIC_TYPE,
                        EMPTY_DYNAMIC_STRUCTURES,
                        path_rows,
                        budget,
                        profile: profile,
                      )
                    else
                      dynamic_type = BinaryDataType.dynamic(max_types: policy.max_ordinary_types)
                      census = ObjectSharedDynamicSiteCensus.build(
                        path_values,
                        ordinary_types,
                        policy,
                        budget,
                      )
                      path_rows = Array(BinaryValue).new(rows.size)
                      path_values.each do |value|
                        path_rows << BinaryValue.dynamic(dynamic_type, value)
                        budget.charge_node
                      end
                      ObjectSharedPathCodec.encode_with_json_children_with_budget(
                        dynamic_type,
                        census.structures,
                        path_rows,
                        budget,
                        census.leaf_bindings,
                        json_context,
                        profile,
                        policy,
                      )
                    end
                  else
                    path_rows = Array(BinaryValue).new(rows.size)
                    rows.each_with_index do |row, row_index|
                      cursor = cursors[row_index]
                      value : BinaryValue? = nil
                      if cursor < row.entry_count
                        entry = row.entry_at(cursor)
                        comparison = compare_entry_path(entry, path.name, budget)
                        if comparison < 0
                          raise UnsupportedFormatError.new("Object shared path cursor skipped an input entry")
                        elsif comparison == 0
                          value = entry.value
                          cursors[row_index] = cursor + 1
                        end
                      end
                      path_rows << BinaryValue.dynamic(DYNAMIC_TYPE, value)
                      budget.charge_node
                    end
                    ObjectSharedPathCodec.encode_with_budget(
                      DYNAMIC_TYPE,
                      EMPTY_DYNAMIC_STRUCTURES,
                      path_rows,
                      budget,
                      profile: profile,
                    )
                  end
        path_records[path.bucket] << ObjectSharedPhysicalPath.new(path.name, streams)
        budget.charge_node
      end
      rows.each_with_index do |row, index|
        unless cursors[index] == row.entry_count
          raise UnsupportedFormatError.new("Object shared per-path rows did not consume every Copy entry")
        end
      end
      chunks = Array(ObjectSharedPhysicalChunk).new(bucket_count)
      path_records.each do |bucket_paths|
        chunks << ObjectSharedPhysicalChunk.new(row_count, bucket_paths)
        budget.charge_node
      end
      chunks
    end

    private def self.preflight_bucket_chunks(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      row_count : UInt64,
      budget : BinaryCodecBudget,
    ) : Tuple(UInt64, UInt64)
      path_count = 0_u64
      path_bytes = 0_u64
      bucket_chunks.each do |bucket|
        unless bucket.row_count == row_count
          raise CorruptPartError.new("Object shared bucket logical row counts disagree")
        end
        bucket.path_count.times do |index|
          if path_count == Int32::MAX.to_u64
            raise CorruptPartError.new("Object shared path dictionary exceeds Int32")
          end
          path_count += 1_u64
          size = bucket.path_at(index).name_byte_size.to_u64
          if size > UInt64::MAX - path_bytes
            raise CorruptPartError.new("Object shared path dictionary work overflows UInt64")
          end
          path_bytes += size
        end
      end
      edges = bucket_chunks.size.to_u64 + path_count
      budget.preflight_children(edges)
      budget.charge_elements(path_bytes)
      edges.times { budget.charge_node }
      {path_count, path_bytes}
    end

    private def self.preflight_stream_snapshots!(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      copy : ObjectSharedCopyStreams,
      budget : BinaryCodecBudget,
      verify_copy_data : Bool = true,
    ) : Nil
      copy_bytes = copy.sizes_size.to_u64 + copy.indexes_size.to_u64 + copy.values_size.to_u64
      path_count = 0_u64
      bucket_chunks.each do |bucket|
        count = bucket.path_count.to_u64
        if count > UInt64::MAX - path_count
          raise CorruptPartError.new("Object shared path count overflows UInt64")
        end
        path_count += count
      end
      # Bound the path-by-path scan before inspecting any path-owned extents.
      budget.ensure_future_nodes(path_count)
      budget.ensure_future_elements(path_count)

      path_bytes = 0_u64
      event_count = 0_u64
      bucket_chunks.each do |bucket|
        bucket.path_count.times do |index|
          streams = bucket.path_at(index).streams
          if verify_copy_data && !streams.data_available?
            raise CorruptPartError.new("strict Object shared verification requires every path Data payload")
          end
          data_size = streams.data_available? ? streams.data_size.to_u64 : 0_u64
          if data_size > UInt64::MAX - path_bytes
            raise CorruptPartError.new("Object shared path input bytes overflow UInt64")
          end
          path_bytes += data_size
          count = streams.event_count.to_u64
          if count > UInt64::MAX - event_count
            raise CorruptPartError.new("Object shared path event count overflows UInt64")
          end
          event_count += count
        end
      end
      if path_bytes > UInt64::MAX - copy_bytes
        raise CorruptPartError.new("Object shared chunk input bytes overflow UInt64")
      end
      # These non-consumptive checks run before any lane/data/event getter makes
      # a detached snapshot. Copy and path codecs still make the sole actual
      # wire charges, once each, on this shared budget.
      budget.ensure_wire_bytes(copy_bytes + path_bytes)
      budget.ensure_future_elements(event_count)
      nil
    end

    private def self.structures_from_chunks(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      row_count : UInt64,
      path_count : UInt64,
      path_bytes : UInt64,
      budget : BinaryCodecBudget,
    ) : Array(ObjectSharedChunkStructure)
      # Physical path getters and ObjectSharedChunkStructure each take an owned
      # snapshot; account both copies before requesting either one.
      budget.charge_elements(checked_multiply(path_bytes, 2_u64, false, "path metadata snapshot work"))
      structures = Array(ObjectSharedChunkStructure).new(bucket_chunks.size)
      bucket_chunks.each do |bucket|
        paths = Array(String).new(bucket.path_count)
        bucket.path_count.times do |index|
          paths << bucket.path_at(index).name
        end
        structures << ObjectSharedChunkStructure.new(
          row_count,
          paths,
          {0_u64, 0_u64},
          {0_u64, 0_u64},
          {0_u64, 0_u64},
        )
      end
      actual_path_count = 0_u64
      structures.each do |structure|
        actual_path_count += structure.path_count.to_u64
      end
      unless actual_path_count == path_count
        raise CorruptPartError.new("Object shared path structure changed during materialization")
      end
      structures
    end

    private def self.order_physical_paths(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      path_count : UInt64,
      path_bytes : UInt64,
      budget : BinaryCodecBudget,
    ) : Array(ObjectSharedPhysicalPath)
      budget.preflight_children(path_count)
      paths = Array(ObjectSharedPhysicalPath).new(path_count.to_i)
      bucket_chunks.each do |bucket|
        bucket.path_count.times do |index|
          paths << bucket.path_at(index)
        end
      end
      comparisons = sort_depth(path_count)
      budget.charge_elements(checked_multiply(path_bytes, comparisons, false, "path ordering work"))
      paths.sort! do |left, right|
        compare_physical_paths(left, right)
      end
      paths
    end

    private def self.compare_physical_paths(
      left : ObjectSharedPhysicalPath,
      right : ObjectSharedPhysicalPath,
    ) : Int32
      left_size = left.name_byte_size
      right_size = right.name_byte_size
      common_size = Math.min(left_size, right_size)
      common_size.times do |index|
        left_byte = left.name_byte_at(index)
        right_byte = right.name_byte_at(index)
        return -1 if left_byte < right_byte
        return 1 if left_byte > right_byte
      end
      left_size <=> right_size
    end

    private def self.verify_path_values(
      rows : Array(ObjectSharedMapRow),
      paths : Array(ObjectSharedPhysicalPath),
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
    ) : Nil
      slots = checked_multiply(rows.size.to_u64, paths.size.to_u64, false, "path value checks")
      budget.preflight_children(slots)
      # Charge the cross-representation cell walk before decoding any path
      # arrays. The per-path codec then charges its own recursive decoding.
      slots.times { budget.charge_node }
      cursors = Array(Int32).new(rows.size, 0)
      rows.each { budget.charge_node }
      paths.each do |path|
        decoded = decode_path_for_copy_verification(path, rows.size, budget, profile, nested_context)
        rows.each_with_index do |row, row_index|
          current = cursors[row_index]
          if current < row.entry_count
            entry = row.entry_at(current)
            comparison = compare_entry_path(entry, path, budget)
            if comparison < 0
              raise CorruptPartError.new("Object shared Copy path has no matching per-path Data stream")
            elsif comparison == 0
              if entry.value.is_null?
                raise CorruptPartError.new("Object shared Copy contains a NULL value omitted by native extraction")
              end
              value = decoded.row_at(row_index)
              unless !value.is_null? && value.child_count == 1 &&
                     values_equal?(entry.value, value.child_at(0), budget, 1)
                raise CorruptPartError.new("Object shared Copy value disagrees with its per-path Dynamic row")
              end
              cursors[row_index] = current + 1
            else
              ensure_absent_path_value!(decoded.row_at(row_index))
            end
          else
            ensure_absent_path_value!(decoded.row_at(row_index))
          end
        end
      end
      rows.each_with_index do |row, index|
        unless cursors[index] == row.entry_count
          raise CorruptPartError.new("Object shared Copy entry has no corresponding per-path Data stream")
        end
      end
      nil
    end

    private def self.bind_columns_by_dictionary_index(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      path_count : UInt64,
      budget : BinaryCodecBudget,
      output : CompactJsonColumnarBatch,
      &validate_path : String -> Nil
    ) : Array(CompactJsonColumnarColumn)
      # Dictionary ordinals follow the physical bucket/path traversal order.
      # Resolve one sparse output column per ordinal here so Copy cells never
      # allocate a path key or perform a per-cell hash lookup.
      budget.preflight_children(path_count)
      output.validate_workspace!(column_bindings_workspace_bytes(path_count))
      columns = Array(CompactJsonColumnarColumn).new(path_count.to_i)
      bucket_chunks.each do |bucket|
        bucket.path_count.times do |path_index|
          name = bucket.path_at(path_index).name
          yield name
          column = output.column_for(name) ||
                   raise(CorruptPartError.new("Object shared Copy path is outside the sealed Compact JSON output roster"))
          columns << column
        end
      end
      unless columns.size.to_u64 == path_count
        raise CorruptPartError.new("Object shared Copy column bindings changed during materialization")
      end
      columns
    end

    private def self.verify_path_values_in_columns(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      columns_by_index : Array(CompactJsonColumnarColumn),
      output : CompactJsonColumnarBatch,
      row_offset : Int32,
      row_count : Int32,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
    ) : Nil
      path_count = columns_by_index.size.to_u64
      slots = checked_multiply(row_count.to_u64, path_count, false, "path value checks")
      budget.preflight_children(slots)
      # Charge the cross-representation cell walk before decoding any path
      # arrays. Each path decoder then charges its own recursive Data parse.
      slots.times { budget.charge_node }
      binding_bytes = column_bindings_workspace_bytes(path_count)

      dictionary_index = 0
      bucket_chunks.each do |bucket|
        bucket.path_count.times do |path_index|
          path = bucket.path_at(path_index)
          column = columns_by_index[dictionary_index]
          output.with_path_comparison(row_count, binding_bytes) do |comparison_rows|
            comparison = decode_path_for_column_verification(
              path,
              row_count,
              budget,
              profile,
              nested_context,
              comparison_rows,
            )
            begin
              row_index = 0
              column.each_cell_representation_in_range(row_offset, row_count) do |copy_row, copy_cell|
                while row_index < row_count && row_offset + row_index < copy_row
                  ensure_absent_path_value!(comparison.row_at(row_index))
                  row_index += 1
                end
                unless row_index < row_count && row_offset + row_index == copy_row
                  raise CorruptPartError.new("Object shared Copy column contains duplicate or out-of-range rows")
                end
                dynamic_value = comparison.row_at(row_index)
                unless copy_value_matches_dynamic?(copy_cell, dynamic_value, budget)
                  raise CorruptPartError.new("Object shared Copy value disagrees with its per-path Dynamic row")
                end
                row_index += 1
              end
              while row_index < row_count
                ensure_absent_path_value!(comparison.row_at(row_index))
                row_index += 1
              end
            ensure
              comparison.release!
            end
          end
          dictionary_index += 1
        end
      end
      unless dictionary_index == columns_by_index.size
        raise CorruptPartError.new("Object shared path count disagrees with its Copy column bindings")
      end
      nil
    end

    private def self.verify_selected_path_values_in_columns(
      bucket_chunks : Array(ObjectSharedPhysicalChunk),
      columns_by_index : Array(CompactJsonColumnarColumn),
      values_context : BinaryCodecContext,
      values_lane : Bytes,
      output : CompactJsonColumnarBatch,
      row_offset : Int32,
      row_count : Int32,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
    ) : Nil
      path_count = columns_by_index.size.to_u64
      unless output.selected_copy_reference_path_count.to_u64 == path_count
        raise CorruptPartError.new("Object shared Copy reference ledger disagrees with its chunk dictionary")
      end
      slots = checked_multiply(row_count.to_u64, path_count, false, "path value checks")
      budget.preflight_children(slots)
      slots.times { budget.charge_node }

      binding_bytes = column_bindings_workspace_bytes(path_count)

      dictionary_index = 0
      bucket_chunks.each do |bucket|
        bucket.path_count.times do |path_index|
          path = bucket.path_at(path_index)
          column = columns_by_index[dictionary_index]
          references = output.selected_copy_references_for_path(dictionary_index.to_i32)
          output.with_path_comparison(row_count, binding_bytes) do |comparison_rows|
            comparison = decode_path_for_column_verification(
              path,
              row_count,
              budget,
              profile,
              nested_context,
              comparison_rows,
            )
            begin
              reference_index = 0
              row_index = 0
              while row_index < row_count
                reference = references[reference_index]?
                if reference && reference.row_index < row_index
                  raise CorruptPartError.new("Object shared Copy reference rows are not in order")
                end
                if reference && reference.row_index == row_index
                  cell = ObjectSharedCopyCodec.decode_selected_reference_value(
                    values_context,
                    values_lane,
                    reference,
                    budget,
                  )
                  dynamic_value = comparison.row_at(row_index)
                  unless copy_value_matches_dynamic?(cell, dynamic_value, budget)
                    raise CorruptPartError.new("Object shared Copy value disagrees with its per-path Dynamic row")
                  end
                  output.append_column_cell!(column, row_offset + row_index, cell, binding_bytes)
                  reference_index += 1
                else
                  ensure_absent_path_value!(comparison.row_at(row_index))
                end
                row_index += 1
              end
              unless reference_index == references.size
                raise CorruptPartError.new("Object shared Copy reference has no corresponding per-path Dynamic row")
              end
            ensure
              comparison.release!
            end
          end
          dictionary_index += 1
        end
      end
      unless dictionary_index == columns_by_index.size
        raise CorruptPartError.new("Object shared path count disagrees with its Copy column bindings")
      end
      nil
    end

    private def self.copy_value_matches_dynamic?(
      copy_cell : CompactJsonColumnarCell,
      dynamic_value : ObjectSharedPathComparisonValue,
      budget : BinaryCodecBudget,
    ) : Bool
      case dynamic_value
      when BinaryValue
        !dynamic_value.is_null? && dynamic_value.child_count == 1 &&
          values_equal?(copy_cell, dynamic_value.child_at(0), budget, 1)
      when Bytes
        values_equal?(copy_cell, dynamic_value, budget, 1)
      else
        false
      end
    end

    private def self.decode_path_for_copy_verification(
      path : ObjectSharedPhysicalPath,
      row_count : Int32,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      nested_context : ObjectSharedNestedSerializationContext?,
    ) : ObjectSharedPathDecodeResult
      streams = path.streams
      budget.ensure_wire_bytes(streams.data_size.to_u64)
      budget.ensure_future_elements(streams.event_count.to_u64)
      decoded = if context = nested_context
                  ObjectSharedPathCodec.decode_with_json_children_with_budget(
                    streams.data,
                    streams.events,
                    row_count,
                    BinaryDataType.dynamic(max_types: JSON_DYNAMIC_MAX_TYPES),
                    budget,
                    context,
                    profile,
                    streams.coordinate_context,
                  )
                else
                  ObjectSharedPathCodec.decode_with_structures_with_budget(
                    streams.data,
                    streams.events,
                    row_count,
                    DYNAMIC_TYPE,
                    budget,
                    profile: profile,
                  )
                end
      unless decoded.row_count == row_count
        raise CorruptPartError.new("Object shared path Dynamic row count disagrees with Copy")
      end
      decoded
    end

    private def self.decode_path_for_column_verification(
      path : ObjectSharedPhysicalPath,
      row_count : Int32,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      nested_context : ObjectSharedNestedSerializationContext?,
      comparison_rows : Array(ObjectSharedPathComparisonValue),
    ) : ObjectSharedPathComparisonResult
      streams = path.streams
      budget.ensure_wire_bytes(streams.data_size.to_u64)
      budget.ensure_future_elements(streams.event_count.to_u64)
      decoded = if context = nested_context
                  ObjectSharedPathCodec.decode_for_copy_verification_with_json_children_with_budget(
                    streams.data_view,
                    streams.events,
                    row_count,
                    BinaryDataType.dynamic(max_types: JSON_DYNAMIC_MAX_TYPES),
                    budget,
                    context,
                    profile,
                    streams.coordinate_context,
                    comparison_rows,
                  )
                else
                  ObjectSharedPathCodec.decode_for_copy_verification_with_structures_with_budget(
                    streams.data_view,
                    streams.events,
                    row_count,
                    DYNAMIC_TYPE,
                    budget,
                    profile: profile,
                    comparison_rows: comparison_rows,
                  )
                end
      unless decoded.row_count == row_count
        raise CorruptPartError.new("Object shared path Dynamic row count disagrees with Copy")
      end
      decoded
    end

    private def self.column_bindings_workspace_bytes(path_count : UInt64) : UInt64
      references = checked_multiply(
        path_count,
        sizeof(Pointer(CompactJsonColumnarColumn)).to_u64,
        false,
        "column binding workspace",
      )
      checked_workspace_add(
        instance_sizeof(Array(CompactJsonColumnarColumn)).to_u64,
        references,
        "column binding workspace",
      )
    end

    private def self.checked_workspace_add(left : UInt64, right : UInt64, description : String) : UInt64
      if right > UInt64::MAX - left
        raise CorruptPartError.new("Object shared #{description} overflows UInt64")
      end
      left + right
    end

    private def self.ensure_absent_path_value!(value : BinaryValue) : Nil
      unless value.is_null? && value.child_count == 0
        raise CorruptPartError.new("absent Object shared path has a non-NULL Dynamic row")
      end
    end

    private def self.ensure_absent_path_value!(value : ObjectSharedPathComparisonValue) : Nil
      case value
      when BinaryValue
        ensure_absent_path_value!(value)
      when Bytes
        raise CorruptPartError.new("absent Object shared path has a non-NULL Dynamic row")
      end
    end

    private def self.values_equal?(
      left : CompactJsonColumnarCell,
      right : BinaryValue,
      budget : BinaryCodecBudget,
      depth : Int32,
    ) : Bool
      unless bytes = left.borrowed_string_bytes?
        return values_equal?(left.materialize, right, budget, depth)
      end

      budget.visit_node(depth)
      left_type = left.type
      return false unless left_type == right.type
      return false unless left.is_null? == right.is_null?
      return true if left.is_null?
      return false unless left_type.tag == BinaryDataType::TAG_STRING
      return false unless bytes.size == right.byte_size
      budget.charge_elements(bytes.size.to_u64)
      right.string_payload_equals?(bytes)
    end

    private def self.values_equal?(
      left : CompactJsonColumnarCell,
      right : Bytes,
      budget : BinaryCodecBudget,
      depth : Int32,
    ) : Bool
      budget.visit_node(depth)
      return false unless left.type == CompactJsonColumnarCell::STRING_TYPE
      return false if left.is_null?
      left_size = if bytes = left.borrowed_string_bytes?
                    bytes.size
                  elsif value = left.owned_value?
                    value.byte_size
                  else
                    return false
                  end
      return false unless right.size == left_size
      budget.charge_elements(right.size.to_u64)
      if bytes = left.borrowed_string_bytes?
        bytes == right
      elsif value = left.owned_value?
        value.string_payload_equals?(right)
      else
        false
      end
    end

    private def self.values_equal?(
      left : BinaryValue,
      right : BinaryValue,
      budget : BinaryCodecBudget,
      depth : Int32,
    ) : Bool
      budget.visit_node(depth)
      return false unless left.type == right.type
      return false unless left.is_null? == right.is_null?
      return true if left.is_null?

      if left.type.tag == BinaryDataType::TAG_VARIANT
        return false unless left.variant_index? == right.variant_index?
      end
      if left.type.tag == BinaryDataType::TAG_JSON
        return json_rows_equal?(left.json_row, right.json_row, budget, depth + 1)
      end
      if composite_value?(left.type)
        child_count = left.child_count
        return false unless child_count == right.child_count
        budget.preflight_children(child_count.to_u64)
        child_count.times do |index|
          return false unless values_equal?(left.child_at(index), right.child_at(index), budget, depth + 1)
        end
        true
      else
        return false unless left.byte_size == right.byte_size
        budget.charge_elements(left.byte_size.to_u64)
        left.byte_size.times do |index|
          return false unless left.byte_at(index) == right.byte_at(index)
        end
        true
      end
    end

    private def self.json_rows_equal?(
      left : BinaryJsonRow,
      right : BinaryJsonRow,
      budget : BinaryCodecBudget,
      depth : Int32,
    ) : Bool
      path_count = left.path_count
      return false unless path_count == right.path_count
      budget.preflight_children(path_count.to_u64)
      path_count.times do |path_index|
        left_size = left.path_byte_size(path_index)
        right_size = right.path_byte_size(path_index)
        common_size = Math.min(left_size, right_size)
        budget.charge_elements(common_size.to_u64)
        common_size.times do |byte_index|
          return false unless left.path_byte_at(path_index, byte_index) ==
                                right.path_byte_at(path_index, byte_index)
        end
        return false unless left_size == right_size
        return false unless values_equal?(
                              left.value_at(path_index), right.value_at(path_index), budget, depth
                            )
      end
      true
    end

    private def self.composite_value?(type : BinaryDataType) : Bool
      case type.tag
      when BinaryDataType::TAG_ARRAY,
           BinaryDataType::TAG_UNNAMED_TUPLE,
           BinaryDataType::TAG_NAMED_TUPLE,
           BinaryDataType::TAG_MAP,
           BinaryDataType::TAG_NESTED,
           BinaryDataType::TAG_NULLABLE,
           BinaryDataType::TAG_LOW_CARDINALITY,
           BinaryDataType::TAG_VARIANT,
           BinaryDataType::TAG_DYNAMIC,
           BinaryDataType::TAG_SIMPLE_AGGREGATE
        true
      else
        false
      end
    end

    private def self.compare_entry_path(
      entry : ObjectSharedMapEntry,
      path : String,
      budget : BinaryCodecBudget,
    ) : Int32
      common_size = Math.min(entry.path_byte_size, path.bytesize)
      budget.charge_elements(common_size.to_u64)
      common_size.times do |index|
        left = entry.path_byte_at(index)
        right = path.to_slice[index]
        return -1 if left < right
        return 1 if left > right
      end
      entry.path_byte_size <=> path.bytesize
    end

    private def self.compare_entry_path(
      entry : ObjectSharedMapEntry,
      path : ObjectSharedPhysicalPath,
      budget : BinaryCodecBudget,
    ) : Int32
      path_size = path.name_byte_size
      common_size = Math.min(entry.path_byte_size, path_size)
      budget.charge_elements(common_size.to_u64)
      common_size.times do |index|
        left = entry.path_byte_at(index)
        right = path.name_byte_at(index)
        return -1 if left < right
        return 1 if left > right
      end
      entry.path_byte_size <=> path_size
    end

    private def self.sort_depth(count : UInt64) : UInt64
      depth = 1_u64
      value = count
      while value > 1_u64
        value = value // 2_u64 + value % 2_u64
        depth += 1_u64
      end
      depth
    end

    private def self.checked_multiply(
      left : UInt64,
      right : UInt64,
      writing : Bool,
      description : String,
    ) : UInt64
      if right != 0_u64 && left > UInt64::MAX // right
        if writing
          raise UnsupportedFormatError.new("Object shared #{description} overflows UInt64")
        else
          raise CorruptPartError.new("Object shared #{description} overflows UInt64")
        end
      end
      left * right
    end
  end
end

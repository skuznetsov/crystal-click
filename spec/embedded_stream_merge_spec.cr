require "./spec_helper"

# Exercise the publication check with a separately written, internally
# consistent part. A bad checksum alone would not exercise row comparison.
class CrystalClick::EmbeddedMergeTreeTable
  def verify_stream_for_spec(stage : String) : Nil
    with_part_paths { |paths| verify_stream(stage, paths) }
  end
end

# Change the last source after the closed stage has been read back, before the
# final catalog snapshot. This avoids relying on thread scheduling or sleeps.
private class CatalogMutationTable < CrystalClick::EmbeddedMergeTreeTable
  getter injected = false
  getter replacement : String?

  def initialize(root : String, @mutation : Symbol)
    super(root, "pk", "v")
  end

  private def verify_stream(stage, paths, schema : CrystalClick::WideMergeCursor::Schema) : Nil
    super(stage, paths, schema)
    if @mutation == :stage
      File.rename(stage, File.join(File.dirname(File.dirname(File.dirname(stage))), "checked-stage"))
      Dir.mkdir(stage)
      File.write(File.join(stage, "unrelated"), "keep")
      @replacement = stage
      return
    end
    path = File.join(paths.last, "count.txt")
    raise "unexpected fourth source count" unless File.read(path) == "2"
    case @mutation
    when :rewrite
      File.write(path, "3")
    when :symlink
      target = File.join(File.dirname(File.dirname(File.dirname(paths.last))), "original-count")
      File.rename(path, target)
      File.symlink(target, path)
    else
      raise "unknown mutation"
    end
    @injected = true
  end
end

# Build a checksummed, internally unordered mark for both sides of the
# verifier. Only the index endpoints remain sorted.
class CrystalClick::WideMergeSink
  def append_unordered_for_spec(key : UInt64) : Nil
    @last_key = nil
    append(key, Bytes.empty)
  end
end

private def with_merge_table(&)
  parent = File.tempname("embedded-stream-merge")
  Dir.mkdir(parent)
  begin
    root = File.join(parent, "table")
    yield CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v"), root
  ensure
    FileUtils.rm_rf(parent)
  end
end

private def merge_rows(table)
  rows = [] of Tuple(UInt64, String)
  table.scan_typed(["pk", "v"], batch_rows: 2) do |batch|
    values = batch.strings_for("v")
    batch.values_for("pk", UInt64).each_with_index { |key, i| rows << {key, values[i]} }
  end
  rows
end

# Mostly interleaved runs, with ties within a cycle, across two cycles, and
# after a source-order permutation. Each input remains individually sorted.
private def four_cycle_inputs
  Array.new(4) do |source|
    rows = [] of Tuple(UInt64, String)
    (83 - source * 2).times do |cycle|
      offsets = case cycle % 8
                when 1 then [0, 0, 8, 8]
                when 2 then [0, 4, 8, 32]
                when 4 then [8, 0, 12, 4]
                when 5 then [0, 4, 4, 12]
                else        [0, 4, 8, 12]
                end
      key = (cycle * 32 + offsets[source]).to_u64
      value = cycle % 19 == 0 ? "" : "#{source}\0é:#{cycle}"
      rows << {key, value}
      rows << {key, "duplicate\0#{source}"} if cycle == 5 && source == 1
    end
    rows
  end
end

private def four_cycle_oracle(inputs)
  rows = [] of Tuple(UInt64, Int32, Int32, String)
  inputs.each_with_index do |input, source|
    input.each_with_index { |(key, value), row| rows << {key, source, row, value} }
  end
  rows.sort!.map { |key, _, _, value| {key, value} }
end

# Generate each payload independently so the large test does not retain a
# second copy of the String column. The header and final byte identify the row.
private def cap_payload_for_spec(source : Int32, row : Int32) : Bytes
  return Bytes.empty if (source + row) % 7 == 0
  size = 49_152 + ((row * 13 + source * 5) % 9) * 2_048
  bytes = Bytes.new(size, ((source * 53 + row * 17) % 251).to_u8)
  IO::ByteFormat::LittleEndian.encode((source.to_u64 << 32) | row.to_u64, bytes[0, 8])
  bytes[-1] = ((source * 19 + row * 3) % 256).to_u8
  bytes
end

describe CrystalClick::EmbeddedMergeTreeTable do
  it "revalidates the fourth source metadata after stage readback and before publication" do
    {:rewrite, :symlink}.each do |mutation|
      with_merge_table do |table, root|
        names = Array.new(4) do |i|
          table.insert(Slice[i.to_u64, (i + 4).to_u64], Slice["a#{i}", "b#{i}"])
        end
        original_rows = merge_rows(table)
        instrumented = CatalogMutationTable.new(root, mutation)
        expect_raises(CrystalClick::CorruptPartError) { instrumented.merge_parts(names, rows_per_mark: 2) }
        instrumented.injected.should be_true
        Dir.children(File.join(root, "parts")).sort.should eq(names)
        Dir.children(File.join(root, "committed")).sort.should eq(names)

        # Restore the input so visibility can be checked through the public API.
        path = File.join(root, "parts", names.last, "count.txt")
        if mutation == :symlink
          File.symlink?(path).should be_true
          File.delete(path)
          File.rename(File.join(File.dirname(root), "original-count"), path)
        else
          File.read(path).should eq("3")
          File.write(path, "2")
        end
        table.part_paths.map { |part| File.basename(part) }.should eq(names)
        merge_rows(table).should eq(original_rows)
      end
    end
  end

  it "neither publishes nor removes a different directory substituted after stage readback" do
    with_merge_table do |table, root|
      names = Array.new(4) { |i| table.insert(Slice[i.to_u64], Slice["row#{i}"]) }
      original = merge_rows(table)
      instrumented = CatalogMutationTable.new(root, :stage)
      expect_raises(CrystalClick::CorruptPartError, /stage/) { instrumented.merge_parts(names) }
      replacement = instrumented.replacement.not_nil!
      Dir.children(replacement).should eq(["unrelated"])
      File.read(File.join(replacement, "unrelated")).should eq("keep")
      Dir.children(File.join(root, "committed")).sort.should eq(names)
      merge_rows(table).should eq(original)
    end
  end

  it "refuses a plain column name that aliases another hashed stream before publication" do
    parent = File.tempname("embedded-stream-alias")
    Dir.mkdir(parent)
    begin
      key = "pk"
      # The generic Wide reader resolves both literal and hashed names.
      value = CrystalClick::StreamName.hash(key)
      value.should match(/\A[a-f]/)
      root = File.join(parent, "table")
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, key, value)
      names = ["all_1_1_0", "all_2_2_0"]
      names.each do |name|
        path = File.join(root, "parts", name)
        Dir.mkdir(path)
        CrystalClick::WideMergeSink.open(path, key, value, 1) { |sink| sink.append(1_u64, "x".to_slice) }
        Dir.mkdir(File.join(root, "committed", name))
      end
      expect_raises(CrystalClick::CorruptPartError, /ambiguous/) { table.merge_parts(names) }
      Dir.children(File.join(root, "parts")).sort.should eq(names)
      Dir.children(File.join(root, "committed")).sort.should eq(names)
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects malformed selected and unrelated active parts without changing visibility" do
    with_merge_table do |table, root|
      names = Array.new(3) { |i| table.insert(Slice[i.to_u64], Slice["value"]) }
      selected = names.first(2)
      {names.first, names.last}.each do |name|
        part = File.join(root, "parts", name)
        {"checksums.txt", "primary.idx", "columns.txt", CrystalClick::StreamName.hash("v") + ".mrk2"}.each do |entry|
          path = File.join(part, entry)
          original = File.join(File.dirname(root), "original")
          File.rename(path, original)
          File.symlink(original, path)
          begin
            expect_raises(CrystalClick::CorruptPartError) { table.merge_parts(selected) }
            Dir.children(File.join(root, "parts")).sort.should eq(names)
            Dir.children(File.join(root, "committed")).sort.should eq(names)
          ensure
            File.delete(path)
            File.rename(original, path)
          end
        end
      end
      table.merge_parts(selected).should eq("all_1_2_1")
      merge_rows(table).map(&.[0]).should eq([0_u64, 1_u64, 2_u64])
    end
  end

  it "rejects a valid staged part with reordered ties, a missing row or a trailing row" do
    with_merge_table do |table, root|
      table.insert(Slice[2_u64], Slice["a\0"])
      table.insert(Slice[2_u64], Slice["b\0"])
      matching = ["a\0", "b\0"]
      [matching, matching.reverse, matching.first(1), matching + ["c"]].each_with_index do |values, i|
        stage = "#{root}-staged-#{i}"
        Dir.mkdir(stage)
        CrystalClick::WideMergeSink.open(stage, "pk", "v", 1) do |sink|
          values.each { |value| sink.append(2_u64, value.to_slice) }
        end
        if values == matching
          table.verify_stream_for_spec(stage)
        else
          expect_raises(CrystalClick::CorruptPartError, /staged merge/) do
            table.verify_stream_for_spec(stage)
          end
        end
      end
      merge_rows(table).should eq([{2_u64, "a\0"}, {2_u64, "b\0"}])
    end
  end

  it "compares staged row boundaries, late bytes and keys across different granules" do
    with_merge_table do |table, root|
      table.insert(Slice[1_u64, 4_u64, 4_u64, 9_u64, 15_u64],
        Slice["a\0", "bc", "def", "g", "tail\0z"], rows_per_mark: 2)
      table.insert(Slice[2_u64, 4_u64, 8_u64, 12_u64, 20_u64],
        Slice["h", "ij", "", "kl", "last\0x"], rows_per_mark: 3)
      expected = [
        {1_u64, "a\0"}, {2_u64, "h"}, {4_u64, "bc"}, {4_u64, "def"}, {4_u64, "ij"},
        {8_u64, ""}, {9_u64, "g"}, {12_u64, "kl"}, {15_u64, "tail\0z"}, {20_u64, "last\0x"},
      ]
      original = merge_rows(table)

      shifted = expected.dup
      shifted[-2] = {15_u64, "tail\0"}
      shifted[-1] = {20_u64, "zlast\0x"}
      shifted.map(&.[1]).join.should eq(expected.map(&.[1]).join)
      shifted.map { |row| row[1].bytesize }.should_not eq(expected.map { |row| row[1].bytesize })
      changed_byte = expected.dup
      changed_byte[-1] = {20_u64, "last\0y"}
      changed_key = expected.dup
      changed_key[-1] = {21_u64, "last\0x"}

      # Each stage is closed and independently read to EOF, including its
      # checksums. The incorrect stages remain valid, sorted Wide parts.
      cases = [{expected, true}, {expected, true}, {shifted, false},
               {changed_byte, false}, {changed_key, false}]
      cases.each_with_index do |(rows, matches), i|
        stage = "#{root}-compare-#{i}"
        Dir.mkdir(stage)
        rows_per_mark = i == 0 ? 1 : 4
        CrystalClick::WideMergeSink.open(stage, "pk", "v", rows_per_mark) do |sink|
          rows.each { |key, value| sink.append(key, value.to_slice) }
        end
        cursor = CrystalClick::WideMergeCursor.new(stage, "pk", "v")
        read_rows = [] of Tuple(UInt64, String)
        begin
          until cursor.done?
            read_rows << {cursor.key, String.new(cursor.value)}
            cursor.advance
          end
        ensure
          cursor.close
        end
        read_rows.should eq(rows)
        if matches
          table.verify_stream_for_spec(stage)
        else
          expect_raises(CrystalClick::CorruptPartError, /staged merge/) do
            table.verify_stream_for_spec(stage)
          end
        end
      end
      merge_rows(table).should eq(original)
    end
  end

  it "checks each lane of a winning granule at a nonzero staged offset" do
    with_merge_table do |table, root|
      table.insert(Slice[1_u64, 2_u64, 3_u64], Slice["a", "", "bb"], rows_per_mark: 3)
      table.insert(Slice[3_u64, 5_u64, UInt64::MAX], Slice["cd", "ef", ""], rows_per_mark: 3)
      # The tie at 3 belongs to the first part. The second part occupies
      # the last three rows of the same staged mark.
      expected = [{1_u64, "a"}, {2_u64, ""}, {3_u64, "bb"},
                  {3_u64, "cd"}, {5_u64, "ef"}, {UInt64::MAX, ""}]
      shifted = expected.dup
      shifted[3] = {3_u64, "c"}
      shifted[4] = {5_u64, "def"}
      changed = expected.dup
      changed[4] = {5_u64, "eg"}
      rekeyed = expected.dup
      rekeyed[4] = {6_u64, "ef"}
      missing = expected.first(5)
      trailing = expected + [{UInt64::MAX, ""}]
      [expected, shifted, changed, rekeyed, missing, trailing].each_with_index do |rows, i|
        stage = "#{root}-window-#{i}"
        Dir.mkdir(stage)
        CrystalClick::WideMergeSink.open(stage, "pk", "v", 6) do |sink|
          rows.each { |key, value| sink.append(key, value.to_slice) }
        end
        if i == 0
          table.verify_stream_for_spec(stage)
        else
          expect_raises(CrystalClick::CorruptPartError, /staged merge/) do
            table.verify_stream_for_spec(stage)
          end
        end
      end
    end
  end

  it "splits a later mark when its endpoint ties an earlier source" do
    with_merge_table do |table, root|
      table.insert(Slice[2_u64, 4_u64], Slice["a", "d"], rows_per_mark: 2)
      table.insert(Slice[1_u64, 2_u64], Slice["b", "c"], rows_per_mark: 2)
      # Even though the later part starts lower, its last row loses
      # the tie. A whole-mark comparison would reverse these two rows.
      ["bacd", "bcad"].each_with_index do |values, i|
        stage = "#{root}-tie-#{i}"
        Dir.mkdir(stage)
        CrystalClick::WideMergeSink.open(stage, "pk", "v", 4) do |sink|
          [1_u64, 2_u64, 2_u64, 4_u64].each_with_index do |key, row|
            sink.append(key, values.to_slice[row, 1])
          end
        end
        if i == 0
          table.verify_stream_for_spec(stage)
        else
          expect_raises(CrystalClick::CorruptPartError, /staged merge differs/) { table.verify_stream_for_spec(stage) }
        end
      end
    end
    # Copy two whole marks into one output mark. The next candidate
    # starts earlier but loses its endpoint tie to the first source.
    # Check the published order independently of the replay traversal.
    with_merge_table do |table, root|
      names = [
        table.insert(Slice[4_u64, 8_u64], Slice["first", ""], rows_per_mark: 2),
        table.insert(Slice[0_u64, 1_u64, 7_u64], Slice["", "a", "e"], rows_per_mark: 1),
        table.insert(Slice[3_u64, 4_u64], Slice["b", "later"], rows_per_mark: 2),
        table.insert(Slice[5_u64, 9_u64], Slice["c", "d"], rows_per_mark: 2),
      ]
      table.merge_parts(names, rows_per_mark: 6)
      merge_rows(CrystalClick::EmbeddedMergeTreeTable.open(root)).should eq([
        {0_u64, ""}, {1_u64, "a"}, {3_u64, "b"}, {4_u64, "first"},
        {4_u64, "later"}, {5_u64, "c"}, {7_u64, "e"}, {8_u64, ""}, {9_u64, "d"},
      ])
    end
  end

  it "rejects identical checksummed granules with an internal key inversion" do
    with_merge_table do |table, root|
      name = "all_1_1_0"
      part = File.join(root, "parts", name)
      stage = "#{root}-inverted"
      [part, stage].each do |path|
        Dir.mkdir(path)
        CrystalClick::WideMergeSink.open(path, "pk", "v", 4) do |sink|
          [1_u64, 3_u64, 2_u64, 4_u64].each { |key| sink.append_unordered_for_spec(key) }
        end
      end
      Dir.mkdir(File.join(root, "committed", name))
      expect_raises(CrystalClick::CorruptPartError, /keys decrease/) { table.verify_stream_for_spec(stage) }
    end
  end

  it "stably merges several adjacent runs including equal keys and binary or empty String marks" do
    with_merge_table do |table, root|
      names = [] of String
      expected = [] of Tuple(UInt64, String)
      5.times do |p|
        keys = Slice[0_u64, p.to_u64, 5_u64, 5_u64, UInt64::MAX]
        vals = Slice["", "#{p}\0", "a#{p}", "b#{p}", "é"]
        keys.each_with_index { |k, i| expected << {k, vals[i]} }
        names << table.insert(keys, vals, rows_per_mark: p + 1)
      end
      # The open borrow pins the old sources even after publication.
      table.with_part_paths do |pinned|
        table.merge_parts(names, rows_per_mark: 3).should eq("all_1_5_1")
        pinned.map { |path| File.basename(path) }.should eq(names)
        pinned.all? { |path| Dir.exists?(path) }.should be_true
        table.part_paths.map { |path| File.basename(path) }.should eq(["all_1_5_1"])
      end
      expected = expected.each_with_index.to_a.sort_by { |row, i| {row[0], i} }.map(&.[0])
      merge_rows(CrystalClick::EmbeddedMergeTreeTable.open(root)).should eq(expected)
      table.reclaim_obsolete!
      Dir.children(File.join(root, "parts")).should eq(["all_1_5_1"])
    end
  end

  it "rejects ambiguous, unsupported and stale inputs before visibility" do
    with_merge_table do |table, root|
      parts = Array.new(4) { |i| table.insert(Slice[i.to_u64], Slice["x"]) }
      [parts.reverse, [parts[0], parts[2]], [parts[0], parts[0]], [parts[0]], ["../outside", parts[0]]].each do |names|
        expect_raises(ArgumentError) { table.merge_parts(names) }
      end
      expect_raises(ArgumentError) { table.merge_parts(parts, rows_per_mark: 0) }
      Dir.children(File.join(root, "parts")).sort.should eq(parts)
      middle = table.merge_parts(parts[1, 2])
      expect_raises(ArgumentError) { table.merge_parts(parts) }
      table.merge_parts([parts[0], middle, parts[3]]).should eq("all_1_4_2")
      merge_rows(table).map(&.[0]).should eq([0_u64, 1_u64, 2_u64, 3_u64])
    end
  end

  it "leaves the original active set and no stage after late data corruption" do
    with_merge_table do |table, root|
      names = Array.new(3) { |i| table.insert(Slice[0_u64, 3_u64, 4_u64], Slice["v", "x", "q#{i}"], rows_per_mark: 1) }
      path = File.join(root, "parts", names.last, CrystalClick::StreamName.hash("v") + ".bin")
      bytes = File.read(path).to_slice.dup
      bytes[-1] ^= 1_u8
      File.write(path, bytes)
      expect_raises(CrystalClick::CorruptPartError) { table.merge_parts(names, rows_per_mark: 1) }
      Dir.children(File.join(root, "parts")).sort.should eq(names)
      Dir.children(File.join(root, "committed")).sort.should eq(names)
    end
  end

  it "crosses the compatibility pair row cap and reopens a second-generation merge" do
    with_merge_table do |table, root|
      names = Array.new(3) do |p|
        table.insert_stream(rows_per_mark: 2048) do |sink|
          40_001.times { |i| sink.append((i * 3 + p).to_u64, "abc".to_slice) }
        end
      end
      name = table.merge_parts(names)
      another = table.insert(Slice[200_000_u64], Slice["last"])
      table.merge_parts([name, another]).should eq("all_1_4_2")
      count = 0
      CrystalClick::EmbeddedMergeTreeTable.open(root).scan_typed(["pk"]) do |batch|
        batch.values_for("pk", UInt64).each do |key|
          key.should eq(count < 120_003 ? count.to_u64 : 200_000_u64)
          count += 1
        end
      end
      count.should eq(120_004)
    end
  end

  it "admits 16 ordered sources and cleans up failed stream inserts" do
    with_merge_table do |table, root|
      expect_raises(ArgumentError) { table.insert_stream { |_| nil } }
      expect_raises(ArgumentError) do
        table.insert_stream(rows_per_mark: 1) do |sink|
          sink.append(7_u64, Bytes.empty)
          sink.append(6_u64, Bytes.empty)
        end
      end
      table.orphan_part_names.should be_empty
      table.part_paths.should be_empty
      names = Array.new(16) { |i| table.insert(Slice[5_u64], Slice[i.to_s]) }
      expect_raises(ArgumentError) { table.merge_parts(names + [names.last]) }
      table.merge_parts(names).should eq("all_1_16_1")
      merge_rows(table).map(&.[1]).should eq(Array.new(16, &.to_s))
      json = CrystalClick::EmbeddedMergeTreeTable.create_json(root + "-json", "pk", "v", [{"field", "String"}])
      expect_raises(CrystalClick::UnsupportedFormatError) { json.merge_parts(names) }
      expect_raises(CrystalClick::UnsupportedFormatError) { json.insert_stream { |_| nil } }
    end
  end

  it "publishes only one generation when two mergers select overlapping inputs" do
    with_merge_table do |table, root|
      names = Array.new(4) do |p|
        table.insert_stream(rows_per_mark: 256) do |sink|
          4096.times { |i| sink.append((i * 4 + p).to_u64, "p#{p}".to_slice) }
        end
      end
      gate = Atomic(Int32).new(0)
      results = Array(String?).new(2, nil)
      threads = Array.new(2) do |i|
        Fiber::ExecutionContext::Isolated.new("merger-#{i}") do
          gate.add(1)
          until gate.get == 2
            sleep 100.microseconds
          end
          begin
            results[i] = table.merge_parts(names[i, 3])
          rescue ex : ArgumentError
            results[i] = ex.message
          end
        end
      end
      threads.each(&.wait)
      results.count { |r| r == "merge inputs must be adjacent active parts in block order" }.should eq(1)
      results.count { |r| r == "all_1_3_1" || r == "all_2_4_1" }.should eq(1)
      table.orphan_part_names.should be_empty
      table.part_paths.size.should eq(2)
      rows = merge_rows(CrystalClick::EmbeddedMergeTreeTable.open(root))
      rows.sort!.should eq(Array.new(16384) { |i| {i.to_u64, "p#{i % 4}"} })
    end
  end
end

describe CrystalClick::EmbeddedMergeTreeTable do
  it "matches an independent stable sort through heap repairs, ties and uneven exhaustion" do
    random = Random.new(239)
    {2, 3, 4, 7, 12, 16}.each do |fan_in|
      with_merge_table do |table, root|
        oracle = [] of Tuple(UInt64, Int32, Int32, String)
        names = Array.new(fan_in) do |source|
          keys = Array.new(random.rand(1..77)) { random.rand(0..20).to_u64 }.sort!
          keys << UInt64::MAX if source.even?
          table.insert_stream(rows_per_mark: random.rand(1..13)) do |sink|
            keys.each_with_index do |key, row|
              payload = "#{source}\0#{row}"
              oracle << {key, source, row, payload}
              sink.append(key, payload.to_slice)
            end
          end
        end
        table.merge_parts(names, rows_per_mark: 11)
        actual = merge_rows(CrystalClick::EmbeddedMergeTreeTable.open(root))
        actual.should eq(oracle.sort!.map { |k, _, _, v| {k, v} })
      end
    end
  end
end

describe CrystalClick::EmbeddedMergeTreeTable do
  it "merges interleaved variable Strings across the 16 MiB mark cap" do
    with_merge_table do |table, root|
      counts = [120, 121, 122, 123]
      names = Array.new(4) do |source|
        table.insert_stream(rows_per_mark: [37, 53, 67, 83][source]) do |sink|
          counts[source].times do |row|
            sink.append((row * 2 + source // 2).to_u64, cap_payload_for_spec(source, row))
          end
        end
      end
      name = table.merge_parts(names, rows_per_mark: 512)
      cursor = CrystalClick::WideMergeCursor.new(File.join(root, "parts", name), "pk", "v")
      begin
        first_mark_rows = cursor.mark_rows
        first_mark_rows.should be < 512
        first_mark_rows.should be < counts.sum
        first_mark_bytes = 0
        byte_split_seen = false
        count = 0
        123.times do |row|
          4.times do |source|
            next if row >= counts[source]
            cursor.done?.should be_false
            cursor.key.should eq((row * 2 + source // 2).to_u64)
            expected = cap_payload_for_spec(source, row)
            (cursor.value == expected).should be_true
            if cursor.mark_index == 0
              first_mark_bytes += cursor.value.size
            elsif cursor.mark_index == 1 && cursor.mark_row_offset == 0
              # This mark ended because the next value would exceed the
              # byte cap, even though the requested row count was not met.
              (first_mark_bytes + cursor.value.size).should be > CrystalClick::WideMergeSink::MAX_STRING_GRANULE_BYTES
              byte_split_seen = true
            end
            cursor.advance
            count += 1
          end
        end
        count.should eq(counts.sum)
        cursor.done?.should be_true
        byte_split_seen.should be_true
        first_mark_bytes.should be <= CrystalClick::WideMergeSink::MAX_STRING_GRANULE_BYTES
      ensure
        cursor.close
      end
    end
  end

  it "rejects a checksummed value-only change in the final four-way staged granule" do
    with_merge_table do |table, root|
      expected = [] of Tuple(UInt64, String)
      4.times do |source|
        table.insert_stream(rows_per_mark: [127, 193, 257, 509][source]) do |sink|
          2051.times do |row|
            value = row % 11 == 0 ? "" : "#{source}\0#{row}:é!"
            sink.append((row * 2 + source // 2).to_u64, value.to_slice)
          end
        end
      end
      2051.times do |row|
        4.times do |source|
          value = row % 11 == 0 ? "" : "#{source}\0#{row}:é!"
          expected << {(row * 2 + source // 2).to_u64, value}
        end
      end
      expected.last[1].ends_with?("!").should be_true
      # The penultimate group still has all four sources live. The final
      # row also exercises the general merge after the other sources end.
      {nil, expected.size - 5, expected.size - 1}.each do |mutated_index|
        stage = "#{root}-late-#{mutated_index || "valid"}"
        Dir.mkdir(stage)
        CrystalClick::WideMergeSink.open(stage, "pk", "v", 61) do |sink|
          expected.each_with_index do |(key, value), index|
            if index == mutated_index
              bytes = value.to_slice.dup
              bytes[-1] = '?'.ord.to_u8
              sink.append(key, bytes)
            else
              sink.append(key, value.to_slice)
            end
          end
        end
        # Reading to EOF validates the stage's own checksums before comparing
        # it against the independently read sources.
        cursor = CrystalClick::WideMergeCursor.new(stage, "pk", "v")
        begin
          count = 0
          until cursor.done?
            cursor.advance
            count += 1
          end
          count.should eq(expected.size)
        ensure
          cursor.close
        end
        if mutated_index
          expect_raises(CrystalClick::CorruptPartError, /staged merge differs/) { table.verify_stream_for_spec(stage) }
        else
          table.verify_stream_for_spec(stage)
        end
      end
    end
  end

  it "keeps the original tie order when each of four sources exhausts first" do
    4.times do |short|
      with_merge_table do |table, root|
        oracle = [] of Tuple(UInt64, Int32, Int32, String)
        names = Array.new(4) do |source|
          keys = Array.new(8) { |i| (i * 4 + source).to_u64 }
          keys.concat([32_u64, 32_u64])
          keys.concat([32_u64, UInt64::MAX, UInt64::MAX]) unless source == short
          table.insert_stream(rows_per_mark: source + 1) do |sink|
            keys.each_with_index do |key, row|
              payload = row == 1 ? "" : "#{source}\0#{row}"
              oracle << {key, source, row, payload}
              sink.append(key, payload.to_slice)
            end
          end
        end
        table.merge_parts(names, rows_per_mark: 3)
        merge_rows(CrystalClick::EmbeddedMergeTreeTable.open(root)).should eq(
          oracle.sort!.map { |k, _, _, v| {k, v} })
      end
    end
  end

  it "preserves source order through four-way cycles, interruptions and split marks" do
    inputs = four_cycle_inputs
    expected = four_cycle_oracle(inputs)
    {5, 17, 256}.each do |output_mark|
      with_merge_table do |table, root|
        names = inputs.map_with_index do |rows, source|
          table.insert_stream(rows_per_mark: [7, 11, 13, 17][source]) do |sink|
            rows.each { |key, value| sink.append(key, value.to_slice) }
          end
        end
        table.merge_parts(names, rows_per_mark: output_mark).should eq("all_1_4_1")
        merge_rows(CrystalClick::EmbeddedMergeTreeTable.open(root)).should eq(expected)
      end
    end
  end

  it "compares four-way staged ties and String boundaries across independent mark grids" do
    inputs = four_cycle_inputs
    expected = four_cycle_oracle(inputs)
    tie = expected.index { |row| row[0] == 32_u64 }.not_nil!
    expected[tie + 1][0].should eq(32_u64)
    first, second = expected[tie][1], expected[tie + 1][1]
    first.bytesize.should eq(second.bytesize)

    swapped = expected.dup
    swapped[tie] = {32_u64, second}
    swapped[tie + 1] = {32_u64, first}
    shifted = expected.dup
    shifted[tie] = {32_u64, String.new(first.to_slice[0, first.bytesize - 1])}
    shifted[tie + 1] = {32_u64, String.new(first.to_slice[first.bytesize - 1, 1]) + second}
    shifted.map(&.[1]).join.should eq(expected.map(&.[1]).join)
    shifted.map { |row| row[1].bytesize }.should_not eq(expected.map { |row| row[1].bytesize })

    with_merge_table do |table, root|
      inputs.each_with_index do |rows, source|
        table.insert_stream(rows_per_mark: [7, 11, 13, 17][source]) do |sink|
          rows.each { |key, value| sink.append(key, value.to_slice) }
        end
      end
      # Each stage is a valid, closed Wide part. Mark boundaries land before,
      # inside and after the tie, including a stage with a single mark.
      {1, 7, 17, 31, 512}.each do |mark_rows|
        [expected, swapped, shifted].each_with_index do |rows, variant|
          stage = "#{root}-four-#{mark_rows}-#{variant}"
          Dir.mkdir(stage)
          CrystalClick::WideMergeSink.open(stage, "pk", "v", mark_rows) do |sink|
            rows.each { |key, value| sink.append(key, value.to_slice) }
          end
          if variant == 0
            table.verify_stream_for_spec(stage)
          else
            expect_raises(CrystalClick::CorruptPartError, /staged merge differs/) do
              table.verify_stream_for_spec(stage)
            end
          end
        end
      end
      merge_rows(table).size.should eq(expected.size)
    end
  end

  it "rejects an internal source inversion without publishing a four-way merge" do
    with_merge_table do |table, root|
      names = Array.new(4) { |i| "all_#{i + 1}_#{i + 1}_0" }
      keys = [[0_u64, 8_u64, 4_u64, 12_u64], [1_u64, 9_u64, 10_u64, 13_u64],
              [2_u64, 10_u64, 11_u64, 14_u64], [3_u64, 11_u64, 12_u64, 15_u64]]
      names.each_with_index do |name, source|
        part = File.join(root, "parts", name)
        Dir.mkdir(part)
        CrystalClick::WideMergeSink.open(part, "pk", "v", 4) do |sink|
          keys[source].each do |key|
            if source == 0
              sink.append_unordered_for_spec(key)
            else
              sink.append(key, "x".to_slice)
            end
          end
        end
        Dir.mkdir(File.join(root, "committed", name))
      end
      expect_raises(CrystalClick::CorruptPartError, /keys decrease/) { table.merge_parts(names) }
      Dir.children(File.join(root, "parts")).sort.should eq(names)
      Dir.children(File.join(root, "committed")).sort.should eq(names)
    end
  end
end

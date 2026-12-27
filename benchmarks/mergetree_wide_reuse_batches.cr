require "json"
require "crystal-click/storage"

# Time a complete lifetime in a warm process. Keep every output until it
# has been checked so verification never interrupts a timed batch.
private def measure_batch(part, outputs, oracle, reuse)
  # Poison the last byte before every scan, including the second arm.
  outputs.each { |output| output.to_unsafe_bytes[-1] = oracle[-1] ^ 1_u8 }
  start = Time.instant
  if reuse
    CrystalClick::WidePart.open_reusable_numeric(part, "v") do |reader|
      outputs.each { |output| reader.read_numeric_mark_range_into("v", 0, 1, output) }
    end
  else
    outputs.each do |output|
      reader = CrystalClick::WidePart.open_primitive_numeric_columns(
        part, ["v"], verify_data_checksums: true).not_nil!.first
      reader.read_numeric_mark_range_into("v", 0, 1, output)
    end
  end
  elapsed = (Time.instant - start).total_nanoseconds.to_i64
  raise "RowBinary differs" unless outputs.all? { |output| output.to_unsafe_bytes == oracle }
  elapsed
end

part, file = ARGV
oracle = File.read(file).to_slice
raise "expected 65536 UInt64 rows" unless oracle.size == 65_536 * sizeof(UInt64)
results = [1, 2, 4, 8, 16].map do |scans|
  outputs = Array.new(scans) { Slice(UInt64).new(65_536) }
  pairs = Array.new(60) do |i|
    first = measure_batch(part, outputs, oracle, i.odd?)
    second = measure_batch(part, outputs, oracle, i.even?)
    {first: i.even? ? "fresh" : "retained", fresh_ns: i.even? ? first : second, retained_ns: i.even? ? second : first}
  end
  {scans: scans, warmups: 12, pairs: pairs}
end
puts results.to_json

# Exact streaming oracle for the large ClickHouse RowBinary readback.
# It is run outside the merge timer, with no CrystalClick reader involved.
require "json"

raise "expected rows per input" unless ARGV.size == 1
rows = ARGV[0].to_u64 * 4
raise "wrong row count" if rows == 0
pool = Bytes.new(4096 * 8192)
Random.new(0x4352595354414c_u64).random_bytes(pool)
record = Bytes.new(8202)
rows.times do |key|
  STDIN.read_fully(record)
  raise "wrong primary key" unless IO::ByteFormat::LittleEndian.decode(UInt64, record) == key
  raise "wrong String length" unless record[8] == 0x80 && record[9] == 0x40
  raise "wrong String prefix" unless record[0, 8] == record[10, 8]
  slot = ((key &* 2654435761_u64) % 4096).to_i
  raise "wrong String payload" unless record[18, 8184] == pool[8192 * slot + 8, 8184]
end
raise "trailing data" if STDIN.read_byte
puts({verified: rows, format: "RowBinary"}.to_json)

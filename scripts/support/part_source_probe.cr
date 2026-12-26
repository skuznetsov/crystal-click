require "../../src/crystal-click/storage"
require "json"

# Print canonical, byte-preserving values for the independent ClickHouse
# readback check. Only the explicitly qualified fixture shapes are exposed.
raise "usage: part_source_probe nullable-string|array-uint64|mixed|compact|offline PATH" unless ARGV.size == 2
mode, path = ARGV
columns = case mode
          when "nullable-string"  then ["seq", "payload"]
          when "array-uint64"     then ["pk", "arr_u64"]
          when "compact"          then ["pk", "label", "maybe"]
          when "mixed", "offline" then ["pk", "label", "maybe", "texts"]
          else                         raise "unknown fixture shape"
          end
source = if mode == "offline"
           catalog = CrystalClick::OfflineCatalog.open(path)
           CrystalClick::OfflineSource.new(catalog.table("default", "mixed_source"), columns, 1, quiescent: true)
         else
           table = CrystalClick::TypedPartTable.open_selected_typed([path], columns)
           CrystalClick::PartSource.new(table, 1)
         end
row = 0
source.each do |batch, at|
  raise "source position mismatch" unless at.source_row_offset == row && at.part_row_offset == row
  row += 1
  key = batch[0][0].as(UInt64)
  case mode
  when "nullable-string"
    value = batch[1][0].as(String?)
    if value
      puts "#{key}\tLEN:#{value.bytesize}\tHEX:#{value.to_slice.hexstring.upcase}"
    else
      puts "#{key}\tNULL\tNULL"
    end
  when "array-uint64"
    puts "#{key}\t#{batch[1][0].as(Array(UInt64)).to_json}"
  when "mixed", "offline", "compact"
    label = batch[1][0].as(String).to_slice.hexstring.upcase
    maybe = batch[2][0].as(UInt64?).try(&.to_s) || "NULL"
    if mode == "compact"
      puts "#{key}\t#{label}\t#{maybe}"
      next
    end
    texts = batch[3][0].as(Array(String)).map { |value| "X#{value.to_slice.hexstring.upcase}" }.join(",")
    puts "#{key}\t#{label}\t#{maybe}\t#{texts}"
  end
end

# Measure retention when a small field outlives a large immutable Native input.
# Run each mode in a fresh release process. Deltas describe the GC heap at
# explicit collection points, not RSS, allocator traffic or a release deadline.
require "../src/crystal-click/formats"
require "json"

COUNT  = 64
LENGTH = 512 * 1024

@[NoInline]
def make_view(i : Int32, detached : Bool) : Bytes
  output = IO::Memory.new
  column = CrystalClick::Column.string("s", ["x" * LENGTH, "tag-#{i}"])
  CrystalClick::Native::Writer.new(output).write(CrystalClick::Batch.new([column]))
  input = output.to_s
  view = CrystalClick::Native::Reader.new(input).read.not_nil![0].string_view(1)
  raise "outside allocation" unless input.to_unsafe.address + input.bytesize - view.size == view.to_unsafe.address
  detached ? view.dup : view
end

@[NoInline]
def used : Int64
  3.times { GC.collect }
  stats = GC.stats
  (stats.heap_size - stats.free_bytes).to_i64
end

@[NoInline]
def check(detached : Bool)
  views = Array(Bytes).new(COUNT) { |i| make_view(i, detached) }
  retained = used
  views.each_with_index do |bytes, i|
    raise "changed value" unless bytes == "tag-#{i}".to_slice
  end
  retained
end

raise ArgumentError.new("expected view or dup") unless ARGV.size == 1 && {"view", "dup"}.includes?(ARGV.first)
detached = ARGV.first == "dup"
4.times { |i| make_view(i, detached) }
before = used
retained = check(detached)
after = used
puts({detached: detached, count: COUNT, length: LENGTH, before: before, retained: retained, after: after}.to_json)

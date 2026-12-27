# Single-process diagnostic for the standard Crystal GC. Run in release
# mode, then repeat with -Dcrystal_click_no_receive_cache as a control.
# Deliberate collections make this unsuitable for timing comparisons.
require "../src/crystal-click/internal/native/receive_slabs"
require "./sdk_receive_meter"

private alias Input = CrystalClick::Native::ReceiveSlabs

@[NoInline]
private def receive_views(io : IO::Memory, wide : Bool)
  io.rewind
  input = Input.new(io)
  a = input.take_bytes(16_384)[51, 20][7, 3]
  b = input.take_bytes(65_536)[65_500, 16][4, 5]
  c = wide ? input.take_bytes(524_288)[524_260, 22][11, 7] : Bytes.empty
  {a, b, c}
end

@[NoInline]
private def wave(count : Int32, mark : UInt8)
  source = IO::Memory.new(Bytes.new(16_384 + 65_536 + 524_288, mark))
  wide = count // 8
  3.times { GC.collect }
  Input.reset_meter
  # No more finalizers may supply buffers during the bounded burst. Keep
  # only interior views of every checkout, then collect before validation.
  GC.disable
  begin
    views = Array.new(count) { |i| receive_views(source, i < wide) }
  ensure
    GC.enable
  end
  GC.collect
  views.each do |group|
    group.each { |slice| raise "overwritten view" unless slice.all? { |byte| byte == mark } }
  end
  stats = Input.snapshot
  requests = {stats[:slab_requests], stats[:lane_requests], stats[:wide_requests]}
  raise "unexpected requests" unless requests == {count, count, wide}
  hits = {count - stats[:slab_allocations], count - stats[:lane_allocations], wide - stats[:wide_allocations]}
  hits.each_with_index do |n, i|
    raise "idle capacity exceeded" unless 0 <= n <= Math.min(requests[i], {32, 64, 7}[i])
  end
  raise "shared lane budget exceeded" if hits[1] + 8 * hits[2] > 64
  hits
end

# Later waves must use objects more than twice in total. Without re-arming
# the finalizer, each new allocation can supply at most one cache hit.
checkouts = 0
slabs = lanes = wide = 0
{64, 64, 32, 32, 32, 32, 32, 32}.each_with_index do |count, i|
  a, b, c = wave(count, (i + 1).to_u8)
  checkouts += count
  slabs += a
  lanes += b
  wide += c
  puts "requests=#{count},#{count},#{count // 8} hits=#{a},#{b},#{c}"
end
{slabs, lanes, wide}.each_with_index do |hits, i|
  {% if flag?(:crystal_click_no_receive_cache) %}
    raise "cache active in control" unless hits == 0
  {% else %}
    requests = i == 2 ? checkouts // 8 : checkouts
    raise "no repeated reuse observed" unless hits > requests - hits
  {% end %}
end

# Linux, single-client benchmark only. The Boehm hook runs with the GC
# lock held. Use an allocation-free process clock and plain counters.
# The SDK never installs a callback or changes the collector policy.
module SDKCollectionMeter
  extend self

  @@started = 0_i64
  @@cpu_ns = 0_i64
  @@collections = 0_u64

  private def cpu_ns : Int64
    LibC.clock_gettime(LibC::CLOCK_PROCESS_CPUTIME_ID, out stamp)
    stamp.tv_sec.to_i64 &* 1_000_000_000_i64 &+ stamp.tv_nsec
  end

  def event(kind : LibGC::EventType) : Nil
    if kind.start?
      @@started = cpu_ns
    elsif kind.end?
      @@cpu_ns &+= cpu_ns &- @@started
      @@collections &+= 1
    end
  end

  def install : Nil
    raise "GC event handler already installed" unless LibGC.get_on_collection_event.pointer.null?
    LibGC.set_on_collection_event(->SDKCollectionMeter.event(LibGC::EventType))
  end

  def start
    {GC.prof_stats.gc_no, @@collections, @@cpu_ns}
  end

  def elapsed(before)
    cycles = @@collections &- before[1]
    ns = @@cpu_ns &- before[2]
    raise "incomplete collection events" unless cycles == GC.prof_stats.gc_no &- before[0]
    {gc_cycles: cycles, gc_cpu_ns: ns}
  end
end

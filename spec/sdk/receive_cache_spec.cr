require "spec"
require "../../src/crystal-click/internal/native/receive_slabs"

{% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
  # Exercise handoff and capacity independently of conservative GC roots.
  # Tokens have no finalizers and cannot enter the real receive caches.
  class CrystalClick::Native::ReceiveSlabs
    def self.test_slots
      Slots(String, 32).new
    end

    def self.test_lane_pool
      LanePool(String, String).new
    end
  end

  describe "Native receive cache" do
    it "finds an offer after an empty checkout and a vacancy after a rejected offer" do
      slots = CrystalClick::Native::ReceiveSlabs.test_slots
      slots.take.should be_nil
      slots.offer("first").should be_true
      slots.take.should eq("first")
      tokens = Array.new(32, &.to_s)
      tokens.each { |token| slots.offer(token).should be_true }
      slots.offer("overflow").should be_false
      tokens.delete(slots.take.not_nil!).should_not be_nil
      slots.offer("next").should be_true
      Array.new(32) { slots.take.not_nil! }.sort.should eq((tokens << "next").sort)
      slots.take.should be_nil
    end

    it "keeps vacancies usable while another handoff is paused" do
      slots = CrystalClick::Native::ReceiveSlabs.test_slots
      # A producer stored its strong reference but has not set the bit,
      # or a reader cleared the bit but has not taken the reference yet.
      slots.@slots[0].offer("in flight").should be_true
      31.times { |i| slots.offer(i.to_s).should be_true }
      slots.offer("overflow").should be_false
      Array.new(31) { slots.take.not_nil!.to_i }.sort.should eq((0...31).to_a)
      slots.take.should be_nil
      slots.@slots[0].take.should eq("in flight")
    end

    it "hands each accepted reference to exactly one reader under contention" do
      slots = CrystalClick::Native::ReceiveSlabs.test_slots
      tokens = Array.new(4) { |i| Array.new(2048) { |j| "#{i}-#{j}" } }
      accepted = Array.new(4) { [] of String }
      taken = Array.new(4) { [] of String }
      workers = Array.new(4) do |i|
        Thread.new do
          tokens[i].each do |token|
            accepted[i] << token if slots.offer(token)
            if item = slots.take
              taken[i] << item
            end
          end
        end
      end
      workers.each(&.join)
      while item = slots.take
        taken.first << item
      end
      accepted.flatten.should_not be_empty
      taken.flatten.sort.should eq(accepted.flatten.sort)
    end

    it "returns borrowed capacity when the workload moves from wide to small lanes" do
      pool = CrystalClick::Native::ReceiveSlabs.test_lane_pool
      3.times do
        12.times { |i| pool.offer_wide(i.to_s) }
        8.times { |i| pool.offer_lane(i.to_s) }
        pool.@free.get.should eq(0)
        7.times { pool.take_wide.should_not be_nil }
        pool.take_wide.should be_nil
        8.times { pool.take_lane.should_not be_nil }
        pool.take_lane.should be_nil
        pool.@free.get.should eq(64)

        7.times { |i| pool.offer_wide(i.to_s) }
        5.times { pool.reclaim_lane }
        40.times { |i| pool.offer_lane(i.to_s) }
        pool.@free.get.should eq(0)
        32.times { pool.take_lane.should_not be_nil }
        pool.take_lane.should be_nil
        4.times { pool.take_wide.should_not be_nil }
        pool.take_wide.should be_nil
        pool.@free.get.should eq(64)
      end
    end

    it "refunds every failed reservation and exclusive claim under contention" do
      pool = CrystalClick::Native::ReceiveSlabs.test_lane_pool
      8.times do
        workers = Array.new(4) do |i|
          Thread.new do
            1024.times do |j|
              if i.even?
                pool.offer_wide("wide")
                pool.take_lane if j.even?
              else
                pool.offer_lane("lane")
                pool.reclaim_lane if j.even?
                pool.take_wide if j % 3 == 0
              end
            end
          end
        end
        workers.each(&.join)
        free = pool.@free.get
        lanes = wide = 0
        while pool.take_lane
          lanes += 1
        end
        while pool.take_wide
          wide += 1
        end
        lanes.should be <= 64
        wide.should be <= 7
        free.should be >= 0
        (free + lanes + 8 * wide).should eq(64)
        pool.@free.get.should eq(64)
      end
    end

    it "leaves space for wide returns after a mixed burst even when small buffers finalize first" do
      pool = CrystalClick::Native::ReceiveSlabs.test_lane_pool
      32.times { pool.reclaim_lane }
      48.times { |i| pool.offer_lane(i.to_s) }
      2.times { |i| pool.offer_wide(i.to_s) }
      pool.@free.get.should eq(0)

      32.times do |i|
        pool.reclaim_lane
        pool.take_lane.should_not be_nil
        pool.take_wide if i < 4
      end
      32.times { |i| pool.offer_lane(i.to_s) }
      4.times { |i| pool.offer_wide(i.to_s) }
      4.times { pool.take_wide.should_not be_nil }
      32.times { pool.take_lane.should_not be_nil }
      pool.@free.get.should eq(64)
    end

    it "reclaims eight units on a wide miss after a burst of 64 small lanes" do
      pool = CrystalClick::Native::ReceiveSlabs.test_lane_pool
      40.times { |i| pool.offer_lane(i.to_s) }
      pool.@free.get.should eq(32)
      31.times { pool.reclaim_lane }
      pool.offer_lane("premature")
      pool.@free.get.should eq(32)
      pool.reclaim_lane
      32.times { |i| pool.offer_lane((i + 32).to_s) }
      pool.@free.get.should eq(0)
      pool.offer_wide("full")
      pool.take_wide.should be_nil
      pool.@free.get.should eq(8)
      pool.offer_wide("fits")
      pool.take_wide.should eq("fits")
      values = Array.new(56) { pool.take_lane.not_nil! }
      values.uniq.size.should eq(56)
      values.should contain("63")
      pool.take_lane.should be_nil
      pool.@free.get.should eq(64)
    end
  end
{% end %}

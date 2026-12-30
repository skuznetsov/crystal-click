require "./spec_helper"

{% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  class CrystalClick::EmbeddedMergeTreeTable
    class_property catalog_probe : Proc(String, Nil)?

    private class CatalogGeneration
      def matches?(path : String) : Bool
        EmbeddedMergeTreeTable.catalog_probe.try &.call(path)
        previous_def
      end
    end

    def catalog_id_for_spec
      @catalog_generations.object_id
    end
  end

  private class RecheckProbeTable < CrystalClick::EmbeddedMergeTreeTable
    def initialize(root : String)
      super(root, "pk", "v")
    end

    private def read_part_metadata(part_path : String, name : String) : String
      CrystalClick::EmbeddedMergeTreeTable.catalog_probe.try &.call(part_path) if name == "columns.txt"
      super
    end
  end

  private def with_recheck_table(count = 9, &)
    root = File.tempname("wide-parallel-catalog-")
    begin
      CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      table = RecheckProbeTable.new(root)
      count.times { |i| table.insert(Slice[i.to_u64], Slice["row"]) }
      yield root, table
    ensure
      CrystalClick::EmbeddedMergeTreeTable.catalog_probe = nil
      FileUtils.rm_rf(root)
    end
  end

  describe "ordinary insert catalog overlap" do
    {% if flag?(:linux) %}
      it "uses the caller for small catalogs when Linux affinity leaves at most two CPUs" do
        owner = Fiber.current
        with_recheck_table(3) do |_root, table|
          observed = Atomic(Int32).new(0)
          CrystalClick::EmbeddedMergeTreeTable.catalog_probe = ->(_path : String) {
            observed.set(1) unless Fiber.current == owner
            nil
          }
          table.insert(Slice[3_u64], Slice["fourth"]).should eq("all_4_4_0")
          observed.get.should eq(Crystal::System.effective_cpu_count > 2 ? 1 : 0)
        end
      end
    {% end %}

    {% if flag?(:linux) %}
      parallel = Crystal::System.effective_cpu_count >= 2
    {% else %}
      parallel = true
    {% end %}
    if parallel
      it "drains cached checks on admission failure and falls back while another table holds the lease" do
        with_recheck_table do |root, table|
          with_recheck_table do |other_root, other|
            owner = Fiber.current
            started = Channel(Nil).new(1)
            release = Channel(Nil).new(1)
            finished = Atomic(Int32).new(0)
            before = table.catalog_id_for_spec
            CrystalClick::EmbeddedMergeTreeTable.catalog_probe = ->(path : String) {
              if path.starts_with?(other_root + "/")
                raise "second catalog queued" unless Fiber.current == owner
              elsif path.ends_with?("/all_9_9_0")
                raise "cold part left caller" unless Fiber.current == owner
                select
                when started.receive
                when timeout(5.seconds)
                  raise "expected a concurrent recheck"
                end
                begin
                  other.insert(Slice[9_u64], Slice["other"]).should eq("all_10_10_0")
                ensure
                  release.send(nil)
                end
                raise "caller failure"
              elsif finished.get == 0
                raise "cached part on caller" if Fiber.current == owner
                started.send(nil)
                select
                when release.receive
                when timeout(5.seconds)
                  raise "caller did not validate cold part"
                end
                sleep 5.milliseconds
                finished.set(1)
              end
              nil
            }
            expect_raises(Exception, "caller failure") { table.insert(Slice[9_u64], Slice["fail"]) }
            finished.get.should eq(1)
            table.catalog_id_for_spec.should eq(before)
            Dir.children(File.join(root, "parts")).size.should eq(9)
            Dir.children(File.join(root, "committed")).size.should eq(9)
          end
          table.insert(Slice[9_u64], Slice["retry"]).should eq("all_10_10_0")
        end
      end

      it "propagates helper failures before publication and releases the lease on every retry" do
        with_recheck_table do |root, table|
          owner = Fiber.current
          before = table.catalog_id_for_spec
          CrystalClick::EmbeddedMergeTreeTable.catalog_probe = ->(_path : String) {
            raise "recheck failure" unless Fiber.current == owner
            nil
          }
          2.times do
            expect_raises(Exception, "recheck failure") { table.insert(Slice[9_u64], Slice["fail"]) }
            table.catalog_id_for_spec.should eq(before)
            Dir.children(File.join(root, "parts")).size.should eq(9)
            Dir.children(File.join(root, "committed")).size.should eq(9)
          end
          CrystalClick::EmbeddedMergeTreeTable.catalog_probe = nil
          table.insert(Slice[9_u64], Slice["retry"]).should eq("all_10_10_0")
        end
      end
    else
      it "keeps even a full catalog on the caller without a spare CPU" do
        owner = Fiber.current
        with_recheck_table do |_root, table|
          CrystalClick::EmbeddedMergeTreeTable.catalog_probe = ->(_path : String) {
            raise "recheck left the caller" unless Fiber.current == owner
            nil
          }
          table.insert(Slice[9_u64], Slice["row"]).should eq("all_10_10_0")
        end
      end
    end
  end
{% end %}

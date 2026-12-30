require "./spec_helper"

# Observe the production readers after opening the closed stage. The serial
# pair also passes here, so merely executing both readers cannot satisfy the
# rendezvous.
class CrystalClick::WidePart
  class_property staged_lane_probe : Proc(Symbol, Int32, String, Nil)?

  private def read_packed_keys(column : String, index : Int32, frames : StringScanFrames) : Slice(UInt64)
    decoded = previous_def
    CrystalClick::WidePart.staged_lane_probe.try &.call(:keys, index, @path)
    decoded
  end

  private def scan_packed_string_marks(column : String, max_bytes : Int, staged : StagedStringBuffer?, & : PackedStringMark, Int32 -> Nil) : Nil
    previous_def do |packed, index|
      CrystalClick::WidePart.staged_lane_probe.try &.call(:strings, index, @path)
      yield packed, index
    end
  end
end

private def with_readback_inputs(&)
  parent = File.tempname("staged-lanes")
  Dir.mkdir(parent)
  begin
    keys = Slice(UInt64).new(8193) { |i| (i // 3).to_u64 }
    values = Slice(String).new(keys.size) { |i| i.even? ? "" : "a\0\xff#{i}" }
    yield parent, keys, values
  ensure
    CrystalClick::WidePart.staged_lane_probe = nil
    FileUtils.rm_rf(parent)
  end
end

private def publish_readback_fixture(parent, keys, values)
  CrystalClick::WidePartWriter.write_uint64_string_pair(File.join(parent, "part"), "pk", keys, "v", values, 8192)
end

describe "closed WidePart stream verification" do
  it "keeps small readbacks on the caller" do
    with_readback_inputs do |parent, keys, values|
      owner = Fiber.current
      seen = [] of Symbol
      CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, _mark : Int32, _path : String) {
        raise "small readback left caller" unless owner == Fiber.current
        seen << lane
        nil
      }
      publish_readback_fixture(parent, keys[0, 8191], values[0, 8191])
      seen.sort.should eq([:keys, :strings])
    end
  end

  {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
    it "keeps eligible readbacks serial without an isolated worker" do
      with_readback_inputs do |parent, keys, values|
        owner = Fiber.current
        seen = [] of Symbol
        CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, _mark : Int32, _path : String) {
          raise "readback left caller" unless owner == Fiber.current
          seen << lane
          nil
        }
        publish_readback_fixture(parent, keys, values)
        seen.sort.should eq([:keys, :keys, :strings, :strings])
      end
    end
  {% end %}

  {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
    it "overlaps independent verification through the final short mark" do
      with_readback_inputs do |parent, keys, values|
        owner = Fiber.current
        ready = Channel(Nil).new(1)
        release = Channel(Nil).new(1)
        key_marks = [] of Int32
        string_marks = [] of Int32
        CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, mark : Int32, path : String) {
          raise "incomplete stage" unless File.file?(File.join(path, "checksums.txt"))
          if lane == :keys
            raise "serial key readback" if owner == Fiber.current
            key_marks << mark
            if mark == 0
              ready.send(nil)
              select
              when release.receive
              when timeout(3.seconds)
                raise "String readback did not overlap"
              end
            end
          else
            raise "String readback left caller" unless owner == Fiber.current
            string_marks << mark
            if mark == 0
              select
              when ready.receive
                release.send(nil)
              when timeout(3.seconds)
                raise "key readback did not overlap"
              end
            end
          end
          nil
        }
        publish_readback_fixture(parent, keys, values)
        key_marks.should eq([0, 1])
        string_marks.should eq([0, 1])
      end
    end

    {% for fault in [:keys, :strings, :both] %}
      it "drains both readers on a {{fault.id}} fault and admits a retry" do
        with_readback_inputs do |parent, keys, values|
          owner = Fiber.current
          key_done = false
          strings_done = false
          closing = Channel(Nil).new(1)
          CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, mark : Int32, path : String) {
            raise "unexpected readback owner" unless (lane == :strings) == (owner == Fiber.current)
            if mark == 1
              if lane == :keys
                if {{fault}} != :keys
                  select
                  when closing.receive
                  when timeout(3.seconds)
                    raise "String lane did not reach the fault"
                  end
                  sleep 10.milliseconds
                end
                key_done = Dir.exists?(path)
              else
                closing.send(nil) unless {{fault}} == :keys
                strings_done = Dir.exists?(path)
              end
              raise IO::Error.new("#{lane} verification fault") if {{fault}} == :both || lane == {{fault}}
            end
            nil
          }
          expected = {{fault}} == :strings ? "strings" : "keys"
          expect_raises(IO::Error, "#{expected} verification fault") do
            publish_readback_fixture(parent, keys, values)
          end
          {key_done, strings_done}.should eq({true, true})
          Dir.children(parent).should be_empty
          actual = 0
          CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, _mark : Int32, _path : String) {
            actual += 1 if lane == :keys && owner != Fiber.current
            nil
          }
          publish_readback_fixture(parent, keys, values)
          actual.should eq(2)
        end
      end
    {% end %}
  {% end %}
end

{% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  it "preserves the publication path across a collection and a failed verification" do
    with_readback_inputs do |parent, keys, values|
      target = File.expand_path(File.join(parent, "part"))
      {true, false}.each do |fail|
        observed = false
        CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, mark : Int32, _path : String) {
          if lane == :keys && mark == 1
            GC.collect
            observed = true
            raise IO::Error.new("after GC") if fail
          end
          nil
        }
        if fail
          expect_raises(IO::Error, "after GC") { publish_readback_fixture(parent, keys, values) }
          Dir.children(parent).should be_empty
        else
          publish_readback_fixture(parent, keys, values).should eq(target)
          Dir.children(parent).should eq(["part"])
        end
        observed.should be_true
      end
    end
  end

  it "anchors a relative publication path before the readback wait" do
    with_readback_inputs do |parent, keys, values|
      Dir.mkdir(File.join(parent, "other"))
      Dir.cd(parent) do
        target = File.join(Dir.current, "part")
        CrystalClick::WidePart.staged_lane_probe = ->(lane : Symbol, mark : Int32, _path : String) {
          Dir.cd("other") if lane == :strings && mark == 0
          nil
        }
        publish_readback_fixture(".", keys, values).should eq(target)
        Dir.exists?(target).should be_true
        Dir.children(".").should be_empty
      end
    end
  end
{% end %}

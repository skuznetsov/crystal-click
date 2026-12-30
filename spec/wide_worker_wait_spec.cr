require "./spec_helper"

{% if flag?(:darwin) && flag?(:aarch64) && !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
  require "weak_ref"

  module CrystalClick::WidePartWriter
    # Keep independent references live across a real worker condition wait.
    # A container holding the strings would hide register-only references.
    class WaitRootProbe
      @lock = Thread::Mutex.new
      @ready = StringStreamCondition.new
      @finish = StringStreamCondition.new
      @waiting = false
      @collected = false
      @refs = [] of WeakRef(String)
      @lost = 0

      @[NoInline]
      private def sample(i)
        text = "input-#{i}-#{Time.instant}"
        @refs << WeakRef.new(text)
        text
      end

      @[NoInline]
      private def wait_for_collection
        @lock.synchronize do
          @waiting = true
          @ready.signal
          until @collected
            @finish.wait(@lock)
          end
        end
      end

      @[NoInline]
      def run
        done = Channel(Nil).new(1)
        Fiber::ExecutionContext::Isolated.new("collect-while-waiting") do
          @lock.synchronize do
            until @waiting
              @ready.wait(@lock)
            end
            # Taking this lock after the signal requires the waiter to
            # release it atomically in wait. Do not wake it until GC ends.
            GC.collect
            @lost = @refs.count { |ref| ref.value.nil? }
            @collected = true
            @finish.signal
          end
          done.send(nil)
        end
        {% for i in 0...16 %}
          s{{i}} = sample({{i}})
        {% end %}
        wait_for_collection
        done.receive
        {% for i in 0...16 %}
          raise "changed wait root" if @refs[{{i}}].value.try { |v| !v.same?(s{{i}}) }
        {% end %}
        @lost
      end
    end
  end

  it "retains references held only by a waiting WidePart writer during GC" do
    CrystalClick::WidePartWriter::WaitRootProbe.new.run.should eq(0)
  end
{% end %}

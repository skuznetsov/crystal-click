{% if flag?(:crystal_click_test_failpoints) %}
  module CrystalClick
    module TestFailpoint
      def self.hit(name : String) : Nil
        return unless ENV["CRYSTAL_CLICK_TEST_FAILPOINT"]? == name

        ready_path = ENV["CRYSTAL_CLICK_TEST_FAILPOINT_READY"]? || raise "missing test failpoint ready path"
        # The parent sends SIGKILL as soon as this path becomes visible.
        # Publish only the complete phase name, even if the writer is
        # descheduled between file creation and the first write.
        staging = "#{ready_path}.#{Process.pid}.tmp"
        File.write(staging, name)
        File.rename(staging, ready_path)
        loop do
          sleep 60.seconds
        end
      end
    end
  end
{% end %}

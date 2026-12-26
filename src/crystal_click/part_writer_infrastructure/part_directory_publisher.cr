module CrystalClick
  module PartWriterInfrastructure
    RENAME_EXCL      = 0x0000_0004_u32
    RENAME_NOREPLACE = 0x0000_0001_u32

    {% if flag?(:darwin) %}
      @[Link("c")]
      lib LibPartWriterInfrastructureAtomicPublish
        fun renamex_np(old_path : UInt8*, new_path : UInt8*, flags : UInt32) : Int32
      end
    {% elsif flag?(:linux) && flag?(:gnu) %}
      @[Link("c")]
      lib LibPartWriterInfrastructureAtomicPublish
        fun renameat2(old_dir : Int32, old_path : UInt8*, new_dir : Int32, new_path : UInt8*, flags : UInt32) : Int32
      end
    {% end %}

    # Shared same-parent staging and no-replace publication primitives. The
    # caller retains responsibility for writing, validating and cleaning its
    # complete staged representation.
    class PartDirectoryPublisher
      # Publication requires an operating-system no-replace rename.
      def self.supported? : Bool
        {% if flag?(:darwin) || (flag?(:linux) && flag?(:gnu)) %}
          true
        {% else %}
          false
        {% end %}
      end

      def self.ensure_supported_platform! : Nil
        unless supported?
          raise UnsupportedFormatError.new("atomic exclusive Wide-part publication is unsupported on this platform")
        end
      end

      def self.create_stage(parent : String) : String
        8.times do
          candidate = File.tempname(".crystal-click-wide-writer-", nil, dir: parent)
          next if File.exists?(candidate) || File.symlink?(candidate)
          begin
            Dir.mkdir(candidate)
            {% if flag?(:crystal_click_test_failpoints) %}
              TestFailpoint.hit("writer_stage_created")
            {% end %}
            return candidate
          rescue ex : File::Error
            raise ex unless Errno.value == Errno::EEXIST
          end
        end
        raise IO::Error.new("cannot allocate a unique Wide-part staging directory")
      end

      # Return false only for an existing destination. Other errors, including
      # unsupported filesystems or kernels, leave the stage in place.
      def self.rename_if_absent(stage : String, target : String, failure_message : String) : Bool
        result = {% if flag?(:darwin) %}
                   LibPartWriterInfrastructureAtomicPublish.renamex_np(stage.to_unsafe, target.to_unsafe, RENAME_EXCL)
                 {% elsif flag?(:linux) && flag?(:gnu) %}
                   LibPartWriterInfrastructureAtomicPublish.renameat2(
                     LibC::AT_FDCWD, stage.to_unsafe, LibC::AT_FDCWD, target.to_unsafe, RENAME_NOREPLACE
                   )
                 {% else %}
                   raise UnsupportedFormatError.new("atomic exclusive directory publication is unsupported on this platform")
                 {% end %}
        return true if result == 0
        return false if Errno.value == Errno::EEXIST
        raise IO::Error.from_errno(failure_message)
      end

      def self.publish_exclusively(stage : String, target : String) : Nil
        unless rename_if_absent(stage, target, "atomic Wide-part publish failed")
          raise ArgumentError.new("destination already exists")
        end
        {% if flag?(:crystal_click_test_failpoints) %}
          TestFailpoint.hit("part_published")
        {% end %}
        nil
      end
    end
  end
end

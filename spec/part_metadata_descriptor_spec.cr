require "./spec_helper"

{% if flag?(:linux) || flag?(:darwin) %}
  module CrystalClick
    def self.snapshot_for_descriptor_spec(path : String, stamp : File::Info)
      PartMetadataSnapshot.read?(path, stamp, 1024_i64)
    end
  end

  describe "metadata descriptor lifetime" do
    it "rejects embedded NULs before opening a prefix with the expected identity" do
      path = File.tempname("metadata-nul")
      begin
        File.write(path, "same")
        stamp = File.info(path, follow_symlinks: false)
        expect_raises(ArgumentError) do
          CrystalClick.snapshot_for_descriptor_spec(path + "\0suffix", stamp)
        end
      ensure
        File.delete?(path)
      end
    end

    {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
      it "keeps descriptors bounded over repeated parallel catalog checks" do
        root = File.tempname("metadata-recheck")
        begin
          table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
          fds = Dir.exists?("/proc/self/fd") ? "/proc/self/fd" : "/dev/fd"
          10.times { |i| table.insert(Slice[i.to_u64], Slice["row"]) }
          before = Dir.children(fds).size if Dir.exists?(fds)
          16.times do |i|
            table.insert(Slice[(i + 10).to_u64], Slice["row"]).should eq("all_#{i + 11}_#{i + 11}_0")
          end
          Dir.children(fds).size.should be <= before + 2 if before
        ensure
          FileUtils.rm_rf(root)
        end
      end
    {% end %}
  end
{% end %}

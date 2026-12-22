require "./spec_helper"
require "file_utils"

{% if flag?(:unix) %}
  describe CrystalClick::MMapDataSource do
    it "closes no-follow descriptors after mapping and rejected callbacks" do
      root = File.tempname("compact-mapping-")
      Dir.mkdir(root)
      begin
        path = File.join(root, "data.bin")
        File.write(path, "payload")
        before = Dir.children("/dev/fd").size if Dir.exists?("/dev/fd")
        64.times do
          expect_raises(ArgumentError, "reject") do
            CrystalClick::MMapDataSource.open_mapped_file_without_following(path, 7_i64, 100_i64) do |_|
              raise ArgumentError.new("reject")
            end
          end
        end
        mapping = CrystalClick::MMapDataSource.open_mapped_file_without_following(path, 7_i64, 100_i64) { |_| nil }
        begin
          String.new(mapping.bytes).should eq("payload")
        ensure
          mapping.close
        end
        mapping.close
        Dir.children("/dev/fd").size.should be <= before + 2 if before
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "maps the verified descriptor even when the path is replaced before mmap" do
      root = File.tempname("compact-mapping-replacement-")
      Dir.mkdir(root)
      begin
        path = File.join(root, "data.bin")
        File.write(path, "checked")
        mapping = CrystalClick::MMapDataSource.open_mapped_file_without_following(path, 7_i64, 100_i64) do |info|
          info.same_file?(File.info(path)).should be_true
          File.rename(path, path + ".old")
          File.write(path, "changed")
          nil
        end
        begin
          mapping.bytes.read_only?.should be_true
          String.new(mapping.bytes).should eq("checked")
        ensure
          mapping.close
        end
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "rejects symlinks and changed sizes before invoking the mapping callback" do
      root = File.tempname("compact-mapping-link-")
      Dir.mkdir(root)
      begin
        path = File.join(root, "data.bin")
        link = File.join(root, "link")
        File.write(path, "payload")
        File.symlink(path, link)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::MMapDataSource.open_mapped_file_without_following(link, 7_i64, 100_i64) { |_| raise "unexpected callback" }
        end
        expect_raises(CrystalClick::CorruptPartError, /size changed/) do
          CrystalClick::MMapDataSource.open_mapped_file_without_following(path, 8_i64, 100_i64) { |_| raise "unexpected callback" }
        end
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end
{% end %}

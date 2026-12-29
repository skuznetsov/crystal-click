require "./spec_helper"

{% if (flag?(:linux) || flag?(:darwin)) && !flag?(:big_endian) && (flag?(:aarch64) || flag?(:x86_64)) %}
  require "c/sys/mman"

  private lib PrefixPageLib
    fun getpagesize : Int32
  end

  class CrystalClick::WidePart::PackedStringMark
    def self.test_prefix_groups(bytes : Bytes, ends : Slice(Int32)) : Int32
      vector_prefix(bytes, ends)
    end
  end

  describe "Wide String prefix kernel" do
    it "writes only complete groups, including an exact fit before an inaccessible page" do
      page = PrefixPageLib.getpagesize
      ptr = LibC.mmap(nil, 2 * page, LibC::PROT_READ | LibC::PROT_WRITE,
        LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0_i64)
      raise "guard mmap failed" if ptr == LibC::MAP_FAILED
      begin
        boundary = ptr.as(UInt8*) + page
        LibC.mprotect(boundary.as(Void*), page, LibC::PROT_NONE).should eq(0)
        (0..135).each do |rows|
          storage = Slice.new(boundary.as(Int32*) - rows - 1, rows + 1)
          storage.fill(-1)
          ends = storage[1, rows]
          input = Bytes.new(rows * 8 + 1)[1, rows * 8]
          rows.times { |i| IO::ByteFormat::LittleEndian.encode((i % 9).to_u64, input[i * 8, 8]) }
          n = CrystalClick::WidePart::PackedStringMark.test_prefix_groups(input, ends)
          n.should eq(rows - rows % 8)
          storage[0].should eq(-1)
          total = 0
          rows.times do |i|
            total += i % 9
            ends[i].should eq(i < n ? total : -1)
          end
        end
      ensure
        LibC.munmap(ptr, 2 * page).should eq(0)
      end
    end

    it "admits the proved domain only and leaves every exceptional prefix to checked decoding" do
      kernel = CrystalClick::WidePart::PackedStringMark
      words = Slice(UInt64).new(65_537)
      ends = Slice(Int32).new(words.size)
      words[0] = 32_767_u64
      kernel.test_prefix_groups(words[0, 65_536].to_unsafe_bytes, ends[0, 65_536]).should eq(65_536)
      ends[65_535].should eq(32_767)
      kernel.test_prefix_groups(words.to_unsafe_bytes, ends).should eq(0)
      kernel.test_prefix_groups(words[0, 8].to_unsafe_bytes, ends[0, 9]).should eq(0)
      words[0] = 0_u64
      8.times do |lane|
        (15..63).each do |bit|
          words[lane] = 1_u64 << bit
          kernel.test_prefix_groups(words[0, 8].to_unsafe_bytes, ends[0, 8]).should eq(0)
        end
        words[lane] = 0_u64
      end
      words.fill(32_767_u64)
      kernel.test_prefix_groups(words[0, 65_536].to_unsafe_bytes, ends[0, 65_536]).should eq(0)
    end
  end
{% end %}

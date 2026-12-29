require "./spec_helper"

{% if flag?(:linux) || flag?(:darwin) %}
  require "c/sys/mman"

  private lib BatchGuardLib
    fun getpagesize : Int32
  end

  # Only this spec may place already valid, cumulative ends in a guarded mapping.
  class CrystalClick::WidePart::PackedStringMark
    def self.batch_guard_fixture(payload : Bytes, ends : Slice(Int32)) : self
      new(payload, ends)
    end
  end

  private def with_batch_guard(&)
    page = BatchGuardLib.getpagesize
    ptr = LibC.mmap(nil, 2 * page, LibC::PROT_READ | LibC::PROT_WRITE,
      LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0_i64)
    raise "guard mmap failed" if ptr == LibC::MAP_FAILED
    begin
      boundary = ptr.as(UInt8*) + page
      LibC.mprotect(boundary.as(Void*), page, LibC::PROT_NONE).should eq(0)
      yield boundary
    ensure
      LibC.munmap(ptr, 2 * page).should eq(0)
    end
  end

  describe CrystalClick::WidePart::PackedStringMark do
    it "checks the last staged byte without reading beyond the mark" do
      with_batch_guard do |end_ptr|
        with_batch_guard do |bytes_ptr|
          ends = Slice.new(end_ptr.as(Int32*) - 3, 3)
          [0, 1, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 1023, 1024].each do |n|
            bytes = Slice.new(bytes_ptr - n, n)
            bytes.fill(0xff_u8)
            ends[0] = 0
            ends[1] = ends[2] = n
            mark = CrystalClick::WidePart::PackedStringMark.batch_guard_fixture(bytes, ends)
            input = Slice["", String.new(bytes), ""]
            mark.matches_input?(input).should be_true
            if n > 0
              bytes[n - 1] ^= 1_u8
              mark.matches_input?(input).should be_false
            end
          end
        end
      end
    end
  end

  describe CrystalClick::WideStringView do
    it "compares exact offset and payload tails next to inaccessible pages" do
      with_batch_guard do |end_a|
        with_batch_guard do |end_b|
          with_batch_guard do |bytes_a|
            with_batch_guard do |bytes_b|
              [1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129].each do |n|
                a = Slice.new(end_a.as(Int32*) - n, n)
                b = Slice.new(end_b.as(Int32*) - n, n)
                x = Slice.new(bytes_a - n, n)
                y = Slice.new(bytes_b - n, n)
                n.times do |i|
                  a[i] = b[i] = i + 1
                  x[i] = y[i] = i.to_u8
                end
                left = CrystalClick::WideStringView.new(CrystalClick::WidePart::PackedStringMark.batch_guard_fixture(x, a), 0, n)
                right = CrystalClick::WideStringView.new(CrystalClick::WidePart::PackedStringMark.batch_guard_fixture(y, b), 0, n)
                left.bytes_equal?(right).should be_true
                y[n - 1] ^= 1_u8
                left.bytes_equal?(right).should be_false
                y[n - 1] ^= 1_u8
                (n - 1).times do |i|
                  b[i] -= 1
                  left.bytes_equal?(right).should be_false
                  b[i] += 1
                end
              end
            end
          end
        end
      end
    end
  end
{% end %}

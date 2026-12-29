require "./spec_helper"

{% if flag?(:linux) || flag?(:darwin) %}
  require "c/sys/mman"

  private lib LZ4GuardLib
    fun getpagesize : Int32
  end

  private def with_lz4_guard(&)
    page = LZ4GuardLib.getpagesize
    ptr = LibC.mmap(nil, 3 * page, LibC::PROT_READ | LibC::PROT_WRITE,
      LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0_i64)
    raise "guard mmap failed" if ptr == LibC::MAP_FAILED
    begin
      boundary = ptr.as(UInt8*) + 2 * page
      LibC.mprotect(boundary.as(Void*), page, LibC::PROT_NONE).should eq(0)
      yield boundary
    ensure
      LibC.munmap(ptr, 3 * page).should eq(0)
    end
  end

  describe CrystalClick::LZ4 do
    it "respects exact input and padded output boundaries at the last fast token" do
      seed = Bytes[0xf0, 17] + Bytes.new(32) { |i| (i + 1).to_u8 } + Bytes[32, 0]
      literals = Bytes.new(14) { |i| (i + 42).to_u8 }
      with_lz4_guard do |input_end|
        with_lz4_guard do |output_end|
          # Exactly 18 input bytes remain. The first case ends with 13
          # literals. The second needs the final byte for a continued length
          # and must reject the missing continuation without looking past it.
          block = seed + Bytes[0x0f, 16, 0, 4, 0xd0] + literals[0, 13]
          input = Slice.new(input_end - block.size, block.size)
          block.copy_to(input)
          n = 36 + 23 + 13
          size = n + CrystalClick::LZ4::PADDING_SIZE
          output = Slice.new(output_end - size, size)
          CrystalClick::LZ4.decode_into_disjoint_padded(input, output, n).should eq(CrystalClick::LZ4.decode(block, n))

          malformed = seed + Bytes[0xef] + literals + Bytes[16, 0, 255]
          malformed.copy_to(input)
          expect_raises(CrystalClick::CorruptPartError) do
            CrystalClick::LZ4.decode_into_disjoint_padded(input, output, n)
          end
        end
      end
    end

    it "bounds extended literals by the readable input and the logical output" do
      with_lz4_guard do |input_end|
        with_lz4_guard do |output_end|
          {15, 16, 31, 32, 33, 47, 48, 49, 268, 269}.each do |n|
            literals = Bytes.new(n) { |i| (i &* 31).to_u8! }
            # Exactly 18 input bytes after the run, then exactly 32
            # output bytes after the run. Both use the last legal byte.
            { {0xff_u8, Bytes[1, 0, 0, 0xe0] + Bytes.new(14, 0x5a_u8), 33},
             {0xf0_u8, Bytes[15, 0, 0xf0, 13] + Bytes.new(28, 0x5a_u8), 32} }.each do |token, rest, produced|
              block = Bytes[token, (n - 15).to_u8] + literals + rest
              input = Slice.new(input_end - block.size, block.size)
              block.copy_to(input)
              raw = n + produced
              size = raw + CrystalClick::LZ4::PADDING_SIZE
              output = Slice.new(output_end - size, size)
              expected = CrystalClick::LZ4.decode(block, raw)
              CrystalClick::LZ4.decode_into_disjoint_padded(input, output, raw).should eq(expected)
              input.should eq(block)
              expect_raises(CrystalClick::CorruptPartError) do
                CrystalClick::LZ4.decode_into_disjoint_padded(input, output[1..], raw - 1)
              end
              # One byte short, still ending at the inaccessible page.
              short = input[1..]
              block[0, short.size].copy_to(short)
              expect_raises(CrystalClick::CorruptPartError) do
                CrystalClick::LZ4.decode_into_disjoint_padded(short, output, raw)
              end
            end
          end
        end
      end
    end

    it "packs unaligned high-entropy and repeating input slices up to an inaccessible page" do
      workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
      with_lz4_guard do |input_end|
        (4096..4112).each do |n|
          raw = Slice.new(input_end - n, n)
          random = Random.new(n.to_u64)
          random.random_bytes(raw)
          2.times do |pass|
            if pass == 1
              (64...n).each { |i| raw[i] = raw[i % 64] }
              raw[n - 6] ^= 1_u8
            end
            original = raw.dup
            frame = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(raw, workspace)
            CrystalClick::CompressedBlock.decode_frame(frame, 0_i64).output.should eq(original)
            raw.should eq(original)
          end
        end
      end
    end
  end
{% end %}

require "./spec_helper"

module CrystalClick::WidePartWriter
  # Exercise the same private validation boundary as the public writer.
  def self.check_staged_uint64_for_spec(path, keys, values, typed)
    if typed
      validate_staged_typed_part(path, "pk", "v", keys, values, "UInt64", 3)
    else
      validate_staged_part(path, "pk", "v", keys, values, 3)
    end
  end
end

describe CrystalClick::WidePartWriter do
  {false, true}.each do |typed|
    it "checks both UInt64 lanes through a short final mark (typed=#{typed})" do
      parent = File.tempname("crystal-click-staged-u64")
      Dir.mkdir(parent)
      begin
        path = File.join(parent, "part")
        keys = Slice(UInt64).new(8) { |i| (i // 2).to_u64 }
        values = Slice(UInt64).new(8) { |i| UInt64::MAX - i }
        if typed
          CrystalClick::WidePartWriter.write_uint64_typed_pair(path, "pk", keys, "v", values, 3)
        else
          CrystalClick::WidePartWriter.write_uint64_pair(path, "pk", keys, "v", values, 3)
        end
        {"pk", "v"}.each do |column|
          source = column == "pk" ? keys : values
          source[7] ^= 1_u64
          expect_raises(CrystalClick::CorruptPartError, /readback differs/) do
            CrystalClick::WidePartWriter.check_staged_uint64_for_spec(path, keys, values, typed)
          end
          source[7] ^= 1_u64

          # Flip only a frame checksum. Decoded rows remain byte-identical.
          data = File.join(path, "#{CrystalClick::StreamName.hash(column)}.bin")
          bytes = File.read(data).to_slice.dup
          bytes[0] ^= 1_u8
          File.write(data, bytes)
          expect_raises(CrystalClick::CorruptPartError, /checksum/) do
            CrystalClick::WidePartWriter.check_staged_uint64_for_spec(path, keys, values, typed)
          end
          bytes[0] ^= 1_u8
          File.write(data, bytes)
        end
        CrystalClick::WidePartWriter.check_staged_uint64_for_spec(path, keys, values, typed)
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end
end

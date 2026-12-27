require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  # Observe the transport's actual destinations independently of the decoder.
  private class FragmentedTransport < IO
    getter destinations = [] of Tuple(UInt64, Int32)

    def initialize(@source : Bytes, @fragment : Int32)
    end

    def read(slice : Bytes) : Int32
      n = Math.min(@source.size, Math.min(@fragment, slice.size))
      @destinations << {slice.to_unsafe.address, n}
      slice[0, n].copy_from(@source[0, n])
      @source += n
      n
    end

    def write(slice : Bytes) : Nil
      raise "unexpected write"
    end
  end

  describe "Native socket slab input" do
    it "shares the receive destination even with one-byte fragments" do
      output = IO::Memory.new
      writer = Native::Writer.new(output)
      writer.write(Batch.new([Column.string("s", ["first", "second"])]))
      writer.write(Batch.new([Column.string("s", ["x" * 70_000])]))
      writer.write(Batch.new([Column.string("s", ["last"])]))
      {1, 3, 65_536}.each do |fragment|
        transport = FragmentedTransport.new(output.to_slice, fragment)
        input = Native::ReceiveSlabs.new(transport)
        reader = Native::Reader.new(input)
        first = reader.read.not_nil!["s"].string_view(1)
        pointer = first.to_unsafe.address
        transport.destinations.any? { |(start, n)| start <= pointer < start + n }.should be_true
        big = reader.read.not_nil!["s"].string_view(0)
        reader.read.not_nil!["s"].string_view(0).should eq("last".to_slice)
        reader.read.should be_nil
        GC.collect
        first.should eq("second".to_slice)
        big.should eq(("x" * 70_000).to_slice)
      end
    end

    it "never overwrites an escaped slice when a receive slab is exhausted" do
      size = Native::ReceiveSlabs::CAPACITY
      bytes = "a" * (size - 2) + "bcd" + ("e" * (size * 2))
      input = Native::ReceiveSlabs.new(IO::Memory.new(bytes))
      first = input.take_bytes(size - 2)
      input.pending?.should be_true
      input.take_bytes(3).should eq("bcd".to_slice)
      input.take_bytes(size * 2).should eq(("e" * (size * 2)).to_slice)
      input.pending?.should be_false
      input.read_byte.should be_nil
      expect_raises(IO::EOFError) { input.take_bytes(1) }
      first.should eq(("a" * (size - 2)).to_slice)
    end

    it "reuses only the unpublished prefix of a dedicated lane" do
      size = Native::ReceiveSlabs::CAPACITY
      body = "x" * (size + 7)
      transport = FragmentedTransport.new(("keep" + body + "next").to_slice, size)
      input = Native::ReceiveSlabs.new(transport)
      kept = input.take_bytes(4)
      large = input.take_bytes(body.bytesize)
      tail = input.take_bytes(4)
      # The first receive filled the slab. Only its first four bytes
      # escaped. The copied prefix can now receive the next payload.
      tail.to_unsafe.address.should eq(kept.to_unsafe.address + 4)
      input.read_byte.should be_nil
      kept.should eq("keep".to_slice)
      large.should eq(body.to_slice)
      tail.should eq("next".to_slice)
    end

    it "prefetches just the next header for a large lane and coalesces a small one" do
      rows = 4096
      values = Array(UInt64).new(rows) { |i| i.to_u64 }
      output = IO::Memory.new
      batch = Batch.new([Column.uint64("id", values), Column.uint64("other", values),
                         Column.uint8("flag", Bytes.new(rows, 7_u8))])
      {false, true}.each do |custom|
        output.clear
        Native::Writer.new(output).write_packet_block(batch, custom_serialization: custom)
        transport = FragmentedTransport.new(output.to_slice, Int32::MAX)
        input = Native::ReceiveSlabs.new(transport)
        copy = Native::Reader.new(input).read_packet_block(custom_serialization: custom, layout: batch.schema).not_nil!
        # First header and prefix, rest of id, exact second header,
        # all of other directly into its destination, then flag and its header.
        transport.destinations.size.should eq(5)
        transport.destinations[2][1].should eq(custom ? 14 : 13)
        transport.destinations[3].should eq({copy["other"].values_view.to_unsafe.address, rows * 8})
        copy.column("id", UInt64).to_a.should eq(values)
        copy.column("other", UInt64).to_a.should eq(values)
        copy["flag"].values_view.should eq(Bytes.new(rows, 7_u8))
        input.read_byte.should be_nil
      end
    end

    it "uses an earlier schema only as a read hint, even with fragmented, changed headers" do
      values = Array(String).new(4096) { |i| i.even? ? "a" : "bb" }
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([Column.string("a" * 150, values)]))
      wire.write_byte(0xff_u8)
      layouts = [Schema.new([Field.new("id", ColumnType::UInt64)]),
                 Schema.new([Field.new("a", ColumnType::UInt64), Field.new("b", ColumnType::UInt8)])]
      layouts.each do |hint|
        [1, 7, Int32::MAX].each do |fragment|
          input = Native::ReceiveSlabs.new(FragmentedTransport.new(wire.to_slice, fragment))
          copy = Native::Reader.new(input).read_packet_block(layout: hint).not_nil!
          copy.column("a" * 150, String).to_a.should eq(values)
          input.read_byte.should eq(0xff_u8)
        end
      end
    end

    it "notices buffered INSERT responses before polling an idle descriptor" do
      listener = TCPServer.new("127.0.0.1", 0)
      socket = TCPSocket.new("127.0.0.1", listener.local_address.port)
      peer = listener.accept
      input = Native::ReceiveSlabs.new(IO::Memory.new(Bytes[1, 2]))
      wire = Native::Protocol.new(input)
      input.read_byte.should eq(1)
      wire.insert_pending?(socket).should be_true
      input.read_byte.should eq(2)
      wire.insert_pending?(socket).should be_false
    ensure
      peer.try(&.close)
      socket.try(&.close)
      listener.try(&.close)
    end
  end
end

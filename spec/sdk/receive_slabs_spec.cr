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

  # Return no reader, column, original slice or explicit owner to the caller.
  private class ReceiveFixture
    @[NoInline]
    def self.interior(size : Int32, byte : UInt8) : Bytes
      input = Native::ReceiveSlabs.new(IO::Memory.new(Bytes.new(size, byte)))
      input.take_bytes(size)[size - 101, 100][90, 9]
    end
  end

  describe "Native socket slab input" do
    it "keeps isolated interior aliases live through repeated collections and competing readers" do
      sizes = {Native::ReceiveSlabs::CAPACITY, 65_536, 524_288}
      retained = sizes.map { |size| ReceiveFixture.interior(size, 0xf0_u8) }
      4.times do
        GC.collect
        completed = Channel(Tuple(Int32, Array(Bytes))).new
        4.times do |worker|
          spawn do
            views = [] of Bytes
            16.times do |i|
              sizes.each { |size| views << ReceiveFixture.interior(size, (16 * worker + i).to_u8) }
              Fiber.yield
            end
            completed.send({worker, views})
          end
        end
        groups = Array.new(4) { completed.receive }
        GC.collect
        groups.flat_map { |_, views| views.map(&.to_unsafe.address) }.uniq.size.should eq(64 * sizes.size)
        groups.each do |worker, views|
          views.each_with_index do |slice, i|
            slice.should eq(Bytes.new(9, (16 * worker + i // sizes.size).to_u8))
          end
        end
        retained.each { |slice| slice.should eq(Bytes.new(9, 0xf0_u8)) }
      end
    end

    it "clears the unread tail before a partial refill on another connection" do
      size = Native::ReceiveSlabs::CAPACITY
      2.times do
        64.times { ReceiveFixture.interior(size, 0xab_u8) }
        GC.collect
        64.times do
          input = Native::ReceiveSlabs.new(IO::Memory.new("z"))
          input.prefetch_at_most(1)
          input.consume_buffered do |buffer, start, stop|
            buffer[start].should eq('z'.ord)
            buffer[stop..].all?(&.zero?).should be_true
            stop
          end
        end
      end
    end

    it "refills unpublished scratch in place until a region escapes" do
      size = Native::ReceiveSlabs::CAPACITY
      transport = FragmentedTransport.new(("a" * size + "b" * size + "c" * size + "d").to_slice, size)
      input = Native::ReceiveSlabs.new(transport)
      copy = Bytes.new(size)
      input.read_fully(copy)
      copy.should eq(("a" * size).to_slice)
      size.times { input.read_byte.should eq('b'.ord) }
      input.prefetch_at_most(size)
      kept = input.take_bytes(size)[1, size - 2]
      input.read_byte.should eq('d'.ord)
      starts = transport.destinations.map(&.[0])
      starts[0, 3].uniq.size.should eq(1)
      starts[3].should_not eq(starts[2])
      kept.should eq(("c" * (size - 2)).to_slice)
    end

    it "protects a buffered region even when its consumer raises before returning a cursor" do
      size = Native::ReceiveSlabs::CAPACITY
      input = Native::ReceiveSlabs.new(IO::Memory.new("a" * size + "b" * size))
      input.prefetch_at_most(size)
      kept = Bytes.empty
      expect_raises(IO::Error, "interrupted") do
        input.consume_buffered do |buffer, start, stop|
          kept = buffer[start + 37, 10]
          raise IO::Error.new("interrupted")
        end
      end
      input.read_fully(Bytes.new(size))
      # Force a refill of the slab, not a dedicated read at the boundary.
      input.read_byte.should eq('b'.ord)
      kept.should eq(("a" * 10).to_slice)
    end

    it "keeps a buffered view after a dedicated read consumes the exposed prefix" do
      size = Native::ReceiveSlabs::CAPACITY
      {true, false}.each do |interrupted|
        body = "a" * (size + 1)
        tail = "b" * 128
        input = Native::ReceiveSlabs.new(IO::Memory.new(body + tail))
        input.prefetch_at_most(64)
        kept = Bytes.empty
        begin
          input.consume_buffered do |buffer, start, stop|
            kept = buffer[stop - 10, 10]
            raise IO::Error.new("interrupted") if interrupted
            start
          end
        rescue ex : IO::Error
          ex.message.should eq("interrupted")
        end
        input.take_bytes(body.bytesize).should eq(body.to_slice)
        input.take_bytes(tail.bytesize).should eq(tail.to_slice)
        input.read_byte.should be_nil
        kept.should eq(("a" * 10).to_slice)
      end
    end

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

    it "bounds read-ahead into the next large first lane without splitting the last string read" do
      rows = 8192
      ids = Column.uint64("id", Array(UInt64).new(rows) { |i| i.to_u64 })
      {"odd!", "odd-value"}.each do |odd|
        tags = Array(String).new(rows) { |i| i.even? ? "even" : odd }
        batch = Batch.new([ids, Column.string("tag", tags)])
        {false, true}.each do |custom|
          wire = IO::Memory.new
          writer = Native::Writer.new(wire)
          2.times { writer.write_packet_block(batch, custom_serialization: custom) }
          transport = FragmentedTransport.new(wire.to_slice, Int32::MAX)
          input = Native::ReceiveSlabs.new(transport)
          first = Native::Reader.new(input).read_packet_block(custom_serialization: custom).not_nil!
          # A small read-ahead covers the next header. With a full transport
          # read, almost all the next id lane should arrive at its final address.
          input.pending?.should be_true
          reads = transport.destinations.size
          second = Native::Reader.new(input).read_packet_block(custom_serialization: custom, layout: first.schema).not_nil!
          lane = second["id"].values_view
          dest, n = transport.destinations[reads]
          (lane.size - n).should be <= 256
          dest.should eq(lane.to_unsafe.address + (lane.size - n))
          # Count full or shortened slab reads in the first block only.
          # A straddling value can also require a tiny direct suffix read.
          capacity = Native::ReceiveSlabs::CAPACITY
          tag_slabs = (tags.sum(&.bytesize) + rows + capacity - 1) // capacity
          transport.destinations.first(reads).count { |_, size| 256 < size <= capacity }.should eq(1 + tag_slabs)
          lane.should eq(ids.values_view)
          first["tag"].string_view(-1).should eq(odd.to_slice)
          second["tag"].string_view(0).should eq("even".to_slice)
          input.read_byte.should be_nil
        end
      end
    end

    it "fills a large string window to the last compact end and returns to ordinary slabs" do
      # The 13-byte header, empty slot and 3,274 five-byte slots exactly
      # fill the first slab. The next 13,107 slots end at offset 65,535.
      tags = Array(String).new(65_536, "abcd")
      tags[0] = ""
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([Column.string("s", tags)]))
      bytes = wire.size.to_i64
      wire.write_byte(0xff_u8)
      budget = Native::AllocationBudget.new(8_000_000_i64)
      Native::Reader.new(wire.to_s, allocation_budget: budget).read
      charge = 8_000_000_i64 - budget.remaining_bytes
      [{bytes, charge}, {bytes - 1, charge}, {bytes, charge - 1}].each do |limit, expanded|
        transport = FragmentedTransport.new(wire.to_slice, Int32::MAX)
        input = Native::ReceiveSlabs.new(transport)
        limits = Native::Limits.new(max_block_bytes: limit, max_expanded_bytes: expanded)
        reader = Native::Reader.new(input, limits)
        if limit == bytes && expanded == charge
          column = reader.read.not_nil!["s"]
          start, n = transport.destinations[1]
          n.should eq(65_535)
          transport.destinations.last[1].should be <= Native::ReceiveSlabs::CAPACITY
          ends = column.@strings.as(Column::StringLane).@ends.as(Slice(UInt16))
          ends[16_381].should eq(UInt16::MAX)
          kept = column.string_view(16_381)
          kept.to_unsafe.address.should eq(start + n - 4)
          input.read_byte.should eq(0xff_u8)
          GC.collect
          kept.should eq("abcd".to_slice)
          kept.read_only?.should be_true
        else
          expect_raises(Native::LimitError, /byte limit/) { reader.read }
          input.read_byte.should eq('a'.ord.to_u8)
          reader.schema.should be_nil
        end
      end
    end

    it "preserves pending bytes when the last wide run shrinks to empty strings" do
      # After a full ordinary slab the remaining length bytes fit in one
      # large window together with the beginning of the next packet.
      tags = Array(String).new(65_536, "")
      tags[0] = "abc"
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([Column.string("s", tags)]))
      next_bytes = Bytes.new(70_000) { |i| (i % 251).to_u8 }
      wire.write(next_bytes)
      transport = FragmentedTransport.new(wire.to_slice, Int32::MAX)
      input = Native::ReceiveSlabs.new(transport)
      column = Native::Reader.new(input).read.not_nil!["s"]
      column.string_view(-1).should be_empty
      input.pending?.should be_true
      transport.destinations[1][1].should eq(65_535)
      input.take_bytes(next_bytes.size).should eq(next_bytes)
      input.read_byte.should be_nil
      column.string_view(0).should eq("abc".to_slice)
      column.string_view(-1).should be_empty
    end

    it "treats a short final refill as a hint when string widths change abruptly" do
      rows = 8192
      tags = Array(String).new(rows) { |i| i < 7_000 ? "abcd" : (i.even? ? "" : "p" * 128) }
      tags[-1] = "z" * 65_536
      ids = Column.uint64("id", Array(UInt64).new(rows) { |i| i.to_u64 })
      batch = Batch.new([ids, Column.string("tag", tags)])
      wire = IO::Memory.new
      Native::Writer.new(wire).write(batch)
      bytes = wire.size.to_i64
      wire.write_byte(0xff_u8)
      [7, 4093, Int32::MAX].each do |fragment|
        truncated = Native::ReceiveSlabs.new(FragmentedTransport.new(wire.to_slice[0...-2], fragment))
        broken = Native::Reader.new(truncated)
        expect_raises(Native::FormatError, /truncated/) { broken.read_packet_block }
        broken.schema.should be_nil
        expect_raises(Native::FormatError, /failed earlier/) { broken.read_packet_block }
        [bytes, bytes - 1].each do |limit|
          transport = FragmentedTransport.new(wire.to_slice, fragment)
          input = Native::ReceiveSlabs.new(transport)
          reader = Native::Reader.new(input, Native::Limits.new(max_block_bytes: limit, max_expanded_bytes: 2_000_000_i64))
          if limit == bytes
            copy = reader.read_packet_block.not_nil!
            copy["id"].values_view.should eq(ids.values_view)
            tags.each_with_index { |tag, i| copy["tag"].string_view(i).should eq(tag.to_slice) }
            input.read_byte.should eq(0xff_u8)
          else
            expect_raises(Native::LimitError, /block byte/) { reader.read_packet_block }
            input.read_byte.should eq('z'.ord.to_u8)
            reader.schema.should be_nil
          end
        end
      end
    end

    it "leaves the next packet intact when the last strings shrink to empty" do
      rows = 8192
      ids = Column.uint64("id", Array(UInt64).new(rows, 42_u64))
      tags = Array(String).new(rows) { |i| i < 6600 ? "abcd" : "" }
      wire = IO::Memory.new
      Native::Writer.new(wire).write(Batch.new([ids, Column.string("tag", tags)]))
      Native::Writer.new(wire).write(Batch.new([Column.string("different", ["ok"])]))
      input = Native::ReceiveSlabs.new(FragmentedTransport.new(wire.to_slice, Int32::MAX))
      first = Native::Reader.new(input).read_packet_block.not_nil!
      first["tag"].string_view(-1).should be_empty
      next_batch = Native::Reader.new(input).read_packet_block(layout: first.schema).not_nil!
      next_batch["different"].string_view(0).should eq("ok".to_slice)
      input.read_byte.should be_nil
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

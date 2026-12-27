require "json"

module CrystalClick
  # Serial benchmark counters. Only compiled with -Dnested_columnar_profile.
  module NestedColumnarProfile
    class Counters
      property mapping_ns : Int64 = 0_i64
      property mapping_calls : Int64 = 0_i64
      property storage_ns : Int64 = 0_i64
      property storage_calls : Int64 = 0_i64
      property lz4_ns : Int64 = 0_i64
      property lz4_calls : Int64 = 0_i64
      property disjoint_padded_calls : Int64 = 0_i64
      property lz4_bytes : Int64 = 0_i64
      property checksum_ns : Int64 = 0_i64
      property checksum_calls : Int64 = 0_i64
      property checksum_bytes : Int64 = 0_i64
      property direct_decode_calls : Int64 = 0_i64
      property direct_decode_bytes : Int64 = 0_i64
      property slice_copy_ns : Int64 = 0_i64
      property slice_copy_calls : Int64 = 0_i64
      property slice_copy_bytes : Int64 = 0_i64
      property offset_ns : Int64 = 0_i64
      property offset_calls : Int64 = 0_i64
      property offset_bytes : Int64 = 0_i64
      property null_ns : Int64 = 0_i64
      property null_calls : Int64 = 0_i64
      property null_bytes : Int64 = 0_i64
      property physical_ns : Int64 = 0_i64
      property physical_calls : Int64 = 0_i64
      property physical_bytes : Int64 = 0_i64
    end

    @@current : Counters? = nil

    def self.start : Nil
      @@current = Counters.new
    end

    def self.current? : Counters?
      @@current
    end

    def self.finish : String
      counters = @@current || raise "profile not started"
      @@current = nil
      {
        mapping_ns:            counters.mapping_ns,
        mapping_calls:         counters.mapping_calls,
        storage_ns:            counters.storage_ns,
        storage_calls:         counters.storage_calls,
        lz4_ns:                counters.lz4_ns,
        lz4_calls:             counters.lz4_calls,
        disjoint_padded_calls: counters.disjoint_padded_calls,
        lz4_bytes:             counters.lz4_bytes,
        checksum_ns:           counters.checksum_ns,
        checksum_calls:        counters.checksum_calls,
        checksum_bytes:        counters.checksum_bytes,
        direct_decode_calls:   counters.direct_decode_calls,
        direct_decode_bytes:   counters.direct_decode_bytes,
        slice_copy_ns:         counters.slice_copy_ns,
        slice_copy_calls:      counters.slice_copy_calls,
        slice_copy_bytes:      counters.slice_copy_bytes,
        offset_ns:             counters.offset_ns,
        offset_calls:          counters.offset_calls,
        offset_bytes:          counters.offset_bytes,
        null_ns:               counters.null_ns,
        null_calls:            counters.null_calls,
        null_bytes:            counters.null_bytes,
        physical_ns:           counters.physical_ns,
        physical_calls:        counters.physical_calls,
        physical_bytes:        counters.physical_bytes,
      }.to_json
    end

    def self.elapsed(start : Time::Instant) : Int64
      (Time.instant - start).total_nanoseconds.to_i64
    end
  end
end

require "./mapping"
require "./query_request"

module CrystalClick
  # One row of system.processors_profile_log on the queried node.
  record ProcessorSample,
    node : String, query_id : String, event_us : Int64,
    id : UInt64, parent_ids : Array(UInt64), name : String, plan_step : UInt64,
    elapsed_us : UInt64, input_wait_elapsed_us : UInt64, output_wait_elapsed_us : UInt64,
    input_rows : UInt64, input_bytes : UInt64, output_rows : UInt64, output_bytes : UInt64

  # Memory values are snapshots. ProfileEvent counters in query_metric_log
  # are interval deltas, and missing intervals cannot be recovered by summing.
  record MetricSample,
    node : String, query_id : String, event_us : Int64,
    memory_usage : UInt64, peak_memory_usage : UInt64,
    selected_rows_delta : UInt64, selected_bytes_delta : UInt64

  # A bounded collection of processor-log samples and their parent references.
  # Durations are sums across processors, which can overlap in wall time.
  class ProcessorProfile
    MAX_SAMPLES           = 10_000_u64
    MAX_PARENT_REFERENCES =    100_000

    # A processor ID is scoped by node and query ID.
    alias ScopedId = Tuple(String, String, UInt64)

    @missing_parents : Array(ScopedId)
    @duplicates : Array(ScopedId)

    # These are sums of reported processor durations. Parallel processors can
    # overlap, so none of these sums is query wall time or CPU time. Values
    # are unknown for absent, duplicate, or mixed-scope samples.
    getter elapsed_us : UInt128?
    getter input_wait_elapsed_us : UInt128?
    getter output_wait_elapsed_us : UInt128?

    # Build a parameterized local-node processor-log query. The time window
    # is half-open in Unix microseconds and limit must be at most MAX_SAMPLES.
    def self.processor_request(query_id : String, from_us : Int64, until_us : Int64, limit : UInt64) : QueryRequest
      validate(query_id, from_us, until_us, limit)
      QueryRequest.new(<<-SQL, {query_id: query_id, from_us: from_us, until_us: until_us, limit: limit})
        SELECT CAST(hostname AS String) AS node, query_id,
               toUnixTimestamp64Micro(event_time_microseconds) AS event_us,
               id, parent_ids, CAST(name AS String) AS name, plan_step,
               elapsed_us, input_wait_elapsed_us, output_wait_elapsed_us,
               input_rows, input_bytes, output_rows, output_bytes
        FROM system.processors_profile_log
        WHERE hostname = FQDN() AND query_id = {query_id:String} AND initial_query_id = query_id
          AND event_time_microseconds >= fromUnixTimestamp64Micro({from_us:Int64}, 'UTC')
          AND event_time_microseconds < fromUnixTimestamp64Micro({until_us:Int64}, 'UTC')
        ORDER BY event_time_microseconds, id
        LIMIT {limit:UInt64}
        SQL
    end

    # Build a parameterized local-node metric-log query over the same
    # half-open microsecond window. Selected-row and byte counters are deltas.
    def self.metric_request(query_id : String, from_us : Int64, until_us : Int64, limit : UInt64) : QueryRequest
      validate(query_id, from_us, until_us, limit)
      QueryRequest.new(<<-SQL, {query_id: query_id, from_us: from_us, until_us: until_us, limit: limit})
        SELECT CAST(hostname AS String) AS node, query_id,
               toUnixTimestamp64Micro(event_time_microseconds) AS event_us,
               memory_usage, peak_memory_usage,
               ProfileEvent_SelectedRows AS selected_rows_delta,
               ProfileEvent_SelectedBytes AS selected_bytes_delta
        FROM system.query_metric_log
        WHERE hostname = FQDN() AND query_id = {query_id:String}
          AND event_time_microseconds >= fromUnixTimestamp64Micro({from_us:Int64}, 'UTC')
          AND event_time_microseconds < fromUnixTimestamp64Micro({until_us:Int64}, 'UTC')
        ORDER BY event_time_microseconds
        LIMIT {limit:UInt64}
        SQL
    end

    private def self.validate(query_id : String, from_us : Int64, until_us : Int64, limit : UInt64) : Nil
      raise ArgumentError.new("empty query id") if query_id.empty?
      raise ArgumentError.new("invalid time range") unless from_us < until_us
      raise ArgumentError.new("invalid sample limit") unless 1_u64 <= limit <= MAX_SAMPLES
    end

    # Copy samples and derive scoped duplicate and missing-parent IDs. Reject
    # excessive samples or references. Mixed scopes or duplicates make the
    # duration totals unknown.
    def initialize(processors : Array(ProcessorSample))
      raise ArgumentError.new("too many processor samples") if processors.size > MAX_SAMPLES
      @processors = [] of ProcessorSample
      ids = Set(ScopedId).new
      duplicate_set = Set(ScopedId).new
      scopes = Set(Tuple(String, String)).new
      references = 0_i64
      processors.each do |p|
        references += p.parent_ids.size
        raise ArgumentError.new("too many parent references") if references > MAX_PARENT_REFERENCES
        @processors << p.copy_with(parent_ids: p.parent_ids.dup)
        scopes << {p.node, p.query_id}
        key = {p.node, p.query_id, p.id}
        duplicate_set << key unless ids.add?(key)
      end
      missing = Set(ScopedId).new
      @processors.each do |p|
        p.parent_ids.each do |id|
          key = {p.node, p.query_id, id}
          missing << key unless ids.includes?(key)
        end
      end
      @missing_parents = missing.to_a.sort
      @duplicates = duplicate_set.to_a.sort
      # Duplicate IDs make attribution ambiguous. Preserve the rows and
      # references, but do not select one record or double count the duration.
      if @duplicates.empty? && scopes.size == 1
        @elapsed_us = @processors.sum(0_u128) { |p| p.elapsed_us.to_u128 }
        @input_wait_elapsed_us = @processors.sum(0_u128) { |p| p.input_wait_elapsed_us.to_u128 }
        @output_wait_elapsed_us = @processors.sum(0_u128) { |p| p.output_wait_elapsed_us.to_u128 }
      else
        @elapsed_us = @input_wait_elapsed_us = @output_wait_elapsed_us = nil
      end
    end

    # Return detached copies so a caller cannot invalidate the derived graph.
    def processors : Array(ProcessorSample)
      @processors.map { |p| p.copy_with(parent_ids: p.parent_ids.dup) }
    end

    # Return sorted parent IDs absent from the supplied samples. Absence does
    # not prove the parent did not run.
    def missing_parents : Array(ScopedId)
      @missing_parents.dup
    end

    # Return sorted IDs that occur more than once in the same scope.
    def duplicates : Array(ScopedId)
      @duplicates.dup
    end

    # Unscoped conveniences. Use missing_parents and duplicates when combining
    # observations from different nodes or attempts.
    def missing_parent_ids : Array(UInt64)
      @missing_parents.map(&.[2]).uniq.sort
    end

    # Return distinct duplicate numeric IDs, discarding node and query scope.
    def duplicate_ids : Array(UInt64)
      @duplicates.map(&.[2]).uniq.sort
    end
  end
end

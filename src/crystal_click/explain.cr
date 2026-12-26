module CrystalClick
  # :nodoc:
  struct ExplainOptions
    getter kind : Symbol
    getter format : Symbol
    getter settings : Native::DiagnosticSettings
    getter max_bytes : Int32

    def initialize(@kind = :plan, @format = :text, indexes : Bool = false,
                   requires_session : Bool = false, @max_bytes = 1_048_576)
      raise ArgumentError.new("session context unavailable on a separate connection") if requires_session
      raise ArgumentError.new("invalid artifact budget") unless 1 <= @max_bytes <= 1_048_576
      raise ArgumentError.new("indexes require PLAN") if indexes && @kind != :plan
      @settings = indexes ? Native::DiagnosticSettings::IndexDetails : Native::DiagnosticSettings::None
      prefix
    end

    def prefix : String
      case {@kind, @format}
      when {:plan, :text}
        @settings.index_details? ? "EXPLAIN PLAN indexes=1 " : "EXPLAIN PLAN "
      when {:plan, :json}
        @settings.index_details? ? "EXPLAIN PLAN json=1, indexes=1 " : "EXPLAIN PLAN json=1 "
      when {:pipeline, :text}
        "EXPLAIN PIPELINE "
      when {:pipeline, :dot}
        "EXPLAIN PIPELINE graph=1, compact=0 "
      else
        raise ArgumentError.new("unsupported EXPLAIN kind or format")
      end
    end
  end

  # Bounded EXPLAIN or recorded plan output. Raw text and graph details can
  # contain SQL expressions. Read status before relying on the graph.
  class PlanArtifact
    # Requested EXPLAIN kind, or :recorded for a historical plan.
    getter kind : Symbol
    # Output representation, such as :text, :json or :dot.
    getter format : Symbol
    # Original bounded output. It can contain SQL expressions.
    getter raw : String
    # Validated JSON graph, absent for other formats or invalid output.
    getter graph : PlanGraph?
    # True when the output exceeded the artifact budget.
    getter? truncated : Bool
    # True when a capture attached to the source request was omitted from
    # this fresh EXPLAIN.
    getter? capture_omitted : Bool
    # Settings requested specifically for the EXPLAIN operation.
    getter overrides : Array(Tuple(String, String))

    # :nodoc:
    def initialize(@kind, @format, @raw, @truncated, @capture_omitted = false,
                   @overrides = [] of Tuple(String, String))
      return if @truncated || @format != :json
      begin
        @graph = @kind == :recorded ? PlanGraph.recorded(@raw) : PlanGraph.fresh(@raw)
      rescue PlanGraph::Invalid
        # Keep the bounded original on output/schema drift.
        @graph = nil
      end
    end

    # Report Truncated for incomplete output and RawOnly when JSON could not
    # be validated as a supported graph. Text and DOT need no graph.
    def status : DiagnosticStatus
      return DiagnosticStatus::Truncated if @truncated
      return DiagnosticStatus::RawOnly if @format == :json && !@graph
      DiagnosticStatus::Present
    end

    # Show the plan kind, format and status without the raw output.
    def inspect(io : IO) : Nil
      io << "CrystalClick::PlanArtifact(" << kind << ", " << format << ", " << status << ")"
    end
  end

  class Client
    # Requests a fresh plan on a separate, direct connection. Use
    # `inspector(attempt)` for a routed client. The artifact describes a new
    # planning request, with no guarantee of matching an earlier execution.
    def explain(sql : Source, *, timeout : Time::Span = 3.seconds, **options) : Diagnostic(PlanArtifact)
      inspector(timeout: timeout) { |observer| observer.explain(sql, **options) }
    end

    # :nodoc:
    def fresh_plan(request : QueryRequest, options : ExplainOptions, scope : InspectionScope) : Diagnostic(PlanArtifact)
      request.check_diagnostic!
      if options.settings.index_details? && request.sql.matches?(/\b(use_query_condition_cache|use_skip_indexes_on_data_read)\b/i)
        raise ArgumentError.new("conflicting index settings")
      end
      bytes = IO::Memory.new
      state, _ = prepare(request)
      lines = 0
      run(state, request, explain: options) do |batch|
        batch.each_row do |row|
          line = row.get(0, String)
          if lines >= 8192 || (lines > 0 && bytes.size == options.max_bytes)
            raise Native::LimitError.new("EXPLAIN artifact limit exceeded")
          end
          bytes << '\n' if lines > 0
          available = options.max_bytes - bytes.size
          bytes.write(line.to_slice[0, Math.min(available, line.bytesize)])
          if line.bytesize > available
            raise Native::LimitError.new("EXPLAIN artifact limit exceeded")
          end
          lines += 1
        end
      end
      outcome = state.await
      failed = DiagnosticStatus.failure(outcome) unless outcome.succeeded?
      artifact = PlanArtifact.new(options.kind, options.format, bytes.to_s, !!failed,
        !request.capture.nil?, options.settings.pairs) if !failed || failed.truncated?
      status = failed || artifact.not_nil!.status
      Diagnostic(PlanArtifact).new(:explain, status, scope, diagnostic: outcome.attempt?,
        value: artifact, server_code: outcome.error.as?(ServerError).try(&.code))
    end
  end

  class Inspector
    # Plan a fresh SELECT on this Inspector's endpoint. Use `kind: :pipeline`
    # for pipeline structure. This diagnostic cannot describe measured work
    # or reconstruct the settings of a previous session.
    def explain(sql : Client::Source, **options) : Diagnostic(PlanArtifact)
      request = sql.is_a?(String) ? QueryRequest.new(sql) : sql
      @db.fresh_plan(request, ExplainOptions.new(**options), @scope)
    end
  end
end

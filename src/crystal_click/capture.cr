module CrystalClick
  enum CaptureMode
    Off
    BestEffort
    Required
  end

  class CaptureError < Error
  end

  # Short-lived, endpoint-specific negotiation for a single request.
  # No settings are changed on either session.
  class Capture
    getter scope : InspectionScope
    getter server : Native::ServerInfo?
    getter flags : Native::DiagnosticSettings
    @created = Time.instant

    # :nodoc:
    def initialize(@scope, @server, @flags, @gaps : Hash(Symbol, DiagnosticStatus))
    end

    def settings : Array(Tuple(String, String))
      @flags.pairs
    end

    def gaps : Hash(Symbol, DiagnosticStatus)
      @gaps.dup
    end

    def for_dispatch(attempt : AttemptRef) : Native::DiagnosticSettings
      unless @scope.matches?(attempt) && (!@server || @server == attempt.server) && Time.instant - @created < 30.seconds
        raise CaptureError.new("capture context changed or expired, negotiate again")
      end
      @flags
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::Capture(" << @flags << ")"
    end
  end

  class Inspector
    private record Setting, name : String, readonly : UInt8
    private record ColumnProbe, available : UInt64

    private def plan_column(target, deadline, server)
      request = QueryRequest.new("SELECT count() AS available FROM system.columns " \
                                 "WHERE database = 'system' AND table = 'query_log' AND name = 'query_plan'")
      result = fetch(:columns, request, ColumnProbe, 1, target, deadline, server)
      result.value.try(&.first?).try(&.available) == 1 ? DiagnosticStatus::Present : (result.status.present? ? DiagnosticStatus::Unavailable : result.status)
    end

    # Preflight the requested logging features and return a request for later
    # dispatch on the matching endpoint. The preflight never runs the target
    # SELECT. A required feature fails early if unavailable. Inspect the
    # capture gaps for best-effort features and read history after publication.
    def capture(sql : Client::Source, *, plan : CaptureMode = :off, processors : CaptureMode = :off,
                metrics : CaptureMode = :off) : QueryRequest
      request = sql.is_a?(String) ? QueryRequest.new(sql) : sql
      request.check_diagnostic!
      if request.capture || request.sql.matches?(/\b(log_queries|log_query_plans|log_processors_profiles|query_metric_log_interval)\b/i)
        raise ArgumentError.new("conflicting capture settings")
      end
      raise ArgumentError.new("no capture requested") if plan.off? && processors.off? && metrics.off?

      deadline = Time.instant + @timeout
      probe = QueryRequest.new("SELECT toString(name) AS name, toUInt8(readonly) AS readonly FROM system.settings " \
                               "WHERE name IN ('log_queries', 'log_query_plans', 'log_processors_profiles', 'query_metric_log_interval') LIMIT 5")
      result = fetch(:settings, probe, Setting, 5, nil, deadline)
      server = result.diagnostic.try(&.server)
      available = result.value.try(&.to_h { |row| {row.name, row.readonly} }) || {} of String => UInt8
      flags = Native::DiagnosticSettings::None
      gaps = {} of Symbol => DiagnosticStatus
      {
        {:plan, plan, "log_query_plans", Native::DiagnosticSettings::LogQueryPlans},
        {:processors, processors, "log_processors_profiles", Native::DiagnosticSettings::LogProcessors},
        {:metrics, metrics, "query_metric_log_interval", Native::DiagnosticSettings::SampleMetrics},
      }.each do |feature, mode, setting, flag|
        next if mode.off?
        status = result.status
        if status.present?
          if !available.has_key?("log_queries") || !available.has_key?(setting)
            status = DiagnosticStatus::Unavailable
          elsif available["log_queries"] != 0 || available[setting] != 0
            status = DiagnosticStatus::Denied
          elsif feature == :plan
            status = plan_column(nil, deadline, server)
          end
        end
        if status.present?
          flags |= flag | Native::DiagnosticSettings::LogQueries
        elsif mode.required?
          raise CaptureError.new("required #{feature} capture failed preflight (#{status})")
        else
          gaps[feature] = status
        end
      end
      request.with_capture(Capture.new(@scope, server, flags, gaps))
    end
  end
end

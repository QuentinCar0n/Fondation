import Foundation

// T3 Settings > Diagnostics : « Trace Diagnostics » (spans enregistrés par le daemon dans
// logs/server.trace.ndjson) et « OpenTelemetry export » (endpoints OTLP HTTP, Test, Save).

public struct OtlpEndpointState: Codable, Sendable, Equatable {
    public let url: String?
    /// "environment" | "settings"
    public let source: String?
    public let variable: String?
    public let enabled: Bool
}

public struct ObservabilitySettingsDTO: Codable, Sendable, Equatable {
    public var otlpTracesUrl: String
    public var otlpMetricsUrl: String
    public var otlpLogsUrl: String
    enum CodingKeys: String, CodingKey {
        case otlpTracesUrl = "otlp_traces_url"
        case otlpMetricsUrl = "otlp_metrics_url"
        case otlpLogsUrl = "otlp_logs_url"
    }
    public init(otlpTracesUrl: String = "", otlpMetricsUrl: String = "", otlpLogsUrl: String = "") {
        self.otlpTracesUrl = otlpTracesUrl; self.otlpMetricsUrl = otlpMetricsUrl; self.otlpLogsUrl = otlpLogsUrl
    }
}

public struct ObservabilityState: Codable, Sendable, Equatable {
    public let logsDirectoryPath: String
    public let traceFilePath: String
    public let localTracingEnabled: Bool
    public let slowSpanThresholdMs: Int
    public let traces: OtlpEndpointState
    public let metrics: OtlpEndpointState
    public let logs: OtlpEndpointState
    public let settings: ObservabilitySettingsDTO
    enum CodingKeys: String, CodingKey {
        case traces, metrics, logs, settings
        case logsDirectoryPath = "logs_directory_path"
        case traceFilePath = "trace_file_path"
        case localTracingEnabled = "local_tracing_enabled"
        case slowSpanThresholdMs = "slow_span_threshold_ms"
    }
}

public struct TraceSpanSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let count: Int
    public let failureCount: Int
    public let averageDurationMs: Double
    public let maxDurationMs: Double
    enum CodingKeys: String, CodingKey {
        case name, count
        case failureCount = "failure_count"
        case averageDurationMs = "average_duration_ms"
        case maxDurationMs = "max_duration_ms"
    }
}

public struct TraceFailure: Codable, Sendable, Equatable, Identifiable {
    public var id: String { spanId + cause }
    public let name: String
    public let cause: String
    public let durationMs: Double?
    public let endedAt: String?
    public let count: Int?
    public let lastSeenAt: String?
    public let traceId: String
    public let spanId: String
    enum CodingKeys: String, CodingKey {
        case name, cause, count
        case durationMs = "duration_ms"
        case endedAt = "ended_at"
        case lastSeenAt = "last_seen_at"
        case traceId = "trace_id"
        case spanId = "span_id"
    }
}

public struct TraceOccurrence: Codable, Sendable, Equatable, Identifiable {
    public var id: String { spanId }
    public let name: String
    public let durationMs: Double
    public let endedAt: String
    public let traceId: String
    public let spanId: String
    enum CodingKeys: String, CodingKey {
        case name
        case durationMs = "duration_ms"
        case endedAt = "ended_at"
        case traceId = "trace_id"
        case spanId = "span_id"
    }
}

public struct TraceLogEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String { seenAt + spanId + message.prefix(24) }
    public let spanName: String
    public let level: String
    public let message: String
    public let seenAt: String
    public let traceId: String
    public let spanId: String
    enum CodingKeys: String, CodingKey {
        case level, message
        case spanName = "span_name"
        case seenAt = "seen_at"
        case traceId = "trace_id"
        case spanId = "span_id"
    }
}

public struct TraceDiagnosticsError: Codable, Sendable, Equatable {
    public let kind: String
    public let message: String
}

public struct TraceDiagnostics: Codable, Sendable, Equatable {
    public let traceFilePath: String
    public let recordCount: Int
    public let parseErrorCount: Int
    public let failureCount: Int
    public let slowSpanThresholdMs: Int
    public let slowSpanCount: Int
    public let logLevelCounts: [String: Int]
    public let topSpansByCount: [TraceSpanSummary]
    public let slowestSpans: [TraceOccurrence]
    public let commonFailures: [TraceFailure]
    public let latestFailures: [TraceFailure]
    public let latestWarningAndErrorLogs: [TraceLogEvent]
    public let error: TraceDiagnosticsError?
    enum CodingKeys: String, CodingKey {
        case error
        case traceFilePath = "trace_file_path"
        case recordCount = "record_count"
        case parseErrorCount = "parse_error_count"
        case failureCount = "failure_count"
        case slowSpanThresholdMs = "slow_span_threshold_ms"
        case slowSpanCount = "slow_span_count"
        case logLevelCounts = "log_level_counts"
        case topSpansByCount = "top_spans_by_count"
        case slowestSpans = "slowest_spans"
        case commonFailures = "common_failures"
        case latestFailures = "latest_failures"
        case latestWarningAndErrorLogs = "latest_warning_and_error_logs"
    }
}

/// Résultat du bouton « Test » (T3 `OtlpEndpointCheckResult`).
public enum OtlpCheckResult: Sendable, Equatable {
    case accepted(latencyMs: Double)
    case rejected(status: Int)
    case unreachable(timedOut: Bool)
    case invalid(String)
}

@MainActor
public extension FondationStoreViewModel {
    private func observabilityRequest(_ path: String, method: String = "GET", body: Data? = nil) async -> (Data, Int)? {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 20
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (d, resp) = try? await DaemonClient.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        return (d, http.statusCode)
    }

    func fetchObservability() async -> ObservabilityState? {
        guard let (d, code) = await observabilityRequest("api/observability"), code == 200 else { return nil }
        return try? JSONDecoder().decode(ObservabilityState.self, from: d)
    }

    func fetchTraceDiagnostics() async -> TraceDiagnostics? {
        guard let (d, code) = await observabilityRequest("api/diagnostics/traces"), code == 200 else { return nil }
        return try? JSONDecoder().decode(TraceDiagnostics.self, from: d)
    }

    /// Enregistre les endpoints. Renvoie nil, ou le message d'erreur du daemon.
    func saveObservabilitySettings(_ s: ObservabilitySettingsDTO) async -> String? {
        guard let body = try? JSONEncoder().encode(s),
              let (d, code) = await observabilityRequest("api/observability/settings", method: "PUT", body: body) else {
            return "Could not save the settings."
        }
        if code == 200 { return nil }
        let obj = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        return obj["detail"] as? String ?? "Could not save the settings."
    }

    func checkOtlpEndpoint(signal: String, url: String) async -> OtlpCheckResult {
        let body = try? JSONSerialization.data(withJSONObject: ["signal": signal, "url": url])
        guard let (d, code) = await observabilityRequest("api/observability/check", method: "POST", body: body),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return .unreachable(timedOut: false)
        }
        if code != 200 { return .invalid(obj["detail"] as? String ?? "") }
        switch obj["_tag"] as? String {
        case "Accepted": return .accepted(latencyMs: obj["latency_ms"] as? Double ?? 0)
        case "Rejected": return .rejected(status: obj["status"] as? Int ?? 0)
        default: return .unreachable(timedOut: obj["timed_out"] as? Bool ?? false)
        }
    }
}

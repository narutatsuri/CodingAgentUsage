import Foundation

/// Reads the same OAuth credential Claude Code stores in the login keychain and
/// calls the endpoint that backs `/usage`.
enum ClaudeClient {
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static func fetch(auth: ClaudeAuth = ClaudeAuth(),
                      send: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }) async -> ProviderSnapshot {
        var snap = ProviderSnapshot()
        do {
            let token = try await auth.token()
            var req = URLRequest(url: usageURL)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            req.timeoutInterval = 15

            var (data, resp) = try await send(req)
            if (resp as? HTTPURLResponse)?.statusCode == 401 {
                let renewed = try await auth.token(rejected: token)
                req.setValue("Bearer \(renewed)", forHTTPHeaderField: "Authorization")
                (data, resp) = try await send(req)
            }
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            if code == 401 {
                throw UsageError.message("Claude login was rejected — run `claude auth login`.")
            }
            if code == 429 {
                snap.isRateLimited = true
                snap.retryAfter = HTTPHint.retryAfter(http)
                throw UsageError.message("Rate limited — backing off.")
            }
            guard code == 200 else { throw UsageError.message("HTTP \(code)") }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw UsageError.message("Bad response.")
            }

            snap.meters = parseMeters(json)
            snap.fetchedAt = Date()
            // A renewed login that only this app holds must not go unnoticed.
            if let warning = auth.pending.warning { snap.note = warning }

            if let extra = json["extra_usage"] as? [String: Any],
               extra["is_enabled"] as? Bool == true,
               let util = extra["utilization"] as? Double, snap.note == nil {
                snap.note = "Extra usage \(Fmt.pct(util))"
            }
        } catch let e as UsageError {
            snap.error = e.text
            snap.retryAfter = e.retryAfter ?? snap.retryAfter
            snap.isRateLimited = e.isRateLimited || snap.isRateLimited
        } catch {
            snap.error = error.localizedDescription
        }
        return snap
    }

    /// `limits[]` is the general form — it carries per-model weekly windows that the
    /// flat five_hour/seven_day fields don't. Fall back to the flat fields if absent.
    static func parseMeters(_ json: [String: Any]) -> [Meter] {
        if let limits = json["limits"] as? [[String: Any]], !limits.isEmpty {
            // SwiftUI's ForEach needs unique ids. Two scoped limits can share a
            // label (no display_name), so later repeats get an ordinal suffix:
            // the first keeps the plain id, and ids stay stable across polls.
            var seen: [String: Int] = [:]
            return limits.compactMap { l in
                guard let pct = l["percent"] as? Double else { return nil }
                let kind = l["kind"] as? String ?? "limit"
                var label: String
                switch kind {
                case "session": label = "Session · 5h"
                case "weekly_all": label = "Weekly · all models"
                case "weekly_scoped":
                    let model = ((l["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
                    label = "Weekly · \(model ?? "scoped")"
                default: label = kind.replacingOccurrences(of: "_", with: " ").capitalized
                }
                let base = "claude.\(kind).\(label)"
                seen[base, default: 0] += 1
                let count = seen[base]!
                return Meter(
                    id: count == 1 ? base : "\(base).\(count)",
                    label: label,
                    percent: pct,
                    resetsAt: date(l["resets_at"]),
                    isActive: l["is_active"] as? Bool ?? false
                )
            }
        }

        var out: [Meter] = []
        for (key, label) in [("five_hour", "Session · 5h"), ("seven_day", "Weekly · all models")] {
            if let w = json[key] as? [String: Any], let pct = w["utilization"] as? Double {
                out.append(Meter(id: "claude.\(key)", label: label, percent: pct,
                                 resetsAt: date(w["resets_at"]), isActive: key == "five_hour"))
            }
        }
        return out
    }

    private static func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
}

struct UsageError: Error {
    let text: String
    var retryAfter: TimeInterval?
    var isRateLimited = false
    static func message(_ s: String) -> UsageError { UsageError(text: s) }
}

import Foundation

/// Let agy own login/refresh and quota discovery. Its built-in /usage command
/// returns structured quota groups without starting a conversation or model turn.
enum AgyClient {
    struct CommandResult {
        var output: Data
        var status: Int32
        var timedOut = false
    }

    static func executable(in home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           path: String = ProcessInfo.processInfo.environment["PATH"] ?? "") -> URL? {
        let candidates = [home.appendingPathComponent(".local/bin/agy").path,
                          "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            + path.split(separator: ":").map { String($0) + "/agy" }
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }

    static func fetch(
        run: () async throws -> CommandResult = { try await runUsage() }
    ) async -> ProviderSnapshot {
        do {
            let result = try await run()
            guard !result.timedOut else {
                throw UsageError.message("Gemini usage timed out — will retry automatically.")
            }
            return try parse(result.output, status: result.status)
        } catch let error as UsageError {
            return ProviderSnapshot(error: error.text, retryAfter: error.retryAfter,
                                    isRateLimited: error.isRateLimited)
        } catch {
            return ProviderSnapshot(error: "Could not read Gemini usage — check `agy /usage`.")
        }
    }

    static func isGeminiGroup(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "gemini" || name.hasPrefix("gemini ") || name.hasPrefix("gemini-")
    }

    static func parse(_ data: Data, status: Int32 = 0, now: Date = Date()) throws -> ProviderSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.message("Unexpected agy usage response — update `agy`.")
        }
        guard status == 0, root["status"] as? String == "SUCCESS" else {
            // Don't show the raw CLI error: it can contain account/project details.
            let detail = ((root["error"] as? String ?? "") + " "
                          + (root["response"] as? String ?? "")).lowercased()
            if detail.contains("429") || detail.contains("rate limit") || detail.contains("too many requests") {
                throw UsageError(text: "Gemini usage rate limited — backing off.", isRateLimited: true)
            }
            if detail.contains("login") || detail.contains("auth") || detail.contains("sign in") {
                throw UsageError.message("Sign in with `agy` to read Gemini usage.")
            }
            throw UsageError.message("Gemini usage unavailable — check `agy /usage`.")
        }
        // Require the command payload rather than mistaking inference token counts
        // (the top-level usage object) or a prose response for account quota.
        guard let command = root["command"] as? [String: Any],
              ["usage", "quota"].contains(command["name"] as? String ?? ""),
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else {
            throw UsageError.message("agy did not report structured quotas — update `agy`.")
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        for (groupIndex, group) in groups.enumerated() {
            guard let name = group["name"] as? String, isGeminiGroup(name),
                  let buckets = group["buckets"] as? [[String: Any]] else { continue }
            let shortName = name.replacingOccurrences(of: " models", with: "",
                                                       options: [.caseInsensitive, .anchored, .backwards])
            for (bucketIndex, bucket) in buckets.enumerated() {
                guard bucket["disabled"] as? Bool != true,
                      let fraction = bucket["remaining_fraction"] as? Double,
                      fraction.isFinite, (0...1).contains(fraction) else { continue }
                let window = bucket["window"] as? String ?? ""
                let label: String
                switch window {
                case "weekly": label = "Weekly"
                case "daily": label = "Daily"
                case "five_hour", "5h": label = "Session · 5h"
                case "": label = "Quota"
                default: label = window.replacingOccurrences(of: "_", with: " ").capitalized
                }
                let reset = (bucket["reset_time"] as? String).flatMap {
                    fractional.date(from: $0) ?? plain.date(from: $0)
                }
                let id = bucket["id"] as? String ?? "\(bucketIndex)"
                snapshot.meters.append(Meter(id: "agy.\(groupIndex).\(id)", label: "\(shortName) · \(label)",
                                             percent: (1 - fraction) * 100, resetsAt: reset,
                                             isActive: true))
            }
        }
        guard !snapshot.meters.isEmpty else {
            throw UsageError.message("No Gemini quota percentages reported for this account.")
        }
        return snapshot
    }

    static func runUsage() async throws -> CommandResult {
        guard let executable = executable() else {
            throw UsageError.message("Install and sign in with `agy` to read Gemini usage.")
        }
        // Process and pipe reads stay off the main actor. Drain output while the
        // child runs, discard stderr, and give startup/auth a bounded 30 seconds.
        return try await Task.detached {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["-p", "/usage", "--output-format", "json"]
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let finished = DispatchSemaphore(value: 0)
            let timeout = DispatchWorkItem {
                if finished.wait(timeout: .now() + 30) == .timedOut, process.isRunning {
                    process.terminate()
                    // A stuck CLI must not strand the scheduler or its pipe reader.
                    if finished.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
            }
            DispatchQueue.global(qos: .utility).async(execute: timeout)
            let began = Date()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            finished.signal()
            timeout.cancel()
            return CommandResult(output: output, status: process.terminationStatus,
                                 timedOut: Date().timeIntervalSince(began) >= 30 && process.terminationReason == .uncaughtSignal)
        }.value
    }
}

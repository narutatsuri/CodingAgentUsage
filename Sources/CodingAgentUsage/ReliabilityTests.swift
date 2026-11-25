import Foundation

enum ReliabilityTests {
    @MainActor
    static func run() async -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL")  \(name)")
            if !ok { failures += 1 }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func response(_ code: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: ClaudeClient.usageURL, statusCode: code,
                            httpVersion: nil, headerFields: headers)!
        }
        check("429 without a useful hint waits 15 minutes, then increases",
              Schedule.backoff(failures: 1, retryAfter: 0, rateLimited: true) == 900
              && Schedule.backoff(failures: 2, retryAfter: nil, rateLimited: true) == 1800)
        check("server waits longer than the local cap are preserved",
              Schedule.backoff(failures: 1, retryAfter: 86400, rateLimited: true) == 86400)
        check("a short server hint cannot reset exponential backoff",
              Schedule.backoff(failures: 3, retryAfter: 1, rateLimited: true) == 3600)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        check("HTTP-date Retry-After is honored",
              HTTPHint.retryAfter(response(429, headers: ["Retry-After": formatter.string(from: now.addingTimeInterval(7200))]), now: now) == 7200)
        check("zero, invalid and nonfinite Retry-After are ignored",
              ["0", "-1", "garbage", "inf", "nan"].allSatisfy {
                  HTTPHint.retryAfter(response(429, headers: ["Retry-After": $0]), now: now) == nil
              })

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cau-tests-\(UUID())")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockDirectory = directory.appendingPathComponent("claude")
        try! FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
        do {
            let lock = try ClaudeRefreshLock(directory: lockDirectory)
            check("refresh holds both Claude lock directories", lock.isOwned
                  && FileManager.default.fileExists(atPath: lockDirectory.path + ".lock"))
            do {
                _ = try ClaudeRefreshLock(directory: lockDirectory)
                check("another refresh cannot take the lock", false)
            } catch { check("another refresh cannot take the lock", lock.isOwned) }
            lock.release()
            let again = try ClaudeRefreshLock(directory: lockDirectory)
            check("released locks can be acquired again", again.isOwned)
            again.release()
            let abandoned = lockDirectory.appendingPathComponent(".oauth_refresh.lock")
            try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: abandoned.path)
            let recovered = try ClaudeRefreshLock(directory: lockDirectory)
            check("a crash's abandoned lock can be recovered", recovered.isOwned)
            recovered.release()
        } catch { check("refresh lock setup", false) }

        func credentials(expiry: Date, refresh: Bool = true) -> ClaudeCredentials {
            var oauth: [String: Any] = ["accessToken": "old-access", "expiresAt": expiry.timeIntervalSince1970 * 1000,
                                        "scopes": ["user:profile"], "subscriptionType": "max", "unknown": "keep"]
            if refresh { oauth["refreshToken"] = "old-refresh" }
            return try! ClaudeCredentials(data: JSONSerialization.data(withJSONObject: [
                "claudeAiOauth": oauth, "otherCredential": ["unchanged": true]
            ]))
        }
        let renewal = Data(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":28800,"scope":"user:profile","refresh_token_expires_in":604800}"#.utf8)
        var stored = credentials(expiry: now.addingTimeInterval(3600))
        var authRequests = 0, writes = 0
        var auth = ClaudeAuth(read: { stored }, write: { stored = $0; writes += 1 },
                              lock: { try ClaudeRefreshLock(directory: lockDirectory) },
                              send: { request in
            authRequests += 1
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            check("refresh uses the existing grant and official token endpoint",
                  request.url?.absoluteString == "https://platform.claude.com/v1/oauth/token"
                  && request.httpMethod == "POST" && body["refresh_token"] as? String == "old-refresh")
            return (renewal, response(200))
        }, now: { now })
        do {
            let token = try await auth.token()
            check("valid credentials do no refresh I/O", token == "old-access" && authRequests == 0 && writes == 0)
            stored = credentials(expiry: now.addingTimeInterval(-1))
            let renewed = try await auth.token()
            check("expired token refreshes and persists the rotated pair",
                  renewed == "new-access" && stored.refreshToken == "new-refresh" && authRequests == 1 && writes == 1)
            check("refresh preserves unrelated metadata and uses millisecond expiry",
                  stored.oauth["unknown"] as? String == "keep"
                  && stored.root["otherCredential"] != nil
                  && stored.oauth["expiresAt"] as? Double == (now.timeIntervalSince1970 + 28800) * 1000)
            _ = try await auth.token()
            check("a second fetch reuses the saved token", authRequests == 1)
            check("refresh starts five minutes before expiry",
                  credentials(expiry: now.addingTimeInterval(240)).needsRefresh(at: now))
        } catch { check("automatic refresh succeeds", false) }

        stored = credentials(expiry: now.addingTimeInterval(-1), refresh: false)
        do { _ = try await auth.token(); check("missing refresh token requests login", false) }
        catch { check("missing refresh token requests login without a network request", authRequests == 1) }

        stored = credentials(expiry: now.addingTimeInterval(3600))
        var usageRequests = 0
        let recovered = await ClaudeClient.fetch(auth: auth, send: { request in
            usageRequests += 1
            if usageRequests == 1 { return (Data(), response(401)) }
            check("401 retry uses the renewed token", request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access")
            return (Data(#"{"five_hour":{"utilization":12}}"#.utf8), response(200))
        })
        check("401 is refreshed and retried once", recovered.error == nil && usageRequests == 2 && authRequests == 2)
        stored = credentials(expiry: now.addingTimeInterval(3600))
        usageRequests = 0
        let rejected = await ClaudeClient.fetch(auth: auth, send: { _ in
            usageRequests += 1
            return (Data(), response(401))
        })
        check("persistent 401 cannot create a refresh loop", rejected.error != nil && usageRequests == 2 && authRequests == 3)

        let before429 = authRequests
        let limited = await ClaudeClient.fetch(auth: auth, send: { _ in (Data(), response(429, headers: ["Retry-After": "7200"])) })
        check("usage 429 never refreshes credentials", limited.isRateLimited && limited.retryAfter == 7200 && authRequests == before429)

        stored = credentials(expiry: now.addingTimeInterval(-1))
        let writesBeforeFailure = writes
        auth.send = { _ in (Data(), response(429, headers: ["Retry-After": "3600"])) }
        let refreshLimited = await ClaudeClient.fetch(auth: auth, send: { _ in
            check("failed auth must not call usage", false)
            return (Data(), response(200))
        })
        check("refresh endpoint 429 carries its backoff and keeps credentials",
              refreshLimited.isRateLimited && refreshLimited.retryAfter == 3600 && writes == writesBeforeFailure
              && stored.accessToken == "old-access")
        auth.send = { _ in
            stored = try credentials(expiry: now.addingTimeInterval(3600)).renewed(
                with: Data(#"{"access_token":"concurrent-login","refresh_token":"concurrent-refresh","expires_in":3600}"#.utf8), at: now)
            return (renewal, response(200))
        }
        let concurrent = try? await auth.token()
        check("a concurrent login wins over a pending refresh",
              concurrent == "concurrent-login" && writes == writesBeforeFailure)

        // Exercise the actual store, not just timing helpers. No real endpoints,
        // credentials, login changes or sleeps are used in these tests.
        var instant = now
        var claudeCalls = 0, codexCalls = 0
        let account = CodexAccount(home: directory.appendingPathComponent(".codex"))
        let good = ProviderSnapshot(meters: [Meter(id: "test", label: "Session", percent: 12, resetsAt: nil, isActive: true)], fetchedAt: now)
        var nextClaude = good
        let suite = "local.cau.tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults, clock: { instant }, discover: { [account] },
                               fetchClaude: { claudeCalls += 1; return nextClaude },
                               fetchCodex: { _ in codexCalls += 1; return good }, fetchAgy: { good })
        await store.refreshOnOpen()
        instant = now.addingTimeInterval(601)
        for _ in 0..<20 { await store.refreshOnOpen() }
        check("20 panel opens after ten minutes cost no additional requests", claudeCalls == 1 && codexCalls == 1)
        nextClaude = ProviderSnapshot(error: "Rate limited", retryAfter: 7200, isRateLimited: true)
        await store.manualRefresh()
        check("failed refresh preserves last good values", store.claude.isStale && store.claude.headline?.percent == 12)
        instant = instant.addingTimeInterval(61)
        await store.manualRefresh()
        check("manual refresh cannot break backoff; independent Codex still refreshes",
              claudeCalls == 2 && codexCalls == 3 && store.manualNote?.contains("Claude: retry in") == true)
        await store.manualRefresh()
        check("rapid clicks do not duplicate the last successful request", codexCalls == 3)

        let restarted = UsageStore(defaults: defaults, clock: { instant }, discover: { [account] },
                                   fetchClaude: { claudeCalls += 1; return good },
                                   fetchCodex: { _ in codexCalls += 1; return good }, fetchAgy: { good })
        await restarted.refreshOnOpen()
        await restarted.manualRefresh()
        check("relaunch retains numbers and both cooldowns", claudeCalls == 2 && codexCalls == 3
              && restarted.claude.headline?.percent == 12 && restarted.claude.isStale)
        instant = now.addingTimeInterval(601 + 7201)
        await restarted.refreshOnOpen()
        check("requests resume after cooldown expiry", claudeCalls == 3 && codexCalls == 4 && !restarted.claude.isStale)

        let gate = SnapshotGate()
        var delayedNow = now
        let slow = UsageStore(defaults: nil, clock: { delayedNow }, discover: { [] }, fetchClaude: {
            await gate.fetch()
        }, fetchAgy: { good })
        let first = Task { await slow.refreshOnOpen() }
        for _ in 0..<1000 {
            if gate.calls > 0 { break }
            await Task.yield()
        }
        delayedNow = now.addingTimeInterval(61)
        let second = Task { await slow.refreshOnOpen() }
        let button = Task { await slow.manualRefresh() }
        for _ in 0..<1000 { await Task.yield() }
        check("timer/panel/button share one in-flight fetch", gate.calls == 1 && slow.isRefreshing)
        gate.resolve(good)
        await first.value
        await second.value
        await button.value
        check("in-flight state clears after completion", !slow.isRefreshing)
        return failures
    }
}

@MainActor
private final class SnapshotGate {
    var calls = 0
    var pending: [CheckedContinuation<ProviderSnapshot, Never>] = []

    func fetch() async -> ProviderSnapshot {
        calls += 1
        return await withCheckedContinuation { pending.append($0) }
    }

    func resolve(_ snapshot: ProviderSnapshot) {
        for continuation in pending { continuation.resume(returning: snapshot) }
        pending.removeAll()
    }
}

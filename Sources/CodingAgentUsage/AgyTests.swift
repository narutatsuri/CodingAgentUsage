import AppKit

enum AgyTests {
    @MainActor
    static func run() async -> Int {
        var failures = 0
        func check(_ label: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL")  \(label)")
            if !ok { failures += 1 }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func quota(_ groups: [[String: Any]]) -> Data {
            try! JSONSerialization.data(withJSONObject: [
                "status": "SUCCESS", "num_turns": 0, "usage": ["total_tokens": 0],
                "command": ["name": "usage", "data": ["groups": groups]]
            ])
        }
        let free = quota([
            ["name": "Gemini Models", "buckets": [["id": "gemini-weekly", "window": "weekly",
                "remaining_fraction": 0.8, "reset_time": "2027-01-22T08:00:00Z"]]],
            ["name": "Claude and GPT models", "buckets": [["id": "3p-weekly", "window": "weekly",
                "remaining_fraction": 0.1]]]
        ])
        let paid = quota([
            ["name": "Gemini Models", "buckets": [
                ["id": "session", "window": "5h", "remaining_fraction": 0.75],
                ["id": "weekly", "window": "weekly", "remaining_fraction": 0.25,
                 "reset_time": "2027-01-22T08:00:00.000Z"],
                ["id": "disabled", "window": "daily", "remaining_fraction": 0.0, "disabled": true]]]
        ])
        do {
            let snapshot = try AgyClient.parse(free, now: now)
            check("agy excludes Claude/GPT and reports Gemini percent used and reset time",
                  snapshot.meters.map(\.label) == ["Gemini · Weekly"]
                  && abs((snapshot.headline?.percent ?? 0) - 20) < 0.001
                  && snapshot.headline?.resetsAt != nil && snapshot.fetchedAt == now)
            let upgraded = try AgyClient.parse(paid, now: now)
            check("plan upgrades discover new windows without fixed allowances",
                  upgraded.meters.map(\.percent) == [25, 75]
                  && upgraded.meters[0].label == "Gemini · Session · 5h"
                  && upgraded.meters[1].resetsAt != nil)
        } catch { check("agy quota fixtures parse", false) }
        for (name, data) in [
            ("inference counters cannot masquerade as quota", Data(#"{"status":"SUCCESS","usage":{"total_tokens":100}}"#.utf8)),
            ("malformed percentages do not invent zero usage", quota([["name": "Gemini", "buckets": [["remaining_fraction": 1.5]]]])),
            ("missing Gemini quotas do not fall back to other models", quota([
                ["name": "Claude and GPT models", "buckets": [["remaining_fraction": 0.1]]]
            ]))
        ] {
            do { _ = try AgyClient.parse(data); check(name, false) }
            catch { check(name, true) }
        }
        let limited = await AgyClient.fetch(run: {
            AgyClient.CommandResult(output: Data(#"{"status":"ERROR","error":"HTTP 429 Too Many Requests"}"#.utf8), status: 1)
        })
        check("agy rate limits feed the shared backoff", limited.isRateLimited && limited.error != nil)
        let timedOut = await AgyClient.fetch(run: {
            AgyClient.CommandResult(output: Data(), status: 15, timedOut: true)
        })
        check("a stalled agy command returns an actionable timeout", timedOut.error?.contains("timed out") == true)

        // Exercise agy's scheduling, cache and independence through the real store.
        var instant = now, calls = 0, claudeCalls = 0
        var fresh = try! AgyClient.parse(free, now: now)
        let suite = "local.cau.agy-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults, clock: { instant }, discover: { [] },
                               fetchClaude: { claudeCalls += 1; return ProviderSnapshot(fetchedAt: instant) },
                               fetchAgy: { calls += 1; return fresh })
        await store.refreshOnOpen()
        instant = instant.addingTimeInterval(601)
        for _ in 0..<10 { await store.refreshOnOpen() }
        check("panel opens never add extra agy commands", calls == 1)
        fresh = limited
        await store.manualRefresh()
        check("agy failure preserves last quota readings", calls == 2 && store.agy.isStale
              && store.agy.meters.count == 1 && store.agy.nextRetryAt == instant.addingTimeInterval(900))
        instant = instant.addingTimeInterval(61)
        await store.manualRefresh()
        check("agy backs off while Claude can still refresh", calls == 2 && claudeCalls == 3)

        // Simulate a prior version's cache with a higher non-Gemini reading.
        let cacheKey = "usageCache.v1"
        var cache = try! JSONSerialization.jsonObject(with: defaults.data(forKey: cacheKey)!) as! [String: [String: Any]]
        var snapshot = cache["agy"]!["snapshot"] as! [String: Any]
        var meters = snapshot["meters"] as! [[String: Any]]
        meters.append(["id": "agy.1.3p-weekly", "label": "Claude / GPT · Weekly",
                       "percent": 90, "isActive": true])
        snapshot["meters"] = meters
        cache["agy"]!["snapshot"] = snapshot
        defaults.set(try! JSONSerialization.data(withJSONObject: cache), forKey: cacheKey)

        let restored = UsageStore(defaults: defaults, clock: { instant }, discover: { [] },
                                  fetchClaude: { ProviderSnapshot(fetchedAt: instant) },
                                  fetchAgy: { calls += 1; return try! AgyClient.parse(paid, now: instant) })
        await restored.refreshOnOpen()
        check("legacy agy readings are filtered without resetting the cooldown",
              calls == 2 && restored.agy.meters.map(\.label) == ["Gemini · Weekly"]
              && restored.agy.isStale && restored.agy.nextRetryAt == now.addingTimeInterval(1501)
              && restored.menuBarLabel.hasSuffix(" G20"))
        instant = now.addingTimeInterval(601 + 901)
        await restored.refreshOnOpen()
        check("post-upgrade quotas replace cached free-plan windows", calls == 3
              && restored.agy.meters.map(\.percent) == [25, 75] && !restored.agy.isStale)

        let label = UsageStore.label([("C", 12), ("X", 40), ("G", 0)])
        let old = "C 12%  X 40%"
        let newWidth = (label as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)]).width
        let oldWidth = (old as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)]).width + 18
        check("three compact providers fit in less width than the old two-provider item",
              label == "C12 X40 G0" && newWidth < oldWidth * 0.8)
        check("all providers remain identifiable in the menu bar tooltip",
              restored.menuBarHelp.contains("Claude:") && restored.menuBarHelp.contains("Google · agy:")
              && restored.menuBarHelp.contains("used"))
        return failures
    }
}

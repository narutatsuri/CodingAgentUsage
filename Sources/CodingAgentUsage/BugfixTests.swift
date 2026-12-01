import Foundation

/// Regression checks for the 1.3.2 fixes. Every check here uses fixtures,
/// temp directories and injected fakes: nothing touches the real Keychain item,
/// the network, or the Claude/Codex/agy CLIs.
enum BugfixTests {
    @MainActor
    static func run() async -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failures += 1 }
        }

        // --- meter ids are unique (SwiftUI ForEach) and stable
        let scoped: [String: Any] = ["limits": [
            ["kind": "weekly_scoped", "percent": 10.0],
            ["kind": "weekly_scoped", "percent": 20.0],
            ["kind": "weekly_scoped", "percent": 30.0, "scope": ["model": ["display_name": "Opus"]]],
            ["kind": "session", "percent": 5.0]
        ]]
        let ids = ClaudeClient.parseMeters(scoped).map(\.id)
        check("unnamed scoped limits get distinct meter ids", Set(ids).count == ids.count, "got \(ids)")
        check("meter ids are stable between polls", ClaudeClient.parseMeters(scoped).map(\.id) == ids)

        return failures
    }
}

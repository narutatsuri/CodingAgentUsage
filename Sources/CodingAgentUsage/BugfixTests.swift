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

        // --- a missing ~/.claude is not "Claude is refreshing"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cau-bugfix-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let missing = scratch.appendingPathComponent("home/.claude")
        do {
            let lock = try ClaudeRefreshLock(directory: missing)
            check("refresh lock works when the Claude directory does not exist yet", lock.isOwned)
            lock.release()
        } catch {
            check("refresh lock works when the Claude directory does not exist yet", false,
                  (error as? UsageError)?.text ?? "\(error)")
        }
        let blocked = scratch.appendingPathComponent("file")
        FileManager.default.createFile(atPath: blocked.path, contents: Data())
        do {
            _ = try ClaudeRefreshLock(directory: blocked.appendingPathComponent(".claude"))
            check("an unusable lock path reports a real error, not a pending refresh", false)
        } catch {
            let text = (error as? UsageError)?.text ?? ""
            check("an unusable lock path reports a real error, not a pending refresh",
                  !text.contains("refreshing") && text.contains("Could not lock"), text)
        }

        // --- agy: a background helper holding stdout cannot hang polling
        do {
            let began = Date()
            let result = try await AgyClient.run(URL(fileURLWithPath: "/bin/sh"),
                                                 arguments: ["-c", "sleep 30 & echo $!; echo '{}'"],
                                                 timeout: 5, drainGrace: 1)
            let elapsed = Date().timeIntervalSince(began)
            let lines = String(decoding: result.output, as: UTF8.self).split(separator: "\n")
            if let pid = lines.first.flatMap({ Int32($0) }) { kill(pid, SIGKILL) }
            check("a helper holding agy's stdout does not block the result past the deadline",
                  elapsed < 4 && lines.last == "{}" && result.status == 0 && !result.timedOut,
                  String(format: "returned after %.1fs", elapsed))
        } catch { check("a helper holding agy's stdout does not block the result past the deadline", false, "\(error)") }
        do {
            let began = Date()
            let result = try await AgyClient.run(URL(fileURLWithPath: "/bin/sh"),
                                                 arguments: ["-c", "sleep 30"], timeout: 1, drainGrace: 1)
            let elapsed = Date().timeIntervalSince(began)
            check("a stuck agy is stopped at its deadline and reported as timed out",
                  result.timedOut && elapsed < 5, String(format: "returned after %.1fs", elapsed))
        } catch { check("a stuck agy is stopped at its deadline and reported as timed out", false, "\(error)") }

        // --- non-ASCII credentials come back from `security -w` as hex
        let accented = try! JSONSerialization.data(withJSONObject: [
            "claudeAiOauth": ["accessToken": "tok-é", "refreshToken": "r"], "account": ["name": "Zoë 日本"]
        ])
        let hexOutput = Data((accented.map { String(format: "%02x", $0) }.joined() + "\n").utf8)
        let fromHex = ClaudeKeychain.password(fromSecurityOutput: hexOutput)
        check("a credential printed as hex (non-ASCII bytes) is read back byte-exact",
              fromHex == accented && (try? ClaudeCredentials(data: fromHex))?.accessToken == "tok-é")
        let plain = Data(#"{"claudeAiOauth":{"accessToken":"abc123"}}"#.utf8) + Data("\n".utf8)
        check("a plain-text credential is passed through unchanged",
              ClaudeKeychain.password(fromSecurityOutput: plain) == plain
              && (try? ClaudeCredentials(data: ClaudeKeychain.password(fromSecurityOutput: plain)))?.accessToken == "abc123")

        return failures
    }
}

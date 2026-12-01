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
              ClaudeKeychain.password(fromSecurityOutput: plain) == plain.dropLast()
              && (try? ClaudeCredentials(data: ClaudeKeychain.password(fromSecurityOutput: plain)))?.accessToken == "abc123")

        // --- credentials longer than one `security -i` line round-trip exactly
        //
        // A model of /usr/bin/security, not the real Keychain: its interactive
        // mode reads stdin with fgets into 4096 bytes, so a longer line is cut
        // and each piece runs as its own command (exit status stays 0). find -w
        // prints hex when the value has any non-printable or non-ASCII byte.
        var keychain: [String: Data] = [:]
        var stdinLines: [Int] = [], argvWrites = 0
        func tokens(_ line: String) -> [String] {
            var out: [String] = [], current = "", quoted = false, escaped = false, any = false
            for c in line {
                if escaped { current.append(c); escaped = false; continue }
                if c == "\\" && quoted { escaped = true; continue }
                if c == "\"" { quoted.toggle(); any = true; continue }
                if (c == " " || c == "\n") && !quoted {
                    if any || !current.isEmpty { out.append(current) }
                    current = ""; any = false
                } else { current.append(c) }
            }
            if any || !current.isEmpty { out.append(current) }
            return out
        }
        func option(_ name: String, _ args: [String]) -> String? {
            args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        func execute(_ args: [String]) throws -> Data {
            switch args.first {
            case "add-generic-password":
                guard let service = option("-s", args), let hex = option("-X", args),
                      hex.count % 2 == 0, hex.allSatisfy(\.isHexDigit) else { throw UsageError.message("bad command") }
                var bytes = Data(), index = hex.startIndex
                while index < hex.endIndex {
                    let next = hex.index(index, offsetBy: 2)
                    bytes.append(UInt8(hex[index..<next], radix: 16)!)
                    index = next
                }
                keychain[service] = bytes
                return Data()
            case "find-generic-password":
                guard let service = option("-s", args), let value = keychain[service] else {
                    throw UsageError.message("not found")
                }
                let printable = value.allSatisfy { (0x20...0x7e).contains($0) }
                return (printable ? value : Data(value.map { String(format: "%02x", $0) }.joined().utf8)) + Data("\n".utf8)
            default: throw UsageError.message("unknown command")
            }
        }
        let fakeSecurity: ClaudeKeychain.Runner = { args, input in
            guard args == ["-i"] else { argvWrites += args.first == "add-generic-password" ? 1 : 0; return try execute(args) }
            var pieces: [[UInt8]] = [[]]
            for byte in (input ?? "").utf8 {
                pieces[pieces.count - 1].append(byte)
                if byte == 0x0A || pieces[pieces.count - 1].count == ClaudeKeychain.interactiveLineLimit {
                    pieces.append([])
                }
            }
            for piece in pieces where !piece.isEmpty {
                stdinLines.append(piece.count)
                _ = try? execute(tokens(String(decoding: piece, as: UTF8.self)))
            }
            return Data()
        }
        let service = "cau-selftest-\(UUID().uuidString)"
        let mcp = (0..<40).map { ["server-\($0)": ["accessToken": String(repeating: "m", count: 150), "name": "café-\($0)"]] }
        let large = try! ClaudeCredentials(data: JSONSerialization.data(withJSONObject: [
            "claudeAiOauth": ["accessToken": "tok-large", "refreshToken": "ref-large"], "mcpOAuth": mcp
        ]))
        let largeBytes = try! JSONSerialization.data(withJSONObject: large.root)
        do {
            try ClaudeKeychain.write(large, service: service, run: fakeSecurity)
            let back = try ClaudeKeychain.readData(service: service, run: fakeSecurity)
            check("a credential over 5 KB is saved and read back byte-exact",
                  largeBytes.count > 5000 && back == largeBytes,
                  "\(largeBytes.count) bytes, stored \(keychain[service]?.count ?? 0)")
        } catch {
            check("a credential over 5 KB is saved and read back byte-exact", false,
                  "\(largeBytes.count) bytes: \((error as? UsageError)?.text ?? "\(error)")")
        }
        check("no stdin line sent to security -i reaches its 4095-byte limit",
              stdinLines.allSatisfy { $0 < ClaudeKeychain.interactiveLineLimit }, "lines \(stdinLines)")
        let small = try! ClaudeCredentials(data: Data(#"{"claudeAiOauth":{"accessToken":"tok-small","refreshToken":"r"}}"#.utf8))
        argvWrites = 0
        do {
            try ClaudeKeychain.write(small, service: service, run: fakeSecurity)
            check("a credential that fits one line still stays out of process arguments",
                  try argvWrites == 0 && ClaudeKeychain.read(service: service, run: fakeSecurity).accessToken == "tok-small")
        } catch { check("a credential that fits one line still stays out of process arguments", false, "\(error)") }

        return failures
    }
}

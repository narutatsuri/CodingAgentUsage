import Foundation

/// Keep the entire keychain document: Claude stores other credentials and account
/// metadata here too. Only replace fields supplied by the refresh response.
struct ClaudeCredentials {
    var root: [String: Any]
    var oauth: [String: Any] { root["claudeAiOauth"] as? [String: Any] ?? root }
    var accessToken: String { oauth["accessToken"] as? String ?? "" }
    var refreshToken: String? { oauth["refreshToken"] as? String }

    init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.message("Unexpected Claude credential format.")
        }
        self.root = root
        guard !accessToken.isEmpty else {
            throw UsageError.message("No Claude login — run `claude auth login`.")
        }
    }

    func needsRefresh(at now: Date) -> Bool {
        guard let milliseconds = oauth["expiresAt"] as? Double else { return false }
        return milliseconds / 1000 <= now.timeIntervalSince1970 + 300
    }

    func refreshRequest() throws -> URLRequest {
        guard let refreshToken, !refreshToken.isEmpty else {
            throw UsageError.message("Claude login needs renewing — run `claude auth login`.")
        }
        var body: [String: Any] = [
            "grant_type": "refresh_token", "refresh_token": refreshToken,
            "client_id": oauth["clientId"] as? String ?? "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
        ]
        if let scopes = oauth["scopes"] as? [String], !scopes.isEmpty {
            body["scope"] = scopes.joined(separator: " ")
        }
        var request = URLRequest(url: URL(string: "https://platform.claude.com/v1/oauth/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func renewed(with data: Data, at now: Date) throws -> ClaudeCredentials {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = response["access_token"] as? String, !token.isEmpty,
              let lifetime = response["expires_in"] as? Double,
              lifetime.isFinite, lifetime > 0 else {
            throw UsageError.message("Invalid Claude token refresh response.")
        }
        var updated = oauth
        updated["accessToken"] = token
        updated["expiresAt"] = (now.timeIntervalSince1970 + lifetime) * 1000
        if let refresh = response["refresh_token"] as? String, !refresh.isEmpty {
            updated["refreshToken"] = refresh
        }
        if let lifetime = response["refresh_token_expires_in"] as? Double, lifetime > 0 {
            updated["refreshTokenExpiresAt"] = (now.timeIntervalSince1970 + lifetime) * 1000
        }
        if let scope = response["scope"] as? String {
            updated["scopes"] = scope.split(separator: " ").map(String.init)
        }
        var result = self
        if root["claudeAiOauth"] != nil { result.root["claudeAiOauth"] = updated }
        else { result.root = updated }
        return result
    }
}

enum ClaudeKeychain {
    static let service = "Claude Code-credentials"
    /// Runs /usr/bin/security with these arguments and optional stdin.
    typealias Runner = (_ arguments: [String], _ input: String?) throws -> Data
    /// `security -i` reads commands with fgets into a 4096-byte buffer: a line of
    /// 4095 bytes or more (newline included) is cut and run as several commands.
    static let interactiveLineLimit = 4095

    static func read(service: String = service, run: Runner = runSecurity) throws -> ClaudeCredentials {
        try ClaudeCredentials(data: readData(service: service, run: run))
    }

    static func readData(service: String = service, run: Runner = runSecurity) throws -> Data {
        password(fromSecurityOutput: try run(["find-generic-password", "-s", service, "-a", NSUserName(), "-w"], nil))
    }

    /// The write always goes through /usr/bin/security, never the Security
    /// framework in-process: Claude Code creates this item with security, whose
    /// ACL trusts only /usr/bin/security under partition "apple-tool:". An
    /// in-process SecItemUpdate succeeds silently but re-partitions the item to
    /// this app's code hash, after which `security` (and so Claude Code) can no
    /// longer read it without a Keychain prompt.
    ///
    /// security's interactive stdin keeps the secret out of process arguments;
    /// hex avoids its command parser's quoting rules for JSON. A credential
    /// too long for one stdin line (Claude Code keeps MCP OAuth tokens in the
    /// same item) falls back to arguments, as Claude Code itself does. Any
    /// process of this user could already read the item through security.
    static func writeInvocation(for data: Data, service: String = service,
                                account: String = NSUserName()) -> (arguments: [String], input: String?) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let line = "add-generic-password -U -s \(quoted(service)) -a \(quoted(account)) -X \(hex)\n"
        if line.utf8.count < interactiveLineLimit { return (["-i"], line) }
        return (["add-generic-password", "-U", "-s", service, "-a", account, "-X", hex], nil)
    }

    static func write(_ credentials: ClaudeCredentials, service: String = service, run: Runner = runSecurity) throws {
        let data = try JSONSerialization.data(withJSONObject: credentials.root)
        let invocation = writeInvocation(for: data, service: service)
        _ = try run(invocation.arguments, invocation.input)
        // security -i can exit successfully even if its command failed, so
        // compare every byte that is now stored.
        guard try readData(service: service, run: run) == data else {
            throw UsageError.message("Could not save refreshed Claude login to Keychain.")
        }
    }

    /// `security find-generic-password -w` prints the value as bare hex when it
    /// holds any non-printable or non-ASCII byte. JSONSerialization writes
    /// non-ASCII as raw UTF-8, so a credential with e.g. an accented name comes
    /// back as hex. A JSON object never consists only of hex digits.
    static func password(fromSecurityOutput output: Data) -> Data {
        var bytes = output[...]
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes = bytes.dropLast() }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        guard !bytes.isEmpty, bytes.count % 2 == 0, bytes.allSatisfy({ nibble($0) != nil }) else { return Data(bytes) }
        var decoded = Data(capacity: bytes.count / 2)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            decoded.append(nibble(bytes[index])! << 4 | nibble(bytes[index + 1])!)
            index += 2
        }
        return decoded
    }

    static func runSecurity(_ arguments: [String], input: String?) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let output = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        defer { timeout.cancel() }
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try? stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UsageError.message("Keychain access failed — approve access, or run `claude auth login`.")
        }
        return data
    }
}

/// Same mkdir locks used by Claude Code 2.1.296 (including its legacy lock).
/// A heartbeat prevents the CLI's 60s stale
/// timeout from expiring a live refresh during a slow Keychain prompt.
final class ClaudeRefreshLock {
    private struct Held { let path: String; let descriptor: Int32 }
    private var held: [Held] = []
    private let queue = DispatchQueue(label: "local.codingagentusage.oauth-lock")
    private var timer: DispatchSourceTimer?

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")) throws {
        let directory = directory.resolvingSymlinksInPath()
        let paths = [directory.appendingPathComponent(".oauth_refresh.lock").path, directory.path + ".lock"]
        for path in paths {
            var acquired = Self.acquire(path)
            if !acquired && errno == ENOENT {
                // No ~/.claude yet (e.g. Claude Code keeps its config elsewhere).
                // That is not a refresh in progress: create the parent like the
                // CLI would, then try once more.
                let parent = (path as NSString).deletingLastPathComponent
                try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                acquired = Self.acquire(path)
            }
            guard acquired else {
                let reason = errno
                release()
                if reason == EEXIST {
                    throw UsageError.message("Claude is refreshing its login — will retry automatically.")
                }
                throw UsageError.message("Could not lock Claude login for refresh (\(String(cString: strerror(reason)))).")
            }
            let descriptor = open(path, O_RDONLY)
            guard descriptor >= 0 else {
                rmdir(path)
                release()
                throw UsageError.message("Could not lock Claude login for refresh.")
            }
            held.append(Held(path: path, descriptor: descriptor))
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        let locks = held
        timer.setEventHandler {
            for lock in locks { futimes(lock.descriptor, nil) }
        }
        self.timer = timer
        timer.resume()
    }

    /// On failure errno says why: EEXIST means another process holds the lock.
    private static func acquire(_ path: String) -> Bool {
        if mkdir(path, 0o700) == 0 { return true }
        guard errno == EEXIST else { return false }
        // Same stale-lock recovery as proper-lockfile, with twice the CLI's
        // grace period. Only an empty, unchanged directory can be removed.
        // Otherwise a crash would leave this app unable to refresh indefinitely.
        var first = stat(), latest = stat()
        guard lstat(path, &first) == 0,
              Date().timeIntervalSince1970 - Double(first.st_mtimespec.tv_sec) > 120,
              lstat(path, &latest) == 0,
              first.st_ino == latest.st_ino && first.st_dev == latest.st_dev,
              first.st_mtimespec.tv_sec == latest.st_mtimespec.tv_sec,
              first.st_mtimespec.tv_nsec == latest.st_mtimespec.tv_nsec,
              rmdir(path) == 0 else { errno = EEXIST; return false }
        return mkdir(path, 0o700) == 0
    }

    private func owns(_ lock: Held) -> Bool {
        var current = stat(), original = stat()
        return lstat(lock.path, &current) == 0 && fstat(lock.descriptor, &original) == 0
            && current.st_ino == original.st_ino && current.st_dev == original.st_dev
    }

    var isOwned: Bool { queue.sync { !held.isEmpty && held.allSatisfy(owns) } }

    func release() {
        queue.sync {
            timer?.setEventHandler(handler: nil)
            timer?.cancel()
            timer = nil
            for lock in held.reversed() {
                if owns(lock) { rmdir(lock.path) }
                close(lock.descriptor)
            }
            held.removeAll()
        }
    }

    deinit { release() }
}

/// A rotated pair that could not be saved yet. Once the token endpoint has
/// answered, the refresh token in the Keychain is spent, so the new pair must not
/// be dropped: it is kept here, used, and saved again on every later call for as
/// long as the Keychain still holds the pair it replaced.
final class ClaudePendingLogin {
    static let shared = ClaudePendingLogin()
    private let lock = NSLock()
    private var kept: ClaudeCredentials?
    private var replaced: (access: String, refresh: String?)?

    func keep(_ credentials: ClaudeCredentials, replacing old: ClaudeCredentials) {
        lock.lock(); defer { lock.unlock() }
        kept = credentials
        replaced = (old.accessToken, old.refreshToken)
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        kept = nil
        replaced = nil
    }

    /// The kept pair, if `stored` is still the pair it replaced. Anything else
    /// in the Keychain (a new login, Claude Code's own refresh) wins.
    func credentials(over stored: ClaudeCredentials) -> ClaudeCredentials? {
        lock.lock(); defer { lock.unlock() }
        guard let kept, let replaced else { return nil }
        guard replaced.access == stored.accessToken, replaced.refresh == stored.refreshToken else {
            self.kept = nil
            self.replaced = nil
            return nil
        }
        return kept
    }

    var warning: String? {
        lock.lock(); defer { lock.unlock() }
        return kept == nil ? nil
            : "Renewed Claude login not saved to Keychain yet — retrying. If Claude Code asks you to log in, run `claude auth login`."
    }
}

/// Dependencies are injected for expiry/401/rotation tests; production never
/// logs tokens or stores them anywhere outside Claude's existing Keychain item
/// (a rotated pair that could not be saved is held in memory until it is).
struct ClaudeAuth {
    var read: () throws -> ClaudeCredentials = { try ClaudeKeychain.read() }
    var write: (ClaudeCredentials) throws -> Void = { try ClaudeKeychain.write($0) }
    var lock: () throws -> ClaudeRefreshLock = { try ClaudeRefreshLock() }
    var send: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    var now: () -> Date = Date.init
    var pending = ClaudePendingLogin.shared
    var saveAttempts = 3
    var retryDelay: UInt64 = 300_000_000

    func token(rejected: String? = nil) async throws -> String {
        var initial = try read()
        if let kept = pending.credentials(over: initial) {
            // Save it under the refresh lock, and only over the pair it replaced.
            if let held = try? lock() {
                if let again = try? read(), pending.credentials(over: again) != nil,
                   (try? write(kept)) != nil { pending.clear() }
                held.release()
            }
            initial = kept
        }
        let force = rejected == initial.accessToken
        if !force && !initial.needsRefresh(at: now()) { return initial.accessToken }
        let lock = try lock()
        defer { lock.release() }
        let stored = try read()
        let current = pending.credentials(over: stored) ?? stored
        if current.accessToken != initial.accessToken { return current.accessToken }
        if !force && !current.needsRefresh(at: now()) { return current.accessToken }
        let data: Data, renewed: ClaudeCredentials
        do {
            let (body, response) = try await send(current.refreshRequest())
            let http = response as? HTTPURLResponse
            guard http?.statusCode == 200 else {
                if http?.statusCode == 429 {
                    throw UsageError(text: "Claude login refresh rate limited — backing off.",
                                     retryAfter: HTTPHint.retryAfter(http), isRateLimited: true)
                }
                if [400, 401, 403].contains(http?.statusCode ?? 0) {
                    throw UsageError.message("Claude login could not be renewed — run `claude auth login`.")
                }
                throw UsageError.message("Claude login refresh failed (HTTP \(http?.statusCode ?? 0)).")
            }
            data = body
            renewed = try current.renewed(with: data, at: now())
        } catch {
            if let latest = try? read(), latest.accessToken != stored.accessToken {
                return latest.accessToken
            }
            throw error
        }
        // The server has rotated the refresh token: the pair in the Keychain is
        // spent. Save the new one even if our lock was lost, retrying a failed
        // write; only a pair someone else has written since takes precedence.
        for attempt in 0..<max(saveAttempts, 1) {
            if attempt > 0 { try? await Task.sleep(nanoseconds: retryDelay) }
            guard let latest = try? read() else { continue }
            if latest.accessToken != stored.accessToken || latest.refreshToken != stored.refreshToken {
                pending.clear()
                return latest.accessToken
            }
            // Merge into the latest metadata unless we are building on a kept pair.
            let merged = current.accessToken == stored.accessToken
                ? (try? latest.renewed(with: data, at: now())) ?? renewed : renewed
            if (try? write(merged)) != nil {
                pending.clear()
                return merged.accessToken
            }
        }
        pending.keep(renewed, replacing: stored)
        return renewed.accessToken
    }
}

import SwiftUI
import Observation

@MainActor
@Observable
final class UsageStore {
    static let shared = UsageStore()

    var claude = ProviderSnapshot()
    var agy = ProviderSnapshot()
    /// One per Codex home found on disk, each scheduled on its own so one
    /// account being rate-limited never stalls another.
    var codex: [CodexSlot] = []
    var isRefreshing = false

    struct CodexSlot: Identifiable {
        let account: CodexAccount
        var snapshot = ProviderSnapshot()
        var schedule = PollSchedule()
        var id: String { account.id }
    }
    /// Bumped on a slow timer purely so relative "resets in" labels stay honest.
    var tick = 0

    var launchAtLogin = LoginItem.isEnabled
    var loginError: String?

    /// Every cadence decision lives in `Schedule`, so it can be checked without
    /// a network. See `--selftest`.

    /// Set when the refresh button was pressed and could not act yet, so the
    /// press has a visible consequence either way.
    var manualNote: String?

    private var pollTask: Task<Void, Never>?
    private var claudeSchedule = PollSchedule()
    private var agySchedule = PollSchedule()
    private let defaults: UserDefaults?
    private let clock: () -> Date
    private let fetchClaude: () async -> ProviderSnapshot
    private let fetchAgy: () async -> ProviderSnapshot
    private let fetchCodex: (CodexAccount) async -> ProviderSnapshot
    private let discover: () -> [CodexAccount]
    private static let cacheKey = "usageCache.v1"

    private struct CachedProvider: Codable {
        var snapshot: ProviderSnapshot
        var schedule: PollSchedule
    }
    private var cached: [String: CachedProvider] = [:]

    init(defaults: UserDefaults? = .standard, clock: @escaping () -> Date = Date.init,
         discover: @escaping () -> [CodexAccount] = { CodexAccount.discover() },
         fetchClaude: @escaping () async -> ProviderSnapshot = { await ClaudeClient.fetch() },
         fetchCodex: @escaping (CodexAccount) async -> ProviderSnapshot = { await CodexClient.fetch($0) },
         fetchAgy: @escaping () async -> ProviderSnapshot = { await AgyClient.fetch() }) {
        self.defaults = defaults
        self.clock = clock
        self.discover = discover
        self.fetchClaude = fetchClaude
        self.fetchCodex = fetchCodex
        self.fetchAgy = fetchAgy
        if let data = defaults?.data(forKey: Self.cacheKey),
           let cache = try? JSONDecoder().decode([String: CachedProvider].self, from: data) {
            cached = cache
            if let saved = cache["claude"] {
                claude = saved.snapshot
                claudeSchedule = saved.schedule
            }
            if let saved = cache["agy"] {
                agy = saved.snapshot
                // Earlier builds cached every agy group. Filter those readings
                // immediately so the panel and G value are correct during backoff.
                agy.meters.removeAll { meter in
                    let group = meter.label.components(separatedBy: " · ")[0]
                    return !AgyClient.isGeminiGroup(group)
                }
                agySchedule = saved.schedule
            }
        }
        syncAccounts()
    }

    private func save() {
        cached = ["claude": CachedProvider(snapshot: claude, schedule: claudeSchedule),
                  "agy": CachedProvider(snapshot: agy, schedule: agySchedule)]
        for slot in codex {
            cached[slot.id] = CachedProvider(snapshot: slot.snapshot, schedule: slot.schedule)
        }
        if let data = try? JSONEncoder().encode(cached) { defaults?.set(data, forKey: Self.cacheKey) }
    }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollDue()
                try? await Task.sleep(for: .seconds(15))
                self?.tick += 1
            }
        }
    }

    /// Opening the panel shares the background schedule; it never spends an
    /// extra request just because the user is looking at the numbers.
    func refreshOnOpen() async {
        await pollDue()
    }

    func manualRefresh() async {
        guard !isRefreshing else {
            manualNote = "Already refreshing…"
            return
        }
        syncAccounts()
        let now = clock()
        var waiting: [String] = []
        func request(_ title: String, schedule: inout PollSchedule) {
            let seconds = schedule.manualWait(at: now)
            if seconds > 0 {
                let duration = seconds >= 60 ? "\(Int(ceil(seconds / 60)))m" : "\(Int(ceil(seconds)))s"
                waiting.append("\(title): retry in \(duration)")
            } else {
                schedule.next = .distantPast
            }
        }
        request("Claude", schedule: &claudeSchedule)
        request("Gemini", schedule: &agySchedule)
        for i in codex.indices {
            request(codex[i].account.title, schedule: &codex[i].schedule)
        }
        manualNote = waiting.isEmpty ? nil : waiting.joined(separator: " · ")
        await pollDue()
        if waiting.isEmpty {
            let failed = ([claude.error, agy.error] + codex.map(\.snapshot.error)).compactMap { $0 }
            manualNote = failed.isEmpty ? nil : failed.joined(separator: " · ")
        }
    }

    /// Homes come and go — a `CODEX_HOME=… codex login` while the app is up
    /// should appear without a relaunch — so the list is re-read on every
    /// poll, keeping the schedule of any account that is still there.
    private func syncAccounts() {
        let found = discover()
        codex = found.map { account in
            if let existing = codex.first(where: { $0.account == account }) { return existing }
            let saved = cached[account.id]
            return CodexSlot(account: account, snapshot: saved?.snapshot ?? ProviderSnapshot(),
                             schedule: saved?.schedule ?? PollSchedule())
        }
    }

    private func pollDue() async {
        // MainActor methods can re-enter at every await. Guard BEFORE discovery
        // and scheduling so panel/timer/button requests cannot overlap or remap slots.
        guard !isRefreshing else { return }
        syncAccounts()
        let now = clock()
        let wantClaude = now >= claudeSchedule.next
        let wantAgy = now >= agySchedule.next
        let dueCodex = codex.indices.filter { now >= codex[$0].schedule.next }
        guard wantClaude || wantAgy || !dueCodex.isEmpty else { return }

        isRefreshing = true
        defer { isRefreshing = false; save() }
        if wantClaude { claudeSchedule.began(at: now) }
        if wantAgy { agySchedule.began(at: now) }
        for i in dueCodex { codex[i].schedule.began(at: now) }
        save()

        // Everything due, at once — the accounts are independent logins and
        // there is no reason for the second to wait on the first.
        async let claudeFresh: ProviderSnapshot? = wantClaude ? fetchClaude() : nil
        async let agyFresh: ProviderSnapshot? = wantAgy ? fetchAgy() : nil
        let codexFresh: [(Int, ProviderSnapshot)] = await withTaskGroup(
            of: (Int, ProviderSnapshot).self
        ) { group in
            for i in dueCodex {
                let account = codex[i].account
                let fetch = fetchCodex
                group.addTask { (i, await fetch(account)) }
            }
            var out: [(Int, ProviderSnapshot)] = []
            for await pair in group { out.append(pair) }
            return out
        }
        if let cs = await claudeFresh {
            apply(cs, to: &claude, schedule: &claudeSchedule)
        }
        if let fresh = await agyFresh {
            apply(fresh, to: &agy, schedule: &agySchedule)
        }
        for (i, fresh) in codexFresh where i < codex.count {
            // Through a local: three inout paths into one observed array
            // element is an aliasing error, and the compiler is right.
            var slot = codex[i]
            apply(fresh, to: &slot.snapshot, schedule: &slot.schedule)
            codex[i] = slot
        }
    }

    private func apply(_ fresh: ProviderSnapshot, to current: inout ProviderSnapshot,
                       schedule: inout PollSchedule) {
        schedule.completed(fresh, at: clock())
        if fresh.error == nil || current.meters.isEmpty {
            current = fresh
        } else {
            current.error = fresh.error
            current.isStale = true
            current.isRateLimited = fresh.isRateLimited
            current.retryAfter = fresh.retryAfter
        }
        current.nextRetryAt = fresh.error == nil ? nil : schedule.next
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            loginError = nil
        } catch {
            loginError = LoginItem.isBlockedByUser
                ? "Allow it in System Settings › General › Login Items."
                : error.localizedDescription
        }
        // Trust the service's own status, not the requested value — the user can have
        // it disabled at the system level.
        launchAtLogin = LoginItem.isEnabled
    }

    /// Compact status-bar text. Each provider contributes the window nearest its
    /// ceiling; stale numbers still beat a dash.
    var menuBarLabel: String {
        Self.label([("C", claude.headline?.percent)]
                   + codex.map { ($0.account.tag, $0.snapshot.headline?.percent) }
                   + [("G", agy.headline?.percent)])
    }

    /// Compact percentages used: C12 X40 G0. Full names and units live in the
    /// panel and tooltip. Omitting the gauge, repeated percent signs and padding
    /// leaves room for a third provider without widening the old two-provider item.
    nonisolated static func label(_ parts: [(tag: String, percent: Double?)]) -> String {
        parts.map { tag, pct in
            guard let pct else { return "\(tag)–" }
            return "\(tag)\(Int(pct.rounded()))"
        }.joined(separator: " ")
    }

    var menuBarHelp: String {
        let providers = [("Claude", claude)] + codex.map { ($0.account.title, $0.snapshot) }
            + [("Google · agy", agy)]
        return providers.map { name, snapshot in
            guard let meter = snapshot.headline else { return "\(name): \(snapshot.error ?? "Not yet loaded")" }
            return "\(name): \(Fmt.pct(meter.percent)) used · \(meter.label)"
                + (snapshot.isStale ? " (last known)" : "")
        }.joined(separator: "\n")
    }

    var worstSeverity: Severity {
        let all = claude.meters + agy.meters + codex.flatMap(\.snapshot.meters)
        let peak = all.map(\.percent).max() ?? 0
        return Severity(percent: peak)
    }
}

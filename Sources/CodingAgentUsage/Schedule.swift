import Foundation

/// Each provider has an independent schedule. Viewing the panel never changes it.
enum Schedule {
    static let routine: TimeInterval = 900
    static let jitterFraction = 0.2
    static let manualCooldown: TimeInterval = 60
    static let minBackoff: TimeInterval = 60
    static let maxBackoff: TimeInterval = 1800
    static let rateLimitBackoff: TimeInterval = 900
    static let maxRateLimitBackoff: TimeInterval = 14400

    static func nextRoutine(after now: Date,
                            jitter: Double = .random(in: -1 ... 1)) -> Date {
        now.addingTimeInterval(routine * (1 + jitterFraction * max(-1, min(1, jitter))))
    }

    static func backoff(failures: Int, retryAfter: TimeInterval?,
                        rateLimited: Bool = false) -> TimeInterval {
        let base = rateLimited ? rateLimitBackoff : minBackoff
        let cap = rateLimited ? maxRateLimitBackoff : maxBackoff
        let local = min(base * pow(2, Double(min(20, max(0, failures - 1)))), cap)
        // Retry-After is a minimum, never shorten it to our local cap. Nor may a
        // small/zero server hint defeat the increasing local backoff.
        guard let retryAfter, retryAfter.isFinite, retryAfter > 0 else { return local }
        return max(local, retryAfter)
    }
}

struct PollSchedule: Codable {
    var failures = 0
    var next = Date.distantPast
    var lastAttempt = Date.distantPast
    var blockedUntil = Date.distantPast

    func manualWait(at now: Date) -> TimeInterval {
        max(0, max(blockedUntil.timeIntervalSince(now),
                   Schedule.manualCooldown - now.timeIntervalSince(lastAttempt)))
    }

    mutating func began(at now: Date) {
        lastAttempt = now
        // Persist a reservation before I/O, so restarting mid-request cannot
        // repeatedly spend the same request budget.
        next = max(next, now.addingTimeInterval(Schedule.manualCooldown))
    }

    mutating func completed(_ fresh: ProviderSnapshot, at now: Date) {
        if fresh.error == nil {
            failures = 0
            blockedUntil = .distantPast
            next = Schedule.nextRoutine(after: now)
        } else {
            failures += 1
            blockedUntil = now.addingTimeInterval(Schedule.backoff(
                failures: failures, retryAfter: fresh.retryAfter, rateLimited: fresh.isRateLimited))
            next = blockedUntil
        }
    }
}

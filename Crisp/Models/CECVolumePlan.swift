import Foundation

/// Decisions for one HDMI connection. Every new piece of work supersedes
/// both reads and writes from the previous revision, including failures.
struct CECVolumePlan {
    typealias Key = CECVolume.Key
    typealias Status = CECVolume.Status

    enum Request { case read, beginDrag, key(Key), target(Int) }
    enum Work: Equatable { case idle, read(after: Int), press(Key) }
    enum Reply { case status(Status?), pressed(Bool) }
    enum Outcome: Equatable { case unsupported, confirmed(Status), unconfirmed }

    private(set) var work: Work = .idle
    private(set) var revision = 0
    private(set) var confirmed: Status?
    private(set) var step = 3
    private var target: Int?
    private var connected = true
    private var deadline = ContinuousClock.now
    private var repeats = 0
    private var sent = 0
    private var misses = 0
    private var recheck = false
    private var measuring = false
    var afterBurst: Bool { sent > 1 }

    private mutating func schedule(_ next: Work) {
        revision &+= 1
        work = next
        if case .press = next { sent += 1 }
    }

    mutating func invalidate() {
        connected = false
        schedule(.idle)
    }

    @discardableResult
    mutating func submit(_ request: Request, shown: Int? = nil, now: ContinuousClock.Instant = .now) -> Bool {
        guard connected else { return false }
        switch request {
        case .read:
            guard work == .idle else { return false }
            schedule(.read(after: 0))
        case .beginDrag:
            resetIntent()
            schedule(.idle)
        case .target(let value):
            guard target != value else { return false }
            resetIntent()
            target = value
            deadline = now + .seconds(15)
            // Remeasure after an interrupted burst before choosing a direction.
            recheck = sent > 0
            schedule(.read(after: sent > 0 ? 620 : 0))
        case .key(let key):
            let level = target ?? shown ?? (sent == 0 ? confirmed?.level : nil)
            if (key == .up && level == 100) || (key == .down && level == 0) {
                if work == .idle { schedule(.read(after: 0)) }
                return false
            }
            if work == .press(key), target == nil {
                guard key != .mute, repeats < 3 else { return false }
                repeats += 1
                deadline = now + .milliseconds(750)
                return true
            }
            // The newest direction or mute always gets one press immediately.
            // Only repeats can expire while another press is being released.
            resetIntent()
            schedule(.press(key))
        }
        return true
    }

    private mutating func resetIntent() {
        target = nil
        repeats = 0
        misses = 0
        recheck = false
        measuring = false
    }

    @discardableResult
    mutating func complete(_ ticket: Int, _ reply: Reply, now: ContinuousClock.Instant = .now) -> Outcome? {
        guard connected, ticket == revision else { return nil }
        switch (work, reply) {
        case (.press(let key), .pressed(let success)):
            if !success {
                // A missing ACK doesn't prove a key was missed. Never replay it.
                resetIntent()
            } else if repeats > 0 && now < deadline {
                repeats -= 1
                schedule(.press(key))
                return nil
            }
            if let next = nextStep(now) {
                schedule(.press(next))
            } else {
                schedule(.read(after: 620))
            }
        case (.read, .status(nil)):
            return missedReply()
        case (.read, .status(let status?)):
            return measured(status, now: now)
        default:
            assertionFailure("Mismatched CEC completion")
        }
        return nil
    }

    private mutating func missedReply() -> Outcome? {
        guard confirmed != nil else {
            schedule(.idle)
            return .unsupported
        }
        misses += 1
        if sent > 0 { recheck = true }
        switch misses {
        case 1: schedule(.read(after: 350))
        case 2: schedule(.read(after: 1_000))
        case 3: schedule(.read(after: 2_000))
        case 4:
            // Stop driving the target. One final read can still reconcile the UI.
            target = nil
            recheck = false
            schedule(.read(after: 2_000))
        default:
            resetIntent()
            sent = 0
            schedule(.idle)
            return .unconfirmed
        }
        return nil
    }

    private mutating func measured(_ status: Status, now: ContinuousClock.Instant) -> Outcome? {
        if recheck {
            recheck = false
            schedule(.read(after: 650))
            return nil
        }
        if measuring, let old = confirmed?.level, let target {
            let change = status.level - old
            if change != 0 {
                step = min(10, max(1, Int((Double(abs(change)) / Double(sent)).rounded())))
            }
            // A TV may step past an unreachable level. Don't oscillate.
            if change * (target - status.level) <= 0 { self.target = nil }
        }
        misses = 0
        sent = 0
        confirmed = status
        if let next = nextStep(now) {
            measuring = true
            schedule(.press(next))
            return nil
        }
        resetIntent()
        schedule(.idle)
        return .confirmed(status)
    }

    private func nextStep(_ now: ContinuousClock.Instant) -> Key? {
        guard let target, let level = confirmed?.level, level != target, now < deadline else { return nil }
        let count = min(8, max(1, abs(target - level) / max(3, step)))
        guard sent < count else { return nil }
        return level < target ? .up : .down
    }
}

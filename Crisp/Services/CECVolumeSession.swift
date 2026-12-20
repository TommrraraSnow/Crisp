import Foundation
import os

/// One serial transmitter per display. A key press always includes its release.
/// Read back after a burst, so a slow TV doesn't stall every wheel tick.
@MainActor
final class CECVolumeSession {
    typealias Key = CECVolume.Key
    typealias Status = CECVolume.Status
    enum Request: Equatable {
        case read
        case key(Key)
        case target(Int)
    }

    private static let log = Logger(subsystem: "com.crisp.app", category: "volume")
    private let controller: String
    private let queue = DispatchQueue(label: "com.crisp.app.cec.volume")
    private let update: (Status?) -> Void
    private var timer: Task<Void, Never>?
    private var busy = false
    private var invalidated = false
    private var confirmed: Status?
    private var missedReads = 0
    private var verifyingBurst = false
    private var recovering = false
    private var generation = 0
    private var pendingKeys: [Key] = []
    private var target: Int?
    private var deadline = ContinuousClock.now
    private var retargeted = false
    private var sent = 0
    private var direction: Key?
    private(set) var step = 3

    init(controller: String, update: @escaping (Status?) -> Void) {
        self.controller = controller
        self.update = update
    }

    func invalidate() {
        invalidated = true
        timer?.cancel()
        timer = nil
        pendingKeys.removeAll()
        target = nil
    }

    // A new drag supersedes both queued buttons and the previous destination.
    // Finish the release of a key already on the wire, then remeasure.
    func cancelTarget() {
        generation &+= 1
        target = nil
        pendingKeys.removeAll()
        retargeted = sent > 0
        verifyingBurst = false
        missedReads = 0
        recovering = false
    }

    @discardableResult
    func submit(_ request: Request) -> Bool {
        guard !invalidated else { return false }
        switch request {
        case .read:
            guard !busy, timer == nil else { return false }
            read()
        case .key(let key):
            // "+" at a pending 100% must not cancel the remaining steps.
            if Self.atLimit(key, level: target ?? (sent == 0 ? confirmed?.level : nil)) {
                if !busy && timer == nil && target == nil { read() }
                return false
            }
            guard Self.enqueue(key, in: &pendingKeys) else { return false }
            target = nil
            recovering = false
            deadline = .now + .milliseconds(750)
            if !busy { advance() }
        case .target(let value):
            guard target != value else { return false }
            cancelTarget()
            target = value
            deadline = .now + .seconds(15)
            // A fresh baseline also picks up changes from the physical remote.
            // During a drag overwrite the destination, never queue the old one.
            if !busy {
                timer?.cancel()
                timer = nil
                if sent > 0 { scheduleRead(after: 620) } else { read() }
            }
        }
        return true
    }

    nonisolated static func atLimit(_ key: Key, level: Int?) -> Bool {
        (key == .up && level == 100) || (key == .down && level == 0)
    }

    @discardableResult
    nonisolated static func enqueue(_ key: Key, in keys: inout [Key]) -> Bool {
        if key == .mute || keys.last != key { keys.removeAll() }
        // Do not leave seconds of extra volume changes after the wheel stops.
        guard keys.count < 3 else { return false }
        keys.append(key)
        return true
    }

    /// Use a conservative first estimate and adapt to the reported change.
    /// Near the target take just one step, then check for crossing or a stall.
    nonisolated static func burstSize(distance: Int, step: Int) -> Int {
        guard distance > 0 else { return 0 }
        return min(8, max(1, distance / max(3, step)))
    }

    nonisolated static func canContinue(from: Int?, to: Int, target: Int) -> Bool {
        guard let from else { return to != target }
        return (from < to && to < target) || (from > to && to > target)
    }

    private func nextKey() -> Key? {
        guard .now < deadline else {
            pendingKeys.removeAll()
            target = nil
            return nil
        }
        if !pendingKeys.isEmpty { return pendingKeys.removeFirst() }
        guard !retargeted, let target, let current = confirmed?.level else { return nil }
        let key: Key = current < target ? .up : .down
        guard direction == nil || direction == key,
              sent < Self.burstSize(distance: abs(target - current), step: step) else { return nil }
        return key
    }

    private func advance() {
        guard !invalidated else { return }
        timer?.cancel()
        timer = nil
        guard let key = nextKey() else {
            if sent > 0 {
                scheduleRead(after: 620)
            } else {
                update(confirmed)
            }
            return
        }
        busy = true
        if sent == 0 { direction = key }
        if key != direction { direction = nil }
        sent += 1
        queue.async { [controller, weak self] in
            guard self != nil else { return }
            let success = (try? Self.wire(controller).press(key)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.invalidated else { return }
                self.busy = false
                if !success {
                    // A missing ACK needn't mean the TV missed the key.
                    // Cancel the burst and reconcile instead of replaying it.
                    self.target = nil
                    self.pendingKeys.removeAll()
                    Self.log.notice("CEC volume send failed, checking TV level")
                }
                self.advance()
            }
        }
    }

    private func scheduleRead(after milliseconds: Int) {
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            guard let self, !self.invalidated else { return }
            self.timer = nil
            self.read()
        }
    }

    private func read() {
        busy = true
        let revision = generation
        let afterBurst = sent > 1
        queue.async { [controller, weak self] in
            guard self != nil else { return }
            let result = try? Self.wire(controller).status(afterBurst: afterBurst)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.invalidated else { return }
                self.busy = false
                // An older read must never move the thumb or decide the next
                // key direction after the user has picked a new destination.
                if revision != self.generation {
                    if !self.pendingKeys.isEmpty { self.advance() } else { self.read() }
                } else {
                    self.received(result)
                }
            }
        }
    }

    // A missing reply is not a topology change. Only an initial probe may
    // reject the backend. Sleep, disconnect and explicit disabling invalidate
    // the session and require a new positive probe.
    enum ReadFailure: Equatable {
        case unsupported
        case retry(Int)
        case stop
    }

    nonisolated static func onReadFailure(confirmed: Status?, misses: Int) -> ReadFailure {
        guard confirmed != nil else { return .unsupported }
        switch misses {
        case 1: return .retry(350)
        case 2: return .retry(1_000)
        case 3: return .retry(2_000)
        default: return .stop
        }
    }

    private func received(_ result: Status?) {
        guard let result else {
            missedReads += 1
            switch Self.onReadFailure(confirmed: confirmed, misses: missedReads) {
            case .unsupported:
                update(nil)
            case .retry(let delay):
                Self.log.notice("CEC audio status missed, retrying read only")
                if !pendingKeys.isEmpty && .now < deadline {
                    advance()
                } else {
                    scheduleRead(after: delay)
                }
            case .stop:
                // Keep the verified control, but never publish an old sample
                // as the result of the current drag. One late read only.
                target = nil
                pendingKeys.removeAll()
                direction = nil
                retargeted = false
                sent = 0
                verifyingBurst = false
                if !recovering {
                    recovering = true
                    Self.log.notice("CEC status delayed, stopped sending keys until a fresh report")
                    scheduleRead(after: 2_000)
                }
            }
            return
        }
        // Receivers can buffer several replies during fast wheel movement.
        // After congestion, recheck once after the burst before sending more.
        if (missedReads > 0 || retargeted) && sent > 0 && pendingKeys.isEmpty && !verifyingBurst {
            verifyingBurst = true
            missedReads = 0
            scheduleRead(after: 650)
            return
        }
        recovering = false
        verifyingBurst = false
        missedReads = 0
        if sent > 0, let old = confirmed?.level, let direction, direction != .mute {
            let change = result.level - old
            if (direction == .up && change > 0) || (direction == .down && change < 0) {
                step = min(10, max(1, Int((Double(abs(change)) / Double(sent)).rounded())))
            }
            if !retargeted, let target, !Self.canContinue(from: old, to: result.level, target: target) {
                self.target = nil
            }
        }
        retargeted = false
        sent = 0
        direction = nil
        confirmed = result
        if target == result.level { target = nil }
        advance()
    }

    nonisolated private static func wire(_ controller: String) throws -> CECVolume {
        #if arch(arm64)
        return try CECVolume(CECAux(controller: controller))
        #else
        throw CECVolume.Failure.unavailable
        #endif
    }
}

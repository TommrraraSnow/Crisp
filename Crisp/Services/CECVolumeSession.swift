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

    func submit(_ request: Request) {
        guard !invalidated else { return }
        switch request {
        case .read:
            guard !busy, timer == nil else { return }
            read()
        case .key(let key):
            target = nil
            Self.enqueue(key, in: &pendingKeys)
            deadline = .now + .milliseconds(750)
            if !busy { advance() }
        case .target(let value):
            pendingKeys.removeAll()
            if sent > 0 && value != target { retargeted = true }
            target = value
            deadline = .now + .seconds(15)
            // A fresh baseline also picks up changes from the physical remote.
            // During a drag overwrite the destination, never queue the old one.
            if !busy && timer == nil { read() }
        }
    }

    nonisolated static func enqueue(_ key: Key, in keys: inout [Key]) {
        if key == .mute || keys.last != key { keys.removeAll() }
        // Do not leave seconds of extra volume changes after the wheel stops.
        if keys.count < 3 { keys.append(key) }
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
        guard let target, let current = confirmed?.level else { return nil }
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
        queue.async { [controller, weak self] in
            guard self != nil else { return }
            let result = try? Self.wire(controller).status()
            DispatchQueue.main.async { [weak self] in self?.received(result) }
        }
    }

    // A missing reply is not a topology change. Only an initial probe may
    // reject the backend. Sleep, disconnect and explicit disabling invalidate
    // the session and require a new positive probe.
    enum ReadFailure: Equatable {
        case unsupported
        case retry(Int)
        case keepLevel(Status)
    }

    nonisolated static func onReadFailure(confirmed: Status?, misses: Int) -> ReadFailure {
        guard let confirmed else { return .unsupported }
        switch misses {
        case 1: return .retry(350)
        case 2: return .retry(1_000)
        case 3: return .retry(2_000)
        default: return .keepLevel(confirmed)
        }
    }

    private func received(_ result: Status?) {
        guard !invalidated else { return }
        busy = false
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
            case .keepLevel(let last):
                // No automatic presses based on stale state. The next slider
                // edit starts with a fresh read, and remote keys remain usable.
                target = nil
                pendingKeys.removeAll()
                direction = nil
                retargeted = false
                sent = 0
                missedReads = 0
                verifyingBurst = false
                Self.log.notice("CEC audio status still unavailable, keeping the confirmed volume control")
                update(last)
            }
            return
        }
        // Receivers can buffer several replies during fast wheel movement.
        // After congestion, recheck once after the burst before sending more.
        if missedReads > 0 && sent > 0 && pendingKeys.isEmpty && !verifyingBurst {
            verifyingBurst = true
            missedReads = 0
            scheduleRead(after: 650)
            return
        }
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

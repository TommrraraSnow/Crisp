import Foundation
import os

/// Executes the plan for one connection. A replacement session on the same
/// controller must wait for the previous session's last key release.
@MainActor
final class CECVolumeSession {
    private static let log = Logger(subsystem: "com.crisp.app", category: "volume")
    private static var queues: [String: DispatchSerialQueue] = [:]
    private let link: Link
    private let update: (CECVolumePlan.Outcome) -> Void
    private var plan = CECVolumePlan()
    private var task: Task<Void, Never>?

    var onKeyPreview: ((Double) -> Void)?
    var confirmed: CECVolume.Status? { plan.confirmed }

    init(controller: String, update: @escaping (CECVolumePlan.Outcome) -> Void) {
        let queue = Self.queues[controller] ?? DispatchSerialQueue(label: "com.crisp.app.cec.\(controller)")
        Self.queues[controller] = queue
        link = Link(controller: controller, queue: queue)
        self.update = update
    }

    func invalidate() {
        task?.cancel()
        plan.invalidate()
    }

    @discardableResult
    func submit(_ request: CECVolumePlan.Request, shown: Int? = nil) -> Bool {
        let previous = plan.revision
        let accepted = plan.submit(request, shown: shown)
        if previous != plan.revision { execute() }
        return accepted
    }

    private func execute() {
        task?.cancel()
        let ticket = plan.revision, work = plan.work, extended = plan.afterBurst
        guard work != .idle else { return }
        if case .press = work, let level = plan.keyPreview {
            onKeyPreview?(level)
            Self.log.info("CEC key dispatched, preview \(level, privacy: .public)")
        }
        task = Task { [weak self, link] in
            let reply: CECVolumePlan.Reply
            switch work {
            case .idle: return
            case .read(let delay):
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                reply = .status(try? await link.read(afterBurst: extended))
            case .press(let key):
                reply = .pressed((try? await link.press(key)) != nil)
            }
            guard let self, !Task.isCancelled else { return }
            if case .status(let status?) = reply {
                Self.log.info("CEC audio report \(status.level, privacy: .public)")
            } else if case .pressed(false) = reply {
                Self.log.notice("CEC volume transmission failed")
            }
            if let outcome = self.plan.complete(ticket, reply) {
                self.update(outcome)
            } else {
                self.execute()
            }
        }
    }

    /// Blocking AUX calls run on a dedicated serial queue. Cache only the
    /// endpoint, rechecking the system's tunnel and address on every request.
    private actor Link {
        let controller: String
        let queue: DispatchSerialQueue
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        #if arch(arm64)
        private var endpoint: CECAux?
        #endif

        init(controller: String, queue: DispatchSerialQueue) {
            self.controller = controller
            self.queue = queue
        }

        private func wire() throws -> CECVolume {
            try Task.checkCancellation()
            #if arch(arm64)
            let device = try endpoint ?? CECAux(controller: controller)
            endpoint = device
            return try CECVolume(device)
            #else
            throw CECVolume.Failure.unavailable
            #endif
        }

        func read(afterBurst: Bool) throws -> CECVolume.Status {
            try wire().status(afterBurst: afterBurst)
        }

        func press(_ key: CECVolume.Key) throws {
            try wire().press(key)
        }
    }
}

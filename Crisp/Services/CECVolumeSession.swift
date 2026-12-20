import Foundation

/// One display, one in-flight transaction. New targets replace a drag in
/// progress, never queue a long train of volume-up keys behind the UI.
@MainActor
final class CECVolumeSession {
    enum Request: Equatable {
        case read
        case key(CECVolume.Key)
        case target(Int)
    }

    private let controller: String
    private let queue = DispatchQueue(label: "com.crisp.app.cec.volume")
    private var pending: Request?
    private var busy = false
    private var invalidated = false
    private var deadline = ContinuousClock.now
    private let update: (CECVolume.Status?) -> Void

    init(controller: String, update: @escaping (CECVolume.Status?) -> Void) {
        self.controller = controller
        self.update = update
    }

    func invalidate() {
        pending = nil
        invalidated = true
    }

    func submit(_ request: Request) {
        guard !invalidated else { return }
        // Bound unattended repeats even if the TV only moves 1% per press.
        if case .target = request { deadline = .now + .seconds(10) }
        if busy {
            if request != .read { pending = request }
            return
        }
        busy = true
        run(request, from: nil)
    }

    private func run(_ request: Request, from prior: CECVolume.Status?) {
        queue.async { [controller, weak self] in
            guard self != nil else { return }
            let result = try? Self.perform(request, controller: controller, from: prior)
            DispatchQueue.main.async { [weak self] in
                self?.finish(request, result: result, from: prior)
            }
        }
    }

    private func finish(_ request: Request, result: CECVolume.Status?, from prior: CECVolume.Status?) {
        guard !invalidated else { return }
        if let result {
            if let pending {
                self.pending = nil
                run(pending, from: result)
                return
            }
            if case .target(let target) = request, .now < deadline,
               Self.canContinue(from: prior?.level, to: result.level, target: target) {
                run(request, from: result)
                return
            }
        }
        pending = nil
        busy = false
        update(result)
    }

    // Some TVs take larger steps. Stop on a stall, reversal or crossing
    // instead of repeatedly overshooting an unreachable percentage.
    nonisolated static func canContinue(from: Int?, to: Int, target: Int) -> Bool {
        guard let from else { return to != target }
        return (from < to && to < target) || (from > to && to > target)
    }

    nonisolated private static func perform(
        _ request: Request, controller: String, from prior: CECVolume.Status?
    ) throws -> CECVolume.Status {
        #if arch(arm64)
        let wire = try CECVolume(CECAux(controller: controller))
        switch request {
        case .read:
            return try wire.status()
        case .key(let key):
            try wire.press(key)
        case .target(let target):
            // First read reflects changes made with the TV remote.
            guard let current = prior else { return try wire.status() }
            guard current.level != target else { return current }
            try wire.press(current.level < target ? .up : .down)
        }
        // Some TVs report an intermediate value for nearly a second after release.
        Thread.sleep(forTimeInterval: 0.9)
        return try wire.status()
        #else
        throw CECVolume.Failure.unavailable
        #endif
    }
}

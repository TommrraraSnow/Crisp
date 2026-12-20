import Foundation
import CoreGraphics

/// A display ID can be reused while an earlier read is still in flight.
/// DDCService serializes access with its cache lock.
struct DDCReadCache {
    typealias Value = (current: UInt16, max: UInt16)
    typealias Token = DDCOperationGeneration.Token
    private struct Entry {
        let value: Value
        let timestamp = Date()
    }

    private var entries: [CGDirectDisplayID: [UInt8: Entry]] = [:]
    private var generation = DDCOperationGeneration()

    func token(_ id: CGDirectDisplayID) -> Token {
        generation.currentToken(for: id)
    }

    func read(_ id: CGDirectDisplayID, _ code: UInt8) -> Value? {
        guard let entry = entries[id]?[code], Date().timeIntervalSince(entry.timestamp) <= 5 else { return nil }
        return entry.value
    }

    func snapshot(_ id: CGDirectDisplayID, codes: [UInt8]) -> [UInt8: UInt16?] {
        var result: [UInt8: UInt16?] = [:]
        for code in codes {
            if let value = read(id, code) { result[code] = value.current }
        }
        return result
    }

    @discardableResult
    mutating func store(_ value: Value, for id: CGDirectDisplayID, code: UInt8, token: Token) -> Bool {
        guard generation.isCurrentTopology(token, for: id) else { return false }
        entries[id, default: [:]][code] = Entry(value: value)
        return true
    }

    mutating func clear(_ id: CGDirectDisplayID, code: UInt8) {
        entries[id]?[code] = nil
    }

    mutating func invalidate(_ id: CGDirectDisplayID) {
        generation.invalidate(displayID: id)
        entries[id] = nil
    }
}

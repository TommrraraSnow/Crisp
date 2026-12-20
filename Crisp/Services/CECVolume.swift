import Foundation
import IOKit

/// HDMI-CEC over the DisplayPort AUX tunnel (#371). A capability bit alone
/// says nothing about the CEC wire. Require a fresh reply from logical TV 0.
struct CECVolume {
    struct Status: Equatable {
        let level: Int
        let muted: Bool
    }

    enum Key: UInt8 { case up = 0x41, down = 0x42, mute = 0x43 }
    enum Failure: Error { case unavailable, busy, transmission, noReply }

    protocol Registers {
        func read(_ address: UInt32, count: Int) throws -> [UInt8]
        func write(_ address: UInt32, bytes: [UInt8]) throws
    }

    private let io: any Registers
    private let source: UInt8

    init(_ io: any Registers) throws {
        self.io = io
        // Leave the tunnel, snooping and logical addresses entirely to macOS.
        let tunnel = try io.read(0x3000, count: 2)
        let bytes = try io.read(0x300e, count: 2)
        let mask = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
        guard tunnel[0] & 1 != 0, tunnel[1] & 1 != 0,
              let address = [4, 8, 11].first(where: { mask & (1 << $0) != 0 }) else {
            throw Failure.unavailable
        }
        source = UInt8(address)
    }

    static func report(_ frame: [UInt8], info: UInt8, source: UInt8) -> Status? {
        // Message ended, no HPD loss, encoded length 2 (three bytes).
        guard info & 0xaf == 0x82, frame.count == 3, frame[0] == source, frame[1] == 0x7a else { return nil }
        let level = Int(frame[2] & 0x7f)
        guard level <= 100 else { return nil } // 0x7f means unknown.
        return Status(level: level, muted: frame[2] & 0x80 != 0)
    }

    private func byte(_ address: UInt32) throws -> UInt8 {
        try io.read(address, count: 1)[0]
    }

    private func send(_ payload: [UInt8]) throws {
        let frame = [source << 4] + payload
        let deadline = ContinuousClock.now + .milliseconds(350)
        while try byte(0x3003) & 0x80 != 0 {
            guard .now < deadline else { throw Failure.busy }
            Thread.sleep(forTimeInterval: 0.005)
        }
        // Clear only transmit flags. corercd owns the receive queue.
        try io.write(0x3004, bytes: [0xf0])
        try io.write(0x3020, bytes: frame)
        let descriptor = UInt8(frame.count - 1) | 0x10
        try io.write(0x3003, bytes: [descriptor | 0x80])
        let end = ContinuousClock.now + .milliseconds(600)
        repeat {
            let flags = try byte(0x3004)
            guard flags & 0xe0 == 0 else { throw Failure.transmission }
            // macOS can acknowledge the IRQ before we see it. Completion
            // alone never establishes support: only the TV's reply does.
            if flags & 0x10 != 0 { return }
            if try byte(0x3003) == descriptor { return }
            Thread.sleep(forTimeInterval: 0.002)
        } while .now < end
        throw Failure.transmission
    }

    func press(_ key: Key) throws {
        do {
            try send([0x44, key.rawValue])
        } catch Failure.busy {
            // No press was sent while another client owned the transmitter.
            throw Failure.busy
        } catch {
            // Even on timeout the press may have reached the TV.
            try? send([0x45])
            throw error
        }
        Thread.sleep(forTimeInterval: 0.035)
        do { try send([0x45]) } catch { try send([0x45]) }
        Thread.sleep(forTimeInterval: 0.04)
    }

    func status(afterBurst: Bool = false) throws -> Status {
        // A receiver can spend seconds processing the queued keys. Wait for
        // its reply rather than piling up duplicate queries behind them.
        // macOS can consume the receive IRQ before we see it. If the last
        // packet already holds a level, get a different, read-only reply
        // first. Re-reading an unchanged buffer is never proof of life.
        if try io.read(0x3010, count: 2) == [source, 0x7a] {
            try send([0x8f]) // Give Device Power Status, no power change.
            let deadline = ContinuousClock.now + .milliseconds(afterBurst ? 2_200 : 450)
            while try io.read(0x3010, count: 2) == [source, 0x7a] {
                guard .now < deadline else { throw Failure.noReply }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        try send([0x71]) // Give Audio Status
        let end = ContinuousClock.now + .milliseconds(afterBurst ? 2_200 : 700)
        repeat {
            let info = try byte(0x3002)
            let frame = try io.read(0x3010, count: 3)
            if let status = Self.report(frame, info: info, source: source) { return status }
            Thread.sleep(forTimeInterval: 0.01)
        } while .now < end
        throw Failure.noReply
    }
}

#if arch(arm64)
/// Match the display and the AUX endpoint by the same controller that ties
/// the HDMI audio output to a screen. Never guess from enumeration order.
final class CECAux: CECVolume.Registers {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Read = @convention(c) (CFTypeRef, UInt32, UnsafeMutableRawPointer, UInt32) -> Int32
    private typealias Write = @convention(c) (CFTypeRef, UInt32, UnsafeRawPointer, UInt32) -> Int32
    private let device: CFTypeRef
    private let get: Read
    private let put: Write

    init(controller: String) throws {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            throw CECVolume.Failure.unavailable
        }
        defer { dlclose(handle) }
        guard let createSymbol = dlsym(handle, "IODPDeviceCreateWithService"),
              let readSymbol = dlsym(handle, "IODPDeviceReadDPCD"),
              let writeSymbol = dlsym(handle, "IODPDeviceWriteDPCD") else { throw CECVolume.Failure.unavailable }
        let create = unsafeBitCast(createSymbol, to: Create.self)
        get = unsafeBitCast(readSymbol, to: Read.self)
        put = unsafeBitCast(writeSymbol, to: Write.self)
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPDPDeviceProxy"), &iterator) == 0
        else { throw CECVolume.Failure.unavailable }
        defer { IOObjectRelease(iterator) }
        var match: CFTypeRef?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var path = [CChar](repeating: 0, count: 512)
            guard IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS,
                  let name = String(bytes: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8),
                  VolumeKeyRouting.displayController(inRegistryPath: name) == controller else { continue }
            guard match == nil else { throw CECVolume.Failure.unavailable }
            guard let device = create(kCFAllocatorDefault, entry) else { throw CECVolume.Failure.unavailable }
            match = device.takeRetainedValue()
        }
        guard let match else { throw CECVolume.Failure.unavailable }
        device = match
    }

    func read(_ address: UInt32, count: Int) throws -> [UInt8] {
        var data = [UInt8](repeating: 0, count: count)
        guard get(device, address, &data, UInt32(count)) == 0 else { throw CECVolume.Failure.unavailable }
        return data
    }

    func write(_ address: UInt32, bytes: [UInt8]) throws {
        guard (address == 0x3020 && (2...3).contains(bytes.count)) ||
              ((address == 0x3003 || address == 0x3004) && bytes.count == 1),
              put(device, address, bytes, UInt32(bytes.count)) == 0 else { throw CECVolume.Failure.transmission }
    }
}
#endif

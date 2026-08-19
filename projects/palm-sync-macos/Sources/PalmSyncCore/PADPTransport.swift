import Foundation

// SLP/PADP/CMP framing, ported from pilot-link's libpisock (slp.c, padp.c,
// cmp.c) — reference implementation only, not linked against pilot-link.
// This is what turns a raw byte stream (Bluetooth RFCOMM, serial, ...) into
// the message-level HotSyncTransport that DLPSession expects. Desktop plays
// the "accept" role: the Palm device connects to us and sends the first
// CMP wake packet.

/// A raw, unframed byte-stream link — the actual physical/wireless
/// connection. SLP/PADP/CMP framing lives in `PADPTransport`, not here.
public protocol RawByteTransport: Sendable {
    func open() async throws
    func close() async
    func sendBytes(_ data: Data) async throws
    /// Reads at least 1 byte and up to `maxLength`, blocking until data
    /// arrives or the connection closes/times out. May short-read.
    func receiveBytes(maxLength: Int) async throws -> Data
}

public enum PADPError: Error, LocalizedError, Equatable {
    case slpChecksumMismatch
    case slpCRCMismatch
    case slpSignatureLost
    case padpTimeout
    case padpUnexpectedPacket
    case padpMemoryError
    case cmpIncompatibleVersion
    case cmpAborted

    public var errorDescription: String? {
        switch self {
        case .slpChecksumMismatch: "SLP header checksum mismatch"
        case .slpCRCMismatch: "SLP packet CRC mismatch"
        case .slpSignatureLost: "SLP framing signature not found"
        case .padpTimeout: "PADP timed out waiting for a response"
        case .padpUnexpectedPacket: "PADP received an unexpected packet"
        case .padpMemoryError: "Device reported a memory error"
        case .cmpIncompatibleVersion: "Device's CMP version is incompatible"
        case .cmpAborted: "Device aborted the connection"
        }
    }
}

// MARK: - CRC16 (CCITT, poly 0x1021, init 0) — matches pilot-link's crc16()

enum CRC16 {
    static func compute(_ bytes: [UInt8]) -> UInt16 {
        var crc: Int = 0
        for byte in bytes {
            crc ^= Int(byte) << 8
            for _ in 0..<8 {
                if crc & 0x8000 != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return UInt16(crc & 0xFFFF)
    }
}

// MARK: - SLP framing

enum SLPFrame {
    static let headerLength = 10
    static let footerLength = 2
    static let sig: [UInt8] = [0xBE, 0xEF, 0xED]
    static let socketDLP: UInt8 = 0x03
    static let typePADP: UInt8 = 0x02

    /// Builds a full SLP frame (header + payload + CRC16 footer) around a
    /// PADP-layer payload.
    static func encode(dest: UInt8 = socketDLP, src: UInt8 = socketDLP, type: UInt8 = typePADP, txid: UInt8, payload: Data) -> Data {
        var header: [UInt8] = sig
        header.append(dest)
        header.append(src)
        header.append(type)
        header.append(UInt8((payload.count >> 8) & 0xFF))
        header.append(UInt8(payload.count & 0xFF))
        header.append(txid)
        let checksum = header.prefix(9).reduce(0) { UInt8((Int($0) + Int($1)) & 0xFF) }
        header.append(checksum)

        var frame = Data(header)
        frame.append(payload)
        let crc = CRC16.compute(header + [UInt8](payload))
        frame.append(UInt8((crc >> 8) & 0xFF))
        frame.append(UInt8(crc & 0xFF))
        return frame
    }

    struct Decoded {
        let dest: UInt8
        let src: UInt8
        let type: UInt8
        let txid: UInt8
        let payload: Data
    }

    /// Reads exactly one SLP frame from a byte-exact reader, resyncing past
    /// noise if the 3-byte signature isn't immediately found (mirrors
    /// slp_rx's sliding-window resync in libpisock).
    static func readFrame(readExact: (Int) async throws -> Data) async throws -> Decoded {
        var window: [UInt8] = []
        while window.count < 3 {
            let chunk = try await readExact(3 - window.count)
            window.append(contentsOf: chunk)
            while window.count >= 3, !(window[0] == sig[0] && window[1] == sig[1] && window[2] == sig[2]) {
                window.removeFirst()
            }
        }

        var header = window
        header.append(contentsOf: [UInt8](try await readExact(headerLength - 3)))

        let checksum = header.prefix(9).reduce(0) { UInt8((Int($0) + Int($1)) & 0xFF) }
        guard checksum == header[9] else { throw PADPError.slpChecksumMismatch }

        let dest = header[3]
        let src = header[4]
        let type = header[5]
        let length = (Int(header[6]) << 8) | Int(header[7])
        let txid = header[8]

        let payload = try await readExact(length)
        let footer = try await readExact(footerLength)
        let receivedCRC = (UInt16(footer[0]) << 8) | UInt16(footer[1])
        let computedCRC = CRC16.compute(header + [UInt8](payload))
        guard receivedCRC == computedCRC else { throw PADPError.slpCRCMismatch }

        return Decoded(dest: dest, src: src, type: type, txid: txid, payload: payload)
    }
}

// MARK: - PADP framing (fragmentation, ACK, retry)

enum PADPPacketType: UInt8 {
    case data = 0x01
    case ack = 0x02
    case tickle = 0x04
}

enum PADPFlag {
    static let first: UInt8 = 0x80
    static let last: UInt8 = 0x40
    static let memError: UInt8 = 0x20
}

/// Wraps a `RawByteTransport` with SLP/PADP framing and the CMP handshake,
/// presenting the message-level `HotSyncTransport` interface DLPSession
/// expects: one `send`/`receive` call moves one complete DLP request or
/// response, regardless of how many PADP fragments it took on the wire.
public actor PADPTransport: HotSyncTransport {
    private let raw: any RawByteTransport
    private var readBuffer: [UInt8] = []
    private var txid: UInt8 = 0xff

    private static let mtu = 1024
    private static let txTimeoutSeconds: Double = 2
    private static let txRetries = 10

    public init(raw: any RawByteTransport) {
        self.raw = raw
    }

    public func open() async throws {
        try await raw.open()
        try await performCMPHandshake()
    }

    public func close() async {
        await raw.close()
    }

    public func send(_ data: Data) async throws {
        try await padpTransmit(data)
    }

    public func receive(maxLength: Int) async throws -> Data {
        try await padpReceive()
    }

    // MARK: Byte-exact reading over the raw transport

    private func readExact(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while readBuffer.count < count {
            let chunk = try await raw.receiveBytes(maxLength: max(count - readBuffer.count, 512))
            readBuffer.append(contentsOf: chunk)
        }
        let result = Data(readBuffer.prefix(count))
        readBuffer.removeFirst(count)
        return result
    }

    // MARK: CMP handshake (we are the accepting/desktop side)

    private func performCMPHandshake() async throws {
        // Device sends WAKE first; its SLP txid is fixed at 0xff by convention.
        let wakeFrame = try await SLPFrame.readFrame(readExact: readExact)
        guard wakeFrame.payload.count >= 4 else { throw PADPError.padpUnexpectedPacket }
        // wakeFrame.payload is a PADP packet: [type, flags, sizeHi, sizeLo, ...cmpBytes]
        let cmpBytes = try extractPADPPayload(from: wakeFrame.payload)
        guard cmpBytes.count >= 10 else { throw PADPError.padpUnexpectedPacket }

        // ACK the wake.
        try await sendPADPAck(forTxid: wakeFrame.txid, echoingHeader: [UInt8](wakeFrame.payload.prefix(4)))

        let cmpType = cmpBytes[0]
        guard cmpType == 0x01 else { throw PADPError.padpUnexpectedPacket } // WAKE
        let version = (UInt16(cmpBytes[2]) << 8) | UInt16(cmpBytes[3])
        let offeredBaud = (UInt32(cmpBytes[6]) << 24) | (UInt32(cmpBytes[7]) << 16) | (UInt32(cmpBytes[8]) << 8) | UInt32(cmpBytes[9])
        guard (version & 0xFF00) == 0x0100 else { throw PADPError.cmpIncompatibleVersion }

        // Reply with INIT, echoing the offered baud (meaningless over RFCOMM,
        // which has no real baud rate, but the device expects the field).
        txid = wakeFrame.txid == 0xfe ? 1 : wakeFrame.txid &+ 1
        var initPayload: [UInt8] = [0x02, 0x10] // type=INIT, flags=LONG_PACKET_SUPPORT
        let clampedVersion: UInt16 = 0x0102 // PI_CMP_VERSION
        initPayload.append(UInt8(clampedVersion >> 8))
        initPayload.append(UInt8(clampedVersion & 0xFF))
        initPayload.append(0)
        initPayload.append(0) // reserved
        initPayload.append(UInt8((offeredBaud >> 24) & 0xFF))
        initPayload.append(UInt8((offeredBaud >> 16) & 0xFF))
        initPayload.append(UInt8((offeredBaud >> 8) & 0xFF))
        initPayload.append(UInt8(offeredBaud & 0xFF))

        try await padpTransmit(Data(initPayload))
    }

    /// Strips the 4-byte PADP header from a single-fragment payload.
    private func extractPADPPayload(from slpPayload: Data) throws -> Data {
        let bytes = [UInt8](slpPayload)
        guard bytes.count >= 4 else { throw PADPError.padpUnexpectedPacket }
        let flags = bytes[1]
        let headerSize = (flags & 0x10 != 0) ? 6 : 4 // PADP_FL_LONG
        guard bytes.count >= headerSize else { throw PADPError.padpUnexpectedPacket }
        return Data(bytes[headerSize...])
    }

    private func sendPADPAck(forTxid ackTxid: UInt8, echoingHeader header: [UInt8]) async throws {
        var ackPacket: [UInt8] = [PADPPacketType.ack.rawValue]
        ackPacket.append(contentsOf: header.dropFirst()) // echo flags + size fields
        let frame = SLPFrame.encode(txid: ackTxid, payload: Data(ackPacket))
        try await raw.sendBytes(frame)
    }

    // MARK: PADP data transmit (fragmenting, awaiting ACK, retrying)

    private func padpTransmit(_ message: Data) async throws {
        txid = (txid == 0 || txid >= 0xfe) ? 0x10 : txid &+ 1
        let activeTxid = txid

        var offset = 0
        var first = true
        let bytes = [UInt8](message)

        repeat {
            let chunkEnd = min(offset + Self.mtu, bytes.count)
            let chunk = Array(bytes[offset..<chunkEnd])
            let isLast = chunkEnd == bytes.count

            var flags: UInt8 = 0
            if first { flags |= PADPFlag.first }
            if isLast { flags |= PADPFlag.last }

            var packet: [UInt8] = [PADPPacketType.data.rawValue, flags]
            let sizeField = first ? bytes.count : offset
            packet.append(UInt8((sizeField >> 8) & 0xFF))
            packet.append(UInt8(sizeField & 0xFF))
            packet.append(contentsOf: chunk)

            var acked = false
            var retriesLeft = Self.txRetries
            while !acked, retriesLeft > 0 {
                retriesLeft -= 1
                let frame = SLPFrame.encode(txid: activeTxid, payload: Data(packet))
                try await raw.sendBytes(frame)

                do {
                    let reply = try await withTimeout(seconds: Self.txTimeoutSeconds) {
                        try await SLPFrame.readFrame(readExact: self.readExact)
                    }
                    guard reply.payload.count >= 4 else { continue }
                    let replyType = reply.payload[0]
                    let replyFlags = reply.payload[1]
                    if replyType == PADPPacketType.ack.rawValue, reply.txid == activeTxid {
                        if replyFlags & PADPFlag.memError != 0 { throw PADPError.padpMemoryError }
                        acked = true
                    }
                    // Anything else (stray tickle, mismatched txid) — just retry.
                } catch is TimeoutError {
                    continue
                }
            }
            guard acked else { throw PADPError.padpTimeout }

            offset = chunkEnd
            first = false
        } while offset < bytes.count || bytes.isEmpty && first
    }

    // MARK: PADP data receive (reassembling fragments, ACKing each)

    private func padpReceive() async throws -> Data {
        var result = Data()
        var expectFirst = true
        var expectedTxid: UInt8?

        while true {
            let frame = try await SLPFrame.readFrame(readExact: readExact)
            guard frame.payload.count >= 4 else { continue }
            let bytes = [UInt8](frame.payload)
            let type = bytes[0]
            let flags = bytes[1]

            if type == PADPPacketType.tickle.rawValue { continue }
            if flags & PADPFlag.memError != 0 { throw PADPError.padpMemoryError }
            guard type == PADPPacketType.data.rawValue else { continue }

            if expectFirst {
                guard flags & PADPFlag.first != 0 else { continue }
                expectedTxid = frame.txid
                expectFirst = false
            } else {
                guard frame.txid == expectedTxid, flags & PADPFlag.first == 0 else { continue }
            }

            let headerSize = (flags & 0x10 != 0) ? 6 : 4
            guard bytes.count >= headerSize else { continue }
            result.append(contentsOf: bytes[headerSize...])

            try await sendPADPAck(forTxid: frame.txid, echoingHeader: Array(bytes.prefix(4)))

            if flags & PADPFlag.last != 0 { break }
        }
        return result
    }
}

// MARK: - Timeout helper

struct TimeoutError: Error {}

func withTimeout<T: Sendable>(seconds: Double, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw TimeoutError()
        }
        guard let result = try await group.next() else { throw TimeoutError() }
        group.cancelAll()
        return result
    }
}

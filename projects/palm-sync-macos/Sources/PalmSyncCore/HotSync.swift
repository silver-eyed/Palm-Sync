import Foundation

// Phase 3 surface: the DLP (Desktop Link Protocol) session is written against
// an abstract transport so the protocol layer can be developed and tested
// before the USB transport (IOUSBHost) lands. Wire format references:
// Palm OS DLP 1.x as implemented by pilot-link (protocol reference only).

/// Byte-level link to a Palm device (USB bulk pipe or serial SLP/PADP).
public protocol HotSyncTransport: Sendable {
    func open() async throws
    func close() async
    func send(_ data: Data) async throws
    func receive(maxLength: Int) async throws -> Data
}

public enum HotSyncError: Error, LocalizedError, Equatable {
    case transportClosed
    case malformedResponse
    case dlpError(code: UInt16)
    case argumentTooLarge

    public var errorDescription: String? {
        switch self {
        case .transportClosed: "HotSync transport is not open"
        case .malformedResponse: "Malformed DLP response"
        case let .dlpError(code): "DLP error 0x\(String(code, radix: 16))"
        case .argumentTooLarge: "DLP request has too many or oversized arguments"
        }
    }
}

/// DLP function IDs needed for the read-only milestones (3a/3b).
public enum DLPCommand: UInt8, Sendable {
    case readUserInfo = 0x10
    case readSysInfo = 0x12
    case readDBList = 0x16
    case openDB = 0x17
    case closeDB = 0x19
    case readRecordByIndex = 0x20
    case endOfSync = 0x2F
}

public struct PalmUserInfo: Sendable, Equatable {
    public var userName: String
    public var userID: UInt32
    public var lastSyncDate: Date?

    public init(userName: String, userID: UInt32, lastSyncDate: Date? = nil) {
        self.userName = userName
        self.userID = userID
        self.lastSyncDate = lastSyncDate
    }
}

/// One entry from `dlpFuncReadDBList` — enough to reconstruct a PDB header.
public struct DLPDatabaseInfo: Sendable, Equatable {
    public var name: String
    public var type: String
    public var creator: String
    public var index: Int
    public var isResource: Bool
    public var creationDate: Date?
    public var modificationDate: Date?

    public var kind: PalmDatabaseKind { PalmDatabaseKind(name: name, type: type, creator: creator) }
}

/// Protocol-level session over SLP/PADP/CMP (see `PADPTransport`) or any
/// other `HotSyncTransport`. Implements the read-only DLP command subset
/// needed to enumerate databases and pull records for a backup.
public struct DLPSession: Sendable {
    let transport: any HotSyncTransport

    public init(transport: any HotSyncTransport) {
        self.transport = transport
    }

    /// Builds a DLP request frame: function ID, arg count, then one typed
    /// small/tiny argument. `argIDOverride` matches pilot-link's quirk where
    /// ReadRecord uses arg ID 0x21 instead of the usual default of 0x20.
    static func requestFrame(command: DLPCommand, argument: Data? = nil, argIDOverride: UInt8? = nil) throws -> Data {
        guard let argument else {
            return Data([command.rawValue, 0])
        }
        guard argument.count <= Int(UInt8.max) else { throw HotSyncError.argumentTooLarge }
        var frame = Data([command.rawValue, 1])
        frame.append(argIDOverride ?? 0x20)
        frame.append(UInt8(argument.count))
        frame.append(argument)
        return frame
    }

    /// Strips the DLP response header (echoed cmd, argc, error code) and
    /// the per-argument header, returning the first argument's payload.
    /// This validates the error code pilot-link's `dlp_exec` checks.
    static func parseResponse(_ raw: Data, expecting command: DLPCommand) throws -> Data {
        let bytes = [UInt8](raw)
        guard bytes.count >= 4 else { throw HotSyncError.malformedResponse }
        let argc = Int(bytes[1])
        let errCode = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        guard errCode == 0 else { throw HotSyncError.dlpError(code: errCode) }
        guard argc >= 1, bytes.count >= 6 else { return Data() }

        var offset = 4
        let flagByte = bytes[offset]
        let length: Int
        let headerSize: Int
        if flagByte & 0x40 != 0 { // LONG
            guard bytes.count >= offset + 6 else { throw HotSyncError.malformedResponse }
            length = (Int(bytes[offset + 2]) << 24) | (Int(bytes[offset + 3]) << 16)
                | (Int(bytes[offset + 4]) << 8) | Int(bytes[offset + 5])
            headerSize = 6
        } else if flagByte & 0x80 != 0 { // SHORT
            guard bytes.count >= offset + 4 else { throw HotSyncError.malformedResponse }
            length = (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            headerSize = 4
        } else { // TINY
            guard bytes.count >= offset + 2 else { throw HotSyncError.malformedResponse }
            length = Int(bytes[offset + 1])
            headerSize = 2
        }
        offset += headerSize
        guard bytes.count >= offset + length else { throw HotSyncError.malformedResponse }
        return Data(bytes[offset..<(offset + length)])
    }

    private func exec(_ command: DLPCommand, argument: Data? = nil, argIDOverride: UInt8? = nil, maxResponse: Int = 8192) async throws -> Data {
        try await transport.send(Self.requestFrame(command: command, argument: argument, argIDOverride: argIDOverride))
        let response = try await transport.receive(maxLength: maxResponse)
        return try Self.parseResponse(response, expecting: command)
    }

    public func readUserInfo() async throws -> PalmUserInfo {
        let payload = try await exec(.readUserInfo)
        return try Self.parseUserInfo(payload)
    }

    /// One page of the device's database list. `start` is the index to
    /// resume from; call repeatedly while `more` is true.
    public func readDBList(cardNumber: Int = 0, start: Int = 0) async throws -> (databases: [DLPDatabaseInfo], more: Bool) {
        // flags: 0x80 = list RAM databases (dlpDBListRAM)
        var arg = Data([0x80, UInt8(cardNumber)])
        arg.append(UInt8((start >> 8) & 0xFF))
        arg.append(UInt8(start & 0xFF))
        let payload: Data
        do {
            payload = try await exec(.readDBList, argument: arg, maxResponse: 8192)
        } catch HotSyncError.dlpError(let code) where code == 3 {
            // dlpErrNotFound: no more databases — not an error for our purposes.
            return ([], false)
        }
        return try Self.parseDBList(payload)
    }

    public func openDB(cardNumber: Int = 0, mode: UInt8 = 0x80, name: String) async throws -> UInt8 {
        var arg = Data([UInt8(cardNumber), mode])
        arg.append(contentsOf: Array(name.utf8))
        arg.append(0) // NUL terminator
        let payload = try await exec(.openDB, argument: arg)
        guard let handle = payload.first else { throw HotSyncError.malformedResponse }
        return handle
    }

    public func closeDB(handle: UInt8) async throws {
        _ = try await exec(.closeDB, argument: Data([handle]))
    }

    /// Reads one record by index. Returns nil once the index is out of range
    /// (dlpErrNotFound), which callers use as the loop-termination signal.
    public func readRecordByIndex(handle: UInt8, index: Int, maxRecordSize: Int = 0xFFDC) async throws -> Data? {
        var arg = Data([handle, 0])
        arg.append(UInt8((index >> 8) & 0xFF))
        arg.append(UInt8(index & 0xFF))
        arg.append(0) // offset hi
        arg.append(0) // offset lo
        arg.append(UInt8((maxRecordSize >> 8) & 0xFF))
        arg.append(UInt8(maxRecordSize & 0xFF))
        do {
            let payload = try await exec(.readRecordByIndex, argument: arg, argIDOverride: 0x21, maxResponse: 0x10000)
            // Response: recuid(4), attr(1), category(1), then record data.
            guard payload.count >= 6 else { throw HotSyncError.malformedResponse }
            return payload.subdata(in: (payload.startIndex + 6)..<payload.endIndex)
        } catch HotSyncError.dlpError(let code) where code == 3 {
            return nil // dlpErrNotFound — past the last record
        }
    }

    public func endSync() async throws {
        try await transport.send(Self.requestFrame(command: .endOfSync, argument: Data([0x00, 0x00])))
        _ = try? await transport.receive(maxLength: 64)
        await transport.close()
    }

    /// DLP ReadUserInfo response payload: userID(4), viewerID(4), lastSyncPC(4),
    /// succSyncDate(8), lastSyncDate(8), userNameLen(1), passwordLen(1), name.
    static func parseUserInfo(_ payload: Data) throws -> PalmUserInfo {
        guard payload.count >= 30 else { throw HotSyncError.malformedResponse }
        let userID = payload.readUInt32(at: 0) ?? 0
        let nameLength = Int(payload[payload.startIndex + 28])
        guard payload.count >= 30 + nameLength else { throw HotSyncError.malformedResponse }
        let nameBytes = payload[(payload.startIndex + 30)..<(payload.startIndex + 30 + nameLength)]
        let name = PalmEncoding.string(from: nameBytes.prefix { $0 != 0 })
        return PalmUserInfo(userName: name, userID: userID)
    }

    /// See DLPSession.readDBList — mirrors dlp_ReadDBList's byte layout.
    static func parseDBList(_ payload: Data) throws -> (databases: [DLPDatabaseInfo], more: Bool) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 4 else { return ([], false) }
        let more = bytes[2] != 0
        let count = Int(bytes[3])

        var results: [DLPDatabaseInfo] = []
        var p = 0
        for _ in 0..<count {
            guard p + 80 <= bytes.count else { break }
            let flags = (Int(bytes[p + 6]) << 8) | Int(bytes[p + 7])
            let type = fourCC(bytes, p + 8)
            let creator = fourCC(bytes, p + 12)
            let index = (Int(bytes[p + 46]) << 8) | Int(bytes[p + 47])
            let nameBytes = bytes[(p + 48)..<min(p + 80, bytes.count)]
            let name = PalmEncoding.string(from: Data(nameBytes).prefix { $0 != 0 })
            let creationDate = dlpDate(bytes, p + 22)
            let modificationDate = dlpDate(bytes, p + 30)

            results.append(DLPDatabaseInfo(
                name: name,
                type: type,
                creator: creator,
                index: index,
                isResource: flags & 0x0001 != 0,
                creationDate: creationDate,
                modificationDate: modificationDate
            ))

            let entrySize = Int(bytes[p + 4])
            guard entrySize > 0 else { break }
            p += entrySize
        }
        return (results, more)
    }

    private static func fourCC(_ bytes: [UInt8], _ offset: Int) -> String {
        guard offset + 4 <= bytes.count else { return "" }
        let scalars = bytes[offset..<(offset + 4)].map { UnicodeScalar($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    /// DLP packed date: year(2 BE), month(1), day(1), hour(1), min(1), sec(1), unused(1).
    private static func dlpDate(_ bytes: [UInt8], _ offset: Int) -> Date? {
        guard offset + 8 <= bytes.count else { return nil }
        let year = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        guard year > 0 else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = Int(bytes[offset + 2])
        components.day = Int(bytes[offset + 3])
        components.hour = Int(bytes[offset + 4])
        components.minute = Int(bytes[offset + 5])
        components.second = Int(bytes[offset + 6])
        return Calendar(identifier: .gregorian).date(from: components)
    }
}

/// Scripted transport for protocol tests and UI demos without hardware.
public actor MockHotSyncTransport: HotSyncTransport {
    private var isOpen = false
    private var responses: [Data]
    public private(set) var sentFrames: [Data] = []

    public init(responses: [Data]) {
        self.responses = responses
    }

    public func open() async throws { isOpen = true }
    public func close() async { isOpen = false }

    public func send(_ data: Data) async throws {
        guard isOpen else { throw HotSyncError.transportClosed }
        sentFrames.append(data)
    }

    public func receive(maxLength: Int) async throws -> Data {
        guard isOpen else { throw HotSyncError.transportClosed }
        guard !responses.isEmpty else { throw HotSyncError.malformedResponse }
        return responses.removeFirst()
    }
}

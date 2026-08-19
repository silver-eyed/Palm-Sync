import Foundation

/// Builds a valid Palm .pdb file from live DLP data (ReadDBList metadata +
/// ReadRecordByIndex payloads), mirroring PDBFile's read layout exactly so
/// the result round-trips through the existing PDBFile parser and, in turn,
/// the existing import pipeline unchanged.
public enum PDBWriter {
    public struct RecordInput: Sendable {
        public let data: Data
        public init(data: Data) { self.data = data }
    }

    public static func write(name: String, type: String, creator: String, creationDate: Date?, modificationDate: Date?, records: [RecordInput]) -> Data {
        let headerSize = 78
        let listSize = records.count * 8

        var body = Data()
        var offsets: [Int] = []
        var runningOffset = headerSize + listSize
        for record in records {
            offsets.append(runningOffset)
            body.append(record.data)
            runningOffset += record.data.count
        }

        var header = Data(count: headerSize)
        header.replaceSubrange(0..<min(32, name.utf8.count), with: Array(name.utf8.prefix(31)))
        // attributes (2 bytes @32) left 0 — not a resource DB.
        header.replaceSubrange(36..<40, with: macSecondsBytes(creationDate))
        header.replaceSubrange(40..<44, with: macSecondsBytes(modificationDate))
        header.replaceSubrange(44..<48, with: macSecondsBytes(modificationDate)) // lastBackupDate, best-effort
        // modificationNumber (4 bytes @48) left 0.
        // appInfoOffset (4 bytes @52) left 0 — no app info block written.
        // sortInfoOffset (4 bytes @56) left 0.
        header.replaceSubrange(60..<64, with: Array(fourCCBytes(type)))
        header.replaceSubrange(64..<68, with: Array(fourCCBytes(creator)))
        // uniqueIDSeed (4 bytes @68), nextRecordListID (4 bytes @72) left 0.
        header.replaceSubrange(76..<78, with: [UInt8((records.count >> 8) & 0xFF), UInt8(records.count & 0xFF)])

        var recordList = Data()
        for (index, offset) in offsets.enumerated() {
            var entry = Data()
            entry.append(UInt8((offset >> 24) & 0xFF))
            entry.append(UInt8((offset >> 16) & 0xFF))
            entry.append(UInt8((offset >> 8) & 0xFF))
            entry.append(UInt8(offset & 0xFF))
            entry.append(0) // attributes
            let uniqueID = UInt32(index + 1)
            entry.append(UInt8((uniqueID >> 16) & 0xFF))
            entry.append(UInt8((uniqueID >> 8) & 0xFF))
            entry.append(UInt8(uniqueID & 0xFF))
            recordList.append(entry)
        }

        var file = Data()
        file.append(header)
        file.append(recordList)
        file.append(body)
        return file
    }

    private static func fourCCBytes(_ code: String) -> Data {
        var bytes = Array(code.utf8.prefix(4))
        while bytes.count < 4 { bytes.append(0x20) } // space-pad, matches Palm convention
        return Data(bytes)
    }

    /// Inverse of PalmEncoding.date(fromMacSeconds:), reusing its epoch
    /// constant so the two stay in lockstep.
    private static func macSecondsBytes(_ date: Date?) -> [UInt8] {
        guard let date else { return [0, 0, 0, 0] }
        let seconds = UInt32(max(0, date.timeIntervalSince1970 + PalmEncoding.macEpochOffset))
        return [
            UInt8((seconds >> 24) & 0xFF), UInt8((seconds >> 16) & 0xFF),
            UInt8((seconds >> 8) & 0xFF), UInt8(seconds & 0xFF)
        ]
    }
}

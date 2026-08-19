import Foundation
import Testing
@testable import PalmSyncCore

struct PADPTransportTests {
    @Test func slpEncodeDecodeRoundTrips() async throws {
        let payload = Data([0x01, 0x80, 0x00, 0x05, 1, 2, 3, 4, 5])
        let frame = SLPFrame.encode(txid: 0x42, payload: payload)

        var remaining = frame
        let decoded = try await SLPFrame.readFrame { count in
            let chunk = remaining.prefix(count)
            remaining.removeFirst(chunk.count)
            return Data(chunk)
        }

        #expect(decoded.txid == 0x42)
        #expect(decoded.payload == payload)
        #expect(decoded.dest == SLPFrame.socketDLP)
        #expect(decoded.src == SLPFrame.socketDLP)
    }

    @Test func slpReaderResyncsPastNoiseBeforeSignature() async throws {
        let payload = Data([0xAA, 0xBB])
        var stream = Data([0x00, 0x11]) // noise before the real signature
        stream.append(SLPFrame.encode(txid: 0x01, payload: payload))

        let decoded = try await SLPFrame.readFrame { count in
            let chunk = stream.prefix(count)
            stream.removeFirst(chunk.count)
            return Data(chunk)
        }
        #expect(decoded.payload == payload)
    }

    @Test func slpDetectsCorruptedCRC() async throws {
        var frame = SLPFrame.encode(txid: 0x01, payload: Data([1, 2, 3]))
        frame[frame.count - 1] ^= 0xFF // corrupt the CRC footer

        await #expect(throws: PADPError.slpCRCMismatch) {
            _ = try await SLPFrame.readFrame { count in
                let chunk = frame.prefix(count)
                frame.removeFirst(chunk.count)
                return Data(chunk)
            }
        }
    }

    @Test func crc16MatchesKnownVector() {
        // "123456789" is the standard CRC-CCITT (XModem, poly 0x1021, init 0)
        // check value: 0x31C3.
        let crc = CRC16.compute(Array("123456789".utf8))
        #expect(crc == 0x31C3)
    }

    @Test func pdbWriterRoundTripsThroughPDBFile() throws {
        let records = [
            PDBWriter.RecordInput(data: Data("first".utf8)),
            PDBWriter.RecordInput(data: Data("second".utf8))
        ]
        let now = Date()
        let fileData = PDBWriter.write(
            name: "MemoDB",
            type: "DATA",
            creator: "memo",
            creationDate: now,
            modificationDate: now,
            records: records
        )

        let file = try PDBFile(data: fileData)
        #expect(file.name == "MemoDB")
        #expect(file.type == "DATA")
        #expect(file.creator == "memo")
        #expect(file.kind == .memo)
        #expect(file.records.count == 2)
        #expect(file.records[0].data == Data("first".utf8))
        #expect(file.records[1].data == Data("second".utf8))
        // Mac-epoch seconds truncate sub-second precision — compare loosely.
        #expect(abs((file.modificationDate ?? .distantPast).timeIntervalSince(now)) < 1)
    }
}

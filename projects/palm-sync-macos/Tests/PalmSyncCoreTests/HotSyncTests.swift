import Foundation
import Testing
@testable import PalmSyncCore

struct HotSyncTests {
    /// Wraps a DLP argument payload in the real response wire format: 4-byte
    /// header (echoed cmd, argc=1, err=0) then a TINY arg header (argid, len).
    private func dlpResponse(command: DLPCommand, argID: UInt8 = 0x20, payload: Data) -> Data {
        var response = Data([command.rawValue | 0x80, 1, 0, 0])
        response.append(argID)
        response.append(UInt8(payload.count))
        response.append(payload)
        return response
    }

    private func dlpErrorResponse(command: DLPCommand, code: UInt16) -> Data {
        Data([command.rawValue | 0x80, 0, UInt8(code >> 8), UInt8(code & 0xFF)])
    }

    private func userInfoPayload(name: String, userID: UInt32) -> Data {
        var payload = Data()
        payload.append(contentsOf: [
            UInt8((userID >> 24) & 0xFF), UInt8((userID >> 16) & 0xFF),
            UInt8((userID >> 8) & 0xFF), UInt8(userID & 0xFF)
        ])
        payload.append(contentsOf: Array(repeating: 0, count: 24)) // viewer/lastPC/dates
        let nameBytes = Array(name.utf8) + [0]
        payload.append(UInt8(nameBytes.count))
        payload.append(0) // password length
        payload.append(contentsOf: nameBytes)
        return payload
    }

    @Test func readsUserInfoThroughTransport() async throws {
        let transport = MockHotSyncTransport(responses: [
            dlpResponse(command: .readUserInfo, payload: userInfoPayload(name: "Luiz", userID: 42))
        ])
        try await transport.open()
        let session = DLPSession(transport: transport)
        let info = try await session.readUserInfo()
        #expect(info.userName == "Luiz")
        #expect(info.userID == 42)

        let frames = await transport.sentFrames
        #expect(frames.first?.first == DLPCommand.readUserInfo.rawValue)
    }

    @Test func closedTransportThrows() async throws {
        let transport = MockHotSyncTransport(responses: [])
        let session = DLPSession(transport: transport)
        await #expect(throws: HotSyncError.transportClosed) {
            _ = try await session.readUserInfo()
        }
    }

    @Test func malformedUserInfoThrows() {
        #expect(throws: HotSyncError.malformedResponse) {
            _ = try DLPSession.parseUserInfo(Data([0x00, 0x01]))
        }
    }

    @Test func dlpErrorCodeInResponseThrows() async throws {
        let transport = MockHotSyncTransport(responses: [dlpErrorResponse(command: .readUserInfo, code: 3)])
        try await transport.open()
        let session = DLPSession(transport: transport)
        await #expect(throws: HotSyncError.dlpError(code: 3)) {
            _ = try await session.readUserInfo()
        }
    }

    @Test func oversizedDLPArgumentThrowsInsteadOfTrapping() {
        #expect(throws: HotSyncError.argumentTooLarge) {
            _ = try DLPSession.requestFrame(command: .readDBList, argument: Data(repeating: 0, count: 256))
        }
    }

    @Test func openCloseDBRoundTrip() async throws {
        let transport = MockHotSyncTransport(responses: [
            dlpResponse(command: .openDB, payload: Data([0x07])),
            dlpResponse(command: .closeDB, payload: Data())
        ])
        try await transport.open()
        let session = DLPSession(transport: transport)
        let handle = try await session.openDB(name: "MemoDB")
        #expect(handle == 7)
        try await session.closeDB(handle: handle)
    }

    @Test func readRecordByIndexReturnsPayloadPastFixedFields() async throws {
        var responsePayload = Data([0, 0, 0, 1]) // recuid=1
        responsePayload.append(contentsOf: [0x00, 0x00]) // attr, category
        responsePayload.append(contentsOf: Array("hello".utf8))
        let transport = MockHotSyncTransport(responses: [
            dlpResponse(command: .readRecordByIndex, argID: 0x21, payload: responsePayload)
        ])
        try await transport.open()
        let session = DLPSession(transport: transport)
        let record = try await session.readRecordByIndex(handle: 1, index: 0)
        #expect(record == Data("hello".utf8))
    }

    @Test func readRecordByIndexReturnsNilPastLastRecord() async throws {
        let transport = MockHotSyncTransport(responses: [dlpErrorResponse(command: .readRecordByIndex, code: 3)])
        try await transport.open()
        let session = DLPSession(transport: transport)
        let record = try await session.readRecordByIndex(handle: 1, index: 99)
        #expect(record == nil)
    }

    @Test func parseDBListParsesNameTypeCreator() throws {
        // Entry 0's fields start at absolute offset 0, overlapping the
        // more/count preamble bytes (2,3) — matches dlp_ReadDBList's C
        // implementation, which never advances `p` before reading entry 0.
        var payload = Data(repeating: 0, count: 80)
        payload[2] = 0 // more = false
        payload[3] = 1 // count = 1
        payload[4] = 80 // entry size (advance to next entry, if any)
        "DATA".utf8.enumerated().forEach { payload[8 + $0.offset] = $0.element }
        "memo".utf8.enumerated().forEach { payload[12 + $0.offset] = $0.element }
        "MemoDB".utf8.enumerated().forEach { payload[48 + $0.offset] = $0.element }

        let (databases, more) = try DLPSession.parseDBList(payload)
        #expect(more == false)
        #expect(databases.count == 1)
        #expect(databases[0].name == "MemoDB")
        #expect(databases[0].type == "DATA")
        #expect(databases[0].creator == "memo")
        #expect(databases[0].kind == .memo)
    }

    @Test func cloudProviderRoundTrips() async throws {
        let provider = InMemoryCloudProvider(providerID: "google")
        try await provider.authorize()
        let state = await provider.state
        #expect(state == .connected(account: "demo@google"))

        let contact = CloudContact(id: "c1", name: "Ana", emails: ["ana@example.com"])
        try await provider.push(contacts: [contact], deletedIDs: [])
        let change = try await provider.fetchContacts(since: nil)
        #expect(change.upserted == [contact])
        #expect(change.nextCursor != nil)
    }

    @Test func keychainStoresAndRemovesSecrets() throws {
        let store = KeychainStore(service: "palm-sync-tests-\(UUID().uuidString)")
        let account = "oauth-token"
        let secret = Data("token-123".utf8)

        try store.set(secret, for: account)
        #expect(try store.get(account) == secret)

        try store.set(Data("token-456".utf8), for: account)
        #expect(try store.get(account) == Data("token-456".utf8))

        try store.remove(account)
        #expect(try store.get(account) == nil)
    }
}

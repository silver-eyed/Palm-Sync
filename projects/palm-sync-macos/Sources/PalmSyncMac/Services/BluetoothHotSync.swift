import Foundation
import IOBluetooth
import PalmSyncCore

// Bluetooth Classic HotSync via RFCOMM (Serial Port Profile). The Palm
// device connects out to us — we publish an SPP SDP service and wait for
// an incoming RFCOMM channel, mirroring how the original Palm Desktop
// "Bluetooth HotSync" setup worked. macOS gives us no async/await surface
// for IOBluetooth (it's an old delegate-callback Objective-C framework),
// so this file exists specifically to bridge that into the async
// RawByteTransport/HotSyncTransport world the rest of PalmSyncCore uses.

/// Async byte queue: IOBluetooth delivers incoming data via a delegate
/// callback (`rfcommChannelData:data:length:`) fired synchronously on an
/// arbitrary IOBluetooth thread. This actor turns that push-style delivery
/// into the pull-style `receiveBytes` that RawByteTransport expects.
actor BluetoothByteQueue {
    private var buffered = Data()
    private var waiters: [CheckedContinuation<Data, Never>] = []
    private var closed = false

    func enqueue(_ data: Data) {
        guard !closed else { return }
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume(returning: data)
        } else {
            buffered.append(data)
        }
    }

    func markClosed() {
        closed = true
        for waiter in waiters { waiter.resume(returning: Data()) }
        waiters.removeAll()
    }

    func dequeue(maxLength: Int) async -> Data {
        if !buffered.isEmpty {
            let chunk = buffered.prefix(maxLength)
            buffered.removeFirst(chunk.count)
            return Data(chunk)
        }
        if closed { return Data() }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

public enum BluetoothHotSyncError: Error, LocalizedError {
    case servicePublishFailed
    case channelIDUnavailable
    case notificationRegistrationFailed
    case connectionClosed

    public var errorDescription: String? {
        switch self {
        case .servicePublishFailed: "Could not publish the Bluetooth Serial Port service"
        case .channelIDUnavailable: "Could not determine the assigned RFCOMM channel"
        case .notificationRegistrationFailed: "Could not register for incoming Bluetooth connections"
        case .connectionClosed: "The Bluetooth connection closed"
        }
    }
}

/// Wraps one already-open IOBluetoothRFCOMMChannel (an incoming connection
/// from the Palm device) as a RawByteTransport.
final class BluetoothRawTransport: NSObject, RawByteTransport, IOBluetoothRFCOMMChannelDelegate, @unchecked Sendable {
    private let channel: IOBluetoothRFCOMMChannel
    private let queue = BluetoothByteQueue()

    init(channel: IOBluetoothRFCOMMChannel) {
        self.channel = channel
        super.init()
        channel.setDelegate(self)
    }

    func open() async throws {
        // The channel is already open by the time we're handed an incoming
        // connection notification — nothing to do here.
    }

    func close() async {
        _ = channel.close()
        await queue.markClosed()
    }

    func sendBytes(_ data: Data) async throws {
        let mtu = Int(channel.getMTU())
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count || (bytes.isEmpty && offset == 0) {
            let end = min(offset + mtu, bytes.count)
            var chunk = Array(bytes[offset..<end])
            let chunkCount = chunk.count
            let result = chunk.withUnsafeMutableBytes { raw -> IOReturn in
                channel.writeSync(raw.baseAddress, length: UInt16(chunkCount))
            }
            guard result == kIOReturnSuccess else {
                throw BluetoothHotSyncError.connectionClosed
            }
            offset = end
            if bytes.isEmpty { break }
        }
    }

    func receiveBytes(maxLength: Int) async throws -> Data {
        let data = await queue.dequeue(maxLength: maxLength)
        guard !data.isEmpty else { throw BluetoothHotSyncError.connectionClosed }
        return data
    }

    // MARK: IOBluetoothRFCOMMChannelDelegate

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer else { return }
        let received = Data(bytes: dataPointer, count: dataLength)
        Task { await queue.enqueue(received) }
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        Task { await queue.markClosed() }
    }
}

/// Publishes the Serial Port Profile SDP service and listens for the Palm
/// device's incoming RFCOMM connection. One listener instance corresponds
/// to one "waiting for Bluetooth HotSync" session.
public final class BluetoothHotSyncListener: NSObject, @unchecked Sendable {
    private var serviceRecord: IOBluetoothSDPServiceRecord?
    private var openNotification: IOBluetoothUserNotification?
    private var continuation: CheckedContinuation<BluetoothRawTransport, Error>?

    public override init() {
        super.init()
    }

    /// Publishes the SPP service and suspends until a Palm device connects,
    /// returning a ready-to-use DLP transport (CMP handshake not yet run —
    /// that happens in PADPTransport.open()).
    public func waitForConnection() async throws -> any HotSyncTransport {
        try publishService()

        let rawTransport: BluetoothRawTransport = try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
        return PADPTransport(raw: rawTransport)
    }

    public func stop() {
        openNotification?.unregister()
        openNotification = nil
        _ = serviceRecord?.remove()
        serviceRecord = nil
    }

    private func publishService() throws {
        // Request channel 5; if it's taken, IOBluetooth silently reassigns
        // one and we read back whatever was actually granted below.
        let requestedChannel: UInt8 = 5
        let serviceDict: [String: Any] = [
            "0001 - ServiceClassIDList": [
                ["DataElementType": 3, "DataElementValue": Data([0x11, 0x01])] // Serial Port UUID16
            ],
            "0004 - ProtocolDescriptorList": [
                [["DataElementType": 3, "DataElementValue": Data([0x01, 0x00])]], // L2CAP
                [
                    ["DataElementType": 3, "DataElementValue": Data([0x00, 0x03])], // RFCOMM
                    ["DataElementType": 1, "DataElementSize": 1, "DataElementValue": requestedChannel]
                ]
            ],
            "0100 - ServiceName": "Palm HotSync"
        ]

        guard let record = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: serviceDict) else {
            throw BluetoothHotSyncError.servicePublishFailed
        }
        serviceRecord = record

        var assignedChannel: BluetoothRFCOMMChannelID = 0
        guard record.getRFCOMMChannelID(&assignedChannel) == kIOReturnSuccess else {
            throw BluetoothHotSyncError.channelIDUnavailable
        }

        guard let notification = IOBluetoothRFCOMMChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(handleChannelOpened(notification:channel:)),
            withChannelID: assignedChannel,
            direction: kIOBluetoothUserNotificationChannelDirectionIncoming
        ) else {
            throw BluetoothHotSyncError.notificationRegistrationFailed
        }
        openNotification = notification
    }

    @objc(handleChannelOpenedNotification:channel:)
    private func handleChannelOpened(notification: IOBluetoothUserNotification, channel: IOBluetoothRFCOMMChannel) {
        guard let continuation else { return }
        self.continuation = nil
        let transport = BluetoothRawTransport(channel: channel)
        continuation.resume(returning: transport)
    }
}

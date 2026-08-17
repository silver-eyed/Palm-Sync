import Foundation

/// Polls the system USB tree for a device matching Palm's vendor ID (0x0830).
/// Uses `system_profiler` rather than raw IOKit matching so it stays robust
/// across the legacy IOUSBDevice / modern IOUSBHostDevice class split.
@Observable
@MainActor
final class PalmUSBWatcher {
    private(set) var isConnected = false
    private(set) var productName: String?
    private(set) var serialNumber: String?

    var onConnectionChange: (@MainActor (Bool, String?, String?) -> Void)?

    private var watchTask: Task<Void, Never>?

    func start(interval: Duration = .seconds(2)) {
        stop()
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let match = await Self.findPalmDevice()
                self.isConnected = match != nil
                self.productName = match?.name
                self.serialNumber = match?.serial
                self.onConnectionChange?(self.isConnected, self.productName, self.serialNumber)
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stop() {
        watchTask?.cancel()
        watchTask = nil
    }

    struct Match {
        let name: String
        let serial: String?
    }

    private nonisolated static func findPalmDevice() async -> Match? {
        await Task.detached(priority: .utility) {
            findPalmDeviceSync()
        }.value
    }

    private nonisolated static func findPalmDeviceSync() -> Match? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPUSBDataType", "-json"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return search(json)
    }

    private nonisolated static func search(_ node: Any) -> Match? {
        if let dict = node as? [String: Any] {
            if let vendorID = dict["vendor_id"] as? String, vendorID.lowercased().contains("0x0830") {
                let name = dict["_name"] as? String ?? "Palm Device"
                let serial = dict["serial_num"] as? String
                return Match(name: name, serial: serial)
            }
            for (_, value) in dict {
                if let found = search(value) { return found }
            }
        } else if let array = node as? [Any] {
            for item in array {
                if let found = search(item) { return found }
            }
        }
        return nil
    }
}

import Foundation

/// Shells out to the pilot-link CLI (github.com/desrod/pilot-link, built and
/// installed to /usr/local by this machine's setup) for real device I/O,
/// rather than reimplementing the USB/DLP transport in PalmSyncCore.
enum PilotLinkError: Error, LocalizedError {
    case binaryNotFound
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            "pilot-xfer not found at /usr/local/bin/pilot-xfer"
        case let .processFailed(output):
            "pilot-xfer failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}

enum PilotLinkBridge {
    static let pilotXferPath = "/usr/local/bin/pilot-xfer"

    /// Runs `pilot-xfer -p usb: --backup <dir>`. The device must already be
    /// on its HotSync screen; this blocks until the sync completes or fails.
    static func backup(to directory: URL) async throws -> [URL] {
        guard FileManager.default.fileExists(atPath: pilotXferPath) else {
            throw PilotLinkError.binaryNotFound
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: pilotXferPath)
            process.arguments = ["-p", "usb:", "--backup", directory.path]
            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = outPipe
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8) ?? "unknown error"
                throw PilotLinkError.processFailed(text)
            }
        }.value

        let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return contents.filter { $0.pathExtension.lowercased() == "pdb" }
    }
}

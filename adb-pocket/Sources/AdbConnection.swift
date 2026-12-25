import Foundation

struct AdbError: LocalizedError {
    let code: Int32
    let text: String

    var errorDescription: String? { text }
    var needsPairing: Bool { code == Int32(AP_ERR_UNAUTHORIZED.rawValue) }
}

private let workQueue = DispatchQueue(label: "adb.work", qos: .userInitiated, attributes: .concurrent)

/// Runs a blocking engine call away from the main thread.
private func blocking<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        workQueue.async { continuation.resume(with: Result(catching: work)) }
    }
}

/// This phone's identity. Devices remember it after you allow or pair once.
enum PhoneKey {
    static let name = "adb-pocket@iphone"

    static func load() throws -> String {
        let folder = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let file = folder.appendingPathComponent("adbkey.pem")
        if let saved = try? String(contentsOf: file, encoding: .utf8), !saved.isEmpty { return saved }
        guard let raw = ap_generate_key() else { throw AdbError(code: 3, text: "Couldn't create this phone's key.") }
        defer { ap_free(raw) }
        let pem = String(cString: raw)
        try Data(pem.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return pem
    }
}

final class AdbStream: @unchecked Sendable {
    private let raw: OpaquePointer
    private let connection: AdbConnection

    fileprivate init(raw: OpaquePointer, connection: AdbConnection) {
        self.raw = raw
        self.connection = connection
    }

    deinit { ap_close(raw) }

    enum Chunk {
        case data([UInt8])
        case idle
        case end
    }

    /// Blocks. Call from a background thread.
    func readNow(timeout: Int32) -> Chunk {
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        let count = buffer.withUnsafeMutableBytes { ap_read(raw, $0.baseAddress, $0.count, timeout) }
        if count < 0 { return .idle }
        if count == 0 { return .end }
        return .data(Array(buffer[0..<count]))
    }

    func write(_ text: String) async throws {
        let bytes = Array(text.utf8)
        try await blocking {
            let code = bytes.withUnsafeBytes { ap_write(self.raw, $0.baseAddress, $0.count, 10000) }
            if code != 0 { throw AdbError(code: code, text: "The connection dropped.") }
        }
    }

    func cancel() { ap_cancel(raw) }
}

final class AdbConnection: @unchecked Sendable {
    private let raw: OpaquePointer

    private init(raw: OpaquePointer) { self.raw = raw }

    deinit { ap_release(raw) }

    var isAlive: Bool { ap_is_alive(raw) != 0 }

    func shutdown() { ap_shutdown(raw) }

    private final class PromptBox {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
    }

    static func connect(host: String, port: Int, onPrompt: @escaping () -> Void) async throws -> AdbConnection {
        try await blocking {
            let key = try PhoneKey.load()
            var code: Int32 = 0
            var message = [CChar](repeating: 0, count: 512)
            let box = PromptBox(onPrompt)
            let context = Unmanaged.passUnretained(box).toOpaque()
            let raw = withExtendedLifetime(box) {
                ap_connect(host, Int32(port), key, PhoneKey.name, 60000, { context in
                    guard let context else { return }
                    Unmanaged<PromptBox>.fromOpaque(context).takeUnretainedValue().action()
                }, context, &code, &message, message.count)
            }
            guard let raw else { throw AdbError(code: code, text: String(cString: message)) }
            return AdbConnection(raw: raw)
        }
    }

    /// Returns the device's ID, which is also its name on the network.
    static func pair(host: String, port: Int, code: String) async throws -> String {
        try await blocking {
            let key = try PhoneKey.load()
            var message = [CChar](repeating: 0, count: 512)
            var guid = [CChar](repeating: 0, count: 256)
            let result = ap_pair(host, Int32(port), code, key, PhoneKey.name, &guid, guid.count, &message, message.count)
            guard result == 0 else { throw AdbError(code: result, text: String(cString: message)) }
            return String(cString: guid)
        }
    }

    /// Blocks. Call from a background thread.
    func openNow(_ service: String) -> AdbStream? {
        ap_open(raw, service, 10000).map { AdbStream(raw: $0, connection: self) }
    }

    func open(_ service: String) async throws -> AdbStream {
        try await blocking {
            guard let stream = self.openNow(service) else {
                throw AdbError(code: 5, text: self.isAlive ? "The device refused the request." : "The connection dropped.")
            }
            return stream
        }
    }

    /// Collects everything a service prints.
    func data(_ service: String, timeout: Int32 = 30000) async throws -> Data {
        let stream = try await open(service)
        return try await blocking {
            var all = Data()
            while true {
                switch stream.readNow(timeout: timeout) {
                case .data(let bytes): all.append(contentsOf: bytes)
                case .idle: throw AdbError(code: 6, text: "The device took too long.")
                case .end:
                    if !self.isAlive { throw AdbError(code: 5, text: "The connection dropped.") }
                    return all
                }
            }
        }
    }

    @discardableResult
    func shell(_ command: String, timeout: Int32 = 30000) async throws -> String {
        let output = try await data("shell:" + command, timeout: timeout)
        return String(decoding: output, as: UTF8.self)
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class ProgressBox {
        let action: (Double) -> Void
        init(_ action: @escaping (Double) -> Void) { self.action = action }
    }

    func push(file: URL, to remote: String, progress: @escaping (Double) -> Void) async throws {
        try await blocking {
            var message = [CChar](repeating: 0, count: 512)
            let box = ProgressBox(progress)
            let context = Unmanaged.passUnretained(box).toOpaque()
            let code = withExtendedLifetime(box) {
                ap_push(self.raw, file.path, remote, { context, sent, total in
                    guard let context else { return 1 }
                    let share = total == 0 ? 1 : Double(sent) / Double(total)
                    Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().action(share)
                    return 1
                }, context, &message, message.count)
            }
            if code != 0 { throw AdbError(code: code, text: String(cString: message)) }
        }
    }
}

/// Makes text safe to use as one word in a shell command.
func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

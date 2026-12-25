import Foundation
import SwiftUI

struct Device: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: Int
    /// Set for devices added with a pairing code. Used to find them again when their port changes.
    var guid: String?
}

@MainActor
final class Session: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case waitingForPrompt
        case connected
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var device: Device?
    @Published private(set) var connection: AdbConnection?
    @Published private(set) var model = ""
    @Published private(set) var android = ""
    @Published private(set) var saved: [Device] = []
    @Published var errorText: String?

    let discovery = Discovery()
    private let key = "devices"
    private var attempt = 0
    private var inputTail: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let devices = try? JSONDecoder().decode([Device].self, from: data) {
            saved = devices
        }
    }

    // MARK: Saved devices

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: key) }
    }

    private func remember(_ device: Device) {
        if let index = saved.firstIndex(where: { $0.id == device.id }) {
            saved[index] = device
        } else {
            saved.removeAll { $0.host == device.host && $0.port == device.port }
            saved.insert(device, at: 0)
        }
        persist()
    }

    func remove(_ device: Device) {
        saved.removeAll { $0.id == device.id }
        persist()
    }

    // MARK: Connecting

    func connect(_ requested: Device) async {
        attempt += 1
        let current = attempt
        connection?.shutdown()
        connection = nil
        errorText = nil
        var target = requested
        if let live = discovery.match(for: target) {
            target.host = live.host
            target.port = live.port
        }
        device = target
        phase = .connecting
        do {
            let opened = try await AdbConnection.connect(host: target.host, port: target.port) { [weak self] in
                Task { @MainActor in
                    guard let self, self.attempt == current, self.phase == .connecting else { return }
                    self.phase = .waitingForPrompt
                }
            }
            guard attempt == current else {
                opened.shutdown()
                return
            }
            let facts = try? await opened.shell(
                "getprop ro.product.manufacturer; getprop ro.product.model; getprop ro.build.version.release"
            )
            guard attempt == current else {
                opened.shutdown()
                return
            }
            let lines = (facts ?? "").components(separatedBy: "\n")
            if lines.count >= 3 {
                model = lines[1].lowercased().hasPrefix(lines[0].lowercased()) ? lines[1] : "\(lines[0]) \(lines[1])"
                android = lines[2]
            } else {
                model = target.host
                android = ""
            }
            if target.name.isEmpty { target.name = model }
            device = target
            remember(target)
            connection = opened
            phase = .connected
            watch(opened)
        } catch {
            guard attempt == current else { return }
            phase = .idle
            errorText = error.localizedDescription
        }
    }

    func disconnect() {
        attempt += 1
        connection?.shutdown()
        connection = nil
        phase = .idle
    }

    /// iOS closes connections while the app is in the background, so come back on return.
    func reconnectIfNeeded() async {
        guard phase == .connected, let connection, let device, !connection.isAlive else { return }
        await connect(device)
    }

    private func watch(_ watched: AdbConnection) {
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, self.connection === watched else { return }
                if !watched.isAlive {
                    guard UIApplication.shared.applicationState == .active, let device = self.device else { continue }
                    await self.connect(device)
                    return
                }
            }
        }
    }

    // MARK: Input

    /// Sends presses one after another, so fast taps arrive in order.
    func send(_ command: String) {
        guard let connection else { return }
        let previous = inputTail
        inputTail = Task {
            await previous?.value
            _ = try? await connection.shell(command, timeout: 8000)
        }
    }

    func press(_ keyCode: Int) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        send("input keyevent \(keyCode)")
    }

    func type(_ text: String) {
        // The device's input tool uses %s for a space.
        send("input text " + shellQuoted(text.replacingOccurrences(of: " ", with: "%s")))
    }
}

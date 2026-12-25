import SwiftUI

struct DeviceView: View {
    @EnvironmentObject private var session: Session
    let connection: AdbConnection
    @State private var facts: [(String, String)] = []
    @State private var confirm: Action?
    @State private var message: String?

    struct Action: Identifiable {
        let title: String
        let detail: String
        let button: String
        let service: String
        var id: String { service }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("About") {
                    LabeledContent("Model", value: session.model)
                    if !session.android.isEmpty { LabeledContent("Android", value: session.android) }
                    if let device = session.device { LabeledContent("Address", value: "\(device.host):\(String(device.port))") }
                    ForEach(facts, id: \.0) { LabeledContent($0.0, value: $0.1) }
                }
                .listRowBackground(Theme.card)
                Section {
                    Button("Switch to port 5555") {
                        confirm = Action(
                            title: "Switch to port 5555?",
                            detail: "Gives this device a port that stays the same until it restarts. Phones still have to be allowed on the device before they can connect.",
                            button: "Switch", service: "tcpip:5555"
                        )
                    }
                } footer: {
                    Text("Handy if Wireless debugging keeps changing its port.")
                }
                .listRowBackground(Theme.card)
                Section {
                    Button("Restart device", role: .destructive) {
                        confirm = Action(title: "Restart the device?", detail: "You'll be disconnected.", button: "Restart", service: "reboot:")
                    }
                    Button("Disconnect") { session.disconnect() }
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Device")
            .refreshable { await load() }
            .alert(
                confirm?.title ?? "",
                isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm
            ) { action in
                Button(action.button) { Task { await perform(action) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.detail) }
        }
        .task { await load() }
    }

    private func perform(_ action: Action) async {
        // The device drops the connection as it does this, so an error here is normal.
        _ = try? await connection.data(action.service, timeout: 5000)
        guard var device = session.device else { return }
        session.disconnect()
        if action.service == "tcpip:5555" {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            device = Device(name: device.name, host: device.host, port: 5555, guid: nil)
            await session.connect(device)
        }
    }

    private func load() async {
        let commands = [
            ("Battery", "dumpsys battery | grep -m1 level | tr -dc 0-9"),
            ("Free storage", "df -h /data | tail -n 1"),
            ("Memory", "grep -m1 MemTotal /proc/meminfo | tr -dc 0-9"),
            ("Processor", "getprop ro.product.cpu.abi")
        ]
        var result: [(String, String)] = []
        for (name, command) in commands {
            guard let output = try? await connection.shell(command, timeout: 8000), !output.isEmpty else { continue }
            switch name {
            case "Battery":
                result.append((name, output + "%"))
            case "Memory":
                if let size = Double(output) { result.append((name, String(format: "%.1f GB", size / 1_048_576))) }
            case "Free storage":
                let columns = output.split(separator: " ")
                if columns.count >= 4 { result.append((name, "\(columns[3]) of \(columns[1])")) }
            default:
                result.append((name, output))
            }
        }
        facts = result
    }
}

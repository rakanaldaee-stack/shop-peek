import SwiftUI

struct DevicesView: View {
    @EnvironmentObject private var session: Session
    @EnvironmentObject private var discovery: Discovery
    @State private var sheet: Sheet?

    enum Sheet: String, Identifiable {
        case pair, address, help
        var id: String { rawValue }
    }

    private var busy: Bool { session.phase != .idle }

    private var nearby: [Discovery.Found] {
        discovery.connectable.filter { item in
            !session.saved.contains { device in
                if let guid = device.guid, !guid.isEmpty, item.name.hasPrefix(guid) { return true }
                return device.host == item.host && device.port == item.port
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if busy { statusSection }
                if let error = session.errorText {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                    .listRowBackground(Theme.card)
                }
                if !session.saved.isEmpty { savedSection }
                if !nearby.isEmpty { nearbySection }
                addSection
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("ADB Pocket")
            .sheet(item: $sheet) { item in
                switch item {
                case .pair: PairView { host in finishPairing(host) }
                case .address: AddressView()
                case .help: HelpView()
                }
            }
        }
        .onAppear { discovery.start() }
    }

    private func finishPairing(_ device: Device) {
        sheet = nil
        Task { await session.connect(device) }
    }

    private var statusSection: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    if session.phase == .waitingForPrompt {
                        Text("Look at your device").font(.headline)
                        Text("Tick \"Always allow\", then tap Allow.")
                            .font(.subheadline).foregroundColor(.secondary)
                    } else {
                        Text("Connecting to \(session.device?.host ?? "device")")
                    }
                }
                Spacer()
                Button("Cancel") { session.disconnect() }.buttonStyle(.borderless)
            }
        }
        .listRowBackground(Theme.card)
    }

    private var savedSection: some View {
        Section("Your devices") {
            ForEach(session.saved) { device in
                Button {
                    Task { await session.connect(device) }
                } label: {
                    row(device.name.isEmpty ? device.host : device.name, detail: address(of: device), icon: "tv")
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { session.remove(device) }
                }
            }
        }
        .listRowBackground(Theme.card)
        .disabled(busy)
    }

    private func address(of device: Device) -> String {
        let live = discovery.match(for: device)
        return "\(live?.host ?? device.host):\(String(live?.port ?? device.port))"
    }

    private var nearbySection: some View {
        Section {
            ForEach(nearby) { item in
                Button {
                    let guid = item.kind == .secure ? item.name : nil
                    Task { await session.connect(Device(name: "", host: item.host, port: item.port, guid: guid)) }
                } label: {
                    row(item.name, detail: "\(item.host):\(String(item.port))", icon: "dot.radiowaves.left.and.right")
                }
            }
        } header: {
            Text("Found on your Wi-Fi")
        } footer: {
            Text("New to this phone? Pair it first.")
        }
        .listRowBackground(Theme.card)
        .disabled(busy)
    }

    private var addSection: some View {
        Section {
            Button { sheet = .pair } label: {
                row("Pair with a code", detail: "Android 11 and later", icon: "link")
            }
            Button { sheet = .address } label: {
                row("Connect by IP address", detail: "Older devices, TVs and boxes", icon: "network")
            }
            Button { sheet = .help } label: {
                row("How to turn on debugging", detail: "Phones, tablets, TVs and boxes", icon: "questionmark.circle")
            }
        } header: {
            Text("Add a device")
        }
        .listRowBackground(Theme.card)
        .disabled(busy)
    }

    private func row(_ title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(.primary).lineLimit(1)
                Text(detail).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Splits "192.168.0.5:5555" into its parts.
func splitAddress(_ text: String) -> (host: String, port: Int?) {
    let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
    guard parts.count == 2 else { return (text.trimmingCharacters(in: .whitespaces), nil) }
    return (String(parts[0]), Int(parts[1]))
}

struct AddressView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = "5555"

    private var valid: Bool {
        !splitAddress(host).host.isEmpty && (splitAddress(host).port ?? Int(port) ?? 0) > 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("IP address, like 192.168.0.20", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Text("Port")
                        TextField("5555", text: $port)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                } footer: {
                    Text("Find the IP in the device's network settings. The port is 5555 unless the Wireless debugging page shows another.")
                }
                Button("Connect") {
                    let parts = splitAddress(host)
                    let device = Device(name: "", host: parts.host, port: parts.port ?? Int(port) ?? 5555, guid: nil)
                    dismiss()
                    Task { await session.connect(device) }
                }
                .disabled(!valid)
            }
            .navigationTitle("Connect by IP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct PairView: View {
    @EnvironmentObject private var discovery: Discovery
    @Environment(\.dismiss) private var dismiss
    let onPaired: (Device) -> Void
    @State private var address = ""
    @State private var code = ""
    @State private var working = false
    @State private var errorText: String?
    /// Set when pairing worked but the connection port has to be typed.
    @State private var paired: Device?
    @State private var connectPort = ""

    private var target: (host: String, port: Int)? {
        let typed = splitAddress(address)
        if let port = typed.port, !typed.host.isEmpty { return (typed.host, port) }
        if address.isEmpty, discovery.pairing.count == 1, let only = discovery.pairing.first { return (only.host, only.port) }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let paired {
                    portSection(paired)
                } else {
                    Section {
                        Text("On your Android device, open Developer options > Wireless debugging > Pair device with pairing code. Keep that window open.")
                            .font(.subheadline)
                    }
                    Section {
                        ForEach(discovery.pairing) { item in
                            Button {
                                address = "\(item.host):\(item.port)"
                            } label: {
                                Label("Found \(item.host):\(String(item.port))", systemImage: "checkmark.circle.fill")
                            }
                        }
                        TextField(discovery.pairing.count == 1 ? "Found automatically" : "IP and port, like 192.168.0.20:37123", text: $address)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("6-digit code", text: $code)
                            .keyboardType(.numberPad)
                            .font(.title2.monospacedDigit())
                    } footer: {
                        Text("Use the address in the pairing window. It isn't the same as the one on the main Wireless debugging page.")
                    }
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    }
                    Button {
                        Task { await pair() }
                    } label: {
                        HStack {
                            Text("Pair")
                            if working { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(working || target == nil || code.count != 6)
                }
            }
            .navigationTitle("Pair a device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .onAppear { discovery.start() }
    }

    private func portSection(_ device: Device) -> some View {
        Section {
            Label("Paired!", systemImage: "checkmark.circle.fill").foregroundColor(.accentColor)
            TextField("Port", text: $connectPort).keyboardType(.numberPad)
            Button("Connect") {
                var ready = device
                ready.port = Int(connectPort) ?? 0
                onPaired(ready)
            }
            .disabled((Int(connectPort) ?? 0) <= 0)
        } footer: {
            Text("Close the pairing window. The main Wireless debugging page shows \"IP address & Port\". Type the number after the colon.")
        }
    }

    private func pair() async {
        guard let target else { return }
        working = true
        errorText = nil
        defer { working = false }
        do {
            let guid = try await AdbConnection.pair(host: target.host, port: target.port, code: code)
            var device = Device(name: "", host: target.host, port: 0, guid: guid)
            // The connection port is announced on the network. Give it a moment to show up.
            for _ in 0..<12 {
                let live = discovery.match(for: device)
                    ?? discovery.found.first { $0.kind == .secure && $0.host == target.host }
                if let live {
                    device.port = live.port
                    onPaired(device)
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            paired = device
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("1. Unlock Developer options") {
                    Text("Open Settings > About, then tap Build number seven times. On a TV it may be under System or Device Preferences.")
                }
                Section("2a. Phones and tablets, Android 11 and later") {
                    Text("Open Developer options and turn on Wireless debugging. Tap it, then tap Pair device with pairing code.")
                    Text("Here, tap Pair with a code. You only do this once per device.")
                }
                Section("2b. Android TVs and boxes") {
                    Text("Open Developer options and turn on USB debugging, or Network debugging if you see it. Then connect by IP with port 5555.")
                    Text("The first time, choose Always allow on the TV.")
                }
                Section("2c. Phones and tablets, Android 10 and earlier") {
                    Text("Turn on USB debugging, plug it into a computer once and run: adb tcpip 5555. Then connect by IP. This resets when the device restarts.")
                }
                Section("If it doesn't connect") {
                    Text("Both devices must be on the same Wi-Fi. On iPhone, check Settings > Privacy & Security > Local Network and turn on ADB Pocket.")
                }
            }
            .navigationTitle("Turn on debugging")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

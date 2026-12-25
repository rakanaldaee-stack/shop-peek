import SwiftUI

@MainActor
final class Terminal: ObservableObject {
    @Published private(set) var output = ""
    @Published private(set) var ended = false
    private var stream: AdbStream?
    private var leftover: [UInt8] = []

    func start(_ connection: AdbConnection) async {
        guard stream == nil else { return }
        ended = false
        do {
            let opened = try await connection.open("shell:")
            stream = opened
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                while true {
                    switch opened.readNow(timeout: -1) {
                    case .data(let bytes): Task { @MainActor in self?.add(bytes) }
                    case .idle: continue
                    case .end:
                        Task { @MainActor in self?.finish(opened) }
                        return
                    }
                }
            }
        } catch {
            output += error.localizedDescription + "\n"
            ended = true
        }
    }

    func stop() {
        stream?.cancel()
        stream = nil
    }

    func send(_ text: String) {
        guard let stream else { return }
        Task { try? await stream.write(text) }
    }

    func clear() { output = "" }

    private func finish(_ finished: AdbStream) {
        guard stream === finished else { return }
        stream = nil
        ended = true
    }

    private func add(_ bytes: [UInt8]) {
        var all = leftover + bytes
        leftover = []
        // Keep a letter that was cut in half for the next batch.
        if let lead = all.suffix(4).lastIndex(where: { $0 & 0xC0 != 0x80 }) {
            let first = all[lead]
            let need = first >= 0xF0 ? 4 : first >= 0xE0 ? 3 : first >= 0xC0 ? 2 : 1
            if all.count - lead < need {
                leftover = Array(all[lead...])
                all.removeSubrange(lead...)
            }
        }
        let codes = "\u{1B}\\[[0-9;?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}]*\u{07}|\u{1B}[=>()][A-Z0-9]?|\r|\u{07}"
        let text = String(decoding: all, as: UTF8.self).replacingOccurrences(of: codes, with: "", options: .regularExpression)
        for character in text {
            if character == "\u{08}" {
                if !output.isEmpty { output.removeLast() }
            } else {
                output.append(character)
            }
        }
        if output.count > 60000 { output = String(output.suffix(45000)) }
    }
}

struct TerminalView: View {
    let connection: AdbConnection
    @StateObject private var terminal = Terminal()
    @State private var line = ""
    @State private var history: [String] = []
    @State private var position = 0
    @State private var naming = false
    @AppStorage("shortcuts") private var stored = "pm list packages -3\ndumpsys battery\ndf -h\ntop -n 1 -m 10"
    @FocusState private var focused: Bool

    private var shortcuts: [String] { stored.split(separator: "\n").map(String.init) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { reader in
                    ScrollView {
                        Text(terminal.output)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.accentColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: terminal.output) { _ in reader.scrollTo("end", anchor: .bottom) }
                }
                if terminal.ended {
                    Button("Start a new shell") { Task { await terminal.start(connection) } }.padding(8)
                }
                keys
                HStack(spacing: 10) {
                    TextField("Command", text: $line)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .focused($focused)
                        .submitLabel(.go)
                        .onSubmit(run)
                    Button("Run", action: run)
                }
                .padding(12)
                .background(Theme.card)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Clear") { terminal.clear() } }
        }
        .task { await terminal.start(connection) }
    }

    private var keys: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("Ctrl C") { terminal.send("\u{03}") }
                chip("↑") { recall(-1) }
                chip("↓") { recall(1) }
                if !line.trimmingCharacters(in: .whitespaces).isEmpty, !shortcuts.contains(line) {
                    chip("Save shortcut") { stored = line + "\n" + stored }
                }
                ForEach(shortcuts, id: \.self) { item in
                    chip(item) { line = item; focused = true }
                        .contextMenu {
                            Button("Remove shortcut", role: .destructive) {
                                stored = shortcuts.filter { $0 != item }.joined(separator: "\n")
                            }
                        }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Theme.background)
    }

    private func chip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.footnote, design: .monospaced))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.raised, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func recall(_ step: Int) {
        guard !history.isEmpty else { return }
        position = min(max(position + step, 0), history.count)
        line = position < history.count ? history[position] : ""
    }

    private func run() {
        if !line.isEmpty { history.append(line) }
        position = history.count
        terminal.send(line + "\n")
        line = ""
        focused = true
    }
}

import SwiftUI
import UniformTypeIdentifiers

struct AndroidApp: Identifiable, Hashable {
    let package: String
    let isSystem: Bool
    var isDisabled: Bool
    var id: String { package }

    private static let known = [
        "com.google.android.youtube": "YouTube", "com.google.android.youtube.tv": "YouTube", "com.netflix.mediaclient": "Netflix",
        "com.netflix.ninja": "Netflix", "com.android.vending": "Play Store", "com.android.chrome": "Chrome",
        "com.amazon.avod.thirdpartyclient": "Prime Video", "com.amazon.amazonvideo.livingroom": "Prime Video",
        "com.disney.disneyplus": "Disney+", "com.spotify.music": "Spotify", "com.spotify.tv.android": "Spotify",
        "com.roblox.client": "Roblox", "com.mojang.minecraftpe": "Minecraft", "com.epicgames.fortnite": "Fortnite",
        "com.epicgames.portal": "Epic Games", "com.whatsapp": "WhatsApp", "com.instagram.android": "Instagram",
        "com.zhiliaoapp.musically": "TikTok", "org.videolan.vlc": "VLC", "org.xbmc.kodi": "Kodi", "com.android.settings": "Settings",
        "com.valvesoftware.steamlink": "Steam Link", "com.microsoft.xcloud": "Xbox"
    ]

    /// Android doesn't share app names over ADB, so guess one from the package.
    var title: String {
        if let name = Self.known[package] { return name }
        let dull: Set<String> = ["com", "org", "net", "android", "app", "apps", "mobile", "client", "tv", "google", "io", "main"]
        let parts = package.split(separator: ".").map(String.init)
        let best = parts.last { !dull.contains($0.lowercased()) } ?? parts.last ?? package
        return best.prefix(1).uppercased() + best.dropFirst()
    }
}

struct AppsView: View {
    let connection: AdbConnection
    @State private var apps: [AndroidApp] = []
    @State private var showSystem = false
    @State private var search = ""
    @State private var loading = true
    @State private var selected: AndroidApp?
    @State private var danger: Danger?
    @State private var picking = false
    @State private var progress: Progress?
    @State private var message: String?

    struct Progress { let name: String; var share: Double }

    struct Danger: Identifiable {
        let app: AndroidApp
        let title: String
        let detail: String
        let button: String
        let command: String
        var id: String { command }
    }

    private var shown: [AndroidApp] {
        apps.filter { app in
            app.isSystem == showSystem && (search.isEmpty || app.package.localizedCaseInsensitiveContains(search)
                || app.title.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Picker("Kind", selection: $showSystem) {
                    Text("Installed").tag(false)
                    Text("System").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                if let progress {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(progress.share < 1 ? "Sending \(progress.name)" : "Installing \(progress.name)")
                        ProgressView(value: min(progress.share, 1))
                    }
                    .listRowBackground(Theme.card)
                }
                ForEach(shown) { app in
                    Button { selected = app } label: { row(app) }
                        .listRowBackground(Theme.card)
                }
                if !loading, shown.isEmpty {
                    Text("No apps here.").foregroundColor(.secondary).listRowBackground(Color.clear)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .overlay { if loading, apps.isEmpty { ProgressView() } }
            .searchable(text: $search, prompt: "Find an app")
            .autocorrectionDisabled()
            .refreshable { await load() }
            .navigationTitle("Apps")
            .toolbar {
                Button { picking = true } label: { Label("Install APK", systemImage: "plus") }
                    .disabled(progress != nil)
            }
            .confirmationDialog(
                selected?.title ?? "", isPresented: isPresented($selected), titleVisibility: .visible, presenting: selected
            ) { actions(for: $0) } message: { Text($0.package) }
            .alert(danger?.title ?? "", isPresented: isPresented($danger), presenting: danger) { item in
                Button(item.button, role: .destructive) { Task { await run(item.command) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.detail) }
            .alert(message ?? "", isPresented: isPresented($message)) { Button("OK") {} }
            .fileImporter(
                isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "apk") ?? .data, .data],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let files) = result, !files.isEmpty { Task { await install(files) } }
            }
        }
        .task { await load() }
    }

    private func isPresented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func row(_ app: AndroidApp) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.title).foregroundColor(.primary)
                Text(app.package).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if app.isDisabled { Text("Off").font(.caption.weight(.bold)).foregroundColor(.orange) }
        }
    }

    @ViewBuilder
    private func actions(for app: AndroidApp) -> some View {
        let package = shellQuoted(app.package)
        if app.isDisabled {
            Button("Turn on") { Task { await run("pm enable \(package)") } }
        } else {
            Button("Open") {
                Task {
                    await run(Self.openCommand(app.package), reload: false)
                }
            }
            Button("Force stop") { Task { await run("am force-stop \(package)", reload: false) } }
            Button("Turn off") {
                if app.isSystem {
                    danger = Danger(
                        app: app, title: "Turn off \(app.title)?",
                        detail: "This is a system app. Turning off the wrong one can stop the device from working properly. You can turn it back on here.",
                        button: "Turn off", command: "pm disable-user --user 0 \(package)"
                    )
                } else {
                    Task { await run("pm disable-user --user 0 \(package)") }
                }
            }
        }
        Button("Clear data", role: .destructive) {
            danger = Danger(
                app: app, title: "Clear \(app.title)'s data?", detail: "This signs you out and erases everything the app saved.",
                button: "Clear data", command: "pm clear \(package)"
            )
        }
        Button("Uninstall", role: .destructive) {
            danger = Danger(
                app: app, title: "Uninstall \(app.title)?",
                detail: app.isSystem
                    ? "This is a system app. Removing the wrong one can stop the device from starting. A factory reset brings it back."
                    : "The app and its data will be removed.",
                button: "Uninstall", command: app.isSystem ? "pm uninstall --user 0 \(package)" : "pm uninstall \(package)"
            )
        }
    }

    /// Finds the app's main screen, phone or TV style, and starts it. Older Androids need the monkey tool.
    private static func openCommand(_ package: String) -> String {
        "p=\(shellQuoted(package)); for c in LAUNCHER LEANBACK_LAUNCHER; do "
            + "a=$(cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.$c $p 2>/dev/null | tail -n 1); "
            + "case \"$a\" in android/*) ;; */*) am start -n \"$a\"; exit;; esac; done; "
            + "monkey -p $p -c android.intent.category.LAUNCHER -c android.intent.category.LEANBACK_LAUNCHER 1"
    }

    private func load() async {
        loading = true
        defer { loading = false }
        func list(_ flag: String) async throws -> [String] {
            try await connection.shell("pm list packages \(flag)").components(separatedBy: "\n").compactMap {
                $0.hasPrefix("package:") ? String($0.dropFirst(8)) : nil
            }
        }
        do {
            let off = Set(try await list("-d"))
            let user = try await list("-3").map { AndroidApp(package: $0, isSystem: false, isDisabled: off.contains($0)) }
            let system = try await list("-s").map { AndroidApp(package: $0, isSystem: true, isDisabled: off.contains($0)) }
            apps = (user + system).sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        } catch {
            message = error.localizedDescription
        }
    }

    private func run(_ command: String, reload: Bool = true) async {
        do {
            let output = try await connection.shell(command)
            let lower = output.lowercased()
            if lower.contains("no activities found") {
                message = "This app has no screen to open."
            } else if ["failure", "error", "exception", "failed"].contains(where: { lower.contains($0) }) {
                message = String(output.prefix(300))
            }
        } catch {
            message = error.localizedDescription
        }
        if reload { await load() }
    }

    private func install(_ files: [URL]) async {
        let name = files.count == 1 ? files[0].lastPathComponent : "\(files.count) files"
        guard files.allSatisfy({ $0.pathExtension.lowercased() == "apk" }) else {
            message = "Choose .apk files. For an app split into several APKs, select all of its files together."
            return
        }
        progress = Progress(name: name, share: 0)
        defer { progress = nil }
        var sent: [String] = []
        do {
            for (index, file) in files.enumerated() {
                let open = file.startAccessingSecurityScopedResource()
                defer { if open { file.stopAccessingSecurityScopedResource() } }
                let remote = "/data/local/tmp/adbpocket-\(index).apk"
                sent.append(remote)
                try await connection.push(file: file, to: remote) { share in
                    Task { @MainActor in
                        if progress != nil { progress?.share = (Double(index) + share) / Double(files.count) }
                    }
                }
            }
            progress?.share = 1
            let output = files.count == 1
                ? try await connection.shell("pm install -r \(sent[0])", timeout: 300_000)
                : try await installTogether(sent)
            message = output.contains("Success") ? "Installed \(name)." : "The device refused it: \(output.prefix(300))"
        } catch {
            message = error.localizedDescription
        }
        _ = try? await connection.shell("rm -f " + sent.joined(separator: " "))
        await load()
    }

    /// Installs the parts of a split app as one.
    private func installTogether(_ paths: [String]) async throws -> String {
        let created = try await connection.shell("pm install-create -r")
        guard let start = created.lastIndex(of: "["), let end = created.lastIndex(of: "]"), start < end,
              let session = Int(created[created.index(after: start)..<end]) else { return created }
        for (index, path) in paths.enumerated() {
            let output = try await connection.shell("pm install-write -S $(stat -c %s \(path)) \(session) part\(index) \(path)", timeout: 300_000)
            if !output.contains("Success") {
                _ = try? await connection.shell("pm install-abandon \(session)")
                return output
            }
        }
        return try await connection.shell("pm install-commit \(session)", timeout: 300_000)
    }
}

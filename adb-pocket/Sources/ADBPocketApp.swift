import SwiftUI

@main
struct ADBPocketApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = Session()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(session)
                .environmentObject(session.discovery)
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            session.discovery.restart()
            Task { await session.reconnectIfNeeded() }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var session: Session

    var body: some View {
        if session.phase == .connected, let connection = session.connection {
            TabView {
                RemoteView()
                    .tabItem { Label("Remote", systemImage: "dpad.fill") }
                ScreenView(connection: connection)
                    .tabItem { Label("Screen", systemImage: "rectangle.on.rectangle") }
                AppsView(connection: connection)
                    .tabItem { Label("Apps", systemImage: "square.grid.2x2.fill") }
                TerminalView(connection: connection)
                    .tabItem { Label("Terminal", systemImage: "terminal.fill") }
                DeviceView(connection: connection)
                    .tabItem { Label("Device", systemImage: "info.circle.fill") }
            }
            .id(ObjectIdentifier(connection))
        } else {
            DevicesView()
        }
    }
}

enum Theme {
    static let background = Color(red: 0.05, green: 0.07, blue: 0.08)
    static let card = Color(red: 0.11, green: 0.15, blue: 0.16)
    static let raised = Color(red: 0.17, green: 0.22, blue: 0.23)
}

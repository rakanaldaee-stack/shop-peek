import SwiftUI

private struct VideoSurface: UIViewRepresentable {
    let view: VideoLayerView
    func makeUIView(context: Context) -> VideoLayerView { view }
    func updateUIView(_ view: VideoLayerView, context: Context) {}
}

struct ScreenView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.scenePhase) private var scenePhase
    let connection: AdbConnection
    @StateObject private var stream = ScreenStream()
    @State private var began: Date?
    @State private var touch: CGPoint?

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { space in
                let area = fitted(in: space.size)
                ZStack {
                    Color.black
                    surface
                        .frame(width: area.width, height: area.height)
                        .contentShape(Rectangle())
                        .gesture(gesture(in: area.size))
                        .overlay(alignment: .topLeading) {
                            if let touch {
                                Circle()
                                    .fill(Color.accentColor.opacity(0.5))
                                    .frame(width: 34, height: 34)
                                    .offset(x: touch.x - 17, y: touch.y - 17)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            bar
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear { stream.start(connection) }
        .onDisappear { stream.stop() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { stream.start(connection) } else if phase == .background { stream.stop() }
        }
    }

    @ViewBuilder
    private var surface: some View {
        if let error = stream.errorText {
            Label(error, systemImage: "eye.slash.fill").foregroundColor(.secondary)
        } else if stream.mode == .screenshots, let picture = stream.picture {
            Image(uiImage: picture).resizable()
        } else {
            ZStack {
                VideoSurface(view: stream.view)
                if stream.mode == .starting { ProgressView("Starting the picture") }
            }
        }
    }

    private var bar: some View {
        HStack {
            button("arrow.uturn.backward", 4, "Back")
            button("house.fill", 3, "Home")
            button("square.stack.fill", 187, "Recent apps")
            button("power", 26, "Power")
            Button { stream.start(connection) } label: {
                Image(systemName: "arrow.clockwise").frame(maxWidth: .infinity, minHeight: 48)
            }
            .accessibilityLabel("Reload picture")
        }
        .font(.title3)
        .foregroundColor(.primary)
        .background(Theme.card)
    }

    private func button(_ icon: String, _ code: Int, _ name: String) -> some View {
        Button { session.press(code) } label: {
            Image(systemName: icon).frame(maxWidth: .infinity, minHeight: 48)
        }
        .accessibilityLabel(name)
    }

    private func fitted(in space: CGSize) -> CGRect {
        let scale = min(space.width / stream.size.width, space.height / stream.size.height)
        return CGRect(x: 0, y: 0, width: max(1, stream.size.width * scale), height: max(1, stream.size.height * scale))
    }

    private func gesture(in area: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if began == nil { began = Date() }
                touch = value.location
            }
            .onEnded { value in
                let time = Date().timeIntervalSince(began ?? Date())
                began = nil
                touch = nil
                send(from: value.startLocation, to: value.location, time: time, area: area)
            }
    }

    private func send(from start: CGPoint, to end: CGPoint, time: TimeInterval, area: CGSize) {
        func place(_ point: CGPoint) -> String {
            let x = min(max(point.x / area.width, 0), 0.999) * stream.size.width
            let y = min(max(point.y / area.height, 0), 0.999) * stream.size.height
            return "\(Int(x)) \(Int(y))"
        }
        let moved = hypot(end.x - start.x, end.y - start.y)
        if moved < 10 {
            // A swipe that stays in place is a long press.
            session.send(time < 0.45 ? "input tap \(place(start))" : "input swipe \(place(start)) \(place(start)) 800")
        } else {
            let milliseconds = Int(min(max(time, 0.08), 2) * 1000)
            session.send("input swipe \(place(start)) \(place(end)) \(milliseconds)")
        }
    }
}

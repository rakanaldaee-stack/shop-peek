import SwiftUI

struct RemoteView: View {
    @EnvironmentObject private var session: Session
    @State private var text = ""
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    HStack(spacing: 14) {
                        key("power", 26, "Power").foregroundColor(.red)
                        key("line.3.horizontal", 82, "Menu")
                        key("rectangle.on.rectangle", 178, "Input")
                        key("gearshape.fill", nil, "Settings") { session.send("am start -a android.settings.SETTINGS") }
                    }
                    pad
                    HStack(spacing: 14) {
                        key("arrow.uturn.backward", 4, "Back")
                        key("house.fill", 3, "Home")
                        key("square.stack.fill", 187, "Recent apps")
                    }
                    HStack(spacing: 14) {
                        key("speaker.wave.1.fill", 25, "Volume down")
                        key("speaker.slash.fill", 164, "Mute")
                        key("speaker.wave.3.fill", 24, "Volume up")
                    }
                    HStack(spacing: 14) {
                        key("backward.end.fill", 88, "Previous")
                        key("playpause.fill", 85, "Play or pause")
                        key("forward.end.fill", 87, "Next")
                    }
                    typeBox
                }
                .padding()
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle(session.device?.name ?? "Remote")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var pad: some View {
        ZStack {
            Circle().fill(Theme.card)
            arrow("chevron.up", 19, "Up").offset(y: -92)
            arrow("chevron.down", 20, "Down").offset(y: 92)
            arrow("chevron.left", 21, "Left").offset(x: -92)
            arrow("chevron.right", 22, "Right").offset(x: 92)
            Button { session.press(23) } label: {
                Text("OK")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.black)
                    .frame(width: 96, height: 96)
                    .background(Color.accentColor, in: Circle())
            }
        }
        .frame(width: 264, height: 264)
    }

    private func arrow(_ icon: String, _ code: Int, _ name: String) -> some View {
        Button { session.press(code) } label: {
            Image(systemName: icon)
                .font(.title.weight(.bold))
                .foregroundColor(.primary)
                .frame(width: 76, height: 76)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(name)
    }

    private func key(_ icon: String, _ code: Int?, _ name: String, action: (() -> Void)? = nil) -> some View {
        Button {
            if let code { session.press(code) }
            action?()
        } label: {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }

    private var typeBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Type on the device", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .submitLabel(.send)
                    .onSubmit(sendText)
                    .padding(12)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Button("Send", action: sendText).disabled(text.isEmpty || !isPlain)
            }
            if !isPlain {
                Text("Android's typing tool only accepts English letters, numbers and symbols.")
                    .font(.footnote).foregroundColor(.orange)
            }
            HStack(spacing: 14) {
                key("delete.left.fill", 67, "Delete")
                key("return", 66, "Enter")
            }
        }
    }

    private var isPlain: Bool { text.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 } }

    private func sendText() {
        guard !text.isEmpty, isPlain else { return }
        session.type(text)
        text = ""
        typing = true
    }
}

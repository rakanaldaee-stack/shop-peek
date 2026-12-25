# ADB Pocket

Control Android phones, tablets, TVs and boxes from an iPhone or iPad over Wi-Fi: remote, live screen, apps and a shell.

- `Engine/`: ADB client in C++ (authorization, Android 11+ pairing, TLS, streams, file push), built on BoringSSL.
- `Sources/`: the SwiftUI app.
- `Tests/`: runs the engine against Android emulators in GitHub Actions.

Each push builds an unsigned IPA under **Releases**. Only use it with devices you own.

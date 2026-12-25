import SwiftUI

// MARK: - Shop

struct ShopView: View {
    @EnvironmentObject private var model: AppModel
    @State private var filter = KindFilter.all
    @State private var target: DetailTarget?

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    private var shown: [ShopSection] {
        model.sections.compactMap { section in
            var copy = section
            copy.entries = section.entries.filter { filter.matches($0) }
            return copy.entries.isEmpty ? nil : copy
        }
    }

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background.ignoresSafeArea())
                .navigationTitle("Item Shop")
                .sheet(item: $target) { DetailView(target: $0) }
        }
        .task { await model.refreshIfStale() }
    }

    @ViewBuilder
    private var content: some View {
        if model.sections.isEmpty {
            if let error = model.errorText {
                VStack {
                    MessageView(icon: "wifi.exclamationmark", title: "Couldn't load the shop", text: error)
                    Button("Try again") { Task { await model.refresh() } }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 40)
                }
            } else {
                ProgressView("Loading the shop")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    resetRow
                    if let error = model.errorText {
                        Label("Showing the last saved shop. \(error)", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .padding(.horizontal)
                    }
                    chips
                    if shown.isEmpty {
                        MessageView(icon: "bag", title: "Nothing here today", text: "No \(filter.rawValue.lowercased()) in today's shop.")
                    }
                    ForEach(shown) { section in
                        Text(section.id)
                            .font(.title3.weight(.bold))
                            .padding(.horizontal)
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(section.entries) { entry in
                                Button {
                                    target = DetailTarget(entry: entry)
                                } label: {
                                    EntryCard(entry: entry)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                .padding(.vertical)
            }
            .refreshable { await model.refresh() }
        }
    }

    private var resetRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock")
            Text("New shop in")
            Text(DateParser.nextReset(), style: .timer)
                .monospacedDigit()
        }
        .font(.subheadline)
        .foregroundColor(.secondary)
        .padding(.horizontal)
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(KindFilter.allCases) { option in
                    Button {
                        filter = option
                    } label: {
                        Text(option.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(filter == option ? Color.accentColor : Theme.card)
                            .foregroundColor(filter == option ? .black : .primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }
}

// MARK: - Wishlist

struct WishlistView: View {
    @EnvironmentObject private var model: AppModel
    @State private var target: DetailTarget?

    private var inShop: [CosmeticItem] { model.wishlist.filter { model.offer(for: $0) != nil } }
    private var waiting: [CosmeticItem] { model.wishlist.filter { model.offer(for: $0) == nil } }

    var body: some View {
        NavigationStack {
            Group {
                if model.wishlist.isEmpty {
                    MessageView(
                        icon: "heart",
                        title: "Your wishlist is empty",
                        text: "Tap the heart on any skin or emote, or find one in Search."
                    )
                } else {
                    List {
                        if !inShop.isEmpty {
                            Section("In the shop now") { rows(inShop) }
                        }
                        if !waiting.isEmpty {
                            Section("Waiting for") { rows(waiting) }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Wishlist")
            .sheet(item: $target) { DetailView(target: $0) }
        }
    }

    private func rows(_ items: [CosmeticItem]) -> some View {
        ForEach(items) { item in
            ItemRow(item: item)
                .onTapGesture { target = DetailTarget(item: item, entry: model.offer(for: item)) }
                .listRowBackground(Theme.card)
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @EnvironmentObject private var model: AppModel
    @State private var text = ""
    @State private var filter = KindFilter.all
    @State private var results: [CosmeticItem] = []
    @State private var searching = false
    @State private var errorText: String?
    @State private var target: DetailTarget?

    private struct Query: Equatable {
        let text: String
        let filter: KindFilter
    }

    private var query: Query {
        Query(text: text.trimmingCharacters(in: .whitespaces), filter: filter)
    }

    private var filters: [KindFilter] { KindFilter.allCases.filter { $0 != .tracks } }

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background.ignoresSafeArea())
                .navigationTitle("Search")
                .searchable(
                    text: $text,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Any skin, emote or pickaxe"
                )
                .autocorrectionDisabled()
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Picker("Type", selection: $filter) {
                            ForEach(filters) { Text($0.rawValue).tag($0) }
                        }
                    }
                }
                .sheet(item: $target) { DetailView(target: $0) }
        }
        .task(id: query) { await run(query) }
    }

    @ViewBuilder
    private var content: some View {
        if query.text.count < 2 {
            MessageView(icon: "magnifyingglass", title: "Find anything", text: "Search every item, even ones that aren't in the shop today.")
        } else if let errorText {
            MessageView(icon: "wifi.exclamationmark", title: "Search failed", text: errorText)
        } else if results.isEmpty {
            if searching {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessageView(icon: "questionmark.circle", title: "No matches", text: "Check the spelling or change the type.")
            }
        } else {
            List(results) { item in
                ItemRow(item: item)
                    .onTapGesture { target = DetailTarget(item: item, entry: model.offer(for: item)) }
                    .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func run(_ query: Query) async {
        errorText = nil
        guard query.text.count >= 2 else {
            results = []
            return
        }
        searching = true
        // Wait for a pause in typing. A newer search cancels this one.
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled else { return }
        do {
            let found = try await API.search(query.text, type: query.filter.apiType)
            guard !Task.isCancelled else { return }
            results = found
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            errorText = error.localizedDescription
        }
        searching = false
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("dailyReminder") private var reminder = false
    @AppStorage("reminderMinutes") private var minutes = 600
    @AppStorage("mutePreviews") private var muted = false
    @State private var denied = false

    private var time: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                minutes = (parts.hour ?? 10) * 60 + (parts.minute ?? 0)
                Task { await apply() }
            }
        )
    }

    private var toggle: Binding<Bool> {
        Binding(
            get: { reminder },
            set: { value in
                reminder = value
                Task { await apply() }
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Daily shop reminder", isOn: toggle)
                    if reminder {
                        DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
                    }
                    if denied {
                        Text("Notifications are off for this app. Turn them on in the iPhone's Settings.")
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                } footer: {
                    Text("Wishlist alerts are automatic, but iOS decides when the app may check in the background, so they can be late. Opening the app always checks right away.")
                }
                .listRowBackground(Theme.card)

                Section("Previews") {
                    Toggle("Mute videos", isOn: $muted)
                }
                .listRowBackground(Theme.card)

                Section {
                    if let updated = model.lastUpdated {
                        LabeledContent("Shop updated", value: updated.formatted(date: .abbreviated, time: .shortened))
                    }
                    Link("Shop data: Fortnite-API", destination: URL(string: "https://fortnite-api.com")!)
                    Link("Preview videos: FN Api", destination: URL(string: "https://fn-api.cc")!)
                    Link("More preview videos: Fortnite.GG", destination: URL(string: "https://fortnite.gg")!)
                } header: {
                    Text("About")
                } footer: {
                    Text("Unofficial fan app. Not made or endorsed by Epic Games.")
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Settings")
        }
    }

    private func apply() async {
        let worked = await model.setDailyReminder(enabled: reminder, hour: minutes / 60, minute: minutes % 60)
        denied = !worked
        if !worked { reminder = false }
    }
}

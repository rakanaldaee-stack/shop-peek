import BackgroundTasks
import Foundation
import SwiftUI
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    nonisolated static let refreshTaskID = "shoppeek.refresh"

    @Published private(set) var sections: [ShopSection] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var wishlist: [CosmeticItem] = []

    private let defaults = UserDefaults.standard
    private let wishlistKey = "wishlist"
    private let notifiedKey = "notifiedIDs"

    private var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("shop.json")
    }

    private init() {
        if let data = defaults.data(forKey: wishlistKey),
           let saved = try? JSONDecoder().decode([CosmeticItem].self, from: data) {
            wishlist = saved
        }
        if let data = try? Data(contentsOf: cacheFile),
           let saved = try? API.parseShop(data) {
            sections = saved
            let attributes = try? FileManager.default.attributesOfItem(atPath: cacheFile.path)
            lastUpdated = attributes?[.modificationDate] as? Date
        }
    }

    // MARK: Shop

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let data = try await API.shopData()
            let parsed = try API.parseShop(data)
            guard !parsed.isEmpty else {
                errorText = "The shop came back empty. Try again in a few minutes."
                return
            }
            sections = parsed
            lastUpdated = Date()
            errorText = nil
            try? data.write(to: cacheFile)
            await notifyWishlistMatches()
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            errorText = error.localizedDescription
        }
    }

    func refreshIfStale() async {
        let lastReset = DateParser.nextReset().addingTimeInterval(-86400)
        if let lastUpdated, lastUpdated > lastReset, Date().timeIntervalSince(lastUpdated) < 1800 { return }
        await refresh()
    }

    /// The offer that sells this item now. A single-item offer beats a bundle.
    func offer(for item: CosmeticItem) -> ShopEntry? {
        let offers = sections.flatMap { $0.entries }.filter { entry in
            entry.items.contains { $0.id == item.id }
        }
        return offers.first { !$0.isBundle } ?? offers.first
    }

    // MARK: Wishlist

    func isWished(_ item: CosmeticItem) -> Bool {
        wishlist.contains { $0.id == item.id }
    }

    func toggleWish(_ item: CosmeticItem) {
        if isWished(item) {
            wishlist.removeAll { $0.id == item.id }
        } else {
            wishlist.insert(item, at: 0)
            markAsNotifiedIfInShop(item)
            Task { await requestNotifications() }
        }
        if let data = try? JSONEncoder().encode(wishlist) {
            defaults.set(data, forKey: wishlistKey)
        }
    }

    // MARK: Notifications

    @discardableResult
    func requestNotifications() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let granted = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        return granted ?? false
    }

    /// You already know it's in the shop if you just wished for it there.
    private func markAsNotifiedIfInShop(_ item: CosmeticItem) {
        guard offer(for: item) != nil else { return }
        var notified = Set(defaults.stringArray(forKey: notifiedKey) ?? [])
        notified.insert(item.id)
        defaults.set(Array(notified), forKey: notifiedKey)
    }

    private func notifyWishlistMatches() async {
        let inShop = wishlist.filter { offer(for: $0) != nil }
        let already = Set(defaults.stringArray(forKey: notifiedKey) ?? [])
        // Items that left the shop drop off this list, so they alert again next time.
        defaults.set(inShop.map { $0.id }, forKey: notifiedKey)

        let fresh = inShop.filter { !already.contains($0.id) }
        guard !fresh.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = fresh.count == 1 ? "\(fresh[0].name) is in the shop!" : "\(fresh.count) wishlist items are in the shop!"
        content.body = fresh.map { item in
            let price = offer(for: item)?.price ?? 0
            return "\(item.name) (\(price) V-Bucks)"
        }.joined(separator: ", ")
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    func setDailyReminder(enabled: Bool, hour: Int, minute: Int) async -> Bool {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["daily"])
        guard enabled else { return true }
        guard await requestNotifications() else { return false }
        let content = UNMutableNotificationContent()
        content.title = "New item shop"
        content.body = "Open the app to see today's shop and check your wishlist."
        content.sound = .default
        let trigger = UNCalendarNotificationTrigger(
            dateMatching: DateComponents(hour: hour, minute: minute),
            repeats: true
        )
        try? await center.add(UNNotificationRequest(identifier: "daily", content: content, trigger: trigger))
        return true
    }

    // MARK: Background check

    func scheduleBackgroundCheck() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        // Give the data source a few minutes after the reset, and also check during the day.
        let afterReset = DateParser.nextReset().addingTimeInterval(300)
        request.earliestBeginDate = min(afterReset, Date().addingTimeInterval(4 * 3600))
        try? BGTaskScheduler.shared.submit(request)
    }

    func backgroundCheck() async {
        scheduleBackgroundCheck()
        await refresh()
    }
}

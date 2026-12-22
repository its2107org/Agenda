import AppIntents
import BackgroundTasks
import SwiftUI
import UserNotifications

@main
struct AgendaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .task {
                    if await SelfTest.runIfRequested() { return }
                    await Demo.runIfRequested()
                    guard !Demo.isOn else { return }
                    // Gets the speech engine ready now, so the microphone starts instantly later.
                    Task.detached(priority: .utility) { try? await LiveTranscriber.prepareSpeechFiles() }
                    await Nudges.requestPermissions()
                    await Nudges.rescheduleAll()
                    AgendaStore.shared.tidyOldDone()
                }
                .onOpenURL { url in Router.shared.open(url) }
        }
        .onChange(of: scenePhase) { _, phase in
            guard !Demo.isOn, !SelfTest.isRequested else { return }
            if phase == .background {
                AgendaStore.shared.flushPending()
                Router.shared.saveWaiting()
            }
            guard phase == .active else { return }
            AgendaStore.shared.reload()
            AgendaStore.shared.writeSnapshot()
            Router.shared.resumeWaiting()
            Router.shared.checkShareInbox()
            Task {
                await CalendarLink.shared.refresh()
                await Nudges.rescheduleAll()
            }
            BackgroundRefresh.schedule()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Nudges.registerCategories()
        BackgroundRefresh.register()
        AgendaShortcuts.updateAppShortcutParameters()
        return true
    }

    // Show nudges even while Agenda is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    // Buttons on a nudge (Done, In an hour, Tomorrow), or a tap on it.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        await Nudges.handle(action: action, userInfo: info)
    }
}

/// Keeps the morning and evening round-ups fresh even if Agenda isn't opened for a while.
enum BackgroundRefresh {
    static let identifier = "agenda.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            schedule()
            let work = Task { @MainActor in
                AgendaStore.shared.reload()
                AgendaStore.shared.writeSnapshot()
                await Nudges.rescheduleAll()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date().addingTimeInterval(3 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }
}

enum AppTab: Hashable {
    case today, lists, calendar, routines, search
}

/// Which screen and sheet are showing. Siri, widgets and links use it to jump to the right place.
@MainActor
@Observable
final class Router {
    static let shared = Router()

    enum Sheet: Identifiable, Equatable {
        case brainDump(listening: Bool)
        case review
        case settings
        case newItem
        case item(UUID)
        case routine(UUID?)

        var id: String {
            switch self {
            case .brainDump: "dump"
            case .review: "review"
            case .settings: "settings"
            case .newItem: "new"
            case .item(let id): "item-\(id)"
            case .routine(let id): "routine-\(id?.uuidString ?? "new")"
            }
        }
    }

    var tab: AppTab = .today
    var sheet: Sheet?
    /// What the sorter suggested, waiting for the owner to check on the review sheet.
    var proposals: [Proposal] = []
    var proposalNote: String?
    var isSorting = false
    var sortingLabel = ""

    /// A short "Added …" note shown after a quick add, so the owner can see where it went.
    var toast: Toast?

    struct Toast: Equatable {
        var id = UUID()
        var itemID: UUID
        var title: String
        var detail: String
    }

    private init() {}

    func showAdded(_ item: Item) {
        let store = AgendaStore.shared
        var parts: [String] = []
        if let due = item.due { parts.append(DateWords.short(due, hasTime: item.hasTime)) }
        parts.append(store.category(item.categoryID).name)
        parts += item.tagList.map { "#\($0)" }
        let toast = Toast(itemID: item.id, title: item.title, detail: parts.joined(separator: " · "))
        self.toast = toast
        guard !Demo.isOn else { return }
        Task {
            try? await Task.sleep(for: .seconds(4))
            if self.toast?.id == toast.id { self.toast = nil }
        }
    }

    /// Shows the latest version of a quick-added to-do (the AI may have refined its list and tags).
    func refreshToast() {
        guard let toast, let item = AgendaStore.shared.item(toast.itemID) else { return }
        var parts: [String] = []
        if let due = item.due { parts.append(DateWords.short(due, hasTime: item.hasTime)) }
        parts.append(AgendaStore.shared.category(item.categoryID).name)
        parts += item.tagList.map { "#\($0)" }
        self.toast?.detail = parts.joined(separator: " · ")
    }

    func startBrainDump(listening: Bool) {
        // The words left from last time, before the screen reads them (Agenda may only just be opening).
        if !SelfTest.isRequested { loadWaiting() }
        sheet = .brainDump(listening: listening)
    }

    func open(_ url: URL) {
        guard url.scheme == "agenda" else { return }
        switch url.host() {
        case "dump": startBrainDump(listening: true)
        case "type", "new": startBrainDump(listening: false)
        case "today": tab = .today
        case "calendar": tab = .calendar
        case "reminders": tab = .routines
        case "item":
            if let id = UUID(uuidString: url.lastPathComponent) { sheet = .item(id) }
        case "routine":
            if let id = UUID(uuidString: url.lastPathComponent) { sheet = .routine(id) }
        default: break
        }
    }

    /// Sorts words the owner said or typed, then shows the suggestions to check.
    func sort(_ text: String, source: Item.Source) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        loadWaiting()
        words.append(Waiting.Words(text: trimmed, source: source))
        draft = ""
        saveWaiting()
        startSorting(label: "Sorting your list…")
    }

    /// Picks up anything shared to Agenda from another app and sorts it.
    func checkShareInbox() {
        guard !isSorting, sheet == nil else { return }
        let drops = ShareInbox.all().filter { !leftForLater.contains($0.id) }
        guard !drops.isEmpty else { return }
        startSorting(drops: drops, label: drops.count == 1 ? "Reading what you shared…" : "Reading \(drops.count) things you shared…")
    }

    /// Works through what was shared, then any words, adding to the suggestions as it goes. Each one stays saved
    /// until its suggestions are, so nothing is lost if Agenda is closed part-way.
    private func startSorting(drops: [SharedDrop] = [], label: String) {
        sheet = .review
        // The run that's going picks up new words by itself.
        guard !isSorting else { return }
        isSorting = true
        sortingLabel = label
        sortingRun += 1
        let run = sortingRun
        reading = drops.map(\.id)
        Task {
            for drop in drops {
                let outcome = await Sorter.sortShared(drop, categories: AgendaStore.shared.categories)
                guard run == sortingRun else { return }
                take(outcome)
                reading.removeAll { $0 == drop.id }
                if saveWaiting() {
                    ShareInbox.remove(drop.id)
                } else {
                    unsavedDrops.append(drop.id)
                }
            }
            while let next = words.first {
                let outcome = await Sorter.sort(next.text, categories: AgendaStore.shared.categories, source: next.source)
                guard run == sortingRun else { return }
                take(outcome)
                words.removeAll { $0.id == next.id }
                // Nothing found in it: the words go back to the brain dump, to try again.
                if outcome.proposals.isEmpty { backToDraft(next.text) }
                saveWaiting()
            }
            isSorting = false
            // Finished behind another screen that has since closed.
            if sheet == nil, !proposals.isEmpty { sheet = .review }
        }
    }

    private func take(_ outcome: Sorter.Outcome) {
        proposals += outcome.proposals
        proposalNote = proposalNote ?? outcome.note
    }

    // MARK: - Kept until added

    /// A brain dump still being written or spoken.
    var draft = ""
    private var words: [Waiting.Words] = []
    /// Shared things already sorted whose suggestions couldn't be saved: they stay in the inbox until the
    /// suggestions are added or turned down.
    private var unsavedDrops: [UUID] = []
    /// Shared things in the run that's going that haven't been read yet.
    private var reading: [UUID] = []
    /// Shared things whose reading was cancelled: still in the inbox, and tried again next time Agenda opens.
    private var leftForLater: Set<UUID> = []
    /// Goes up when sorting starts or is cancelled, so a cancelled run's answer is ignored.
    private var sortingRun = 0
    private var waitingLoaded = false

    private func loadWaiting() {
        guard !waitingLoaded, !Demo.isOn, let saved = Waiting.load() else { return }
        waitingLoaded = true
        if draft.isEmpty { draft = saved.draft }
        words = saved.words + words
        proposals = saved.proposals + proposals
        proposalNote = proposalNote ?? saved.note
    }

    @discardableResult
    func saveWaiting() -> Bool {
        loadWaiting()
        guard waitingLoaded else { return false }
        return Waiting(draft: draft, words: words, proposals: proposals, note: proposalNote).save()
    }

    /// When Agenda opens: brings back suggestions that weren't added, or sorts words that never got sorted.
    func resumeWaiting() {
        loadWaiting()
        leftForLater = []
        showWaiting()
    }

    /// A sheet has closed: shows whatever came in, or was waiting, behind it.
    func sheetClosed() {
        guard !Demo.isOn, !SelfTest.isRequested, !isSorting, sheet == nil else { return }
        // "Nothing to add" was swiped away: its note isn't kept for next time.
        if proposals.isEmpty, words.isEmpty, proposalNote != nil || !unsavedDrops.isEmpty { clearProposals() }
        showWaiting()
        checkShareInbox()
    }

    private func showWaiting() {
        guard !isSorting, sheet == nil else { return }
        if !words.isEmpty {
            startSorting(label: "Sorting your list…")
        } else if !proposals.isEmpty {
            sheet = .review
        }
    }

    /// Cancelled part-way: words not sorted yet go back to the brain dump, and shared things not read yet stay
    /// for next time. Anything already sorted is left to be looked at.
    func stopSorting() {
        guard isSorting else { return }
        sortingRun += 1
        isSorting = false
        leftForLater.formUnion(reading)
        reading = []
        words.forEach { backToDraft($0.text) }
        words = []
        saveWaiting()
    }

    private func backToDraft(_ text: String) {
        draft = draft.isEmpty ? text : draft + "\n" + text
    }

    /// The suggestions were added or turned down.
    func clearProposals() {
        unsavedDrops.forEach { ShareInbox.remove($0) }
        unsavedDrops = []
        proposals = []
        proposalNote = nil
        saveWaiting()
    }
}

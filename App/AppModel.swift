import SwiftUI
import WidgetKit
import UserNotifications

@main
struct SchoolPlannerApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Notifier.reschedule(model.data)
                        WidgetCenter.shared.reloadAllTimelines()
                    }
                }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var data: PlannerData { didSet { scheduleSave() } }
    @Published var importing = false
    @Published var importMessage: String?
    private var saveTask: Task<Void, Never>?

    init() { data = Store.load() }

    var engine: ScheduleEngine { ScheduleEngine(data: data) }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            Store.save(self.data)
            Notifier.reschedule(self.data)
        }
    }

    func setClass(_ name: String) {
        let changed = name != data.className
        data.className = name
        guard changed, let src = Store.sourceURL else { return }
        Task {
            importing = true
            defer { importing = false }
            do {
                let found = try await ScheduleImporter.lessons(from: src, className: name)
                data.lessons = found
                data.manualMode = false
            } catch {
                importMessage = error.localizedDescription
            }
        }
    }

    func importDocument(from url: URL) async {
        importing = true
        defer { importing = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let staged = try Store.stageSource(from: url)
            try await finishImport(staged, displayName: url.lastPathComponent)
        } catch {
            importMessage = error.localizedDescription
        }
    }

    func importPhoto(_ photo: Data) async {
        importing = true
        defer { importing = false }
        do {
            let staged = try Store.stageSource(data: photo, ext: "jpg")
            try await finishImport(staged, displayName: "Фото расписания")
        } catch {
            importMessage = error.localizedDescription
        }
    }

    private func finishImport(_ staged: URL, displayName: String) async throws {
        do {
            let found = try await ScheduleImporter.lessons(from: staged, className: data.className)
            Store.promoteSource(staged)
            data.lessons = found
            data.manualMode = false
            data.sourceFileName = displayName
        } catch {
            Store.discardStaged(staged)
            throw error
        }
    }

    func restore(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: url),
              let v = try? JSONDecoder().decode(PlannerData.self, from: d) else {
            importMessage = "Не удалось прочитать файл резервной копии."
            return
        }
        data = v
    }
}

// MARK: - Уведомления «скоро урок»

enum Notifier {
    static func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// iOS хранит не более 64 запланированных уведомлений — планируем ближайшие 60.
    static func reschedule(_ data: PlannerData) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        guard data.notificationsEnabled, !data.lessons.isEmpty else { return }

        let engine = ScheduleEngine(data: data)
        let cal = engine.cal
        let now = Date()
        var count = 0
        for offset in 0..<21 {
            guard let day = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: now)) else { continue }
            for l in engine.lessons(on: day) {
                let fire = l.start.addingTimeInterval(-Double(data.notifyMinutes) * 60)
                if fire <= now { continue }
                let content = UNMutableNotificationContent()
                content.title = "\(l.number) урок: \(l.subject)"
                let parts = [l.room.isEmpty ? "" : "каб. \(l.room)", l.teacher].filter { !$0.isEmpty }
                content.body = "Начало в \(l.start.hm)" + (parts.isEmpty ? "" : " · " + parts.joined(separator: " · "))
                content.sound = .default
                let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                center.add(UNNotificationRequest(identifier: "lesson-\(Int(l.start.timeIntervalSince1970))",
                                                 content: content, trigger: trigger))
                count += 1
                if count >= 60 { return }
            }
        }
    }
}

import Foundation
import SwiftUI
import WidgetKit

enum AppGroup {
    /// Должен совпадать с App Group в обоих таргетах (см. README).
    static let id = "group.com.tutovegor773-coder.schoolplanner"
}

enum WeekParity: Int, Codable, CaseIterable, Hashable {
    case both = 0, odd = 1, even = 2
    var title: String {
        switch self {
        case .both: return "Каждую неделю"
        case .odd: return "Нечётная"
        case .even: return "Чётная"
        }
    }
}

struct Lesson: Codable, Identifiable, Hashable {
    var id = UUID()
    var weekday: Int          // 1 = понедельник … 7 = воскресенье
    var number: Int           // номер урока
    var subject: String
    var teacher: String = ""
    var room: String = ""
    var week: WeekParity = .both
}

struct Bell: Codable, Identifiable, Hashable {
    var number: Int
    var startMinutes: Int     // минут от полуночи
    var endMinutes: Int
    var id: Int { number }

    static var defaults: [Bell] {
        (0..<8).map { Bell(number: $0 + 1, startMinutes: 510 + $0 * 55, endMinutes: 555 + $0 * 55) }
    }
}

/// Замена или отмена конкретного урока в конкретный день.
struct Replacement: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var number: Int
    var cancelled = false
    var subject: String?
    var teacher: String?
    var room: String?
}

/// Каникулы, праздники, выходные (диапазон дат включительно).
struct DayOff: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Date
    var end: Date
    var title: String
}

struct PlannerData: Codable, Equatable {
    var className = ""
    var lessons: [Lesson] = []
    var bells: [Bell] = Bell.defaults
    var replacements: [Replacement] = []
    var daysOff: [DayOff] = []
    var alternatingWeeks = false
    var swapParity = false
    var notificationsEnabled = true
    var notifyMinutes = 5
    var manualMode = false
    var sourceFileName: String?
}

// MARK: - Хранилище в App Group (общее для приложения и виджета)

enum Store {
    static var folder: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppGroup.id)
        ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var dataURL: URL { folder.appendingPathComponent("planner.json") }
    static var backupURL: URL { folder.appendingPathComponent("planner.backup.json") }

    static func load() -> PlannerData {
        let dec = JSONDecoder()
        if let d = try? Data(contentsOf: dataURL), let v = try? dec.decode(PlannerData.self, from: d) { return v }
        if let d = try? Data(contentsOf: backupURL), let v = try? dec.decode(PlannerData.self, from: d) { return v }
        return PlannerData()
    }

    static func save(_ data: PlannerData) {
        let fm = FileManager.default
        if fm.fileExists(atPath: dataURL.path) {          // автоматическая копия предыдущей версии
            try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: dataURL, to: backupURL)
        }
        if let d = try? JSONEncoder().encode(data) { try? d.write(to: dataURL, options: .atomic) }
        WidgetCenter.shared.reloadAllTimelines()
    }

    // Исходный документ хранится, чтобы можно было пересобрать расписание при смене класса.
    static var sourceURL: URL? {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.hasPrefix("source.") }
    }

    static func stageSource(from url: URL) throws -> URL {
        let ext = url.pathExtension.isEmpty ? "dat" : url.pathExtension.lowercased()
        let dest = folder.appendingPathComponent("incoming." + ext)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }

    static func stageSource(data: Data, ext: String) throws -> URL {
        let dest = folder.appendingPathComponent("incoming." + ext)
        try data.write(to: dest, options: .atomic)
        return dest
    }

    static func promoteSource(_ staged: URL) {
        let fm = FileManager.default
        if let old = sourceURL { try? fm.removeItem(at: old) }
        let dest = folder.appendingPathComponent("source." + staged.pathExtension)
        try? fm.moveItem(at: staged, to: dest)
    }

    static func discardStaged(_ staged: URL) { try? FileManager.default.removeItem(at: staged) }

    static func exportBackup(_ data: PlannerData) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SchoolPlanner-backup.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        guard let d = try? enc.encode(data) else { return nil }
        try? d.write(to: url, options: .atomic)
        return url
    }
}

// MARK: - Цвета предметов (стабильные между запусками и между приложением и виджетом)

enum Palette {
    static let colors: [Color] = [
        Color(red: 0.20, green: 0.45, blue: 0.95), Color(red: 0.95, green: 0.55, blue: 0.15),
        Color(red: 0.20, green: 0.68, blue: 0.40), Color(red: 0.60, green: 0.35, blue: 0.85),
        Color(red: 0.92, green: 0.30, blue: 0.50), Color(red: 0.10, green: 0.62, blue: 0.68),
        Color(red: 0.38, green: 0.36, blue: 0.85), Color(red: 0.85, green: 0.28, blue: 0.25),
        Color(red: 0.45, green: 0.62, blue: 0.20), Color(red: 0.60, green: 0.45, blue: 0.30)
    ]
    static func color(for subject: String) -> Color {
        var h: UInt32 = 5381
        for u in subject.lowercased().unicodeScalars { h = h &* 33 &+ u.value }
        return colors[Int(h % UInt32(colors.count))]
    }
}

extension Date {
    private static let hmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    var hm: String { Date.hmFormatter.string(from: self) }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

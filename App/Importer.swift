import Foundation
import UIKit
import Vision
import PDFKit
import Compression

enum ImportError: LocalizedError {
    case unsupported(String)
    case classNotFound(String)
    case unreadable

    var errorDescription: String? {
        switch self {
        case .unsupported(let m): return m
        case .classNotFound(let c):
            return "Не нашёл класс «\(c)» в документе. Класс должен быть подписан в заголовке столбца таблицы (например, «10А»). Можно сменить класс или добавить уроки вручную."
        case .unreadable: return "Не удалось прочитать файл."
        }
    }
}

func bestOf(_ a: [Lesson], _ b: [Lesson]) -> [Lesson] { b.count > a.count ? b : a }

// MARK: - Точка входа

enum ScheduleImporter {
    static func lessons(from url: URL, className: String) async throws -> [Lesson] {
        let ext = url.pathExtension.lowercased()
        return try await Task.detached(priority: .userInitiated) { () throws -> [Lesson] in
            var best: [Lesson] = []
            switch ext {
            case "jpg", "jpeg", "png", "heic", "heif", "tiff", "bmp", "dat":
                guard let img = UIImage(contentsOfFile: url.path) else { throw ImportError.unreadable }
                best = OCRParser.lessons(boxes: try OCR.recognize(img), className: className)

            case "pdf":
                guard let doc = PDFDocument(url: url) else { throw ImportError.unreadable }
                for i in 0..<min(doc.pageCount, 12) {
                    guard let page = doc.page(at: i) else { continue }
                    let b = page.bounds(for: .mediaBox)
                    let scale = 2600 / max(b.width, b.height)
                    let img = page.thumbnail(of: CGSize(width: b.width * scale, height: b.height * scale), for: .mediaBox)
                    best = bestOf(best, OCRParser.lessons(boxes: try OCR.recognize(img), className: className))
                }

            case "xlsx":
                guard let zip = ZipArchive(data: try Data(contentsOf: url)) else { throw ImportError.unreadable }
                for g in XLSXReader.grids(zip) { best = bestOf(best, GridParser.lessons(grid: g, className: className)) }

            case "docx":
                guard let zip = ZipArchive(data: try Data(contentsOf: url)),
                      let xml = zip.data(for: "word/document.xml") else { throw ImportError.unreadable }
                let p = DocxParser(); p.run(xml)
                for g in p.tables { best = bestOf(best, GridParser.lessons(grid: g, className: className)) }

            case "csv", "tsv", "txt":
                let raw = try Data(contentsOf: url)
                let text = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .windowsCP1251) ?? ""
                best = GridParser.lessons(grid: CSVReader.grid(text), className: className)

            case "xls", "doc":
                throw ImportError.unsupported("Старые форматы .xls и .doc не поддерживаются. Сохраните файл как .xlsx / .docx или PDF.")
            default:
                throw ImportError.unsupported("Формат «.\(ext)» не поддерживается. Подойдут PDF, JPG, PNG, XLSX, DOCX, CSV.")
            }
            if best.isEmpty { throw ImportError.classNotFound(className) }
            return best
        }.value
    }
}

// MARK: - Разбор текста ячейки: предмет / преподаватель / кабинет

enum CellParser {
    static func match(_ pattern: String, in s: String) -> (range: Range<String.Index>, groups: [String])? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range, in: s) else { return nil }
        var groups: [String] = []
        for i in 1..<m.numberOfRanges {
            groups.append(Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "")
        }
        return (r, groups)
    }

    static func parse(_ raw: String) -> (subject: String, teacher: String, room: String) {
        var s = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var teacher = "", room = ""

        // Фамилия И.О.
        if let m = match(#"[А-ЯЁ][а-яё]+(?:-[А-ЯЁ][а-яё]+)?\s+[А-ЯЁ]\.\s*(?:[А-ЯЁ]\.)?"#, in: s) {
            teacher = String(s[m.range]).trimmingCharacters(in: .whitespaces)
            s.removeSubrange(m.range)
        }
        // Кабинет
        if let m = match(#"(?i)(?:каб(?:инет)?\.?|ауд(?:итория)?\.?|к\.)\s*(\d{1,3}[а-яa-z]?)(?![а-яa-z\d])"#, in: s) {
            room = m.groups[0]
            s.removeSubrange(m.range)
        } else if let m = match(#"(?:^|\s)(\d{1,3}[а-яА-Яa-zA-Z]?)\s*$"#, in: s) {
            var rest = s
            rest.removeSubrange(m.range)
            if !rest.trimmingCharacters(in: .whitespaces).isEmpty { room = m.groups[0]; s = rest }
        } else if let m = match(#"(?i)(спортзал|с/з|спорт\.?\s*зал|акт\.?\s*зал|актовый зал)"#, in: s) {
            room = m.groups[0]
            s.removeSubrange(m.range)
        }
        let subject = s.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-–—/.\u{00A0}"))
        return (subject.count < 2 ? "" : subject, teacher, room)
    }
}

// MARK: - Разбор таблицы (Excel / Word / CSV)

enum GridParser {
    static func norm(_ s: String) -> String {
        let map: [Character: Character] = ["a": "а", "b": "в", "c": "с", "e": "е", "h": "н",
                                           "k": "к", "m": "м", "o": "о", "p": "р", "t": "т", "x": "х"]
        let t = s.lowercased().replacingOccurrences(of: "класс", with: "")
        return String(t.filter { $0.isLetter || $0.isNumber }.map { map[$0] ?? $0 })
    }

    static func isClassHeader(_ s: String) -> Bool {
        norm(s).range(of: #"^\d{1,2}[а-я]$"#, options: .regularExpression) != nil
    }

    static func lessonNumber(_ s: String) -> Int? {
        let firstLine = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
        let t = firstLine.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: ".)"))
        guard t.count <= 2, let n = Int(t), (1...12).contains(n) else { return nil }
        return n
    }

    static func dayIndex(from s: String) -> Int? {
        guard let word = s.lowercased().split(whereSeparator: { !$0.isLetter }).first else { return nil }
        let t = String(word)
        let table: [(Int, [String])] = [
            (1, ["пн", "пон", "понедельник"]), (2, ["вт", "втр", "вторник"]), (3, ["ср", "сре", "среда"]),
            (4, ["чт", "чет", "четверг"]), (5, ["пт", "пят", "пятница"]), (6, ["сб", "суб", "суббота"]),
            (7, ["вс", "вск", "воскресенье"])
        ]
        for (d, names) in table where names.contains(t) { return d }
        return nil
    }

    /// Ищет заголовок класса и читает столбец под ним: уроки идут сверху вниз,
    /// номер урока берётся из левых столбцов, начало нового дня — когда номер сбрасывается
    /// (или по подписи дня недели, если она есть).
    static func lessons(grid: [[String]], className: String) -> [Lesson] {
        let target = norm(className)
        guard !target.isEmpty else { return [] }
        var best: [Lesson] = []
        for (r0, row) in grid.enumerated() {
            for (c0, cell) in row.enumerated() where norm(cell) == target {
                best = bestOf(best, extract(grid, r0, c0))
            }
        }
        return best
    }

    private static func extract(_ grid: [[String]], _ r0: Int, _ c0: Int) -> [Lesson] {
        var result: [Lesson] = []
        var weekday = 1, last = 0
        var current: (day: Int, num: Int, text: String)?

        func flush() {
            if let c = current {
                let p = CellParser.parse(c.text)
                if !p.subject.isEmpty {
                    result.append(Lesson(weekday: c.day, number: c.num, subject: p.subject, teacher: p.teacher, room: p.room))
                }
            }
            current = nil
        }

        for r in (r0 + 1)..<grid.count {
            let row = grid[r]
            let text = c0 < row.count ? row[c0] : ""
            if isClassHeader(text) { break }

            var num: Int?
            var dayFound: Int?
            for c in 0..<min(c0, row.count) {
                if dayFound == nil, let d = dayIndex(from: row[c]) { dayFound = d }
                if num == nil, let n = lessonNumber(row[c]) { num = n }
            }
            if let d = dayFound { flush(); weekday = d; last = 0 }
            if let n = num {
                flush()
                if n <= last && last > 0 { weekday += 1 }
                if weekday > 7 { break }
                last = n
                current = (weekday, n, text)
            } else if current != nil {
                current?.text += "\n" + text
            }
        }
        flush()
        return result
    }
}

// MARK: - Распознавание фото / сканов

struct TextBox {
    var text: String
    var rect: CGRect      // нормализованные координаты, начало — сверху слева
}

enum OCR {
    static func recognize(_ image: UIImage) throws -> [TextBox] {
        let fixed = normalize(image)
        guard let cg = fixed.cgImage else { throw ImportError.unreadable }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["ru-RU", "en-US"]
        req.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        return (req.results ?? []).compactMap { o in
            guard let c =

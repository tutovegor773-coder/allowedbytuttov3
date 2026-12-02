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
            guard let c = o.topCandidates(1).first else { return nil }
            let b = o.boundingBox
            return TextBox(text: c.string, rect: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
        }
    }

    /// Применяет ориентацию EXIF и ограничивает размер.
    static func normalize(_ img: UIImage) -> UIImage {
        let w = img.size.width * img.scale, h = img.size.height * img.scale
        let s = min(1, 3200 / max(w, h))
        let size = CGSize(width: w * s, height: h * s)
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        f.opaque = true
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            img.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

enum OCRParser {
    static func lessons(boxes: [TextBox], className: String) -> [Lesson] {
        let target = GridParser.norm(className)
        guard !target.isEmpty else { return [] }
        var best: [Lesson] = []
        for h in boxes where GridParser.norm(h.text) == target {
            best = bestOf(best, extract(boxes, header: h))
        }
        return best
    }

    private static func extract(_ boxes: [TextBox], header h: TextBox) -> [Lesson] {
        // Строка заголовков классов → границы столбца нужного класса.
        let tol = max(h.rect.height * 0.8, 0.008)
        let headerRow = boxes
            .filter { abs($0.rect.midY - h.rect.midY) < tol && GridParser.isClassHeader($0.text) }
            .sorted { $0.rect.midX < $1.rect.midX }
        guard let idx = headerRow.firstIndex(where: { $0.rect == h.rect }) else { return [] }
        let xs = headerRow.map { $0.rect.midX }
        let leftGap = idx > 0 ? (xs[idx] - xs[idx - 1]) / 2 : (idx + 1 < xs.count ? (xs[idx + 1] - xs[idx]) / 2 : 0.06)
        let rightGap = idx + 1 < xs.count ? (xs[idx + 1] - xs[idx]) / 2 : leftGap
        let left = xs[idx] - leftGap, right = xs[idx] + rightGap

        // Номера уроков: самая «населённая» колонка цифр слева от столбца класса.
        let cands = boxes.filter {
            $0.rect.midX < left && $0.rect.midY > h.rect.midY && GridParser.lessonNumber($0.text) != nil
        }
        let groups = Dictionary(grouping: cands) { Int(($0.rect.midX / 0.03).rounded()) }
        guard let group = groups.max(by: { $0.value.count < $1.value.count })?.value, !group.isEmpty else { return [] }
        let mean = group.map { $0.rect.midX }.reduce(0, +) / CGFloat(group.count)
        let anchors = cands.filter { abs($0.rect.midX - mean) < 0.03 }.sorted { $0.rect.midY < $1.rect.midY }
        guard anchors.count >= 2 else { return [] }

        var result: [Lesson] = []
        var weekday = 1, last = 0
        for (k, a) in anchors.enumerated() {
            guard let n = GridParser.lessonNumber(a.text) else { continue }
            if n <= last && last > 0 { weekday += 1 }
            if weekday > 7 { break }
            last = n

            let gapUp = k > 0 ? (a.rect.midY - anchors[k - 1].rect.midY) / 2
                              : (k + 1 < anchors.count ? (anchors[k + 1].rect.midY - a.rect.midY) / 2 : 0.03)
            let gapDown = k + 1 < anchors.count ? (anchors[k + 1].rect.midY - a.rect.midY) / 2 : gapUp
            let top = a.rect.midY - gapUp, bottom = a.rect.midY + gapDown

            let cell = boxes
                .filter { $0.rect.midX >= left && $0.rect.midX <= right && $0.rect.midY >= top && $0.rect.midY < bottom }
                .sorted { ($0.rect.midY, $0.rect.midX) < ($1.rect.midY, $1.rect.midX) }
            let p = CellParser.parse(cell.map { $0.text }.joined(separator: "\n"))
            if !p.subject.isEmpty {
                result.append(Lesson(weekday: weekday, number: n, subject: p.subject, teacher: p.teacher, room: p.room))
            }
        }
        return result
    }
}

// MARK: - CSV

enum CSVReader {
    static func grid(_ text: String) -> [[String]] {
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let first = lines.first ?? ""
        let candidates: [Character] = [";", "\t", ","]
        let delim = candidates.max { a, b in first.filter { $0 == a }.count < first.filter { $0 == b }.count } ?? ";"
        return lines.map { line in
            var out: [String] = []
            var cur = ""
            var quoted = false
            for ch in line {
                if ch == "\"" { quoted.toggle() }
                else if ch == delim && !quoted { out.append(cur); cur = "" }
                else { cur.append(ch) }
            }
            out.append(cur)
            return out.map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }
}

// MARK: - ZIP (нужен для .xlsx и .docx; без сторонних библиотек)

struct ZipArchive {
    private let bytes: [UInt8]
    private var entries: [String: (method: Int, csize: Int, usize: Int, offset: Int)] = [:]
    var names: [String] { Array(entries.keys) }

    private func u16(_ i: Int) -> Int {
        guard i >= 0, i + 2 <= bytes.count else { return 0 }
        return Int(bytes[i]) | Int(bytes[i + 1]) << 8
    }
    private func u32(_ i: Int) -> Int {
        guard i >= 0, i + 4 <= bytes.count else { return 0 }
        return Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
    }

    init?(data: Data) {
        bytes = [UInt8](data)
        guard bytes.count > 22 else { return nil }
        var eocd = -1
        var i = bytes.count - 22
        while i >= max(0, bytes.count - 22 - 65535) {
            if u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32(p) == 0x02014b50 else { break }
            let method = u16(p + 10), csize = u32(p + 20), usize = u32(p + 24)
            let nl = u16(p + 28), el = u16(p + 30), cl = u16(p + 32), off = u32(p + 42)
            guard p + 46 + nl <= bytes.count else { break }
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nl)], as: UTF8.self)
            entries[name] = (method, csize, usize, off)
            p += 46 + nl + el + cl
        }
    }

    func data(for name: String) -> Data? {
        guard let e = entries[name], e.offset + 30 <= bytes.count, u32(e.offset) == 0x04034b50 else { return nil }
        let start = e.offset + 30 + u16(e.offset + 26) + u16(e.offset + 28)
        guard start + e.csize <= bytes.count else { return nil }
        let comp = Array(bytes[start..<(start + e.csize)])
        if e.method == 0 { return Data(comp) }
        guard e.method == 8, !comp.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: max(e.usize, 1))
        let n = comp.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d in
                compression_decode_buffer(d.baseAddress!, d.count, s.baseAddress!, s.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n > 0 ? Data(out[0..<n]) : nil
    }
}

// MARK: - XLSX

enum XLSXReader {
    static func grids(_ zip: ZipArchive) -> [[[String]]] {
        var shared: [String] = []
        if let d = zip.data(for: "xl/sharedStrings.xml") {
            let p = SharedStringsParser(); p.run(d); shared = p.strings
        }
        var result: [[[String]]] = []
        let sheets = zip.names.filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }.sorted()
        for name in sheets {
            guard let d = zip.data(for: name) else { continue }
            let p = SheetParser(shared: shared); p.run(d)
            result.append(p.grid())
        }
        return result
    }
}

final class SharedStringsParser: NSObject, XMLParserDelegate {
    var strings: [String] = []
    private var current = ""
    private var inT = false

    func run(_ d: Data) { let p = XMLParser(data: d); p.delegate = self; p.parse() }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if e == "si" { current = "" } else if e == "t" { inT = true }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inT { current += s } }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        if e == "t" { inT = false } else if e == "si" { strings.append(current) }
    }
}

final class SheetParser: NSObject, XMLParserDelegate {
    let shared: [String]
    private var cells: [Int: [Int: String]] = [:]
    private var ref = "", type = "", text = ""
    private var inV = false, inT = false

    init(shared: [String]) { self.shared = shared }
    func run(_ d: Data) { let p = XMLParser(data: d); p.delegate = self; p.parse() }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch e {
        case "c": ref = attributes["r"] ?? ""; type = attributes["t"] ?? ""; text = ""
        case "v": inV = true
        case "t": inT = true
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inV || inT { text += s } }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        switch e {
        case "v": inV = false
        case "t": inT = false
        case "c":
            var value = text
            if type == "s", let i = Int(text.trimmingCharacters(in: .whitespaces)), i < shared.count { value = shared[i] }
            let (r, c) = Self.position(ref)
            if r >= 0 && c >= 0 && !value.isEmpty { cells[r, default: [:]][c] = value }
        default: break
        }
    }

    static func position(_ ref: String) -> (Int, Int) {
        var col = 0, rowStr = ""
        for ch in ref.uppercased() {
            if let a = ch.asciiValue, a >= 65, a <= 90 { col = col * 26 + Int(a - 64) } else { rowStr.append(ch) }
        }
        return ((Int(rowStr) ?? 0) - 1, col - 1)
    }

    func grid() -> [[String]] {
        guard let maxR = cells.keys.max() else { return [] }
        let maxC = cells.values.flatMap { $0.keys }.max() ?? 0
        return (0...maxR).map { r in (0...maxC).map { c in cells[r]?[c] ?? "" } }
    }
}

// MARK: - DOCX (таблицы)

final class DocxParser: NSObject, XMLParserDelegate {
    var tables: [[[String]]] = []
    private var depth = 0
    private var rows: [[String]] = []
    private var row: [String] = []
    private var cell = ""
    private var span = 1
    private var inT = false

    func run(_ d: Data) { let p = XMLParser(data: d); p.delegate = self; p.parse() }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch e {
        case "w:tbl": depth += 1; if depth == 1 { rows = [] }
        case "w:tr" where depth == 1: row = []
        case "w:tc" where depth == 1: cell = ""; span = 1
        case "w:gridSpan" where depth == 1: span = Int(attributes["w:val"] ?? "1") ?? 1
        case "w:t": inT = true
        case "w:br": if depth >= 1 { cell += "\n" }
        case "w:tab": if depth >= 1 { cell += " " }
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inT && depth >= 1 { cell += s } }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        switch e {
        case "w:t": inT = false
        case "w:p": if depth >= 1 { cell += "\n" }
        case "w:tc" where depth == 1:
            row.append(cell.trimmingCharacters(in: .whitespacesAndNewlines))
            if span > 1 { row += Array(repeating: "", count: span - 1) }
        case "w:tr" where depth == 1: rows.append(row)
        case "w:tbl":
            if depth == 1 { tables.append(rows) }
            depth -= 1
        default: break
        }
    }
}

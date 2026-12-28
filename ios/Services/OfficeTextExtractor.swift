import Foundation

/// Reads text out of the XML parts of DOCX, PPTX and XLSX files, keeping paragraphs,
/// tabs and table rows apart. The AI features depend on that structure: without it
/// "Late fee | $75" turns into "Late fee$75".
enum OfficeTextExtractor {

    /// `word/document.xml` or `word/footnotes.xml`
    static func wordText(_ data: Data) -> String {
        FlowParser(textElement: "w:t", paragraph: "w:p", tab: "w:tab", breaks: ["w:br", "w:cr"],
                   row: "w:tr", cell: "w:tc").parse(data)
    }

    /// `ppt/slides/slideN.xml`
    static func slideText(_ data: Data) -> String {
        FlowParser(textElement: "a:t", paragraph: "a:p", tab: "a:tab", breaks: ["a:br"],
                   row: "a:tr", cell: "a:tc").parse(data)
    }

    /// Reads every sheet of an unzipped XLSX, one line per row with cells separated by " | ".
    static func workbookText(directory: URL, maxChars: Int) -> String {
        func read(_ path: String) -> Data? {
            try? Data(contentsOf: directory.appendingPathComponent(path))
        }
        guard let workbookData = read("xl/workbook.xml") else { return "" }
        let workbook = ElementCollector(["sheet", "workbookPr"]).parse(workbookData)
        let relationships = read("xl/_rels/workbook.xml.rels")
            .map { ElementCollector(["Relationship"]).parse($0) } ?? []
        var targets: [String: String] = [:]
        for item in relationships {
            if let id = item.attributes["Id"], let target = item.attributes["Target"] { targets[id] = target }
        }

        let uses1904 = workbook.contains {
            $0.name == "workbookPr" && ["1", "true"].contains($0.attributes["date1904"] ?? "")
        }
        let strings = read("xl/sharedStrings.xml").map { SharedStringsParser().parse($0) } ?? []
        let formats = read("xl/styles.xml").map { StylesParser().parse($0) } ?? []

        var output: [String] = []
        var length = 0
        for sheet in workbook where sheet.name == "sheet" {
            guard let id = sheet.attributes["r:id"], let target = targets[id] else { continue }
            let path = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/\(target)"
            guard let data = read(path) else { continue }
            let rows = SheetParser(strings: strings, formats: formats, uses1904: uses1904,
                                   maxChars: maxChars - length).parse(data)
            guard !rows.isEmpty else { continue }
            let text = "Sheet: \(sheet.attributes["name"] ?? "")\n" + rows.joined(separator: "\n")
            output.append(text)
            length += text.count
            if length >= maxChars { break }
        }
        return output.joined(separator: "\n\n")
    }

    /// slide2 before slide10
    static func naturallySorted(_ urls: [URL]) -> [URL] {
        urls.sorted {
            $0.lastPathComponent.compare($1.lastPathComponent, options: [.numeric, .caseInsensitive]) == .orderedAscending
        }
    }

    /// Trims every line and allows at most one blank line in a row.
    static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n?", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "[ \\t\\u00A0]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " ?\\n ?", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Word and PowerPoint

private final class FlowParser: NSObject, XMLParserDelegate {
    private let textElement, paragraph, tab, row, cell: String
    private let breaks: Set<String>
    private var output = ""
    private var isInText = false
    private var rowDepth = 0
    private var skipDepth = 0

    init(textElement: String, paragraph: String, tab: String, breaks: Set<String>, row: String, cell: String) {
        self.textElement = textElement
        self.paragraph = paragraph
        self.tab = tab
        self.breaks = breaks
        self.row = row
        self.cell = cell
    }

    func parse(_ data: Data) -> String {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return OfficeTextExtractor.tidy(output)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        // Text boxes appear twice: once for current Office, once as a fallback for old versions.
        if name == "mc:Fallback" || skipDepth > 0 {
            skipDepth += 1
            return
        }
        if name == textElement {
            isInText = true
        } else if name == tab {
            output += " "
        } else if breaks.contains(name) {
            output += rowDepth > 0 ? " " : "\n"
        } else if name == row {
            rowDepth += 1
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInText && skipDepth == 0 { output += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if skipDepth > 0 {
            skipDepth -= 1
            return
        }
        if name == textElement {
            isInText = false
        } else if name == paragraph {
            output += rowDepth > 0 ? " " : "\n"
        } else if name == cell {
            output += "| "
        } else if name == row {
            rowDepth -= 1
            while let last = output.last, last == " " || last == "|" { output.removeLast() }
            output += rowDepth > 0 ? " " : "\n"
        }
    }
}

// MARK: - Excel

private final class ElementCollector: NSObject, XMLParserDelegate {
    private let names: Set<String>
    private var found: [(name: String, attributes: [String: String])] = []

    init(_ names: Set<String>) { self.names = names }

    func parse(_ data: Data) -> [(name: String, attributes: [String: String])] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return found
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if names.contains(name) { found.append((name, attributes)) }
    }
}

private final class SharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var current = ""
    private var isInText = false
    private var isInPhonetic = false

    func parse(_ data: Data) -> [String] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return strings
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        switch name {
        case "si": current = ""
        case "rPh": isInPhonetic = true
        case "t": isInText = !isInPhonetic
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInText { current += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "si": strings.append(current)
        case "rPh": isInPhonetic = false
        case "t": isInText = false
        default: break
        }
    }
}

private enum NumberStyle { case plain, percent, date, dateTime, time }

/// Excel stores dates and percentages as bare numbers; the cell style says which is which.
private final class StylesParser: NSObject, XMLParserDelegate {
    private var custom: [Int: String] = [:]
    private var formatIds: [Int] = []
    private var isInCellFormats = false

    func parse(_ data: Data) -> [NumberStyle] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return formatIds.map(style)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        switch name {
        case "numFmt":
            if let id = attributes["numFmtId"].flatMap(Int.init) { custom[id] = attributes["formatCode"] }
        case "cellXfs": isInCellFormats = true
        case "xf" where isInCellFormats: formatIds.append(attributes["numFmtId"].flatMap(Int.init) ?? 0)
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "cellXfs" { isInCellFormats = false }
    }

    private func style(for id: Int) -> NumberStyle {
        if let code = custom[id] {
            // Quoted text, colours and escapes are not part of the pattern.
            let pattern = code
                .replacingOccurrences(of: "\"[^\"]*\"|\\[[^\\]]*\\]|\\\\.|_.", with: "", options: .regularExpression)
                .lowercased()
            if pattern.contains("%") { return .percent }
            let hasDate = pattern.contains("y") || pattern.contains("d")
            let hasTime = pattern.contains("h") || pattern.contains("s")
            if hasDate { return hasTime ? .dateTime : .date }
            return hasTime ? .time : .plain
        }
        switch id {
        case 9, 10: return .percent
        case 14...17: return .date
        case 18...21, 45...47: return .time
        case 22: return .dateTime
        default: return .plain
        }
    }
}

private final class SheetParser: NSObject, XMLParserDelegate {
    private let strings: [String]
    private let formats: [NumberStyle]
    private let uses1904: Bool
    private let maxChars: Int
    private var rows: [String] = []
    private var cells: [String] = []
    private var length = 0
    private var cellType = ""
    private var cellStyle = NumberStyle.plain
    private var value = ""
    private var isInValue = false

    init(strings: [String], formats: [NumberStyle], uses1904: Bool, maxChars: Int) {
        self.strings = strings
        self.formats = formats
        self.uses1904 = uses1904
        self.maxChars = maxChars
    }

    func parse(_ data: Data) -> [String] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return rows
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        switch name {
        case "row": cells = []
        case "c":
            cellType = attributes["t"] ?? "n"
            let index = attributes["s"].flatMap(Int.init) ?? 0
            cellStyle = formats.indices.contains(index) ? formats[index] : .plain
            value = ""
        case "v", "t": isInValue = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInValue { value += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v", "t": isInValue = false
        case "c":
            let text = OfficeTextExtractor.tidy(displayValue()).replacingOccurrences(of: "\n", with: " ")
            if !text.isEmpty { cells.append(text) }
        case "row":
            guard !cells.isEmpty else { return }
            let row = cells.joined(separator: " | ")
            rows.append(row)
            length += row.count + 1
            if length >= maxChars { parser.abortParsing() }
        default: break
        }
    }

    private func displayValue() -> String {
        switch cellType {
        case "s":
            guard let index = Int(value), strings.indices.contains(index) else { return "" }
            return strings[index]
        case "b": return value == "1" ? "TRUE" : "FALSE"
        case "n": break
        default: return value
        }
        guard let number = Double(value) else { return value }
        switch cellStyle {
        case .plain: return Self.format(number)
        case .percent: return Self.format(number * 100) + "%"
        case .date: return dateText(number, "yyyy-MM-dd")
        case .dateTime: return dateText(number, "yyyy-MM-dd HH:mm")
        case .time: return dateText(number, "HH:mm")
        }
    }

    /// Hides floating point noise such as 0.30000000000000004.
    private static func format(_ number: Double) -> String {
        if number == number.rounded(), abs(number) < 1e15 { return String(Int64(number)) }
        return String(format: "%.10g", number)
    }

    private func dateText(_ serial: Double, _ pattern: String) -> String {
        // Day 25569 is 1 January 1970; the 1904 calendar starts 1462 days later.
        let days = serial - 25569 + (uses1904 ? 1462 : 0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = pattern
        return formatter.string(from: Date(timeIntervalSince1970: (days * 86400).rounded()))
    }
}

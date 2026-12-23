import Foundation
#if os(macOS)
import PDFKit
#endif

/// Extracts biomarkers from lab report files using local text parsing (no API needed)
enum LocalLabParser {

    // MARK: - Public

    static func parse(fileURL: URL) throws -> [ExtractedBiomarker] {
        let accessing = fileURL.startAccessingSecurityScopedResource()
        defer { if accessing { fileURL.stopAccessingSecurityScopedResource() } }

        let text: String
        let isPDF = fileURL.pathExtension.lowercased() == "pdf"

        if isPDF {
            text = try extractTextFromPDF(fileURL)
        } else {
            text = try String(contentsOf: fileURL, encoding: .utf8)
        }

        guard !text.isEmpty else { return [] }

        let lab = detectLab(from: text)
        let testDate = detectDate(from: text, fileName: fileURL.lastPathComponent)

        return extractBiomarkers(from: text, lab: lab, testDate: testDate)
    }

    // MARK: - PDF Text Extraction

    private static func extractTextFromPDF(_ url: URL) throws -> String {
        #if os(macOS)
        guard let document = PDFDocument(url: url) else {
            throw LabParserError.cannotReadPDF
        }
        var text = ""
        for i in 0..<document.pageCount {
            if let page = document.page(at: i), let pageText = page.string {
                text += pageText + "\n"
            }
        }
        return text
        #else
        throw LabParserError.cannotReadPDF
        #endif
    }

    // MARK: - Lab Detection

    private static func detectLab(from text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("quest diagnostics") || lower.contains("myquest") { return "Quest" }
        if lower.contains("labcorp") { return "LabCorp" }
        if lower.contains("maximus") || lower.contains("maximustribe") { return "Maximus" }
        if lower.contains("crl king") || lower.contains("clinical reference") { return "CRL" }
        return "Lab"
    }

    // MARK: - Date Detection

    private static func detectDate(from text: String, fileName: String) -> String {
        // Try "Collected Date: MM/DD/YYYY"
        if let match = text.range(of: #"Collected Date:\s*(\d{2}/\d{2}/\d{4})"#, options: .regularExpression) {
            let dateStr = String(text[match]).replacingOccurrences(of: "Collected Date:", with: "").trimmingCharacters(in: .whitespaces)
            if let parsed = parseUSDate(dateStr) { return parsed }
        }

        // Try "Date Collected: MM/DD/YYYY"
        if let match = text.range(of: #"Date Collected:\s*(\d{2}/\d{2}/\d{4})"#, options: .regularExpression) {
            let dateStr = String(text[match]).replacingOccurrences(of: "Date Collected:", with: "").trimmingCharacters(in: .whitespaces)
            if let parsed = parseUSDate(dateStr) { return parsed }
        }

        // Try "Sample Collection: Mon DD, YYYY" or "Mar 05, 2026"
        if let match = text.range(of: #"Sample Collection:\s*(\w+ \d{2}, \d{4})"#, options: .regularExpression) {
            let dateStr = String(text[match]).replacingOccurrences(of: "Sample Collection:", with: "").trimmingCharacters(in: .whitespaces)
            let formatter = DateFormatter()
            formatter.dateFormat = "MMM dd, yyyy"
            if let d = formatter.date(from: dateStr) {
                let out = DateFormatter()
                out.dateFormat = "yyyy-MM-dd"
                return out.string(from: d)
            }
        }

        // Try filename patterns like "1-19-2026" or "2026-03-05"
        if let match = fileName.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) {
            return String(fileName[match])
        }
        if let match = fileName.range(of: #"(\d{1,2})-(\d{1,2})-(\d{4})"#, options: .regularExpression) {
            let parts = String(fileName[match]).split(separator: "-")
            if parts.count == 3, let m = Int(parts[0]), let d = Int(parts[1]), let y = Int(parts[2]) {
                return String(format: "%04d-%02d-%02d", y, m, d)
            }
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private static func parseUSDate(_ str: String) -> String? {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd/yyyy"
        guard let date = formatter.date(from: str) else { return nil }
        let out = DateFormatter()
        out.dateFormat = "yyyy-MM-dd"
        return out.string(from: date)
    }

    // MARK: - Biomarker Extraction

    private static func extractBiomarkers(from text: String, lab: String, testDate: String) -> [ExtractedBiomarker] {
        var results: [ExtractedBiomarker] = []
        let lines = text.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(tidied)
        let names = lines.map(Self.names(in:))
        let decimalComma = writesDecimalCommas(zip(lines, names).filter { line, names in
            // "See notes 1,2" says nothing about how results are written
            (!names.isEmpty || has(#"^[\s|"<>]*\d"#, line)) && !has(#"\p{L}\.?\s*(?:\([^()]*\)\s*)?\.\s*$"#, line)
        }.map { line, _ in line.replacingOccurrences(of: #"\([^()]*\)"#, with: " ", options: .regularExpression) })
        // "Test | Previous | Current": the first number is the old one
        let previousFirst = lines.contains { has(#"\b(?:previous|prior|last)\b[^\t|,;]*[\t|,;].*\b(?:current|result|value|today)\b"#, $0) && !has(#"\d"#, $0) }
        // A test's own line decides. When it holds a number Aura can't use, nothing further down may
        // stand in for it: that could be a comment, an older result or another sample.
        var settled: Set<String> = []

        for index in lines.indices {
            var previous: FoundName?
            for name in names[index].prefix(Self.namesPerLine) {
                defer { previous = name }
                guard !settled.contains(name.marker.standardName), startsCell(name, in: lines[index], after: previous) else { continue }
                switch extractValue(
                    of: name, on: index, lines: lines, names: names, decimalComma: decimalComma,
                    previousFirst: previousFirst, lab: lab, testDate: testDate
                ) {
                case .result(let extracted):
                    results.append(extracted)
                    settled.insert(name.marker.standardName)
                case .unreadable: settled.insert(name.marker.standardName)
                case .nothing: continue
                }
            }
        }

        return results
    }

    /// A line of a report names a few tests; one that names hundreds is not worth the time.
    private static let namesPerLine = 200
    /// How far after its name a test's result is looked for.
    private static let textPerTest = 600

    /// One dash and no spaces around a unit's slash, so the patterns below stay short.
    private static func tidied(_ line: String) -> String {
        line.replacingOccurrences(of: "[\u{2010}-\u{2015}\u{2212}]", with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=\p{L})\s*/\s*(?=\p{L})"#, with: "/", options: .regularExpression)
    }

    // MARK: Names

    private struct FoundName {
        let marker: MarkerPattern
        let range: NSRange
        var start: Int { range.location }
        var end: Int { NSMaxRange(range) }
    }

    private static let markersByName = Dictionary(
        knownMarkers().flatMap { marker in marker.names.map { (nameKey($0), marker) } }, uniquingKeysWith: { first, _ in first }
    )

    private static func nameKey(_ name: String) -> String {
        name.lowercased().filter { !",-".contains($0) && !$0.isWhitespace }
    }

    /// Longest first, so "Hemoglobin A1c" is never read as "Hemoglobin".
    private static let namePattern: NSRegularExpression = {
        let names = knownMarkers().flatMap(\.names).sorted { $0.count > $1.count }.map { name in
            name.components(separatedBy: ", ")
                .map { $0.split(whereSeparator: { " -".contains($0) }).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[\s-]+"#) }
                .joined(separator: #"\s*,?\s*"#)
        }
        return pattern(#"(?<![\p{L}\d])(?:"# + names.joined(separator: "|") + #")(?![\p{L}\d])"#)
    }()

    private static func names(in line: String) -> [FoundName] {
        let nsLine = line as NSString
        return namePattern.matches(in: line, range: NSRange(location: 0, length: nsLine.length)).compactMap { match in
            markersByName[nameKey(nsLine.substring(with: match.range))]
                .map { FoundName(marker: $0, range: match.range) }
        }
    }

    /// The text with some of it blank, so every position stays the same.
    private static func hiding(_ ranges: [NSRange], in text: String) -> String {
        let hidden = NSMutableString(string: text)
        for range in ranges { hidden.replaceCharacters(in: range, with: String(repeating: " ", count: range.length)) }
        return hidden as String
    }

    /// True at the start of the line or of a tab or pipe column.
    private static func startsCell(_ name: FoundName, in line: String, after previous: FoundName?) -> Bool {
        let between = (line as NSString).substring(with: NSRange(location: previous?.end ?? 0, length: name.start - (previous?.end ?? 0)))
        guard has(previous == nil ? #"(?:^|[\t|])[\s"'*]*$"# : #"[\t|][\s"'*]*$"#, between) else { return false }
        // Names side by side are a header or a list, with the results somewhere else
        return !has(otherTest, between) && (previous == nil || has(#"\d"#, between))
    }

    /// Words that make it a different test, even inside parentheses.
    private static let otherTest = #"\b(?:urine|urinary|u(?!/)|ur|ua|urn|csf|fluid|fld|bf|24\s?h\w*|pleural|synovial|peritoneal|ascit\w*|hemolysate|ion|oxidi[sz]ed|mean\s+value|saliva\w*|stool|free|ioni[sz]ed|unbound|ratio|index|antibod\w*|\w*dihydroxy\w*|calcitriol|a1c|1,\s?25)\b"#

    // MARK: Values

    private enum Reading {
        case result(ExtractedBiomarker)
        /// A result is printed, but not one Aura can read with confidence.
        case unreadable
        case nothing
    }

    private static func extractValue(
        of name: FoundName, on index: Int, lines: [String], names: [[FoundName]], decimalComma: Bool?,
        previousFirst: Bool, lab: String, testDate: String
    ) -> Reading {
        let marker = name.marker
        // The text that belongs to this test: the rest of its line and up to 3 more, until another test begins
        var parts: [String] = []
        for offset in 0...min(3, lines.count - index - 1) {
            let start = offset == 0 ? name.end : 0
            let line = lines[index + offset] as NSString
            let limit = min(line.length, start + textPerTest)
            let next = names[index + offset].first {
                $0.start >= start && $0.start < limit && $0.marker.standardName != marker.standardName
                    && !(offset == 0 && isQualifier($0, of: marker, in: line.substring(with: NSRange(location: start, length: $0.start - start))))
            }
            parts.append(line.substring(with: NSRange(location: start, length: (next?.start ?? limit) - start)))
            if next != nil { break }
        }
        let isCSV = has(#"^"?,\S"#, parts[0])
        if isCSV { parts[0] = separatingFields(parts[0]) }

        // The result comes first after the name; only a unit, a range or words about the test may stand between
        var found: (part: Int, token: Int)?
        var tokens = parts.map { tokenize($0, decimalComma: decimalComma) }
        let isFirstOnLine = names[index].first?.start == name.start && !has(#"[^\s"'*|]"#, (lines[index] as NSString).substring(to: name.start))
        var previous: Token?
        var unknownWords = 0

        func textBefore(_ token: Token, in part: Int) -> String {
            let before = parts[..<part].joined(separator: " ") + " " + (parts[part] as NSString).substring(to: token.start)
            let ownNames = Self.names(in: before).filter { $0.marker.standardName == marker.standardName }.map(\.range)
            return hiding(ownNames, in: before)
        }
        func refusing(_ token: Token, in part: Int) -> Reading {
            guard part == 0, !has(otherTest, textBefore(token, in: part)) else { return .nothing }
            // "Hemoglobin F 0.5 %" is another test, so this one may still follow
            let unit = printedUnit(in: parts[part], after: token.end, above: [], nextLine: nil)
            let isAnotherTest = unknownWords > 0 && (unit.map { !BiomarkerReference.isSameUnit($0, marker.unit) }
                ?? number(token.text, decimalComma: decimalComma).map { !isPlausible($0.value, for: marker) } ?? false)
            return isAnotherTest ? .nothing : .unreadable
        }

        /// Nothing readable here. Unless the text is clearly about something else, a number in it may be this test's result.
        func nothing() -> Reading {
            let line = lines[index] as NSString
            let limit = min(line.length, name.end + textPerTest)
            let nextCell = names[index].first { $0.start > name.end && $0.start < limit && startsCell($0, in: lines[index], after: name) }
            let rest = line.substring(with: NSRange(location: name.end, length: (nextCell?.start ?? limit) - name.end))
            let ownLine = tokenize(rest, decimalComma: decimalComma)
            if has(otherTest, rest) || ownLine.contains(where: { $0.isIn(otherWords) }) { return .nothing }
            func hasNumber(_ tokens: [Token]) -> Bool { tokens.contains { ($0.kind == .number && !$0.isLabCode) || $0.kind == .limit } }
            // Up to where the same test is named again
            let below = tokens.indices.dropFirst().prefix { part in !names[index + part].contains { $0.marker.standardName == marker.standardName } }
            return hasNumber(ownLine) || (isFirstOnLine && below.contains { hasNumber(tokens[$0]) }) ? .unreadable : .nothing
        }

        search: for part in parts.indices.prefix(isFirstOnLine ? 3 : 1) {
            if part > 0, unknownWords > 0 { return nothing() }
            for (position, token) in tokens[part].enumerated() {
                defer { previous = token }
                switch token.kind {
                case .number:
                    if token.isLabCode { continue }
                    // "Reference range 70 99 95" begins with the range
                    if previous?.isIn(["ref", "reference", "range", "interval", "limits"]) == true { return refusing(token, in: part) }
                    if token.isInParentheses, has(#"\(\s*$"#, (parts[part] as NSString).substring(to: token.start)) {
                        let after = (parts[part] as NSString).substring(from: token.end)
                        // "Glucose (95)" may be the result or a footnote
                        if has(#"^\s*\)"#, after) { return refusing(token, in: part) }
                        // "Glucose (95 mg/dL)" is the result
                        if words(in: after).first(where: { !$0.isEmpty }).map(isUnit) != true { continue }
                    } else if token.isInParentheses { continue }
                    found = (part, position)
                    break search
                case .range: continue
                case .limit:
                    guard token.isInParentheses else { return refusing(token, in: part) }
                case .word:
                    if token.isInParentheses || isAboutTheTest(token) { continue }
                    if token.isIn(otherWords) || has(otherTest, token.text) { return .nothing }
                    if part > 0 { return nothing() }
                    unknownWords += 1
                }
            }
        }
        guard let found else { return nothing() }
        let token = tokens[found.part][found.token]
        let line = parts[found.part] as NSString
        let afterToken = line.substring(from: token.end)
        // Another sample, a dose, or a sentence that explains the test
        if has(otherTest, textBefore(token, in: found.part)) || has(#"\b(?:urine|urinary|csf|saliva)\b"#, afterToken)
            || has(#"^\s?(?:mg|mcg|ug|\u00B5g|iu|tablets?|tabs?|capsules?|caps?)\b(?!\s?(?:/|per\b))"#, afterToken)
            || isInSentence(found.token, of: tokens[found.part]) { return .nothing }
        guard isResult(token, in: line),
              !isInColumns(found.part, below: name, on: index, lines: lines, names: names, tokens: tokens) else { return nothing() }
        // "1 050", "245 000" and "1'050" are one number
        if has(#"^(?: 0\d\d|['\u2019]\d{3})(?![\d.,])"#, afterToken) { return refusing(token, in: found.part) }
        let numbers = tokens[found.part].dropFirst(found.token).filter { $0.kind == .number && !$0.isLabCode && !$0.isInParentheses }
        if previousFirst, numbers.count > 1 { return refusing(token, in: found.part) }

        // An unknown test later on the line has its own unit and range
        let rest = tokens[found.part].dropFirst(found.token + 1)
        if let unknown = rest.first(where: { $0.kind == .word && !isAboutTheTest($0) }),
           rest.contains(where: { $0.kind == .number && $0.start > unknown.start }) {
            // "PSA 1.2 % Free PSA 25": the percent sign begins the next name
            let previous = rest.last { $0.end <= unknown.start }
            let isPercentTest = previous?.text == "%" && marker.unit != "%"
            parts[found.part] = line.substring(to: isPercentTest ? previous?.start ?? unknown.start : unknown.start)
            parts.removeSubrange((found.part + 1)...)
            tokens = parts.map { tokenize($0, decimalComma: decimalComma) }
        }

        // Aura's own range only fits a result in the same unit
        let own = parts[found.part]
        let nextLine = parts.dropFirst(found.part + 1).first
        let unit = printedUnit(in: own, after: token.end, above: parts[..<found.part], nextLine: nextLine)
        let sameUnit = unit.map { BiomarkerReference.isSameUnit($0, marker.unit) } ?? true

        guard let value = readValue(token, marker: marker, unit: sameUnit ? nil : unit, decimalComma: decimalComma) else { return refusing(token, in: found.part) }
        // A word Aura doesn't know may name another test, unless everything else on the row fits this one
        if unknownWords > 0 {
            let fits = tokens[found.part].dropFirst(found.token + 1).allSatisfy {
                $0.kind == .number ? $0.isLabCode : $0.kind != .word || $0.isInParentheses || isAboutTheTest($0)
            }
            guard unknownWords <= 3, fits, unit != nil, sameUnit, isPlausible(value, for: marker) else { return refusing(token, in: found.part) }
        }
        if value == value.rounded(), !token.text.contains(where: { $0 == "." || $0 == "," }) {
            // A bare 2026 is more likely a year
            let after = (own as NSString).substring(from: token.end)
            let following = after.trimmingCharacters(in: .whitespaces).isEmpty ? nextLine ?? "" : after
            // "Creatinine 2 0.91" begins with a footnote
            if token.text.count == 1, numbers.dropFirst().first?.text.contains(where: { $0 == "." || $0 == "," }) == true { return refusing(token, in: found.part) }
            // The limits come before the result: "Glucose,70,99,95"
            let inOrder = numbers.prefix(3).compactMap { number($0.text, decimalComma: decimalComma)?.value }
            if isCSV, inOrder.count == 3, inOrder[1] > inOrder[2], inOrder[2] >= value { return refusing(token, in: found.part) }
            if tokens.joined().contains(where: { $0.kind == .range && $0.min == value && $0.max != nil && tokens.joined().contains { [max = $0.max] in $0.kind == .number && number($0.text, decimalComma: decimalComma)?.value == max } }) { return refusing(token, in: found.part) }
            if (1900...2100).contains(value), words(in: following).first(where: { !$0.isEmpty }).map(isUnit) != true { return refusing(token, in: found.part) }
            // "1 250" can be 1250, or a footnote and 250
            let next = tokens[found.part].dropFirst(found.token + 1).first
            if let next, next.kind == .number, !next.isLabCode, let other = Double(next.text) {
                if sameUnit ? !isPlausible(value, for: marker) && isPlausible(other, for: marker)
                    : token.text.count < 4 && next.text.count == 3 { return refusing(token, in: found.part) }
                // "TSH,2,1,mIU/L" can be 2.1
                let isLast = tokens[found.part].dropFirst(found.token + 2).first?.kind != .number
                if isCSV, isLast, next.start == token.end + 1, !next.text.contains(".") { return refusing(token, in: found.part) }
            }
        }

        let refRange = extractRefRange(from: tokens, value: found, unit: unit ?? marker.unit)
        return .result(ExtractedBiomarker(
            marker: marker.standardName,
            value: value,
            unit: sameUnit ? marker.unit : (unit ?? marker.unit),
            refMin: refRange != nil ? refRange?.min : (sameUnit ? marker.defaultRefMin : nil),
            refMax: refRange != nil ? refRange?.max : (sameUnit ? marker.defaultRefMax : nil),
            lab: lab,
            testDate: testDate
        ))
    }

    /// Another test's name that belongs to this one: "eGFR (Creatinine) 95", "eGFR Cystatin C 95", "Creatinine with eGFR 0.9".
    private static func isQualifier(_ name: FoundName, of marker: MarkerPattern, in before: String) -> Bool {
        if marker.standardName == "eGFR", ["Creatinine", "Cystatin C"].contains(name.marker.standardName), has(#"^[\s,-]*(?:by\s+)?$"#, before) { return true }
        if marker.standardName == "Creatinine", name.marker.standardName == "eGFR", has(#"^[\s,]*(?:with|w/|and|\+)\s*$"#, before) { return true }
        return has(#"^[^\d(]*(?:\([^()]*\)[^\d(]*)*\([^()\d]*$"#, before)
    }

    /// A comma-separated line with its fields apart, so "95,65" is never one number. Quoted commas stay.
    private static func separatingFields(_ line: String) -> String {
        var isQuoted = line.hasPrefix("\"")
        return String(line.map { character in
            if character == "\"" { isQuoted.toggle() }
            return character == "," && !isQuoted ? ";" : character
        })
    }

    /// True when a report was read column by column, so names stand above names and
    /// numbers above numbers, and nothing shows which belong together.
    private static func isInColumns(
        _ part: Int, below name: FoundName, on index: Int, lines: [String], names: [[FoundName]], tokens: [[Token]]
    ) -> Bool {
        guard part > 0, index > 0 else { return false }
        let above = tokenize(lines[index - 1], decimalComma: nil)
        let isOnlyWords = above.allSatisfy { $0.kind == .word }
        guard above.allSatisfy({ $0.kind != .word || isAboutTheTest($0) }), !isOnlyWords else {
            let isAnotherName = names[index - 1].count == 1 && names[index - 1][0].marker.standardName != name.marker.standardName
            if isAnotherName, isOnlyWords, above.allSatisfy(isAboutTheTest) { return true }
            return tokens.dropFirst(part + 1).first?.first { !$0.isLabCode }?.kind == .number
        }
        return false // the line above ends another result
    }

    /// False when what touches the number shows that it counts something else.
    private static func isResult(_ token: Token, in line: NSString) -> Bool {
        let after = line.substring(from: token.end)
        if has(#"[-+#]$"#, line.substring(to: token.start)) { return false }
        // "25-OH", "3+", "120/80", "2 hour", "1,25 (OH)2"
        if has(#"^(?:[-+]|\^\d|\*\d|\s?/\s?\d|\s?\(\s?oh|,\s?25\b)"#, after)
            || has(#"^\s?(?:hrs?|hours?|mins?|minutes?|days?|weeks?|months?|years?|am|pm|g|grams?|oh|di-?oh|\w*hydroxy\w*)\b(?!\s?[/%])"#, after)
            || after.range(of: #"^\s?h\b"#, options: .regularExpression) != nil { return false }
        // An amount per day or per gram, or a count under the microscope: a urine test
        if has(#"^\s?(?:\p{L}{2,}/(?:\d|g\b|kg\b|d\b|day|hr?\b)|/?[hl]pf\b)"#, after) { return false }
        // Only a flag or the unit can be stuck to it
        guard after.first?.isLetter == true else { return true }
        return after.range(of: #"^(?:HH?|LL?|N|A)(?![\p{L}\d])"#, options: .regularExpression) != nil || words(in: after).first.map(isUnit) == true
    }

    /// "Glucose levels of 126 mg/dL or higher" explains a test instead of reporting it.
    private static func isInSentence(_ position: Int, of tokens: [Token]) -> Bool {
        if position > 0, tokens[position - 1].isIn(["of"]) { return true }
        let after = tokens.dropFirst(position + 1).drop { $0.kind == .word && isUnit($0.text) }
        return after.first?.isIn(["or", "and"]) == true
            && after.dropFirst().first?.isIn(["higher", "above", "greater", "more", "over", "lower", "below", "less", "under"]) == true
    }

    /// The number, when it can be read in only one way.
    /// - Parameter unit: the printed unit, when it isn't Aura's own.
    private static func readValue(_ token: Token, marker: MarkerPattern, unit: String?, decimalComma: Bool?) -> Double? {
        guard let number = number(token.text, decimalComma: decimalComma) else { return nil }
        guard let decimal = number.ifDecimal else {
            // "1,250" in a report with decimal commas, where only 1250 is a likely result
            if unit == nil, has(#"^[1-9]\d{0,2}[.,]\d{3}$"#, token.text), !isPlausible(number.value, for: marker),
               isPlausible(number.value * 1_000, for: marker) { return nil }
            // Too large for anything Aura measures, unless it is in a smaller unit
            if number.value > 100_000, unit == nil { return nil }
            return unit.map(isCount) == true && number.value != number.value.rounded() ? nil : number.value
        }
        if let unit {
            return number.isGuess && !isCount(unit) ? nil : number.value
        }
        guard number.value <= 100 * (marker.defaultRefMax ?? 1_000) else { return nil }
        return (number.isGuess || !isPlausible(number.value, for: marker)) && isPlausible(decimal, for: marker) ? nil : number.value
    }

    /// Cells per microlitre, always a whole number.
    private static func isCount(_ unit: String) -> Bool {
        has("^(?:cells)?/", BiomarkerReference.normalizedUnit(unit))
    }

    /// Within ten times Aura's range either way.
    private static func isPlausible(_ value: Double, for marker: MarkerPattern) -> Bool {
        let high = marker.defaultRefMax ?? .infinity
        let low = max(marker.defaultRefMin ?? 0, high / 10)
        return value >= low / 10 && value <= high * 10
    }

    // MARK: Numbers

    /// True when the report writes 5,4 for 5.4, false when it writes 5.4, nil when neither shows.
    private static func writesDecimalCommas(_ lines: [String]) -> Bool? {
        func isUsed(_ mark: String) -> Bool {
            let decimal = pattern(#"(?<![\p{L}\d.,/])(?!1,25(?!\d))(?:\d+\#(mark)\d{1,2}|0\#(mark)\d+)(?![\d/]|[.,]\d)"#)
            return lines.contains { decimal.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }
        }
        let comma = isUsed(",")
        return comma == isUsed(#"\."#) ? nil : comma
    }

    /// - Returns: the number, and for one like "1,250" also what it would be if the mark were a decimal one.
    private static func number(_ text: String, decimalComma: Bool?) -> (value: Double, ifDecimal: Double?, isGuess: Bool)? {
        let groups = text.split(whereSeparator: { $0 == "," || $0 == "." }).map(String.init)
        let marks = text.filter { $0 == "," || $0 == "." }
        guard let mark = marks.last, groups.count > 1 else { return Double(text).map { ($0, nil, false) } }
        let isGrouped = groups[0].count <= 3 && !groups[0].hasPrefix("0") && groups[1..<(groups.count - 1)].allSatisfy { $0.count == 3 }
        let whole = Double(groups.joined())
        let decimal = Double(groups.dropLast().joined() + "." + groups[groups.count - 1])

        if marks.count == 1 {
            guard isGrouped, groups[1].count == 3, mark == "," ? decimalComma != true : decimalComma == true else {
                return decimal.map { ($0, nil, false) }
            }
            return whole.map { ($0, decimal, mark == "," && decimalComma == nil) }
        }
        guard isGrouped, Set(marks.dropLast()).count == 1 else { return nil }
        if marks.first != mark { return decimal.map { ($0, $0, false) } } // 1,250.5
        return groups.last?.count == 3 ? whole.map { ($0, $0, false) } : nil // 1,250,000
    }

    // MARK: Tokens

    private struct Token {
        enum Kind { case number, range, limit, word }
        let kind: Kind
        let text: String
        let start: Int
        let end: Int
        var isInParentheses = false
        var min: Double?
        var max: Double?

        /// "01" beside a result names the laboratory that ran the test.
        var isLabCode: Bool { kind == .number && text.count == 2 && text.hasPrefix("0") && text.allSatisfy(\.isNumber) }

        func isIn(_ words: Set<String>) -> Bool {
            words.contains(text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/.*'#&+")))
        }
    }

    /// Words a report prints around any result.
    private static let reportWords: Set = [
        "h", "l", "n", "hh", "ll", "high", "low", "normal", "abnormal", "optimal", "desirable", "expected", "standard", "ref", "reference",
        "range", "interval", "limits", "value", "result", "results", "unit", "units", "flag", "status", "final", "your", "or", "is", "was",
    ]

    /// Words that can follow a test's name without making it another test.
    private static let testWords: Set = [
        "total", "direct", "calc", "calculated", "calculation", "measured", "serum", "plasma", "ser", "plas", "blood", "bld", "whole", "fasting", "nonfasting", "non-fasting", "random", "poc", "poct",
        "level", "lvl", "count", "quant", "quantitative", "auto", "automated", "immunoassay", "ia", "lc/ms", "lc/ms/ms", "ms", "enzymatic", "method", "assay", "mass/volume", "moles/volume", "by", "in", "of",
        "cholesterol", "chol", "protein", "cardiac", "sensitivity", "sensitive", "ultrasensitive", "generation", "gen", "third", "with", "w", "w/reflex", "reflex", "to", "ft4", "eag",
        "sgot", "sgpt", "ngsp", "hgb", "cv", "if", "non", "africn", "nonafricn", "african", "non-african", "american", "am", "male", "males", "female", "females", "adult",
        "afr", "non-afr", "black", "non-black", "estimated", "est", "friedewald", "screen", "screening", "diagnostic", "monitoring", "k", "na",
    ]

    /// Words that make the number something else than this test's result.
    private static let otherWords: Set = [
        "like", "tolerance", "challenge", "average", "clearance", "resistance", "receptor", "corrected", "adjusted", "complexed", "bioavailable",
        "glycated", "nucleated", "fetal", "alpha", "beta", "gamma", "alpha-1", "alpha-2", "particle", "particles", "small", "cell", "sd", "d2", "d3",
        "goal", "target", "threshold", "cutoff", "cut-off", "criterion", "criteria", "previous", "prior", "above", "below", "over", "under", "between", "than", "least",
    ]

    private static func isAboutTheTest(_ word: Token) -> Bool {
        isUnit(word.text) || word.isIn(reportWords) || word.isIn(testWords)
    }

    /// Dates, times, units and names whose digits are never a result, and a specimen's letter as in "Glucose, P".
    private static let otherDigits = pattern([
        #"(?<![\d.])\d{1,4}([/.-])\d{1,2}\1\d{1,4}(?![\d.])"#,
        #"\b\d{1,2}:\d{2}(?::\d{2})?(?:\s?[ap]m\b)?"#,
        #"(?:[x\u00D7*]\s?|(?<![\d.]))10\s?(?:(?:\^|\*{1,2}|e|x)?\s?(?:(?:3|6|9|12)|\((?:3|6|9|12)\))|[\u00B3\u2076\u2079]|\u00B9\u00B2)(?:\s?cells)?\s?/\s?(?:(?:u|\u00B5|\u03BC|mc)?l\b|mm\^?[3\u00B3]|cu\.?\s?mm)"#,
        #"ml/min(?:\s?(?:/|per)\s?\W?1[.,]73(?:\W?\s?(?:m\W?[2\u00B2]|sq\w*\.?\s?m\w*))?)?"#,
        #"/\s?100\s?ml\b"#,
        #"(?<![\d,.])25\s?-?\s?(?:(?:\(OH\)|OH)(?:\s?D\b|(?!\w))|hydroxy\b)"#,
        #"ckd-?epi[\s,]*(?:creat\w*\s*)?(?:20\d\d|\(20\d\d\))?"#,
        #"\b3rd\b"#,
        #"(?<![\d.,])\d{3,5}-\d(?![\d.,])"#, // a LOINC code
        #"\b\d{1,2}[\s-](?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?[\s,-]+(?:19|20)?\d\d\b"#,
        #"\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s\d{1,2},?\s(?:19|20)\d\d\b"#,
        #"\[\d{1,2}\]|^\^\d\b"#, // a footnote
        #"^-100(?=\s+\d)"#, // Apolipoprotein B-100
        #",\s?(?:[pb]|s(?![^%]*%))\b(?!/)"#, // but "Hemoglobin, S 35 %" is another test
    ].joined(separator: "|"))

    private static let tokenPattern: NSRegularExpression = {
        let number = #"\d+(?:[.,]\d+)*"#
        return pattern(
            #"(?<limit>[<>\u2264\u2265]\s*(?:or\s*)?=?\s*(?<bound>\#(number)))"#
                + #"|(?<range>(?<min>\#(number))(?:\s*-\s*|\s+to\s+)(?<max>\#(number))(?![\d.,]*\d)(?!\s*-\s*\d))"#
                + #"|(?<number>\#(number)|(?<![.\d])\.\d+)|(?<word>/?[\p{L}%][^\s|;:,()\[\]"<>\u2264\u2265=]*)"#
        )
    }()

    private static func tokenize(_ text: String, decimalComma: Bool?) -> [Token] {
        let digits = otherDigits.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
        let line = hiding(digits + names(in: text).map(\.range), in: text)
        let nsLine = line as NSString
        var tokens: [Token] = []
        var position = 0
        var depth = 0
        while let match = tokenPattern.firstMatch(in: line, range: NSRange(location: position, length: nsLine.length - position)) {
            func text(of group: String) -> String? {
                let range = match.range(withName: group)
                return range.location == NSNotFound ? nil : nsLine.substring(with: range)
            }
            for character in nsLine.substring(with: NSRange(location: position, length: match.range.location - position)) {
                if character == "(" { depth += 1 } else if character == ")" { depth = max(0, depth - 1) }
            }
            let start = match.range.location
            var token = Token(kind: .word, text: nsLine.substring(with: match.range), start: start, end: NSMaxRange(match.range))
            if let low = text(of: "min"), let high = text(of: "max") {
                let bounds = (number(low, decimalComma: decimalComma)?.value, number(high, decimalComma: decimalComma)?.value)
                if let min = bounds.0, let max = bounds.1, min < max {
                    token = Token(kind: .range, text: token.text, start: start, end: token.end, min: min, max: max)
                } else {
                    token = Token(kind: .number, text: low, start: start, end: start + (low as NSString).length)
                }
            } else if let bound = text(of: "bound") {
                let limit = number(bound, decimalComma: decimalComma)?.value
                let isLower = token.text.hasPrefix(">") || token.text.hasPrefix("\u{2265}")
                // A minimum of 0 stands for no lower limit
                token = Token(kind: .limit, text: token.text, start: start, end: token.end, min: isLower ? limit : 0, max: isLower ? nil : limit)
            } else if text(of: "number") != nil {
                token = Token(kind: .number, text: token.text, start: start, end: token.end)
            }
            token.isInParentheses = depth > 0
            tokens.append(token)
            position = token.end
        }
        return tokens
    }

    /// The unit the report prints with a value: after it, elsewhere on its line, on
    /// the lines from the marker's name down to it, or first on the next line.
    private static func printedUnit(in line: String, after end: Int, above: ArraySlice<String>, nextLine: String?) -> String? {
        func unit(in text: String) -> String? { words(in: text).first(where: isUnit) }
        // Any other word before the unit means the line is about something else
        func isOtherWord(_ word: String) -> Bool {
            word.contains(where: \.isLetter) && !reportWords.contains(word.lowercased().trimmingCharacters(in: .punctuationCharacters)) && !isUnit(word)
        }
        let nextLineUnit = nextLine.flatMap { text -> String? in
            let words = Self.words(in: text)
            guard let index = words.firstIndex(where: { isUnit($0) || isOtherWord($0) }), isUnit(words[index]) else { return nil }
            // "% Saturation" is a test's name
            if words[index] == "%", words[index...].contains(where: isOtherWord) { return nil }
            return words[index]
        }
        return unit(in: (line as NSString).substring(from: end)) ?? unit(in: line)
            ?? above.reversed().lazy.compactMap { unit(in: $0) }.first ?? nextLineUnit
    }

    /// Any amount per volume, known to Aura or not, or one of the few units without a slash.
    private static func isUnit(_ text: String) -> Bool {
        let pattern = #"^(%|pg|fl|fmol|([^/]*[a-z][^/]*)?/(l|dl|ml|ul|mol|min|s)(/.*)?)$"#
        return BiomarkerReference.normalizedUnit(text).range(of: pattern, options: .regularExpression) != nil
    }

    private static func words(in text: String) -> [String] {
        text.replacingOccurrences(of: #"10\((\d+)\)"#, with: "10^$1", options: .regularExpression)
            .replacingOccurrences(of: #"(10(?:[^\d\s]\S*|[369]|12))\s+/"#, with: "$1/", options: .regularExpression)
            .components(separatedBy: CharacterSet(charactersIn: " \t,;:|()[]"))
            // A range or limit can be stuck to the unit: "65-99mg/dL"
            .map { $0.replacingOccurrences(of: #"^([<>≤≥=]*\d[\d.]*[-–]\d+(\.\d+)?|[<>≤≥=]+\d+(\.\d+)?)"#, with: "", options: .regularExpression) }
    }

    /// The range or limit printed with a result: before it, after it, or on the next lines
    /// as long as nothing but words about a range comes first.
    private static func extractRefRange(
        from tokens: [[Token]], value: (part: Int, token: Int), unit: String
    ) -> (min: Double?, max: Double?)? {
        parts: for (part, partTokens) in tokens.enumerated() {
            for (position, token) in partTokens.enumerated() {
                switch token.kind {
                case .range:
                    return (token.min, token.max)
                case .limit where token.min != 0 || token.max != nil:
                    // "High: >200" is another group of people, not this test's limit
                    let label = position > 0 ? partTokens[position - 1] : nil
                    if label?.isIn(token.max == nil ? ["h", "high"] : ["l", "low"]) == true { continue }
                    return (token.min, token.max)
                case .number where part > value.part && !token.isLabCode:
                    return nil
                case .word where part > value.part:
                    guard isUnit(token.text) || token.isIn(reportWords) else { return nil }
                case .word where part == value.part && position > value.token:
                    let isKnown = isUnit(token.text)
                        ? BiomarkerReference.isSameUnit(token.text, unit) : token.isIn(reportWords) || token.isIn(testWords)
                    if !isKnown { continue parts }
                default:
                    continue
                }
            }
        }
        return nil
    }

    private static func pattern(_ text: String) -> NSRegularExpression {
        // Every pattern is written in this file, so a mistake shows at the first use
        try! NSRegularExpression(pattern: text, options: .caseInsensitive)
    }

    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - Known Markers

    struct MarkerPattern {
        let standardName: String
        let names: [String]
        let unit: String
        let defaultRefMin: Double?
        let defaultRefMax: Double?
    }

    private static func knownMarkers() -> [MarkerPattern] {
        [
            // Lipids
            MarkerPattern(standardName: "Total Cholesterol", names: ["Cholesterol, Total", "Cholesterol Total", "Total Cholesterol"], unit: "mg/dL", defaultRefMin: 0, defaultRefMax: 200),
            MarkerPattern(standardName: "LDL Cholesterol", names: ["LDL Cholesterol", "LDL Chol", "LDL-C", "LDL Cholesterin"], unit: "mg/dL", defaultRefMin: 0, defaultRefMax: 100),
            MarkerPattern(standardName: "HDL Cholesterol", names: ["HDL Cholesterol", "HDL-C", "HDL Cholesterin"], unit: "mg/dL", defaultRefMin: 40, defaultRefMax: 100),
            MarkerPattern(standardName: "Triglycerides", names: ["Triglycerides"], unit: "mg/dL", defaultRefMin: 0, defaultRefMax: 150),
            MarkerPattern(standardName: "Non-HDL Cholesterol", names: ["Non HDL Cholesterol", "Non-HDL Cholesterol", "Non-HDL", "Non-HDL Cholesterin"], unit: "mg/dL", defaultRefMin: 0, defaultRefMax: 130),
            MarkerPattern(standardName: "Apolipoprotein B", names: ["Apolipoprotein B", "APOLIPOPROTEIN B", "ApoB"], unit: "mg/dL", defaultRefMin: 0, defaultRefMax: 90),

            // Inflammation
            MarkerPattern(standardName: "hs-CRP", names: ["hs-CRP", "CRP", "C-Reactive"], unit: "mg/L", defaultRefMin: 0, defaultRefMax: 1.0),

            // Metabolic
            MarkerPattern(standardName: "HbA1c", names: ["Hemoglobin A1c", "HbA1c", "A1C"], unit: "%", defaultRefMin: 0, defaultRefMax: 5.7),
            MarkerPattern(standardName: "Glucose", names: ["Glucose", "Glucose (Blood Sugar)"], unit: "mg/dL", defaultRefMin: 65, defaultRefMax: 99),
            MarkerPattern(standardName: "Insulin", names: ["INSULIN", "Insulin", "Insulina", "Insuline"], unit: "uIU/mL", defaultRefMin: 0, defaultRefMax: 18.4),

            // Kidney
            MarkerPattern(standardName: "Creatinine", names: ["Creatinine"], unit: "mg/dL", defaultRefMin: 0.60, defaultRefMax: 1.27),
            MarkerPattern(standardName: "eGFR", names: ["eGFR", "EGFR", "eGFRcr"], unit: "mL/min/1.73m2", defaultRefMin: 60, defaultRefMax: 120),
            MarkerPattern(standardName: "BUN", names: ["BUN", "Urea Nitrogen"], unit: "mg/dL", defaultRefMin: 6, defaultRefMax: 25),
            MarkerPattern(standardName: "Cystatin C", names: ["Cystatin C"], unit: "mg/L", defaultRefMin: 0.60, defaultRefMax: 1.00),

            // Liver
            MarkerPattern(standardName: "AST", names: ["AST", "Aspartate Aminotransferase", "AST (SGOT)"], unit: "U/L", defaultRefMin: 0, defaultRefMax: 40),
            MarkerPattern(standardName: "ALT", names: ["ALT", "Alanine Aminotransferase", "ALT (SGPT)"], unit: "U/L", defaultRefMin: 0, defaultRefMax: 44),
            MarkerPattern(standardName: "Alkaline Phosphatase", names: ["Alkaline Phosphatase"], unit: "U/L", defaultRefMin: 36, defaultRefMax: 130),
            MarkerPattern(standardName: "Bilirubin, Total", names: ["Bilirubin, Total", "Bilirubin Total", "Total Bilirubin"], unit: "mg/dL", defaultRefMin: 0, defaultRefMax: 1.2),
            MarkerPattern(standardName: "Albumin", names: ["Albumin", "Albumina", "Albumine"], unit: "g/dL", defaultRefMin: 3.6, defaultRefMax: 5.1),
            MarkerPattern(standardName: "Protein, Total", names: ["Protein, Total", "Total Protein"], unit: "g/dL", defaultRefMin: 6.0, defaultRefMax: 8.5),
            MarkerPattern(standardName: "Globulin", names: ["Globulin, Total", "Globulin"], unit: "g/dL", defaultRefMin: 1.5, defaultRefMax: 4.5),

            // Thyroid
            MarkerPattern(standardName: "TSH", names: ["TSH"], unit: "mIU/L", defaultRefMin: 0.40, defaultRefMax: 4.50),
            MarkerPattern(standardName: "Free T4", names: ["T4, FREE", "Free T4", "Free Thyroxine"], unit: "ng/dL", defaultRefMin: 0.8, defaultRefMax: 1.8),
            MarkerPattern(standardName: "Free T3", names: ["T3, FREE", "Free T3"], unit: "pg/mL", defaultRefMin: 2.3, defaultRefMax: 4.2),

            // CBC
            MarkerPattern(standardName: "WBC", names: ["WBC", "WBCs", "White Blood Cell Count"], unit: "x10E3/uL", defaultRefMin: 3.4, defaultRefMax: 10.8),
            MarkerPattern(standardName: "RBC", names: ["RBC", "RBCs", "Red Blood Cell Count"], unit: "x10E6/uL", defaultRefMin: 4.14, defaultRefMax: 5.80),
            MarkerPattern(standardName: "Hemoglobin", names: ["Hemoglobin"], unit: "g/dL", defaultRefMin: 13.0, defaultRefMax: 17.7),
            MarkerPattern(standardName: "Hematocrit", names: ["Hematocrit"], unit: "%", defaultRefMin: 37.5, defaultRefMax: 51.0),
            MarkerPattern(standardName: "MCV", names: ["MCV", "Mean RBC Volume"], unit: "fL", defaultRefMin: 79, defaultRefMax: 97),
            MarkerPattern(standardName: "MCH", names: ["MCH", "Mean RBC Iron"], unit: "pg", defaultRefMin: 26.6, defaultRefMax: 33.0),
            MarkerPattern(standardName: "MCHC", names: ["MCHC", "Mean RBC Iron Concentration"], unit: "g/dL", defaultRefMin: 31.5, defaultRefMax: 35.7),
            MarkerPattern(standardName: "RDW", names: ["RDW", "RBC Distribution Width"], unit: "%", defaultRefMin: 11.0, defaultRefMax: 15.4),
            MarkerPattern(standardName: "Platelets", names: ["Platelets"], unit: "x10E3/uL", defaultRefMin: 140, defaultRefMax: 450),

            // Electrolytes
            MarkerPattern(standardName: "Sodium", names: ["Sodium"], unit: "mmol/L", defaultRefMin: 134, defaultRefMax: 146),
            MarkerPattern(standardName: "Potassium", names: ["Potassium"], unit: "mmol/L", defaultRefMin: 3.5, defaultRefMax: 5.3),
            MarkerPattern(standardName: "Chloride", names: ["Chloride"], unit: "mmol/L", defaultRefMin: 96, defaultRefMax: 110),
            MarkerPattern(standardName: "Carbon Dioxide", names: ["Carbon Dioxide", "CO2, Total"], unit: "mmol/L", defaultRefMin: 20, defaultRefMax: 32),
            MarkerPattern(standardName: "Calcium", names: ["Calcium"], unit: "mg/dL", defaultRefMin: 8.6, defaultRefMax: 10.3),

            // Vitamins
            MarkerPattern(standardName: "Vitamin D", names: ["Vitamin D", "25-OH Vitamin D"], unit: "ng/mL", defaultRefMin: 30, defaultRefMax: 100),
            MarkerPattern(standardName: "Vitamin B12", names: ["VITAMIN B12", "Vitamin B12", "B12"], unit: "pg/mL", defaultRefMin: 200, defaultRefMax: 1100),
            MarkerPattern(standardName: "Folate", names: ["FOLATE", "Folate", "Folic Acid"], unit: "ng/mL", defaultRefMin: 5.4, defaultRefMax: 40),

            // Hormones
            MarkerPattern(standardName: "Testosterone, Total", names: ["TESTOSTERONE, TOTAL", "Testosterone, Total", "Total Testosterone"], unit: "ng/dL", defaultRefMin: 250, defaultRefMax: 1100),
            MarkerPattern(standardName: "Free Testosterone", names: ["Free Testosterone"], unit: "pg/mL", defaultRefMin: 0.1, defaultRefMax: 190),
            MarkerPattern(standardName: "Estradiol", names: ["Estradiol"], unit: "pg/mL", defaultRefMin: 11.3, defaultRefMax: 43.0),
            MarkerPattern(standardName: "LH", names: ["Luteinizing Hormone", "LH"], unit: "IU/L", defaultRefMin: 1.7, defaultRefMax: 8.6),
            MarkerPattern(standardName: "FSH", names: ["Follicle Stimulating Hormone", "FSH"], unit: "IU/L", defaultRefMin: 1.5, defaultRefMax: 12.4),
            MarkerPattern(standardName: "SHBG", names: ["Sex Hormone Binding Globulin", "Sex Hormone Binding", "SHBG"], unit: "nmol/L", defaultRefMin: 16.5, defaultRefMax: 76.0),
            MarkerPattern(standardName: "PSA", names: ["Prostate-Specific Antigen", "PSA"], unit: "ng/mL", defaultRefMin: 0, defaultRefMax: 4.0),
            MarkerPattern(standardName: "Ferritin", names: ["Ferritin", "Ferritina", "Ferritine"], unit: "ng/mL", defaultRefMin: 38, defaultRefMax: 380),
        ]
    }
}

enum LabParserError: LocalizedError {
    case cannotReadPDF

    var errorDescription: String? {
        switch self {
        case .cannotReadPDF: "Could not read PDF file."
        }
    }
}

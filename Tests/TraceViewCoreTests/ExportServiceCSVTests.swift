import XCTest
@testable import TraceViewCore

/// Covers the CSV rendering used by "Export Filtered Log… → CSV". The
/// export already scopes to the pane's `filteredEntries` (the rows visible
/// under the active filter), so these tests focus on the output format —
/// specifically that every free-text field is escaped so a comma, quote,
/// or newline in a component or message can't corrupt the row structure.
final class ExportServiceCSVTests: XCTestCase {

    private func entry(
        line: Int,
        level: LogLevel = .info,
        message: String,
        component: String? = nil,
        timestamp: Date? = nil
    ) -> LogEntry {
        LogEntry(
            id: line - 1,
            lineNumber: line,
            timestamp: timestamp,
            level: level,
            message: message,
            component: component,
            threadID: nil,
            source: nil,
            rawLine: message
        )
    }

    // MARK: - Header + basic shape

    func testHeaderRowIsFirstLine() {
        let csv = ExportService.exportCSV(entries: [entry(line: 1, message: "hello")])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Line,Timestamp,Level,Component,Message")
    }

    func testBasicRowColumns() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 7, level: .error, message: "boom", component: "kernel")
        ])
        let lines = csv.components(separatedBy: "\n")
        // Line and level are bare; timestamp/component/message are quoted.
        XCTAssertEqual(lines[1], #"7,"",ERR,"kernel","boom""#)
    }

    // MARK: - Escaping (the fixed defect)

    /// A component containing a double quote must have that quote doubled.
    /// The previous implementation interpolated the component raw inside
    /// quotes (`"foo"bar"`), which a spec-compliant reader splits into two
    /// columns. Regression guard for that bug.
    func testComponentWithQuoteIsEscaped() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 1, message: "m", component: #"foo"bar"#)
        ])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], #"1,"",INFO,"foo""bar","m""#)
    }

    func testMessageWithQuoteIsEscaped() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 1, message: #"said "hi""#)
        ])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], #"1,"",INFO,"","said ""hi""""#)
    }

    /// A comma inside a quoted field stays a single field — it must not
    /// introduce a new column.
    func testCommaInMessageStaysOneField() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 1, message: "a, b, c", component: "x,y")
        ])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], #"1,"",INFO,"x,y","a, b, c""#)
    }

    /// An embedded newline lives inside the quoted message field, so the
    /// logical row spans two physical lines but the field structure holds.
    func testNewlineInMessageIsContainedInQuotedField() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 1, message: "first\nsecond")
        ])
        // Header + the two physical lines of the single logical row.
        let physicalLines = csv.components(separatedBy: "\n")
        XCTAssertEqual(physicalLines.count, 3)
        XCTAssertEqual(physicalLines[1], #"1,"",INFO,"","first"#)
        XCTAssertEqual(physicalLines[2], #"second""#)
    }

    // MARK: - Optional fields

    func testNilComponentBecomesEmptyQuotedField() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 1, message: "m", component: nil)
        ])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], #"1,"",INFO,"","m""#)
    }

    // MARK: - Scope: only the entries passed are exported

    /// The service exports exactly the collection it is handed — the call
    /// site passes `viewModel.filteredEntries`, so filtering-out happens
    /// upstream and every entry given here appears once, in order.
    func testExportsExactlyTheGivenEntriesInOrder() {
        let csv = ExportService.exportCSV(entries: [
            entry(line: 10, message: "one"),
            entry(line: 20, message: "two"),
        ])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3) // header + 2 rows
        XCTAssertTrue(lines[1].hasPrefix("10,"))
        XCTAssertTrue(lines[2].hasPrefix("20,"))
    }

    // MARK: - csvField unit

    func testCsvFieldQuotesAndDoublesEmbeddedQuotes() {
        XCTAssertEqual(ExportService.csvField(""), #""""#)
        XCTAssertEqual(ExportService.csvField("plain"), #""plain""#)
        XCTAssertEqual(ExportService.csvField(#"a"b"#), #""a""b""#)
    }

    func testCsvFieldDefusesFormulaStarts() {
        // A spreadsheet would run these as formulas even inside quotes.
        XCTAssertEqual(ExportService.csvField(#"=HYPERLINK("http://x","y")"#),
                       #""'=HYPERLINK(""http://x"",""y"")""#)
        XCTAssertEqual(ExportService.csvField("+1+1"), #""'+1+1""#)
        XCTAssertEqual(ExportService.csvField("-2+3"), #""'-2+3""#)
        XCTAssertEqual(ExportService.csvField("@SUM(A1)"), #""'@SUM(A1)""#)
        XCTAssertEqual(ExportService.csvField("\t=1"), "\"\t'=1\"")
        // Swift reads "\r\n" as one Character; the scalar check still sees it.
        XCTAssertEqual(ExportService.csvField("\r\n=1"), "\"\r\n'=1\"")
        // Mid-value text is left alone.
        XCTAssertEqual(ExportService.csvField("a=b"), #""a=b""#)
        XCTAssertEqual(ExportService.csvField("retry, -1 left"), #""retry, -1 left""#)
        XCTAssertEqual(ExportService.csvField(#"user typed "-v""#), #""user typed ""-v""""#)
    }

    func testCsvFieldDefusesFormulasAfterSemicolonsAndLineBreaks() {
        // Excel in a ';' region splits here and ignores the quotes, so the
        // middle part would be its own cell.
        XCTAssertEqual(ExportService.defuseFormulas("x;=1+1;y"), "x;'=1+1;y")
        XCTAssertEqual(ExportService.defuseFormulas("x; \"@SUM(A1)"), "x; \"'@SUM(A1)")
        XCTAssertEqual(ExportService.defuseFormulas("line one\n-2+3"), "line one\n'-2+3")
        XCTAssertEqual(ExportService.defuseFormulas("a\r\n+1"), "a\r\n'+1")
    }

    func testCsvFieldDoublesQuoteBeforeCombiningMark() {
        // A `"` followed by U+0301 is one Character; a non-literal replace
        // missed it, leaving the quote single so it closed the field early.
        let field = ExportService.csvField("x\"\u{0301},=1+1")
        let quotes = field.unicodeScalars.filter { $0 == "\"" }.count
        XCTAssertEqual(quotes, 4)   // open + doubled pair + close
        XCTAssertTrue(field.unicodeScalars.elementsEqual("\"x\"\"\u{0301},=1+1\"".unicodeScalars))
    }

    func testCsvFieldDefusesFullWidthAndUnicodeSpaceForms() {
        XCTAssertEqual(ExportService.defuseFormulas("\u{FF1D}1+1"), "'\u{FF1D}1+1")
        XCTAssertEqual(ExportService.defuseFormulas("\u{FF20}SUM(A1)"), "'\u{FF20}SUM(A1)")
        XCTAssertEqual(ExportService.defuseFormulas("x\u{FF1B}=1"), "x\u{FF1B}'=1")
        // A no-break space before the formula character is skipped like a space.
        XCTAssertEqual(ExportService.defuseFormulas("x;\u{00A0}=1"), "x;\u{00A0}'=1")
    }
}

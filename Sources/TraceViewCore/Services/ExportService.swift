import Foundation
import AppKit
import UniformTypeIdentifiers

enum ExportFormat: String, CaseIterable, Identifiable {
    case plainText = "Plain Text"
    case csv = "CSV"
    case json = "JSON"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .plainText: return "log"
        case .csv: return "csv"
        case .json: return "json"
        }
    }

    // Drives NSSavePanel's allowedContentTypes so Finder/Quick Look see
    // the written file as its real type rather than generic plain text.
    var contentType: UTType {
        switch self {
        case .plainText: return .plainText
        case .csv: return .commaSeparatedText
        case .json: return .json
        }
    }
}

enum ExportService {
    static func export<C: RandomAccessCollection>(
        entries: C,
        documentName: String,
        format: ExportFormat
    ) where C.Element == LogEntry {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = "\(documentName)-export.\(format.fileExtension)"
        panel.message = "Export \(entries.count) log entries"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let content: String
        switch format {
        case .plainText:
            content = entries.map(\.rawLine).joined(separator: "\n")
        case .csv:
            content = exportCSV(entries: entries)
        case .json:
            content = exportJSON(entries: entries)
        }

        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Export Failed"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    /// Render the given entries as CSV. Exposed (non-private) so
    /// `ExportServiceCSVTests` can exercise the escaping without driving an
    /// `NSSavePanel`. The header row and column order match the on-disk
    /// format `Line,Timestamp,Level,Component,Message`.
    static func exportCSV<C: Sequence>(entries: C) -> String where C.Element == LogEntry {
        var lines = ["Line,Timestamp,Level,Component,Message"]
        for entry in entries {
            let ts = entry.timestamp.map { Formatters.formatDateTime($0) } ?? ""
            let comp = entry.component ?? ""
            // Every free-text column goes through csvField so a comma,
            // quote, or newline in the value can't break the row/column
            // structure. Line number and level are numeric/enum and safe
            // to emit bare.
            lines.append("\(entry.lineNumber),\(csvField(ts)),\(entry.level.shortName),\(csvField(comp)),\(csvField(entry.message))")
        }
        return lines.joined(separator: "\n")
    }

    /// Escape one CSV field per RFC 4180: wrap in double quotes and double
    /// any embedded quote. Applied to every free-text field. The previous
    /// implementation only escaped the message's quotes and interpolated
    /// the component raw inside quotes, so a component like `foo"bar`
    /// produced malformed CSV (`"foo"bar"`) that split into extra columns
    /// in any spec-compliant reader.
    ///
    /// Formula starts are defused first (see `defuseFormulas`).
    ///
    /// `.literal` matters: without it Foundation compares whole characters,
    /// so a `"` followed by a combining mark (`"\u{0301}`) is not seen as a
    /// quote, isn't doubled, and closes the field early — the rest of the
    /// value would then land in new cells.
    static func csvField(_ value: String) -> String {
        "\"" + defuseFormulas(value).replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// Put a `'` before `=`, `+`, `-` or `@` wherever a spreadsheet could
    /// start a cell, so exported log text can't run as a formula (CSV
    /// injection). Log text can come from anyone (a request line, or a
    /// remote SSH source), and quoting alone doesn't stop Excel, Numbers or
    /// Sheets from evaluating a cell that starts with one of those.
    ///
    /// A cell can start at the start of the value, and also after `;`,
    /// tab, CR or LF inside it: Excel set to a region whose list separator
    /// is `;` splits on `;` and ignores quotes that don't open a field, so
    /// `x;=1+1` there becomes a cell `=1+1`, and a line break ends the row.
    /// Whitespace (any Unicode space) and a `"` between that point and the
    /// formula character are skipped. The full-width forms (＝ ＋ － ＠ and
    /// ；) count too, since a Japanese or Chinese Excel can read them as
    /// the ASCII ones. `,` is not a cell start: Excel splits on `,` only
    /// where it also honours our quotes, and treating it as one would put a
    /// `'` into ordinary text like `retry, -1 left`. Scalars, not
    /// Characters, are checked, because Swift reads "\r\n" as a single
    /// Character. The `'` shows as text in the cell.
    static func defuseFormulas(_ value: String) -> String {
        let formulaStarts: Set<Unicode.Scalar> = [
            "=", "+", "-", "@",
            "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}",   // full-width = + - @
        ]
        let cellBreaks: Set<Unicode.Scalar> = [";", "\u{FF1B}", "\t", "\r", "\n"]
        var out = String.UnicodeScalarView()
        var atCellStart = true
        for scalar in value.unicodeScalars {
            if atCellStart && formulaStarts.contains(scalar) {
                out.append("'")
            }
            out.append(scalar)
            if cellBreaks.contains(scalar) {
                atCellStart = true
            } else if !(scalar == "\"" || scalar.properties.isWhitespace) {
                atCellStart = false
            }
        }
        return String(out)
    }

    private static func exportJSON<C: Sequence>(entries: C) -> String where C.Element == LogEntry {
        let items = entries.map { entry -> [String: Any] in
            var dict: [String: Any] = [
                "line": entry.lineNumber,
                "level": entry.level.displayName,
                "message": entry.message
            ]
            if let ts = entry.timestamp {
                dict["timestamp"] = Formatters.formatDateTime(ts)
            }
            if let comp = entry.component {
                dict["component"] = comp
            }
            return dict
        }

        guard let data = try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }
}

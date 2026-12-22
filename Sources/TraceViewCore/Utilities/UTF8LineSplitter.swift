import Foundation

/// Turns raw pipe chunks into lines without losing bytes.
///
/// A pipe read can end in the middle of a multi-byte UTF-8 character, so
/// decoding each chunk on its own fails (`String(data:encoding:)` returns
/// nil) and the whole chunk would be thrown away. Instead the bytes are
/// kept until a newline arrives, and only complete lines are decoded. A
/// newline byte (0x0A) never occurs inside a UTF-8 multi-byte sequence,
/// so cutting there is always safe. Decoding is lossy: bytes that are not
/// valid UTF-8 (a Latin-1 log, say) become U+FFFD instead of dropping the
/// line.
struct UTF8LineSplitter {
    private var pending = Data()

    /// Feed one chunk. Returns the lines it completed, split the same way
    /// as `components(separatedBy: .newlines)`, so a CRLF ending yields an
    /// extra empty string; callers already drop blank lines.
    mutating func append(_ chunk: Data) -> [String] {
        pending.append(chunk)
        guard let lastNewline = pending.lastIndex(of: 0x0A) else { return [] }
        let complete = pending[pending.startIndex...lastNewline]
        let lines = Self.lines(in: complete)
        pending = Data(pending[pending.index(after: lastNewline)...])
        return lines
    }

    /// The last line, if the stream ended without a final newline.
    mutating func finish() -> [String] {
        defer { pending = Data() }
        guard !pending.isEmpty else { return [] }
        return Self.lines(in: pending)
    }

    private static func lines(in bytes: Data) -> [String] {
        String(decoding: bytes, as: UTF8.self).components(separatedBy: .newlines)
    }
}

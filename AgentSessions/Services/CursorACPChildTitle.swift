import Foundation

/// Display title for a verified Cursor ACP child whose stored name is still
/// the default. Reads only text the authority-bound graph parse already
/// admitted. It does not open `store.db`, parse protobuf, or replace
/// `meta.name`.
enum CursorACPChildTitle {
    static let defaultName = "New Agent"
    static let maximumCharacters = 80
    /// ProtoMessage already refuses a blob above this size. A larger string
    /// was not admitted by that reader, so it cannot become a title.
    private static let maximumAdmittedBytes = 8 * 1024 * 1024

    static func displayFallback(for session: Session) -> String? {
        guard session.source == .cursor, session.cursorACPVerifiedChild else { return nil }
        guard storedName(of: session) == defaultName else { return nil }
        guard let text = session.events.first(where: { $0.kind == .user })?.text else { return nil }
        return derive(from: text)
    }

    /// Removes complete outer `system_reminder` and `timestamp` wrappers, then
    /// returns the first non-empty `user_query` line. Unclosed wrappers, a
    /// missing query, or an empty query return nil so the caller keeps the
    /// stored name. Markup inside the query is left in place.
    static func derive(from raw: String) -> String? {
        guard raw.utf8.count <= maximumAdmittedBytes else { return nil }
        guard var rest = strippedOuterWrappers(Substring(raw)) else { return nil }
        rest = rest.drop(while: \.isWhitespace)
        guard case .content(let inner, let tail) = consume("user_query", from: rest) else { return nil }
        guard tailIsClosed(tail) else { return nil }
        guard let line = firstNonEmptyLine(in: inner) else { return nil }
        let collapsed = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return truncate(collapsed)
    }

    /// The stored name is compared exactly. Trimming would treat a padded
    /// "New Agent" as the default and replace a name the user kept.
    private static func storedName(of session: Session) -> String? {
        if let custom = session.customTitle, !custom.isEmpty {
            return custom
        }
        if let light = session.lightweightTitle, !light.isEmpty {
            return light
        }
        return nil
    }

    private static func strippedOuterWrappers(_ text: Substring) -> Substring? {
        var rest = text
        while true {
            rest = rest.drop(while: \.isWhitespace)
            switch consume("system_reminder", from: rest) {
            case .content(_, let tail):
                rest = tail
                continue
            case .rejected:
                return nil
            case .notPresent:
                break
            }
            switch consume("timestamp", from: rest) {
            case .content(_, let tail):
                rest = tail
                continue
            case .rejected:
                return nil
            case .notPresent:
                return rest
            }
        }
    }

    private enum Wrap {
        case content(Substring, Substring)
        case rejected
        case notPresent
    }

    /// A complete element becomes its inner text plus the tail after the
    /// closer. An opener without its closer is rejected. A different tag is
    /// `notPresent`.
    private static func consume(_ name: String, from rest: Substring) -> Wrap {
        let open = "<" + name
        guard rest.hasPrefix(open) else { return .notPresent }
        let afterName = rest.index(rest.startIndex, offsetBy: open.count)
        guard afterName < rest.endIndex else { return .rejected }
        let mark = rest[afterName]
        guard mark == ">" || mark.isWhitespace else { return .rejected }
        guard let openEnd = rest[afterName...].firstIndex(of: ">") else { return .rejected }
        if rest[rest.index(before: openEnd)] == "/" { return .rejected }
        let contentStart = rest.index(after: openEnd)
        let closeTag = "</" + name + ">"
        guard let close = rest.range(of: closeTag, range: contentStart..<rest.endIndex) else { return .rejected }
        let inner = rest[contentStart..<close.lowerBound]
        if inner.contains(open) { return .rejected }
        return .content(inner, rest[close.upperBound...])
    }

    private static func tailIsClosed(_ tail: Substring) -> Bool {
        var rest = tail
        while true {
            rest = rest.drop(while: \.isWhitespace)
            if rest.isEmpty { return true }
            let wrappers = ["system_reminder", "timestamp", "user_query"]
            guard let name = wrappers.first(where: { rest.hasPrefix("<" + $0) }) else { return true }
            switch consume(name, from: rest) {
            case .content(_, let next):
                rest = next
            case .rejected, .notPresent:
                return false
            }
        }
    }

    private static func firstNonEmptyLine(in text: Substring) -> String? {
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { return String(line) }
        }
        return nil
    }

    private static func truncate(_ value: String) -> String {
        guard value.count > maximumCharacters else { return value }
        let end = value.index(value.startIndex, offsetBy: maximumCharacters - 1)
        return String(value[..<end]) + "…"
    }
}

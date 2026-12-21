import XCTest
@testable import AgentSessions

final class CursorACPChildTitleTests: XCTestCase {
    private let wrapped = """
    <system_reminder>
    stay on task
    </system_reminder>
    <timestamp>2026-12-07T09:22:00Z</timestamp>
    <user_query>

       ship   the   parser
    second line
    </user_query>
    """

    func testWrappedQueryUsesFirstNonEmptyLineAndCollapsesWhitespace() {
        XCTAssertEqual(CursorACPChildTitle.derive(from: wrapped), "ship the parser")
        let child = verifiedChild(title: "New Agent", userText: wrapped, path: "/tmp/child/store.db")
        XCTAssertEqual(child.listTitle, "ship the parser")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: child), "ship the parser")
    }

    func testReminderAfterTimestampAndUnicodeTruncateByCharacter() {
        let swapped = """
        <timestamp>2026-12-07T09:22:00Z</timestamp>
        <system_reminder>note</system_reminder>
        <user_query>
        修好解析
        </user_query>
        """
        XCTAssertEqual(CursorACPChildTitle.derive(from: swapped), "修好解析")

        let exact = String(repeating: "你", count: 80)
        XCTAssertEqual(CursorACPChildTitle.derive(from: "<user_query>\(exact)</user_query>"), exact)
        let longer = String(repeating: "你", count: 81)
        let truncated = CursorACPChildTitle.derive(from: "<user_query>\(longer)</user_query>")
        XCTAssertEqual(truncated, String(repeating: "你", count: 79) + "…")
        XCTAssertEqual(truncated?.count, 80)

        let emoji = String(repeating: "👍", count: 81)
        let emojiTitle = CursorACPChildTitle.derive(from: "<user_query>\(emoji)</user_query>")
        XCTAssertEqual(emojiTitle?.count, 80)
        XCTAssertTrue(emojiTitle?.hasSuffix("…") == true)
    }

    func testUnclosedTagsOnlyAndEmptyQueryKeepStoredName() {
        let unclosed = """
        <timestamp>Monday, Dec 7, 2026
        <user_query>
        hello
        </user_query>
        """
        XCTAssertNil(CursorACPChildTitle.derive(from: unclosed))
        let child = verifiedChild(title: "New Agent", userText: unclosed, path: "/tmp/child/store.db")
        XCTAssertEqual(child.listTitle, "New Agent")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: child), "New Agent")
        XCTAssertFalse(child.listTitle.contains("Monday"))

        XCTAssertNil(CursorACPChildTitle.derive(from: "<system_reminder>only</system_reminder><timestamp>t</timestamp>"))
        XCTAssertNil(CursorACPChildTitle.derive(from: "<user_query>\n\n</user_query>"))
        XCTAssertNil(CursorACPChildTitle.derive(from: "<system_reminder>open"))
        let oversized = "<user_query>\n" + String(repeating: "a", count: (8 * 1024 * 1024)) + "\n</user_query>"
        XCTAssertNil(CursorACPChildTitle.derive(from: oversized))
        let tagsOnly = verifiedChild(
            title: "New Agent",
            userText: "<system_reminder>only</system_reminder>",
            path: "/tmp/child/store.db")
        XCTAssertEqual(tagsOnly.listTitle, "New Agent")
    }

    func testUserMarkupInsideQueryIsKept() {
        let text = "<user_query>\nuse <file> now\n</user_query>"
        XCTAssertEqual(CursorACPChildTitle.derive(from: text), "use <file> now")
        let child = verifiedChild(title: "New Agent", userText: text, path: "/tmp/child/store.db")
        XCTAssertEqual(child.listTitle, "use <file> now")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: child), "use <file> now")
    }

    func testPaddedDefaultNameKeepsStoredTitle() {
        let variants = [" New Agent ", "New Agent\n", "\tNew Agent", "New Agent\t", "New Agent \t"]
        for raw in variants {
            let verified = session(
                customTitle: raw,
                lightweightTitle: raw,
                userText: wrapped,
                path: "/tmp/child/store.db",
                verified: true)
            let existing = session(
                customTitle: raw,
                lightweightTitle: raw,
                userText: wrapped,
                path: "/tmp/child/store.db",
                verified: false)
            XCTAssertEqual(verified.customTitle, raw)
            XCTAssertEqual(verified.listTitle, existing.listTitle, raw.debugDescription)
            XCTAssertEqual(
                SessionInfoMetadataSanitizer.rowTitle(for: verified),
                SessionInfoMetadataSanitizer.rowTitle(for: existing),
                raw.debugDescription)
            XCTAssertNotEqual(verified.listTitle, "ship the parser", raw.debugDescription)
        }

        let lightweightOnly = session(
            customTitle: nil,
            lightweightTitle: " New Agent ",
            userText: wrapped,
            path: "/tmp/child/store.db",
            verified: true)
        XCTAssertEqual(lightweightOnly.listTitle, "New Agent")
        XCTAssertNotEqual(lightweightOnly.listTitle, "ship the parser")

        let exact = verifiedChild(title: "New Agent", userText: wrapped, path: "/tmp/child/store.db")
        XCTAssertEqual(exact.listTitle, "ship the parser")
    }

    func testCustomNameAndLightweightTitleStay() {
        let custom = verifiedChild(title: "Ship the parser", userText: wrapped, path: "/tmp/child/store.db")
        XCTAssertEqual(custom.listTitle, "Ship the parser")
        XCTAssertEqual(custom.customTitle, "Ship the parser")

        let generated = session(
            customTitle: nil,
            lightweightTitle: "Generated name",
            userText: wrapped,
            path: "/tmp/child/store.db",
            verified: true)
        XCTAssertEqual(generated.listTitle, "Generated name")
        XCTAssertEqual(generated.lightweightTitle, "Generated name")
    }

    func testRootOrdinaryCursorAndPlainJSONLTitlesStay() {
        let root = session(
            customTitle: "New Agent",
            lightweightTitle: "New Agent",
            userText: wrapped,
            path: "/tmp/root/store.db",
            verified: false,
            surface: .acp)
        XCTAssertEqual(root.listTitle, "New Agent")
        XCTAssertFalse(root.cursorACPVerifiedChild)
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: root), "New Agent")

        let ordinary = session(
            customTitle: nil,
            lightweightTitle: "run ls command",
            userText: wrapped,
            path: "/tmp/agent-transcripts/parent/subagents/child.jsonl",
            verified: false)
        XCTAssertEqual(ordinary.listTitle, "run ls command")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: ordinary), "run ls command")

        let unclosed = """
        <timestamp>Monday, Dec 7, 2026
        <user_query>
        hello
        </user_query>
        """
        let jsonl = session(
            customTitle: nil,
            lightweightTitle: nil,
            userText: unclosed,
            path: "/tmp/agent-transcripts/parent/child.jsonl",
            verified: false)
        XCTAssertTrue(jsonl.listTitle.contains("<timestamp>"))
        XCTAssertTrue(jsonl.listTitle.contains("Monday"))
        XCTAssertNotEqual(jsonl.listTitle, "hello")
    }

    func testVerifiedJSONLAndDBOnlyRowsUseTheSameFallback() {
        let dbOnly = verifiedChild(title: "New Agent", userText: wrapped, path: "/tmp/missing-child/store.db")
        let jsonl = verifiedChild(
            title: "New Agent",
            userText: wrapped,
            path: "/tmp/agent-transcripts/parent/subagents/child.jsonl")
        XCTAssertEqual(dbOnly.listTitle, "ship the parser")
        XCTAssertEqual(jsonl.listTitle, "ship the parser")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: dbOnly), "ship the parser")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: jsonl), "ship the parser")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbOnly.filePath))
    }

    func testMissingPromptAndEmptyEventsKeepTheStoredName() {
        let noUser = verifiedChild(title: "New Agent", userText: nil, path: "/tmp/child/store.db")
        XCTAssertEqual(noUser.listTitle, "New Agent")
        let assistantOnly = session(
            customTitle: "New Agent",
            lightweightTitle: "New Agent",
            userText: nil,
            path: "/tmp/child/store.db",
            verified: true,
            assistantText: "working")
        XCTAssertEqual(assistantOnly.listTitle, "New Agent")
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: assistantOnly), "New Agent")
    }

    func testStoredNameOmissionFlagAndSessionInfoMetadataStay() {
        let child = verifiedChild(title: "New Agent", userText: wrapped, path: "/tmp/child/store.db")
        var marked = child
        marked.sourceSearchHasOmissions = true
        XCTAssertEqual(marked.customTitle, "New Agent")
        XCTAssertEqual(marked.lightweightTitle, "New Agent")
        XCTAssertTrue(marked.sourceSearchHasOmissions)
        XCTAssertEqual(marked.listTitle, "ship the parser")
        let facts = SessionInfoQuickFacts(session: marked)
        XCTAssertEqual(facts.title.value, "New Agent")
        XCTAssertEqual(facts.title.provenance, .sessionMetadata)
    }

    func testBadgeUsesSubagentLabelRatherThanInternalTypeName() {
        let child = verifiedChild(title: "New Agent", userText: wrapped, path: "/tmp/child/store.db")
        XCTAssertEqual(child.subagentType, "subagent")
        XCTAssertEqual(WorkflowSubagentBadge.displayLabel(for: child.subagentType ?? ""), "subagent")
        XCTAssertNotEqual(child.subagentType, "worker")
    }

    func testRowTitleCacheUpdatesWhenTheSameRevisionBecomesVerified() {
        let base = session(
            customTitle: "New Agent",
            lightweightTitle: "New Agent",
            userText: wrapped,
            path: "/tmp/child/store.db",
            verified: false)
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: base), "New Agent")
        let child = base.withCursorACPParent("cursor-acp:11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(child.contentRevision, base.contentRevision)
        XCTAssertEqual(SessionInfoMetadataSanitizer.rowTitle(for: child), "ship the parser")
        XCTAssertEqual(child.listTitle, "ship the parser")
    }

    private func verifiedChild(title: String, userText: String?, path: String) -> Session {
        session(customTitle: title, lightweightTitle: title, userText: userText, path: path, verified: true)
    }

    private func session(
        customTitle: String?,
        lightweightTitle: String?,
        userText: String?,
        path: String,
        verified: Bool,
        surface: SessionSurface? = nil,
        assistantText: String? = nil
    ) -> Session {
        var events: [SessionEvent] = []
        if let userText {
            events.append(SessionEvent(
                id: "user", timestamp: nil, kind: .user, role: "user", text: userText,
                toolName: nil, toolInput: nil, toolOutput: nil,
                messageID: nil, parentID: nil, isDelta: false, rawJSON: ""))
        }
        if let assistantText {
            events.append(SessionEvent(
                id: "assistant", timestamp: nil, kind: .assistant, role: "assistant", text: assistantText,
                toolName: nil, toolInput: nil, toolOutput: nil,
                messageID: nil, parentID: nil, isDelta: false, rawJSON: ""))
        }
        let row = Session(
            id: "22222222-2222-4222-8222-222222222222",
            source: .cursor,
            startTime: nil,
            endTime: nil,
            model: nil,
            filePath: path,
            eventCount: events.count,
            events: events,
            cwd: nil,
            repoName: nil,
            lightweightTitle: lightweightTitle,
            customTitle: customTitle,
            originator: "cursor-agent",
            originSource: "acp-persisted",
            surface: surface)
        guard verified else { return row }
        return row.withCursorACPParent("cursor-acp:11111111-1111-4111-8111-111111111111")
    }
}

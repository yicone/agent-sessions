import XCTest
@testable import AgentSessions

final class CursorACPRelationshipResolverTests: XCTestCase {
    private let root = "11111111-1111-1111-1111-111111111111"
    private let other = "22222222-2222-2222-2222-222222222222"
    private let child = "33333333-3333-3333-3333-333333333333"
    private let grandchild = "44444444-4444-4444-4444-444444444444"

    private func row(_ id: String, acp: Bool = false, parent: String? = nil,
                     source: SessionSource = .cursor, path: String? = nil,
                     kind: SessionRelationshipKind? = nil) -> Session {
        var row = Session(id: acp ? "cursor-acp:" + id : id, source: source,
            startTime: Date(timeIntervalSince1970: 1), endTime: Date(timeIntervalSince1970: 2),
            model: "fixture", filePath: path ?? (acp ? "/cursor/acp-sessions/\(id)/store.db" : "/cursor/projects/p/agent-transcripts/\(root)/subagents/\(id).jsonl"),
            fileSizeBytes: 123, eventCount: 4, events: [], cwd: "/fixture", repoName: "fixture",
            lightweightTitle: "original", lightweightCommands: 2, parentSessionID: parent,
            subagentType: parent == nil ? nil : "original", relationshipKind: kind,
            customTitle: "custom", surface: acp ? .acp : .cli)
        if acp { row.cursorACPReferences = [] }
        return row
    }

    private func info(_ parent: String, root: String? = nil, call: String = "call", type: String = "worker") -> CursorSubagentEvidence {
        .valid(CursorSubagentInfo(parentAgentID: parent, rootParentAgentID: root ?? self.root,
            toolCallID: call, typeName: type))
    }

    private func apply(_ rows: [Session], _ evidence: [String: [CursorSubagentEvidence]] = [:],
                       previous: [Session] = [], unavailable: Set<String> = [],
                       eligible: Set<String>? = nil) -> [Session] {
        var scan = CursorChatMetaReader.RelationshipScan()
        scan.evidence = evidence
        scan.unavailableChildren = unavailable
        return CursorACPRelationshipResolver.apply(sessions: rows, metadata: scan,
            eligiblePaths: eligible ?? Set(rows.map(\.filePath)), previous: previous)
    }

    func testMetadataAssociatesTopLevelAndDBOnlyChildrenWithoutChangingTitles() {
        for path in ["/cursor/projects/p/agent-transcripts/\(child).jsonl", "/cursor/chats/hash/\(child)/store.db"] {
            let original = row(child, path: path)
            let result = apply([row(root, acp: true), original], [child: [info(root)]])[1]
            XCTAssertEqual(result.parentSessionID, "cursor-acp:" + root)
            XCTAssertEqual(result.relationshipKind, .subagent)
            XCTAssertEqual(result.subagentType, "subagent")
            XCTAssertTrue(result.cursorACPVerifiedChild)
            XCTAssertEqual(result.customTitle, original.customTitle)
            XCTAssertEqual(result.lightweightTitle, original.lightweightTitle)
        }
    }

    func testMetadataFieldCompletenessAndTypes() {
        let valid: [String: Any] = ["parentAgentId": root, "rootParentAgentId": root, "toolCallId": "call", "typeName": "worker"]
        if case .valid = CursorChatMetaReader.subagentEvidence(in: ["subagentInfo": valid]) {} else { XCTFail("complete evidence") }
        XCTAssertEqual(CursorChatMetaReader.subagentEvidence(in: [:]), .absent)
        for key in valid.keys {
            for replacement: Any in [NSNull(), "", " \n", 7] {
                var broken = valid
                broken[key] = replacement
                XCTAssertEqual(CursorChatMetaReader.subagentEvidence(in: ["subagentInfo": broken]), .invalid, key)
            }
            var missing = valid
            missing.removeValue(forKey: key)
            XCTAssertEqual(CursorChatMetaReader.subagentEvidence(in: ["subagentInfo": missing]), .invalid, key)
        }
        for key in ["parentAgentId", "rootParentAgentId"] {
            var broken = valid
            broken[key] = "not-a-uuid"
            XCTAssertEqual(CursorChatMetaReader.subagentEvidence(in: ["subagentInfo": broken]), .invalid)
        }
        XCTAssertEqual(CursorChatMetaReader.subagentEvidence(in: ["subagentInfo": NSNull()]), .invalid)
    }

    func testInvalidMetadataCannotFallBackToAValidReference() {
        var parent = row(root, acp: true)
        parent.cursorACPReferences = [row(child).filePath]
        for evidence in [[CursorSubagentEvidence.invalid], [.unavailable], [info(other)], [info(root), info(other)],
                         [info(root), info(root, call: "other")], [info(root), info(root, type: "other")],
                         [info(root), info(root, root: other)], [info(root, root: other)]] {
            XCTAssertFalse(apply([parent, row(child)], [child: evidence])[1].cursorACPVerifiedChild, "\(evidence)")
        }
    }

    func testMatchingReferencesAndDuplicateMetadataDeduplicate() {
        var parent = row(root, acp: true)
        parent.cursorACPReferences = [row(child).filePath, row(child).filePath]
        XCTAssertTrue(apply([parent, row(child)], [child: [info(root), info(root)]])[1].cursorACPVerifiedChild)
        XCTAssertTrue(apply([parent, row(child)])[1].cursorACPVerifiedChild)
    }

    func testOpposingMetadataAndPathRejectsRatherThanPreferringMetadata() {
        var parent = row(other, acp: true)
        parent.cursorACPReferences = [row(child).filePath]
        XCTAssertFalse(apply([row(root, acp: true), parent, row(child)], [child: [info(root)]])[2].cursorACPVerifiedChild)
    }

    func testMultipleReferenceParentsRejects() {
        var a = row(root, acp: true)
        var b = row(other, acp: true)
        a.cursorACPReferences = [row(child).filePath]
        b.cursorACPReferences = a.cursorACPReferences
        XCTAssertFalse(apply([a, b, row(child)])[2].cursorACPVerifiedChild)
    }

    func testUnknownRootAndMissingIntermediateParentDoNotPublish() {
        for evidence in [info(other), info(root, root: other), info(grandchild)] {
            XCTAssertFalse(apply([row(root, acp: true), row(child)], [child: [evidence]])[1].cursorACPVerifiedChild)
        }
    }

    func testMultilevelLineageUsesImmediateParentAndChecksDeclaredRoot() {
        let rows = [row(root, acp: true), row(child), row(grandchild)]
        let good = [child: [info(root)], grandchild: [info(child)]]
        let linked = apply(rows, good)
        XCTAssertEqual(linked[1].parentSessionID, "cursor-acp:" + root)
        XCTAssertEqual(linked[2].parentSessionID, child)
        XCTAssertFalse(apply(rows, [child: [info(root)], grandchild: [info(child, root: child)]])[2].cursorACPVerifiedChild)
    }

    func testSelfParentAndCyclesRejectTheWholeDependentChain() {
        let rows = [row(root, acp: true), row(child), row(grandchild)]
        for evidence in [[child: [info(child)]], [child: [info(grandchild)], grandchild: [info(child)]]] {
            XCTAssertTrue(apply(rows, evidence).allSatisfy { !$0.cursorACPVerifiedChild })
        }
    }

    func testOnlyCanonicalNestedReferencePathsCanFallback() {
        let valid = row(child).filePath
        for path in ["relative/\(child).jsonl", "/cursor/\(child).jsonl", "/cursor/projects/p/agent-transcripts/\(child).jsonl",
                     valid.replacingOccurrences(of: child, with: "not-a-uuid"), valid + "/../extra",
                     "/cursor/projects/p/agent-transcripts/\(child)/subagents/\(child).jsonl"] {
            XCTAssertNil(CursorACPRelationshipResolver.transcriptChildPath(path), path)
        }
        var parent = row(root, acp: true)
        parent.cursorACPReferences = [valid]
        XCTAssertFalse(apply([parent, row(child)], eligible: [parent.filePath])[1].cursorACPVerifiedChild)
        XCTAssertFalse(apply([parent, row(child, source: .codex)])[1].cursorACPVerifiedChild)
    }

    func testRawParentUpgradesButUnrelatedAuthoritativeRelationshipSurvives() {
        let parent = row(root, acp: true)
        XCTAssertEqual(apply([parent, row(child, parent: root)], [child: [info(root)]])[1].parentSessionID, parent.id)
        let unrelated = row(child, parent: other)
        let result = apply([parent, unrelated], [child: [info(root)]])[1]
        XCTAssertEqual(result.parentSessionID, other)
        XCTAssertEqual(result.subagentType, "original")
        XCTAssertFalse(result.cursorACPVerifiedChild)
        let sideChat = row(child, parent: parent.id, kind: .sideChat)
        let sideResult = apply([parent, sideChat], [child: [info(root)]])[1]
        XCTAssertEqual(sideResult.parentSessionID, parent.id)
        XCTAssertEqual(sideResult.relationshipKind, .sideChat)
        XCTAssertFalse(sideResult.cursorACPVerifiedChild)
    }

    func testReprojectionRevokesInvalidAndDeletedParentWithoutLosingOriginalFields() {
        var original = row(child, parent: root)
        original.isFavorite = true
        original.isPartiallyHydrated = true
        original.sourceSearchHasOmissions = true
        original.sourceStorageIdentity = "identity"
        let linked = apply([row(root, acp: true), original], [child: [info(root)]])
        let revoked = apply(linked, [child: [.invalid]])[1]
        XCTAssertFalse(revoked.cursorACPVerifiedChild)
        XCTAssertEqual(revoked.parentSessionID, root)
        XCTAssertEqual(revoked.subagentType, "original")
        XCTAssertEqual(revoked.relationshipKind, original.relationshipKind)
        XCTAssertEqual(revoked.contentRevision, original.contentRevision)
        XCTAssertTrue(revoked.sourceSearchHasOmissions)
        XCTAssertTrue(revoked.isFavorite)
        XCTAssertTrue(revoked.isPartiallyHydrated)
        XCTAssertEqual(revoked.sourceStorageIdentity, "identity")
        XCTAssertEqual(revoked.fileSizeBytes, original.fileSizeBytes)
        XCTAssertEqual(revoked.lightweightCommands, original.lightweightCommands)
        XCTAssertFalse(apply([linked[1]], [child: [info(root)]])[0].cursorACPVerifiedChild)
    }

    func testUnavailableMetadataRetainsOnlyPreviouslyVerifiedSamePathEdge() {
        let rows = [row(root, acp: true), row(child)]
        let linked = apply(rows, [child: [info(root)]])
        XCTAssertTrue(apply(rows, [child: [info(root)]], previous: linked, unavailable: [child])[1].cursorACPVerifiedChild)
        XCTAssertFalse(apply(rows, [child: [info(root)]], unavailable: [child])[1].cursorACPVerifiedChild)
        let moved = [rows[0], row(child, path: "/different/\(child).jsonl")]
        XCTAssertFalse(apply(moved, [child: [info(root)]], previous: linked, unavailable: [child])[1].cursorACPVerifiedChild)
    }

    func testSnapshotWithoutReferenceProofCannotActAsAnACPRoot() {
        var parent = row(root, acp: true)
        parent.cursorACPReferences = nil
        XCTAssertFalse(apply([parent, row(child)], [child: [info(root)]])[1].cursorACPVerifiedChild)
    }

    func testRuntimeProjectionEvidenceIsNotSerialized() throws {
        let linked = apply([row(root, acp: true), row(child)], [child: [info(root)]])
        let data = try JSONEncoder().encode(linked)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("cursorACPReferences"))
        XCTAssertFalse(json.contains("cursorACPVerifiedChild"))
        XCTAssertFalse(json.contains("cursorRelationshipBase"))
        let decoded = try JSONDecoder().decode([Session].self, from: data)
        XCTAssertFalse(apply(decoded, [child: [info(root)]])[1].cursorACPVerifiedChild,
            "cached parent strings cannot manufacture missing snapshot proof")
        XCTAssertNil(apply(decoded, [child: [info(root)]])[1].parentSessionID)
    }
}

import Foundation

/// Pure projection over admitted Cursor rows and explicit, bounded evidence.
/// No filesystem reads, heuristics, payload decoding, or persistent state.
enum CursorACPRelationshipResolver {
    private struct Candidate {
        let parent: String
        let root: String?
    }

    static func rawID(_ id: String) -> String? {
        let raw = id.hasPrefix("cursor-acp:") ? String(id.dropFirst("cursor-acp:".count)) : id
        return UUID(uuidString: raw)?.uuidString.lowercased()
    }

    static func transcriptChildPath(_ path: String) -> (path: String, child: String)? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard normalized == path else { return nil }
        let parts = normalized.split(separator: "/").map(String.init)
        guard let marker = parts.lastIndex(of: "agent-transcripts") else { return nil }
        let suffix = Array(parts.dropFirst(marker + 1))
        guard suffix.count == 3, suffix[1] == "subagents", suffix[2].hasSuffix(".jsonl"),
              let parent = UUID(uuidString: suffix[0]),
              let child = UUID(uuidString: String(suffix[2].dropLast(6))), parent != child else { return nil }
        return (normalized, child.uuidString.lowercased())
    }

    /// `eligiblePaths` contains only current, canonical discovered rows. A
    /// reference is an exact lookup key, never permission to open its target.
    static func apply(sessions: [Session],
                      metadata: CursorChatMetaReader.RelationshipScan,
                      eligiblePaths: Set<String>,
                      previous: [Session] = [],
                      unavailableParents: Set<String> = []) -> [Session] {
        let clean = sessions.map { $0.source == .cursor ? $0.removingCursorACPRelationship() : $0 }
        let cursor = clean.filter { $0.source == .cursor && eligiblePaths.contains($0.filePath) && rawID($0.id) != nil
            && ($0.surface != .acp || $0.cursorACPReferences != nil) }
        let groups = Dictionary(grouping: cursor, by: { rawID($0.id)! })
        var nodes: [String: Session] = [:]
        var ambiguous: Set<String> = []
        for (raw, rows) in groups {
            let acp = rows.filter { $0.surface == .acp && $0.id.hasPrefix("cursor-acp:") && $0.cursorACPReferences != nil }
            if acp.count == 1 { nodes[raw] = acp[0] }
            else if acp.isEmpty && rows.count == 1 { nodes[raw] = rows[0] }
            else { ambiguous.insert(raw) }
        }
        var paths: [String: Set<String>] = [:]
        for (raw, parent) in nodes where parent.surface == .acp {
            for reference in parent.cursorACPReferences ?? [] {
                guard let target = transcriptChildPath(reference), target.child != raw,
                      eligiblePaths.contains(target.path) else { continue }
                paths[target.path, default: []].insert(raw)
            }
        }

        var candidates: [String: Candidate] = [:]
        var rejected = ambiguous
        var unavailable = metadata.unavailableChildren
        for (raw, node) in nodes {
            var evidence = metadata.evidence(for: raw)
            if let snapshotEvidence = node.cursorSubagentEvidence {
                if metadata.evidence[raw] == nil { evidence = [snapshotEvidence] }
                else { evidence.append(snapshotEvidence) }
            }
            let pathParents = paths[node.filePath] ?? []
            if evidence.contains(.invalid) || pathParents.count > 1 {
                rejected.insert(raw); continue
            }
            if evidence.contains(.unavailable) { unavailable.insert(raw) }
            let infos = Set(evidence.compactMap { item -> CursorSubagentInfo? in
                if case .valid(let info) = item { return info }; return nil
            })
            guard infos.count <= 1 else { rejected.insert(raw); continue }
            if let info = infos.first {
                guard pathParents.isEmpty || pathParents == [info.parentAgentID] else {
                    rejected.insert(raw); continue
                }
                candidates[raw] = Candidate(parent: info.parentAgentID, root: info.rootParentAgentID)
            } else if evidence.contains(.unavailable) {
                // No prior complete metadata observation exists. A path must
                // not turn an unknown header into a positive association.
                rejected.insert(raw)
            } else if let parent = pathParents.first {
                candidates[raw] = Candidate(parent: parent, root: nil)
            }
        }

        // Resolve complete ancestry before publishing any edge. The limit is
        // defensive; an oversized/deep graph fails closed rather than recursing.
        var lineage: [String: [String]] = [:]
        func ancestry(_ raw: String, visiting: Set<String>) -> [String]? {
            if let cached = lineage[raw] { return cached }
            guard !Task.isCancelled, visiting.count < 256,
                  !visiting.contains(raw), !rejected.contains(raw), let node = nodes[raw] else { return nil }
            guard let candidate = candidates[raw] else {
                guard node.surface == .acp, node.parentSessionID == nil,
                      node.effectiveRelationshipKind == .root else { return nil }
                lineage[raw] = [raw]
                return [raw]
            }
            guard candidate.parent != raw, let parent = nodes[candidate.parent],
                  node.relationshipKind != .sideChat else { return nil }
            if let existing = node.parentSessionID,
               existing != parent.id && rawID(existing) != candidate.parent { return nil }
            var next = visiting
            next.insert(raw)
            guard let parentLineage = ancestry(candidate.parent, visiting: next) else { return nil }
            if let root = candidate.root {
                guard parentLineage.last == root, nodes[root]?.surface == .acp else { return nil }
            }
            let result = [raw] + parentLineage
            lineage[raw] = result
            return result
        }

        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return clean.map { row in
            guard row.source == .cursor, let raw = rawID(row.id),
                  let node = nodes[raw], node.id == row.id,
                  let candidate = candidates[raw], let parent = nodes[candidate.parent],
                  let chain = ancestry(raw, visiting: []) else { return row }
            if chain.contains(where: { unavailable.contains($0) || unavailableParents.contains($0) }) {
                guard let prior = old[row.id], prior.cursorACPVerifiedChild,
                      prior.filePath == row.filePath, prior.parentSessionID == parent.id else { return row }
            }
            return row.withCursorACPParent(parent.id)
        }
    }
}

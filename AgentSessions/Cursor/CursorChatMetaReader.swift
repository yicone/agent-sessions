import Foundation
import CryptoKit
import SQLite3

/// Metadata extracted from a Cursor chat SQLite database's meta table.
struct CursorSessionMeta {
    let agentId: String          // session UUID
    let name: String             // human-readable session name
    let createdAt: Date          // from epoch milliseconds
    let lastUsedModel: String    // "default" or model ID like "claude-4-sonnet"
    let mode: String             // "default"
    let workspaceHash: String    // MD5 of project path (parent directory name)
    let dbPath: String           // absolute path to the store.db file
    /// Bytes in the hex-encoded metadata value read from SQLite. This is the
    /// payload evidence used by the telemetry scan metric; it is not the size
    /// of the whole database file.
    let metadataBytes: UInt64
    /// Digest of the decoded JSON payload read from the same SQLite snapshot.
    /// Telemetry uses this to bind a scan to the metadata it actually consumed,
    /// rather than relying only on a pathname stat.
    let metadataFingerprint: String
    var subagentEvidence: CursorSubagentEvidence = .absent
}

/// Read-only metadata extraction from Cursor per-session chat SQLite databases.
///
/// Each session has its own store.db at `~/.cursor/chats/<workspaceHash>/<sessionUUID>/store.db`.
/// The meta table contains hex-encoded JSON with session name, timestamps, and model info.
/// The blobs table contains protobuf-encoded messages (deferred — not parsed here).
///
/// Opens databases per call using SQLITE_OPEN_READONLY to avoid WAL lock contention.
struct CursorChatMetaReader {

    struct RelationshipScan {
        var metadata: [CursorSessionMeta] = []
        var evidence: [String: [CursorSubagentEvidence]] = [:]
        var unavailableChildren: Set<String> = []
        var proofs: [String: SessionFileStat] = [:]
        var complete = true

        func evidence(for id: String) -> [CursorSubagentEvidence] {
            evidence[id] ?? [complete ? .absent : .unavailable]
        }

        /// An outage can retain a prior observation, but cannot authorize a new
        /// relationship. The resolver separately requires a prior verified edge.
        func retainingUnavailable(from prior: RelationshipScan?) -> RelationshipScan {
            guard let prior else { return self }
            var copy = self
            for (id, old) in prior.evidence {
                let current = evidence(for: id)
                if current.allSatisfy({ $0 == .unavailable }) {
                    if prior.metadata.contains(where: {
                        UUID(uuidString: $0.agentId)?.uuidString.lowercased() == id &&
                            !CursorChatMetaReader.safeRelationshipPath(URL(fileURLWithPath: $0.dbPath))
                    }) {
                        copy.evidence[id] = [.invalid]
                        continue
                    }
                    copy.evidence[id] = old
                    copy.unavailableChildren.insert(id)
                    // A DB-only verified child has no JSONL row to retain.
                    // Keep its old display metadata during the same outage.
                    if old.contains(where: { if case .valid = $0 { return true }; return false }),
                       !copy.metadata.contains(where: { UUID(uuidString: $0.agentId)?.uuidString.lowercased() == id }) {
                        copy.metadata.append(contentsOf: prior.metadata.filter {
                            UUID(uuidString: $0.agentId)?.uuidString.lowercased() == id
                        })
                    }
                }
            }
            return copy
        }

        var isCurrent: Bool {
            proofs.allSatisfy { path, proof in
                CursorChatMetaReader.relationshipFileProof(URL(fileURLWithPath: path)) == proof
            }
        }
    }

    /// One bounded read per discovered chat store. Invalid and unreadable
    /// headers remain observations; dropping them would enable path fallback.
    static func scanRelationshipMeta(customRoot: String?, candidateIDs: Set<String>? = nil) -> RelationshipScan {
        var scan = RelationshipScan()
        let root = CursorBackendDetector.chatsRoot(customRoot: customRoot)
        let fm = FileManager.default
        guard safeRelationshipPath(root) else { scan.complete = false; return scan }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            // A missing chats directory is authoritative only when its parent
            // can be read. Permission/I/O failures are not proof of absence.
            scan.complete = (try? fm.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)) != nil
            if let proof = relationshipFileProof(root.deletingLastPathComponent()) {
                scan.proofs[root.deletingLastPathComponent().path] = proof
            }
            return scan
        }
        guard isDirectory.boolValue,
              let workspaces = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
              let rootProof = relationshipFileProof(root) else {
            scan.complete = false; return scan
        }
        scan.proofs[root.path] = rootProof
        for workspace in workspaces where !workspace.lastPathComponent.hasPrefix(".") {
            guard safeRelationshipPath(workspace),
                  let entries = try? fm.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil),
                  let workspaceProof = relationshipFileProof(workspace) else {
                scan.complete = false; continue
            }
            scan.proofs[workspace.path] = workspaceProof
            for entry in entries {
                guard let uuid = UUID(uuidString: entry.lastPathComponent) else { continue }
                let id = uuid.uuidString.lowercased()
                if let candidateIDs, !candidateIDs.contains(id) { continue }
                let db = entry.appendingPathComponent("store.db")
                guard safeRelationshipPath(db) else {
                    scan.evidence[id, default: []].append(.invalid)
                    continue
                }
                guard !Task.isCancelled,
                      let before = relationshipFileProof(db) else {
                    if !Task.isCancelled,
                       let names = try? fm.contentsOfDirectory(atPath: entry.path),
                       !names.contains("store.db"), let proof = relationshipFileProof(entry) {
                        scan.evidence[id, default: []].append(.absent)
                        scan.proofs[entry.path] = proof
                        continue
                    }
                    scan.evidence[id, default: []].append(.unavailable)
                    scan.unavailableChildren.insert(id)
                    continue
                }
                let result = readMetaResult(dbPath: db.path, workspaceHash: workspace.lastPathComponent)
                guard before == relationshipFileProof(db) else {
                    scan.evidence[id, default: []].append(.unavailable)
                    scan.unavailableChildren.insert(id)
                    continue
                }
                scan.proofs[db.path] = before
                switch result {
                case .valid(let meta):
                    guard UUID(uuidString: meta.agentId) == uuid else {
                        scan.evidence[id, default: []].append(.invalid); continue
                    }
                    scan.metadata.append(meta)
                    scan.evidence[id, default: []].append(meta.subagentEvidence)
                case .invalid:
                    scan.evidence[id, default: []].append(.invalid)
                case .unavailable:
                    scan.evidence[id, default: []].append(.unavailable)
                    scan.unavailableChildren.insert(id)
                }
            }
        }
        if Task.isCancelled { scan.complete = false }
        return scan
    }

    static func safeRelationshipPath(_ url: URL) -> Bool {
        CursorBackendDetector.normalizedSystemAliasPath(url.path) ==
            CursorBackendDetector.normalizedSystemAliasPath(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    private static func relationshipFileProof(_ url: URL) -> SessionFileStat? {
        guard safeRelationshipPath(url), let proof = SessionFileStat.precise(from: url) else { return nil }
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let walProof = SessionFileStat.precise(from: wal)
        return SessionFileStat(mtime: proof.mtime, size: proof.size,
            fingerprint: "\(proof.fingerprint ?? ""):\(proof.changeTime ?? 0):wal:\(String(describing: walProof))")
    }

    static func subagentEvidence(in object: [String: Any]) -> CursorSubagentEvidence {
        guard let raw = object["subagentInfo"] else { return .absent }
        guard let info = raw as? [String: Any] else { return .invalid }
        func text(_ key: String) -> String? {
            guard let value = info[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let parent = text("parentAgentId").flatMap(UUID.init(uuidString:)),
              let root = text("rootParentAgentId").flatMap(UUID.init(uuidString:)),
              let call = text("toolCallId"), let type = text("typeName") else { return .invalid }
        return .valid(CursorSubagentInfo(parentAgentID: parent.uuidString.lowercased(),
            rootParentAgentID: root.uuidString.lowercased(), toolCallID: call, typeName: type))
    }

    /// Cursor's metadata value is a small session header. Keep malformed or
    /// unexpectedly large values from turning a cancellation into an unbounded
    /// String/Character/Data allocation.
    private static let maximumMetadataHexBytes = 1_048_576
    /// Leave a small amount of room for SQLite's string representation while
    /// enforcing the metadata bound before a TEXT value is materialized.
    private static let sqliteTextLengthLimit = maximumMetadataHexBytes + 4_096

    // MARK: - Public

    /// Returns metadata for all Cursor sessions found in the chats directory.
    static func listSessionMeta(customRoot: String?) -> [CursorSessionMeta] {
        let chatsRoot = CursorBackendDetector.chatsRoot(customRoot: customRoot)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: chatsRoot.path, isDirectory: &isDir), isDir.boolValue else { return [] }

        var results: [CursorSessionMeta] = []

        // Structure: chats/<workspaceHash>/<sessionUUID>/store.db
        guard let workspaceEnum = fm.enumerator(at: chatsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return [] }

        for case let workspaceURL as URL in workspaceEnum {
            var isDirCheck: ObjCBool = false
            guard fm.fileExists(atPath: workspaceURL.path, isDirectory: &isDirCheck), isDirCheck.boolValue else { continue }
            let workspaceHash = workspaceURL.lastPathComponent

            guard let sessionEnum = fm.enumerator(at: workspaceURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { continue }

            for case let sessionURL as URL in sessionEnum {
                var isSessionDir: ObjCBool = false
                guard fm.fileExists(atPath: sessionURL.path, isDirectory: &isSessionDir), isSessionDir.boolValue else { continue }
                let dbFile = sessionURL.appendingPathComponent("store.db")
                guard fm.fileExists(atPath: dbFile.path) else { continue }

                if let meta = readMeta(dbPath: dbFile.path, workspaceHash: workspaceHash) {
                    results.append(meta)
                }
            }
        }
        return results
    }

    /// Returns metadata for a single session database.
    static func sessionMeta(dbPath: String,
                            expectedAgentID: String? = nil) -> CursorSessionMeta? {
        // Extract workspace hash from path: .../chats/<hash>/<uuid>/store.db
        let url = URL(fileURLWithPath: dbPath)
        let sessionDir = url.deletingLastPathComponent()
        let workspaceDir = sessionDir.deletingLastPathComponent()
        let workspaceHash = workspaceDir.lastPathComponent
        guard let metadata = readMeta(dbPath: dbPath, workspaceHash: workspaceHash) else {
            return nil
        }
        if let expectedAgentID {
            let expected = expectedAgentID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expected.isEmpty, metadata.agentId == expected else { return nil }
        }
        return metadata
    }

    /// Resolve a workspace hash to a project path by checking known project directories.
    /// The workspace hash is MD5(absoluteProjectPath).
    static func resolveWorkspacePath(hash: String, knownProjectDirs: [String]) -> String? {
        for path in knownProjectDirs {
            let computed = md5String(path)
            if computed == hash {
                return path
            }
        }
        return nil
    }

    // MARK: - Internal

    private enum MetaReadResult {
        case valid(CursorSessionMeta)
        case invalid
        case unavailable
    }

    private static func failure(_ db: OpaquePointer?) -> MetaReadResult {
        switch sqlite3_errcode(db) {
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_SCHEMA, SQLITE_ERROR, SQLITE_TOOBIG:
            return .invalid
        default:
            return .unavailable
        }
    }

    private static func readMeta(dbPath: String, workspaceHash: String) -> CursorSessionMeta? {
        if case .valid(let meta) = readMetaResult(dbPath: dbPath, workspaceHash: workspaceHash) { return meta }
        return nil
    }

    private static func readMetaResult(dbPath: String, workspaceHash: String) -> MetaReadResult {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return .unavailable
        }
        defer { sqlite3_close(db) }

        // Apply the same bound at the SQLite connection level. The later
        // sqlite3_column_bytes check is still required, but by itself it can
        // run after SQLite has already materialized an oversized TEXT value.
        guard sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(sqliteTextLengthLimit)) > 0 else {
            return .invalid
        }

        // Meta table has key TEXT PRIMARY KEY, value TEXT.
        // The main metadata is stored at key "0" as hex-encoded JSON.
        var stmt: OpaquePointer?
        let sql = "SELECT value FROM meta WHERE key = '0' LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return failure(db) }
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else { return step == SQLITE_DONE ? .invalid : failure(db) }

        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return .invalid }
        let rawByteCount = Int(sqlite3_column_bytes(stmt, 0))
        guard rawByteCount > 0,
              rawByteCount <= maximumMetadataHexBytes,
              !Task.isCancelled else { return .invalid }
        let hexBytes = UnsafeBufferPointer(start: rawPtr, count: rawByteCount)
        let hexString = String(decoding: hexBytes, as: UTF8.self)

        // Decode hex → JSON bytes → parse
        guard let jsonData = dataFromHex(hexString) else { return .invalid }
        guard !Task.isCancelled else { return .invalid }
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return .invalid }
        guard !Task.isCancelled else { return .invalid }

        guard let agentId = obj["agentId"] as? String else { return .invalid }
        let name = obj["name"] as? String ?? ""
        let mode = obj["mode"] as? String ?? "default"
        let lastUsedModel = obj["lastUsedModel"] as? String ?? "default"

        var createdAt = Date.distantPast
        if let ts = obj["createdAt"] as? Int64, ts > 0 {
            createdAt = Date(timeIntervalSince1970: Double(ts) / 1000.0)
        } else if let ts = obj["createdAt"] as? Double, ts > 0 {
            createdAt = Date(timeIntervalSince1970: ts / 1000.0)
        }

        return .valid(CursorSessionMeta(
            agentId: agentId,
            name: name,
            createdAt: createdAt,
            lastUsedModel: lastUsedModel,
            mode: mode,
            workspaceHash: workspaceHash,
            dbPath: dbPath,
            metadataBytes: UInt64(rawByteCount),
            metadataFingerprint: SHA256.hash(data: jsonData).map { String(format: "%02x", $0) }.joined(),
            subagentEvidence: subagentEvidence(in: obj)
        ))
    }

    // MARK: - Hex Decoding

    private static func dataFromHex(_ hex: String) -> Data? {
        let bytes = hex.utf8
        guard bytes.count % 2 == 0 else { return nil }
        var data = Data(capacity: bytes.count / 2)
        var iterator = bytes.makeIterator()
        while let high = iterator.next() {
            guard let low = iterator.next(),
                  let highNibble = hexNibble(high),
                  let lowNibble = hexNibble(low),
                  !Task.isCancelled else { return nil }
            data.append((highNibble << 4) | lowNibble)
        }
        return data
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    // MARK: - MD5 Hashing

    /// Compute MD5 hash of a string, returning lowercase hex. Used to match workspace hashes.
    static func md5String(_ input: String) -> String {
        guard let data = input.data(using: .utf8) else { return "" }
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

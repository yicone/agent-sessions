import Foundation
import Combine
import SwiftUI

/// Session indexer for Cursor sessions (read-only, local storage).
///
/// Dual-backend: JSONL transcripts for messages + chat DB meta for session metadata.
/// Merges both sources by session UUID.
final class CursorSessionIndexer: ObservableObject, SessionIndexerProtocol, @unchecked Sendable {
    @Published private(set) var allSessions: [Session] = []
    @Published private(set) var sessions: [Session] = []
    @Published var isIndexing: Bool = false
    @Published var isProcessingTranscripts: Bool = false
    @Published var progressText: String = ""
    @Published var filesProcessed: Int = 0
    @Published var totalFiles: Int = 0
    @Published var indexingError: String? = nil
    @Published var hasEmptyDirectory: Bool = false
    @Published var launchPhase: LaunchPhase = .idle

    // Filters
    @Published var query: String = ""
    @Published var queryDraft: String = ""
    @Published var dateFrom: Date? = nil
    @Published var dateTo: Date? = nil
    @Published var selectedModel: String? = nil
    @Published var selectedKinds: Set<SessionEventKind> = Set(SessionEventKind.allCases)
    @Published var projectFilter: String? = nil
    @Published var isLoadingSession: Bool = false
    @Published var loadingSessionID: String? = nil

    // UI focus coordination
    @Published var activeSearchUI: SessionIndexer.ActiveSearchUI = .none

    // Transcript cache for accurate search
    private let transcriptCache = TranscriptCache()
    internal var searchTranscriptCache: TranscriptCache { transcriptCache }

    @AppStorage(PreferencesKey.Paths.cursorSessionsRootOverride) private var sessionsRootOverride: String = ""
    @AppStorage("HideZeroMessageSessions") private var hideZeroMessageSessionsPref: Bool = true {
        didSet { recomputeNow() }
    }
    @AppStorage("HideLowMessageSessions") private var hideLowMessageSessionsPref: Bool = true {
        didSet { recomputeNow() }
    }

    private var discovery: CursorSessionDiscovery
    private var lastOverride: String = ""
    private let progressThrottler = ProgressThrottler()
    private var cancellables = Set<AnyCancellable>()
    private var refreshToken = UUID()
    private var relationshipRevision = UUID()
    private var relationshipMetadata: CursorChatMetaReader.RelationshipScan?
    private var reloadingSessionIDs: Set<String> = []
    private let reloadLock = NSLock()
    private var lastFullReloadFileStatsBySessionID: [String: SessionFileStat] = [:]

    /// The configured string may change while the physical Cursor authority
    /// remains the same (macOS exposes `/tmp` as `/private/tmp`, for example).
    /// Projection invalidation must follow the normalized authority, not the
    /// spelling stored in UserDefaults.
    static func normalizedCursorAuthorityPath(for override: String) -> String {
        CursorBackendDetector.normalizedSystemAliasPath(
            CursorBackendDetector.cursorRoot(customRoot: override.isEmpty ? nil : override).path
        )
    }

    private static func normalizedCursorPath(_ url: URL) -> String {
        CursorBackendDetector.normalizedSystemAliasPath(url.path)
    }

    init() {
        let initial = UserDefaults.standard.string(forKey: PreferencesKey.Paths.cursorSessionsRootOverride) ?? ""
        self.discovery = CursorSessionDiscovery(customRoot: initial.isEmpty ? nil : initial)
        self.lastOverride = initial

        let inputs = Publishers.CombineLatest4(
            $query.removeDuplicates(),
            $dateFrom.removeDuplicates(by: OptionalDateEquality.eq),
            $dateTo.removeDuplicates(by: OptionalDateEquality.eq),
            $selectedModel.removeDuplicates()
        )
        Publishers.CombineLatest3(inputs, $selectedKinds.removeDuplicates(), $allSessions)
            .receive(on: FeatureFlags.backgroundIngestQueue)
            .map { [weak self] input, kinds, all -> [Session] in
                let (q, from, to, model) = input
                let filters = Filters(query: q,
                                      dateFrom: from,
                                      dateTo: to,
                                      model: model,
                                      kinds: kinds,
                                      repoName: self?.projectFilter,
                                      pathContains: nil)
                var results = FilterEngine.filterSessions(all,
                                                          filters: filters,
                                                          transcriptCache: self?.transcriptCache,
                                                          allowTranscriptGeneration: !FeatureFlags.filterUsesCachedTranscriptOnly)
                if self?.hideZeroMessageSessionsPref ?? true { results = results.filter { $0.messageCount > 0 || CursorSessionIndexer.isDBOnlySession($0) } }
                if self?.hideLowMessageSessionsPref ?? true { results = results.filter { $0.messageCount == 0 || $0.messageCount > 2 || CursorSessionIndexer.isDBOnlySession($0) } }
                return results
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] results in
                self?.sessions = results
            }
            .store(in: &cancellables)
    }

    var canAccessRootDirectory: Bool {
        let fm = FileManager.default
        let projects = discovery.sessionsRoot()
        let chats = discovery.chatsRoot()
        let acp = discovery.acpSessionsRoot()
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: projects.path, isDirectory: &isDir), isDir.boolValue { return true }
        var isDirACP: ObjCBool = false
        if fm.fileExists(atPath: acp.path, isDirectory: &isDirACP), isDirACP.boolValue { return true }
        var isDir2: ObjCBool = false
        return fm.fileExists(atPath: chats.path, isDirectory: &isDir2) && isDir2.boolValue
    }

    func refresh(mode: IndexRefreshMode = .incremental,
                 trigger: IndexRefreshTrigger = .manual,
                 executionProfile: IndexRefreshExecutionProfile = .interactive) {
        if !AgentEnablement.isEnabled(.cursor) { return }

        // Update discovery if override changed. ACP rows belong to the root
        // that produced their paths; an explicit root transition must not
        // carry those rows into the new authority.
        let current = UserDefaults.standard.string(forKey: PreferencesKey.Paths.cursorSessionsRootOverride) ?? ""
        let overrideChanged = Self.normalizedCursorAuthorityPath(for: current) !=
            Self.normalizedCursorAuthorityPath(for: lastOverride)
        if current != lastOverride {
            discovery = CursorSessionDiscovery(customRoot: current.isEmpty ? nil : current)
            lastOverride = current
        }

        #if DEBUG
        print("\n🟤 CURSOR INDEXING START: projects=\(discovery.sessionsRoot().path) mode=\(mode) trigger=\(trigger.rawValue)")
        #endif
        LaunchProfiler.log("Cursor.refresh: start (mode=\(mode), trigger=\(trigger.rawValue))")

        let token = UUID()
        refreshToken = token
        launchPhase = .hydrating
        isIndexing = true
        isProcessingTranscripts = false
        progressText = "Scanning…"
        filesProcessed = 0
        totalFiles = 0
        indexingError = nil
        hasEmptyDirectory = false

        let requestedPriority: TaskPriority = executionProfile.deferNonCriticalWork ? .utility : .userInitiated
        let prio: TaskPriority = FeatureFlags.lowerQoSForBackgroundIngest ? .utility : requestedPriority
        let capturedCustomRoot = current.isEmpty ? nil : current
        let currentACPRoot = Self.normalizedCursorPath(discovery.acpSessionsRoot())
        let priorRelationshipSessions = overrideChanged ? [] : allSessions
        let priorRelationshipMetadata = overrideChanged ? nil : relationshipMetadata
        let capturedDiscovery = self.discovery
        let capturedAuthority = Self.normalizedCursorAuthorityPath(for: current)
        let capturedRootIdentity = capturedDiscovery.acpSessionsRootIdentity()
        let priorACPSessions = overrideChanged
            ? []
            : allSessions.filter { session in
                guard session.surface == .acp else { return false }
                let path = Self.normalizedCursorPath(URL(fileURLWithPath: session.filePath))
                return path == currentACPRoot || path.hasPrefix(currentACPRoot + "/")
            }

        Task.detached(priority: prio) { [weak self, token] in
            guard let self else { return }

            // Step 1: Discover and parse JSONL transcripts
            let config = SessionIndexingEngine.ScanConfig(
                source: .cursor,
                discoverFiles: { self.discovery.discoverSessionFiles() },
                parseLightweight: { CursorSessionParser.parseFile(at: $0) },
                shouldThrottleProgress: FeatureFlags.throttleIndexingUIUpdates,
                throttler: self.progressThrottler,
                shouldContinue: { self.refreshToken == token },
                // ACP rows are reconciled below before archive-only fallbacks
                // are merged. Otherwise a saved ACP placeholder can claim the
                // namespaced ID and shadow a live store.
                shouldMergeArchives: false,
                workerCount: executionProfile.workerCount,
                sliceSize: executionProfile.sliceSize,
                interSliceYieldNanoseconds: executionProfile.interSliceYieldNanoseconds,
                onProgress: { processed, total in
                    guard self.refreshToken == token else { return }
                    self.totalFiles = total
                    self.filesProcessed = processed
                    self.hasEmptyDirectory = (total == 0)
                    if processed > 0 {
                        self.progressText = "Indexed \(processed)/\(total)"
                    }
                    if self.launchPhase == .hydrating { self.launchPhase = .scanning }
                }
            )

            let scanResult = await SessionIndexingEngine.hydrateOrScan(config: config)
            var transcriptSessions = scanResult.sessions

            // Step 2: Read chat DB metadata
            let relationshipScan = CursorChatMetaReader.scanRelationshipMeta(customRoot: capturedCustomRoot)
                .retainingUnavailable(from: priorRelationshipMetadata)
            let metaList = relationshipScan.metadata
            let metaByID = Dictionary(metaList.map { ($0.agentId, $0) }, uniquingKeysWith: { a, _ in a })

            // Step 3: Collect known project paths for workspace hash resolution
            let projectPaths = self.collectKnownProjectPaths()

            // Step 4: Merge — enrich transcript sessions with DB metadata
            for i in transcriptSessions.indices {
                let session = transcriptSessions[i]
                if let meta = metaByID[session.id] {
                    transcriptSessions[i] = Self.enrichSession(session, with: meta, knownProjectPaths: projectPaths)
                }
            }

            // Step 5: Add DB-only sessions (no transcript)
            let transcriptIDs = Set(transcriptSessions.map(\.id))
            for meta in metaList where !transcriptIDs.contains(meta.agentId) {
                let dbOnlySession = Self.sessionFromMeta(meta, knownProjectPaths: projectPaths)
                transcriptSessions.append(dbOnlySession)
            }

            // ACP persistence is a separate graph and uses namespaced IDs. An
            // indeterminate root read is not authority to delete the previous
            // ACP projection, while a successfully read empty root is authoritative.
            var unavailableParents: Set<String> = []
            if let acpDBs = capturedDiscovery.discoverACPSessionDBs() {
                var existingIDs = Set(transcriptSessions.map(\.id))
                for db in acpDBs {
                    switch CursorACPStoreReader.parseWithAuthorityResult(at: db) {
                    case .valid(let session, _):
                        if !existingIDs.contains(session.id) {
                            transcriptSessions.append(session)
                            existingIDs.insert(session.id)
                        }
                    case .unavailable:
                        if let prior = priorACPSessions.first(where: {
                            URL(fileURLWithPath: $0.filePath).standardizedFileURL.path == db.standardizedFileURL.path
                        }), !existingIDs.contains(prior.id) {
                            // Discovery proved the store still exists, but a transient
                            // SQLite/I/O failure did not prove that its old projection
                            // should be deleted. Preserve it until a later parse succeeds.
                            transcriptSessions.append(prior)
                            unavailableParents.insert(prior.id)
                            existingIDs.insert(prior.id)
                        }
                    case .invalid:
                        // Deterministically invalid persisted data must not keep
                        // its stale live projection alive or shadow a validated
                        // pinned archive fallback.
                        continue
                    }
                }
            } else {
                let existingIDs = Set(transcriptSessions.map(\.id))
                transcriptSessions.append(contentsOf: priorACPSessions.filter { !existingIDs.contains($0.id) })
                unavailableParents.formUnion(priorACPSessions.map(\.id))
            }

            // Sort live Cursor surfaces first, then add archive-only fallbacks.
            // A live ACP store must retain authority over the same namespaced ID.
            let sortedLive = transcriptSessions.sorted { $0.modifiedAt > $1.modifiedAt }
            let sorted = SessionArchiveManager.shared.mergePinnedArchiveFallbacks(into: sortedLive,
                                                                                   source: .cursor)

            let projection = Self.relationshipProjection(
                sessions: sorted, customRoot: capturedCustomRoot, metadata: relationshipScan,
                previous: priorRelationshipSessions, unavailableParents: unavailableParents)
            await MainActor.run {
                guard self.refreshToken == token else { return }
                let configured = UserDefaults.standard.string(forKey: PreferencesKey.Paths.cursorSessionsRootOverride) ?? ""
                guard Self.normalizedCursorAuthorityPath(for: configured) == capturedAuthority,
                      capturedDiscovery.acpSessionsRootIdentity() == capturedRootIdentity,
                      projection.isCurrent else {
                    self.isIndexing = false
                    self.launchPhase = .ready
                    return
                }
                self.relationshipMetadata = projection.metadata
                self.relationshipRevision = UUID()
                self.allSessions = projection.sessions
                self.isIndexing = false
                self.filesProcessed = self.totalFiles
                self.progressText = "Ready"
                self.launchPhase = .ready
            }
        }
    }

    func applySearch() {
        query = queryDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        recomputeNow()
    }

    func recomputeNow() {
        let filters = Filters(query: query,
                              dateFrom: dateFrom,
                              dateTo: dateTo,
                              model: selectedModel,
                              kinds: selectedKinds,
                              repoName: projectFilter,
                              pathContains: nil)
        var results = FilterEngine.filterSessions(allSessions,
                                                  filters: filters,
                                                  transcriptCache: transcriptCache,
                                                  allowTranscriptGeneration: !FeatureFlags.filterUsesCachedTranscriptOnly)
        // Exempt DB-only Cursor sessions (no transcript) from zero/low-message filters
        // so they remain visible when transcripts are absent.
        if hideZeroMessageSessionsPref { results = results.filter { $0.messageCount > 0 || Self.isDBOnlySession($0) } }
        if hideLowMessageSessionsPref { results = results.filter { $0.messageCount == 0 || $0.messageCount > 2 || Self.isDBOnlySession($0) } }
        Task { @MainActor [weak self] in
            self?.sessions = results
        }
    }

    func updateSession(_ updated: Session) {
        relationshipRevision = UUID()
        if let idx = allSessions.firstIndex(where: { $0.id == updated.id }) {
            allSessions[idx] = updated
        }
        let filters: TranscriptFilters = .current(showTimestamps: false, showMeta: false)
        let transcript = SessionTranscriptBuilder.buildPlainTerminalTranscript(session: updated, filters: filters, mode: .normal)
        transcriptCache.set(updated.id, transcript: transcript)
    }

    enum ReloadReason: String {
        case selection
        case focusedSessionMonitor
        case manualRefresh
    }

    func reloadSession(id: String,
                       force: Bool = false,
                       reason: ReloadReason = .selection) {
        reloadLock.lock()
        if reloadingSessionIDs.contains(id) {
            reloadLock.unlock()
            return
        }
        reloadingSessionIDs.insert(id)
        reloadLock.unlock()

        let reloadSnapshot: (session: Session?, refreshToken: UUID, sessions: [Session], metadata: CursorChatMetaReader.RelationshipScan?, relationshipRevision: UUID) = {
            if Thread.isMainThread {
                return (self.allSessions.first(where: { $0.id == id }), self.refreshToken, self.allSessions, self.relationshipMetadata, self.relationshipRevision)
            }
            var session: Session?
            var token = UUID()
            var rows: [Session] = []
            var metadata: CursorChatMetaReader.RelationshipScan?
            var revision = UUID()
            DispatchQueue.main.sync {
                session = self.allSessions.first(where: { $0.id == id })
                token = self.refreshToken
                rows = self.allSessions
                metadata = self.relationshipMetadata
                revision = self.relationshipRevision
            }
            return (session, token, rows, metadata, revision)
        }()
        let existingSnapshot = reloadSnapshot.session
        let reloadRefreshToken = reloadSnapshot.refreshToken

        let ioQueue = FeatureFlags.backgroundIngestQueue
        ioQueue.async {
            defer {
                self.reloadLock.lock()
                self.reloadingSessionIDs.remove(id)
                self.reloadLock.unlock()
            }

            guard let existing = existingSnapshot else { return }
            let hasLoadedEvents = !existing.events.isEmpty
            if hasLoadedEvents && !force { return }

            let url = URL(fileURLWithPath: existing.filePath)
            let isACP = existing.surface == .acp || CursorACPStoreReader.isACPStore(url)
            var isArchivedACP = isACP && existing.surface == .acp &&
                SessionArchiveManager.shared.isArchivedPrimary(session: existing)
            let originatedFromLiveACP = isACP && !isArchivedACP
            let reloadACPRootIdentity: String? = {
                guard originatedFromLiveACP else { return nil }
                let currentOverride = UserDefaults.standard.string(
                    forKey: PreferencesKey.Paths.cursorSessionsRootOverride
                ) ?? ""
                let configuredDiscovery = CursorSessionDiscovery(
                    customRoot: currentOverride.isEmpty ? nil : currentOverride
                )
                // Bind the reload to the configured root that actually owns
                // the row captured above. `self.discovery` may already have
                // advanced to a replacement root while its refresh is still
                // publishing, so its root token alone is not sufficient.
                guard Self.isCursorACPPath(url, under: configuredDiscovery.acpSessionsRoot()) else {
                    return nil
                }
                return configuredDiscovery.acpSessionsRootIdentity()
            }()
            let isChat = !isACP && url.lastPathComponent == "store.db"
            guard (isACP || isChat || existing.filePath.lowercased().hasSuffix(".jsonl")),
                  FileManager.default.fileExists(atPath: existing.filePath) else { return }

            let preParseStat = Self.fileStat(for: url, isACP: isACP)
            self.reloadLock.lock()
            let lastReloadStat = self.lastFullReloadFileStatsBySessionID[id]
            self.reloadLock.unlock()

            if force,
               reason != .manualRefresh,
               hasLoadedEvents,
               !reloadSnapshot.sessions.contains(where: { $0.cursorACPVerifiedChild }),
               let preParseStat,
               let lastReloadStat,
               preParseStat == lastReloadStat {
                return
            }

            let shouldSurfaceLoadingState = reason == .manualRefresh || !hasLoadedEvents
            if shouldSurfaceLoadingState {
                Task { @MainActor [weak self] in
                    self?.isLoadingSession = true
                    self?.loadingSessionID = id
                }
            }

            let parsed: Session?
            let parsedAuthorityStat: SessionFileStat?
            let invalidLiveACP: Bool
            if isACP {
                if isArchivedACP {
                    // Archive-only fallbacks are already descriptor-bound by
                    // the archive parser. The live authority API deliberately
                    // rejects archived paths, so do not route an archive row
                    // through that live-only classification.
                    parsed = CursorACPStoreReader.parse(at: url)
                    parsedAuthorityStat = nil
                    invalidLiveACP = false
                } else {
                    switch CursorACPStoreReader.parseWithAuthorityResult(at: url) {
                    case .valid(let session, let logicalStat):
                        parsed = session
                        parsedAuthorityStat = logicalStat
                        invalidLiveACP = false
                    case .invalid:
                        // A deterministic live-store rejection must fall back
                        // immediately to a complete pinned archive, matching
                        // full refresh behavior. The archive parser is used so
                        // the fallback does not re-enter live-only authority.
                        if let fallback = SessionArchiveManager.shared
                            .mergePinnedArchiveFallbacks(into: [], source: .cursor)
                            .first(where: { $0.id == id }),
                           let parsedFallback = CursorACPStoreReader.parse(
                            at: URL(fileURLWithPath: fallback.filePath)
                           ) {
                            parsed = parsedFallback
                            parsedAuthorityStat = nil
                            isArchivedACP = true
                            invalidLiveACP = false
                        } else {
                            parsed = nil
                            parsedAuthorityStat = nil
                            invalidLiveACP = true
                        }
                    case .unavailable:
                        parsed = nil
                        parsedAuthorityStat = nil
                        invalidLiveACP = false
                    }
                }
            } else if isChat {
                if let meta = CursorChatMetaReader.sessionMeta(dbPath: url.path, expectedAgentID: id) {
                    parsed = Self.sessionFromMeta(meta, knownProjectPaths: existing.cwd.map { [$0] } ?? [])
                } else {
                    parsed = nil
                }
                parsedAuthorityStat = nil
                invalidLiveACP = false
            } else {
                parsed = CursorSessionParser.parseFileFull(at: url, forcedID: id)
                parsedAuthorityStat = nil
                invalidLiveACP = false
            }
            // ACP freshness is anchored to the descriptor-bound snapshot that
            // produced `parsedAuthorityStat`. A live pathname stat is only a
            // post-parse churn check; it is never recorded as the stat for the
            // parsed session.
            let postParseStat = Self.fileStat(for: url, isACP: isACP)
            self.reloadLock.lock()
            if isACP,
               let parsedAuthorityStat,
               parsedAuthorityStat == postParseStat {
                self.lastFullReloadFileStatsBySessionID[id] = parsedAuthorityStat
            } else if !isACP, parsed != nil, let preParseStat, preParseStat == postParseStat {
                self.lastFullReloadFileStatsBySessionID[id] = postParseStat
            } else {
                self.lastFullReloadFileStatsBySessionID.removeValue(forKey: id)
            }
            self.reloadLock.unlock()
            if preParseStat != postParseStat {
                #if DEBUG
                print("ℹ️ Cursor file changed during reload; next monitor tick will retry")
                #endif
            }
            // A reload that began from a live ACP row remains bound to live
            // authority even when an invalid store is hydrated from its pinned
            // archive fallback. For a fallback, the pre-parse logical stat is
            // the only authority token available from the rejected live read.
            let publicationAuthorityStat = originatedFromLiveACP
                ? (parsedAuthorityStat ?? preParseStat)
                : nil
            let liveAuthorityStable = !originatedFromLiveACP ||
                (publicationAuthorityStat != nil && publicationAuthorityStat == postParseStat)

            let relationshipRoot = UserDefaults.standard.string(forKey: PreferencesKey.Paths.cursorSessionsRootOverride) ?? ""
            let relationshipDiscovery = CursorSessionDiscovery(customRoot: relationshipRoot.isEmpty ? nil : relationshipRoot)
            let relationshipRootIdentity = relationshipDiscovery.acpSessionsRootIdentity()
            let candidateIDs = Set(reloadSnapshot.sessions.filter { $0.source == .cursor }
                .compactMap { CursorACPRelationshipResolver.rawID($0.id) })
            let freshMetadata = CursorChatMetaReader.scanRelationshipMeta(customRoot: relationshipRoot.isEmpty ? nil : relationshipRoot,
                candidateIDs: candidateIDs)
                .retainingUnavailable(from: reloadSnapshot.metadata)
            var graphRows = reloadSnapshot.sessions
            if let parsed, let index = graphRows.firstIndex(where: { $0.id == id }) { graphRows[index] = parsed }
            if invalidLiveACP { graphRows.removeAll { $0.id == id } }
            // Revalidate all parent authorities, not only the selected child.
            // Parent deletion/invalidity must revoke every dependent edge.
            var unavailableParents: Set<String> = []
            let currentParentPaths = relationshipDiscovery.discoverACPSessionDBs()
            let pinnedParents = SessionArchiveManager.shared.mergePinnedArchiveFallbacks(into: [], source: .cursor)
            func archiveFallback(_ id: String) -> Session? {
                guard let fallback = pinnedParents.first(where: { $0.id == id }) else { return nil }
                return CursorACPStoreReader.parse(at: URL(fileURLWithPath: fallback.filePath))
            }
            graphRows = graphRows.compactMap { row in
                guard row.surface == .acp else { return row }
                let parentURL = URL(fileURLWithPath: row.filePath)
                if SessionArchiveManager.shared.isArchivedPrimary(session: row) {
                    return CursorACPStoreReader.parse(at: parentURL)
                }
                guard let currentParentPaths else {
                    unavailableParents.insert(row.id)
                    return row
                }
                guard currentParentPaths.contains(where: {
                    Self.normalizedCursorPath($0) == Self.normalizedCursorPath(parentURL)
                }) else { return archiveFallback(row.id) }
                switch CursorACPStoreReader.parseWithAuthorityResult(at: parentURL) {
                case .valid(let fresh, _): return fresh
                case .invalid: return archiveFallback(row.id)
                case .unavailable:
                    unavailableParents.insert(row.id)
                    return row
                }
            }
            let relationshipProjection = Self.relationshipProjection(
                sessions: graphRows, customRoot: relationshipRoot.isEmpty ? nil : relationshipRoot,
                metadata: freshMetadata, previous: reloadSnapshot.sessions,
                unavailableParents: unavailableParents)

            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if shouldSurfaceLoadingState, self.loadingSessionID == id {
                        self.isLoadingSession = false
                        self.loadingSessionID = nil
                    }
                }

                // A focused reload may outlive a refresh or configured-root
                // transition. The refresh token rejects work started before a
                // newer refresh, while the row provenance check below rejects
                // the ordering where the new refresh has changed discovery but
                // has not yet replaced the old row.
                guard self.refreshToken == reloadRefreshToken,
                      self.relationshipRevision == reloadSnapshot.relationshipRevision,
                      Self.normalizedCursorAuthorityPath(for: UserDefaults.standard.string(forKey: PreferencesKey.Paths.cursorSessionsRootOverride) ?? "") == Self.normalizedCursorAuthorityPath(for: relationshipRoot),
                      relationshipDiscovery.acpSessionsRootIdentity() == relationshipRootIdentity,
                      relationshipProjection.isCurrent else {
                    self.recomputeNow()
                    return
                }

                // Rebind the current root and compare its identity immediately
                // before publication, so an old root can never overwrite a
                // row produced by the new authority. A live path that cannot
                // be rebound is indeterminate and is likewise not publishable.
                if originatedFromLiveACP {
                    let currentOverride = UserDefaults.standard.string(
                        forKey: PreferencesKey.Paths.cursorSessionsRootOverride
                    ) ?? ""
                    let currentDiscovery = CursorSessionDiscovery(
                        customRoot: currentOverride.isEmpty ? nil : currentOverride
                    )
                    let currentRoot = currentDiscovery.acpSessionsRoot()
                    let currentRootIdentity = currentDiscovery.acpSessionsRootIdentity()
                    let currentAuthorityStat = Self.fileStat(for: url, isACP: true)
                    guard let reloadACPRootIdentity,
                          currentRootIdentity == reloadACPRootIdentity,
                          Self.isCursorACPPath(url, under: currentRoot),
                          liveAuthorityStable,
                          let publicationAuthorityStat,
                          currentAuthorityStat == publicationAuthorityStat else {
                        self.recomputeNow()
                        return
                    }
                }

                guard let currentIndex = self.allSessions.firstIndex(where: { $0.id == id }) else {
                    self.recomputeNow()
                    return
                }
                let current = self.allSessions[currentIndex]
                guard current.source == existing.source,
                      current.surface == existing.surface,
                      current.filePath == existing.filePath else {
                    // A refresh may have published a newer row with the same
                    // namespaced id. Never let this reload merge its stale
                    // snapshot into that replacement.
                    self.recomputeNow()
                    return
                }

                guard let parsed else {
                    if invalidLiveACP {
                        self.allSessions.removeAll { $0.id == id && $0.surface == .acp }
                    }
                    self.allSessions = Self.copyRelationships(from: relationshipProjection.sessions, to: self.allSessions)
                    self.relationshipMetadata = relationshipProjection.metadata
                    self.relationshipRevision = UUID()
                    self.recomputeNow()
                    return
                }
                let parsedMetadataWins = isACP
                let currentTitleIsParsedMetadata = current.customTitle == current.lightweightTitle
                let originalRelationship = current.removingCursorACPRelationship()
                var merged = Session(
                    id: parsed.id,
                    source: parsed.source,
                    startTime: parsed.startTime ?? current.startTime,
                    endTime: parsed.endTime ?? current.endTime,
                    model: parsed.model ?? current.model,
                    filePath: parsed.filePath,
                    fileSizeBytes: parsed.fileSizeBytes ?? current.fileSizeBytes,
                    eventCount: max(current.eventCount, parsed.nonMetaCount),
                    events: parsed.events,
                    cwd: parsedMetadataWins ? parsed.cwd : (current.lightweightCwd ?? parsed.cwd),
                    repoName: parsedMetadataWins ? parsed.repoName : current.repoName,
                    lightweightTitle: parsedMetadataWins ? parsed.lightweightTitle : (current.lightweightTitle ?? parsed.lightweightTitle),
                    lightweightCommands: current.lightweightCommands ?? parsed.lightweightCommands,
                    isHousekeeping: parsed.isHousekeeping || current.isHousekeeping,
                    codexInternalSessionIDHint: parsed.codexInternalSessionIDHint ?? current.codexInternalSessionIDHint,
                    parentSessionID: parsed.parentSessionID ?? originalRelationship.parentSessionID,
                    subagentType: parsed.subagentType ?? originalRelationship.subagentType,
                    relationshipKind: parsed.relationshipKind ?? originalRelationship.relationshipKind,
                    customTitle: parsedMetadataWins && currentTitleIsParsedMetadata
                        ? parsed.customTitle
                        : (current.customTitle ?? parsed.customTitle),
                    codexOriginator: parsed.codexOriginator ?? current.codexOriginator,
                    codexSource: parsed.codexSource ?? current.codexSource,
                    codexSurface: parsed.codexSurface ?? current.codexSurface,
                    originator: parsed.originator ?? current.originator,
                    originSource: parsed.originSource ?? current.originSource,
                    surface: parsed.surface ?? current.surface,
                    reasoningEffort: parsed.reasoningEffort ?? current.reasoningEffort,
                    deletedAt: parsed.deletedAt ?? current.deletedAt
                )
                merged.sourceSearchHasOmissions = parsed.sourceSearchHasOmissions
                merged.cursorACPReferences = parsed.cursorACPReferences
                merged.cursorSubagentEvidence = parsed.cursorSubagentEvidence
                merged.sourceFileStat = parsed.sourceFileStat
                merged.sourceStorageIdentity = parsed.sourceStorageIdentity ?? current.sourceStorageIdentity
                merged.sourceStorageRevision = parsed.sourceStorageRevision ?? current.sourceStorageRevision
                merged.sourceStorageDatabaseVersion = parsed.sourceStorageDatabaseVersion ?? current.sourceStorageDatabaseVersion
                merged.sourcePreviewDigest = parsed.sourcePreviewDigest ?? current.sourcePreviewDigest
                merged.isFavorite = current.isFavorite
                var rows = self.allSessions
                rows[currentIndex] = merged
                self.relationshipMetadata = relationshipProjection.metadata
                self.relationshipRevision = UUID()
                self.allSessions = Self.copyRelationships(from: relationshipProjection.sessions, to: rows)

                let filters: TranscriptFilters = .current(showTimestamps: false, showMeta: false)
                let published = self.allSessions.first(where: { $0.id == merged.id }) ?? merged
                let transcript = SessionTranscriptBuilder.buildPlainTerminalTranscript(session: published, filters: filters, mode: .normal)
                self.transcriptCache.set(merged.id, transcript: transcript)
                self.recomputeNow()
            }
        }
    }

#if DEBUG
    func installSessionsForReloadTesting(_ sessions: [Session]) {
        allSessions = sessions
    }
#endif

    // MARK: - Merge Helpers

    private struct RelationshipProjection {
        let sessions: [Session]
        let metadata: CursorChatMetaReader.RelationshipScan
        let fileProofs: [String: SessionFileStat]
        let parentProofs: [String: SessionFileStat]

        var isCurrent: Bool {
            metadata.isCurrent && fileProofs.allSatisfy { path, proof in
                CursorChatMetaReader.safeRelationshipPath(URL(fileURLWithPath: path)) &&
                    SessionFileStat.precise(from: URL(fileURLWithPath: path)) == proof
            } && parentProofs.allSatisfy { path, proof in
                CursorACPStoreReader.logicalFileStat(at: URL(fileURLWithPath: path)) == proof
            }
        }
    }

    private static func relationshipProjection(
        sessions: [Session], customRoot: String?,
        metadata: CursorChatMetaReader.RelationshipScan,
        previous: [Session], unavailableParents: Set<String>
    ) -> RelationshipProjection {
        let discovery = CursorSessionDiscovery(customRoot: customRoot)
        let roots = [discovery.sessionsRoot(), discovery.chatsRoot(), discovery.acpSessionsRoot()]
            .map { CursorBackendDetector.normalizedSystemAliasPath($0.path) + "/" }
        var fileProofs: [String: SessionFileStat] = [:]
        var parentProofs: [String: SessionFileStat] = [:]
        var eligible: Set<String> = []
        var rows = sessions
        for index in rows.indices {
            var row = rows[index]
            guard row.source == .cursor, let raw = CursorACPRelationshipResolver.rawID(row.id) else { continue }
            let url = URL(fileURLWithPath: row.filePath)
            let path = CursorBackendDetector.normalizedSystemAliasPath(url.path)
            let archive = row.surface == .acp && SessionArchiveManager.shared.isArchivedPrimary(session: row)
            guard discovery.isConfiguredRootCanonical(),
                  archive || roots.contains(where: { path.hasPrefix($0) }) else { continue }
            if row.surface == .acp, unavailableParents.contains(row.id), row.cursorACPReferences != nil {
                // The upstream authority contract preserves a prior projection
                // across an indeterminate root/store read. It cannot create a
                // new edge: the resolver requires the same prior verified edge.
                eligible.insert(row.filePath)
                continue
            }
            guard
                  CursorChatMetaReader.safeRelationshipPath(url),
                  let proof = SessionFileStat.precise(from: url) else { continue }
            if row.surface == .acp {
                if row.cursorACPReferences == nil, archive,
                   let hydrated = CursorACPStoreReader.parse(at: url) {
                    row.cursorACPReferences = hydrated.cursorACPReferences
                    row.cursorSubagentEvidence = hydrated.cursorSubagentEvidence
                    row.sourceFileStat = hydrated.sourceFileStat
                    row.sourceSearchHasOmissions = hydrated.sourceSearchHasOmissions
                    rows[index] = row
                }
                guard row.cursorACPReferences != nil else { continue }
                if !unavailableParents.contains(row.id), let stat = row.sourceFileStat {
                    parentProofs[row.filePath] = stat
                }
            } else {
                let pathID = url.lastPathComponent == "store.db"
                    ? url.deletingLastPathComponent().lastPathComponent
                    : url.deletingPathExtension().lastPathComponent
                guard UUID(uuidString: pathID)?.uuidString.lowercased() == raw else { continue }
            }
            eligible.insert(row.filePath)
            fileProofs[row.filePath] = proof
        }
        let unavailable = Set(unavailableParents.compactMap(CursorACPRelationshipResolver.rawID))
        return RelationshipProjection(sessions: CursorACPRelationshipResolver.apply(
            sessions: rows, metadata: metadata, eligiblePaths: eligible,
            previous: previous, unavailableParents: unavailable),
            metadata: metadata, fileProofs: fileProofs, parentProofs: parentProofs)
    }

    private static func copyRelationships(from projection: [Session], to rows: [Session]) -> [Session] {
        let verified = Dictionary(projection.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.map { row in
            guard row.source == .cursor else { return row }
            let base = row.removingCursorACPRelationship()
            if let edge = verified[row.id], edge.cursorACPVerifiedChild, let parent = edge.parentSessionID {
                return base.withCursorACPParent(parent)
            }
            return base
        }
    }

    /// Enrich a transcript-parsed session with chat DB metadata.
    private static func enrichSession(_ session: Session, with meta: CursorSessionMeta, knownProjectPaths: [String]) -> Session {
        let model: String?
        if meta.lastUsedModel != "default" && !meta.lastUsedModel.isEmpty {
            model = meta.lastUsedModel
        } else {
            model = session.model
        }

        let cwd = session.cwd ?? resolveWorkspaceCWD(hash: meta.workspaceHash, knownPaths: knownProjectPaths)

        return Session(
            id: session.id,
            source: .cursor,
            startTime: meta.createdAt,
            endTime: session.endTime,
            model: model,
            filePath: session.filePath,
            fileSizeBytes: session.fileSizeBytes,
            eventCount: session.eventCount,
            events: session.events,
            cwd: cwd,
            repoName: session.repoName,
            lightweightTitle: session.lightweightTitle,
            lightweightCommands: session.lightweightCommands,
            parentSessionID: session.parentSessionID,
            subagentType: session.subagentType,
            customTitle: meta.name.isEmpty ? nil : meta.name
        )
    }

    /// Create a metadata-only session from chat DB meta (no transcript available).
    private static func sessionFromMeta(_ meta: CursorSessionMeta, knownProjectPaths: [String]) -> Session {
        let cwd = resolveWorkspaceCWD(hash: meta.workspaceHash, knownPaths: knownProjectPaths)
        let repoName = cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent }

        // Use the store.db file modification time as endTime so sorting reflects last activity
        let dbMtime: Date? = {
            let attrs = try? FileManager.default.attributesOfItem(atPath: meta.dbPath)
            return attrs?[.modificationDate] as? Date
        }()

        return Session(
            id: meta.agentId,
            source: .cursor,
            startTime: meta.createdAt,
            endTime: dbMtime ?? meta.createdAt,
            model: meta.lastUsedModel == "default" ? nil : meta.lastUsedModel,
            filePath: meta.dbPath,
            fileSizeBytes: nil,
            eventCount: 0,
            events: [],
            cwd: cwd,
            repoName: repoName,
            lightweightTitle: nil,
            customTitle: meta.name.isEmpty ? nil : meta.name
        )
    }

    /// Resolve workspace hash to a project path using known transcript project directories.
    private static func resolveWorkspaceCWD(hash: String, knownPaths: [String]) -> String? {
        return CursorChatMetaReader.resolveWorkspacePath(hash: hash, knownProjectDirs: knownPaths)
    }

    /// Collect project paths from the transcript projects directory.
    private func collectKnownProjectPaths() -> [String] {
        let projectsRoot = discovery.sessionsRoot()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: projectsRoot.path, isDirectory: &isDir), isDir.boolValue else { return [] }

        var paths: [String] = []
        guard let enumerator = fm.enumerator(at: projectsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return [] }

        for case let url as URL in enumerator {
            var isDirCheck: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirCheck), isDirCheck.boolValue else { continue }
            let dirName = url.lastPathComponent
            if dirName == "empty-window" { continue }
            // Try to resolve the encoded directory name to a real path
            if let cwd = CursorSessionParser.inferCWD(fromProjectDirName: dirName) {
                paths.append(cwd)
            }
        }
        return paths
    }

    /// Returns true if the session is a DB-metadata-only Cursor session (no transcript file).
    ///
    /// Detection: Cursor transcript sessions have `.jsonl` file paths; DB-only sessions point
    /// at the chat `store.db`. We check for the absence of `.jsonl` rather than the presence
    /// of a specific DB filename, so this survives if Cursor renames the database file.
    static func isDBOnlySession(_ session: Session) -> Bool {
        session.source == .cursor
            && session.surface != .acp
            && session.events.isEmpty
            && !session.filePath.hasSuffix(".jsonl")
    }

    private static func fileStat(for url: URL, isACP: Bool = false) -> SessionFileStat? {
        if isACP, let stat = CursorACPStoreReader.logicalFileStat(at: url) {
            return stat
        }
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate else {
            return nil
        }
        let size = Int64(values.fileSize ?? 0)
        return SessionFileStat(mtime: Int64(modified.timeIntervalSince1970), size: size)
    }

    private static func isCursorACPPath(_ url: URL, under root: URL) -> Bool {
        let rootPath = normalizedCursorPath(root.standardizedFileURL)
        let candidatePath = normalizedCursorPath(url.standardizedFileURL)
        return candidatePath.hasPrefix(rootPath + "/")
    }
}

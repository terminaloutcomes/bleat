import AVFoundation
import BleatCore
import Observation

#if os(iOS)
    import UIKit
#endif

enum PlaybackState: Equatable, Sendable {
    case idle
    case preparing
    case ready
    case buffering
    case playing
    case paused
    case ended
    case failed(AppFailure)
}

enum PlaybackPlayOutcome: Equatable, Sendable {
    case requested
    case superseded
    case unavailable
    case failed(AppFailure)
    case selectionResume(PlaybackRemoteCommandOutcome)
}

struct PlaybackRuntimeSnapshotForTesting {
    let generation: UInt64
    let playerIdentity: ObjectIdentifier?
    let queuedItemIdentities: [ObjectIdentifier]
    let itemStatus: AVPlayerItem.Status?
    let timeControlStatus: AVPlayer.TimeControlStatus?
    let playerRate: Float
    let wholeBookPosition: Double
    let nativeWholeBookPosition: Double?
    let duration: Double
}

struct RetainedPlaybackIdentity: Equatable, Sendable {
    let accountID: AccountID
    let libraryID: LibraryID
}

enum PlaybackTranscriptNavigationPosition: Equatable, Sendable {
    case active(Double)
    case saved(Double)
    case server(Double)

    var wholeBookTime: Double {
        switch self {
        case .active(let time), .saved(let time), .server(let time):
            time
        }
    }
}

extension PlaybackState {
    var diagnosticState: DiagnosticState {
        switch self {
        case .idle:
            .idle
        case .preparing:
            .preparing
        case .ready:
            .ready
        case .buffering:
            .buffering
        case .playing:
            .playing
        case .paused:
            .paused
        case .ended:
            .ended
        case .failed:
            .failed
        }
    }
}

enum PlaybackSyncState: Equatable, Sendable {
    case idle
    case syncing
    case failed
}

enum BookmarkState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case saving
    case failed(AppFailure)
}

enum PlaybackSleepTimer: Equatable, Sendable {
    case duration(ContinuousClock.Instant)
    case endOfChapter(PlaybackChapter)
}

enum PlaybackMediaServicesResetIntent: Equatable, Sendable {
    case play
    case pause

    static func decide(for state: PlaybackState) -> Self? {
        switch state {
        case .playing, .buffering:
            .play
        case .ready, .paused:
            .pause
        case .idle, .preparing, .ended, .failed:
            nil
        }
    }
}

struct PlaybackPositionConflict: Equatable, Sendable {
    let localTime: Double
    let serverTime: Double
}

enum PlaybackObservationDecision: Equatable, Sendable {
    case buffering
    case playing
    case paused

    static func decide(
        isPlaybackRequested: Bool,
        itemStatus: AVPlayerItem.Status,
        timeControlStatus: AVPlayer.TimeControlStatus,
        hasConfirmedAdvance: Bool
    ) -> Self {
        guard isPlaybackRequested else {
            return .paused
        }
        guard itemStatus == .readyToPlay,
            timeControlStatus == .playing,
            hasConfirmedAdvance
        else {
            return .buffering
        }
        return .playing
    }
}

enum PlaybackSeekContinuation: Equatable, Sendable {
    case resume
    case remainPaused

    static func decide(
        isPlaybackRequested: Bool,
        state: PlaybackState
    ) -> Self {
        if isPlaybackRequested {
            return .resume
        }
        switch state {
        case .playing, .buffering:
            // AVPlayer callbacks can lag the user's transport action. Keep
            // an active player active even if its intent flag has just reset.
            return .resume
        case .idle, .preparing, .ready, .paused, .ended, .failed:
            return .remainPaused
        }
    }
}

enum PlaybackChapterIndexResolver {
    static func resolve(
        chapters: [PlaybackChapter],
        wholeBookTime: Double
    ) -> Int? {
        chapters.lastIndex {
            $0.start <= wholeBookTime
                && wholeBookTime < max($0.end, $0.start)
        }
            ?? chapters.lastIndex {
                $0.start <= wholeBookTime
            }
    }
}

enum PlaybackWatchdogDecision: Equatable, Sendable {
    case none
    case showBuffering
    case recover

    static let bufferingDelay: TimeInterval = 2
    static let recoveryDelay: TimeInterval = 12

    static func decide(
        isPlaybackRequested: Bool,
        lastConfirmedAdvanceAt: TimeInterval?,
        now: TimeInterval
    ) -> Self {
        guard isPlaybackRequested, let lastConfirmedAdvanceAt else {
            return .none
        }
        let elapsed = now - lastConfirmedAdvanceAt
        if elapsed >= recoveryDelay {
            return .recover
        }
        if elapsed >= bufferingDelay {
            return .showBuffering
        }
        return .none
    }
}

enum PlaybackRecoverySeekError: Error, Equatable, Sendable {
    case timedOut
    case interrupted

    func diagnosticCode(replacementSession: Bool) -> DiagnosticFailureCode {
        switch (self, replacementSession) {
        case (.timedOut, false): .playbackRecoveryRebuildSeekTimedOut
        case (.interrupted, false): .playbackRecoveryRebuildSeekInterrupted
        case (.timedOut, true): .playbackRecoveryReplacementSeekTimedOut
        case (.interrupted, true): .playbackRecoveryReplacementSeekInterrupted
        }
    }
}

@MainActor
struct PlaybackRecoverySeek {
    typealias Completion = @Sendable (Bool) -> Void
    typealias Start =
        @MainActor @Sendable (AVPlayer, Double, @escaping Completion) -> Void

    private let start: Start
    private let deadline: @MainActor @Sendable () async throws -> Void

    init(
        start: @escaping Start = { player, seconds, completion in
            player.seek(
                to: CMTime(seconds: seconds, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero,
                completionHandler: completion
            )
        },
        deadline: @escaping @MainActor @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(8))
        }
    ) {
        self.start = start
        self.deadline = deadline
    }

    func seek(_ player: AVPlayer, to seconds: Double) async throws {
        let gate = CompletionGate()
        // Cancellation and timeout settle the bridge itself. Racing an
        // unchecked native callback in a task group would still await it.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                gate.continuation = continuation
                gate.timer = Task { @MainActor [weak gate, deadline] in
                    do {
                        try await deadline()
                    } catch {
                        return
                    }
                    gate?.resolve(.failure(PlaybackRecoverySeekError.timedOut))
                }
                let completion: Completion = { [weak gate] finished in
                    Task { @MainActor in
                        if finished {
                            gate?.resolve(.success(()))
                        } else {
                            gate?.resolve(
                                .failure(PlaybackRecoverySeekError.interrupted))
                        }
                    }
                }
                start(player, seconds, completion)
            }
        } onCancel: {
            Task { @MainActor in
                gate.resolve(.failure(CancellationError()))
            }
        }
        try Task.checkCancellation()
    }

    @MainActor
    private final class CompletionGate {
        var continuation: CheckedContinuation<Void, any Error>?
        var timer: Task<Void, Never>?

        func resolve(_ result: Result<Void, any Error>) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            continuation.resume(with: result)
        }
    }
}

enum PlaybackRecoveryFault: Equatable, Sendable {
    case decoderFailure
    case missingSession
    case stalled
    case itemFailure
    case localEndpointFailure(URL)
}

enum PlaybackRecoveryAction: Equatable, Sendable {
    case rebuildCurrentSource
    case reopenSession(PlaybackPreference)
    case fallbackFromLocal(URL)
    case fail
}

struct PlaybackRecoveryPolicy: Equatable, Sendable {
    static let sustainedPlaybackDelay: TimeInterval = 10

    private(set) var rebuiltCurrentSource = false
    private(set) var reopenedSession = false
    private(set) var forcedTranscode = false
    private(set) var attemptedEndpointFallback = false

    mutating func action(
        for fault: PlaybackRecoveryFault,
        isStreaming: Bool,
        isTranscoded: Bool
    ) -> PlaybackRecoveryAction {
        switch fault {
        case .localEndpointFailure(let url):
            guard isStreaming, !attemptedEndpointFallback else {
                return .fail
            }
            attemptedEndpointFallback = true
            reopenedSession = true
            return .fallbackFromLocal(url)
        case .decoderFailure:
            guard isStreaming, !isTranscoded, !forcedTranscode else {
                return .fail
            }
            forcedTranscode = true
            return .reopenSession(.transcode)
        case .missingSession:
            guard isStreaming, !reopenedSession else {
                return .fail
            }
            reopenedSession = true
            return .reopenSession(.automatic)
        case .stalled, .itemFailure:
            if !rebuiltCurrentSource {
                rebuiltCurrentSource = true
                return .rebuildCurrentSource
            }
            guard isStreaming, !reopenedSession else {
                return .fail
            }
            reopenedSession = true
            return .reopenSession(.automatic)
        }
    }

    mutating func sustainedPlaybackConfirmed() {
        rebuiltCurrentSource = false
    }
}

enum PlaybackItemFailureClassifier {
    static func classify(
        error: Error?,
        errorLogStatusCodes: [Int]
    ) -> PlaybackRecoveryFault {
        if errorLogStatusCodes.contains(404)
            || containsHTTPStatus(404, in: error)
        {
            return .missingSession
        }
        if containsDecoderFailure(in: error) {
            return .decoderFailure
        }
        return .itemFailure
    }

    private static func containsHTTPStatus(
        _ statusCode: Int,
        in error: Error?
    ) -> Bool {
        errorChain(startingAt: error).contains { error in
            return error.code == statusCode
                && error.domain == NSURLErrorDomain
        }
    }

    private static func containsDecoderFailure(
        in error: Error?
    ) -> Bool {
        let decoderCodes: Set<Int> = [
            AVError.Code.decodeFailed.rawValue,
            AVError.Code.decoderNotFound.rawValue,
            AVError.Code.decoderTemporarilyUnavailable.rawValue,
            AVError.Code.fileFormatNotRecognized.rawValue,
            AVError.Code.fileFailedToParse.rawValue,
            AVError.Code.undecodableMediaData.rawValue,
            AVError.Code.invalidSourceMedia.rawValue,
        ]
        return errorChain(startingAt: error).contains { error in
            error.domain == AVFoundationErrorDomain
                && decoderCodes.contains(error.code)
        }
    }

    private static func errorChain(
        startingAt error: Error?
    ) -> [NSError] {
        var errors: [NSError] = []
        var current = error as NSError?
        while let error = current, errors.count < 8 {
            errors.append(error)
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return errors
    }
}

private struct AutomaticDownloadSignal: Equatable {
    let chapterID: Int?
    let fileIndex: Int?
}

enum AutomaticDownloadBandwidthDecision: Equatable {
    case reserveForPlayback
    case allowAutomaticDownloads
}

struct AutomaticDownloadPlaybackGate {
    static let stablePlaybackDelay: TimeInterval = 10

    private var stablePlaybackStartedAt: TimeInterval?

    mutating func decision(
        isPlayingIntent: Bool,
        timeControlStatus: AVPlayer.TimeControlStatus,
        now: TimeInterval
    ) -> AutomaticDownloadBandwidthDecision {
        guard isPlayingIntent else {
            stablePlaybackStartedAt = nil
            return .allowAutomaticDownloads
        }
        guard timeControlStatus == .playing else {
            stablePlaybackStartedAt = nil
            return .reserveForPlayback
        }
        if stablePlaybackStartedAt == nil {
            stablePlaybackStartedAt = now
        }
        guard
            let stablePlaybackStartedAt,
            now - stablePlaybackStartedAt
                >= Self.stablePlaybackDelay
        else {
            return .reserveForPlayback
        }
        return .allowAutomaticDownloads
    }
}

private enum CachedStreamingPreparation {
    case ready(AppPlaybackPreparation)
    case failed(AppFailure)
}

enum CachedContinuationPhase: Equatable {
    case inactive
    case preparing
    case waitingForPreparation
    case prepared
    case activating
    case failed
}

private struct CachedContinuationOperation: Equatable {
    let id: UUID
    let generation: UInt64
    var requestedTime: Double?
    var resumePlayback: Bool
}

private struct PlaybackProgressSyncOperation {
    let id = UUID()
    let task: Task<Void, Never>
}

private struct ActivePlaybackSessionClose {
    let id = UUID()
    let accountID: AccountID
    let sessionID: PlaybackSessionID
    let task: Task<Result<Void, AppServiceError>, Never>
}

@MainActor
@Observable
final class PlaybackModel {
    private let service: any AppServicing
    private let diagnostics: any DiagnosticRecording
    private let remoteTelemetryTracer: any RemoteTelemetryTracing
    private let positionStore: PlaybackPositionStore
    private let localSessionStore: LocalPlaybackSessionStore
    private let bookmarkMutationStore: BookmarkMutationStore
    private let preferencesStore: PlaybackPreferencesStore
    private let nowPlayingCoordinator: NowPlayingCoordinator
    private let audioSession: PlaybackAudioSession
    private var requestedPlayTask: Task<Void, Never>?
    private var requestedPlayID: UUID?
    private(set) var audioSessionFailure: AudioSessionFailure?
    private let queuePlanning:
        @MainActor @Sendable (
            AppPlaybackPreparation,
            Double
        ) throws -> AppPlaybackQueuePlan
    private let recoverySeek: PlaybackRecoverySeek
    private var generation: UInt64 = 0
    private var isAccountSwitchShutdownInProgress = false
    private var player: AVQueuePlayer?
    private var timeObserver: Any?
    private var timeControlStatusObserver: NSKeyValueObservation?
    private var playerStatusObserver: NSKeyValueObservation?
    private var currentItemObserver: NSKeyValueObservation?
    private var currentItemStatusObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var currentItemObservers: [NSObjectProtocol] = []
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var offsetsByItem: [ObjectIdentifier: Double] = [:]
    private var seekingPlayerID: ObjectIdentifier?
    private var activeAccount: ServerAccount?
    private var localAccountID: AccountID?
    private var preparingAccountID: AccountID?
    private var preparation: AppPlaybackPreparation? {
        didSet {
            activeSessionClose = nil
        }
    }
    private var activeSessionClose: ActivePlaybackSessionClose?
    private var progressSyncOperation: PlaybackProgressSyncOperation?
    private var retainedRetryIdentity: RetainedPlaybackIdentity?
    private var localPlaybackSession: LocalPlaybackSession?
    private var sleepTask: Task<Void, Never>?
    private var playbackWatchdogTask: Task<Void, Never>?
    private var playbackRecoveryTask: Task<Void, Never>?
    private var statisticsRecordingTask: Task<Void, Never>?
    private var localSessionSyncInProgress = false
    private var cachedStreamingPreparationTask: Task<Void, Never>?
    private var cachedStreamingPreparationGeneration: UInt64 = 0
    private var cachedStreamingPreparation: CachedStreamingPreparation?
    private var cachedStreamingRetryAttempted = false
    private var cachedContinuationTimeoutTask: Task<Void, Never>?
    private var awaitingCachedContinuation = false
    private var cachedContinuationShouldResume = true
    private var cachedContinuationOperation: CachedContinuationOperation?
    private var automaticCachedPlaybackWindow: AutomaticCachedPlaybackWindow?
    private var pausedAt: Date?
    private var resumeAfterInterruption = false
    private var lastAttemptedSyncTime: Double = 0
    private var lastPersistedTime: Double = 0
    private var activeDownloadDetail: LibraryBookDetail?
    private var localBookDetail: LibraryBookDetail?
    private var lastAutomaticDownloadSignal: AutomaticDownloadSignal?
    private var automaticDownloadPlaybackGate =
        AutomaticDownloadPlaybackGate()
    private var automaticDownloadBandwidthDecision:
        AutomaticDownloadBandwidthDecision?
    private var playbackRequested = false
    private var hasConfirmedPlaybackAdvance = false
    private var lastObservedWholeBookTime: Double?
    private var lastConfirmedAdvanceAt: TimeInterval?
    private var stablePlaybackStartedAt: TimeInterval?
    private var playbackRecoveryPolicy = PlaybackRecoveryPolicy()
    private var pendingPlaybackStartSpan: RemoteTelemetrySpan?
    private let monotonicNow: @MainActor @Sendable () -> TimeInterval
    @ObservationIgnored
    private var automaticDownloadHandler:
        (@MainActor @Sendable (AutomaticDownloadActivity) async -> Void)?
    @ObservationIgnored
    private var automaticCachedWindowResolver:
        (
            @MainActor @Sendable (
                AccountID,
                LibraryItemID,
                Double
            ) async -> AutomaticCachedPlaybackWindow?
        )?
    @ObservationIgnored
    private var automaticCachePinReleaser:
        (@MainActor @Sendable (AutomaticCachePin?) -> Void)?

    var isDismissingMiniPlayer = false
    private(set) var state: PlaybackState = .idle
    private(set) var syncState: PlaybackSyncState = .idle
    private(set) var itemID: LibraryItemID?
    private(set) var title = ""
    private(set) var author = ""
    private(set) var narrator = ""
    private(set) var coverURL: URL?
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var rate: Float = 1
    private(set) var sleepTimer: PlaybackSleepTimer?
    private(set) var resumeRewind: ResumeRewind
    private(set) var skipBackwardInterval: PlaybackSkipInterval
    private(set) var skipForwardInterval: PlaybackSkipInterval
    private(set) var previousCommandAction: HeadphoneCommandAction
    private(set) var nextCommandAction: HeadphoneCommandAction
    private(set) var bookmarks: [AudioBookmark] = []
    private(set) var pendingBookmarkMutations: [QueuedBookmarkMutation] = []
    private(set) var bookmarkState: BookmarkState = .idle
    private(set) var positionConflict: PlaybackPositionConflict?

    var runtimeSnapshotForTesting: PlaybackRuntimeSnapshotForTesting {
        PlaybackRuntimeSnapshotForTesting(
            generation: generation,
            playerIdentity: player.map(ObjectIdentifier.init),
            queuedItemIdentities: player?.items().map(ObjectIdentifier.init)
                ?? [],
            itemStatus: player?.currentItem?.status,
            timeControlStatus: player?.timeControlStatus,
            playerRate: player?.rate ?? 0,
            wholeBookPosition: currentTime,
            nativeWholeBookPosition: (player?.currentItem).flatMap { item in
                guard let offset = offsetsByItem[ObjectIdentifier(item)] else {
                    return nil
                }
                let seconds = item.currentTime().seconds
                return seconds.isFinite ? offset + seconds : nil
            },
            duration: duration
        )
    }

    var canSyncBookmarks: Bool {
        activeAccount != nil
    }

    var accountID: AccountID? {
        preparingAccountID ?? localAccountID ?? activeAccount?.id
            ?? retainedRetryIdentity?.accountID
    }

    var preparedBookDetail: LibraryBookDetail? {
        activeDownloadDetail ?? localBookDetail
    }

    var libraryID: LibraryID? {
        activeDownloadDetail?.libraryID ?? localPlaybackSession?.libraryID
            ?? retainedRetryIdentity?.libraryID
            ?? resumeSelection?.book.libraryID
    }

    var hasActiveBook: Bool {
        guard itemID != nil else {
            return false
        }
        return switch state {
        case .idle, .ended:
            false
        case .preparing, .ready, .playing, .paused, .buffering:
            true
        case .failed:
            preparation != nil || retainedRetryIdentity != nil
        }
    }

    var showsMiniPlayer: Bool {
        switch state {
        case .idle, .ended:
            false
        case .failed:
            hasActiveBook
        case .preparing, .ready, .playing, .paused, .buffering:
            true
        }
    }

    var canReusePreparedPlayback: Bool {
        state != .idle && state != .ended && !isPlaybackFailed
    }

    func retainFailedBookForRetry(
        accountID: AccountID,
        libraryID: LibraryID
    ) {
        retainedRetryIdentity = RetainedPlaybackIdentity(
            accountID: accountID,
            libraryID: libraryID
        )
    }

    func clearRetainedFailedBook() {
        retainedRetryIdentity = nil
    }

    func isPrepared(
        accountID: AccountID,
        itemID: LibraryItemID
    ) -> Bool {
        preparation != nil
            && self.accountID == accountID
            && self.itemID == itemID
    }

    func transcriptNavigationPosition(
        accountID: AccountID,
        itemID: LibraryItemID,
        serverProgress: (accountID: AccountID, progress: LibraryBookProgress)? =
            nil
    ) -> PlaybackTranscriptNavigationPosition? {
        if isPrepared(accountID: accountID, itemID: itemID) {
            return .active(currentTime)
        }
        if let saved = positionStore.position(
            accountID: accountID, itemID: itemID)
        {
            return .saved(saved)
        }
        guard let serverProgress,
            serverProgress.accountID == accountID,
            serverProgress.progress.libraryItemID == itemID
        else {
            return nil
        }
        return .server(serverProgress.progress.currentTime)
    }

    var isPlaying: Bool {
        state == .playing
    }

    var artworkNetworkAvailable = true {
        didSet {
            guard artworkNetworkAvailable != oldValue else { return }
            updateNowPlaying()
        }
    }

    var coverLoadPolicy: BookCoverLoadPolicy {
        hasActiveBook && artworkNetworkAvailable ? .allowNetwork : .cacheOnly
    }

    func refreshCover(for account: ServerAccount, detail: LibraryBookDetail) {
        guard accountID == account.id, itemID == detail.id, hasActiveBook,
            let url = BookCoverURL.make(
                server: account.server,
                itemID: detail.id,
                updatedAtMilliseconds: detail.updatedAtMilliseconds,
                width: 600,
                height: 600
            ),
            var components = URLComponents(
                url: url, resolvingAgainstBaseURL: false)
        else { return }
        // A successful upload may retain the server's previous item timestamp.
        components.queryItems =
            (components.queryItems ?? []) + [
                URLQueryItem(name: "revision", value: UUID().uuidString)
            ]
        guard let refreshedURL = components.url else { return }
        coverURL = refreshedURL
        updateNowPlaying()
    }

    var cachedContinuationPhase: CachedContinuationPhase {
        if cachedContinuationOperation != nil {
            return .activating
        }
        switch cachedStreamingPreparation {
        case .ready:
            return .prepared
        case .failed:
            return .failed
        case nil:
            if cachedStreamingPreparationTask != nil {
                return awaitingCachedContinuation
                    ? .waitingForPreparation
                    : .preparing
            }
            return .inactive
        }
    }

    var isPlaybackRequested: Bool {
        playbackRequested
    }

    var canSetEndOfChapterSleepTimer: Bool {
        currentSleepChapter != nil
    }

    var chapters: [PlaybackChapter] {
        preparation?.chapters ?? []
    }

    var audioFiles: [AppPlaybackTrack] {
        guard case .direct(let tracks) = preparation?.source else {
            return []
        }
        return tracks
    }

    var currentAudioFileIndex: Int? {
        audioFiles.lastIndex {
            $0.startOffset <= currentTime
        }
    }

    var currentChapterIndex: Int? {
        PlaybackChapterIndexResolver.resolve(
            chapters: chapters,
            wholeBookTime: currentTime
        )
    }

    var currentChapter: PlaybackChapter? {
        guard let currentChapterIndex else {
            return nil
        }
        return chapters[currentChapterIndex]
    }

    var canMoveToPreviousChapter: Bool {
        !chapters.isEmpty && currentTime > 1
    }

    var canMoveToNextChapter: Bool {
        chapters.contains {
            $0.start > currentTime + 1
        }
    }

    @ObservationIgnored private let ownedLocalState: ModelLocalState

    init(
        service: any AppServicing,
        positionStore: PlaybackPositionStore? = nil,
        localSessionStore: LocalPlaybackSessionStore? = nil,
        bookmarkMutationStore: BookmarkMutationStore? = nil,
        preferencesStore: PlaybackPreferencesStore? = nil,
        nowPlayingCoordinator: NowPlayingCoordinator? = nil,
        audioSession: PlaybackAudioSession = .system,
        queuePlanning:
            @escaping @MainActor @Sendable (
                AppPlaybackPreparation,
                Double
            ) throws -> AppPlaybackQueuePlan = {
                try AppPlaybackQueuePlanner.make(
                    preparation: $0,
                    wholeBookTime: $1
                )
            },
        recoverySeek: PlaybackRecoverySeek = PlaybackRecoverySeek(),
        monotonicNow:
            @escaping @MainActor @Sendable () -> TimeInterval = {
                ProcessInfo.processInfo.systemUptime
            },
        diagnostics: any DiagnosticRecording =
            SystemDiagnosticRecorder.shared,
        remoteTelemetryTracer: any RemoteTelemetryTracing =
            InactiveRemoteTelemetryTracer()
    ) {
        let localState = ModelLocalState()
        ownedLocalState = localState
        let positionStore = positionStore ?? localState.positionStore()
        let localSessionStore = localSessionStore ?? localState.sessionStore()
        let bookmarkMutationStore =
            bookmarkMutationStore ?? localState.bookmarkStore()
        let preferencesStore = preferencesStore ?? localState.preferencesStore()
        let nowPlayingCoordinator =
            nowPlayingCoordinator
            ?? NowPlayingCoordinator(
                registersRemoteCommands: ModelLocalState.registersRemoteCommands
            )
        let skipBackwardInterval = preferencesStore.skipBackward()
        let skipForwardInterval = preferencesStore.skipForward()
        let previousCommandAction = preferencesStore.previousCommandAction()
        let nextCommandAction = preferencesStore.nextCommandAction()
        self.service = service
        self.diagnostics = diagnostics
        self.remoteTelemetryTracer = remoteTelemetryTracer
        self.positionStore = positionStore
        self.localSessionStore = localSessionStore
        self.bookmarkMutationStore = bookmarkMutationStore
        self.preferencesStore = preferencesStore
        self.nowPlayingCoordinator = nowPlayingCoordinator
        self.audioSession = audioSession
        self.queuePlanning = queuePlanning
        self.recoverySeek = recoverySeek
        self.monotonicNow = monotonicNow
        rate = preferencesStore.playbackRate()
        resumeRewind = preferencesStore.resumeRewind()
        self.skipBackwardInterval = skipBackwardInterval
        self.skipForwardInterval = skipForwardInterval
        self.previousCommandAction = previousCommandAction
        self.nextCommandAction = nextCommandAction
        nowPlayingCoordinator.setCommandHandler {
            [weak self] command in
            self?.handleRemoteCommand(command) ?? .unavailable
        }
        updateRemoteSkipIntervals()
        observeAudioSession()
    }

    func setAutomaticDownloadHandler(
        _ handler:
            @escaping @MainActor @Sendable (
                AutomaticDownloadActivity
            ) async -> Void
    ) {
        automaticDownloadHandler = handler
    }

    func setAutomaticCachedPlaybackHandlers(
        resolve:
            @escaping @MainActor @Sendable (
                AccountID,
                LibraryItemID,
                Double
            ) async -> AutomaticCachedPlaybackWindow?,
        release:
            @escaping @MainActor @Sendable (AutomaticCachePin?) -> Void
    ) {
        automaticCachedWindowResolver = resolve
        automaticCachePinReleaser = release
    }

    func preferredDownloadedStartTime(
        detail: LibraryBookDetail,
        accountID: AccountID,
        initialTime: Double?
    ) -> Double {
        if let initialTime {
            return min(max(initialTime, 0), detail.duration)
        }
        let saved = positionStore.position(
            accountID: accountID,
            itemID: detail.id
        )
        switch DownloadedPositionReconciler.decide(
            savedPosition: saved,
            baseline: detail.progress,
            remote: nil,
            duration: detail.duration
        ) {
        case .conflict(let localTime, _), .local(let localTime):
            return localTime
        case .server(let serverTime):
            return serverTime
        }
    }

    private func record(_ event: DiagnosticEvent) {
        Task {
            await diagnostics.record(event)
        }
    }

    func start(
        detail: LibraryBookDetail,
        account: ServerAccount,
        initialTime: Double? = nil
    ) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let operationGeneration = generation
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .playbackPreparation,
            source: .streamed
        )
        var telemetryOutcome = RemoteTelemetryOutcome.cancelled
        defer { telemetrySpan.end(telemetryOutcome) }
        await diagnostics.record(
            .started(.openPlayback, category: .playback)
        )
        guard !Task.isCancelled, generation == operationGeneration else {
            return
        }
        let availability = BookActionAvailability(
            user: account.user,
            detail: detail
        )
        guard availability.visibleActions.contains(.play) else {
            let failure = AppFailure(.openPlayback, .permissionDenied)
            state = .failed(failure)
            telemetryOutcome = failure.remoteTelemetryOutcome
            await diagnostics.record(
                .failed(
                    .openPlayback,
                    category: .playback,
                    failureCode: .permissionDenied
                )
            )
            return
        }

        playbackRequested = false
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        player?.pause()
        await syncProgress()
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        await finishStatisticsSession()
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        await closeActiveSession()
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        notifyAutomaticDownloadBandwidthReleased()
        resetPlayer()
        releaseAutomaticCachedPlaybackWindow()
        resetCachedStreamingContinuation()
        activeAccount = nil
        localAccountID = nil
        preparingAccountID = account.id
        preparation = nil
        activeDownloadDetail = nil
        localBookDetail = nil
        lastAutomaticDownloadSignal = nil
        automaticDownloadPlaybackGate =
            AutomaticDownloadPlaybackGate()
        automaticDownloadBandwidthDecision = nil
        resetPlaybackRecoveryState()
        localPlaybackSession = nil
        setSleepTimer(minutes: nil)
        pausedAt = nil
        resumeSelection = nil
        state = .preparing
        await diagnostics.record(
            .transition(
                category: .playback,
                from: .idle,
                to: .preparing
            )
        )
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        itemID = detail.id
        title = detail.title
        author = detail.authors.map(\.name).joined(separator: ", ")
        narrator = detail.narrators.joined(separator: ", ")
        coverURL = BookCoverURL.make(
            server: account.server,
            itemID: detail.id,
            updatedAtMilliseconds: detail.updatedAtMilliseconds,
            width: 600,
            height: 600
        )
        duration = detail.duration
        currentTime = min(
            max(initialTime ?? detail.progress?.currentTime ?? 0, 0),
            detail.duration
        )
        syncState = .idle
        bookmarks = []
        pendingBookmarkMutations = []
        bookmarkState = .idle
        positionConflict = nil
        do {
            let prepared = try await service.openPlayback(
                for: account,
                itemID: detail.id,
                preference: .automatic,
                deviceInfo: Self.deviceInfo()
            )
            guard generation == operationGeneration, !Task.isCancelled else {
                if let sessionID = prepared.sessionID {
                    try? await service.closePlayback(
                        for: account,
                        sessionID: sessionID
                    )
                }
                return
            }

            do {
                guard try await configureAudioSession(for: operationGeneration)
                else {
                    if let sessionID = prepared.sessionID {
                        await closeUnadoptedPlaybackSession(
                            sessionID, for: account)
                    }
                    return
                }
            } catch {
                if let sessionID = prepared.sessionID {
                    await closeUnadoptedPlaybackSession(sessionID, for: account)
                }
                throw error
            }
            activeAccount = account
            preparingAccountID = nil
            preparation = prepared
            activeDownloadDetail = detail
            title = prepared.title
            duration = prepared.duration
            currentTime = min(
                max(
                    initialTime ?? prepared.currentTime,
                    0
                ),
                prepared.duration
            )
            lastAttemptedSyncTime = currentTime
            persistPosition()
            try await rebuildQueue(at: currentTime)
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            state = .ready
            clearRetainedFailedBook()
            telemetryOutcome = .succeeded
            await diagnostics.record(
                .transition(
                    category: .playback,
                    from: .preparing,
                    to: .ready
                )
            )
            await diagnostics.record(
                .completed(.openPlayback, category: .playback)
            )
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            play(preservingPendingPlaybackStart: false)
            await loadBookmarks()
        } catch let error as AppServiceError {
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            activeAccount = nil
            preparingAccountID = nil
            preparation = nil
            activeDownloadDetail = nil
            localBookDetail = nil
            resetPlayer()
            let failure = AppFailure(
                operation: .openPlayback, serviceError: error)
            telemetryOutcome = failure.remoteTelemetryOutcome
            state = .failed(failure)
            await diagnostics.record(
                .failed(
                    .openPlayback,
                    category: .playback,
                    failureCode: failure.diagnosticFailureCode,
                    stage: failure.playbackPreparationDiagnosticStage
                )
            )
        } catch {
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            await closeActiveSession()
            activeAccount = nil
            preparingAccountID = nil
            preparation = nil
            activeDownloadDetail = nil
            localBookDetail = nil
            resetPlayer()
            if let failure = error as? AudioSessionFailure {
                audioSessionFailure = failure
                state = .failed(
                    AppFailure(.openPlayback, .audioSession(failure)))
                await diagnostics.record(
                    failure.diagnosticEvent(.activateAudioSession))
            } else {
                state = .failed(.mediaUnavailable)
                await diagnostics.record(
                    .failed(
                        .openPlayback, category: .playback,
                        failureCode: .mediaUnavailable))
            }
            telemetryOutcome = .failed(.media)
        }
    }

    func startDownloaded(
        detail: LibraryBookDetail,
        trackURLs: [URL],
        accountID: AccountID,
        account: ServerAccount?,
        initialTime: Double? = nil,
        automaticCachedWindow: AutomaticCachedPlaybackWindow? = nil
    ) async {
        var unownedAutomaticCachePin = automaticCachedWindow?.pin
        defer {
            automaticCachePinReleaser?(unownedAutomaticCachePin)
        }
        guard !Task.isCancelled else { return }
        generation &+= 1
        let operationGeneration = generation
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .playbackPreparation,
            source: .downloaded
        )
        var telemetryOutcome = RemoteTelemetryOutcome.cancelled
        defer { telemetrySpan.end(telemetryOutcome) }
        await diagnostics.record(
            .started(
                .openPlayback,
                category: .playback,
                count: trackURLs.count
            )
        )
        guard !Task.isCancelled, generation == operationGeneration else {
            return
        }
        guard !trackURLs.isEmpty || automaticCachedWindow != nil else {
            state = .failed(.mediaUnavailable)
            telemetryOutcome = .failed(.media)
            await diagnostics.record(
                .failed(
                    .openPlayback, category: .playback,
                    failureCode: .mediaUnavailable))
            return
        }
        playbackRequested = false
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        player?.pause()
        persistPosition()
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        await finishStatisticsSession()
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        closeActiveSessionWithoutWaiting()
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        notifyAutomaticDownloadBandwidthReleased()
        resetPlayer()
        releaseAutomaticCachedPlaybackWindow()
        resetCachedStreamingContinuation()
        activeAccount = nil
        localAccountID = nil
        preparingAccountID = accountID
        preparation = nil
        activeDownloadDetail = nil
        localBookDetail = nil
        lastAutomaticDownloadSignal = nil
        automaticDownloadPlaybackGate =
            AutomaticDownloadPlaybackGate()
        automaticDownloadBandwidthDecision = nil
        resetPlaybackRecoveryState()
        localPlaybackSession = nil
        setSleepTimer(minutes: nil)
        pausedAt = nil
        state = .preparing
        guard generation == operationGeneration, !Task.isCancelled else {
            return
        }
        itemID = detail.id
        title = detail.title
        author = detail.authors.map(\.name).joined(separator: ", ")
        narrator = detail.narrators.joined(separator: ", ")
        coverURL = BookCoverURL.make(
            server: account?.server,
            itemID: detail.id,
            updatedAtMilliseconds: detail.updatedAtMilliseconds,
            width: 600,
            height: 600
        )
        currentTime = min(
            max(initialTime ?? detail.progress?.currentTime ?? 0, 0),
            detail.duration
        )
        syncState = .idle
        bookmarks = []
        pendingBookmarkMutations = []
        bookmarkState = .idle
        positionConflict = nil
        self.automaticCachedPlaybackWindow = automaticCachedWindow
        unownedAutomaticCachePin = nil

        do {
            let tracks: [AppPlaybackTrack]
            let playbackDuration: Double
            if let automaticCachedWindow {
                tracks = automaticCachedWindow.tracks
                playbackDuration = detail.duration
            } else {
                var offset: Double = 0
                var loadedTracks: [AppPlaybackTrack] = []
                for (index, url) in trackURLs.enumerated() {
                    let asset = AVURLAsset(url: url)
                    let loadedDuration = try await asset.load(.duration)
                    let seconds = loadedDuration.seconds
                    guard seconds.isFinite, seconds > 0 else {
                        throw AppPlaybackBuildError.missingTracks
                    }
                    loadedTracks.append(
                        AppPlaybackTrack(
                            url: url,
                            startOffset: offset,
                            duration: seconds,
                            title: "Track \(index + 1)"
                        )
                    )
                    offset += seconds
                }
                tracks = loadedTracks
                playbackDuration = offset
            }
            guard !tracks.isEmpty else {
                throw AppPlaybackBuildError.missingTracks
            }
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            let prepared = AppPlaybackPreparation(
                sessionID: nil,
                itemID: detail.id,
                title: detail.title,
                duration: playbackDuration,
                currentTime: min(
                    max(
                        initialTime ?? detail.progress?.currentTime ?? 0,
                        0
                    ),
                    playbackDuration
                ),
                chapters: detail.chapters,
                source: .direct(tracks)
            )
            guard try await configureAudioSession(for: operationGeneration)
            else { return }
            activeAccount = account
            localAccountID = accountID
            preparingAccountID = nil
            preparation = prepared
            activeDownloadDetail =
                automaticCachedWindow == nil
                ? nil : detail
            localBookDetail = automaticCachedWindow == nil ? detail : nil
            duration = prepared.duration
            if let initialTime {
                currentTime = min(max(initialTime, 0), prepared.duration)
                positionConflict = nil
            } else {
                let savedPosition = positionStore.position(
                    accountID: accountID,
                    itemID: detail.id
                )
                currentTime = reconciledDownloadedPosition(
                    savedPosition: savedPosition,
                    baseline: detail.progress,
                    remote: nil,
                    duration: prepared.duration
                )
            }
            lastAttemptedSyncTime = currentTime
            lastPersistedTime = currentTime
            try beginLocalPlaybackSession(
                detail: detail,
                accountID: accountID
            )
            try await rebuildQueue(at: currentTime)
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            state = .ready
            clearRetainedFailedBook()
            telemetryOutcome = .succeeded
            await diagnostics.record(
                .completed(.openPlayback, category: .playback)
            )
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            if positionConflict == nil {
                play(preservingPendingPlaybackStart: false)
            } else {
                state = .paused
            }
            if automaticCachedWindow != nil, let account {
                prepareStreamingContinuation(
                    detail: detail,
                    account: account
                )
            }
            await loadBookmarks()
        } catch {
            guard generation == operationGeneration, !Task.isCancelled else {
                return
            }
            activeAccount = nil
            localAccountID = nil
            preparingAccountID = nil
            preparation = nil
            resetPlayer()
            releaseAutomaticCachedPlaybackWindow()
            resetCachedStreamingContinuation()
            if let failure = error as? AudioSessionFailure {
                audioSessionFailure = failure
                state = .failed(
                    AppFailure(.openPlayback, .audioSession(failure)))
                await diagnostics.record(
                    failure.diagnosticEvent(.activateAudioSession))
            } else {
                state = .failed(.mediaUnavailable)
                await diagnostics.record(
                    .failed(
                        .openPlayback, category: .playback,
                        failureCode: .mediaUnavailable))
            }
            telemetryOutcome = .failed(.media)
        }
    }

    func resolvePositionConflict(useLocalPosition: Bool) async {
        guard let conflict = positionConflict,
            preparation?.sessionID == nil
        else {
            return
        }
        let target =
            useLocalPosition ? conflict.localTime : conflict.serverTime
        rearmChapterSleepTimer(at: target)
        state = .preparing
        do {
            try await rebuildQueue(at: target)
            currentTime = target
            positionConflict = nil
            persistPosition()
            state = .ready
            if !useLocalPosition {
                syncState = .idle
            }
            await play()
        } catch {
            state = .failed(.mediaUnavailable)
        }
    }

    func loadBookmarks() async {
        guard let accountID = bookmarkAccountID, let itemID else {
            bookmarks = []
            pendingBookmarkMutations = []
            bookmarkState = .idle
            return
        }
        bookmarkState = .loading
        let isDownloadedPlayback = preparation?.sessionID == nil
        if let activeAccount {
            if !isDownloadedPlayback {
                await syncPendingBookmarks(for: activeAccount)
            }
        }
        do {
            let queued = try bookmarkMutationStore.mutations(
                accountID: accountID,
                itemID: itemID
            )
            pendingBookmarkMutations = queued
            guard !isDownloadedPlayback else {
                bookmarks = bookmarkMutationStore.applying(
                    queued,
                    to: []
                )
                bookmarkState = .ready
                return
            }
            let remote: [AudioBookmark]
            if let activeAccount {
                remote = try await service.bookmarks(
                    for: activeAccount,
                    itemID: itemID
                )
            } else {
                remote = []
            }
            bookmarks = bookmarkMutationStore.applying(queued, to: remote)
            bookmarkState = .ready
        } catch let error {
            if let serviceError = error as? AppServiceError {
                bookmarkState = .failed(
                    AppFailure(
                        operation: .loadBookmarks, serviceError: serviceError)
                )
            } else {
                bookmarkState = .failed(
                    AppFailure(.loadBookmarks, .localStorageUnavailable)
                )
            }
        }
    }

    func createBookmark(title: String) async -> Bool {
        guard let accountID = bookmarkAccountID, let itemID else {
            bookmarkState = .failed(
                AppFailure(.loadBookmarks, .authenticationRequired)
            )
            return false
        }
        let bookmark = AudioBookmark(
            libraryItemID: itemID,
            time: currentTime,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)
        )
        bookmarkState = .saving
        guard preparation?.sessionID != nil else {
            return queueBookmarkMutation(
                accountID: accountID,
                bookmark: bookmark,
                kind: .create,
                title: title,
                status: .pending
            )
        }
        if let activeAccount {
            do {
                let saved = try await service.createBookmark(
                    for: activeAccount,
                    itemID: itemID,
                    time: currentTime,
                    title: title
                )
                replaceBookmark(saved)
                bookmarkState = .ready
                return true
            } catch {
                return queueBookmarkMutation(
                    accountID: accountID,
                    bookmark: bookmark,
                    kind: .create,
                    title: title,
                    status: .failed
                )
            }
        } else {
            return queueBookmarkMutation(
                accountID: accountID,
                bookmark: bookmark,
                kind: .create,
                title: title,
                status: .pending
            )
        }
    }

    func retryPendingBookmarks() async {
        guard let accountID = activeAccount?.id else {
            bookmarkState = .failed(
                AppFailure(.loadBookmarks, .authenticationRequired)
            )
            return
        }
        do {
            try bookmarkMutationStore.markPending(
                accountID: accountID
            )
        } catch {
            bookmarkState = .failed(
                AppFailure(.loadBookmarks, .localStorageUnavailable)
            )
            return
        }
        await loadBookmarks()
    }

    func renameBookmark(
        _ bookmark: AudioBookmark,
        title: String
    ) async -> Bool {
        guard let accountID = bookmarkAccountID else {
            bookmarkState = .failed(
                AppFailure(.loadBookmarks, .authenticationRequired)
            )
            return false
        }
        bookmarkState = .saving
        guard preparation?.sessionID != nil else {
            return queueBookmarkMutation(
                accountID: accountID,
                bookmark: bookmark,
                kind: .rename,
                title: title,
                status: .pending
            )
        }
        if let activeAccount {
            do {
                let updated = try await service.renameBookmark(
                    for: activeAccount,
                    bookmark: bookmark,
                    title: title
                )
                replaceBookmark(updated)
                bookmarkState = .ready
                return true
            } catch {
                return queueBookmarkMutation(
                    accountID: accountID,
                    bookmark: bookmark,
                    kind: .rename,
                    title: title,
                    status: .failed
                )
            }
        } else {
            return queueBookmarkMutation(
                accountID: accountID,
                bookmark: bookmark,
                kind: .rename,
                title: title,
                status: .pending
            )
        }
    }

    func deleteBookmark(_ bookmark: AudioBookmark) async {
        guard let accountID = bookmarkAccountID else {
            bookmarkState = .failed(
                AppFailure(.loadBookmarks, .authenticationRequired)
            )
            return
        }
        bookmarkState = .saving
        guard preparation?.sessionID != nil else {
            _ = queueBookmarkMutation(
                accountID: accountID,
                bookmark: bookmark,
                kind: .delete,
                status: .pending
            )
            return
        }
        if let activeAccount {
            do {
                try await service.deleteBookmark(
                    for: activeAccount,
                    bookmark: bookmark
                )
                bookmarks.removeAll { $0.id == bookmark.id }
                bookmarkState = .ready
                return
            } catch {
                _ = queueBookmarkMutation(
                    accountID: accountID,
                    bookmark: bookmark,
                    kind: .delete,
                    status: .failed
                )
                return
            }
        }
        _ = queueBookmarkMutation(
            accountID: accountID,
            bookmark: bookmark,
            kind: .delete,
            status: .pending
        )
    }

    private var bookmarkAccountID: AccountID? {
        accountID
    }

    private func queueBookmarkMutation(
        accountID: AccountID,
        bookmark: AudioBookmark,
        kind: QueuedBookmarkMutationKind,
        title: String? = nil,
        status: QueuedBookmarkMutationStatus
    ) -> Bool {
        do {
            _ = try bookmarkMutationStore.enqueue(
                accountID: accountID,
                bookmark: bookmark,
                kind: kind,
                title: title,
                status: status
            )
            let queued = try bookmarkMutationStore.mutations(
                accountID: accountID,
                itemID: bookmark.libraryItemID
            )
            pendingBookmarkMutations = queued
            bookmarks = bookmarkMutationStore.applying(
                queued,
                to: bookmarks
            )
            bookmarkState = .ready
            return true
        } catch {
            bookmarkState = .failed(
                AppFailure(.loadBookmarks, .localStorageUnavailable)
            )
            return false
        }
    }

    private func replaceBookmark(_ bookmark: AudioBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        bookmarks.append(bookmark)
        bookmarks.sort { $0.time < $1.time }
    }

    var resumeSelection: LastPlayingRecord?
    var resumeSelectionHandler: (@MainActor () -> PlaybackRemoteCommandOutcome)?
    var cancelSelectionResume: (@MainActor () -> Void)?

    func restoreSelection(_ record: LastPlayingRecord) {
        guard preparation == nil, state == .idle else { return }
        resumeSelection = record
        localAccountID = record.accountID
        itemID = record.book.id
        title = record.book.title
        author = record.book.authorName ?? ""
        narrator = record.book.narratorName ?? ""
        duration = record.book.duration
        currentTime = min(
            positionStore.position(
                accountID: record.accountID,
                itemID: record.book.id) ?? 0, duration)
        state = .paused
        updateNowPlaying()
    }

    /// Admit a synchronous UI/remote command; the owned task performs the real
    /// asynchronous operation. Replacements await retirement of the prior task.
    @discardableResult
    func requestPlay() -> PlaybackRemoteCommandOutcome {
        if preparation == nil, resumeSelection != nil {
            return resumeSelectionHandler?() ?? .unavailable
        }
        guard canRequestPreparedPlayback else { return .unavailable }
        if let requestedPlayTask, !requestedPlayTask.isCancelled {
            return .accepted
        }
        let predecessor = requestedPlayTask
        let operationGeneration = generation
        let id = UUID()
        requestedPlayID = id
        playbackRequested = true
        updateNowPlaying()
        requestedPlayTask = Task { @MainActor [weak self] in
            _ = await predecessor?.value
            defer {
                if let self {
                    if self.requestedPlayID == id {
                        self.requestedPlayID = nil
                        self.requestedPlayTask = nil
                    }
                }
            }
            guard let self, self.generation == operationGeneration,
                !Task.isCancelled
            else { return }
            _ = await self.play()
        }
        return .accepted
    }

    private var canRequestPreparedPlayback: Bool {
        !isAccountSwitchShutdownInProgress && player != nil
            && preparation != nil
            && state != .idle && state != .preparing && state != .ended
    }

    @discardableResult
    func play() async -> PlaybackPlayOutcome {
        if preparation == nil, resumeSelection != nil {
            return .selectionResume(resumeSelectionHandler?() ?? .unavailable)
        }
        guard !Task.isCancelled else { return .superseded }
        guard canRequestPreparedPlayback else { return .unavailable }
        let operationGeneration = generation
        let playerIdentity = player.map(ObjectIdentifier.init)
        playbackRequested = true
        do {
            guard try await configureAudioSession(for: operationGeneration),
                player.map(ObjectIdentifier.init) == playerIdentity,
                playbackRequested
            else {
                if generation == operationGeneration { pause() }
                return .superseded
            }
        } catch {
            guard generation == operationGeneration else { return .superseded }
            guard !Task.isCancelled else {
                pause()
                return .superseded
            }
            audioSessionFailure = error
            record(error.diagnosticEvent(.activateAudioSession))
            let failure = AppFailure(.openPlayback, .audioSession(error))
            fail(failure)
            return .failed(failure)
        }
        record(.completed(.activateAudioSession, category: .playback))
        play(preservingPendingPlaybackStart: false)
        if case .failed(let failure) = state { return .failed(failure) }
        return playbackRequested ? .requested : .unavailable
    }

    private func play(preservingPendingPlaybackStart: Bool) {
        guard !isAccountSwitchShutdownInProgress else {
            return
        }
        guard let player,
            preparation != nil,
            state != .preparing,
            state != .ended
        else {
            return
        }
        if !preservingPendingPlaybackStart {
            pendingPlaybackStartSpan?.end(.cancelled)
            pendingPlaybackStartSpan = remoteTelemetryTracer.beginSpan(
                operation: .playbackStart,
                source: preparation?.sessionID == nil
                    ? .downloaded : .streamed
            )
        }
        if let rewindTarget = PlaybackResumeRewindDecision.target(
            currentTime: currentTime,
            pausedAt: pausedAt,
            now: Date(),
            setting: resumeRewind
        ) {
            pausedAt = nil
            state = .preparing
            Task { @MainActor [weak self] in
                await self?.resumePlayback(afterRewindingTo: rewindTarget)
            }
            return
        }
        if awaitingCachedContinuation,
            automaticCachedPlaybackWindow != nil
        {
            pausedAt = nil
            playbackRequested = true
            cachedContinuationShouldResume = true
            transitionPlaybackState(to: .buffering)
            startPlaybackWatchdog()
            updateNowPlaying()
            let operationGeneration = generation
            Task { @MainActor [weak self] in
                await self?.continueBeyondCachedWindow(
                    operationGeneration: operationGeneration,
                    resumePlayback: true
                )
            }
            return
        }
        pausedAt = nil
        playbackRequested = true
        hasConfirmedPlaybackAdvance = false
        stablePlaybackStartedAt = nil
        lastObservedWholeBookTime = currentTime
        lastConfirmedAdvanceAt = monotonicNow()
        startPlaybackWatchdog()
        if player.status == .failed {
            handleItemFailure(
                error: player.error,
                item: player.currentItem
            )
            return
        }
        if let currentItem = player.currentItem,
            currentItem.status == .failed
        {
            handleItemFailure(
                error: currentItem.error,
                item: currentItem
            )
            return
        }
        player.playImmediately(atRate: rate)
        recordStatisticsSample(isAudibleAndAdvancing: true)
        let previousState = state.diagnosticState
        state = .buffering
        record(
            .transition(
                category: .playback,
                from: previousState,
                to: .buffering
            )
        )
        record(.completed(.play, category: .playback))
        updateAutomaticDownloadBandwidth()
        updateNowPlaying()
    }

    func pause() {
        // Capture before the owning AppModel cancels its preparation task.
        let preparingWithoutPlayer = player == nil && state == .preparing
        requestedPlayTask?.cancel()
        resumeAfterInterruption = false
        cancelSelectionResume?()
        guard !isAccountSwitchShutdownInProgress else {
            return
        }
        if preparingWithoutPlayer {
            // No player exists yet, but an awaited activation can still return.
            // Retire that start before the player guard so route loss or an
            // interruption cannot construct and autoplay a late player.
            generation &+= 1
            playbackRequested = false
            pendingPlaybackStartSpan?.end(.cancelled)
            pendingPlaybackStartSpan = nil
            let selection = resumeSelection.flatMap { record in
                record.accountID == preparingAccountID
                    && record.book.id == itemID
                    ? record : nil
            }
            preparingAccountID = nil
            releaseAutomaticCachedPlaybackWindow()
            resetCachedStreamingContinuation()
            resumeSelection = nil
            state = .idle
            nowPlayingCoordinator.clear()
            if let selection { restoreSelection(selection) }
            return
        }
        guard let player, hasActiveBook else {
            return
        }
        let wasPlaying = isPlaybackRequested
        recordStatisticsSample(isAudibleAndAdvancing: false)
        generation &+= 1
        playbackRequested = false
        pendingPlaybackStartSpan?.end(.cancelled)
        pendingPlaybackStartSpan = nil
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        player.pause()
        let previousState = state.diagnosticState
        state = .paused
        record(
            .transition(
                category: .playback,
                from: previousState,
                to: .paused
            )
        )
        record(.completed(.pause, category: .playback))
        updateAutomaticDownloadBandwidth()
        if wasPlaying {
            pausedAt = Date()
        }
        updateNowPlaying()
        persistPosition()
        if preparation?.sessionID != nil {
            Task { @MainActor [weak self] in
                await self?.syncProgress()
            }
        }
    }

    func togglePlayback() {
        if isPlaybackRequested { pause() } else { requestPlay() }
    }

    func seekToAudioFile(at index: Int) async {
        guard let preparation = preparation,
            case .direct(let tracks) = preparation.source,
            tracks.indices.contains(index)
        else {
            return
        }
        await seek(to: tracks[index].startOffset)
    }

    func fail(_ failure: AppFailure) {
        requestedPlayTask?.cancel()
        playbackRequested = false
        pendingPlaybackStartSpan?.end(failure.remoteTelemetryOutcome)
        pendingPlaybackStartSpan = nil
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        resetCachedStreamingContinuation()
        player?.pause()
        state = .failed(failure)
        updateNowPlaying()
    }

    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel()
        sleepTask = nil
        guard let minutes else {
            sleepTimer = nil
            return
        }
        let seconds = max(minutes, 1) * 60
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        sleepTimer = .duration(deadline)
        sleepTask = Task { @MainActor [weak self] in
            try? await clock.sleep(until: deadline)
            guard !Task.isCancelled else {
                return
            }
            self?.sleepTimer = nil
            self?.pause()
            self?.sleepTask = nil
        }
    }

    func setSleepTimerToEndOfChapter() {
        guard let chapter = currentSleepChapter else {
            return
        }
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = .endOfChapter(chapter)
    }

    func setRate(_ newRate: Float) {
        recordStatisticsSample(isAudibleAndAdvancing: false)
        preferencesStore.savePlaybackRate(newRate)
        rate = preferencesStore.playbackRate()
        updateTimePitchAlgorithm()
        if isPlaybackRequested {
            player?.playImmediately(atRate: rate)
        }
        updateNowPlaying()
    }

    func stepFeaturedPlaybackRate(
        _ step: PlaybackRateStep
    ) -> PlaybackRemoteCommandOutcome {
        nowPlayingCoordinator.stepPlaybackRate(step)
    }

    func setResumeRewind(_ value: ResumeRewind) {
        preferencesStore.saveResumeRewind(value)
        resumeRewind = value
    }

    func setSkipBackwardInterval(_ value: PlaybackSkipInterval) {
        preferencesStore.saveSkipBackward(value)
        skipBackwardInterval = value
        updateRemoteSkipIntervals()
    }

    func setSkipForwardInterval(_ value: PlaybackSkipInterval) {
        preferencesStore.saveSkipForward(value)
        skipForwardInterval = value
        updateRemoteSkipIntervals()
    }

    func setPreviousCommandAction(_ value: HeadphoneCommandAction) {
        preferencesStore.savePreviousCommandAction(value)
        previousCommandAction = value
        updateNowPlaying()
    }

    func setNextCommandAction(_ value: HeadphoneCommandAction) {
        preferencesStore.saveNextCommandAction(value)
        nextCommandAction = value
        updateNowPlaying()
    }

    func reloadSyncedPreferences() {
        rate = preferencesStore.playbackRate()
        resumeRewind = preferencesStore.resumeRewind()
        skipBackwardInterval = preferencesStore.skipBackward()
        skipForwardInterval = preferencesStore.skipForward()
        previousCommandAction = preferencesStore.previousCommandAction()
        nextCommandAction = preferencesStore.nextCommandAction()
        updateTimePitchAlgorithm()
        if isPlaybackRequested {
            player?.playImmediately(atRate: rate)
        }
        updateRemoteSkipIntervals()
        updateNowPlaying()
    }

    func seek(to requestedTime: Double) async {
        await performSeek(
            to: requestedTime,
            preservingPendingPlaybackStart: false
        )
    }

    private func performSeek(
        to requestedTime: Double,
        preservingPendingPlaybackStart: Bool
    ) async {
        guard !isAccountSwitchShutdownInProgress else {
            return
        }
        guard let preparation else {
            if preservingPendingPlaybackStart {
                pendingPlaybackStartSpan?.end(.cancelled)
                pendingPlaybackStartSpan = nil
            }
            return
        }
        if !preservingPendingPlaybackStart {
            pendingPlaybackStartSpan?.end(.cancelled)
            pendingPlaybackStartSpan = nil
        }
        await diagnostics.record(
            .started(.seek, category: .playback)
        )
        let continuation = PlaybackSeekContinuation.decide(
            isPlaybackRequested: isPlaybackRequested,
            state: state
        )
        recordStatisticsSample(isAudibleAndAdvancing: false)
        generation &+= 1
        let operationGeneration = generation
        playbackRequested = false
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        player?.pause()
        state = .preparing
        if preparation.sessionID != nil {
            await syncProgress()
        } else {
            persistPosition()
        }
        guard generation == operationGeneration else {
            if preservingPendingPlaybackStart {
                pendingPlaybackStartSpan?.end(.cancelled)
                pendingPlaybackStartSpan = nil
            }
            return
        }
        let target = min(max(requestedTime, 0), preparation.duration)
        rearmChapterSleepTimer(at: target)
        if continuation == .remainPaused {
            pausedAt = nil
        }
        if let window = automaticCachedPlaybackWindow,
            target < window.startTime || target >= window.endTime
        {
            if cachedStreamingPreparationTask == nil {
                switch cachedStreamingPreparation {
                case .ready:
                    break
                case .failed, nil:
                    if let activeDownloadDetail, let activeAccount {
                        prepareStreamingContinuation(
                            detail: activeDownloadDetail,
                            account: activeAccount
                        )
                    }
                }
            }
            awaitingCachedContinuation = true
            state = .buffering
            await continueBeyondCachedWindow(
                operationGeneration: operationGeneration,
                requestedTime: target,
                resumePlayback: continuation == .resume
            )
            return
        }
        state = .preparing
        do {
            try await rebuildQueue(at: target)
            guard generation == operationGeneration else {
                if preservingPendingPlaybackStart {
                    pendingPlaybackStartSpan?.end(.cancelled)
                    pendingPlaybackStartSpan = nil
                }
                return
            }
            currentTime = target
            persistPosition()
            if continuation == .resume {
                state = .ready
                await play()
            } else {
                state = .paused
            }
            updateNowPlaying()
            updateAutomaticDownloadBandwidth()
            if preparation.sessionID != nil {
                await syncProgress()
            }
            await diagnostics.record(
                .completed(.seek, category: .playback)
            )
        } catch AppPlaybackBuildError.seekRejected {
            guard generation == operationGeneration else { return }
            state = .paused
            pausedAt = nil
            if continuation == .resume {
                state = .ready
                await play()
            }
            updateNowPlaying()
            updateAutomaticDownloadBandwidth()
            await diagnostics.record(
                .failed(.seek, category: .playback, failureCode: .mediaUnavailable)
            )
        } catch {
            guard generation == operationGeneration else {
                return
            }
            resetPlayer()
            state = .failed(.mediaUnavailable)
            if preservingPendingPlaybackStart {
                pendingPlaybackStartSpan?.end(.failed(.media))
                pendingPlaybackStartSpan = nil
            }
            await diagnostics.record(
                .failed(
                    .seek,
                    category: .playback,
                    failureCode: .mediaUnavailable
                )
            )
        }
    }

    func skipBackward() async {
        await seek(
            to: currentTime - Double(skipBackwardInterval.rawValue)
        )
    }

    func skipForward() async {
        await seek(
            to: currentTime + Double(skipForwardInterval.rawValue)
        )
    }

    func previousChapter() async {
        guard let chapters = preparation?.chapters,
            !chapters.isEmpty
        else {
            return
        }
        let previousStart =
            chapters.last(where: {
                $0.start < currentTime - 1
            })?.start ?? 0
        await seek(to: previousStart)
    }

    func nextChapter() async {
        guard let chapters = preparation?.chapters,
            let nextStart = chapters.first(where: {
                $0.start > currentTime + 1
            })?.start
        else {
            return
        }
        await seek(to: nextStart)
    }

    func stop() async {
        cancelSelectionResume?()
        positionStore.clearLastPlaying()
        resumeSelection = nil
        await stop(allowsSupersession: true)
    }

    func cancelRequestedStart() {
        requestedPlayTask?.cancel()
        generation &+= 1
        playbackRequested = false
        player?.pause()
        cancelPlaybackWatchdog()
        pendingPlaybackStartSpan?.end(.cancelled)
        pendingPlaybackStartSpan = nil
        if hasActiveBook { state = .paused }
        updateNowPlaying()
    }

    func cancelPreparation() async {
        await stop(allowsSupersession: true)
    }

    func enableBootstrapResume() {
        do {
            nowPlayingCoordinator.setResumableSelectionAvailable(
                try positionStore.lastPlaying() != nil)
        } catch {
            record(
                .failed(
                    .restoreSelection, category: .playback,
                    failureCode:
                        error == .unsupportedLastPlayingVersion
                        ? .unsupportedLastPlayingVersion
                        : .invalidLastPlayingRecord))
        }
    }

    func discardResumeSelection() {
        resumeSelection = nil
        clearRetainedFailedBook()
        nowPlayingCoordinator.clear()
    }

    func disableBootstrapResume() {
        cancelSelectionResume?()
        nowPlayingCoordinator.setResumableSelectionAvailable(false)
    }

    func stopForAccountSwitch() async {
        cancelSelectionResume?()
        positionStore.clearLastPlaying()
        resumeSelection = nil
        guard !isAccountSwitchShutdownInProgress else {
            return
        }
        isAccountSwitchShutdownInProgress = true
        defer { isAccountSwitchShutdownInProgress = false }
        await stop(allowsSupersession: false)
    }

    private func stop(allowsSupersession: Bool) async {
        resumeAfterInterruption = false
        generation &+= 1
        let operationGeneration = generation
        playbackRequested = false
        pendingPlaybackStartSpan?.end(.cancelled)
        pendingPlaybackStartSpan = nil
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        player?.pause()
        // Retire presentation and command admission before cleanup can suspend.
        // Queued player observations already reject the idle state.
        state = .idle
        nowPlayingCoordinator.clear()
        requestedPlayTask?.cancel()
        if let pending = requestedPlayTask { await pending.value }
        await diagnostics.record(
            .started(.closePlayback, category: .playback)
        )
        guard !allowsSupersession || generation == operationGeneration else {
            return
        }
        if preparation?.sessionID != nil {
            await syncProgress()
        } else {
            persistPosition()
        }
        guard !allowsSupersession || generation == operationGeneration else {
            return
        }
        await finishStatisticsSession()
        guard !allowsSupersession || generation == operationGeneration else {
            return
        }
        notifyAutomaticDownloadBandwidthReleased()
        resetPlayer()
        releaseAutomaticCachedPlaybackWindow()
        resetCachedStreamingContinuation()
        await closeActiveSession()
        guard !allowsSupersession || generation == operationGeneration else {
            return
        }
        activeAccount = nil
        localAccountID = nil
        preparingAccountID = nil
        preparation = nil
        activeDownloadDetail = nil
        localBookDetail = nil
        lastAutomaticDownloadSignal = nil
        automaticDownloadPlaybackGate =
            AutomaticDownloadPlaybackGate()
        automaticDownloadBandwidthDecision = nil
        resetPlaybackRecoveryState()
        localPlaybackSession = nil
        itemID = nil
        clearRetainedFailedBook()
        title = ""
        author = ""
        narrator = ""
        coverURL = nil
        currentTime = 0
        duration = 0
        lastAttemptedSyncTime = 0
        setSleepTimer(minutes: nil)
        pausedAt = nil
        state = .idle
        syncState = .idle
        positionConflict = nil
        nowPlayingCoordinator.clear()
        do { try await audioSession.deactivate() } catch {
            if !allowsSupersession || generation == operationGeneration {
                audioSessionFailure = error
            }
            await diagnostics.record(error.diagnosticEvent(.closePlayback))
        }
        await diagnostics.record(
            .completed(.closePlayback, category: .playback)
        )
    }

    private func rebuildQueue(
        at wholeBookTime: Double,
        recoveringPlayback: Bool = false,
        replacement: AppPlaybackPreparation? = nil
    ) async throws {
        guard let source = replacement ?? preparation else {
            throw AppPlaybackBuildError.missingPreparation
        }

        let operationGeneration = generation
        let plan = try queuePlanning(source, wholeBookTime)
        if let firstTrack = plan.tracks.first, firstTrack.url.isFileURL,
            !FileManager.default.isReadableFile(atPath: firstTrack.url.path)
        {
            throw AppPlaybackBuildError.seekRejected
        }

        var offsets: [ObjectIdentifier: Double] = [:]
        let items = plan.tracks.map { track in
            let item = AVPlayerItem(url: track.url)
            offsets[ObjectIdentifier(item)] = track.startOffset
            return item
        }
        guard let lastItem = items.last else {
            throw AppPlaybackBuildError.missingTracks
        }

        let queue = AVQueuePlayer(items: items)
        let queueID = ObjectIdentifier(queue)
        seekingPlayerID = queueID
        defer {
            if seekingPlayerID == queueID { seekingPlayerID = nil }
        }
        player?.pause()

        if recoveringPlayback {
            // Do not publish the candidate queue until it successfully seeks.
            // Pause or a book switch must leave playback ownership unchanged.
            let seekGeneration = generation
            do {
                try await recoverySeek.seek(queue, to: plan.localTime)
            } catch {
                queue.currentItem?.cancelPendingSeeks()
                throw error
            }
            guard generation == seekGeneration, isPlaybackRequested else {
                throw CancellationError()
            }
        } else {
            let finished = await seek(queue, to: plan.localTime)
            guard generation == operationGeneration, !Task.isCancelled else {
                throw CancellationError()
            }
            guard finished, queue.status != .failed,
                queue.currentItem?.status != .failed
            else {
                throw AppPlaybackBuildError.seekRejected
            }

        }

        removeObservers()
        offsetsByItem = offsets
        player = queue
        updateTimePitchAlgorithm()
        installObservers(on: queue, lastItem: lastItem)
        lastObservedWholeBookTime = wholeBookTime
    }

    private func configureAudioSession(for operationGeneration: UInt64)
        async throws(AudioSessionFailure) -> Bool
    {
        let lease = try await audioSession.activate()
        guard generation == operationGeneration, !Task.isCancelled else {
            do { try await audioSession.deactivate(ifCurrent: lease) } catch {
                record(error.diagnosticEvent(.closePlayback))
            }
            return false
        }
        audioSessionFailure = nil
        return true
    }

    private func updateRemoteSkipIntervals() {
        nowPlayingCoordinator.setSkipIntervals(
            backward: skipBackwardInterval.rawValue,
            forward: skipForwardInterval.rawValue
        )
    }

    private func observeAudioSession() {
        #if os(iOS)
            let center = NotificationCenter.default
            audioSessionObservers.append(
                center.addObserver(
                    forName: AVAudioSession.interruptionNotification,
                    object: nil,
                    queue: .main
                ) { @Sendable [weak self] notification in
                    let typeValue =
                        notification.userInfo?[
                            AVAudioSessionInterruptionTypeKey
                        ] as? UInt
                    let optionsValue =
                        notification.userInfo?[
                            AVAudioSessionInterruptionOptionKey
                        ] as? UInt ?? 0
                    Task { @MainActor [weak self] in
                        self?.handleInterruption(
                            typeValue: typeValue,
                            optionsValue: optionsValue
                        )
                    }
                }
            )
            audioSessionObservers.append(
                center.addObserver(
                    forName: UIApplication.didEnterBackgroundNotification,
                    object: nil,
                    queue: .main
                ) { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.persistPosition()
                        if self?.preparation?.sessionID != nil {
                            await self?.syncProgress()
                        }
                    }
                }
            )
            audioSessionObservers.append(
                center.addObserver(
                    forName: AVAudioSession.routeChangeNotification,
                    object: nil,
                    queue: .main
                ) { @Sendable [weak self] notification in
                    let reasonValue =
                        notification.userInfo?[
                            AVAudioSessionRouteChangeReasonKey
                        ] as? UInt
                    Task { @MainActor [weak self] in
                        self?.handleRouteChange(reasonValue: reasonValue)
                    }
                }
            )
            audioSessionObservers.append(
                center.addObserver(
                    forName: AVAudioSession.mediaServicesWereResetNotification,
                    object: nil,
                    queue: .main
                ) { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.handleMediaServicesReset()
                    }
                }
            )
        #endif
    }

    private func installObservers(
        on player: AVQueuePlayer,
        lastItem: AVPlayerItem
    ) {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { @Sendable [weak self, weak player] _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.player === player else {
                    return
                }
                self.refreshCurrentTime()
            }
        }
        timeControlStatusObserver = player.observe(
            \.timeControlStatus,
            options: [.new],
            changeHandler: PlaybackObservation.handler {
                [weak self, weak player] observed in
                guard let self, let player, self.player === player,
                    observed === player
                else { return }
                self.handleTimeControlStatusChange()
            })
        playerStatusObserver = player.observe(
            \.status,
            options: [.new],
            changeHandler: PlaybackObservation.handler {
                [weak self, weak player] observed in
                guard let self, let player, self.player === player,
                    observed === player,
                    player.status == .failed
                else { return }
                self.handleItemFailure(
                    error: player.error, item: player.currentItem)
            })
        currentItemObserver = player.observe(
            \.currentItem,
            options: [.initial, .new],
            changeHandler: PlaybackObservation.handler {
                [weak self, weak player] observed in
                guard let self, let player, self.player === player,
                    observed === player
                else { return }
                self.observeCurrentItem(player.currentItem)
            })
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: lastItem,
            queue: .main
        ) { @Sendable [weak self, weak player] _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.player === player else {
                    return
                }
                await self.handlePlaybackQueueEnded()
            }
        }
    }

    private func removeObservers() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        playerStatusObserver?.invalidate()
        playerStatusObserver = nil
        currentItemObserver?.invalidate()
        currentItemObserver = nil
        removeCurrentItemObservers()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
    }

    private func resetPlayer() {
        removeObservers()
        player?.pause()
        player?.removeAllItems()
        player = nil
        offsetsByItem = [:]
        lastObservedWholeBookTime = nil
        hasConfirmedPlaybackAdvance = false
    }

    private func closeUnadoptedPlaybackSession(
        _ sessionID: PlaybackSessionID, for account: ServerAccount
    ) async {
        do {
            try await service.closePlayback(for: account, sessionID: sessionID)
        } catch {
            let failure = AppFailure(
                operation: .openPlayback, serviceError: error)
            await diagnostics.record(
                .failed(
                    .closePlayback, category: .playback,
                    failureCode: failure.diagnosticFailureCode))
        }
    }

    private func closeActiveSession() async {
        guard let close = activeSessionCloseTask() else {
            return
        }
        await finishActiveSessionClose(close)
    }

    private func closeActiveSessionWithoutWaiting() {
        guard let close = activeSessionCloseTask() else {
            return
        }
        Task { [weak self] in
            await self?.finishActiveSessionClose(close)
        }
    }

    private func activeSessionCloseTask() -> ActivePlaybackSessionClose? {
        guard let activeAccount,
            let sessionID = preparation?.sessionID
        else {
            return nil
        }
        if let activeSessionClose,
            activeSessionClose.accountID == activeAccount.id,
            activeSessionClose.sessionID == sessionID
        {
            return activeSessionClose
        }
        let task = Task<Result<Void, AppServiceError>, Never> { [service] in
            do throws(AppServiceError) {
                try await service.closePlayback(
                    for: activeAccount,
                    sessionID: sessionID
                )
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        let close = ActivePlaybackSessionClose(
            accountID: activeAccount.id,
            sessionID: sessionID,
            task: task
        )
        activeSessionClose = close
        return close
    }

    private func finishActiveSessionClose(
        _ close: ActivePlaybackSessionClose
    ) async {
        switch await close.task.value {
        case .success:
            return
        case .failure:
            if activeSessionClose?.id == close.id {
                activeSessionClose = nil
            }
        }
    }

    private func releaseAutomaticCachedPlaybackWindow() {
        automaticCachePinReleaser?(automaticCachedPlaybackWindow?.pin)
        automaticCachedPlaybackWindow = nil
    }

    private func resetCachedStreamingContinuation() {
        cachedStreamingPreparationGeneration &+= 1
        cachedStreamingPreparationTask?.cancel()
        cachedStreamingPreparationTask = nil
        if case .ready(let prepared) = cachedStreamingPreparation,
            let sessionID = prepared.sessionID,
            let activeAccount
        {
            Task { [service] in
                try? await service.closePlayback(
                    for: activeAccount,
                    sessionID: sessionID
                )
            }
        }
        cachedStreamingPreparation = nil
        cachedStreamingRetryAttempted = false
        cachedContinuationTimeoutTask?.cancel()
        cachedContinuationTimeoutTask = nil
        awaitingCachedContinuation = false
        cachedContinuationShouldResume = true
        cachedContinuationOperation = nil
    }

    private func prepareStreamingContinuation(
        detail: LibraryBookDetail,
        account: ServerAccount,
        isBoundaryRetry: Bool = false
    ) {
        if case .ready(let prepared) = cachedStreamingPreparation,
            let sessionID = prepared.sessionID
        {
            Task { [service] in
                try? await service.closePlayback(
                    for: account,
                    sessionID: sessionID
                )
            }
        }
        cachedStreamingRetryAttempted = isBoundaryRetry
        cachedStreamingPreparationGeneration &+= 1
        let preparationGeneration = cachedStreamingPreparationGeneration
        cachedStreamingPreparationTask?.cancel()
        cachedStreamingPreparation = nil
        cachedStreamingPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result: CachedStreamingPreparation
            do {
                result = .ready(
                    try await service.openPlayback(
                        for: account,
                        itemID: detail.id,
                        preference: .automatic,
                        deviceInfo: Self.deviceInfo()
                    )
                )
            } catch let error as AppServiceError {
                result = .failed(
                    AppFailure(
                        operation: .openPlayback,
                        serviceError: error
                    )
                )
            } catch {
                result = .failed(.playbackUnavailable)
            }
            guard
                cachedStreamingPreparationGeneration
                    == preparationGeneration,
                !Task.isCancelled,
                itemID == detail.id,
                automaticCachedPlaybackWindow != nil
            else {
                if case .ready(let preparation) = result,
                    let sessionID = preparation.sessionID
                {
                    try? await service.closePlayback(
                        for: account,
                        sessionID: sessionID
                    )
                }
                return
            }
            cachedStreamingPreparationTask = nil
            cachedStreamingPreparation = result
            if awaitingCachedContinuation {
                await continueBeyondCachedWindow(
                    operationGeneration: generation,
                    resumePlayback: cachedContinuationShouldResume
                )
            }
        }
    }

    private func updateTimePitchAlgorithm() {
        let algorithm: AVAudioTimePitchAlgorithm =
            rate <= 2 ? .timeDomain : .spectral
        for item in player?.items() ?? [] {
            item.audioTimePitchAlgorithm = algorithm
        }
    }

    private func refreshCurrentTime() {
        // Queue construction can report track start before the pending seek settles.
        guard seekingPlayerID == nil, !awaitingCachedContinuation else {
            return
        }
        updateAutomaticDownloadBandwidth()
        guard let player,
            let currentItem = player.currentItem,
            let offset = offsetsByItem[ObjectIdentifier(currentItem)]
        else {
            return
        }
        let itemTime = currentItem.currentTime().seconds
        guard itemTime.isFinite else {
            return
        }
        let refreshedTime = min(max(offset + itemTime, 0), duration)
        let previousChapterID = currentChapter?.id
        let previousObservedTime = lastObservedWholeBookTime
        currentTime = refreshedTime
        lastObservedWholeBookTime = refreshedTime
        if currentChapter?.id != previousChapterID {
            updateNowPlaying()
        }
        if let previousObservedTime,
            refreshedTime - previousObservedTime > 0.01,
            isPlaybackRequested
        {
            confirmPlaybackAdvance(at: monotonicNow())
        }
        recordStatisticsSample(
            isAudibleAndAdvancing:
                isPlaybackRequested
                && player.timeControlStatus == .playing
                && currentItem.status == .readyToPlay
                && (previousObservedTime.map {
                    refreshedTime - $0 > 0.01
                } ?? false)
        )
        notifyAutomaticDownloadProgress()
        if case .endOfChapter(let chapter) = sleepTimer,
            currentTime >= chapter.end
        {
            sleepTimer = nil
            pause()
            return
        }
        if currentChapter?.id != previousChapterID {
            rearmChapterSleepTimer(at: currentTime)
        }
        if abs(currentTime - lastPersistedTime) >= 5 {
            persistPosition()
        }
        if preparation?.sessionID != nil,
            isPlaying,
            currentTime - lastAttemptedSyncTime >= 15
        {
            lastAttemptedSyncTime = currentTime
            Task { @MainActor [weak self] in
                await self?.syncProgress()
            }
        }
    }

    private func observeCurrentItem(_ item: AVPlayerItem?) {
        removeCurrentItemObservers()
        guard let item else {
            if isPlaybackRequested, state != .ended {
                transitionPlaybackState(to: .buffering)
            }
            return
        }
        currentItemStatusObserver = item.observe(
            \.status,
            options: [.initial, .new],
            changeHandler: PlaybackObservation.handler { [weak self] item in
                self?.handleCurrentItemStatus(item)
            })
        let center = NotificationCenter.default
        currentItemObservers.append(
            center.addObserver(
                forName: AVPlayerItem.playbackStalledNotification,
                object: item,
                queue: .main
            ) { @Sendable [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.player?.currentItem === item else {
                        return
                    }
                    self.handlePlaybackStall()
                }
            }
        )
        currentItemObservers.append(
            center.addObserver(
                forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                object: item,
                queue: .main
            ) { @Sendable [weak self] notification in
                let error =
                    notification.userInfo?[
                        AVPlayerItemFailedToPlayToEndTimeErrorKey
                    ] as? Error
                Task { @MainActor [weak self] in
                    guard let self, self.player?.currentItem === item else {
                        return
                    }
                    self.handleItemFailure(error: error, item: item)
                }
            }
        )
        hasConfirmedPlaybackAdvance = false
        stablePlaybackStartedAt = nil
        lastObservedWholeBookTime = currentTime
        if isPlaybackRequested {
            lastConfirmedAdvanceAt = monotonicNow()
            player?.playImmediately(atRate: rate)
        }
        applyObservedPlaybackState()
    }

    private func removeCurrentItemObservers() {
        currentItemStatusObserver?.invalidate()
        currentItemStatusObserver = nil
        for observer in currentItemObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        currentItemObservers = []
    }

    private func handleCurrentItemStatus(_ item: AVPlayerItem) {
        guard item === player?.currentItem else {
            return
        }
        switch item.status {
        case .unknown:
            applyObservedPlaybackState()
        case .readyToPlay:
            if let asset = item.asset as? AVURLAsset {
                Task {
                    await service.recordServerActivity(
                        url: asset.url,
                        purpose: .playback
                    )
                }
            }
            applyObservedPlaybackState()
        case .failed:
            handleItemFailure(error: item.error, item: item)
        @unknown default:
            handleItemFailure(error: item.error, item: item)
        }
    }

    private func handleTimeControlStatusChange() {
        updateAutomaticDownloadBandwidth()
        if player?.timeControlStatus != .playing {
            recordStatisticsSample(isAudibleAndAdvancing: false)
            hasConfirmedPlaybackAdvance = false
            stablePlaybackStartedAt = nil
        }
        applyObservedPlaybackState()
    }

    private func handlePlaybackStall() {
        guard isPlaybackRequested else {
            return
        }
        hasConfirmedPlaybackAdvance = false
        stablePlaybackStartedAt = nil
        transitionPlaybackState(to: .buffering)
        updateNowPlaying()
    }

    private func handleItemFailure(
        error: Error?,
        item: AVPlayerItem?
    ) {
        guard isPlaybackRequested else {
            return
        }
        let statusCodes =
            item?.errorLog()?.events.map(\.errorStatusCode) ?? []
        let fault = PlaybackItemFailureClassifier.classify(
            error: error ?? item?.error,
            errorLogStatusCodes: statusCodes
        )
        beginPlaybackRecovery(for: fault)
    }

    private func applyObservedPlaybackState() {
        guard let player,
            let item = player.currentItem,
            state != .idle,
            state != .ended,
            !isPlaybackFailed
        else {
            return
        }
        let decision = PlaybackObservationDecision.decide(
            isPlaybackRequested: isPlaybackRequested,
            itemStatus: item.status,
            timeControlStatus: player.timeControlStatus,
            hasConfirmedAdvance: hasConfirmedPlaybackAdvance
        )
        switch decision {
        case .buffering:
            transitionPlaybackState(to: .buffering)
        case .playing:
            transitionPlaybackState(to: .playing)
        case .paused:
            transitionPlaybackState(to: .paused)
        }
        updateNowPlaying()
    }

    private var isPlaybackFailed: Bool {
        if case .failed = state {
            return true
        }
        return false
    }

    private func transitionPlaybackState(to newState: PlaybackState) {
        guard state != newState else {
            return
        }
        let previousState = state.diagnosticState
        state = newState
        record(
            .transition(
                category: .playback,
                from: previousState,
                to: newState.diagnosticState
            )
        )
    }

    private func confirmPlaybackAdvance(at now: TimeInterval) {
        hasConfirmedPlaybackAdvance = true
        pendingPlaybackStartSpan?.end(.succeeded)
        pendingPlaybackStartSpan = nil
        lastConfirmedAdvanceAt = now
        if stablePlaybackStartedAt == nil {
            stablePlaybackStartedAt = now
        }
        if let stablePlaybackStartedAt,
            now - stablePlaybackStartedAt
                >= PlaybackRecoveryPolicy.sustainedPlaybackDelay
        {
            playbackRecoveryPolicy.sustainedPlaybackConfirmed()
        }
        applyObservedPlaybackState()
    }

    private func resetPlaybackRecoveryState() {
        pendingPlaybackStartSpan?.end(.cancelled)
        pendingPlaybackStartSpan = nil
        playbackRequested = false
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        hasConfirmedPlaybackAdvance = false
        lastObservedWholeBookTime = nil
        lastConfirmedAdvanceAt = nil
        stablePlaybackStartedAt = nil
        playbackRecoveryPolicy = PlaybackRecoveryPolicy()
    }

    private func startPlaybackWatchdog() {
        guard playbackWatchdogTask == nil else {
            return
        }
        playbackWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else {
                    return
                }
                self.evaluatePlaybackWatchdog()
            }
        }
    }

    private func cancelPlaybackWatchdog() {
        playbackWatchdogTask?.cancel()
        playbackWatchdogTask = nil
    }

    func evaluatePlaybackWatchdog() {
        guard playbackRecoveryTask == nil else {
            return
        }
        switch PlaybackWatchdogDecision.decide(
            isPlaybackRequested: isPlaybackRequested,
            lastConfirmedAdvanceAt: lastConfirmedAdvanceAt,
            now: monotonicNow()
        ) {
        case .none:
            return
        case .showBuffering:
            hasConfirmedPlaybackAdvance = false
            stablePlaybackStartedAt = nil
            transitionPlaybackState(to: .buffering)
            updateNowPlaying()
        case .recover:
            beginPlaybackRecovery(for: .stalled)
        }
    }

    private func beginPlaybackRecovery(
        for fault: PlaybackRecoveryFault
    ) {
        guard isPlaybackRequested,
            playbackRecoveryTask == nil,
            let preparation
        else {
            return
        }
        let isStreaming =
            preparation.sessionID != nil && activeAccount != nil
        let isTranscoded: Bool
        switch preparation.source {
        case .direct:
            isTranscoded = false
        case .hls:
            isTranscoded = true
        }
        let effectiveFault: PlaybackRecoveryFault
        if fault == .stalled || fault == .itemFailure,
            let localURL = currentLocalPlaybackURL()
        {
            effectiveFault = .localEndpointFailure(localURL)
        } else {
            effectiveFault = fault
        }
        let action = playbackRecoveryPolicy.action(
            for: effectiveFault,
            isStreaming: isStreaming,
            isTranscoded: isTranscoded
        )
        guard action != .fail else {
            failPlaybackRecovery()
            return
        }

        transitionPlaybackState(to: .buffering)
        updateNowPlaying()
        record(.started(.recoverPlayback, category: .playback))
        let operationGeneration = generation
        playbackRecoveryTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.performPlaybackRecovery(
                action,
                operationGeneration: operationGeneration
            )
            guard self.generation == operationGeneration else {
                return
            }
            self.playbackRecoveryTask = nil
        }
    }

    private func performPlaybackRecovery(
        _ action: PlaybackRecoveryAction,
        operationGeneration: UInt64
    ) async {
        let recoveryTime = currentTime
        switch action {
        case .rebuildCurrentSource:
            do {
                try await rebuildQueue(
                    at: recoveryTime, recoveringPlayback: true)
                guard generation == operationGeneration,
                    !Task.isCancelled,
                    isPlaybackRequested
                else {
                    return
                }
                currentTime = recoveryTime
                resumeAfterPlaybackRecovery()
                record(.completed(.recoverPlayback, category: .playback))
            } catch {
                guard generation == operationGeneration,
                    !Task.isCancelled
                else {
                    return
                }
                if let seekError = error as? PlaybackRecoverySeekError {
                    record(
                        .failed(
                            .recoverPlayback, category: .playback,
                            failureCode: seekError.diagnosticCode(
                                replacementSession: false)))
                }
                let isStreaming =
                    preparation?.sessionID != nil && activeAccount != nil
                let isTranscoded: Bool
                switch preparation?.source {
                case .hls:
                    isTranscoded = true
                case .direct, .none:
                    isTranscoded = false
                }
                let fallback = playbackRecoveryPolicy.action(
                    for: .itemFailure,
                    isStreaming: isStreaming,
                    isTranscoded: isTranscoded
                )
                await performPlaybackRecovery(
                    fallback,
                    operationGeneration: operationGeneration
                )
            }
        case .reopenSession(let preference):
            await reopenPlaybackSession(
                preference: preference,
                recoveryTime: recoveryTime,
                operationGeneration: operationGeneration
            )
        case .fallbackFromLocal(let failedURL):
            guard let accountID = activeAccount?.id,
                await service.reportServerTransportFailure(
                    url: failedURL,
                    accountID: accountID
                )
            else {
                failPlaybackRecovery()
                return
            }
            await reopenPlaybackSession(
                preference: .automatic,
                recoveryTime: recoveryTime,
                operationGeneration: operationGeneration
            )
        case .fail:
            failPlaybackRecovery()
        }
    }

    private func currentLocalPlaybackURL() -> URL? {
        guard let account = activeAccount,
            let local = account.localServer,
            let asset = player?.currentItem?.asset as? AVURLAsset,
            Self.isURL(asset.url, under: local.url)
        else {
            return nil
        }
        return asset.url
    }

    private static func isURL(_ url: URL, under serverURL: URL) -> Bool {
        guard
            let value = URLComponents(
                url: url,
                resolvingAgainstBaseURL: false
            ),
            let server = URLComponents(
                url: serverURL,
                resolvingAgainstBaseURL: false
            )
        else {
            return false
        }
        return value.scheme == server.scheme
            && value.host == server.host
            && value.port == server.port
            && value.path.hasPrefix(server.path)
    }

    private func reopenPlaybackSession(
        preference: PlaybackPreference,
        recoveryTime: Double,
        operationGeneration: UInt64
    ) async {
        guard let account = activeAccount,
            let itemID,
            let previousPreparation = preparation,
            let previousSessionID = previousPreparation.sessionID
        else {
            failPlaybackRecovery()
            return
        }

        do {
            let replacement = try await service.openPlayback(
                for: account,
                itemID: itemID,
                preference: preference,
                deviceInfo: Self.deviceInfo()
            )
            guard generation == operationGeneration,
                !Task.isCancelled,
                isPlaybackRequested
            else {
                if let replacementSessionID = replacement.sessionID,
                    replacementSessionID != previousSessionID
                {
                    try? await service.closePlayback(
                        for: account,
                        sessionID: replacementSessionID
                    )
                }
                return
            }

            let clampedRecoveryTime = min(
                max(recoveryTime, 0),
                replacement.duration
            )
            do {
                try await rebuildQueue(
                    at: clampedRecoveryTime, recoveringPlayback: true,
                    replacement: replacement)
            } catch {
                if generation == operationGeneration, !Task.isCancelled,
                    let seekError = error as? PlaybackRecoverySeekError
                {
                    failPlaybackRecovery(
                        AppFailure(
                            .recoverPlayback,
                            seekError == .timedOut
                                ? .timeout : .mediaUnavailable
                        ),
                        diagnosticCode: seekError.diagnosticCode(
                            replacementSession: true))
                }
                if let replacementSessionID = replacement.sessionID,
                    replacementSessionID != previousSessionID
                {
                    try? await service.closePlayback(
                        for: account,
                        sessionID: replacementSessionID
                    )
                }
                if error is PlaybackRecoverySeekError { return }
                throw error
            }
            guard generation == operationGeneration,
                !Task.isCancelled,
                isPlaybackRequested
            else {
                if let replacementSessionID = replacement.sessionID,
                    replacementSessionID != previousSessionID
                {
                    try? await service.closePlayback(
                        for: account,
                        sessionID: replacementSessionID
                    )
                }
                return
            }
            preparation = replacement
            title = replacement.title
            duration = replacement.duration
            currentTime = clampedRecoveryTime
            resumeAfterPlaybackRecovery()
            record(.completed(.recoverPlayback, category: .playback))
            if replacement.sessionID != previousSessionID {
                try? await service.closePlayback(
                    for: account,
                    sessionID: previousSessionID
                )
            }
        } catch let error as AppServiceError {
            guard generation == operationGeneration,
                !Task.isCancelled
            else {
                return
            }
            failPlaybackRecovery(
                AppFailure(operation: .recoverPlayback, serviceError: error)
            )
        } catch {
            guard generation == operationGeneration,
                !Task.isCancelled
            else {
                return
            }
            failPlaybackRecovery()
        }
    }

    private func resumeAfterPlaybackRecovery() {
        hasConfirmedPlaybackAdvance = false
        stablePlaybackStartedAt = nil
        lastObservedWholeBookTime = currentTime
        lastConfirmedAdvanceAt = monotonicNow()
        transitionPlaybackState(to: .buffering)
        player?.playImmediately(atRate: rate)
        updateAutomaticDownloadBandwidth()
        updateNowPlaying()
    }

    private func failPlaybackRecovery(
        _ failure: AppFailure = .mediaUnavailable,
        diagnosticCode: DiagnosticFailureCode = .playbackRecoveryExhausted
    ) {
        playbackRequested = false
        pendingPlaybackStartSpan?.end(failure.remoteTelemetryOutcome)
        pendingPlaybackStartSpan = nil
        cancelPlaybackWatchdog()
        player?.pause()
        transitionPlaybackState(to: .failed(failure))
        updateAutomaticDownloadBandwidth()
        updateNowPlaying()
        record(
            .failed(
                .recoverPlayback,
                category: .playback,
                failureCode: diagnosticCode
            )
        )
    }

    private func notifyAutomaticDownloadProgress(force: Bool = false) {
        guard
            automaticDownloadBandwidthDecision
                == .allowAutomaticDownloads,
            let automaticDownloadHandler,
            let detail = activeDownloadDetail,
            let account = activeAccount,
            let preparation
        else {
            return
        }
        let signal = AutomaticDownloadSignal(
            chapterID: currentChapter?.id,
            fileIndex: currentAudioFileIndex
        )
        guard force || signal != lastAutomaticDownloadSignal else {
            return
        }
        lastAutomaticDownloadSignal = signal
        let ranges: [AutomaticDownloadFileRange]
        switch preparation.source {
        case .direct(let tracks):
            ranges = tracks.enumerated().map { index, track in
                AutomaticDownloadFileRange(
                    index: index,
                    start: track.startOffset,
                    end: track.startOffset + track.duration
                )
            }
        case .hls:
            ranges = []
        }
        let activity = AutomaticDownloadActivity(
            kind: .progress,
            detail: detail,
            account: account,
            currentTime: currentTime,
            chapters: preparation.chapters,
            fileRanges: ranges
        )
        Task { @MainActor in
            await automaticDownloadHandler(activity)
        }
    }

    private func updateAutomaticDownloadBandwidth(
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) {
        guard let player,
            activeAccount != nil,
            activeDownloadDetail != nil,
            preparation != nil
        else {
            return
        }
        if automaticCachedPlaybackWindow != nil {
            guard
                automaticDownloadBandwidthDecision
                    != .allowAutomaticDownloads
            else {
                return
            }
            automaticDownloadBandwidthDecision = .allowAutomaticDownloads
            if isPlaybackRequested {
                notifyAutomaticDownloadProgress(force: true)
            } else {
                notifyAutomaticDownloadBandwidthReleased()
            }
            return
        }
        let decision = automaticDownloadPlaybackGate.decision(
            isPlayingIntent: isPlaybackRequested,
            timeControlStatus: player.timeControlStatus,
            now: now
        )
        guard decision != automaticDownloadBandwidthDecision else {
            return
        }
        automaticDownloadBandwidthDecision = decision
        switch decision {
        case .reserveForPlayback:
            notifyAutomaticDownloadActivity(
                kind: .playbackNeedsBandwidth
            )
        case .allowAutomaticDownloads:
            if isPlaybackRequested {
                notifyAutomaticDownloadProgress(force: true)
            } else {
                notifyAutomaticDownloadBandwidthReleased()
            }
        }
    }

    private func notifyAutomaticDownloadBandwidthReleased() {
        notifyAutomaticDownloadActivity(
            kind: .playbackReleasedBandwidth
        )
    }

    private func notifyAutomaticDownloadActivity(
        kind: AutomaticDownloadActivityKind
    ) {
        guard
            let automaticDownloadHandler,
            let detail = activeDownloadDetail,
            let account = activeAccount,
            let preparation
        else {
            return
        }
        let activity = AutomaticDownloadActivity(
            kind: kind,
            detail: detail,
            account: account,
            currentTime: currentTime,
            chapters: preparation.chapters,
            fileRanges: []
        )
        Task { @MainActor in
            await automaticDownloadHandler(activity)
        }
    }

    private func notifyAutomaticDownloadFinished() {
        guard
            let automaticDownloadHandler,
            let detail = activeDownloadDetail,
            let account = activeAccount,
            let preparation
        else {
            return
        }
        let activity = AutomaticDownloadActivity(
            kind: .bookFinished,
            detail: detail,
            account: account,
            currentTime: duration,
            chapters: preparation.chapters,
            fileRanges: []
        )
        Task { @MainActor in
            await automaticDownloadHandler(activity)
        }
    }

    private func handlePlaybackQueueEnded() async {
        guard automaticCachedPlaybackWindow != nil else {
            await playbackEnded()
            return
        }
        await continueBeyondCachedWindow(
            operationGeneration: generation
        )
    }

    private func continueBeyondCachedWindow(
        operationGeneration: UInt64,
        requestedTime: Double? = nil,
        resumePlayback: Bool = true
    ) async {
        guard generation == operationGeneration,
            let window = automaticCachedPlaybackWindow,
            let accountID,
            let itemID
        else {
            return
        }
        guard requestedTime != nil || isPlaybackRequested else { return }

        if var activeOperation = cachedContinuationOperation,
            activeOperation.generation == operationGeneration
        {
            activeOperation.requestedTime =
                requestedTime ?? activeOperation.requestedTime
            activeOperation.resumePlayback =
                activeOperation.resumePlayback || resumePlayback
            cachedContinuationOperation = activeOperation
            return
        }
        let continuationOperation = CachedContinuationOperation(
            id: UUID(),
            generation: operationGeneration,
            requestedTime: requestedTime,
            resumePlayback: resumePlayback
        )
        cachedContinuationOperation = continuationOperation
        defer {
            if cachedContinuationOperation?.id == continuationOperation.id {
                cachedContinuationOperation = nil
            }
        }

        let continuationTime = min(
            max(continuationOperation.requestedTime ?? window.endTime, 0),
            duration
        )
        guard
            continuationOperation.requestedTime != nil
                || continuationTime < duration - 0.001
        else {
            await playbackEnded()
            return
        }

        if let resolver = automaticCachedWindowResolver {
            let extended = await resolver(
                accountID,
                itemID,
                continuationTime + 0.001
            )
            guard generation == operationGeneration else {
                automaticCachePinReleaser?(extended?.pin)
                return
            }
            let usableExtension: AutomaticCachedPlaybackWindow?
            if let extended,
                extended.startTime <= continuationTime,
                extended.endTime > continuationTime + 0.001
            {
                usableExtension = extended
            } else {
                automaticCachePinReleaser?(extended?.pin)
                usableExtension = nil
            }
            if let extended = usableExtension {
                automaticCachedPlaybackWindow = extended
                guard let previous = preparation else {
                    automaticCachePinReleaser?(window.pin)
                    automaticCachePinReleaser?(extended.pin)
                    automaticCachedPlaybackWindow = nil
                    fail(.mediaUnavailable)
                    return
                }
                preparation = AppPlaybackPreparation(
                    sessionID: nil,
                    itemID: previous.itemID,
                    title: previous.title,
                    duration: previous.duration,
                    currentTime: continuationTime,
                    chapters: previous.chapters,
                    source: .direct(extended.tracks)
                )
                do {
                    try await rebuildQueue(at: continuationTime)
                    automaticCachePinReleaser?(window.pin)
                    guard generation == operationGeneration else { return }
                    awaitingCachedContinuation = false
                    let shouldResume =
                        cachedContinuationOperation?.resumePlayback
                        ?? continuationOperation.resumePlayback
                    currentTime = continuationTime
                    state = shouldResume ? .ready : .paused
                    if shouldResume {
                        await play()
                    }
                    return
                } catch {
                    resetPlayer()
                    automaticCachePinReleaser?(window.pin)
                    releaseAutomaticCachedPlaybackWindow()
                    fail(.mediaUnavailable)
                    return
                }
            }
        }

        let shouldResume =
            cachedContinuationOperation?.resumePlayback
            ?? continuationOperation.resumePlayback

        switch cachedStreamingPreparation {
        case .ready(let remote):
            await activateStreamingContinuation(
                remote,
                at: continuationTime,
                operationGeneration: operationGeneration,
                resumePlayback: shouldResume
            )
        case .failed(let failure):
            guard !cachedStreamingRetryAttempted,
                let activeDownloadDetail,
                let activeAccount
            else {
                fail(failure)
                return
            }
            prepareStreamingContinuation(
                detail: activeDownloadDetail,
                account: activeAccount,
                isBoundaryRetry: true
            )
            waitForCachedStreamingContinuation(
                operationGeneration: operationGeneration,
                resumePlayback: shouldResume
            )
        case nil:
            waitForCachedStreamingContinuation(
                operationGeneration: operationGeneration,
                resumePlayback: shouldResume
            )
        }
    }

    private func waitForCachedStreamingContinuation(
        operationGeneration: UInt64,
        resumePlayback: Bool
    ) {
        awaitingCachedContinuation = true
        cachedContinuationShouldResume = resumePlayback
        transitionPlaybackState(to: .buffering)
        updateNowPlaying()
        cachedContinuationTimeoutTask?.cancel()
        cachedContinuationTimeoutTask = Task {
            @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled,
                let self,
                self.generation == operationGeneration,
                self.awaitingCachedContinuation
            else {
                return
            }
            self.generation &+= 1
            self.awaitingCachedContinuation = false
            self.fail(.playbackUnavailable)
        }
    }

    private func activateStreamingContinuation(
        _ remote: AppPlaybackPreparation,
        at continuationTime: Double,
        operationGeneration: UInt64,
        resumePlayback: Bool = true
    ) async {
        guard generation == operationGeneration,
            remote.itemID == itemID
        else {
            if let sessionID = remote.sessionID, let activeAccount {
                try? await service.closePlayback(
                    for: activeAccount,
                    sessionID: sessionID
                )
            }
            return
        }
        awaitingCachedContinuation = true
        cachedContinuationTimeoutTask?.cancel()
        cachedContinuationTimeoutTask = nil
        persistPosition()
        await finishStatisticsSession()
        guard generation == operationGeneration else { return }
        localAccountID = nil
        localPlaybackSession = nil
        preparation = remote
        duration = remote.duration
        currentTime = min(max(continuationTime, 0), remote.duration)
        do {
            try await rebuildQueue(at: currentTime)
            guard generation == operationGeneration else { return }
            awaitingCachedContinuation = false
            releaseAutomaticCachedPlaybackWindow()
            cachedStreamingPreparation = nil
            let shouldResume =
                resumePlayback
                || cachedContinuationOperation?.resumePlayback == true
                || isPlaybackRequested
            state = shouldResume ? .ready : .paused
            if shouldResume {
                await play()
            }
            await loadBookmarks()
        } catch {
            fail(.mediaUnavailable)
        }
    }

    private func playbackEnded() async {
        guard state != .ended else { return }
        let operationGeneration = generation
        recordStatisticsSample(isAudibleAndAdvancing: false)
        playbackRequested = false
        pendingPlaybackStartSpan?.end(.succeeded)
        pendingPlaybackStartSpan = nil
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        currentTime = duration
        setSleepTimer(minutes: nil)
        persistPosition()
        releaseAutomaticCachedPlaybackWindow()
        resetCachedStreamingContinuation()
        state = .ended
        resetPlayer()
        nowPlayingCoordinator.clear()
        notifyAutomaticDownloadFinished()
        if preparation?.sessionID != nil {
            await syncProgress()
        }
        guard generation == operationGeneration else { return }
        await recordNaturalCompletion()
        guard generation == operationGeneration else { return }
        await finishStatisticsSession()
        guard generation == operationGeneration else { return }
        await closeActiveSession()
    }

    private var statisticsSessionID: PlaybackSessionID? {
        preparation?.sessionID ?? localPlaybackSession?.id
    }

    private func recordStatisticsSample(
        isAudibleAndAdvancing: Bool
    ) {
        #if BLEAT_STATISTICS_RECORDING_DISABLED
            return
        #endif
        guard let accountID,
            let itemID,
            let sessionID = statisticsSessionID,
            duration.isFinite,
            duration > 0
        else {
            return
        }
        let sample = StatisticsPlaybackSample(
            accountID: accountID,
            itemID: itemID,
            sessionID: sessionID,
            observedAt: Date(),
            monotonicTime: monotonicNow(),
            wholeBookPosition: currentTime,
            playbackRate: Double(rate),
            playbackGeneration: generation,
            isAudibleAndAdvancing: isAudibleAndAdvancing,
            chapter: currentChapter,
            title: title,
            author: author,
            duration: duration
        )
        let previousTask = statisticsRecordingTask
        statisticsRecordingTask = Task { [service] in
            _ = await previousTask?.result
            try? await service.recordStatisticsSample(sample)
        }
    }

    private func finishStatisticsSession() async {
        guard let sessionID = statisticsSessionID else {
            return
        }
        recordStatisticsSample(isAudibleAndAdvancing: false)
        _ = await statisticsRecordingTask?.result
        statisticsRecordingTask = nil
        try? await service.finishStatisticsSession(sessionID)
    }

    private func recordNaturalCompletion() async {
        guard let accountID,
            let itemID,
            duration.isFinite,
            duration > 0
        else {
            return
        }
        try? await service.recordCompletion(
            CompletionMilestone(
                accountID: accountID,
                itemID: itemID,
                completedAt: Date(),
                duration: duration,
                title: title,
                author: author,
                evidence: .naturalEnd
            )
        )
    }

    private func persistPosition() {
        guard let accountID = localAccountID ?? activeAccount?.id,
            let itemID, let preparation
        else {
            return
        }
        do {
            try positionStore.save(
                currentTime,
                accountID: accountID,
                itemID: itemID
            )
            guard preparation.sessionID == nil else {
                lastPersistedTime = currentTime
                return
            }
            guard let localPlaybackSession else {
                syncState = .failed
                return
            }
            let updated = try localPlaybackSession.updating(
                currentTime: min(max(currentTime, 0), duration)
            )
            try localSessionStore.save(
                updated,
                accountID: accountID
            )
            self.localPlaybackSession = updated
            lastPersistedTime = currentTime
        } catch {
            syncState = .failed
        }
    }

    private func syncProgress() async {
        persistPosition()
        let previousTask = progressSyncOperation?.task
        let expectedAccountID = accountID
        let expectedSessionID = preparation?.sessionID
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self,
                self.accountID == expectedAccountID,
                self.preparation?.sessionID == expectedSessionID
            else { return }
            await self.performProgressSync()
        }
        let operation = PlaybackProgressSyncOperation(task: task)
        progressSyncOperation = operation
        await task.value
        if progressSyncOperation?.id == operation.id {
            progressSyncOperation = nil
        }
    }

    private func performProgressSync() async {
        guard let preparation else { return }
        guard preparation.sessionID != nil else {
            return
        }
        if let close = activeSessionClose,
            close.accountID == accountID,
            close.sessionID == preparation.sessionID
        {
            switch await close.task.value {
            case .success:
                return
            case .failure:
                break
            }
        }
        await diagnostics.record(
            .started(.syncPlayback, category: .sync)
        )
        let position = min(max(currentTime, 0), preparation.duration)
        guard let activeAccount,
            let sessionID = preparation.sessionID
        else {
            return
        }
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .playbackProgressSync,
            source: .remote
        )
        var telemetryOutcome = RemoteTelemetryOutcome.cancelled
        defer { telemetrySpan.end(telemetryOutcome) }
        await finishStatisticsSession()
        let listeningDelta =
            (try? await service.pendingStatisticsRealSeconds(
                accountID: activeAccount.id,
                sessionID: sessionID
            )) ?? 0
        syncState = .syncing
        do {
            try await service.syncPlayback(
                for: activeAccount,
                sessionID: sessionID,
                currentTime: position,
                duration: preparation.duration,
                timeListened: listeningDelta
            )
            guard self.preparation?.sessionID == sessionID else {
                return
            }
            try await service.confirmStatisticsSync(
                accountID: activeAccount.id,
                sessionID: sessionID,
                realSeconds: listeningDelta
            )
            lastAttemptedSyncTime = position
            syncState = .idle
            telemetryOutcome = .succeeded
            await diagnostics.record(
                .completed(.syncPlayback, category: .sync)
            )
        } catch let error {
            guard self.preparation?.sessionID == sessionID else {
                return
            }
            if listeningDelta > 0,
                Self.isAmbiguousStatisticsSyncFailure(error)
            {
                try? await service.markStatisticsSyncUncertain(
                    accountID: activeAccount.id,
                    sessionID: sessionID,
                    realSeconds: listeningDelta
                )
            }
            syncState = .failed
            telemetryOutcome =
                AppFailure(
                    operation: .updateProgress,
                    serviceError: error
                ).remoteTelemetryOutcome
            await diagnostics.record(
                .failed(
                    .syncPlayback,
                    category: .sync,
                    failureCode: .progressUnavailable
                )
            )
        }
    }

    private static func isAmbiguousStatisticsSyncFailure(
        _ error: AppServiceError
    ) -> Bool {
        switch error {
        case .playbackSync(.requestFailed):
            true
        case .playbackSync(
            .authenticationFailed(.requestTransportFailed)
        ):
            true
        default:
            false
        }
    }

    private func reconciledDownloadedPosition(
        savedPosition: Double?,
        baseline: LibraryBookProgress?,
        remote: LibraryBookProgress?,
        duration: Double
    ) -> Double {
        switch DownloadedPositionReconciler.decide(
            savedPosition: savedPosition,
            baseline: baseline,
            remote: remote,
            duration: duration
        ) {
        case .conflict(let localTime, let serverTime):
            positionConflict = PlaybackPositionConflict(
                localTime: localTime,
                serverTime: serverTime
            )
            return localTime
        case .server(let serverTime):
            if let localAccountID, let itemID {
                try? positionStore.save(
                    serverTime,
                    accountID: localAccountID,
                    itemID: itemID
                )
            }
            return serverTime
        case .local(let localTime):
            return localTime
        }
    }

    private var currentSleepChapter: PlaybackChapter? {
        guard let preparation else {
            return nil
        }
        return PlaybackChapterSleepDecision.target(
            chapters: preparation.chapters,
            currentTime: currentTime,
            duration: duration
        )
    }

    private func rearmChapterSleepTimer(at time: Double) {
        guard case .endOfChapter = sleepTimer else { return }
        sleepTimer = PlaybackChapterSleepDecision.target(
            chapters: chapters,
            currentTime: time,
            duration: duration
        ).map(PlaybackSleepTimer.endOfChapter)
    }

    private func resumePlayback(afterRewindingTo target: Double) async {
        await performSeek(
            to: target,
            preservingPendingPlaybackStart: true
        )
        guard state == .paused || state == .ready else {
            pendingPlaybackStartSpan?.end(.cancelled)
            pendingPlaybackStartSpan = nil
            return
        }
        play(preservingPendingPlaybackStart: true)
    }

    func syncPendingLocalSessions(for account: ServerAccount) async {
        guard !localSessionSyncInProgress else { return }
        localSessionSyncInProgress = true
        defer { localSessionSyncInProgress = false }
        if localAccountID == account.id {
            await finishStatisticsSession()
        }
        await diagnostics.record(
            .started(.syncLocalSessions, category: .sync)
        )
        do {
            let pending = try localSessionStore.pending(
                accountID: account.id
            )
            if !pending.isEmpty {
                let measured = try await localSessionsWithListeningTime(
                    pending,
                    accountID: account.id
                )
                let results = try await service.syncLocalPlaybackSessions(
                    for: account,
                    sessions: measured.sessions,
                    deviceInfo: Self.deviceInfo()
                )
                let acknowledged = Set(
                    results.filter(\.success).map(\.id)
                )
                for sessionID in acknowledged {
                    try await service.confirmStatisticsSync(
                        accountID: account.id,
                        sessionID: sessionID,
                        realSeconds: measured.deltas[sessionID] ?? 0
                    )
                }
                try localSessionStore.removeAcknowledged(
                    accountID: account.id,
                    sessions: pending.filter { acknowledged.contains($0.id) }
                )
                await diagnostics.record(
                    .completed(
                        .syncLocalSessions,
                        category: .sync,
                        count: results.count
                    )
                )
            } else {
                await diagnostics.record(
                    .completed(
                        .syncLocalSessions,
                        category: .sync,
                        count: 0
                    )
                )
            }
        } catch {
            // The durable outbox remains intact for the next retry.
            await diagnostics.record(
                .failed(
                    .syncLocalSessions,
                    category: .sync,
                    failureCode: .progressUnavailable
                )
            )
            return
        }
        await syncPendingBookmarks(for: account)
    }

    private func localSessionsWithListeningTime(
        _ sessions: [LocalPlaybackSession],
        accountID: AccountID
    ) async throws -> (
        sessions: [LocalPlaybackSession],
        deltas: [PlaybackSessionID: Double]
    ) {
        var measured: [LocalPlaybackSession] = []
        var deltas: [PlaybackSessionID: Double] = [:]
        measured.reserveCapacity(sessions.count)
        for session in sessions {
            let listening = try await service.statisticsSessionListeningTime(
                accountID: accountID,
                sessionID: session.id
            )
            measured.append(
                try session.updating(
                    currentTime: session.currentTime,
                    // Local-session uploads replace the server total, unlike
                    // online synchronization which adds an acknowledged delta.
                    timeListening: max(session.timeListening, listening.total),
                    now: Date(
                        timeIntervalSince1970: Double(
                            session.updatedAtMilliseconds) / 1_000)
                )
            )
            deltas[session.id] = listening.pending
        }
        return (measured, deltas)
    }

    func removeLocalData(for accountID: AccountID) {
        try? localSessionStore.removeAll(accountID: accountID)
        try? bookmarkMutationStore.removeAll(accountID: accountID)
    }

    private func syncPendingBookmarks(for account: ServerAccount) async {
        let queued: [QueuedBookmarkMutation]
        do {
            queued = try bookmarkMutationStore.mutations(
                accountID: account.id
            )
        } catch {
            return
        }
        for mutation in queued {
            guard
                await reconcileBookmarkMutation(
                    mutation,
                    account: account
                )
            else {
                try? bookmarkMutationStore.markFailed(mutation.id)
                break
            }
            try? bookmarkMutationStore.remove(mutation.id)
        }
        guard bookmarkAccountID == account.id, let itemID else {
            return
        }
        pendingBookmarkMutations =
            (try? bookmarkMutationStore.mutations(
                accountID: account.id,
                itemID: itemID
            )) ?? []
    }

    private func reconcileBookmarkMutation(
        _ mutation: QueuedBookmarkMutation,
        account: ServerAccount
    ) async -> Bool {
        do {
            let remote = try await service.bookmarks(
                for: account,
                itemID: mutation.itemID
            )
            switch BookmarkReconciliationDecision.decide(
                mutation: mutation,
                remote: remote
            ) {
            case .complete:
                return true
            case .create(let title):
                _ = try await service.createBookmark(
                    for: account,
                    itemID: mutation.itemID,
                    time: mutation.time,
                    title: title
                )
            case .rename(let existing, let title):
                _ = try await service.renameBookmark(
                    for: account,
                    bookmark: existing,
                    title: title
                )
            case .delete(let existing):
                try await service.deleteBookmark(
                    for: account,
                    bookmark: existing
                )
            case .invalid:
                return false
            }
            return true
        } catch {
            return false
        }
    }

    private func beginLocalPlaybackSession(
        detail: LibraryBookDetail,
        accountID: AccountID
    ) throws {
        let existing = try localSessionStore.session(
            accountID: accountID,
            itemID: detail.id
        )
        let session: LocalPlaybackSession
        if let existing,
            abs(existing.duration - duration) <= 1
        {
            session = try existing.updating(currentTime: currentTime)
        } else {
            session = try LocalPlaybackSession.makeBookSession(
                libraryID: detail.libraryID,
                libraryItemID: detail.id,
                bookID: detail.bookID,
                title: detail.title,
                author: detail.authors.map(\.name).joined(separator: ", "),
                chapters: detail.chapters,
                duration: duration,
                currentTime: currentTime
            )
        }
        try localSessionStore.save(session, accountID: accountID)
        localPlaybackSession = session
    }

    private func refreshConflictAfterRejectedLocalProgress(
        account: ServerAccount,
        session: LocalPlaybackSession
    ) async {
        guard
            let remote = try? await service.bookProgress(
                for: account,
                itemID: session.libraryItemID
            ),
            remote.lastUpdateMilliseconds > session.updatedAtMilliseconds,
            abs(remote.currentTime - session.currentTime) > 1
        else {
            return
        }
        player?.pause()
        playbackRequested = false
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        state = .paused
        positionConflict = PlaybackPositionConflict(
            localTime: session.currentTime,
            serverTime: min(max(remote.currentTime, 0), session.duration)
        )
    }

    private static func deviceInfo() -> PlaybackDeviceInfo {
        PlaybackDeviceInfo(
            deviceID: InstallationIdentifierStore().identifier,
            clientName: "Bleat",
            clientVersion: Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "0.1",
            manufacturer: "Apple",
            model: PlatformDevice.model
        )
    }

    #if os(iOS)
        func handleInterruption(
            typeValue: UInt?,
            optionsValue: UInt
        ) {
            guard let typeValue,
                let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else {
                return
            }
            switch type {
            case .began:
                let wasPlaybackRequested = isPlaybackRequested
                pause()
                resumeAfterInterruption = wasPlaybackRequested
            case .ended:
                let options = AVAudioSession.InterruptionOptions(
                    rawValue: optionsValue
                )
                let shouldResume =
                    resumeAfterInterruption
                    && options.contains(.shouldResume)
                resumeAfterInterruption = false
                if shouldResume { requestPlay() }
            @unknown default:
                resumeAfterInterruption = false
                pause()
            }
        }

        func handleRouteChange(reasonValue: UInt?) {
            guard let reasonValue,
                let reason = AVAudioSession.RouteChangeReason(
                    rawValue: reasonValue
                ),
                reason == .oldDeviceUnavailable
            else {
                return
            }
            pause()
        }
    #endif

    func handleMediaServicesReset() async {
        guard !isAccountSwitchShutdownInProgress,
            preparation != nil,
            let intent = PlaybackMediaServicesResetIntent.decide(for: state)
        else {
            return
        }
        generation &+= 1
        let operationGeneration = generation
        let recoveryTime = currentTime
        playbackRequested = false
        cancelPlaybackWatchdog()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
        player?.pause()
        state = .preparing
        do {
            guard try await configureAudioSession(for: operationGeneration)
            else { return }
            try await rebuildQueue(at: recoveryTime)
            guard generation == operationGeneration else {
                return
            }
            currentTime = recoveryTime
            switch intent {
            case .play:
                state = .ready
                playbackRequested = true
                startPlaybackWatchdog()
                resumeAfterPlaybackRecovery()
            case .pause:
                state = .paused
            }
            updateAutomaticDownloadBandwidth()
            updateNowPlaying()
        } catch {
            guard generation == operationGeneration else {
                return
            }
            resetPlayer()
            if let failure = error as? AudioSessionFailure {
                audioSessionFailure = failure
                state = .failed(
                    AppFailure(.recoverPlayback, .audioSession(failure)))
                record(failure.diagnosticEvent(.activateAudioSession))
            } else {
                state = .failed(.mediaUnavailable)
            }
            updateNowPlaying()
        }
    }

    private func updateNowPlaying() {
        guard let itemID, hasActiveBook else {
            return
        }
        let currentChapterIndex = currentChapter.flatMap { chapter in
            chapters.firstIndex { $0.id == chapter.id }
        }
        nowPlayingCoordinator.publish(
            NowPlayingSnapshot(
                accountID: accountID,
                itemID: itemID,
                title: title,
                author: author,
                narrator: narrator,
                coverURL: coverURL,
                coverLoadPolicy: coverLoadPolicy,
                currentTime: currentTime,
                duration: duration,
                rate: rate,
                isPlaying: isPlaying,
                isPlaybackRequested: isPlaybackRequested,
                isPlaybackAvailable: isPlaybackControlAvailable
                    || resumeSelection != nil,
                canPerformPreviousCommand: canPerformHeadphoneCommand(
                    previousCommandAction
                ),
                canPerformNextCommand: canPerformHeadphoneCommand(
                    nextCommandAction
                ),
                currentChapterIndex: currentChapterIndex,
                currentChapterTitle: currentChapter?.title,
                chapterCount: chapters.count
            )
        )
    }

    var isPlaybackControlAvailable: Bool {
        guard preparation != nil else {
            return false
        }
        switch state {
        case .ready, .buffering, .playing, .paused:
            return true
        case .idle, .preparing, .ended, .failed:
            return false
        }
    }

    var isPlaybackToggleAvailable: Bool {
        guard !isAccountSwitchShutdownInProgress else { return false }
        if preparation != nil { return isPlaybackControlAvailable }
        return state == .paused && resumeSelection != nil
            && resumeSelectionHandler != nil
    }

    func handleRemoteCommand(
        _ command: PlaybackRemoteCommand
    ) -> PlaybackRemoteCommandOutcome {
        let operation: DiagnosticOperation =
            command == .play || command == .toggle
            ? .remotePlayCommand : .remoteCommand
        record(.started(operation, category: .playback))
        let outcome = performRemoteCommand(command)
        switch outcome {
        case .accepted: record(.completed(operation, category: .playback))
        case .unavailable:
            record(
                .failed(
                    operation, category: .playback,
                    failureCode: .remoteCommandUnavailable))
        case .invalid:
            record(
                .failed(
                    operation, category: .playback,
                    failureCode: .remoteCommandInvalid))
        }
        return outcome
    }

    private func performRemoteCommand(
        _ command: PlaybackRemoteCommand
    ) -> PlaybackRemoteCommandOutcome {
        guard !isAccountSwitchShutdownInProgress else {
            return .unavailable
        }
        if preparation == nil, command == .play || command == .toggle {
            return resumeSelectionHandler?() ?? .unavailable
        }
        switch command {
        case .play:
            guard isPlaybackControlAvailable, !isPlaybackRequested else {
                return .unavailable
            }
            return requestPlay()
        case .pause:
            guard isPlaybackControlAvailable, isPlaybackRequested else {
                return .unavailable
            }
            pause()
        case .toggle:
            guard isPlaybackControlAvailable else {
                return .unavailable
            }
            togglePlayback()
        case .skipBackward:
            guard isPlaybackControlAvailable else {
                return .unavailable
            }
            Task { @MainActor [weak self] in
                await self?.skipBackward()
            }
        case .skipForward:
            guard isPlaybackControlAvailable else {
                return .unavailable
            }
            Task { @MainActor [weak self] in
                await self?.skipForward()
            }
        case .previous:
            return handleHeadphoneCommand(previousCommandAction)
        case .next:
            return handleHeadphoneCommand(nextCommandAction)
        case .previousChapter:
            guard isPlaybackControlAvailable,
                canMoveToPreviousChapter
            else {
                return .unavailable
            }
            Task { @MainActor [weak self] in
                await self?.previousChapter()
            }
        case .nextChapter:
            guard isPlaybackControlAvailable, canMoveToNextChapter else {
                return .unavailable
            }
            Task { @MainActor [weak self] in
                await self?.nextChapter()
            }
        case .seek(let position):
            guard position.isFinite,
                (0...duration).contains(position)
            else {
                return .invalid
            }
            guard isPlaybackControlAvailable else {
                return .unavailable
            }
            Task { @MainActor [weak self] in
                await self?.seek(to: position)
            }
        case .setRate(let requestedRate):
            guard requestedRate.isFinite,
                (0.5...3).contains(requestedRate)
            else {
                return .invalid
            }
            guard isPlaybackControlAvailable else {
                return .unavailable
            }
            setRate(requestedRate)
        }
        return .accepted
    }

    private func handleHeadphoneCommand(
        _ action: HeadphoneCommandAction
    ) -> PlaybackRemoteCommandOutcome {
        handleRemoteCommand(action.remoteCommand)
    }

    private func canPerformHeadphoneCommand(
        _ action: HeadphoneCommandAction
    ) -> Bool {
        action.isAvailable(
            canMoveToPreviousChapter: canMoveToPreviousChapter,
            canMoveToNextChapter: canMoveToNextChapter
        )
    }

    private func seek(
        _ player: AVPlayer,
        to seconds: Double
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            player.seek(
                to: CMTime(seconds: seconds, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { finished in
                continuation.resume(returning: finished)
            }
        }
    }
}

enum AppPlaybackBuildError: Error, Equatable {
    case missingPreparation
    case missingTracks
    case seekRejected
}

struct AppPlaybackQueuePlan: Equatable, Sendable {
    let tracks: [AppPlaybackTrack]
    let localTime: Double
}

enum AppPlaybackQueuePlanner {
    static func make(
        preparation: AppPlaybackPreparation,
        wholeBookTime: Double
    ) throws(AppPlaybackBuildError) -> AppPlaybackQueuePlan {
        switch preparation.source {
        case .direct(let directTracks):
            guard !directTracks.isEmpty else {
                throw .missingTracks
            }
            let selectedIndex =
                directTracks.lastIndex(where: {
                    $0.startOffset <= wholeBookTime
                }) ?? directTracks.startIndex
            let tracks = Array(directTracks[selectedIndex...])
            return AppPlaybackQueuePlan(
                tracks: tracks,
                localTime: max(
                    0,
                    wholeBookTime - tracks[0].startOffset
                )
            )
        case .hls(let url):
            return AppPlaybackQueuePlan(
                tracks: [
                    AppPlaybackTrack(
                        url: url,
                        startOffset: 0,
                        duration: preparation.duration,
                        title: preparation.title
                    )
                ],
                localTime: max(0, wholeBookTime)
            )
        }
    }
}

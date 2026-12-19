import BleatCore
import Foundation
import OSLog
import Observation
import SwiftUI

enum BookServerLinkFailure: Error, Equatable, Sendable {
    case selectionChanged
    case routeConstruction(RouteConstructionError)
    case browserRejected

    static func browserCompletion(
        onFailure:
            @escaping @MainActor @Sendable (BookServerLinkFailure) -> Void
    ) -> @Sendable (Bool) -> Void {
        { accepted in
            guard !accepted else { return }
            Task { @MainActor in
                Self.browserRejected.record()
                onFailure(.browserRejected)
            }
        }
    }

    func record() {
        let stage: String
        let code: String
        switch self {
        case .selectionChanged:
            stage = "context_validation"
            code = "selection_changed"
        case .routeConstruction(let cause):
            stage = "route_construction"
            switch cause {
            case .invalidBaseURL: code = "invalid_base_url"
            case .invalidPathComponent: code = "invalid_path_component"
            case .invalidReturnedPath: code = "invalid_returned_path"
            case .returnedAbsoluteURL: code = "returned_absolute_url"
            case .tokenBearingURL: code = "token_bearing_url"
            case .invalidTrackIndex: code = "invalid_track_index"
            case .invalidBookmarkTime: code = "invalid_bookmark_time"
            }
        case .browserRejected:
            stage = "browser_dispatch"
            code = "browser_rejected"
        }
        Logger(subsystem: "Bleat", category: "app").error(
            "operation=open_book_on_server stage=\(stage, privacy: .public) failure_code=\(code, privacy: .public)"
        )
    }

    var message: String {
        switch self {
        case .selectionChanged:
            "The selected book or account changed. Open the book again and retry."
        case .routeConstruction:
            "The server web address could not be built for this book."
        case .browserRejected:
            "The system browser could not open this book's server page."
        }
    }
}

/// Names of app preferences stored in UserDefaults.
enum AppPreferenceKey: CaseIterable, Equatable, Sendable {
    static let colourScheme = "colourScheme"
}

@MainActor
@Observable
final class ColourSchemeStore {
    static let shared = ColourSchemeStore()

    private let defaults: UserDefaults
    var value: ColourScheme {
        didSet {
            defaults.set(value.rawValue, forKey: AppPreferenceKey.colourScheme)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        value =
            defaults.string(forKey: AppPreferenceKey.colourScheme)
            .flatMap(ColourScheme.init(rawValue:)) ?? .defaultValue
    }
}

/// Provides the app-wide, persistent colour-scheme preference to SwiftUI views.
///
/// Example usage:
/// ```swift
/// @ColourSchemePreference private var colourScheme
/// ```
@propertyWrapper
@MainActor
struct ColourSchemePreference: DynamicProperty {
    private let store: ColourSchemeStore

    init(store: ColourSchemeStore = .shared) {
        self.store = store
    }

    var wrappedValue: ColourScheme {
        get { store.value }
        nonmutating set { store.value = newValue }
    }

    var projectedValue: Binding<ColourScheme> {
        Binding(
            get: { store.value },
            set: { store.value = $0 }
        )
    }
}

enum ColourScheme: String, CaseIterable, Identifiable, Equatable, Sendable {
    case purple
    case orange
    case blue
    case pink
    case red
    case white

    var id: Self { self }

    static let defaultValue: Self = .purple

    var color: Color {
        switch self {
        // #8236CB - https://easyrgb.com/en/convert.php HTML to SRGB
        case .purple: Color(red: 0.5098, green: 0.21176, blue: 0.79608)
        case .orange: .orange
        case .blue: .blue
        case .pink: .pink
        case .red: .red
        case .white: .white
        }
    }
}

enum AppPhase: Equatable, Sendable {
    case launching
    case signedOut
    case signedIn
    case unavailable(AppFailure)
}

enum PlaybackStartPosition: Equatable, Sendable {
    case resume
    case beginning
    case absoluteTime(TimeInterval)
    case chapter(PlaybackChapterPosition)

    static func chapter(
        _ chapter: PlaybackChapter,
        offset: TimeInterval = 0
    ) -> Self {
        .chapter(
            PlaybackChapterPosition(
                chapterID: chapter.id,
                offset: offset
            )
        )
    }
}

struct PlaybackChapterPosition: Equatable, Sendable {
    let chapterID: Int
    let offset: TimeInterval
}

enum PlaybackStartSource: Equatable, Sendable {
    case activePlayer
    case downloaded
    case streamed
}

enum PlaybackStartOutcome: Equatable, Sendable {
    case started(source: PlaybackStartSource)
    case superseded
    case failed(AppFailure)

    var presentationFailure: AppFailure? {
        guard case .failed(let failure) = self else { return nil }
        return failure
    }
}

enum BrowsingPlaybackActionOutcome: Equatable, Sendable {
    case paused
    case start(PlaybackStartOutcome)
}

enum PlaybackStartCancellationPolicy: Equatable, Sendable {
    case continuePlayback
    case cancelPlayback
}

struct PlaybackStartTarget: Equatable, Sendable {
    let accountID: AccountID
    let itemID: LibraryItemID
}

enum DownloadRemovalOutcome: Equatable, Sendable {
    case removed
    case unavailable
    case playbackProtected
    case controlTransitionInProgress
    case failed(DownloadModelFailure)
}

private struct BookMediaOperationKey: Hashable {
    let accountID: AccountID
    let itemID: LibraryItemID
}

private enum PlaybackStartBook: Sendable {
    case summary(LibraryBookSummary)
    case detail(LibraryBookDetail)
    case download(DownloadedBookRecord)

    var itemID: LibraryItemID {
        switch self {
        case .summary(let book): book.id
        case .detail(let detail): detail.id
        case .download(let record): record.detail.id
        }
    }

    var libraryID: LibraryID {
        switch self {
        case .summary(let book): book.libraryID
        case .detail(let detail): detail.libraryID
        case .download(let record): record.detail.libraryID
        }
    }
}

private struct PlaybackStartRequest: Sendable {
    let book: PlaybackStartBook
    let account: ServerAccount
    let position: PlaybackStartPosition
}

private enum PlaybackStartPhase: Sendable {
    case resolving
    case positioningActivePlayer
    case preparingPlayback
}

enum ResolvedPlaybackStartPosition: Equatable, Sendable {
    case resume
    case absoluteTime(TimeInterval)
    case failed(AppFailure)

    var explicitTime: TimeInterval? {
        guard case .absoluteTime(let time) = self else {
            return nil
        }
        return time
    }
}

enum PlaybackStartPositionResolver {
    static func resolve(
        _ position: PlaybackStartPosition,
        duration: TimeInterval,
        chapters: [PlaybackChapter]
    ) -> ResolvedPlaybackStartPosition {
        switch position {
        case .resume:
            return .resume
        case .beginning:
            return .absoluteTime(0)
        case .absoluteTime(let value):
            guard value.isFinite, value >= 0, value <= duration else {
                return .failed(
                    AppFailure(.openPlayback, .invalidPlaybackPosition)
                )
            }
            return .absoluteTime(value)
        case .chapter(let requested):
            let matches = chapters.filter { $0.id == requested.chapterID }
            guard matches.count == 1, let chapter = matches.first else {
                return .failed(
                    AppFailure(.openPlayback, .unknownPlaybackChapter)
                )
            }
            let chapterDuration = chapter.end - chapter.start
            guard requested.offset.isFinite,
                requested.offset >= 0,
                chapterDuration.isFinite,
                chapterDuration > 0,
                requested.offset < chapterDuration
            else {
                return .failed(
                    AppFailure(
                        .openPlayback,
                        .invalidPlaybackChapterOffset
                    )
                )
            }
            let absoluteTime = chapter.start + requested.offset
            guard absoluteTime.isFinite,
                absoluteTime >= 0,
                absoluteTime <= duration
            else {
                return .failed(
                    AppFailure(.openPlayback, .invalidPlaybackPosition)
                )
            }
            return .absoluteTime(absoluteTime)
        }
    }
}

enum AppLaunchStage: Equatable, Sendable {
    case preparing
    case reticulatingSplines
    case restoringAccount
    case restoringDownloads

    var message: String {
        switch self {
        case .preparing:
            "Preparing Bleat"
        case .reticulatingSplines:
            "reticulating splines…"
        case .restoringAccount:
            "Restoring your account"
        case .restoringDownloads:
            "Restoring downloads"
        }
    }

    static func randomlySelectedInitialStage() -> Self {
        Int.random(in: 0..<8) == 0 ? .reticulatingSplines : .preparing
    }
}

enum AccountSubmissionStage: Equatable, Sendable {
    case checkingServer
    case checkingLocalServer
    case verifyingLocalCredentials
    case verifyingSavedCredentials
    case signingIn
    case savingAccount

    var label: String {
        switch self {
        case .checkingServer:
            "Checking server…"
        case .checkingLocalServer:
            "Checking local server…"
        case .verifyingLocalCredentials:
            "Verifying local credentials…"
        case .verifyingSavedCredentials:
            "Verifying saved credentials…"
        case .signingIn:
            "Signing in…"
        case .savingAccount:
            "Saving account…"
        }
    }
}

enum LoginStatus: Equatable, Sendable {
    case idle
    case submitting(AccountSubmissionStage)
    case failed(AppFailure)

    var isSubmitting: Bool {
        if case .submitting = self {
            return true
        }
        return false
    }

    var submissionStage: AccountSubmissionStage? {
        guard case .submitting(let stage) = self else {
            return nil
        }
        return stage
    }
}

enum AccountUpdateResult: Equatable, Sendable {
    case saved
    case localServerValidationFailed(AppFailure)
    case failed
}

enum ResourceState<Value: Equatable & Sendable>: Equatable, Sendable {
    case idle
    case loading
    case loaded(Value)
    case failed(AppFailure)
}

enum ResourceRefreshState: Equatable, Sendable {
    case idle
    case failed(AppFailure)
}

enum AccountActionStatus: Equatable, Sendable {
    case idle
    case switching
    case removing
    case failed(AppFailure)
}

enum CloudStorageUpgradeNoticeDiagnostic: Equatable {
    case notNeeded
    case confirmed
    case pending
    case snoozed(until: Date)
    case snoozeExpired(at: Date)
}

enum PrivateCloudState: Equatable, Sendable {
    case disabled
    case idle
    case syncing
    case cancelling
    case stopping(AppFailure)
    case cancelled
    case failed(AppFailure)

    var isStopping: Bool {
        if case .stopping = self { return true }
        return false
    }
}

enum PrivateCloudDataClearState: Equatable, Sendable {
    case idle
    case clearing
    case cleared
    case failed(AppFailure)
}

enum CloudAccountRestoreState: Equatable, Sendable {
    case idle
    case synchronizing
    case noAccounts
    case awaitingSelection
    case awaitingCredentials(AccountID)
    case failed(AppFailure)
}

enum CloudAccountConfigurationOption: Equatable {
    case current(ServerAccount)
    case iCloud(CloudServerConfigurationChange)

    var account: ServerAccount {
        switch self {
        case .current(let account): account
        case .iCloud(let change): change.incoming
        }
    }

    var isCurrent: Bool {
        if case .current = self { return true }
        return false
    }

    func matches(_ other: CloudAccountConfigurationOption) -> Bool {
        isCurrent == other.isCurrent
            && account.hasSameCloudConfiguration(as: other.account)
    }
}

enum AccountRemovalScope: Equatable, Sendable {
    case thisDevice
    case allDevices
}

enum StatisticsHistoryState: Equatable {
    case notImported
    case incomplete(StatisticsHistoryProgress)
    case current(Date)
    case stale(lastImportedAt: Date?)
    case reauthenticationRequired(lastImportedAt: Date?)
    case failed(AppFailure, lastImportedAt: Date?)
}

enum AccountStatisticsDisposition: Equatable, Sendable {
    case keep
    case delete
}

enum BookEditSaveState: Equatable, Sendable {
    case idle
    case saving
    case stale(LibraryBookDetail)
    case saved
    case coverSaved(LibraryBookDetail)
    case metadataSavedCoverFailed(
        AccountID,
        LibraryBookDetail,
        coverJPEGData: Data,
        AppFailure
    )
    case failed(AppFailure)
}

struct BookDeletionCleanupStatus: Equatable, Sendable {
    let cacheCleanupFailed: Bool
    let localDownloadCleanupFailed: Bool

    var hasWarning: Bool {
        cacheCleanupFailed || localDownloadCleanupFailed
    }
}

enum BookDeletionState: Equatable, Sendable {
    case idle
    case deleting
    case deleted(BookDeletionCleanupStatus)
    case failed(AppFailure)
}

enum BookProgressUpdateState: Equatable, Sendable {
    case idle
    case saving
    case saved
    case failed(AppFailure)
}

struct BookProgressFailureEntry: Equatable, Sendable {
    let itemID: LibraryItemID
    let failure: AppFailure
}

struct FinishedProgressConflict: Identifiable, Equatable, Sendable {
    let id: UUID
    let account: ServerAccount
    let book: LibraryBookSummary
    let intendedFinished: Bool
    let server: FinishedProgressCheckpoint
    let reason: FinishedProgressConflictReason
    let contextGeneration: UInt64
}

struct FinishedProgressResolution: Sendable {
    let conflict: FinishedProgressConflict
    let choice: FinishedProgressConflictChoice
}

private struct BookProgressMutationKey: Hashable, Sendable {
    let accountID: AccountID
    let itemID: LibraryItemID
}

private enum BookProgressMutationStage: Sendable {
    case preparing
    case submitted
}

private enum BookProgressMutationResult: Sendable {
    case confirmed(LibraryBookDetail)
    case adopted(LibraryBookDetail)
    case conflict(
        LibraryBookDetail, FinishedProgressCheckpoint,
        FinishedProgressConflictReason)
    case failed(AppFailure)
    case cancelled
}

private enum TimedBookProgressMutationResult: Sendable {
    case operation(BookProgressMutationResult)
    case deadline
}

enum BookActionPreparationResult: Equatable, Sendable {
    case loaded(LibraryBookDetail)
    case failed(AppFailure)
}

enum SeriesDownloadPreparationResult: Equatable, Sendable {
    case loaded([LibraryBookSummary])
    case failed(AppFailure)
    case cancelled
}

struct SeriesDownloadKey: Hashable, Sendable {
    let accountID: AccountID
    let libraryID: LibraryID
    let seriesID: SeriesID
}

struct SeriesDownloadRequest: Identifiable, Sendable {
    let id: UUID
    let key: SeriesDownloadKey
    let account: ServerAccount
    let destination: SeriesDestination
    let books: [LibraryBookSummary]
}

private enum CoordinatedLibraryPageResult: Sendable {
    case loaded(LibraryItemsPage)
    case failed(AppFailure)
}

private struct CoordinatedLibraryPageKey: Hashable, Sendable {
    let accountID: AccountID
    let libraryID: LibraryID
    let request: LibraryItemsPageRequest
}

enum AppModelOperationEvent: Equatable, Sendable {
    case privateCloudSynchronizationCompleted
    case liveUpdateConsumed
    case liveRefreshScheduled
    case liveRefreshStarted
    case liveRefreshCompleted
    case networkPathObserverStarted
    case networkPathApplied
    case networkPathStateApplied(AppNetworkPathState)
    case coordinatedPageRequested(AccountID, LibraryID, Int)
    case seriesPreparationCompleted(SeriesID)
    case seriesSubmissionWaiting(AccountID, SeriesID)
    case localSessionSyncStarted(AccountID)
    case localSessionSyncCompleted(AccountID)
    case bookProgressReconciliationStarted(AccountID, LibraryItemID)
    case bookProgressReconciliationCompleted(AccountID, LibraryItemID)
    case bookDeletionStarted(AccountID, LibraryItemID)
}

private struct CoordinatedLibraryPageTask {
    let id: UUID
    let task: Task<CoordinatedLibraryPageResult, Never>
}

private struct SeriesDownloadSubmissionTail {
    let id: UUID
    let task: Task<Void, Never>
}

private struct SeriesDownloadFailureEntry {
    let key: SeriesDownloadKey
    let failure: AppFailure
}

enum LibraryPaginationState: Equatable, Sendable {
    case idle
    case loading
    case failed(AppFailure)
}

enum AppFailureOperation: String, Equatable, Sendable, Codable {
    case appStart, login, reauthenticate, switchAccount, removeAccount,
        resetAppData
    case loadLibraries, loadLibraryPage, loadLibraryCategories, loadHome,
        search, loadBook
    case openPlayback, recoverPlayback, loadBookmarks, saveMetadata
    case replaceCover, deleteBook, updateProgress, download, localPlayback
    case loadStatistics, importStatisticsHistory, exportStatistics,
        importStatistics, resetStatistics, privateCloudSync

    var isSafeToRetry: Bool {
        switch self {
        case .loadLibraries, .loadLibraryPage, .loadLibraryCategories,
            .loadHome, .search, .loadBook,
            .loadBookmarks, .loadStatistics, .importStatisticsHistory,
            .exportStatistics, .importStatistics, .privateCloudSync:
            true
        case .appStart, .login, .reauthenticate, .switchAccount, .removeAccount,
            .resetAppData, .resetStatistics,
            .openPlayback, .recoverPlayback, .saveMetadata, .replaceCover,
            .deleteBook, .updateProgress, .download, .localPlayback:
            false
        }
    }
}

enum AppFailureCause: Equatable, Sendable, Codable {
    case persistenceUnavailable, storedDataMigrationFailed, invalidInput,
        serverRequiresHTTPS,
        serverNotReady
    case serverUnsupported, localLoginUnavailable, invalidCredentials
    case authenticationRequired, permissionDenied, itemNotFound
    case invalidLibraryCategories
    case invalidBookMetadata(BookMetadataFailure)
    case invalidServerResponse, localStorageUnavailable, unavailableOffline
    case progressCheckpointInvalid
    case audioSessionActivationFailed
    case audioSession(AudioSessionFailure)
    case playbackFixture(PlaybackFixtureFailure)
    case serverUnavailable, requestRejected, mediaUnavailable, uncertainMutation
    case requestCancelled, timeout, rateLimited
    case authenticationCancelled, authenticationSessionInProgress
    case authenticationPresentationUnavailable, authenticationBrowserFailed
    case authenticationBridgeFailed
    case authenticationCallbackInvalid, authenticationCredentialInvalid
    case accountUnavailable, playbackIdentityMismatch
    case inaccessibleLibrary, inaccessibleTags, explicitContentDenied
    case invalidPlaybackPosition, unknownPlaybackChapter
    case invalidPlaybackChapterOffset
    case statisticsResetSplitSession
    case statistics(StatisticsRepositoryError)
    case statisticsHistoryChanged
    case libraryCatalogChanged
    case localDataReset(LocalDataResetFailure)
    case privateCloud(PrivateCloudSyncFailure)

    static let notFound = Self.itemNotFound
    static let accessDenied = Self.permissionDenied
    static let reauthenticationRequired = Self.authenticationRequired
}

typealias BookDetailFailure = AppFailureCause

private enum BookDetailLoadResult: Sendable {
    case success(LibraryBookDetail)
    case failure(AppFailure)
}

enum PlaybackFailureResolution: Equatable {
    case retry, signIn, dismiss
}

struct AppFailure: Equatable, Sendable, Codable {
    let operation: AppFailureOperation
    let cause: AppFailureCause

    init(_ operation: AppFailureOperation, _ cause: AppFailureCause) {
        self.operation = operation
        self.cause = cause
    }

    var listeningSegmentFailure: ListeningSegmentFailure? {
        if case .statistics(.segmentFailure(let failure)) = cause {
            return failure
        }
        return nil
    }

    var title: String {
        switch cause {
        case .privateCloud(let failure): failure.presentationTitle
        case .localDataReset: "Local data reset incomplete"
        case .progressCheckpointInvalid: "Saved progress unavailable"
        case .accountUnavailable: "Account unavailable"
        case .playbackIdentityMismatch: "Audiobook mismatch"
        case .inaccessibleLibrary, .inaccessibleTags,
            .explicitContentDenied:
            "Access denied"
        case .invalidPlaybackPosition: "Invalid playback position"
        case .unknownPlaybackChapter: "Chapter unavailable"
        case .invalidPlaybackChapterOffset: "Invalid chapter position"
        case .statisticsResetSplitSession: "Reset needs a wider range"
        case .statisticsHistoryChanged: "History changed during import"
        case .libraryCatalogChanged: "Library changed"
        case .statistics(let error): error.presentationTitle
        case .itemNotFound: "Audiobook not found"
        case .permissionDenied: "Access denied"
        case .authenticationRequired: "Sign in again"
        case .invalidLibraryCategories: "Invalid library categories"
        case .invalidServerResponse, .invalidBookMetadata:
            "Invalid server response"
        case .localStorageUnavailable, .persistenceUnavailable,
            .storedDataMigrationFailed:
            "Local storage unavailable"
        case .unavailableOffline: "Unavailable offline"
        case .serverUnavailable: "Server unavailable"
        case .timeout: "Request timed out"
        case .rateLimited: "Too many requests"
        case .requestCancelled: "Request cancelled"
        case .serverRequiresHTTPS: "HTTPS required"
        case .serverNotReady: "Server not ready"
        case .serverUnsupported: "Server unsupported"
        case .invalidCredentials: "Sign-in rejected"
        case .invalidInput: "Check the entered information"
        case .localLoginUnavailable: "Local login unavailable"
        case .audioSessionActivationFailed: "Audio session unavailable"
        case .audioSession(let failure): failure.presentationTitle
        case .mediaUnavailable: "Playback unavailable"
        case .playbackFixture: "Playback fixture missing"
        case .uncertainMutation: "Change needs attention"
        case .requestRejected: "Request rejected"
        case .authenticationCancelled: "Sign-in cancelled"
        case .authenticationSessionInProgress: "Sign-in already in progress"
        case .authenticationPresentationUnavailable:
            "Sign-in window unavailable"
        case .authenticationBrowserFailed: "Browser sign-in unavailable"
        case .authenticationBridgeFailed: "Sign-in bridge unavailable"
        case .authenticationCallbackInvalid: "Invalid sign-in callback"
        case .authenticationCredentialInvalid: "Invalid sign-in response"
        }
    }

    var message: String {
        switch cause {
        case .privateCloud(let failure): failure.presentationMessage
        case .localDataReset(let failure):
            switch failure {
            case .downloads:
                "Bleat could not remove every downloaded file. Your accounts and saved credentials were left unchanged."
            case .credentials:
                "Bleat removed its local store but could not confirm deletion of every saved credential."
            case .persistentStore:
                "Bleat could not clear its local store. Your accounts and saved credentials were left unchanged."
            case .bookCovers:
                "Bleat removed your accounts and saved credentials, but could not finish removing cached artwork. Retry Reset to finish artwork cleanup."
            }
        case .accountUnavailable:
            "That saved account is no longer available."
        case .playbackIdentityMismatch:
            "The audiobook does not belong to the selected account or library."
        case .inaccessibleLibrary:
            "This account cannot access the audiobook's library."
        case .inaccessibleTags:
            "This account cannot access the audiobook's tags."
        case .explicitContentDenied:
            "This account cannot access explicit audiobooks."
        case .invalidPlaybackPosition:
            "That playback position is outside this audiobook."
        case .unknownPlaybackChapter:
            "That chapter is not available in this audiobook."
        case .invalidPlaybackChapterOffset:
            "That position is outside the selected chapter."
        case .persistenceUnavailable:
            "Bleat could not open its local data store."
        case .storedDataMigrationFailed:
            "Bleat could not upgrade its existing local data store. Your saved data was left in place."
        case .invalidInput:
            "Review the information and try again."
        case .serverRequiresHTTPS:
            "Bleat requires an HTTPS Audiobookshelf address."
        case .serverNotReady:
            "That Audiobookshelf server is not initialized."
        case .serverUnsupported:
            "That Audiobookshelf server version is not supported."
        case .localLoginUnavailable:
            "That server does not offer username and password login."
        case .invalidCredentials:
            "The username or password was not accepted."
        case .authenticationRequired:
            "Your saved sign-in is no longer accepted by the server."
        case .permissionDenied:
            "This account is not allowed to perform that action."
        case .itemNotFound:
            "This audiobook may have been removed from the server."
        case .invalidLibraryCategories:
            "The server returned incomplete or inconsistent library categories."
        case .invalidBookMetadata(let field):
            switch field {
            case .title: "The audiobook has no usable title."
            case .duration: "The audiobook has an invalid audio duration."
            case .trackCount: "The audiobook has an invalid track count."
            case .audioFileCount:
                "The audiobook has an inconsistent audio file count."
            case .timestamps:
                "The audiobook has invalid added or updated timestamps."
            }
        case .invalidServerResponse:
            "The server returned incomplete or inconsistent data."
        case .progressCheckpointInvalid:
            "Bleat could not read this book’s saved progress. Your saved data is kept, and this change was not sent to the server."
        case .localStorageUnavailable:
            "Bleat could not save or read the required data on this device."
        case .libraryCatalogChanged:
            "The library changed while loading. Loaded books are retained. Retry to reload the updated library."
        case .statisticsHistoryChanged:
            "The server history changed while it was being read. Saved sessions are retained. Pull to refresh to try again."
        case .statistics(let error): error.presentationMessage
        case .statisticsResetSplitSession:
            "This range splits a playback session whose listening time was already synchronized. Select a range containing the whole session or reset the account."
        case .unavailableOffline:
            "This information has not been saved for offline access."
        case .serverUnavailable:
            "Bleat could not reach the Audiobookshelf server."
        case .timeout:
            "The Audiobookshelf server did not respond in time."
        case .rateLimited:
            "The Audiobookshelf server asked Bleat to try again later."
        case .requestCancelled:
            "The request was cancelled."
        case .requestRejected:
            "The server refused this request."
        case .authenticationCancelled:
            "The system browser sign-in was cancelled."
        case .authenticationSessionInProgress:
            "Finish or cancel the current sign-in attempt before starting another."
        case .authenticationPresentationUnavailable:
            "Bleat could not find an active app window for system browser sign-in."
        case .authenticationBrowserFailed:
            "Bleat could not start or complete the system browser sign-in session."
        case .authenticationBridgeFailed:
            "Audiobookshelf could not complete its OpenID sign-in bridge."
        case .authenticationCallbackInvalid:
            "The OpenID callback did not match the sign-in request."
        case .authenticationCredentialInvalid:
            "Audiobookshelf returned incomplete or mismatched account credentials."
        case .audioSessionActivationFailed:
            "iOS could not activate audio playback. Try Play again."
        case .audioSession(let failure): failure.presentationMessage
        case .playbackFixture(.missingResource(let resource)):
            "The test app is missing the bundled \(resource.rawValue).m4a audio fixture."
        case .mediaUnavailable:
            switch operation {
            case .localPlayback, .recoverPlayback:
                "Bleat could not read this audiobook's media."
            default:
                "This audiobook could not be prepared for playback."
            }
        case .uncertainMutation:
            "The result of this change is uncertain; Bleat kept it for safe recovery."
        }
    }

    var systemImage: String {
        switch cause {
        case .privateCloud(let failure): failure.systemImage
        case .localDataReset: "externaldrive.badge.exclamationmark"
        case .accountUnavailable, .authenticationRequired:
            "person.crop.circle.badge.exclamationmark"
        case .playbackIdentityMismatch, .invalidPlaybackPosition,
            .unknownPlaybackChapter, .invalidPlaybackChapterOffset:
            "exclamationmark.triangle"
        case .statisticsResetSplitSession: "calendar.badge.exclamationmark"
        case .statistics, .statisticsHistoryChanged: "chart.bar.xaxis"
        case .libraryCatalogChanged: "books.vertical"
        case .inaccessibleLibrary, .inaccessibleTags,
            .explicitContentDenied:
            "lock"
        case .itemNotFound: "book.closed"
        case .permissionDenied: "lock"
        case .invalidServerResponse, .invalidBookMetadata,
            .invalidLibraryCategories, .invalidInput,
            .requestRejected,
            .authenticationBridgeFailed, .authenticationCallbackInvalid,
            .authenticationCredentialInvalid:
            "exclamationmark.triangle"
        case .localStorageUnavailable, .persistenceUnavailable,
            .storedDataMigrationFailed, .progressCheckpointInvalid:
            "externaldrive.badge.exclamationmark"
        case .unavailableOffline, .serverUnavailable, .timeout, .rateLimited:
            "wifi.exclamationmark"
        case .requestCancelled: "xmark.circle"
        case .mediaUnavailable, .audioSessionActivationFailed, .audioSession,
            .playbackFixture:
            "play.slash"
        case .uncertainMutation: "arrow.triangle.2.circlepath"
        case .serverRequiresHTTPS: "lock.trianglebadge.exclamationmark"
        case .serverNotReady, .serverUnsupported, .localLoginUnavailable,
            .invalidCredentials, .authenticationCancelled,
            .authenticationSessionInProgress,
            .authenticationPresentationUnavailable,
            .authenticationBrowserFailed:
            "exclamationmark.circle"
        }
    }

    var playbackRecoveryAction: PlaybackFailureResolution {
        switch cause {
        case .authenticationRequired, .invalidCredentials: .signIn
        case .audioSession(let failure):
            failure.operation == .deactivation || failure.cause == .cancelled
                ? .dismiss : .retry
        case .serverUnavailable, .timeout, .rateLimited, .unavailableOffline,
            .localStorageUnavailable, .mediaUnavailable,
            .audioSessionActivationFailed,
            .invalidServerResponse, .requestRejected:
            .retry
        default: .dismiss
        }
    }

    var allowsRetry: Bool {
        if operation == .loadBook, cause == .requestCancelled {
            return true
        }
        if case .privateCloud(let failure) = cause {
            return operation.isSafeToRetry && failure.isRetryable
        }
        if case .statistics(let error) = cause {
            if case .segmentFailure(let failure) = error {
                return operation.isSafeToRetry && failure.isRetryable
            }
            return operation.isSafeToRetry && error == .persistenceFailed
        }
        return operation.isSafeToRetry
            && (cause == .invalidServerResponse
                || cause == .invalidLibraryCategories
                || cause == .statisticsHistoryChanged
                || cause == .libraryCatalogChanged
                || cause == .localStorageUnavailable
                || cause == .unavailableOffline
                || cause == .serverUnavailable || cause == .requestRejected
                || cause == .timeout || cause == .rateLimited)
    }

    static let persistenceUnavailable = AppFailure(
        .appStart, .persistenceUnavailable)
    static let accountUnavailable = AppFailure(
        .appStart, .localStorageUnavailable)
    static let mediaUnavailable = AppFailure(.localPlayback, .mediaUnavailable)
    static let invalidServerAddress = AppFailure(.login, .invalidInput)
    static let serverUnavailable = AppFailure(.login, .serverUnavailable)
    static let invalidServerScheme = AppFailure(.login, .serverRequiresHTTPS)
    static let serverNotReady = AppFailure(.login, .serverNotReady)
    static let serverUnsupported = AppFailure(.login, .serverUnsupported)
    static let localLoginUnavailable = AppFailure(
        .login, .localLoginUnavailable)
    static let invalidCredentials = AppFailure(.login, .invalidCredentials)
    static let secureCredentialStorageUnavailable = AppFailure(
        .login, .localStorageUnavailable)
    static let loginFailed = AppFailure(.login, .requestRejected)
    static let libraryUnavailable = AppFailure(
        .loadLibraries, .serverUnavailable)
    static let homeUnavailable = AppFailure(.loadHome, .serverUnavailable)
    static let searchUnavailable = AppFailure(.search, .serverUnavailable)
    static let playbackDenied = AppFailure(.openPlayback, .permissionDenied)
    static let playbackUnavailable = AppFailure(
        .openPlayback, .serverUnavailable)
    static let progressUnavailable = AppFailure(
        .updateProgress, .uncertainMutation)
    static let invalidMetadata = AppFailure(.saveMetadata, .invalidInput)
    static let metadataUnavailable = AppFailure(
        .saveMetadata, .uncertainMutation)
    static let bookDeletionDenied = AppFailure(.deleteBook, .permissionDenied)
    static let bookDeletionUnavailable = AppFailure(
        .deleteBook, .uncertainMutation)
    static let bookmarkUnavailable = AppFailure(
        .loadBookmarks, .serverUnavailable)
    static let accountRemovalFailed = AppFailure(
        .removeAccount, .uncertainMutation)

    static func bookUnavailable(_ cause: AppFailureCause) -> AppFailure {
        AppFailure(.loadBook, cause)
    }

    init(operation: AppFailureOperation, serviceError: AppServiceError) {
        self.init(operation, Self.cause(for: serviceError))
    }

    private static func cause(for error: AppServiceError) -> AppFailureCause {
        switch error {
        case .invalidServerURL(let error):
            if case .unsupportedScheme = error { return .serverRequiresHTTPS }
            return .invalidInput
        case .passwordRequiredForCredentialChange:
            return .invalidInput
        case .discovery(let error):
            switch error {
            case .uninitialized: return .serverNotReady
            case .unsupportedServerVersion, .invalidServerVersion:
                return .serverUnsupported
            case .malformedResponse, .wrongApplication:
                return .invalidServerResponse
            case .unexpectedHTTPStatus(let status): return statusCause(status)
            case .redirectMissingLocation, .redirectRequiresConfirmation,
                .tooManyRedirects, .invalidRedirect:
                return .requestRejected
            }
        case .discoveryRequestFailed: return .serverUnavailable
        case .onboarding(let error):
            switch error {
            case .localAuthenticationUnavailable: return .localLoginUnavailable
            case .openIDAuthenticationUnavailable:
                return .authenticationBridgeFailed
            case .openIDAuthenticationFailed(let error):
                return openIDCause(error)
            case .authenticationFailed(let error):
                switch error {
                case .invalidCredentials: return .invalidCredentials
                case .credentialStorageUnavailable:
                    return .localStorageUnavailable
                case .malformedLoginResponse, .malformedAuthorizationResponse,
                    .authorizedUserMismatch:
                    return .invalidServerResponse
                case .unexpectedLoginStatus(let status),
                    .unexpectedAuthorizationStatus(let status):
                    return statusCause(status)
                case .invalidAccountID, .accountOperationInProgress,
                    .missingAccessToken, .missingRefreshToken,
                    .tokenValidationFailed, .credentialPersistenceFailed:
                    return .authenticationRequired
                }
            case .authenticationRequestFailed: return .serverUnavailable
            case .invalidAccount: return .invalidServerResponse
            case .accountPersistenceFailed, .credentialRollbackFailed:
                return .localStorageUnavailable
            }
        case .statistics(.partialSessionResetRequiresFullSession):
            return .statisticsResetSplitSession
        case .statistics(let error): return .statistics(error)
        case .accountStore(.segmentFailure(let failure)):
            return .statistics(.segmentFailure(failure))
        case .libraryCache(.invalidFinishedProgressCheckpoint):
            return .progressCheckpointInvalid
        case .accountStore, .credentialStore, .accountIdentityMigration,
            .libraryCache,
            .transcriptCache:
            return .localStorageUnavailable
        case .statisticsHistory(let error):
            switch error {
            case .remote(let error): return apiCause(error)
            case .persistence(let error): return .statistics(error)
            case .changedDuringImport: return .statisticsHistoryChanged
            case .cancelled: return .requestCancelled
            }
        case .localDataReset(let error):
            return .localDataReset(error)
        case .privateCloud(let error):
            return .privateCloud(error)
        case .libraryCatalogChanged: return .libraryCatalogChanged
        case .libraryRepository(let error), .bookDetail(let error):
            return repositoryCause(error)
        case .pageRequest, .homeRequest, .searchRequest, .metadataPatch:
            return .invalidInput
        case .searchCoordinator(let error):
            switch error {
            case .cancelled, .superseded: return .requestCancelled
            case .repository(let error): return repositoryCause(error)
            }
        case .playbackSession(let error): return playbackSessionCause(error)
        case .playbackSource: return .mediaUnavailable
        case .playbackFixture(let failure): return .playbackFixture(failure)
        case .playbackSync(let error): return playbackSyncCause(error)
        case .localPlaybackSession(let error): return localSessionCause(error)
        case .metadataUpdate(let error): return metadataCause(error)
        case .coverUpdate(let error): return coverCause(error)
        case .bookDeletion(let error):
            switch error {
            case .permissionDenied: return .permissionDenied
            case .itemNotFound: return .itemNotFound
            case .requestFailed: return .uncertainMutation
            case .unexpectedStatus(let status): return statusCause(status)
            case .invalidItemID, .requestConstructionFailed,
                .authenticationFailed:
                return .requestRejected
            }
        case .bookmark(let error): return bookmarkCause(error)
        case .progress(let error): return progressCause(error)
        case .downloadPlan(let error):
            switch error {
            case .invalidItemID: return .invalidInput
            case .routeConstruction: return .requestRejected
            case .authenticatedRequest(let error):
                return authenticationCause(error)
            case .unexpectedStatus(let status): return statusCause(status)
            case .invalidPlan: return .invalidServerResponse
            }
        case .downloadAuthorization(let error):
            switch error {
            case .invalidAccountID, .accountOperationInProgress,
                .rejectedRequestDoesNotMatchDownload,
                .missingRejectedAuthorization, .malformedRejectedAuthorization:
                return .invalidInput
            case .routeConstruction: return .requestRejected
            case .authenticatedRequest(let error):
                return authenticationCause(error)
            }
        case .accountRemoval(let error):
            switch error {
            case .accountNotFound: return .itemNotFound
            case .logoutFailed, .logoutRequestFailed: return .uncertainMutation
            case .accountStoreFailed: return .localStorageUnavailable
            }
        }
    }

    private static func openIDCause(
        _ error: OpenIDAuthenticationError
    ) -> AppFailureCause {
        switch error {
        case .invalidAccountID:
            .invalidInput
        case .attemptAlreadyInProgress:
            .authenticationSessionInProgress
        case .presentationAnchorUnavailable:
            .authenticationPresentationUnavailable
        case .randomGenerationFailed, .browserFailed:
            .authenticationBrowserFailed
        case .browserCancelled:
            .authenticationCancelled
        case .unexpectedAuthorizationRedirectStatus,
            .missingProviderRedirect, .invalidProviderRedirect,
            .unexpectedExchangeStatus:
            .authenticationBridgeFailed
        case .invalidCallbackURL, .missingState, .stateMismatch,
            .missingAuthorizationCode:
            .authenticationCallbackInvalid
        case .malformedExchangeResponse, .missingAccessToken,
            .missingRefreshToken, .tokenValidationFailed,
            .unexpectedAuthorizationStatus, .malformedAuthorizationResponse,
            .authorizedUserMismatch:
            .authenticationCredentialInvalid
        case .credentialPersistenceFailed:
            .localStorageUnavailable
        }
    }

    private static func statusCause(_ status: Int) -> AppFailureCause {
        switch status {
        case 401: .authenticationRequired
        case 403: .permissionDenied
        case 404: .itemNotFound
        case 408: .timeout
        case 429: .rateLimited
        case 500...599: .serverUnavailable
        default: .requestRejected
        }
    }
    private static func repositoryCause(_ error: LibraryRepositoryError)
        -> AppFailureCause
    {
        switch error {
        case .remote(let error): apiCause(error)
        case .fallbackCache(let remote, _): apiCause(remote)
        case .cache: .localStorageUnavailable
        case .noCachedValue: .unavailableOffline
        case .cancelled: .requestCancelled
        }
    }
    private static func apiCause(_ error: AudiobookshelfAPIError)
        -> AppFailureCause
    {
        switch error {
        case .authentication(let error): authenticationCause(error)
        case .invalidBookMetadata(let field): .invalidBookMetadata(field)
        case .invalidLibraryCategories: .invalidLibraryCategories
        case .unexpectedStatus(let status): statusCause(status)
        case .malformedResponse, .invalidLibrary, .invalidPage,
            .invalidLibraryItem, .invalidBookDetail, .invalidSearchResults,
            .invalidPersonalizedShelves, .invalidListeningSessions:
            .invalidServerResponse
        case .cancelled: .requestCancelled
        case .invalidAccountID, .routeConstruction: .requestRejected
        }
    }
    private static func authenticationCause(_ error: AuthenticatedRequestError)
        -> AppFailureCause
    {
        switch error {
        case .requestTransportFailed, .refreshTransportFailed,
            .automaticReauthenticationTransportFailed:
            .serverUnavailable
        case .credentialsReadFailed, .missingCredentials, .refreshRejected,
            .missingAccessToken, .missingRefreshToken,
            .credentialPersistenceFailed, .savedLoginCredentialsReadFailed,
            .automaticReauthenticationFailed, .retriedRequestUnauthorized:
            .authenticationRequired
        case .unexpectedRefreshStatus(let status): statusCause(status)
        case .invalidAccountID, .accountOperationInProgress,
            .authenticationEndpoint, .requestDoesNotMatchRoute,
            .authorizationFailed,
            .refreshRequestConstructionFailed,
            .malformedRefreshResponse:
            .requestRejected
        case .requestCancelled, .refreshCancelled:
            .requestCancelled
        }
    }
    private static func playbackSessionCause(_ error: PlaybackSessionError)
        -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStartStatus(let status),
            .unexpectedCloseStatus(let status):
            statusCause(status)
        case .requestFailed: .serverUnavailable
        case .malformedStartResponse, .invalidSessionResponse,
            .mismatchedLibraryItem:
            .invalidServerResponse
        case .invalidLibraryItemID, .invalidDeviceInfo,
            .invalidSupportedMimeType, .requestConstructionFailed,
            .requestEncodingFailed:
            .invalidInput
        }
    }
    private static func playbackSyncCause(_ error: PlaybackSyncError)
        -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStatus(let status): statusCause(status)
        case .requestFailed: .uncertainMutation
        case .invalidSessionID, .invalidPosition, .invalidDuration,
            .invalidListeningTime, .positionExceedsDuration,
            .requestConstructionFailed, .requestEncodingFailed:
            .invalidInput
        }
    }
    private static func localSessionCause(_ error: LocalPlaybackSessionError)
        -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStatus(let status): statusCause(status)
        case .requestFailed: .uncertainMutation
        case .malformedResponse: .invalidServerResponse
        case .emptyBatch, .duplicateSessionID, .invalidSessionID,
            .invalidMetadata, .invalidDuration, .invalidPosition,
            .invalidTimestamp, .invalidMVPAccounting, .invalidDeviceInfo,
            .requestConstructionFailed, .requestEncodingFailed:
            .invalidInput
        }
    }
    private static func metadataCause(_ error: BookMetadataUpdateError)
        -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStatus(let status): statusCause(status)
        case .requestFailed: .uncertainMutation
        case .malformedResponse: .invalidServerResponse
        case .invalidItemID, .emptyPatch, .requestConstructionFailed,
            .requestEncodingFailed, .updateRejected:
            .invalidInput
        }
    }
    private static func coverCause(_ error: BookCoverUploadError)
        -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStatus(let status): statusCause(status)
        case .requestFailed: .uncertainMutation
        case .malformedResponse: .invalidServerResponse
        case .invalidItemID, .emptyImage, .imageTooLarge,
            .requestConstructionFailed, .uploadRejected:
            .invalidInput
        }
    }
    private static func bookmarkCause(_ error: BookmarkError) -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStatus(let status): statusCause(status)
        case .requestFailed: .uncertainMutation
        case .malformedResponse: .invalidServerResponse
        case .invalidItemID, .invalidTime, .emptyTitle,
            .requestConstructionFailed, .requestEncodingFailed:
            .invalidInput
        }
    }
    private static func progressCause(_ error: BookProgressError)
        -> AppFailureCause
    {
        switch error {
        case .authenticationFailed(let error): authenticationCause(error)
        case .unexpectedStatus(let status): statusCause(status)
        case .requestFailed: .uncertainMutation
        case .malformedResponse: .invalidServerResponse
        case .invalidItemID, .emptyUpdate, .invalidDuration,
            .invalidCurrentTime, .invalidProgress, .requestConstructionFailed,
            .requestEncodingFailed:
            .invalidInput
        }
    }
}

extension AppFailure {
    var remoteTelemetryOutcome: RemoteTelemetryOutcome {
        if cause == .authenticationCancelled || cause == .requestCancelled {
            return .cancelled
        }
        return .failed(cause.remoteTelemetryFailureCategory)
    }
}

extension AppFailureCause {
    var remoteTelemetryFailureCategory: RemoteTelemetryFailureCategory {
        switch self {
        case .privateCloud(let failure):
            failure.remoteTelemetryFailureCategory
        case .invalidCredentials, .authenticationRequired,
            .authenticationCallbackInvalid,
            .authenticationCredentialInvalid:
            .authentication
        case .permissionDenied, .inaccessibleLibrary, .inaccessibleTags,
            .explicitContentDenied:
            .authorization
        case .unavailableOffline:
            .offline
        case .serverUnavailable, .uncertainMutation,
            .authenticationBrowserFailed:
            .transport
        case .timeout:
            .timeout
        case .rateLimited:
            .rateLimited
        case .serverNotReady, .requestRejected, .itemNotFound,
            .authenticationBridgeFailed:
            .serverRejected
        case .invalidServerResponse, .invalidBookMetadata,
            .invalidLibraryCategories,
            .playbackIdentityMismatch:
            .invalidResponse
        case .persistenceUnavailable, .storedDataMigrationFailed,
            .localStorageUnavailable, .localDataReset, .statistics,
            .progressCheckpointInvalid:
            .localStorage
        case .mediaUnavailable, .audioSessionActivationFailed, .audioSession,
            .playbackFixture:
            .media
        case .serverUnsupported, .localLoginUnavailable:
            .unsupported
        case .invalidInput, .serverRequiresHTTPS,
            .statisticsResetSplitSession, .statisticsHistoryChanged,
            .libraryCatalogChanged,
            .authenticationSessionInProgress, .accountUnavailable,
            .invalidPlaybackPosition, .unknownPlaybackChapter,
            .invalidPlaybackChapterOffset,
            .authenticationPresentationUnavailable,
            .authenticationCancelled,
            .requestCancelled:
            .unknown
        }
    }
}

extension PrivateCloudSyncFailure {
    fileprivate var presentationTitle: String {
        switch cause {
        case .cancelled: "iCloud sync cancelled"
        case .callbackTimedOut: "iCloud sync timed out"
        case .stopping: "iCloud sync is stopping"
        case .cloudKit(let failure):
            switch failure.code {
            case .notAuthenticated: "Sign in to iCloud"
            case .accountTemporarilyUnavailable: "iCloud account unavailable"
            case .quotaExceeded: "iCloud storage full"
            case .permissionFailure, .managedAccountRestricted:
                "iCloud access denied"
            case .requestRateLimited: "iCloud sync delayed"
            default: "iCloud sync unavailable"
            }
        case .disabled: "iCloud sync is off"
        case .invalidRecord: "Invalid iCloud data"
        case .accountSelectionChanged: "iCloud account choice changed"
        case .accountSelectionInProgress: "Saving iCloud account choice"
        case .configurationSelectionChanged: "iCloud settings choice changed"
        case .storage: "iCloud storage update failed"
        case .segmentFailure: "Listening history needs attention"
        case .persistenceFailed: "Local storage unavailable"
        case .nonPrivateDatabase: "Unsafe iCloud configuration"
        case .engineUnavailable: "iCloud sync unavailable"
        case .unexpected: "iCloud sync failed"
        }
    }

    fileprivate var presentationMessage: String {
        switch cause {
        case .disabled:
            "Turn on iCloud synchronization before syncing."
        case .cancelled:
            "iCloud synchronization was cancelled."
        case .callbackTimedOut:
            "Applying iCloud changes made no progress for 60 seconds while Bleat was active. You can retry after the old sync stops."
        case .stopping:
            "The previous iCloud synchronization is still stopping."
        case .invalidRecord:
            "Bleat received incomplete or inconsistent data from iCloud."
        case .accountSelectionChanged:
            "The selected account configuration is no longer pending. Review the current choices."
        case .accountSelectionInProgress:
            "Wait for the current account choice to finish saving."
        case .configurationSelectionChanged:
            "The iCloud settings changed while your choice was being applied. Review the current settings choices."
        case .storage(let failure):
            switch failure {
            case .invalidLegacyMetadata:
                "Bleat could not read older iCloud record metadata. Your local history and original metadata have been preserved."
            case .invalidLegacyState:
                "Bleat could not read older iCloud synchronization state. The original data has been preserved."
            case .invalidStoredState:
                "Bleat could not read stored iCloud synchronization state. Your local history has been preserved."
            case .migrationVerificationFailed:
                "Bleat could not verify the iCloud storage update. The original data has been preserved."
            case .metadataReadFailed:
                "Bleat could not read local iCloud record metadata."
            case .metadataWriteFailed:
                "Bleat could not save local iCloud record metadata."
            case .stateReadFailed:
                "Bleat could not read local iCloud synchronization state."
            case .stateWriteFailed:
                "Bleat could not save local iCloud synchronization state."
            }
        case .segmentFailure(let failure):
            StatisticsRepositoryError.segmentFailure(failure)
                .presentationMessage
        case .persistenceFailed:
            "Bleat could not save or read the iCloud data on this device."
        case .nonPrivateDatabase:
            "Bleat refused to synchronize because iCloud was not configured to use your private database."
        case .engineUnavailable:
            "Bleat could not initialize iCloud synchronization."
        case .unexpected:
            "Bleat encountered an unexpected iCloud synchronization error."
        case .cloudKit(let failure):
            cloudKitMessage(failure)
        }
    }

    fileprivate var systemImage: String {
        switch cause {
        case .cloudKit(let failure):
            switch failure.code {
            case .networkUnavailable, .networkFailure,
                .serviceUnavailable, .serverResponseLost:
                "icloud.slash"
            case .notAuthenticated, .accountTemporarilyUnavailable:
                "person.crop.circle.badge.exclamationmark"
            case .quotaExceeded:
                "externaldrive.badge.exclamationmark"
            case .permissionFailure, .managedAccountRestricted:
                "lock.trianglebadge.exclamationmark"
            default:
                "exclamationmark.triangle"
            }
        case .persistenceFailed, .storage, .segmentFailure:
            "externaldrive.badge.exclamationmark"
        case .cancelled:
            "xmark.circle"
        case .disabled:
            "icloud.slash"
        case .callbackTimedOut, .stopping, .invalidRecord,
            .accountSelectionChanged, .accountSelectionInProgress,
            .configurationSelectionChanged,
            .nonPrivateDatabase, .engineUnavailable,
            .unexpected:
            "exclamationmark.triangle"
        }
    }

    fileprivate var isRetryable: Bool {
        switch cause {
        case .cloudKit(let failure): failure.isRetryable
        case .storage, .segmentFailure: cause.isRetryable
        case .cancelled, .callbackTimedOut, .persistenceFailed,
            .engineUnavailable:
            true
        case .disabled, .stopping, .invalidRecord, .accountSelectionChanged,
            .accountSelectionInProgress, .configurationSelectionChanged, .nonPrivateDatabase,
            .unexpected:
            false
        }
    }

    fileprivate var remoteTelemetryFailureCategory:
        RemoteTelemetryFailureCategory
    {
        switch cause {
        case .cloudKit(let failure):
            switch failure.code {
            case .notAuthenticated, .accountTemporarilyUnavailable:
                .authentication
            case .permissionFailure, .managedAccountRestricted:
                .authorization
            case .networkUnavailable, .networkFailure, .serverResponseLost:
                .transport
            case .requestRateLimited, .zoneBusy:
                .rateLimited
            case .badContainer, .missingEntitlement, .badDatabase,
                .incompatibleVersion:
                .unsupported
            case .partialFailure, .invalidArguments,
                .serverRecordChanged, .constraintViolation,
                .changeTokenExpired, .batchRequestFailed:
                .invalidResponse
            default:
                .serverRejected
            }
        case .persistenceFailed, .storage:
            .localStorage
        case .segmentFailure(let failure):
            failure.stage == .storageRead || failure.stage == .storageWrite
                ? .localStorage : .invalidResponse
        case .nonPrivateDatabase:
            .sourceBug
        case .cancelled, .stopping, .disabled, .invalidRecord,
            .accountSelectionChanged, .accountSelectionInProgress,
            .configurationSelectionChanged,
            .engineUnavailable,
            .unexpected:
            .unknown
        case .callbackTimedOut:
            .timeout
        }
    }

    private func cloudKitMessage(_ failure: CloudKitFailure) -> String {
        switch failure.code {
        case .notAuthenticated:
            "Sign in to iCloud in Settings to synchronize Bleat."
        case .accountTemporarilyUnavailable:
            "Your iCloud account is temporarily unavailable. Try again when iCloud is ready."
        case .networkUnavailable, .networkFailure, .serverResponseLost:
            "Bleat could not reach iCloud. Check this device's connection and try again."
        case .serviceUnavailable, .zoneBusy:
            "iCloud is temporarily unavailable. Try again later."
        case .requestRateLimited:
            if let retryAfter = failure.retryAfterSeconds {
                "iCloud asked Bleat to wait before synchronizing again. Try again in \(max(1, Int(retryAfter.rounded(.up)))) seconds."
            } else {
                "iCloud asked Bleat to wait before synchronizing again."
            }
        case .quotaExceeded:
            "There is not enough iCloud storage to synchronize Bleat."
        case .permissionFailure, .managedAccountRestricted:
            "This iCloud account is not permitted to synchronize Bleat."
        case .badContainer, .missingEntitlement, .badDatabase,
            .incompatibleVersion:
            "Bleat's iCloud configuration is unavailable in this build."
        case .partialFailure, .serverRecordChanged, .batchRequestFailed,
            .changeTokenExpired, .constraintViolation:
            "Bleat could not merge the iCloud data safely. Try again before changing local data."
        case .operationCancelled:
            "iCloud synchronization was cancelled."
        default:
            "Bleat could not complete iCloud synchronization."
        }
    }
}

@MainActor
@Observable
final class AppModel {
    private let service: any AppServicing
    private let invalidateBookCover: @Sendable (URL, AccountID) async -> Void
    private let removeBookCovers: @Sendable (AccountID) async -> Void
    private let resetBookCovers:
        @Sendable () async throws(BookCoverCacheResetFailure) -> Void
    private var nearbyServerDiscovery: (any NearbyServerDiscovering)?
    private let diagnostics: any DiagnosticRecording
    private let remoteTelemetryConsentStore: RemoteTelemetryConsentStore
    private let remoteTelemetryConsentController:
        any RemoteTelemetryConsentApplying
    private let remoteTelemetryTracer: any RemoteTelemetryTracing
    private let initialLaunchStage: AppLaunchStage
    private let operationObserver:
        (@MainActor @Sendable (AppModelOperationEvent) -> Void)?
    private var hasStarted = false
    private var librariesGeneration: UInt64 = 0
    private(set) var libraryPageGeneration: UInt64 = 0
    private var homeShelvesGeneration: UInt64 = 0
    private var bookProgressGeneration: UInt64 = 0
    private var seriesPageGeneration: UInt64 = 0
    private var searchGeneration: UInt64 = 0
    private var bookDetailGeneration: UInt64 = 0
    private var bookDetailRefreshGeneration: UInt64 = 0
    private var playbackStartGeneration: UInt64 = 0
    @ObservationIgnored
    private var playbackStartTask: Task<PlaybackStartOutcome, Never>?
    @ObservationIgnored
    private var failedPlaybackRetryRequest: PlaybackStartRequest?
    @ObservationIgnored
    private var playbackStartPhase: PlaybackStartPhase?
    @ObservationIgnored
    private var playbackStartInvalidationTask: Task<Void, Never>?
    @ObservationIgnored
    private var bookMediaOperationsInFlight: Set<BookMediaOperationKey> = []
    @ObservationIgnored
    private var bookMediaOperationWaiters:
        [BookMediaOperationKey: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored
    private var liveUpdatesTask: Task<Void, Never>?
    @ObservationIgnored
    private var liveUpdateConnectionSpans: [UUID: RemoteTelemetrySpan] = [:]
    @ObservationIgnored
    private var endpointDiagnosticsTask: Task<Void, Never>?
    @ObservationIgnored
    private var liveRefreshTask: Task<Void, Never>?
    @ObservationIgnored
    private var localSessionSyncTask: Task<Void, Never>?
    @ObservationIgnored
    private var networkPathUpdatesTask: Task<Void, Never>?
    @ObservationIgnored
    private var privateCloudSyncTask: Task<Void, Never>?
    @ObservationIgnored
    private var cloudStorageNoticeObservation: CloudStorageNoticeObservation?
    @ObservationIgnored
    private var privateCloudSyncGeneration: UInt64 = 0
    private var liveUpdatesAreActive = true
    private var pendingLiveLibraryRefresh = false
    private var pendingLiveItemIDs: Set<LibraryItemID> = []
    private var pendingLiveProgressItemIDs: Set<LibraryItemID> = []
    private var pendingLiveFilteredPageRefresh = false
    private var liveRefreshGeneration: UInt64 = 0
    private var bookProgressSnapshots: [LibraryItemID: LibraryBookProgress] =
        [:]
    private var pendingLocalSessionSyncAccounts: [AccountID: ServerAccount] =
        [:]
    @ObservationIgnored
    private var pendingBookProgressMutations: [BookProgressMutationKey: UUID] =
        [:]
    @ObservationIgnored
    private var bookProgressMutationStages:
        [BookProgressMutationKey: BookProgressMutationStage] = [:]
    @ObservationIgnored
    private var bookProgressMutationRevisions:
        [BookProgressMutationKey: UInt64] = [:]
    @ObservationIgnored
    private var bookProgressReconciliationTasks:
        [BookProgressMutationKey: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var bookProgressRevision: UInt64 = 0
    @ObservationIgnored
    private(set) var bookProgressActionGeneration: UInt64 = 0
    private let bookProgressOperationTimeout: Duration
    private let bookDetailOperationTimeout: Duration
    private let bookProgressSleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored
    private var downloadRecoveryTask: Task<Void, Never>?
    @ObservationIgnored
    private var pendingDownloadRecoveryAccounts: [AccountID: ServerAccount] =
        [:]
    @ObservationIgnored
    private var coordinatedLibraryPageTasks:
        [CoordinatedLibraryPageKey: CoordinatedLibraryPageTask] = [:]
    @ObservationIgnored
    private var seriesDownloadPreparationTasks:
        [SeriesDownloadKey: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var seriesDownloadSubmissionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var seriesDownloadSubmissionAccounts: [UUID: AccountID] = [:]
    @ObservationIgnored
    private var bookEditSaveOperation: (id: UUID, itemID: LibraryItemID)?
    @ObservationIgnored
    private var seriesDownloadSubmissionTails:
        [AccountID: SeriesDownloadSubmissionTail] = [:]
    @ObservationIgnored
    private var seriesDownloadBlockedAccounts: Set<AccountID> = []
    private var readySeriesDownloads: [SeriesDownloadRequest] = []
    private var queuedSeriesDownloadFailures: [SeriesDownloadFailureEntry] = []
    private var presentedSeriesDownloadFailure: SeriesDownloadFailureEntry?

    private(set) var phase: AppPhase
    private(set) var launchStage: AppLaunchStage
    private(set) var loginStatus: LoginStatus = .idle
    private(set) var loginDiscovery: ResourceState<DiscoveredServer> = .idle
    private(set) var nearbyServerDiscoveryState: NearbyServerDiscoveryState =
        .idle
    private(set) var accountActionStatus: AccountActionStatus = .idle
    private(set) var isResettingLocalData = false
    private(set) var localDataResetFailure: AppFailure?
    private(set) var endpointDiagnostics: AppEndpointDiagnostics?
    private(set) var liveUpdateConnectionState:
        AudiobookshelfLiveConnectionState = .disconnected
    private(set) var networkPathState: AppNetworkPathState = .unknown
    private(set) var playbackStartTarget: PlaybackStartTarget?
    private(set) var account: ServerAccount?
    private(set) var accounts: [ServerAccount] = []
    private(set) var libraries: ResourceState<[LibrarySummary]> = .idle
    private(set) var librariesRefreshState: ResourceRefreshState = .idle
    private(set) var selectedLibrary: LibrarySummary?
    private(set) var isNavigationReady = false
    private(set) var books: ResourceState<LibraryItemsPage> = .idle
    private(set) var booksRefreshState: ResourceRefreshState = .idle
    private(set) var libraryPaginationState: LibraryPaginationState = .idle
    private let libraryPageMerger = LibraryPageMerger()

    #if DEBUG || BLEAT_UI_TESTING
        /// Resident memory snapshot exposed via accessibility label
        /// `perf.memory` for the performance UI test. Only updated when the
        /// `--ui-testing-large-library` launch argument is present.
        private(set) var perfMemoryLabel: String = ""

        private var isPerformanceTestMode: Bool {
            ProcessInfo.processInfo.arguments.contains(
                "--ui-testing-large-library"
            )
        }

        private func captureMemorySnapshotIfNeeded() {
            guard isPerformanceTestMode else { return }
            perfMemoryLabel = "\(ProcessMemory.residentBytes)"
        }
    #endif
    private(set) var librarySort: LibraryItemSort = .title
    private(set) var librarySortDescending = false
    private(set) var libraryProgressFilter: LibraryProgressFilter?
    private(set) var libraryBrowseMode: LibraryBrowseMode = .title
    private(set) var libraryCategories: ResourceState<[LibraryCategory]> = .idle
    private(set) var libraryCategoriesRefreshState: ResourceRefreshState = .idle
    private(set) var selectedLibraryCategory: LibraryCategory?
    var showsLibraryCategories: Bool {
        selectedLibrary != nil && libraryBrowseMode != .title
            && selectedLibraryCategory == nil
    }
    private var libraryCategoriesGeneration: UInt64 = 0
    private(set) var libraryBrowseFilter: LibraryBrowseFilter = .all
    private(set) var seriesBooks: ResourceState<LibraryItemsPage> = .idle
    private(set) var seriesPaginationState: LibraryPaginationState = .idle
    private(set) var selectedSeries: SeriesDestination?
    private(set) var activeSeriesDownloads: Set<SeriesDownloadKey> = []
    private(set) var pendingSeriesDownload: SeriesDownloadRequest?
    var seriesDownloadFailure: AppFailure? {
        presentedSeriesDownloadFailure?.failure
    }
    private(set) var homeShelves: ResourceState<[LibraryBookShelf]> = .idle
    private(set) var homeShelvesRefreshState: ResourceRefreshState = .idle
    private(set) var searchQuery = ""
    private(set) var searchResults: ResourceState<LibrarySearchResults> = .idle
    private(set) var selectedBookID: LibraryItemID? {
        didSet {
            guard selectedBookID != oldValue,
                let operation = bookEditSaveOperation,
                selectedBookID != operation.itemID
            else { return }
            retireBookEditSave(operation.id)
        }
    }
    private(set) var bookDetail: ResourceState<LibraryBookDetail> = .idle
    private(set) var bookDetailRefreshState: ResourceRefreshState = .idle
    private(set) var bookBookmarks: ResourceState<[AudioBookmark]> = .idle
    private(set) var bookEditSaveState: BookEditSaveState = .idle
    private(set) var bookDeletionState: BookDeletionState = .idle
    private(set) var bookProgressUpdateState: BookProgressUpdateState = .idle
    private(set) var finishedProgressConflicts: [FinishedProgressConflict] = []
    private(set) var presentedFinishedProgressConflict:
        FinishedProgressConflict?
    private var defersFinishedProgressConflictPresentation = false
    private(set) var bookProgressFailures: [BookProgressFailureEntry] = []
    private(set) var presentedBookProgressFailure: BookProgressFailureEntry?
    var bookProgressFailure: AppFailure? {
        presentedBookProgressFailure?.failure
    }
    private(set) var bookFinishedStates: [LibraryItemID: Bool] = [:]
    private(set) var statistics: ResourceState<StatisticsSummary> = .idle
    private(set) var statisticsExploration:
        ResourceState<StatisticsExploration> = .idle
    private(set) var statisticsLiveSlice: ListeningSlice?
    private var statisticsLiveTask: Task<Void, Never>?
    private var statisticsObservationID: UUID?
    private var statisticsObservationQuery: StatisticsQuery?
    private var statisticsObservationAccounts: Set<AccountID> = []
    private var statisticsUpdatesEnabled = false
    private var statisticsLoadingGeneration: UInt64?
    private var statisticsLastUpdateRevision: UInt64 = 0
    private var statisticsLastPresentationRevision: UInt64 = 0
    private var statisticsPendingUpdate: StatisticsUpdate?
    private var statisticsDeliveryTask: Task<Void, Never>?
    private var statisticsDeliveryID: UUID?
    private var statisticsDeliverySchedule = StatisticsLiveDeliverySchedule()
    private let statisticsNow: @Sendable () -> ContinuousClock.Instant
    private let statisticsSleepUntil:
        @Sendable (ContinuousClock.Instant) async throws -> Void
    private(set) var statisticsHistoryProgress:
        [AccountID: StatisticsHistoryProgress] = [:]
    private(set) var statisticsHistoryFailure: AppFailure?
    private(set) var statisticsHistoryFailedAccounts: Set<AccountID> = []
    private(set) var statisticsHistoryFailures: [AccountID: AppFailure] = [:]
    private(set) var statisticsArchiveFailure: AppFailure?
    private var statisticsQuery: StatisticsQuery?
    private var statisticsLoadGeneration: UInt64 = 0
    private(set) var privateCloudState: PrivateCloudState = .idle
    private(set) var privateCloudDataClearState: PrivateCloudDataClearState =
        .idle
    private(set) var cloudAccountRestoreState: CloudAccountRestoreState = .idle
    private(set) var cloudStorageUpgradeNoticePending = false
    private var cloudStorageNoticeReminderAfter: Date?
    static let cloudStorageNoticeReminderKey =
        "bleat.cloudStorageUpgrade.v4.remindAfter"
    @ObservationIgnored private let cloudStorageNoticeDefaults: UserDefaults
    private(set) var privateCloudSyncAvailable = true
    private(set) var cloudDataDeletionAvailability:
        AppCloudDataDeletionAvailability = .unavailable
    private(set) var privateCloudSyncEnabled = true
    private(set) var canCancelPrivateCloudSynchronization = false
    private(set) var pendingCloudServerConfigurationChanges:
        [CloudServerConfigurationChange] = []
    private(set) var cloudAccountSelectionDeferred = false
    private var isResolvingCloudAccountSelection = false
    private(set) var pendingCloudConfigurationConflict:
        CloudConfigurationConflict?
    private(set) var remoteTelemetryEnabled: Bool
    private(set) var remoteTelemetryTokenAvailability:
        TelemetryTokenAvailability = .disabled
    @ObservationIgnored
    private var remoteTelemetryTokenAvailabilityGeneration: UInt64 = 0
    let playback: PlaybackModel
    let downloads: DownloadModel
    let transcription: ChapterTranscriptionModel

    func transcriptionJob(for account: ServerAccount, itemID: LibraryItemID)
        async throws(AppServiceError) -> ChapterTranscriptionJob?
    {
        do {
            return try await service.transcriptionJob(
                accountID: account.id, itemID: itemID)
        } catch {
            await diagnostics.record(
                .failed(
                    .loadTranscriptionJob, category: .app,
                    failureCode: error.transcriptCacheDiagnosticFailureCode))
            throw error
        }
    }

    func saveTranscriptionJob(
        _ job: ChapterTranscriptionJob,
        replacing expected: ChapterTranscriptionJob?,
        transcript: CachedChapterTranscript? = nil, for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws(AppServiceError) {
        do {
            try await service.saveTranscriptionJob(
                job, replacing: expected, transcript: transcript,
                accountID: account.id, itemID: itemID)
        } catch {
            await diagnostics.record(
                .failed(
                    transcript == nil
                        ? .checkpointTranscriptionJob
                        : .commitTranscriptionChapter, category: .app,
                    failureCode: error.transcriptCacheDiagnosticFailureCode))
            throw error
        }
    }

    func recordTranscriptionSourceFailure(
        _ failure: ChapterTranscriptionJobFailure
    ) async {
        await diagnostics.record(
            .failed(
                .validateTranscriptionSource, category: .app,
                failureCode: failure.diagnosticCode))
    }

    func cachedChapterTranscripts(
        for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws -> [CachedChapterTranscript] {
        try await service.cachedChapterTranscripts(
            accountID: account.id,
            itemID: itemID
        )
    }

    func saveCachedChapterTranscript(
        _ transcript: CachedChapterTranscript,
        for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws {
        try await service.saveCachedChapterTranscript(
            transcript,
            accountID: account.id,
            itemID: itemID
        )
    }

    func cachedChapterTranscriptionTaskState(
        for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws -> CachedChapterTranscriptionTaskState? {
        try await service.cachedChapterTranscriptionTaskState(
            accountID: account.id,
            itemID: itemID
        )
    }

    func saveCachedChapterTranscriptionTaskState(
        _ state: CachedChapterTranscriptionTaskState,
        for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws {
        try await service.saveCachedChapterTranscriptionTaskState(
            state,
            accountID: account.id,
            itemID: itemID
        )
    }

    func hasCachedChapterTranscriptData(
        for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws(AppServiceError) -> Bool {
        do {
            return try await service.hasCachedChapterTranscriptData(
                accountID: account.id,
                itemID: itemID
            )
        } catch let error {
            await diagnostics.record(
                .failed(
                    .inspectTranscriptCache,
                    category: .app,
                    failureCode: error.transcriptCacheDiagnosticFailureCode
                )
            )
            throw error
        }
    }

    func deleteCachedChapterTranscriptData(
        for account: ServerAccount,
        itemID: LibraryItemID
    ) async throws(AppServiceError) {
        do {
            try await service.deleteCachedChapterTranscriptData(
                accountID: account.id,
                itemID: itemID
            )
        } catch let error {
            await diagnostics.record(
                .failed(
                    .deleteTranscriptCache,
                    category: .app,
                    failureCode: error.transcriptCacheDiagnosticFailureCode
                )
            )
            throw error
        }
    }

    @ObservationIgnored private let ownedLocalState: ModelLocalState

    init(
        service: any AppServicing,
        cloudStorageNoticeDefaults: UserDefaults? = nil,
        nearbyServerDiscovery: (any NearbyServerDiscovering)? = nil,
        bootstrapError: AppBootstrapError? = nil,
        downloadsStorageRootURL: URL? = nil,
        downloadsBackgroundSessionIdentifier: String =
            bleatBackgroundDownloadSessionIdentifier,
        diagnostics: any DiagnosticRecording =
            SystemDiagnosticRecorder.shared,
        initialLaunchStage: AppLaunchStage? = nil,
        transcription: ChapterTranscriptionModel? = nil,
        remoteTelemetryConsentStore: RemoteTelemetryConsentStore? = nil,
        remoteTelemetryConsentController:
            any RemoteTelemetryConsentApplying =
            InactiveRemoteTelemetryConsentController(),
        remoteTelemetryTracer: any RemoteTelemetryTracing =
            InactiveRemoteTelemetryTracer(),
        operationObserver:
            (@MainActor @Sendable (AppModelOperationEvent) -> Void)? = nil,
        localSessionStore: LocalPlaybackSessionStore? = nil,
        remoteTelemetryDownloadLogger: any RemoteTelemetryDownloadLogging =
            InactiveRemoteTelemetryDownloadLogger(),
        playbackPositionStore: PlaybackPositionStore? = nil,
        playbackPreferencesStore: PlaybackPreferencesStore? = nil,
        nowPlayingCoordinator: NowPlayingCoordinator? = nil,
        audioSession: PlaybackAudioSession = .system,
        bookProgressOperationTimeout: Duration = .seconds(30),
        bookDetailOperationTimeout: Duration = .seconds(30),
        bookProgressSleep: @escaping @Sendable (Duration) async throws -> Void =
            {
                try await Task.sleep(for: $0)
            },
        statisticsNow: @escaping @Sendable () -> ContinuousClock.Instant = {
            ContinuousClock().now
        },
        statisticsSleepUntil:
            @escaping @Sendable (ContinuousClock.Instant) async throws -> Void =
            {
                try await ContinuousClock().sleep(
                    until: $0, tolerance: .milliseconds(100))
            },
        downloadRemovalStorageCheckpoint:
            @escaping @MainActor @Sendable () async throws -> Void = {},
        invalidateBookCover:
            @escaping @Sendable (URL, AccountID) async -> Void =
            BookCoverImageLoader.invalidateShared(for:accountID:),
        resetBookCovers:
            @escaping @Sendable () async throws(BookCoverCacheResetFailure) ->
            Void =
            BookCoverImageLoader.resetSharedLocalData,
        removeBookCovers:
            @escaping @Sendable (AccountID) async -> Void =
            BookCoverImageLoader.removeShared(for:)
    ) {
        let localState = ModelLocalState()
        ownedLocalState = localState
        let cloudStorageNoticeDefaults =
            cloudStorageNoticeDefaults ?? localState.defaults
        let localSessionStore =
            localSessionStore
            ?? localState.sessionStore()
        let playbackPositionStore =
            playbackPositionStore
            ?? localState.positionStore()
        self.service = service
        self.invalidateBookCover = invalidateBookCover
        self.resetBookCovers = resetBookCovers
        self.removeBookCovers = removeBookCovers
        self.cloudStorageNoticeDefaults = cloudStorageNoticeDefaults
        self.cloudStorageNoticeReminderAfter =
            cloudStorageNoticeDefaults
            .object(forKey: Self.cloudStorageNoticeReminderKey) as? Date
        cloudStorageUpgradeNoticePending = CloudStorageUpgradeNotice.isPending(
            in: cloudStorageNoticeDefaults)
        self.playbackPositionStore = playbackPositionStore
        self.statisticsNow = statisticsNow
        self.statisticsSleepUntil = statisticsSleepUntil
        self.nearbyServerDiscovery = nearbyServerDiscovery
        self.diagnostics = diagnostics
        let consentStore =
            remoteTelemetryConsentStore
            ?? RemoteTelemetryConsentStore(defaults: localState.defaults)
        self.remoteTelemetryConsentStore = consentStore
        self.remoteTelemetryConsentController =
            remoteTelemetryConsentController
        self.remoteTelemetryTracer = remoteTelemetryTracer
        self.operationObserver = operationObserver
        self.bookProgressOperationTimeout = bookProgressOperationTimeout
        self.bookDetailOperationTimeout = bookDetailOperationTimeout
        self.bookProgressSleep = bookProgressSleep
        remoteTelemetryEnabled = consentStore.isEnabled
        let launchStage =
            initialLaunchStage
            ?? AppLaunchStage.randomlySelectedInitialStage()
        self.initialLaunchStage = launchStage
        self.launchStage = launchStage
        let subsystems = Self.makePlaybackAndDownloads(
            service: service,
            defaults: localState.defaults,
            downloadsStorageRootURL: downloadsStorageRootURL
                ?? localState.downloadsRoot,
            downloadsBackgroundSessionIdentifier:
                downloadsBackgroundSessionIdentifier,
            diagnostics: diagnostics,
            playbackPositionStore: playbackPositionStore,
            playbackPreferencesStore: playbackPreferencesStore,
            nowPlayingCoordinator: nowPlayingCoordinator,
            audioSession: audioSession,
            remoteTelemetryTracer: remoteTelemetryTracer,
            localSessionStore: localSessionStore,
            remoteTelemetryDownloadLogger: remoteTelemetryDownloadLogger,
            downloadRemovalStorageCheckpoint:
                downloadRemovalStorageCheckpoint
        )
        self.playback = subsystems.playback
        self.downloads = subsystems.downloads
        self.transcription =
            transcription
            ?? ChapterTranscriptionModel(
                remoteTelemetryTracer: remoteTelemetryTracer
            )
        if let bootstrapError {
            hasStarted = true
            switch bootstrapError {
            case .persistenceUnavailable:
                phase = .unavailable(.persistenceUnavailable)
            case .storedDataMigrationFailed:
                phase = .unavailable(
                    AppFailure(.appStart, .storedDataMigrationFailed)
                )
            }
        } else {
            phase = .launching
        }
        self.playback.resumeSelectionHandler = { [weak self] in
            self?.requestSelectionResume() ?? .unavailable
        }
        self.playback.enableBootstrapResume()
        self.playback.cancelSelectionResume = { [weak self] in
            self?.cancelPendingSelectionResume()
        }
        remoteTelemetryConsentController
            .applyRemoteTelemetryConsent(
                remoteTelemetryEnabled,
                storageGeneration: consentStore.reconcileStorageGeneration()
            )
        cloudStorageNoticeObservation = CloudStorageNoticeObservation {
            [weak self] in
            guard let self else { return }
            self.cloudStorageUpgradeNoticePending =
                CloudStorageUpgradeNotice.isPending(
                    in: self.cloudStorageNoticeDefaults)
        }
        cloudStorageUpgradeNoticePending = CloudStorageUpgradeNotice.isPending(
            in: cloudStorageNoticeDefaults)
    }

    func setRemoteTelemetryEnabled(_ enabled: Bool) {
        guard remoteTelemetryEnabled != enabled else { return }

        // Persist withdrawal before crossing the asynchronous runtime
        // boundary. A later exporter must independently consult this setting
        // before export or token renewal.
        let storageGeneration = remoteTelemetryConsentStore.setEnabled(enabled)
        remoteTelemetryEnabled = enabled
        remoteTelemetryTokenAvailabilityGeneration &+= 1
        if !enabled {
            remoteTelemetryTokenAvailability = .disabled
        }
        remoteTelemetryConsentController
            .applyRemoteTelemetryConsent(
                enabled,
                storageGeneration: storageGeneration
            )
    }

    func reloadRemoteTelemetryConsent() {
        setRemoteTelemetryEnabled(remoteTelemetryConsentStore.isEnabled)
    }

    func setRemoteTelemetryForeground(_ foreground: Bool) {
        if foreground {
            reloadRemoteTelemetryConsent()
        }
        remoteTelemetryConsentController
            .setRemoteTelemetryForeground(foreground)
        Task {
            await service.setPrivateCloudSynchronizationForeground(
                foreground
            )
        }
    }

    func refreshRemoteTelemetryTokenAvailability() async {
        let generation = remoteTelemetryTokenAvailabilityGeneration
        let availability =
            await remoteTelemetryConsentController.telemetryTokenAvailability()
        guard generation == remoteTelemetryTokenAvailabilityGeneration else {
            return
        }
        remoteTelemetryTokenAvailability = availability
    }

    func monitorRemoteTelemetryTokenAvailability(
        interval: Duration = .seconds(1)
    ) async {
        while !Task.isCancelled {
            await refreshRemoteTelemetryTokenAvailability()
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }

    func makeNearbyServerDiscovery() -> BonjourNearbyServerDiscovery {
        BonjourNearbyServerDiscovery(tracer: remoteTelemetryTracer)
    }

    func startNearbyServerDiscovery() {
        let discovery =
            nearbyServerDiscovery
            ?? makeNearbyServerDiscovery()
        nearbyServerDiscovery = discovery
        discovery.start { [weak self] state in
            self?.nearbyServerDiscoveryState = state
        }
    }

    func cancelNearbyServerDiscovery() {
        nearbyServerDiscovery?.cancel()
        nearbyServerDiscoveryState = .idle
    }

    func discoverLoginServer(_ serverAddress: String) async {
        let trimmed = serverAddress.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else {
            loginDiscovery = .idle
            return
        }
        loginDiscovery = .loading
        do {
            loginDiscovery = .loaded(
                try await service.discoverServer(serverAddress: trimmed)
            )
        } catch let error {
            loginDiscovery = .failed(
                AppFailure(operation: .login, serviceError: error)
            )
        }
    }

    private static func makePlaybackAndDownloads(
        service: any AppServicing,
        defaults: UserDefaults,
        downloadsStorageRootURL: URL?,
        downloadsBackgroundSessionIdentifier: String,
        diagnostics: any DiagnosticRecording,
        playbackPositionStore: PlaybackPositionStore,
        playbackPreferencesStore: PlaybackPreferencesStore?,
        nowPlayingCoordinator: NowPlayingCoordinator?,
        audioSession: PlaybackAudioSession,
        remoteTelemetryTracer: any RemoteTelemetryTracing,
        localSessionStore: LocalPlaybackSessionStore,
        remoteTelemetryDownloadLogger: any RemoteTelemetryDownloadLogging,
        downloadRemovalStorageCheckpoint:
            @escaping @MainActor @Sendable () async throws -> Void
    ) -> (playback: PlaybackModel, downloads: DownloadModel) {
        let playback = PlaybackModel(
            service: service,
            positionStore: playbackPositionStore,
            localSessionStore: localSessionStore,
            preferencesStore: playbackPreferencesStore,
            nowPlayingCoordinator: nowPlayingCoordinator
                ?? NowPlayingCoordinator(
                    registersRemoteCommands: ModelLocalState
                        .registersRemoteCommands),
            audioSession: audioSession,
            diagnostics: diagnostics,
            remoteTelemetryTracer: remoteTelemetryTracer
        )
        let downloads = DownloadModel(
            service: service,
            defaults: defaults,
            storageRootURL: downloadsStorageRootURL,
            diagnostics: diagnostics,
            remoteTelemetryTracer: remoteTelemetryTracer,
            remoteTelemetryDownloadLogger: remoteTelemetryDownloadLogger,
            backgroundSessionIdentifier:
                downloadsBackgroundSessionIdentifier,
            removalStorageCheckpoint: downloadRemovalStorageCheckpoint
        )
        playback.setAutomaticDownloadHandler { [weak downloads] activity in
            await downloads?.handleAutomaticPlaybackActivity(activity)
        }
        playback.setAutomaticCachedPlaybackHandlers(
            resolve: { [weak downloads] accountID, itemID, time in
                guard let downloads,
                    let record = downloads.record(
                        accountID: accountID,
                        itemID: itemID
                    )
                else {
                    return nil
                }
                return await downloads.automaticCachedPlaybackWindow(
                    for: record,
                    containing: time
                )
            },
            release: { [weak downloads] pin in
                downloads?.releaseAutomaticCachePin(pin)
            }
        )
        return (playback, downloads)
    }

    private let playbackPositionStore: PlaybackPositionStore
    private var bootstrapTask: Task<Void, Never>?
    private var selectionResumeTask: Task<Void, Never>?
    private var selectionResumeGeneration: UInt64 = 0
    @ObservationIgnored
    private(set) var selectionResumeCompletionSequenceForTesting = 0
    var selectionResumeFailure: AppFailure?

    func dismissSelectionResumeFailure() {
        selectionResumeFailure = nil
    }

    func start() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }
        guard !hasStarted else { return }
        let task = Task { await self.performStart() }
        bootstrapTask = task
        await task.value
        bootstrapTask = nil
    }

    private func performStart() async {
        guard !hasStarted else {
            return
        }
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .appLaunch
        )
        var telemetryOutcome = RemoteTelemetryOutcome.cancelled
        defer { telemetrySpan.end(telemetryOutcome) }
        hasStarted = true
        await diagnostics.record(
            .started(.appStart, category: .app)
        )

        do {
            if try await service.prepareRestoredCloudPreferences() {
                playback.reloadSyncedPreferences()
                downloads.reloadSyncedPreferences()
            }
            await BookCoverImageLoader.shared.setTracer(remoteTelemetryTracer)
            if let endpointRouter = await service.serverEndpointRouter() {
                await BookCoverImageLoader.shared.setEndpointRouter(
                    endpointRouter
                )
            }
            privateCloudSyncAvailable =
                await service.isPrivateCloudSyncAvailable()
            await refreshCloudDataDeletionAvailability()
            if privateCloudSyncAvailable {
                privateCloudSyncEnabled =
                    await service.isPrivateCloudSyncEnabled()
            } else {
                privateCloudSyncEnabled = false
            }
            if privateCloudSyncEnabled {
                privateCloudState = .idle
            } else {
                privateCloudState = .disabled
            }
            launchStage = .restoringAccount
            await diagnostics.record(
                .started(.restoreAccounts, category: .auth)
            )
            let selection = try await service.accountSelection()
            accounts = selection.accounts
            if let pending = accounts.first(where: {
                $0.connectionState == .reauthenticationRequired
            }) {
                cloudAccountRestoreState = .awaitingCredentials(pending.id)
            }
            await diagnostics.record(
                .completed(
                    .restoreAccounts,
                    category: .auth,
                    count: accounts.count
                )
            )
            let restoredAccount = selection.activeAccount
            if let restoredAccount,
                !accounts.contains(where: { $0.id == restoredAccount.id })
            {
                accounts.append(restoredAccount)
            }
            launchStage = .restoringDownloads
            await downloads.start(accounts: accounts)
            await downloads.removeOrphanedDownloads(
                retaining: Set(accounts.map(\.id))
            )
            startNetworkPathUpdates()
            schedulePendingLocalSessionSync(for: accounts)
            guard let restoredAccount else {
                playbackPositionStore.clearLastPlaying()
                playback.disableBootstrapResume()
                phase = .signedOut
                await diagnostics.record(
                    .transition(
                        category: .app,
                        from: .launching,
                        to: .signedOut
                    )
                )
                await diagnostics.record(
                    .completed(.appStart, category: .app)
                )
                telemetryOutcome = .succeeded
                schedulePrivateCloudSyncAfterLaunch()
                return
            }
            account = restoredAccount
            restoreLastPlayingSelection()
            phase = .signedIn
            await diagnostics.record(
                .transition(
                    category: .app,
                    from: .launching,
                    to: .signedIn
                )
            )
            await loadLibraries()
            await loadStatistics()
            Task {
                await self.refreshStatisticsHistory(
                    force: false, targetAccountID: restoredAccount.id
                )
            }
            startLiveUpdates(for: restoredAccount)
            await diagnostics.record(
                .completed(.appStart, category: .app)
            )
            telemetryOutcome = .succeeded
            schedulePrivateCloudSyncAfterLaunch()
            #if DEBUG || BLEAT_UI_TESTING
                captureMemorySnapshotIfNeeded()
            #endif
        } catch let error {
            let failure = AppFailure(operation: .appStart, serviceError: error)
            telemetryOutcome = failure.remoteTelemetryOutcome
            phase = .unavailable(failure)
            await diagnostics.record(
                .failed(
                    .appStart,
                    category: .app,
                    failureCode: failure.diagnosticFailureCode,
                    listeningSegmentFailure: failure.listeningSegmentFailure
                )
            )
            await diagnostics.record(
                .transition(
                    category: .app,
                    from: .launching,
                    to: .unavailable
                )
            )
        }
    }

    func retryStart() async {
        guard case .unavailable = phase else {
            return
        }
        hasStarted = false
        phase = .launching
        launchStage = initialLaunchStage
        await start()
    }

    @discardableResult
    func login(
        serverAddress: String,
        username: String,
        password: String
    ) async -> Bool {
        guard !loginStatus.isSubmitting, !isResettingLocalData else {
            return false
        }
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .accountConnection,
            source: .remote
        )
        var telemetryOutcome = RemoteTelemetryOutcome.cancelled
        defer { telemetrySpan.end(telemetryOutcome) }
        loginStatus = .submitting(.checkingServer)
        await diagnostics.record(
            .started(.login, category: .auth)
        )

        do {
            let authenticatedAccount = try await service.login(
                serverAddress: serverAddress,
                username: username,
                password: password,
                progress: { [weak self] stage in
                    await self?.updateSubmissionStage(stage)
                }
            )
            account = authenticatedAccount
            accounts.removeAll { $0.id == authenticatedAccount.id }
            accounts.append(authenticatedAccount)
            accounts.sort(by: Self.sortAccounts)
            phase = .signedIn
            loginStatus = .idle
            await diagnostics.record(
                .completed(.login, category: .auth)
            )
            await diagnostics.record(
                .transition(
                    category: .app,
                    from: .signedOut,
                    to: .signedIn
                )
            )
            await downloads.start(accounts: [authenticatedAccount])
            schedulePendingLocalSessionSync(for: authenticatedAccount)
            await loadLibraries()
            await loadStatistics()
            Task {
                await self.refreshStatisticsHistory(
                    force: false, targetAccountID: authenticatedAccount.id
                )
            }
            await synchronizePrivateCloud()
            startLiveUpdates(for: authenticatedAccount)
            telemetryOutcome = .succeeded
            return true
        } catch let error {
            let failure = AppFailure(operation: .login, serviceError: error)
            telemetryOutcome = failure.remoteTelemetryOutcome
            loginStatus = .failed(failure)
            await diagnostics.record(
                .failed(
                    .login,
                    category: .auth,
                    failureCode: failure.diagnosticFailureCode
                )
            )
            return false
        }
    }

    @discardableResult
    func loginWithOpenID(serverAddress: String) async -> Bool {
        guard !loginStatus.isSubmitting, !isResettingLocalData else {
            return false
        }
        loginStatus = .submitting(.checkingServer)
        await diagnostics.record(.started(.login, category: .auth))
        do {
            let authenticatedAccount = try await service.loginWithOpenID(
                serverAddress: serverAddress,
                progress: { [weak self] stage in
                    await self?.updateSubmissionStage(stage)
                }
            )
            account = authenticatedAccount
            accounts.removeAll { $0.id == authenticatedAccount.id }
            accounts.append(authenticatedAccount)
            accounts.sort(by: Self.sortAccounts)
            phase = .signedIn
            loginStatus = .idle
            await downloads.start(accounts: [authenticatedAccount])
            await loadLibraries()
            await loadStatistics()
            Task {
                await self.refreshStatisticsHistory(
                    force: false, targetAccountID: authenticatedAccount.id
                )
            }
            startLiveUpdates(for: authenticatedAccount)
            await diagnostics.record(.completed(.login, category: .auth))
            return true
        } catch let error {
            let failure = AppFailure(operation: .login, serviceError: error)
            loginStatus = .failed(failure)
            await diagnostics.record(
                .failed(
                    .login,
                    category: .auth,
                    failureCode: failure.diagnosticFailureCode
                )
            )
            return false
        }
    }

    func prepareAccountLogin() {
        loginStatus = .idle
        loginDiscovery = .idle
    }

    private func updateSubmissionStage(_ stage: AccountSubmissionStage) {
        guard loginStatus.isSubmitting else {
            return
        }
        loginStatus = .submitting(stage)
    }

    @discardableResult
    func reauthenticateWithOpenID() async -> Bool {
        guard let account else {
            loginStatus = .failed(
                AppFailure(.reauthenticate, .authenticationRequired)
            )
            return false
        }
        guard !loginStatus.isSubmitting else {
            return false
        }
        loginStatus = .submitting(.checkingServer)
        do {
            let authenticated = try await service.reauthenticateWithOpenID(
                account,
                progress: { [weak self] stage in
                    await self?.updateSubmissionStage(stage)
                }
            )
            self.account = authenticated
            accounts.removeAll { $0.id == authenticated.id }
            accounts.append(authenticated)
            accounts.sort(by: Self.sortAccounts)
            loginStatus = .idle
            await loadLibraries()
            await loadStatistics()
            Task {
                await self.refreshStatisticsHistory(
                    force: false, targetAccountID: authenticated.id
                )
            }
            startLiveUpdates(for: authenticated)
            return true
        } catch let error {
            loginStatus = .failed(
                AppFailure(operation: .reauthenticate, serviceError: error)
            )
            return false
        }
    }

    func updateAccount(
        _ account: ServerAccount,
        serverAddress: String,
        localServerAddress: String,
        username: String,
        password: String,
        allowUnvalidatedLocalServer: Bool = false
    ) async -> AccountUpdateResult {
        guard !loginStatus.isSubmitting else {
            return .failed
        }
        if self.account?.id == account.id {
            await invalidatePlaybackStarts()
        }
        await cancelPrivateCloudSynchronization()
        loginStatus = .submitting(.checkingServer)
        do {
            let outcome = try await service.updateAccount(
                account,
                serverAddress: serverAddress,
                localServerAddress: localServerAddress,
                username: username,
                password: password,
                localServerValidation:
                    allowUnvalidatedLocalServer
                    ? .allowUnvalidated
                    : .required,
                progress: { [weak self] stage in
                    await self?.updateSubmissionStage(stage)
                }
            )
            let updated: ServerAccount
            switch outcome {
            case .updated(let account):
                updated = account
            case .localServerValidationFailed(let error):
                let failure = AppFailure(
                    operation: .reauthenticate,
                    serviceError: error
                )
                loginStatus = .idle
                return .localServerValidationFailed(failure)
            }
            accounts.removeAll { $0.id == updated.id }
            accounts.append(updated)
            accounts.sort(by: Self.sortAccounts)
            if self.account?.id == updated.id {
                await stopLiveUpdatesAndWait()
                self.account = updated
                resetBrowsingResourcesForAccountChange()
                await downloads.start(accounts: [updated])
                await loadLibraries()
                startLiveUpdates(for: updated)
            }
            if privateCloudSyncEnabled {
                privateCloudState = .syncing
                do {
                    try await service
                        .forcePushPrivateCloudServerConfiguration(updated)
                    pendingCloudServerConfigurationChanges.removeAll {
                        $0.id == updated.id
                    }
                    privateCloudState = .idle
                } catch let error {
                    privateCloudState = .failed(
                        AppFailure(
                            operation: .privateCloudSync,
                            serviceError: error
                        )
                    )
                }
            }
            loginStatus = .idle
            return .saved
        } catch let error {
            loginStatus = .failed(
                AppFailure(
                    operation: .reauthenticate,
                    serviceError: error
                )
            )
            return .failed
        }
    }

    @discardableResult
    func reauthenticate(password: String) async -> Bool {
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .accountConnection,
            source: .remote
        )
        var telemetryOutcome = RemoteTelemetryOutcome.cancelled
        defer { telemetrySpan.end(telemetryOutcome) }
        guard let account else {
            let failure = AppFailure(
                .reauthenticate,
                .authenticationRequired
            )
            loginStatus = .failed(failure)
            telemetryOutcome = failure.remoteTelemetryOutcome
            return false
        }
        guard !loginStatus.isSubmitting else {
            return false
        }
        loginStatus = .submitting(.signingIn)
        await diagnostics.record(
            .started(.reauthenticate, category: .auth)
        )

        do {
            let authenticatedAccount = try await service.reauthenticate(
                account,
                password: password
            )
            self.account = authenticatedAccount
            accounts.removeAll { $0.id == authenticatedAccount.id }
            accounts.append(authenticatedAccount)
            accounts.sort(by: Self.sortAccounts)
            loginStatus = .idle
            await diagnostics.record(
                .completed(.reauthenticate, category: .auth)
            )
            await downloads.start(accounts: [authenticatedAccount])
            schedulePendingLocalSessionSync(for: authenticatedAccount)
            await loadLibraries()
            startLiveUpdates(for: authenticatedAccount)
            telemetryOutcome = .succeeded
            return true
        } catch let error {
            let failure = AppFailure(
                operation: .reauthenticate, serviceError: error)
            telemetryOutcome = failure.remoteTelemetryOutcome
            loginStatus = .failed(failure)
            await diagnostics.record(
                .failed(
                    .reauthenticate,
                    category: .auth,
                    failureCode: failure.diagnosticFailureCode
                )
            )
            return false
        }
    }

    func switchAccount(to selectedAccount: ServerAccount) async {
        guard selectedAccount.id != account?.id else {
            return
        }
        guard accountActionStatus == .idle else {
            return
        }
        accountActionStatus = .switching
        cancelPendingSelectionResume()
        await invalidatePlaybackStarts()
        await cancelPrivateCloudSynchronization()
        await stopLiveUpdatesAndWait()
        await diagnostics.record(
            .started(.switchAccount, category: .auth)
        )
        await playback.stopForAccountSwitch()
        do {
            try await service.activateAccount(selectedAccount)
            account = selectedAccount
            resetBrowsingResourcesForAccountChange()
            await downloads.start(accounts: [selectedAccount])
            schedulePendingLocalSessionSync(for: selectedAccount)
            await loadLibraries()
            startLiveUpdates(for: selectedAccount)
            accountActionStatus = .idle
            await diagnostics.record(
                .completed(.switchAccount, category: .auth)
            )
        } catch let error {
            let failure = AppFailure(
                operation: .switchAccount, serviceError: error)
            accountActionStatus = .failed(
                failure
            )
            if let account {
                startLiveUpdates(for: account)
            }
            await diagnostics.record(
                .failed(
                    .switchAccount,
                    category: .auth,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func loadLibraries() async {
        if case .loaded = libraries {
            await refreshLibraries()
            return
        }
        guard let account else {
            libraries = .failed(
                AppFailure(.loadLibraries, .authenticationRequired)
            )
            return
        }
        await refreshBookProgress(for: account)
        librariesGeneration &+= 1
        let operationGeneration = librariesGeneration
        await diagnostics.record(
            .started(.loadLibraries, category: .api)
        )
        libraries = .loading
        librariesRefreshState = .idle
        isNavigationReady = false
        let previouslySelectedLibraryID = selectedLibrary?.id
        libraryPageGeneration &+= 1
        books = .idle
        booksRefreshState = .idle
        libraryPaginationState = .idle
        homeShelves = .idle
        homeShelvesRefreshState = .idle
        resetSearch()
        resetBookDetail()
        resetSeriesBrowse()

        do {
            let loadedLibraries = try await service.libraries(for: account)
                .filter { library in
                    library.mediaType == .book
                }
            guard !Task.isCancelled,
                operationGeneration == librariesGeneration,
                self.account?.id == account.id
            else {
                return
            }
            libraries = .loaded(loadedLibraries)
            await diagnostics.record(
                .completed(
                    .loadLibraries,
                    category: .api,
                    count: loadedLibraries.count
                )
            )
            guard
                let library = previouslySelectedLibraryID.flatMap({ id in
                    loadedLibraries.first(where: { $0.id == id })
                }) ?? loadedLibraries.first
            else {
                selectedLibrary = nil
                if previouslySelectedLibraryID != nil {
                    clearEntityBrowseFilter()
                }
                return
            }
            if previouslySelectedLibraryID != nil,
                library.id != previouslySelectedLibraryID
            {
                selectedLibrary = nil
            }
            await selectLibrary(library)
        } catch let error {
            guard !Task.isCancelled,
                operationGeneration == librariesGeneration,
                self.account?.id == account.id
            else {
                return
            }
            let failure = AppFailure(
                operation: .loadLibraries, serviceError: error)
            libraries = .failed(failure)
            await diagnostics.record(
                .failed(
                    .loadLibraries,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func refreshLibraries() async {
        if let account {
            await refreshBookProgress(for: account)
        }
        guard !Task.isCancelled else { return }
        await refreshLibrariesContent()
    }

    func refreshLibrariesForPullToRefresh() async {
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .libraryRefresh,
            source: .remote
        )
        let startingGeneration = librariesGeneration
        if let account {
            await refreshBookProgress(for: account)
        }
        await refreshLibrariesContent()
        let expectedGeneration = startingGeneration &+ 1
        let outcome =
            librariesGeneration == expectedGeneration
            ? currentLibraryRefreshOutcome(includeLibraries: true)
            : .cancelled
        telemetrySpan.end(outcome)
    }

    private func refreshLibrariesContent() async {
        guard !Task.isCancelled else { return }
        librariesGeneration &+= 1
        let operationGeneration = librariesGeneration
        guard let account else {
            let appFailure = AppFailure(
                .loadLibraries,
                .authenticationRequired
            )
            let failure = ResourceRefreshState.failed(appFailure)
            if librariesRefreshState != failure {
                librariesRefreshState = failure
            }
            return
        }
        await diagnostics.record(
            .started(.loadLibraries, category: .api)
        )
        do {
            let loadedLibraries = try await service.refreshedLibraries(
                for: account
            )
            .filter { $0.mediaType == .book }
            guard !Task.isCancelled,
                operationGeneration == librariesGeneration,
                self.account?.id == account.id
            else {
                return
            }
            let loadedState = ResourceState.loaded(loadedLibraries)
            if libraries != loadedState {
                libraries = loadedState
            }
            if librariesRefreshState != .idle {
                librariesRefreshState = .idle
            }
            await diagnostics.record(
                .completed(
                    .loadLibraries,
                    category: .api,
                    count: loadedLibraries.count
                )
            )
            guard let currentLibrary = selectedLibrary else {
                guard let firstLibrary = loadedLibraries.first else {
                    setEmptyLibraryContentIfChanged()
                    return
                }
                await selectLibrary(firstLibrary)
                return
            }
            guard
                let retainedLibrary = loadedLibraries.first(where: {
                    $0.id == currentLibrary.id
                })
            else {
                selectedLibrary = nil
                clearEntityBrowseFilter()
                resetSearch()
                resetBookDetail()
                resetSeriesBrowse()
                guard let firstLibrary = loadedLibraries.first else {
                    libraryPageGeneration &+= 1
                    setEmptyLibraryContentIfChanged()
                    booksRefreshState = .idle
                    homeShelvesRefreshState = .idle
                    return
                }
                await selectLibrary(firstLibrary)
                return
            }
            if selectedLibrary != retainedLibrary {
                selectedLibrary = retainedLibrary
            }
            await refreshSelectedLibraryContent()
        } catch let error {
            guard !Task.isCancelled,
                operationGeneration == librariesGeneration,
                self.account?.id == account.id
            else {
                return
            }
            let failure = AppFailure(
                operation: .loadLibraries, serviceError: error)
            let failedState = ResourceRefreshState.failed(failure)
            if librariesRefreshState != failedState {
                librariesRefreshState = failedState
            }
            await diagnostics.record(
                .failed(
                    .loadLibraries,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func selectLibrary(_ library: LibrarySummary) async {
        guard let account else {
            books = .failed(
                AppFailure(.loadLibraryPage, .authenticationRequired)
            )
            homeShelves = .failed(
                AppFailure(.loadHome, .authenticationRequired)
            )
            return
        }
        if selectedLibrary?.id == library.id {
            if selectedLibrary != library {
                selectedLibrary = library
            }
            await refreshSelectedLibrary()
            return
        }
        if selectedLibrary?.id != library.id {
            clearEntityBrowseFilter()
            resetSearch()
            resetBookDetail()
            resetSeriesBrowse()
        }
        selectedLibrary = library
        homeShelvesGeneration &+= 1
        let homeOperationGeneration = homeShelvesGeneration
        homeShelves = .loading
        homeShelvesRefreshState = .idle
        await diagnostics.record(
            .started(.loadHome, category: .api)
        )

        await reloadBooks(preservingLoadedContent: false)
        guard self.account?.id == account.id,
            selectedLibrary?.id == library.id,
            homeOperationGeneration == homeShelvesGeneration
        else {
            return
        }
        isNavigationReady = true
        do {
            let shelves = try await service.homeShelves(
                for: account,
                libraryID: library.id
            )
            guard self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                homeOperationGeneration == homeShelvesGeneration
            else {
                return
            }
            let loadedState = ResourceState.loaded(orderedHomeShelves(shelves))
            if homeShelves != loadedState {
                homeShelves = loadedState
            }
            await diagnostics.record(
                .completed(
                    .loadHome,
                    category: .api,
                    count: shelves.count
                )
            )
        } catch let error {
            guard self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                homeOperationGeneration == homeShelvesGeneration
            else {
                return
            }
            let failure = AppFailure(
                operation: .loadHome, serviceError: error)
            homeShelves = .failed(failure)
            await diagnostics.record(
                .failed(
                    .loadHome,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func refreshSelectedLibrary() async {
        if let account {
            await refreshBookProgress(for: account)
        }
        guard !Task.isCancelled else { return }
        await refreshSelectedLibraryContent()
    }

    func refreshSelectedLibraryForPullToRefresh() async {
        let telemetrySpan = remoteTelemetryTracer.beginSpan(
            operation: .libraryRefresh,
            source: .remote
        )
        let startingGeneration = homeShelvesGeneration
        if let account {
            await refreshBookProgress(for: account)
        }
        await refreshSelectedLibraryContent()
        let expectedGeneration = startingGeneration &+ 1
        let outcome =
            homeShelvesGeneration == expectedGeneration
            ? currentLibraryRefreshOutcome(includeLibraries: false)
            : .cancelled
        telemetrySpan.end(outcome)
    }

    private func refreshSelectedLibraryContent() async {
        guard !Task.isCancelled else { return }
        if let account { await revalidateCoverArtwork(for: account) }
        guard !Task.isCancelled else { return }
        homeShelvesGeneration &+= 1
        let operationGeneration = homeShelvesGeneration
        guard let account, let library = selectedLibrary else {
            return
        }
        await diagnostics.record(
            .started(.loadHome, category: .api)
        )

        await reloadBooks(preservingLoadedContent: true)
        guard !Task.isCancelled,
            self.account?.id == account.id,
            selectedLibrary?.id == library.id,
            operationGeneration == homeShelvesGeneration
        else {
            return
        }
        if !isNavigationReady {
            isNavigationReady = true
        }
        do {
            let shelves = try await service.refreshedHomeShelves(
                for: account,
                libraryID: library.id
            )
            guard !Task.isCancelled,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                operationGeneration == homeShelvesGeneration
            else {
                return
            }
            let loadedState = ResourceState.loaded(orderedHomeShelves(shelves))
            if homeShelves != loadedState {
                homeShelves = loadedState
            }
            if homeShelvesRefreshState != .idle {
                homeShelvesRefreshState = .idle
            }
            await diagnostics.record(
                .completed(
                    .loadHome,
                    category: .api,
                    count: shelves.count
                )
            )
        } catch let error {
            guard !Task.isCancelled,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                operationGeneration == homeShelvesGeneration
            else {
                return
            }
            let failure = AppFailure(
                operation: .loadHome, serviceError: error)
            if case .loaded = homeShelves {
                let failedState = ResourceRefreshState.failed(failure)
                if homeShelvesRefreshState != failedState {
                    homeShelvesRefreshState = failedState
                }
            } else {
                homeShelves = .failed(failure)
                homeShelvesRefreshState = .idle
            }
            await diagnostics.record(
                .failed(
                    .loadHome,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    private func currentLibraryRefreshOutcome(
        includeLibraries: Bool
    ) -> RemoteTelemetryOutcome {
        if includeLibraries {
            if case .failed(let failure) = librariesRefreshState {
                return failure.remoteTelemetryOutcome
            }
            if case .failed(let failure) = libraries {
                return failure.remoteTelemetryOutcome
            }
        }
        if showsLibraryCategories {
            if case .failed(let failure) = libraryCategoriesRefreshState {
                return failure.remoteTelemetryOutcome
            }
            if case .failed(let failure) = libraryCategories {
                return failure.remoteTelemetryOutcome
            }
        }
        if case .failed(let failure) = booksRefreshState {
            return failure.remoteTelemetryOutcome
        }
        if case .failed(let failure) = books {
            return failure.remoteTelemetryOutcome
        }
        if case .failed(let failure) = homeShelvesRefreshState {
            return failure.remoteTelemetryOutcome
        }
        if case .failed(let failure) = homeShelves {
            return failure.remoteTelemetryOutcome
        }
        guard account != nil else {
            return .failed(.authentication)
        }
        guard includeLibraries || selectedLibrary != nil else {
            return .failed(.unknown)
        }
        return Task.isCancelled ? .cancelled : .succeeded
    }

    func setLibrarySort(_ sort: LibraryItemSort) async {
        guard librarySort != sort else {
            return
        }
        librarySort = sort
        await reloadBooks()
    }

    func setLibrarySortDescending(_ descending: Bool) async {
        guard librarySortDescending != descending else {
            return
        }
        librarySortDescending = descending
        await reloadBooks()
    }

    func setLibraryBrowseMode(_ mode: LibraryBrowseMode) async {
        libraryCategoriesGeneration &+= 1
        libraryBrowseMode = mode
        selectedLibraryCategory = nil
        libraryBrowseFilter =
            mode == .title
            ? libraryProgressFilter.map(LibraryBrowseFilter.progress) ?? .all
            : .all
        await reloadBooks()
    }

    func selectLibraryCategory(_ category: LibraryCategory) async {
        guard case .loaded(let categories) = libraryCategories,
            categories.contains(category),
            let kind = libraryBrowseMode.categoryKind
        else { return }
        let filter: LibraryBrowseFilter
        switch kind {
        case .authors:
            guard let id = AuthorID(rawValue: category.id.rawValue) else {
                return
            }
            filter = .author(id: id, name: category.name)
        case .series:
            guard let id = SeriesID(rawValue: category.id.rawValue) else {
                return
            }
            filter = .series(id: id, name: category.name)
        case .narrators: filter = .narrator(name: category.name)
        case .collections: filter = .collection(category)
        }
        selectedLibraryCategory = category
        libraryBrowseFilter = filter
        await reloadBooks()
    }

    func returnToLibraryCategories() async {
        selectedLibraryCategory = nil
        libraryBrowseFilter = .all
        await reloadBooks()
    }

    func reloadLibraryCategories(preservingLoadedContent: Bool = false) async {
        libraryCategoriesGeneration &+= 1
        let generation = libraryCategoriesGeneration
        guard let account, let library = selectedLibrary,
            let kind = libraryBrowseMode.categoryKind
        else { return }
        let retainsLoadedContent: Bool
        if preservingLoadedContent, case .loaded = libraryCategories {
            retainsLoadedContent = true
        } else {
            retainsLoadedContent = false
            libraryCategories = .loading
            libraryCategoriesRefreshState = .idle
        }
        await diagnostics.record(
            .started(.loadLibraryCategories, category: .api))
        do {
            let categories = try await service.libraryCategories(
                for: account, libraryID: library.id, kind: kind)
            guard generation == libraryCategoriesGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                libraryBrowseMode.categoryKind == kind, !Task.isCancelled
            else { return }
            libraryCategories = .loaded(
                categories.sorted {
                    let comparison = $0.name.localizedStandardCompare($1.name)
                    return comparison == .orderedSame
                        ? $0.id.rawValue < $1.id.rawValue
                        : comparison == .orderedAscending
                })
            libraryCategoriesRefreshState = .idle
            await diagnostics.record(
                .completed(
                    .loadLibraryCategories, category: .api,
                    count: categories.count))
        } catch let error {
            guard generation == libraryCategoriesGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                libraryBrowseMode.categoryKind == kind, !Task.isCancelled
            else { return }
            let failure = AppFailure(
                operation: .loadLibraryCategories, serviceError: error)
            if retainsLoadedContent {
                libraryCategoriesRefreshState = .failed(failure)
            } else {
                libraryCategories = .failed(failure)
                libraryCategoriesRefreshState = .idle
            }
            await diagnostics.record(
                .failed(
                    .loadLibraryCategories, category: .api,
                    failureCode: failure.diagnosticFailureCode))
        }
    }

    func setLibraryProgressFilter(
        _ filter: LibraryProgressFilter?
    ) async {
        libraryProgressFilter = filter
        if libraryBrowseMode != .title || libraryBrowseFilter.isEntityScoped {
            await reloadBooks()
        } else {
            await setLibraryBrowseFilter(
                filter.map(LibraryBrowseFilter.progress) ?? .all)
        }
    }

    func setLibraryBrowseFilter(_ filter: LibraryBrowseFilter) async {
        let wasOverview = showsLibraryCategories
        switch filter {
        case .progress(let progress): libraryProgressFilter = progress
        case .all: libraryProgressFilter = nil
        default: break
        }
        libraryBrowseMode = .title
        selectedLibraryCategory = nil
        libraryCategoriesGeneration &+= 1
        guard libraryBrowseFilter != filter || wasOverview else {
            return
        }
        libraryBrowseFilter = filter
        await reloadBooks()
    }

    func reloadBooks(
        preservingLoadedContent: Bool = false
    ) async {
        libraryPageGeneration &+= 1
        let operationGeneration = libraryPageGeneration
        if showsLibraryCategories {
            books = .idle
            booksRefreshState = .idle
            libraryPaginationState = .idle
            await reloadLibraryCategories(
                preservingLoadedContent: preservingLoadedContent)
            return
        }
        guard let account, let library = selectedLibrary else {
            books = .failed(
                AppFailure(.loadLibraryPage, .authenticationRequired)
            )
            return
        }
        let retainsLoadedContent: Bool
        let retainedPage: LibraryItemsPage?
        if preservingLoadedContent, case .loaded(let page) = books {
            retainsLoadedContent = true
            retainedPage = page
        } else {
            retainsLoadedContent = false
            retainedPage = nil
        }
        if !retainsLoadedContent {
            books = .loading
            booksRefreshState = .idle
        }
        if libraryPaginationState != .idle {
            libraryPaginationState = .idle
        }
        let filter = libraryBrowseFilter
        let progressFilter = libraryProgressFilter
        await diagnostics.record(
            .started(.loadLibraryPage, category: .api)
        )

        do throws(AppServiceError) {
            var page: LibraryItemsPage
            var refreshedCollection: LibraryCategory?
            if case .collection(let category) = filter {
                let current: LibraryCategory
                if preservingLoadedContent {
                    let categories = try await service.libraryCategories(
                        for: account, libraryID: library.id, kind: .collections)
                    guard
                        let refreshed = categories.first(where: {
                            $0.id == category.id
                        })
                    else {
                        throw AppServiceError.libraryRepository(
                            .remote(.unexpectedStatus(404)))
                    }
                    current = refreshed
                    refreshedCollection = refreshed
                } else {
                    current = category
                }
                page = current.page(
                    sort: librarySort, descending: librarySortDescending)
            } else if filter.isEntityScoped, progressFilter != nil {
                page = try await completeEntityPage(
                    for: account, library: library, filter: filter,
                    refreshing: preservingLoadedContent)
            } else if let retainedPage {
                page = try await refreshedLibraryItemsPage(
                    for: account,
                    library: library,
                    filter: filter,
                    retaining: retainedPage
                )
            } else {
                let request = try makeLibraryItemsPageRequest(
                    page: 0,
                    sort: librarySort,
                    descending: librarySortDescending,
                    filter: filter.itemFilter
                )
                if preservingLoadedContent {
                    page = try await service.refreshedPage(
                        for: account,
                        libraryID: library.id,
                        request: request
                    )
                } else {
                    page = try await service.page(
                        for: account,
                        libraryID: library.id,
                        request: request
                    )
                }
            }
            if filter.isEntityScoped, let progressFilter {
                let progress = try await service.allBookProgress(for: account)
                var snapshots: [LibraryItemID: LibraryBookProgress] = [:]
                for value in progress {
                    guard
                        snapshots.updateValue(
                            value, forKey: value.libraryItemID) == nil
                    else {
                        throw AppServiceError.libraryRepository(
                            .remote(.invalidLibraryItem))
                    }
                }
                let items = page.items.filter {
                    progressMatches(progressFilter, progress: snapshots[$0.id])
                }
                page = LibraryItemsPage(
                    items: items, total: items.count, page: 0,
                    limit: max(1, items.count))
            }
            guard !Task.isCancelled,
                operationGeneration == libraryPageGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                libraryBrowseFilter == filter,
                libraryProgressFilter == progressFilter
            else {
                return
            }
            if let refreshedCollection {
                selectedLibraryCategory = refreshedCollection
                libraryBrowseFilter = .collection(refreshedCollection)
                if case .loaded(let categories) = libraryCategories {
                    libraryCategories = .loaded(
                        categories.map {
                            $0.id == refreshedCollection.id
                                ? refreshedCollection : $0
                        })
                }
            }
            let loadedState = ResourceState.loaded(page)
            if books != loadedState {
                books = loadedState
            }
            if booksRefreshState != .idle {
                booksRefreshState = .idle
            }
            await diagnostics.record(
                .completed(
                    .loadLibraryPage,
                    category: .api,
                    count: page.items.count
                )
            )
        } catch let error {
            guard !Task.isCancelled,
                operationGeneration == libraryPageGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id
            else {
                return
            }
            let failure = AppFailure(
                operation: .loadLibraryPage, serviceError: error)
            if preservingLoadedContent, case .loaded = books {
                let failedState = ResourceRefreshState.failed(failure)
                if booksRefreshState != failedState {
                    booksRefreshState = failedState
                }
            } else {
                books = .failed(failure)
                booksRefreshState = .idle
            }
            await diagnostics.record(
                .failed(
                    .loadLibraryPage,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func recordCarPlayCatalogValidationFailure(changed: Bool = false) async {
        await diagnostics.record(
            .failed(
                .loadCarPlayLibraryPage, category: .api,
                failureCode: changed
                    ? .libraryCatalogChanged : .carPlayLibraryPageInvalid,
                stage: .pageValidation)
        )
    }

    func recordCarPlayBrowserFailure(_ failure: CarPlayLibraryBrowser.Failure)
        async
    {
        let code: DiagnosticFailureCode
        switch failure {
        case .itemLimit: code = .carPlayItemLimitInsufficient
        case .sectionLimit: code = .carPlaySectionLimitInsufficient
        case .depthLimit: code = .carPlayNavigationDepthExceeded
        }
        await diagnostics.record(
            .failed(
                .loadCarPlayLibraryPage, category: .api,
                failureCode: code, stage: .listConstruction))
    }

    func carPlayLibraryPage(_ number: Int) async throws(AppServiceError)
        -> LibraryRepositoryResult<LibraryItemsPage>
    {
        await diagnostics.record(
            .started(.loadCarPlayLibraryPage, category: .api))
        var stage = DiagnosticStage.contextValidation
        do throws(AppServiceError) {
            guard let account, let library = selectedLibrary else {
                throw .libraryRepository(.remote(.invalidLibrary))
            }
            stage = .requestConstruction
            let request = try makeLibraryItemsPageRequest(
                page: number, limit: 100, sort: .title, collapseSeries: false)
            stage = .pageRequest
            let result = try await service.carPlayPage(
                for: account, libraryID: library.id, request: request)
            stage = .pageValidation
            guard !result.value.items.isEmpty || result.value.total == 0 else {
                throw .libraryRepository(.remote(.invalidPage))
            }
            await diagnostics.record(
                .completed(.loadCarPlayLibraryPage, category: .api))
            return result
        } catch let error {
            let code: DiagnosticFailureCode
            switch stage {
            case .contextValidation: code = .carPlayLibraryContextMissing
            case .pageValidation: code = .carPlayLibraryPageInvalid
            case .requestConstruction, .pageRequest, .listConstruction,
                .downloadEntryReconciliation, .fixtureResourceLookup,
                .pathClassification,
                .endpointProbe,
                .subscriptionStart, .subscriptionStop, .subscriptionReconnect,
                .audioSessionConfiguration, .audioSessionActivation,
                .audioSessionDeactivation:
                code =
                    AppFailure(operation: .loadLibraryPage, serviceError: error)
                    .diagnosticFailureCode
            }
            await diagnostics.record(
                .failed(
                    .loadCarPlayLibraryPage, category: .api, failureCode: code,
                    stage: stage))
            throw error
        }
    }

    func loadNextBooksPage() async {
        guard libraryPaginationState != .loading,
            let account,
            let library = selectedLibrary,
            case .loaded(let currentPage) = books,
            currentPage.hasNextPage
        else {
            return
        }
        libraryPaginationState = .loading
        let operationGeneration = libraryPageGeneration
        let nextPageNumber = currentPage.page + 1
        let filter = libraryBrowseFilter

        do {
            let request = try makeLibraryItemsPageRequest(
                page: nextPageNumber,
                sort: librarySort,
                descending: librarySortDescending,
                filter: filter.itemFilter
            )
            let nextPage = try await service.page(
                for: account,
                libraryID: library.id,
                request: request
            )
            guard operationGeneration == libraryPageGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                libraryBrowseFilter == filter,
                case .loaded(let latestPage) = books,
                latestPage.page == currentPage.page
            else {
                return
            }
            let mergedPage = await libraryPageMerger.merge(
                current: latestPage,
                next: nextPage
            )
            guard operationGeneration == libraryPageGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id,
                libraryBrowseFilter == filter,
                case .loaded(let currentPage) = books,
                currentPage.page == latestPage.page
            else {
                return
            }
            books = .loaded(mergedPage)
            libraryPaginationState = .idle
            #if DEBUG || BLEAT_UI_TESTING
                captureMemorySnapshotIfNeeded()
            #endif
        } catch let error {
            guard operationGeneration == libraryPageGeneration,
                self.account?.id == account.id,
                selectedLibrary?.id == library.id
            else {
                return
            }
            libraryPaginationState = .failed(
                AppFailure(operation: .loadLibraryPage, serviceError: error)
            )
        }
    }

    func loadSeries(_ destination: SeriesDestination) async {
        seriesPageGeneration &+= 1
        let generation = seriesPageGeneration
        selectedSeries = destination
        seriesBooks = .loading
        seriesPaginationState = .idle
        guard let account else {
            seriesBooks = .failed(
                AppFailure(.loadLibraryPage, .authenticationRequired)
            )
            return
        }
        do {
            let request = try makeLibraryItemsPageRequest(
                page: 0,
                sort: .sequence,
                filter: LibraryItemFilter(seriesID: destination.id),
                collapseSeries: false
            )
            let page = try await service.page(
                for: account,
                libraryID: destination.libraryID,
                request: request
            )
            guard generation == seriesPageGeneration,
                self.account?.id == account.id,
                selectedSeries == destination
            else {
                return
            }
            seriesBooks = .loaded(page)
        } catch let error {
            guard generation == seriesPageGeneration,
                selectedSeries == destination
            else {
                return
            }
            seriesBooks = .failed(
                AppFailure(operation: .loadLibraryPage, serviceError: error)
            )
        }
    }

    func resolveAuthor(
        _ id: AuthorID,
        in libraryID: LibraryID
    ) async -> LibrarySearchAuthorMatch? {
        guard let account else { return nil }
        do {
            let request = try makeLibraryItemsPageRequest(
                page: 0,
                limit: 1,
                filter: LibraryItemFilter(authorID: id),
                collapseSeries: false
            )
            let page = try await service.page(
                for: account,
                libraryID: libraryID,
                request: request
            )
            guard self.account?.id == account.id,
                let item = page.items.first
            else {
                return nil
            }
            let detail = try await service.bookDetail(
                for: account,
                libraryID: libraryID,
                itemID: item.id
            )
            guard self.account?.id == account.id,
                detail.libraryID == libraryID,
                detail.id == item.id
            else {
                return nil
            }
            return detail.authors
                .first(where: { $0.id == id })
                .map { LibrarySearchAuthorMatch(id: $0.id, name: $0.name) }
        } catch {
            return nil
        }
    }

    func resolveSeries(
        _ id: SeriesID,
        in libraryID: LibraryID
    ) async -> LibrarySearchSeriesMatch? {
        guard let account else { return nil }
        do {
            let request = try LibraryItemsPageRequest(
                page: 0,
                limit: 1,
                sort: .sequence,
                filter: LibraryItemFilter(seriesID: id),
                collapseSeries: false
            )
            let page = try await service.page(
                for: account,
                libraryID: libraryID,
                request: request
            )
            guard self.account?.id == account.id else { return nil }
            return page.items.lazy
                .flatMap(\.series)
                .first(where: { $0.id == id })
                .map { LibrarySearchSeriesMatch(id: $0.id, name: $0.name) }
        } catch {
            return nil
        }
    }

    func resolveBook(
        _ id: LibraryItemID,
        in libraryID: LibraryID
    ) async -> LibraryBookSummary? {
        guard let account else { return nil }
        do {
            let detail = try await service.bookDetail(
                for: account,
                libraryID: libraryID,
                itemID: id
            )
            guard self.account?.id == account.id,
                detail.id == id,
                detail.libraryID == libraryID
            else {
                return nil
            }
            return detail.summary
        } catch {
            return nil
        }
    }

    func refreshSeries(_ destination: SeriesDestination) async {
        if let account {
            await refreshBookProgress(for: account)
        }
        await loadSeries(destination)
    }

    func loadNextSeriesPage() async {
        guard let destination = selectedSeries,
            let account,
            case .loaded(let currentPage) = seriesBooks,
            currentPage.hasNextPage
        else {
            return
        }
        seriesPaginationState = .loading
        let generation = seriesPageGeneration
        let request: LibraryItemsPageRequest
        do {
            request = try makeLibraryItemsPageRequest(
                page: currentPage.page + 1,
                sort: .sequence,
                filter: LibraryItemFilter(seriesID: destination.id),
                collapseSeries: false
            )
        } catch let error {
            seriesPaginationState = .failed(
                AppFailure(operation: .loadLibraryPage, serviceError: error)
            )
            return
        }

        switch await coordinatedLibraryPage(
            account: account,
            libraryID: destination.libraryID,
            request: request
        ) {
        case .loaded(let nextPage):
            guard generation == seriesPageGeneration,
                selectedSeries == destination,
                case .loaded(let latest) = seriesBooks,
                latest.page == currentPage.page
            else {
                return
            }
            let existingIDs = Set(latest.items.map(\.id))
            let additions = nextPage.items.filter {
                !existingIDs.contains($0.id)
            }
            seriesBooks = .loaded(
                LibraryItemsPage(
                    items: latest.items + additions,
                    total: nextPage.total,
                    page: nextPage.page,
                    limit: nextPage.limit
                )
            )
            seriesPaginationState = .idle
        case .failed(let failure):
            guard generation == seriesPageGeneration,
                selectedSeries == destination
            else {
                return
            }
            seriesPaginationState = .failed(failure)
        }
    }

    func loadAllSeriesBooks(
        _ destination: SeriesDestination,
        account expectedAccount: ServerAccount,
        startingAt startingPage: LibraryItemsPage
    ) async -> SeriesDownloadPreparationResult {
        guard accounts.contains(where: { $0.id == expectedAccount.id }) else {
            return .cancelled
        }

        var accumulated = startingPage
        while accumulated.hasNextPage {
            guard !Task.isCancelled,
                !isResettingLocalData,
                !seriesDownloadBlockedAccounts.contains(expectedAccount.id),
                accounts.contains(where: { $0.id == expectedAccount.id })
            else {
                return .cancelled
            }

            let request: LibraryItemsPageRequest
            do {
                request = try makeLibraryItemsPageRequest(
                    page: accumulated.page + 1,
                    sort: .sequence,
                    filter: LibraryItemFilter(seriesID: destination.id),
                    collapseSeries: false
                )
            } catch let error {
                return .failed(
                    AppFailure(
                        operation: .loadLibraryPage,
                        serviceError: error
                    )
                )
            }

            let nextPage: LibraryItemsPage
            switch await coordinatedLibraryPage(
                account: expectedAccount,
                libraryID: destination.libraryID,
                request: request
            ) {
            case .loaded(let page):
                nextPage = page
            case .failed(let failure):
                return .failed(failure)
            }
            guard nextPage.page > accumulated.page else {
                return .failed(
                    AppFailure(.loadLibraryPage, .invalidServerResponse)
                )
            }

            let existingIDs = Set(accumulated.items.map(\.id))
            let additions = nextPage.items.filter {
                !existingIDs.contains($0.id)
            }
            accumulated = LibraryItemsPage(
                items: accumulated.items + additions,
                total: nextPage.total,
                page: nextPage.page,
                limit: nextPage.limit
            )
            publishPreparedSeriesPage(
                accumulated,
                destination: destination,
                accountID: expectedAccount.id
            )
        }
        guard !Task.isCancelled,
            !isResettingLocalData,
            !seriesDownloadBlockedAccounts.contains(expectedAccount.id),
            accounts.contains(where: { $0.id == expectedAccount.id })
        else {
            return .cancelled
        }
        return .loaded(accumulated.items)
    }

    @discardableResult
    func beginSeriesDownloadPreparation(
        _ destination: SeriesDestination,
        account: ServerAccount
    ) -> Bool {
        let key = SeriesDownloadKey(
            accountID: account.id,
            libraryID: destination.libraryID,
            seriesID: destination.id
        )
        guard self.account?.id == account.id,
            selectedSeries == destination,
            case .loaded(let page) = seriesBooks,
            !isResettingLocalData,
            !seriesDownloadBlockedAccounts.contains(account.id),
            accountActionStatus != .removing,
            accounts.contains(where: { $0.id == account.id }),
            activeSeriesDownloads.insert(key).inserted
        else {
            return false
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.loadAllSeriesBooks(
                destination,
                account: account,
                startingAt: page
            )
            guard !Task.isCancelled else { return }
            self.finishSeriesDownloadPreparation(
                key: key,
                account: account,
                destination: destination,
                result: result
            )
            self.operationObserver?(
                .seriesPreparationCompleted(destination.id)
            )
        }
        seriesDownloadPreparationTasks[key] = task
        return true
    }

    func isSeriesDownloadActive(
        _ destination: SeriesDestination,
        accountID: AccountID
    ) -> Bool {
        activeSeriesDownloads.contains(
            SeriesDownloadKey(
                accountID: accountID,
                libraryID: destination.libraryID,
                seriesID: destination.id
            )
        )
    }

    func confirmPendingSeriesDownload() {
        guard let request = pendingSeriesDownload,
            !isResettingLocalData,
            !seriesDownloadBlockedAccounts.contains(request.account.id),
            accountActionStatus != .removing
        else { return }
        pendingSeriesDownload = nil
        presentNextSeriesDownload()
        let predecessor = seriesDownloadSubmissionTails[request.account.id]
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if let predecessor {
                self.operationObserver?(
                    .seriesSubmissionWaiting(
                        request.account.id, request.destination.id
                    )
                )
                await predecessor.task.value
            }
            if !Task.isCancelled {
                await self.submitSeriesDownload(request)
            }
            self.finishSeriesDownloadSubmission(request)
        }
        seriesDownloadSubmissionTasks[request.id] = task
        seriesDownloadSubmissionAccounts[request.id] = request.account.id
        seriesDownloadSubmissionTails[request.account.id] =
            SeriesDownloadSubmissionTail(id: request.id, task: task)
    }

    func cancelPendingSeriesDownload() {
        guard let request = pendingSeriesDownload else { return }
        pendingSeriesDownload = nil
        activeSeriesDownloads.remove(request.key)
        presentNextSeriesDownload()
    }

    func dismissSeriesDownloadFailure() {
        presentedSeriesDownloadFailure = nil
        presentNextSeriesDownloadFailure()
    }

    private func coordinatedLibraryPage(
        account: ServerAccount,
        libraryID: LibraryID,
        request: LibraryItemsPageRequest
    ) async -> CoordinatedLibraryPageResult {
        operationObserver?(
            .coordinatedPageRequested(
                account.id, libraryID, request.page
            )
        )
        let key = CoordinatedLibraryPageKey(
            accountID: account.id,
            libraryID: libraryID,
            request: request
        )
        let coordinated: CoordinatedLibraryPageTask
        if let existing = coordinatedLibraryPageTasks[key] {
            coordinated = existing
        } else {
            let id = UUID()
            let task: Task<CoordinatedLibraryPageResult, Never> = Task {
                await self.fetchCoordinatedLibraryPage(
                    account: account,
                    libraryID: libraryID,
                    request: request
                )
            }
            coordinated = CoordinatedLibraryPageTask(id: id, task: task)
            coordinatedLibraryPageTasks[key] = coordinated
        }

        let result = await coordinated.task.value
        if coordinatedLibraryPageTasks[key]?.id == coordinated.id {
            coordinatedLibraryPageTasks[key] = nil
        }
        return result
    }

    private func fetchCoordinatedLibraryPage(
        account: ServerAccount,
        libraryID: LibraryID,
        request: LibraryItemsPageRequest
    ) async -> CoordinatedLibraryPageResult {
        do {
            return .loaded(
                try await service.page(
                    for: account,
                    libraryID: libraryID,
                    request: request
                )
            )
        } catch let error {
            return .failed(
                AppFailure(
                    operation: .loadLibraryPage,
                    serviceError: error
                )
            )
        }
    }

    private func publishPreparedSeriesPage(
        _ page: LibraryItemsPage,
        destination: SeriesDestination,
        accountID: AccountID
    ) {
        guard account?.id == accountID,
            selectedSeries == destination,
            case .loaded(let visiblePage) = seriesBooks,
            page.page > visiblePage.page
        else {
            return
        }
        seriesBooks = .loaded(page)
        seriesPaginationState = .idle
    }

    private func finishSeriesDownloadPreparation(
        key: SeriesDownloadKey,
        account: ServerAccount,
        destination: SeriesDestination,
        result: SeriesDownloadPreparationResult
    ) {
        seriesDownloadPreparationTasks[key] = nil
        guard !isResettingLocalData,
            !seriesDownloadBlockedAccounts.contains(account.id),
            accounts.contains(where: { $0.id == account.id })
        else {
            activeSeriesDownloads.remove(key)
            return
        }
        switch result {
        case .loaded(let books):
            readySeriesDownloads.append(
                SeriesDownloadRequest(
                    id: UUID(),
                    key: key,
                    account: account,
                    destination: destination,
                    books: books
                )
            )
            presentNextSeriesDownload()
        case .failed(let failure):
            activeSeriesDownloads.remove(key)
            enqueueSeriesDownloadFailure(failure, key: key)
        case .cancelled:
            activeSeriesDownloads.remove(key)
        }
    }

    private func presentNextSeriesDownload() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                self.pendingSeriesDownload == nil,
                !self.readySeriesDownloads.isEmpty
            else { return }
            self.pendingSeriesDownload = self.readySeriesDownloads.removeFirst()
        }
    }

    private func enqueueSeriesDownloadFailure(
        _ failure: AppFailure,
        key: SeriesDownloadKey
    ) {
        let entry = SeriesDownloadFailureEntry(key: key, failure: failure)
        guard presentedSeriesDownloadFailure != nil else {
            presentedSeriesDownloadFailure = entry
            return
        }
        queuedSeriesDownloadFailures.append(entry)
    }

    private func presentNextSeriesDownloadFailure() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                self.presentedSeriesDownloadFailure == nil,
                !self.queuedSeriesDownloadFailures.isEmpty
            else { return }
            self.presentedSeriesDownloadFailure =
                self.queuedSeriesDownloadFailures.removeFirst()
        }
    }

    private func finishSeriesDownloadSubmission(
        _ request: SeriesDownloadRequest
    ) {
        seriesDownloadSubmissionTasks[request.id] = nil
        seriesDownloadSubmissionAccounts[request.id] = nil
        if seriesDownloadSubmissionTails[request.account.id]?.id == request.id {
            seriesDownloadSubmissionTails[request.account.id] = nil
        }
        activeSeriesDownloads.remove(request.key)
    }

    private func cancelSeriesDownloads(
        for accountID: AccountID? = nil
    ) async {
        let matches: (SeriesDownloadKey) -> Bool = { key in
            accountID == nil || key.accountID == accountID
        }
        let preparationTasks = seriesDownloadPreparationTasks.filter {
            matches($0.key)
        }
        let submissionIDs = seriesDownloadSubmissionTasks.keys.filter { id in
            accountID == nil
                || seriesDownloadSubmissionAccounts[id] == accountID
        }
        let submissionTasks = submissionIDs.compactMap {
            seriesDownloadSubmissionTasks[$0]
        }
        let pageTasks = coordinatedLibraryPageTasks.filter {
            accountID == nil || $0.key.accountID == accountID
        }

        activeSeriesDownloads = activeSeriesDownloads.filter { !matches($0) }
        readySeriesDownloads.removeAll { matches($0.key) }
        if let pendingSeriesDownload, matches(pendingSeriesDownload.key) {
            self.pendingSeriesDownload = nil
        }
        queuedSeriesDownloadFailures.removeAll { matches($0.key) }
        if let presentedSeriesDownloadFailure,
            matches(presentedSeriesDownloadFailure.key)
        {
            self.presentedSeriesDownloadFailure = nil
        }
        presentNextSeriesDownload()
        presentNextSeriesDownloadFailure()

        for task in preparationTasks.values {
            task.cancel()
        }
        for task in submissionTasks {
            task.cancel()
        }
        for coordinated in pageTasks.values {
            coordinated.task.cancel()
        }
        for task in preparationTasks.values {
            await task.value
        }
        for task in submissionTasks {
            await task.value
        }
        for coordinated in pageTasks.values {
            _ = await coordinated.task.value
        }

        for key in preparationTasks.keys {
            seriesDownloadPreparationTasks[key] = nil
        }
        for id in submissionIDs {
            seriesDownloadSubmissionTasks[id] = nil
            seriesDownloadSubmissionAccounts[id] = nil
        }
        if let accountID {
            seriesDownloadSubmissionTails[accountID] = nil
        } else {
            seriesDownloadSubmissionTails.removeAll()
        }
        for key in pageTasks.keys {
            coordinatedLibraryPageTasks[key] = nil
        }
    }

    private func submitSeriesDownload(
        _ request: SeriesDownloadRequest
    ) async {
        for book in request.books {
            guard !Task.isCancelled,
                accounts.contains(where: { $0.id == request.account.id })
            else { return }

            let summaryAvailability = BookActionAvailability(
                user: request.account.user,
                summary: book
            )
            guard summaryAvailability.visibleActions.contains(.download)
            else { continue }

            if let record = downloads.record(
                accountID: request.account.id,
                itemID: book.id
            ), record.manifest.purpose != .automaticCache {
                continue
            }

            let detail: LibraryBookDetail
            do {
                detail = try await service.bookDetail(
                    for: request.account,
                    libraryID: book.libraryID,
                    itemID: book.id
                )
            } catch {
                continue
            }
            guard !Task.isCancelled,
                accounts.contains(where: {
                    $0.id == request.account.id
                })
            else { return }
            let detailAvailability = BookActionAvailability(
                user: request.account.user,
                detail: detail
            )
            guard detailAvailability.visibleActions.contains(.download)
            else { continue }
            if let record = downloads.record(
                accountID: request.account.id,
                itemID: detail.id
            ) {
                if record.manifest.purpose == .automaticCache {
                    await downloads.downloadFullBook(
                        record,
                        account: request.account
                    )
                }
            } else {
                await downloads.download(
                    detail: detail,
                    account: request.account
                )
            }
        }
    }

    func carPlaySearch(
        account: ServerAccount, libraryID: LibraryID,
        request: LibrarySearchRequest
    ) async throws(LibraryRepositoryError)
        -> LibraryRepositoryResult<LibrarySearchResults>
    {
        await diagnostics.record(.started(.search, category: .api))
        do {
            let result = try await service.carPlaySearch(
                for: account, libraryID: libraryID, request: request)
            await diagnostics.record(
                .completed(
                    .search, category: .api,
                    count: result.value.books.count + result.value.authors.count
                ))
            return result
        } catch {
            let failure = AppFailure(
                operation: .search, serviceError: .libraryRepository(error))
            await diagnostics.record(
                .failed(
                    .search, category: .api,
                    failureCode: failure.diagnosticFailureCode,
                    stage: .pageRequest))
            throw error
        }
    }

    func carPlayAuthorPage(
        account: ServerAccount, libraryID: LibraryID, authorID: AuthorID
    ) async throws(AppServiceError) -> LibraryRepositoryResult<LibraryItemsPage>
    {
        let request = try makeLibraryItemsPageRequest(
            page: 0, limit: 100, sort: .title,
            filter: LibraryItemFilter(authorID: authorID), collapseSeries: false
        )
        return try await service.carPlayPage(
            for: account, libraryID: libraryID, request: request)
    }

    func search(query: String) async {
        await search(query: query, preservingLoadedContent: false)
    }

    private func search(
        query: String,
        preservingLoadedContent: Bool
    ) async {
        searchGeneration &+= 1
        let operationGeneration = searchGeneration
        searchQuery = query

        let normalizedQuery = query.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalizedQuery.isEmpty else {
            searchResults = .idle
            return
        }
        guard let account, let selectedLibrary else {
            searchResults = .failed(
                AppFailure(.search, .authenticationRequired)
            )
            return
        }
        if !preservingLoadedContent {
            searchResults = .loading
        }
        await diagnostics.record(
            .started(.search, category: .api)
        )

        do {
            let results = try await service.search(
                for: account,
                libraryID: selectedLibrary.id,
                query: normalizedQuery
            )
            guard !Task.isCancelled,
                searchGeneration == operationGeneration
            else {
                return
            }
            searchResults = .loaded(results)
            await diagnostics.record(
                .completed(
                    .search,
                    category: .api,
                    count: results.books.count + results.authors.count
                        + results.series.count
                )
            )
        } catch let error {
            guard searchGeneration == operationGeneration,
                !Task.isCancelled
            else {
                return
            }
            let failure = AppFailure(operation: .search, serviceError: error)
            if preservingLoadedContent {
                await diagnostics.record(
                    .failed(
                        .search,
                        category: .api,
                        failureCode: failure.diagnosticFailureCode
                    )
                )
                return
            }
            searchResults = .failed(failure)
            await diagnostics.record(
                .failed(
                    .search,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func openBookOnServer(
        _ itemID: LibraryItemID,
        expectedAccount: ServerAccount,
        open: (URL) -> Void
    ) throws(BookServerLinkFailure) {
        guard account == expectedAccount,
            selectedBookID == itemID,
            case .loaded(let detail) = bookDetail,
            detail.id == itemID
        else {
            throw .selectionChanged
        }
        do {
            let url = try AudiobookshelfRouteBuilder(
                server: expectedAccount.server
            ).webBookURL(for: itemID)
            open(url)
        } catch {
            throw .routeConstruction(error)
        }
    }

    func loadBookDetail(_ book: LibraryBookSummary) async {
        bookProgressUpdateState = .idle
        bookDetailRefreshState = .idle
        bookDetailGeneration &+= 1
        bookDetailRefreshGeneration &+= 1
        let operationGeneration = bookDetailGeneration
        selectedBookID = book.id
        bookBookmarks = .idle

        guard let account else {
            bookDetail = .failed(
                AppFailure(.loadBook, .authenticationRequired)
            )
            return
        }
        bookDetail = .loading
        await diagnostics.record(
            .started(.loadBook, category: .api)
        )

        let loadResult = await timedBookDetail(book, account: account)
        guard bookDetailGeneration == operationGeneration,
            self.account?.id == account.id,
            selectedBookID == book.id
        else { return }
        let result =
            Task.isCancelled
            ? .failure(AppFailure(.loadBook, .requestCancelled)) : loadResult
        switch result {
        case .success(let detail):
            bookDetail = .loaded(detail)
            await diagnostics.record(
                .completed(.loadBook, category: .api)
            )
            await loadBookBookmarks()
        case .failure(let failure):
            bookDetail = .failed(failure)
            await diagnostics.record(
                .failed(
                    .loadBook,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    private func timedBookDetail(
        _ book: LibraryBookSummary,
        account: ServerAccount
    ) async -> BookDetailLoadResult {
        let (stream, continuation) =
            AsyncStream<BookDetailLoadResult>.makeStream(
                bufferingPolicy: .bufferingOldest(1)
            )
        let operation = Task {
            do throws(AppServiceError) {
                let detail = try await fetchBookDetail(book, account: account)
                continuation.yield(.success(detail))
            } catch {
                continuation.yield(
                    .failure(
                        AppFailure(operation: .loadBook, serviceError: error))
                )
            }
            continuation.finish()
        }
        let deadline = Task {
            do {
                try await Task.sleep(for: bookDetailOperationTimeout)
                guard !Task.isCancelled else { return }
                continuation.yield(.failure(AppFailure(.loadBook, .timeout)))
                continuation.finish()
            } catch {
                // The load finished or its owning view was cancelled.
            }
        }
        var iterator = stream.makeAsyncIterator()
        let result =
            await iterator.next()
            ?? .failure(AppFailure(.loadBook, .requestCancelled))
        continuation.finish()
        operation.cancel()
        deadline.cancel()
        return result
    }

    func refreshBookDetail(_ book: LibraryBookSummary) async {
        guard selectedBookID == book.id,
            case .loaded(let currentDetail) = bookDetail,
            currentDetail.libraryID == book.libraryID
        else { return }
        guard let account else {
            bookDetailRefreshState = .failed(
                AppFailure(.loadBook, .authenticationRequired)
            )
            return
        }
        bookDetailRefreshGeneration &+= 1
        let operationGeneration = bookDetailRefreshGeneration
        let selectionGeneration = bookDetailGeneration
        bookDetailRefreshState = .idle
        await diagnostics.record(.started(.loadBook, category: .api))
        do {
            let detail = try await service.refreshedBookDetail(
                for: account,
                libraryID: book.libraryID,
                itemID: book.id
            )
            guard !Task.isCancelled,
                bookDetailRefreshGeneration == operationGeneration,
                bookDetailGeneration == selectionGeneration,
                self.account?.id == account.id,
                selectedBookID == book.id,
                case .loaded(let currentDetail) = bookDetail,
                currentDetail.libraryID == book.libraryID
            else { return }
            // A successful refresh starts a replacement bookmark load. Retire
            // older bookmark results only once that replacement is certain.
            bookDetailGeneration &+= 1
            bookDetail = .loaded(detail)
            await refreshCoverArtwork(
                for: account, detail: detail, replacement: false)
            await diagnostics.record(.completed(.loadBook, category: .api))
            await loadBookBookmarks()
        } catch let error {
            guard !Task.isCancelled,
                bookDetailRefreshGeneration == operationGeneration,
                bookDetailGeneration == selectionGeneration,
                self.account?.id == account.id,
                selectedBookID == book.id,
                case .loaded(let currentDetail) = bookDetail,
                currentDetail.libraryID == book.libraryID
            else { return }
            let failure = AppFailure(operation: .loadBook, serviceError: error)
            bookDetailRefreshState = .failed(failure)
            await diagnostics.record(
                .failed(
                    .loadBook,
                    category: .api,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
    }

    func prepareBookAction(
        for book: LibraryBookSummary,
        account expectedAccount: ServerAccount? = nil
    ) async -> BookActionPreparationResult {
        guard let account else {
            return .failed(AppFailure(.loadBook, .authenticationRequired))
        }
        if let expectedAccount, expectedAccount.id != account.id {
            return .failed(AppFailure(.loadBook, .authenticationRequired))
        }
        do {
            let detail = try await fetchBookDetail(book, account: account)
            guard self.account?.id == account.id else {
                return .failed(AppFailure(.loadBook, .authenticationRequired))
            }
            return .loaded(detail)
        } catch let error {
            guard self.account?.id == account.id else {
                return .failed(AppFailure(.loadBook, .authenticationRequired))
            }
            return .failed(
                AppFailure(operation: .loadBook, serviceError: error)
            )
        }
    }

    private func fetchBookDetail(
        _ book: LibraryBookSummary,
        account: ServerAccount
    ) async throws(AppServiceError) -> LibraryBookDetail {
        try await service.bookDetail(
            for: account,
            libraryID: book.libraryID,
            itemID: book.id
        )
    }

    func loadBookBookmarks() async {
        let operationGeneration = bookDetailGeneration
        guard let account, let itemID = selectedBookID else {
            bookBookmarks = .failed(
                AppFailure(.loadBookmarks, .authenticationRequired)
            )
            return
        }
        bookBookmarks = .loading
        do {
            let bookmarks = try await service.bookmarks(
                for: account,
                itemID: itemID
            )
            guard bookDetailGeneration == operationGeneration,
                selectedBookID == itemID
            else {
                return
            }
            bookBookmarks = .loaded(bookmarks)
        } catch let error {
            guard bookDetailGeneration == operationGeneration,
                selectedBookID == itemID,
                !Task.isCancelled
            else {
                return
            }
            bookBookmarks = .failed(
                AppFailure(operation: .loadBookmarks, serviceError: error)
            )
        }
    }

    private func refreshCoverArtwork(
        for account: ServerAccount, detail: LibraryBookDetail, replacement: Bool
    ) async {
        if replacement,
            let url = BookCoverURL.make(
                server: account.server, itemID: detail.id,
                updatedAtMilliseconds: detail.updatedAtMilliseconds, width: 600,
                height: 600)
        {
            await invalidateBookCover(url, account.id)
        } else {
            await BookCoverImageLoader.shared.revalidate(for: account.id)
        }
        BookCoverRefresh.shared.refresh(
            accountID: account.id, itemID: replacement ? detail.id : nil)
        playback.refreshCover(for: account, detail: detail)
    }

    private func revalidateCoverArtwork(for account: ServerAccount) async {
        await BookCoverImageLoader.shared.revalidate(for: account.id)
        BookCoverRefresh.shared.refresh(accountID: account.id)
        if let detail = playback.preparedBookDetail {
            playback.refreshCover(for: account, detail: detail)
        }
    }

    func saveBookEdits(
        draft: BookMetadataDraft,
        baseline: LibraryBookDetail,
        coverJPEGData: Data?,
        overwrite: Bool = false
    ) async {
        guard let account else {
            bookEditSaveState = .failed(
                AppFailure(.saveMetadata, .authenticationRequired)
            )
            return
        }
        guard bookEditSaveState != .saving else {
            return
        }
        let operationID = UUID()
        let originalSelection = selectedBookID
        bookEditSaveOperation = (operationID, baseline.id)
        bookEditSaveState = .saving
        defer { retireBookEditSave(operationID) }
        do {
            let outcome = try await service.saveMetadata(
                for: account,
                baseline: baseline,
                draft: draft,
                overwrite: overwrite
            )
            guard
                ownsBookEditSave(
                    operationID, accountID: account.id,
                    selectedItemID: originalSelection)
            else { return }
            switch outcome {
            case .saved(let detail):
                bookDetailRefreshGeneration &+= 1
                bookDetailRefreshState = .idle
                selectedBookID = detail.id
                bookDetail = .loaded(detail)
                guard let coverJPEGData else {
                    bookEditSaveState = .saved
                    return
                }
                do {
                    let updated = try await service.replaceCover(
                        for: account,
                        detail: detail,
                        jpegData: coverJPEGData
                    )
                    guard
                        ownsBookEditSave(
                            operationID, accountID: account.id,
                            selectedItemID: detail.id)
                    else { return }
                    bookDetailRefreshGeneration &+= 1
                    bookDetailRefreshState = .idle
                    selectedBookID = updated.id
                    bookDetail = .loaded(updated)
                    await refreshCoverArtwork(
                        for: account, detail: updated, replacement: true)
                    guard
                        ownsBookEditSave(
                            operationID, accountID: account.id,
                            selectedItemID: updated.id)
                    else { return }
                    bookEditSaveState = .saved
                } catch let error {
                    guard
                        ownsBookEditSave(
                            operationID, accountID: account.id,
                            selectedItemID: detail.id)
                    else { return }
                    bookEditSaveState = .metadataSavedCoverFailed(
                        account.id,
                        detail,
                        coverJPEGData: coverJPEGData,
                        AppFailure(
                            operation: .replaceCover, serviceError: error)
                    )
                }
            case .stale(let latest):
                bookEditSaveState = .stale(latest)
            }
        } catch let error {
            guard
                ownsBookEditSave(
                    operationID, accountID: account.id,
                    selectedItemID: originalSelection)
            else { return }
            bookEditSaveState = .failed(
                AppFailure(operation: .saveMetadata, serviceError: error)
            )
        }
    }

    func retryBookCoverUpload() async {
        guard let account else {
            bookEditSaveState = .failed(
                AppFailure(.replaceCover, .authenticationRequired)
            )
            return
        }
        guard
            case .metadataSavedCoverFailed(
                let originatingAccountID,
                let detail,
                let coverJPEGData,
                _
            ) = bookEditSaveState,
            account.id == originatingAccountID,
            selectedBookID == detail.id
        else {
            return
        }
        let operationID = UUID()
        bookEditSaveOperation = (operationID, detail.id)
        bookEditSaveState = .saving
        defer { retireBookEditSave(operationID) }
        do {
            let updated = try await service.replaceCover(
                for: account,
                detail: detail,
                jpegData: coverJPEGData
            )
            guard
                ownsBookEditSave(
                    operationID, accountID: originatingAccountID,
                    selectedItemID: detail.id)
            else {
                return
            }
            bookDetailRefreshGeneration &+= 1
            bookDetailRefreshState = .idle
            selectedBookID = updated.id
            bookDetail = .loaded(updated)
            await refreshCoverArtwork(
                for: account, detail: updated, replacement: true)
            guard
                ownsBookEditSave(
                    operationID, accountID: originatingAccountID,
                    selectedItemID: updated.id)
            else { return }
            bookEditSaveOperation = nil
            bookEditSaveState = .coverSaved(updated)
        } catch let error {
            guard
                ownsBookEditSave(
                    operationID, accountID: originatingAccountID,
                    selectedItemID: detail.id)
            else {
                return
            }
            bookEditSaveOperation = nil
            bookEditSaveState = .metadataSavedCoverFailed(
                originatingAccountID,
                detail,
                coverJPEGData: coverJPEGData,
                AppFailure(operation: .replaceCover, serviceError: error)
            )
        }
    }

    private func ownsBookEditSave(
        _ operationID: UUID, accountID: AccountID,
        selectedItemID: LibraryItemID?
    ) -> Bool {
        bookEditSaveOperation?.id == operationID
            && account?.id == accountID
            && selectedBookID == selectedItemID
            && bookEditSaveState == .saving
    }

    private func retireBookEditSave(_ operationID: UUID) {
        guard bookEditSaveOperation?.id == operationID else { return }
        bookEditSaveOperation = nil
        if bookEditSaveState == .saving {
            bookEditSaveState = .idle
        }
    }

    func resetBookEditSaveState() {
        bookEditSaveOperation = nil
        bookEditSaveState = .idle
    }

    func deleteBook(
        _ detail: LibraryBookDetail,
        mode: BookDeletionMode
    ) async {
        guard let account else {
            bookDeletionState = .failed(
                AppFailure(.deleteBook, .authenticationRequired)
            )
            return
        }
        guard bookDeletionState != .deleting else {
            return
        }
        bookDeletionState = .deleting
        operationObserver?(.bookDeletionStarted(account.id, detail.id))

        let deletionTarget = PlaybackStartTarget(
            accountID: account.id,
            itemID: detail.id
        )
        if failedPlaybackRetryRequest?.account.id == account.id,
            failedPlaybackRetryRequest?.book.itemID == detail.id
        {
            failedPlaybackRetryRequest = nil
        }
        if playbackStartTarget == deletionTarget {
            await invalidatePlaybackStarts()
        }

        await transcription.cancelAndWait(
            for: ChapterTranscriptionBookKey(
                accountID: account.id,
                itemID: detail.id
            )
        )

        let isActiveBook =
            playback.hasActiveBook
            && playback.accountID == account.id
            && playback.itemID == detail.id
        let localRecord =
            isActiveBook
            ? downloads.record(
                accountID: account.id,
                itemID: detail.id
            )
            : nil
        if isActiveBook {
            await playback.stop()
        }

        do {
            let serviceOutcome = try await service.deleteBook(
                for: account,
                detail: detail,
                mode: mode
            )
            await refreshCoverArtwork(
                for: account, detail: detail, replacement: true)
            playbackPositionStore.clearLastPlaying(
                accountID: account.id, itemID: detail.id)
            let localDownloadCleanupFailed: Bool
            if let localRecord {
                if case .removed = await downloads.remove(localRecord) {
                    localDownloadCleanupFailed = false
                } else {
                    localDownloadCleanupFailed = true
                }
            } else {
                localDownloadCleanupFailed = false
            }
            let cacheCleanupFailed =
                serviceOutcome == .deletedWithCacheCleanupFailure
            bookDeletionState = .deleted(
                BookDeletionCleanupStatus(
                    cacheCleanupFailed: cacheCleanupFailed,
                    localDownloadCleanupFailed:
                        localDownloadCleanupFailed
                )
            )
            if selectedLibrary?.id == detail.libraryID {
                await reloadAfterBookDeletion()
            }
        } catch let error {
            bookDeletionState = .failed(
                AppFailure(operation: .deleteBook, serviceError: error)
            )
        }
    }

    func resetBookDeletionState() {
        bookDeletionState = .idle
    }

    func completeBookDeletion() {
        bookDetailGeneration &+= 1
        selectedBookID = nil
        bookDetail = .idle
        bookBookmarks = .idle
        bookEditSaveState = .idle
        bookDeletionState = .idle
    }

    private func reloadAfterBookDeletion() async {
        guard let library = selectedLibrary else {
            return
        }
        let activeQuery = searchQuery
        await selectLibrary(library)
        if !activeQuery.isEmpty {
            await search(query: activeQuery)
        }
    }

    func setFinished(
        _ isFinished: Bool,
        detail: LibraryBookDetail
    ) async {
        guard let account else {
            publishBookProgressFailure(
                AppFailure(.updateProgress, .authenticationRequired),
                itemID: detail.id
            )
            return
        }
        await setFinished(
            isFinished,
            book: detail.summary,
            expectedAccount: account,
            expectedContextGeneration: bookProgressActionGeneration
        )
    }

    func setFinished(
        _ isFinished: Bool,
        book: LibraryBookSummary,
        expectedAccount: ServerAccount
    ) async {
        await setFinished(
            isFinished,
            book: book,
            expectedAccount: expectedAccount,
            expectedContextGeneration: bookProgressActionGeneration
        )
    }

    func setFinished(
        _ isFinished: Bool,
        book: LibraryBookSummary,
        expectedAccount: ServerAccount,
        expectedContextGeneration: UInt64,
        resolution: FinishedProgressResolution? = nil
    ) async {
        guard account?.id == expectedAccount.id,
            bookProgressActionGeneration == expectedContextGeneration
        else { return }
        let key = BookProgressMutationKey(
            accountID: expectedAccount.id,
            itemID: book.id
        )
        guard pendingBookProgressMutations[key] == nil,
            !finishedProgressConflicts.contains(where: {
                $0.account.id == key.accountID && $0.book.id == key.itemID
            })
        else { return }

        let token = UUID()
        bookProgressRevision &+= 1
        let revision = bookProgressRevision
        invalidateBookProgressReconciliation(for: key)
        pendingBookProgressMutations[key] = token
        bookProgressMutationStages[key] = .preparing
        bookProgressMutationRevisions[key] = revision
        bookProgressUpdateState = .saving

        let timedResult = await timedBookProgressMutation(
            isFinished: isFinished,
            book: book,
            account: expectedAccount,
            key: key,
            token: token,
            contextGeneration: expectedContextGeneration,
            revision: revision,
            resolution: resolution
        )
        guard pendingBookProgressMutations[key] == token else {
            return
        }
        let stage = bookProgressMutationStages.removeValue(forKey: key)
        pendingBookProgressMutations.removeValue(forKey: key)

        guard account?.id == expectedAccount.id,
            bookProgressActionGeneration == expectedContextGeneration,
            bookProgressMutationRevisions[key] == revision
        else {
            return
        }
        switch timedResult {
        case .deadline:
            let cause: AppFailureCause =
                stage == .submitted ? .uncertainMutation : .timeout
            publishBookProgressFailure(
                AppFailure(.updateProgress, cause),
                itemID: book.id
            )
        case .operation(.failed(let failure)):
            publishBookProgressFailure(failure, itemID: book.id)
            if failure.cause == .progressCheckpointInvalid {
                // Failure is already published and the operation deadline has
                // retired; diagnostics cannot turn it into a timeout.
                await diagnostics.record(
                    .failed(
                        .loadFinishedProgressCheckpoint,
                        category: .app,
                        failureCode: failure.diagnosticFailureCode))
            }
        case .operation(.cancelled):
            break
        case .operation(.conflict(_, let server, let reason)):
            finishedProgressConflicts.append(
                FinishedProgressConflict(
                    id: UUID(), account: expectedAccount, book: book,
                    intendedFinished: isFinished, server: server,
                    reason: reason,
                    contextGeneration: expectedContextGeneration))
            if presentedFinishedProgressConflict == nil,
                !defersFinishedProgressConflictPresentation
            {
                presentedFinishedProgressConflict =
                    finishedProgressConflicts.first
            }
            bookProgressUpdateState = .idle
        case .operation(.adopted(let detail)):
            bookFinishedStates[detail.id] = detail.progress?.isFinished ?? false
            bookProgressSnapshots[detail.id] = detail.progress
            if selectedBookID == detail.id { bookDetail = .loaded(detail) }
            bookProgressUpdateState = .saved
            scheduleBookProgressReconciliation(
                for: expectedAccount, detail: detail, key: key,
                contextGeneration: expectedContextGeneration,
                revision: revision, confirmedProgress: detail.progress)
        case .operation(.confirmed(let preparedDetail)):
            let confirmedProgress = commitFinishedState(
                isFinished,
                detail: preparedDetail,
                account: expectedAccount
            )
            bookProgressUpdateState = .saved
            scheduleBookProgressReconciliation(
                for: expectedAccount,
                detail: preparedDetail,
                key: key,
                contextGeneration: expectedContextGeneration,
                revision: revision,
                confirmedProgress: confirmedProgress
            )
            await downloads.recordLocalBookCompletion(
                accountID: expectedAccount.id,
                itemID: preparedDetail.id,
                finishedAt: confirmedProgress?.finishedAtMilliseconds.map {
                    Date(timeIntervalSince1970: Double($0) / 1_000)
                }
            )
        }
    }

    func resolveFinishedProgressConflict(
        id: UUID, choice: FinishedProgressConflictChoice
    ) async {
        guard
            let index = finishedProgressConflicts.firstIndex(where: {
                $0.id == id
            })
        else { return }
        let conflict = finishedProgressConflicts.remove(at: index)
        if presentedFinishedProgressConflict?.id == id {
            presentedFinishedProgressConflict = nil
        }
        defersFinishedProgressConflictPresentation = true
        defer {
            Task { @MainActor [weak self] in
                // As with the existing failure queue, separate native prompt
                // dismissal from presentation of the next queued item.
                await Task.yield()
                guard let self,
                    self.bookProgressActionGeneration
                        == conflict.contextGeneration
                else { return }
                self.defersFinishedProgressConflictPresentation = false
                if self.presentedFinishedProgressConflict == nil {
                    self.presentedFinishedProgressConflict =
                        self.finishedProgressConflicts.first
                }
            }
        }
        guard choice != .cancel,
            account?.id == conflict.account.id,
            bookProgressActionGeneration == conflict.contextGeneration
        else { return }
        await setFinished(
            conflict.intendedFinished, book: conflict.book,
            expectedAccount: conflict.account,
            expectedContextGeneration: conflict.contextGeneration,
            resolution: FinishedProgressResolution(
                conflict: conflict, choice: choice))
    }

    func isBookProgressMutationPending(_ itemID: LibraryItemID) -> Bool {
        guard let account else { return false }
        return pendingBookProgressMutations[
            BookProgressMutationKey(accountID: account.id, itemID: itemID)
        ] != nil
            || finishedProgressConflicts.contains {
                $0.account.id == account.id && $0.book.id == itemID
            }
    }

    func dismissBookProgressFailure() {
        guard presentedBookProgressFailure != nil else { return }
        presentedBookProgressFailure = nil
        guard !bookProgressFailures.isEmpty else { return }
        bookProgressFailures.removeFirst()
        if let next = bookProgressFailures.first {
            bookProgressUpdateState = .failed(next.failure)
        } else if case .failed = bookProgressUpdateState {
            bookProgressUpdateState = .idle
        }
        guard !bookProgressFailures.isEmpty else { return }
        Task { @MainActor [weak self] in
            await Task.yield()
            guard
                let self,
                self.presentedBookProgressFailure == nil,
                let next = self.bookProgressFailures.first
            else {
                return
            }
            self.presentedBookProgressFailure = next
        }
    }

    private func timedBookProgressMutation(
        isFinished: Bool,
        book: LibraryBookSummary,
        account: ServerAccount,
        key: BookProgressMutationKey,
        token: UUID,
        contextGeneration: UInt64,
        revision: UInt64,
        resolution: FinishedProgressResolution?
    ) async -> TimedBookProgressMutationResult {
        let (stream, continuation) =
            AsyncStream<TimedBookProgressMutationResult>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )
        let operationTask = Task { @MainActor [weak self] in
            guard let self else {
                continuation.yield(.operation(.cancelled))
                continuation.finish()
                return
            }
            let result = await performBookProgressMutation(
                isFinished: isFinished,
                book: book,
                account: account,
                key: key,
                token: token,
                contextGeneration: contextGeneration,
                revision: revision,
                resolution: resolution
            )
            continuation.yield(.operation(result))
            continuation.finish()
        }
        let sleep = bookProgressSleep
        let timeout = bookProgressOperationTimeout
        let deadlineTask = Task {
            do {
                try await sleep(timeout)
                guard !Task.isCancelled else { return }
                continuation.yield(.deadline)
                continuation.finish()
            } catch {
                // Cancellation means the operation won the race.
            }
        }
        var iterator = stream.makeAsyncIterator()
        let result = await iterator.next() ?? .deadline
        operationTask.cancel()
        deadlineTask.cancel()
        return result
    }

    private func performBookProgressMutation(
        isFinished: Bool,
        book: LibraryBookSummary,
        account: ServerAccount,
        key: BookProgressMutationKey,
        token: UUID,
        contextGeneration: UInt64,
        revision: UInt64,
        resolution: FinishedProgressResolution?
    ) async -> BookProgressMutationResult {
        let detail: LibraryBookDetail
        do {
            detail = try await fetchBookDetail(book, account: account)
        } catch let error {
            return .failed(
                AppFailure(operation: .updateProgress, serviceError: error)
            )
        }
        guard !Task.isCancelled,
            pendingBookProgressMutations[key] == token,
            bookProgressMutationRevisions[key] == revision,
            bookProgressActionGeneration == contextGeneration,
            self.account?.id == account.id
        else {
            return .cancelled
        }
        let availability = BookActionAvailability(
            user: account.user,
            detail: detail
        )
        guard availability.access == .allowed else {
            return .failed(
                AppFailure(
                    .updateProgress,
                    Self.failureCause(for: availability.access)
                )
            )
        }

        let checkpoint: FinishedProgressCheckpoint?
        do {
            checkpoint = try await service.finishedProgressCheckpoint(
                for: account, itemID: detail.id)
        } catch let error {
            return .failed(
                AppFailure(operation: .updateProgress, serviceError: error))
        }
        let server: FinishedProgressCheckpoint
        do {
            let current = try await service.bookProgress(
                for: account, itemID: detail.id)
            guard !Task.isCancelled,
                pendingBookProgressMutations[key] == token,
                isCurrentBookProgressMutation(
                    key: key, contextGeneration: contextGeneration,
                    revision: revision)
            else { return .cancelled }
            if let current {
                guard current.libraryItemID == detail.id,
                    current.userID == account.user.id
                else {
                    return .failed(
                        AppFailure(.updateProgress, .invalidServerResponse))
                }
            }
            server = FinishedProgressCheckpoint(progress: current)
            if let resolution {
                guard resolution.conflict.server.matches(current) else {
                    return .conflict(detail, server, .serverChanged)
                }
                if resolution.choice == .useServer {
                    try await service.saveFinishedProgressCheckpoint(
                        server, for: account, itemID: detail.id)
                    return .adopted(detail.replacingProgress(with: current))
                }
            } else if let checkpoint {
                guard checkpoint.matches(current) else {
                    return .conflict(detail, server, .serverChanged)
                }
            } else {
                return .conflict(detail, server, .missingCheckpoint)
            }
        } catch let error {
            return .failed(
                AppFailure(operation: .updateProgress, serviceError: error))
        }
        guard !Task.isCancelled,
            pendingBookProgressMutations[key] == token,
            isCurrentBookProgressMutation(
                key: key, contextGeneration: contextGeneration,
                revision: revision)
        else { return .cancelled }
        bookProgressMutationStages[key] = .submitted
        do {
            try await service.updateBookProgress(
                for: account,
                itemID: detail.id,
                update: BookProgressUpdate(isFinished: isFinished)
            )
        } catch let error {
            let failure =
                Self.isUncertainProgressMutation(error)
                ? AppFailure(.updateProgress, .uncertainMutation)
                : AppFailure(operation: .updateProgress, serviceError: error)
            return .failed(failure)
        }
        guard !Task.isCancelled,
            pendingBookProgressMutations[key] == token,
            bookProgressMutationRevisions[key] == revision,
            bookProgressActionGeneration == contextGeneration,
            self.account?.id == account.id
        else {
            return .cancelled
        }
        return .confirmed(detail.replacingProgress(with: server.progress))
    }

    private func commitFinishedState(
        _ isFinished: Bool,
        detail: LibraryBookDetail,
        account: ServerAccount
    ) -> LibraryBookProgress? {
        guard self.account?.id == account.id else { return nil }
        let nowMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
        let previous = detail.progress
        let progress = LibraryBookProgress(
            id: previous?.id ?? "local-\(detail.id.rawValue)",
            userID: account.user.id,
            libraryItemID: detail.id,
            bookID: detail.bookID,
            duration: previous?.duration ?? detail.duration,
            progress: isFinished ? 1 : (previous?.progress ?? 0),
            currentTime: isFinished
                ? detail.duration : (previous?.currentTime ?? 0),
            isFinished: isFinished,
            hideFromContinueListening:
                previous?.hideFromContinueListening ?? false,
            lastUpdateMilliseconds: nowMilliseconds,
            startedAtMilliseconds:
                previous?.startedAtMilliseconds ?? nowMilliseconds,
            finishedAtMilliseconds: isFinished ? nowMilliseconds : nil
        )
        let updatedDetail = detail.replacingProgress(with: progress)
        bookFinishedStates[detail.id] = isFinished
        bookProgressSnapshots[detail.id] = progress
        if selectedBookID == detail.id {
            bookDetail = .loaded(updatedDetail)
        }
        if isFinished {
            removeFromContinueListening(detail.id)
            Task { [service] in
                try? await service.recordCompletion(
                    CompletionMilestone(
                        accountID: account.id,
                        itemID: detail.id,
                        completedAt: Date(),
                        duration: detail.duration,
                        title: detail.title,
                        author: detail.authors.map(\.name).joined(
                            separator: ", "
                        ),
                        evidence: .explicitMarkFinished
                    )
                )
            }
        }
        return progress
    }

    private func removeFromContinueListening(_ itemID: LibraryItemID) {
        guard case .loaded(let shelves) = homeShelves else { return }
        homeShelves = .loaded(
            shelves.map { shelf in
                guard shelf.id == "continue-listening" else { return shelf }
                let remaining = shelf.items.filter { $0.id != itemID }
                guard remaining.count != shelf.items.count else { return shelf }
                return LibraryBookShelf(
                    id: shelf.id,
                    label: shelf.label,
                    labelLocalizationKey: shelf.labelLocalizationKey,
                    items: remaining,
                    total: max(remaining.count, shelf.total - 1)
                )
            }
        )
    }

    private func scheduleBookProgressReconciliation(
        for account: ServerAccount,
        detail: LibraryBookDetail,
        key: BookProgressMutationKey,
        contextGeneration: UInt64,
        revision: UInt64,
        confirmedProgress: LibraryBookProgress?
    ) {
        let query = searchQuery
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            operationObserver?(
                .bookProgressReconciliationStarted(key.accountID, key.itemID)
            )
            defer {
                operationObserver?(
                    .bookProgressReconciliationCompleted(
                        key.accountID, key.itemID
                    )
                )
                finishBookProgressReconciliation(
                    key: key,
                    revision: revision
                )
            }
            guard
                isCurrentBookProgressMutation(
                    key: key,
                    contextGeneration: contextGeneration,
                    revision: revision
                )
            else { return }
            do {
                let progress = try await service.bookProgress(
                    for: account, itemID: detail.id)
                guard
                    isCurrentBookProgressMutation(
                        key: key, contextGeneration: contextGeneration,
                        revision: revision)
                else { return }
                if let progress {
                    guard progress.libraryItemID == detail.id,
                        progress.userID == account.user.id
                    else {
                        throw AppServiceError.progress(.malformedResponse)
                    }
                }
                if let progress,
                    progress.isFinished == confirmedProgress?.isFinished
                {
                    try await service.saveFinishedProgressCheckpoint(
                        FinishedProgressCheckpoint(progress: progress),
                        for: account, itemID: detail.id)
                    guard
                        isCurrentBookProgressMutation(
                            key: key, contextGeneration: contextGeneration,
                            revision: revision)
                    else { return }
                    bookProgressSnapshots[detail.id] = progress
                }
            } catch {
                // PATCH already committed. Keep the previous checkpoint so the
                // next explicit action rechecks rather than inventing a timestamp.
                let failure =
                    (error as? AppServiceError).map {
                        AppFailure(operation: .updateProgress, serviceError: $0)
                    } ?? AppFailure(.updateProgress, .invalidServerResponse)
                await diagnostics.record(
                    .failed(
                        .reconcileFinishedProgress, category: .api,
                        failureCode: failure.diagnosticFailureCode))
            }
            guard
                isCurrentBookProgressMutation(
                    key: key, contextGeneration: contextGeneration,
                    revision: revision)
            else { return }
            if selectedBookID == detail.id {
                do {
                    let reconciled = try await service.refreshedBookDetail(
                        for: account,
                        libraryID: detail.libraryID,
                        itemID: detail.id
                    )
                    guard
                        isCurrentBookProgressMutation(
                            key: key,
                            contextGeneration: contextGeneration,
                            revision: revision
                        ), selectedBookID == detail.id
                    else { return }
                    let merged = Self.reconciledBookDetail(
                        reconciled,
                        preserving: confirmedProgress,
                        newerThan: detail.progress?.lastUpdateMilliseconds
                    )
                    bookDetail = .loaded(merged)
                    bookFinishedStates[detail.id] =
                        merged.progress?.isFinished
                        ?? bookFinishedStates[detail.id]
                        ?? false
                } catch let error {
                    guard
                        isCurrentBookProgressMutation(
                            key: key,
                            contextGeneration: contextGeneration,
                            revision: revision
                        ), selectedBookID == detail.id
                    else { return }
                    let failure =
                        if let serviceError = error as? AppServiceError {
                            AppFailure(
                                operation: .loadBook,
                                serviceError: serviceError
                            )
                        } else {
                            AppFailure(.loadBook, .invalidServerResponse)
                        }
                    await diagnostics.record(
                        .failed(
                            .loadBook,
                            category: .api,
                            failureCode: failure.diagnosticFailureCode
                        )
                    )
                }
            }
            guard
                isCurrentBookProgressMutation(
                    key: key,
                    contextGeneration: contextGeneration,
                    revision: revision
                )
            else { return }
            await refreshSelectedLibraryContent()
            guard
                isCurrentBookProgressMutation(
                    key: key,
                    contextGeneration: contextGeneration,
                    revision: revision
                ),
                searchQuery == query,
                !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            await search(query: query, preservingLoadedContent: true)
        }
        bookProgressReconciliationTasks[key] = task
    }

    static func reconciledBookDetail(
        _ refreshed: LibraryBookDetail,
        preserving confirmedProgress: LibraryBookProgress?,
        newerThan canonicalLastUpdateMilliseconds: Int64?
    ) -> LibraryBookDetail {
        guard let confirmedProgress else { return refreshed }
        guard let refreshedProgress = refreshed.progress else {
            return refreshed.replacingProgress(with: confirmedProgress)
        }
        guard let canonicalLastUpdateMilliseconds else {
            return refreshed
        }
        guard
            refreshedProgress.lastUpdateMilliseconds
                > canonicalLastUpdateMilliseconds
        else {
            return refreshed.replacingProgress(with: confirmedProgress)
        }
        return refreshed
    }

    private func invalidateBookProgressReconciliation(
        for key: BookProgressMutationKey
    ) {
        guard
            let task = bookProgressReconciliationTasks.removeValue(
                forKey: key
            )
        else { return }
        task.cancel()
    }

    private func finishBookProgressReconciliation(
        key: BookProgressMutationKey,
        revision: UInt64
    ) {
        guard bookProgressMutationRevisions[key] == revision else { return }
        bookProgressReconciliationTasks[key] = nil
    }

    private func isCurrentBookProgressMutation(
        key: BookProgressMutationKey,
        contextGeneration: UInt64,
        revision: UInt64
    ) -> Bool {
        !Task.isCancelled
            && account?.id == key.accountID
            && bookProgressActionGeneration == contextGeneration
            && bookProgressMutationRevisions[key] == revision
    }

    private func publishBookProgressFailure(
        _ failure: AppFailure,
        itemID: LibraryItemID
    ) {
        let entry = BookProgressFailureEntry(itemID: itemID, failure: failure)
        bookProgressFailures.append(entry)
        if presentedBookProgressFailure == nil,
            bookProgressFailures.count == 1
        {
            presentedBookProgressFailure = entry
        }
        bookProgressUpdateState = .failed(failure)
    }

    private static func failureCause(
        for access: LibraryItemAccessDecision
    ) -> AppFailureCause {
        switch access {
        case .allowed: .permissionDenied
        case .inaccessibleLibrary: .inaccessibleLibrary
        case .inaccessibleTags: .inaccessibleTags
        case .explicitContentDenied: .explicitContentDenied
        }
    }

    private static func isUncertainProgressMutation(
        _ error: AppServiceError
    ) -> Bool {
        guard case .progress(let progressError) = error else { return false }
        switch progressError {
        case .requestFailed:
            return true
        case .authenticationFailed(let authenticationError):
            switch authenticationError {
            case .requestCancelled, .requestTransportFailed,
                .refreshTransportFailed, .refreshCancelled,
                .automaticReauthenticationTransportFailed:
                return true
            case .invalidAccountID, .accountOperationInProgress,
                .authenticationEndpoint, .requestDoesNotMatchRoute,
                .credentialsReadFailed, .missingCredentials,
                .authorizationFailed, .refreshRequestConstructionFailed,
                .refreshRejected, .unexpectedRefreshStatus,
                .malformedRefreshResponse, .missingAccessToken,
                .missingRefreshToken, .credentialPersistenceFailed,
                .savedLoginCredentialsReadFailed,
                .automaticReauthenticationFailed,
                .retriedRequestUnauthorized:
                return false
            }
        case .invalidItemID, .emptyUpdate, .invalidDuration,
            .invalidCurrentTime, .invalidProgress,
            .requestConstructionFailed, .requestEncodingFailed,
            .unexpectedStatus, .malformedResponse:
            return false
        }
    }

    private func restoreLastPlayingSelection() {
        do {
            guard let record = try playbackPositionStore.lastPlaying() else {
                playback.disableBootstrapResume()
                return
            }
            guard record.accountID == account?.id,
                accounts.contains(where: { $0.id == record.accountID })
            else {
                playbackPositionStore.clearLastPlaying()
                playback.disableBootstrapResume()
                return
            }
            playback.restoreSelection(record)
            if let failure = record.failure {
                retainSelectionResumeFailure(record: record, failure: failure)
            }
        } catch {
            playback.disableBootstrapResume()
            let code: DiagnosticFailureCode =
                switch error {
                case .unsupportedLastPlayingVersion:
                    .unsupportedLastPlayingVersion
                case .invalidLastPlayingRecord: .invalidLastPlayingRecord
                case .invalidPosition, .persistenceFailed:
                    .localStorageUnavailable
                }
            Task {
                await diagnostics.record(
                    .failed(
                        .restoreSelection, category: .playback,
                        failureCode: code))
            }
        }
    }

    private func retainSelectionResumeFailure(
        record: LastPlayingRecord, failure: AppFailure
    ) {
        let failedRecord = LastPlayingRecord(
            accountID: record.accountID, book: record.book,
            updatedAt: record.updatedAt, failure: failure)
        playback.resumeSelection = failedRecord
        playback.retainFailedBookForRetry(
            accountID: record.accountID, libraryID: record.book.libraryID)
        selectionResumeFailure = failure
        playback.fail(failure)
        do {
            try playbackPositionStore.select(failedRecord)
        } catch {
            Task {
                await diagnostics.record(
                    .failed(
                        .restoreSelection, category: .playback,
                        failureCode: .localStorageUnavailable))
            }
        }
    }

    private func cancelPendingSelectionResume() {
        selectionResumeFailure = nil
        selectionResumeGeneration &+= 1
        if selectionResumeTask != nil {
            playbackStartGeneration &+= 1
            playbackStartTask?.cancel()
            playbackStartTask = nil
            playbackStartPhase = nil
            playbackStartTarget = nil
            playback.cancelRequestedStart()
        }
        selectionResumeTask?.cancel()
        selectionResumeTask = nil
    }

    private func canResumeDownloadedSelectionDuringStartup() -> Bool {
        guard phase == .signedIn,
            let account,
            let record = try? playbackPositionStore.lastPlaying(),
            record.accountID == account.id,
            let download = downloads.record(
                accountID: account.id, itemID: record.book.id),
            download.manifest.purpose == .manual,
            downloads.isFullBookAvailable(download)
        else { return false }
        return download.detail.id == record.book.id
            && download.detail.libraryID == record.book.libraryID
            && download.manifest.itemID == record.book.id
    }

    func requestSelectionResume() -> PlaybackRemoteCommandOutcome {
        if selectionResumeTask != nil { return .accepted }
        guard playbackStartTask == nil, accountActionStatus != .switching,
            accountActionStatus != .removing, bookDeletionState != .deleting
        else { return .unavailable }
        do {
            guard try playbackPositionStore.lastPlaying() != nil else {
                return .unavailable
            }
        } catch { return .invalid }
        selectionResumeFailure = nil
        let generation = selectionResumeGeneration
        selectionResumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                selectionResumeCompletionSequenceForTesting += 1
                if generation == selectionResumeGeneration {
                    selectionResumeTask = nil
                }
            }
            // A restored account and its downloads are ready before library
            // and statistics loading finish. Don't make local audio wait on them.
            if !canResumeDownloadedSelectionDuringStartup() {
                await start()
            }
            guard !Task.isCancelled, generation == selectionResumeGeneration
            else { return }
            guard phase == .signedIn,
                let record = try? playbackPositionStore.lastPlaying(),
                let account, record.accountID == account.id
            else { return }
            let position = playbackPositionStore.position(
                accountID: record.accountID, itemID: record.book.id)
            let outcome = await startPlayback(
                PlaybackStartRequest(
                    book: .summary(record.book), account: account,
                    position: position.map(PlaybackStartPosition.absoluteTime)
                        ?? .resume),
                isRetry: record.failure != nil,
                isSelectionResume: true)
            guard !Task.isCancelled, generation == selectionResumeGeneration
            else { return }
            switch outcome {
            case .failed(let failure):
                if failure.cause == .itemNotFound {
                    playbackPositionStore.clearLastPlaying(
                        accountID: record.accountID, itemID: record.book.id)
                    playback.discardResumeSelection()
                } else {
                    retainSelectionResumeFailure(
                        record: record, failure: failure)
                }
                selectionResumeFailure = failure
                playback.fail(failure)
                await diagnostics.record(
                    .failed(
                        .restoreSelection, category: .playback,
                        failureCode: failure.diagnosticFailureCode))
            case .started:
                await diagnostics.record(
                    .completed(.restoreSelection, category: .playback))
            case .superseded:
                break
            }
        }
        return .accepted
    }

    func startPlayback(
        book: LibraryBookSummary,
        account: ServerAccount,
        position: PlaybackStartPosition = .resume,
        cancellationPolicy: PlaybackStartCancellationPolicy = .continuePlayback
    ) async -> PlaybackStartOutcome {
        await startPlayback(
            PlaybackStartRequest(
                book: .summary(book),
                account: account,
                position: position
            ),
            cancellationPolicy: cancellationPolicy
        )
    }

    func performBrowsingPlaybackAction(
        book: LibraryBookSummary,
        account: ServerAccount
    ) async -> BrowsingPlaybackActionOutcome {
        guard accountActionStatus != .switching else {
            return .start(.superseded)
        }
        if playback.accountID == account.id,
            playback.itemID == book.id,
            playback.isPlaybackRequested
        {
            playback.pause()
            return .paused
        }
        return .start(
            await startPlayback(book: book, account: account)
        )
    }

    func startPlayback(
        detail: LibraryBookDetail,
        account: ServerAccount,
        position: PlaybackStartPosition = .resume
    ) async -> PlaybackStartOutcome {
        await startPlayback(
            PlaybackStartRequest(
                book: .detail(detail),
                account: account,
                position: position
            )
        )
    }

    func startPlayback(
        download: DownloadedBookRecord,
        account: ServerAccount,
        position: PlaybackStartPosition = .resume
    ) async -> PlaybackStartOutcome {
        await startPlayback(
            PlaybackStartRequest(
                book: .download(download),
                account: account,
                position: position
            )
        )
    }

    func retryFailedPlayback() async -> PlaybackStartOutcome {
        guard accountActionStatus != .removing,
            accountActionStatus != .switching,
            bookDeletionState != .deleting
        else {
            return .superseded
        }
        guard case .failed = playback.state else {
            return .failed(
                AppFailure(.openPlayback, .accountUnavailable)
            )
        }
        if playback.resumeSelection != nil {
            guard requestSelectionResume() == .accepted,
                let task = selectionResumeTask
            else {
                return .superseded
            }
            await task.value
            if case .failed(let failure) = playback.state {
                return .failed(failure)
            }
            return playback.isPlaybackRequested
                ? .started(source: .activePlayer) : .superseded
        }
        if let detail = playback.preparedBookDetail,
            let accountID = playback.accountID,
            let account = accounts.first(where: { $0.id == accountID })
        {
            playback.retainFailedBookForRetry(
                accountID: accountID,
                libraryID: detail.libraryID
            )
            failedPlaybackRetryRequest = PlaybackStartRequest(
                book: .detail(detail),
                account: account,
                position: .absoluteTime(playback.currentTime)
            )
        }
        guard let request = failedPlaybackRetryRequest else {
            return .failed(
                AppFailure(.openPlayback, .accountUnavailable)
            )
        }
        let outcome = await startPlayback(request, isRetry: true)
        switch outcome {
        case .started:
            failedPlaybackRetryRequest = nil
        case .failed(let failure):
            playback.fail(failure)
        case .superseded:
            break
        }
        return outcome
    }

    private func clearFailedPlaybackRetry() {
        failedPlaybackRetryRequest = nil
        playback.clearRetainedFailedBook()
    }

    private func startPlayback(
        _ request: PlaybackStartRequest,
        isRetry: Bool = false,
        cancellationPolicy: PlaybackStartCancellationPolicy = .continuePlayback,
        isSelectionResume: Bool = false
    ) async -> PlaybackStartOutcome {
        let cancelsWithCaller = cancellationPolicy == .cancelPlayback
        guard !(cancelsWithCaller && Task.isCancelled),
            accountActionStatus != .switching,
            accountActionStatus != .removing,
            bookDeletionState != .deleting
        else {
            return .superseded
        }
        if !isSelectionResume { cancelPendingSelectionResume() }
        let target = PlaybackStartTarget(
            accountID: request.account.id,
            itemID: request.book.itemID
        )
        let generation = await invalidatePlaybackStarts(
            replacementTarget: target
        )
        guard playbackStartGeneration == generation,
            !(cancelsWithCaller && Task.isCancelled)
        else {
            await cancelPlaybackStart(generation: generation)
            return .superseded
        }
        playbackStartPhase = .resolving
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return PlaybackStartOutcome.failed(
                    AppFailure(.openPlayback, .accountUnavailable)
                )
            }
            return await performPlaybackStart(
                request,
                generation: generation,
                isRetry: isRetry
            )
        }
        playbackStartTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            guard cancelsWithCaller else { return }
            task.cancel()
            Task { @MainActor [weak self] in
                await self?.cancelPlaybackStart(generation: generation)
            }
        }
        if playbackStartGeneration == generation {
            playbackStartTask = nil
            playbackStartPhase = nil
            playbackStartTarget = nil
        }
        return outcome
    }

    private func cancelPlaybackStart(generation: UInt64) async {
        guard playbackStartGeneration == generation else { return }
        await invalidatePlaybackStarts()
    }

    func coverPlaybackState(
        accountID: AccountID,
        itemID: LibraryItemID
    ) -> PlayableBookCoverState {
        PlayableBookCoverState.derive(
            target: playbackStartTarget,
            accountID: accountID,
            itemID: itemID,
            playbackAccountID: playback.accountID,
            playbackItemID: playback.itemID,
            playbackState: playback.state,
            isPlaybackRequested: playback.isPlaybackRequested
        )
    }

    private func performPlaybackStart(
        _ request: PlaybackStartRequest,
        generation: UInt64,
        isRetry: Bool
    ) async -> PlaybackStartOutcome {
        guard
            let savedAccount = accounts.first(where: {
                $0.id == request.account.id
            })
        else {
            return await playbackStartFailure(
                AppFailureCause.accountUnavailable,
                generation: generation
            )
        }
        guard
            validateSuppliedPlaybackIdentity(
                request.book,
                accountID: savedAccount.id
            )
        else {
            return await playbackStartFailure(
                .playbackIdentityMismatch,
                generation: generation
            )
        }
        guard playbackStartGeneration == generation, !Task.isCancelled else {
            return .superseded
        }

        let itemID = request.book.itemID
        let libraryID = request.book.libraryID
        let mediaOperationKey = BookMediaOperationKey(
            accountID: savedAccount.id,
            itemID: itemID
        )
        await acquireBookMediaOperation(for: mediaOperationKey)
        var holdsBookMediaOperation = true
        defer {
            if holdsBookMediaOperation {
                releaseBookMediaOperation(for: mediaOperationKey)
            }
        }
        guard playbackStartGeneration == generation, !Task.isCancelled else {
            return .superseded
        }
        await downloads.recordLocalBookCompletion(
            accountID: savedAccount.id,
            itemID: itemID,
            finishedAt: nil
        )
        guard playbackStartGeneration == generation, !Task.isCancelled else {
            return .superseded
        }
        if playback.canReusePreparedPlayback,
            playback.isPrepared(
                accountID: savedAccount.id,
                itemID: itemID
            )
        {
            guard playback.libraryID == libraryID else {
                return await playbackStartFailure(
                    .playbackIdentityMismatch,
                    generation: generation
                )
            }
            let resolved = PlaybackStartPositionResolver.resolve(
                request.position,
                duration: playback.duration,
                chapters: playback.chapters
            )
            if case .failed(let failure) = resolved {
                return await playbackStartFailure(
                    failure.cause,
                    generation: generation
                )
            }
            if case .absoluteTime(let time) = resolved {
                playbackStartPhase = .positioningActivePlayer
                await playback.seek(to: time)
            }
            guard playbackStartGeneration == generation, !Task.isCancelled
            else {
                return .superseded
            }
            playbackStartPhase = .resolving
            let playOutcome = await playback.play()
            guard playbackStartGeneration == generation, !Task.isCancelled,
                playbackStartTarget
                    == PlaybackStartTarget(
                        accountID: savedAccount.id, itemID: itemID)
            else { return .superseded }
            switch playOutcome {
            case .requested:
                guard playback.isPlaybackRequested else { return .superseded }
            case .failed(let failure): return .failed(failure)
            case .superseded, .unavailable, .selectionResume:
                return .superseded
            }
            return playbackStartOutcome(
                source: .activePlayer,
                accountID: savedAccount.id,
                itemID: itemID
            )
        }

        let downloaded = downloads.record(
            accountID: savedAccount.id,
            itemID: itemID
        )
        if let downloaded,
            downloaded.manifest.purpose == .manual,
            downloads.isFullBookAvailable(downloaded)
        {
            guard downloaded.detail.id == itemID,
                downloaded.detail.libraryID == libraryID,
                downloaded.manifest.itemID == itemID
            else {
                return await playbackStartFailure(
                    .playbackIdentityMismatch,
                    generation: generation
                )
            }
            let resolved = PlaybackStartPositionResolver.resolve(
                request.position,
                duration: downloaded.detail.duration,
                chapters: downloaded.detail.chapters
            )
            if case .failed(let failure) = resolved {
                return await playbackStartFailure(
                    failure.cause,
                    generation: generation
                )
            }
            do {
                let urls = try await downloads.localTrackURLs(
                    for: downloaded
                )
                guard playbackStartGeneration == generation, !Task.isCancelled
                else {
                    return .superseded
                }
                playbackStartPhase = .preparingPlayback
                if !isRetry {
                    clearFailedPlaybackRetry()
                }
                await playback.startDownloaded(
                    detail: downloaded.detail,
                    trackURLs: urls,
                    accountID: savedAccount.id,
                    account: savedAccount,
                    initialTime: resolved.explicitTime
                )
            } catch {
                let failure = AppFailure.mediaUnavailable
                let outcome = await playbackStartFailure(
                    failure,
                    generation: generation
                )
                guard case .failed = outcome else {
                    return outcome
                }
                playback.fail(failure)
                return outcome
            }
            guard playbackStartGeneration == generation, !Task.isCancelled
            else {
                return .superseded
            }
            playbackStartPhase = .resolving
            return playbackStartOutcome(
                source: .downloaded,
                accountID: savedAccount.id,
                itemID: itemID
            )
        }

        if let downloaded,
            downloaded.manifest.purpose == .automaticCache
        {
            guard downloaded.detail.id == itemID,
                downloaded.detail.libraryID == libraryID,
                downloaded.manifest.itemID == itemID
            else {
                return await playbackStartFailure(
                    .playbackIdentityMismatch,
                    generation: generation
                )
            }
            let resolved = PlaybackStartPositionResolver.resolve(
                request.position,
                duration: downloaded.detail.duration,
                chapters: downloaded.detail.chapters
            )
            if case .failed(let failure) = resolved {
                return await playbackStartFailure(
                    failure.cause,
                    generation: generation
                )
            }
            let preferredTime = playback.preferredDownloadedStartTime(
                detail: downloaded.detail,
                accountID: savedAccount.id,
                initialTime: resolved.explicitTime
            )
            if let window = await downloads.automaticCachedPlaybackWindow(
                for: downloaded,
                containing: preferredTime
            ) {
                guard playbackStartGeneration == generation, !Task.isCancelled
                else {
                    downloads.releaseAutomaticCachePin(window.pin)
                    return .superseded
                }
                playbackStartPhase = .preparingPlayback
                if !isRetry {
                    clearFailedPlaybackRetry()
                }
                await playback.startDownloaded(
                    detail: downloaded.detail,
                    trackURLs: [],
                    accountID: savedAccount.id,
                    account: savedAccount,
                    initialTime: resolved.explicitTime,
                    automaticCachedWindow: window
                )
                guard playbackStartGeneration == generation, !Task.isCancelled
                else {
                    return .superseded
                }
                playbackStartPhase = .resolving
                return playbackStartOutcome(
                    source: .downloaded,
                    accountID: savedAccount.id,
                    itemID: itemID
                )
            }
        }

        holdsBookMediaOperation = false
        releaseBookMediaOperation(for: mediaOperationKey)

        let detail: LibraryBookDetail
        switch request.book {
        case .detail(let suppliedDetail):
            detail = suppliedDetail
        case .summary, .download:
            do {
                detail = try await service.bookDetail(
                    for: savedAccount,
                    libraryID: libraryID,
                    itemID: itemID
                )
            } catch let error {
                guard playbackStartGeneration == generation, !Task.isCancelled
                else {
                    return .superseded
                }
                let failure = AppFailure(
                    operation: .openPlayback,
                    serviceError: error
                )
                return await playbackStartFailure(
                    failure,
                    generation: generation
                )
            }
        }
        guard playbackStartGeneration == generation, !Task.isCancelled else {
            return .superseded
        }
        guard detail.id == itemID, detail.libraryID == libraryID else {
            return await playbackStartFailure(
                .playbackIdentityMismatch,
                generation: generation
            )
        }

        let availability = BookActionAvailability(
            user: savedAccount.user,
            detail: detail
        )
        if availability.access != .allowed {
            return await playbackStartFailure(
                Self.playbackFailureCause(for: availability.access),
                generation: generation
            )
        }
        let resolved = PlaybackStartPositionResolver.resolve(
            request.position,
            duration: detail.duration,
            chapters: detail.chapters
        )
        if case .failed(let failure) = resolved {
            return await playbackStartFailure(
                failure.cause,
                generation: generation
            )
        }
        playbackStartPhase = .preparingPlayback
        if !isRetry {
            clearFailedPlaybackRetry()
        }
        await playback.start(
            detail: detail,
            account: savedAccount,
            initialTime: resolved.explicitTime
        )
        guard playbackStartGeneration == generation, !Task.isCancelled else {
            return .superseded
        }
        playbackStartPhase = .resolving
        return playbackStartOutcome(
            source: .streamed,
            accountID: savedAccount.id,
            itemID: itemID
        )
    }

    func removeDownload(
        _ record: DownloadedBookRecord
    ) async -> DownloadRemovalOutcome {
        let accountID = record.manifest.accountID
        let itemID = record.manifest.itemID
        let key = BookMediaOperationKey(
            accountID: accountID,
            itemID: itemID
        )
        await acquireBookMediaOperation(for: key)
        defer { releaseBookMediaOperation(for: key) }

        guard
            let current = downloads.record(
                accountID: accountID,
                itemID: itemID
            ),
            current.manifest.downloadID == record.manifest.downloadID
        else {
            return .unavailable
        }
        guard playback.accountID != accountID || playback.itemID != itemID
        else {
            return .playbackProtected
        }
        switch await downloads.remove(current) {
        case .removed:
            return .removed
        case .controlTransitionInProgress:
            return .controlTransitionInProgress
        case .failed(let failure):
            return .failed(failure)
        }
    }

    private func acquireBookMediaOperation(
        for key: BookMediaOperationKey
    ) async {
        guard !bookMediaOperationsInFlight.insert(key).inserted else {
            return
        }
        await withCheckedContinuation { continuation in
            bookMediaOperationWaiters[key, default: []].append(continuation)
        }
    }

    private func releaseBookMediaOperation(for key: BookMediaOperationKey) {
        if var waiters = bookMediaOperationWaiters[key], !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            bookMediaOperationWaiters[key] = waiters.isEmpty ? nil : waiters
            waiter.resume()
            return
        }
        bookMediaOperationsInFlight.remove(key)
    }

    private func validateSuppliedPlaybackIdentity(
        _ book: PlaybackStartBook,
        accountID: AccountID
    ) -> Bool {
        guard case .download(let supplied) = book else {
            return true
        }
        guard supplied.manifest.accountID == accountID,
            supplied.manifest.itemID == supplied.detail.id,
            let current = downloads.record(
                accountID: supplied.manifest.accountID,
                itemID: supplied.manifest.itemID
            )
        else {
            return false
        }
        return current.manifest.downloadID == supplied.manifest.downloadID
            && current.detail.id == supplied.detail.id
            && current.detail.libraryID == supplied.detail.libraryID
    }

    private func playbackStartOutcome(
        source: PlaybackStartSource,
        accountID: AccountID,
        itemID: LibraryItemID
    ) -> PlaybackStartOutcome {
        if case .failed(let failure) = playback.state {
            return .failed(failure)
        }
        // An explicit Pause/Stop can retire first preparation before a player
        // exists. That completed cancellation is not a media failure.
        guard playback.state != .idle,
            playback.state != .paused
                || playback.isPrepared(accountID: accountID, itemID: itemID)
        else { return .superseded }
        guard playback.accountID == accountID,
            playback.itemID == itemID,
            playback.isPrepared(accountID: accountID, itemID: itemID)
        else {
            return .failed(.mediaUnavailable)
        }
        if let detail = playback.preparedBookDetail {
            do {
                try playbackPositionStore.select(
                    LastPlayingRecord(
                        accountID: accountID, book: detail.summary))
                playback.resumeSelection = nil
            } catch {
                Task {
                    await diagnostics.record(
                        .failed(
                            .restoreSelection, category: .playback,
                            failureCode: .localStorageUnavailable))
                }
            }
        }
        return .started(source: source)
    }

    private func playbackStartFailure(
        _ cause: AppFailureCause,
        generation: UInt64
    ) async -> PlaybackStartOutcome {
        await playbackStartFailure(
            AppFailure(.openPlayback, cause),
            generation: generation
        )
    }

    private func playbackStartFailure(
        _ failure: AppFailure,
        generation: UInt64
    ) async -> PlaybackStartOutcome {
        guard playbackStartGeneration == generation else {
            return .superseded
        }
        await recordPlaybackStartFailure(failure)
        guard playbackStartGeneration == generation else {
            return .superseded
        }
        return .failed(failure)
    }

    private func recordPlaybackStartFailure(
        _ failure: AppFailure
    ) async {
        await diagnostics.record(
            .failed(
                .openPlayback,
                category: .playback,
                failureCode: failure.diagnosticFailureCode
            )
        )
    }

    private static func playbackFailureCause(
        for access: LibraryItemAccessDecision
    ) -> AppFailureCause {
        switch access {
        case .allowed: .permissionDenied
        case .inaccessibleLibrary: .inaccessibleLibrary
        case .inaccessibleTags: .inaccessibleTags
        case .explicitContentDenied: .explicitContentDenied
        }
    }

    func statisticsHistoryState(for account: ServerAccount)
        -> StatisticsHistoryState
    {
        let progress = statisticsHistoryProgress[account.id]
        if account.connectionState == .reauthenticationRequired {
            return .reauthenticationRequired(
                lastImportedAt: progress?.lastCompletedAt)
        }
        if let failure = statisticsHistoryFailures[account.id] {
            if failure.cause == .authenticationRequired {
                return .reauthenticationRequired(
                    lastImportedAt: progress?.lastCompletedAt)
            }
            return .failed(failure, lastImportedAt: progress?.lastCompletedAt)
        }
        if account.connectionState != .connected {
            return .stale(lastImportedAt: progress?.lastCompletedAt)
        }
        guard let progress else { return .notImported }
        if let started = progress.startedAt,
            started > (progress.lastCompletedAt ?? .distantPast)
        {
            return .incomplete(progress)
        }
        if let completed = progress.lastCompletedAt {
            return Date().timeIntervalSince(completed) >= 86_400
                ? .stale(lastImportedAt: completed) : .current(completed)
        }
        return .notImported
    }

    func loadStatistics(query: StatisticsQuery? = nil) async {
        if let query { statisticsQuery = query }
        statisticsLoadGeneration &+= 1
        let generation = statisticsLoadGeneration
        statisticsLoadingGeneration = generation
        defer {
            if statisticsLoadingGeneration == generation {
                statisticsLoadingGeneration = nil
            }
        }
        cancelStatisticsDelivery()
        if query != nil || statistics == .idle {
            statistics = .loading
            statisticsExploration = .loading
            statisticsLiveSlice = nil
        }
        let effectiveQuery =
            statisticsQuery ?? StatisticsQuery(accountID: account?.id)
        let observing = statisticsUpdatesEnabled
        var observationID = statisticsObservationID
        if observing,
            statisticsObservationQuery != effectiveQuery
                || statisticsObservationAccounts != Set(accounts.map(\.id))
        {
            observationID = await startStatisticsLiveUpdates(
                query: effectiveQuery)
        }
        guard generation == statisticsLoadGeneration,
            observationID == statisticsObservationID,
            !observing || observationID != nil
        else { return }
        do {
            while true {
                let presentation = try await service.statisticsPresentation(
                    query: effectiveQuery)
                let current: StatisticsUpdate?
                if let observationID {
                    current = await service.currentStatisticsUpdate(
                        id: observationID)
                } else {
                    current = nil
                }
                guard generation == statisticsLoadGeneration,
                    observationID == statisticsObservationID
                else { return }
                let latest = [current, statisticsPendingUpdate].compactMap {
                    $0
                }
                .max { $0.revision < $1.revision }
                // A mutation may invalidate the cache after the explicit read.
                // Rebuild once per observed invalidation, never on a timer.
                if let latest, case .invalidated = latest.presentation {
                    statisticsPendingUpdate = nil
                    continue
                }
                statisticsLoadingGeneration = nil
                statisticsPendingUpdate = nil
                statisticsDeliverySchedule = StatisticsLiveDeliverySchedule()
                if let latest {
                    applyStatisticsHistory(latest)
                    switch latest.presentation {
                    case .live(let value), .committed(let value):
                        statisticsLastPresentationRevision =
                            latest.presentationRevision
                        applyStatisticsPresentation(
                            value, query: effectiveQuery)
                        if let observationID {
                            await service.acknowledgeStatisticsUpdate(
                                id: observationID,
                                revision: latest.presentationRevision)
                        }
                    case .unprepared, .invalidated:
                        applyStatisticsPresentation(
                            presentation, query: effectiveQuery)
                    }
                } else {
                    applyStatisticsPresentation(
                        presentation, query: effectiveQuery)
                }
                return
            }
        } catch {
            guard generation == statisticsLoadGeneration,
                observationID == statisticsObservationID
            else { return }
            let failure = AppFailure(
                operation: .loadStatistics, serviceError: error)
            let current: StatisticsUpdate?
            if let observationID {
                current = await service.currentStatisticsUpdate(
                    id: observationID)
            } else {
                current = nil
            }
            await diagnostics.record(
                .failed(
                    .loadStatistics, category: .sync,
                    failureCode: failure.diagnosticFailureCode,
                    listeningSegmentFailure: failure.listeningSegmentFailure))
            guard generation == statisticsLoadGeneration,
                observationID == statisticsObservationID
            else { return }
            statisticsLoadingGeneration = nil
            if let latest = [current, statisticsPendingUpdate].compactMap({ $0 }
            )
            .max(by: { $0.revision < $1.revision }) {
                applyStatisticsHistory(latest)
                statisticsLastPresentationRevision = max(
                    statisticsLastPresentationRevision,
                    latest.presentationRevision)
            }
            statisticsPendingUpdate = nil
            statisticsLiveSlice = nil
            statisticsExploration = .failed(failure)
            statistics = .failed(failure)
            // Fence already-produced presentations behind this failure. A later
            // mutation or explicit retry may recover, without an automatic retry loop.
        }
    }

    private func applyStatisticsPresentation(
        _ presentation: StatisticsPresentation, query: StatisticsQuery
    ) {
        let summary = presentation.snapshot.summary
        statisticsExploration = .loaded(presentation.snapshot.exploration)
        statisticsLiveSlice = presentation.liveSlice
        let stale = accounts.filter {
            query.accountID == nil || query.accountID == $0.id
        }.contains {
            $0.connectionState != .connected
                || statisticsHistoryFailedAccounts.contains($0.id)
                || (summary.realTimeCoverage != .thisApp
                    && statisticsHistoryProgress[$0.id]?.lastCompletedAt == nil)
        }
        statistics = .loaded(stale ? summary.withCoverage(.stale) : summary)
    }

    private func applyStatisticsHistory(_ update: StatisticsUpdate) {
        guard update.revision > statisticsLastUpdateRevision else { return }
        statisticsLastUpdateRevision = update.revision
        for (accountID, result) in update.history {
            switch result {
            case .success(let progress):
                statisticsHistoryProgress[accountID] = progress
                if statisticsHistoryFailures[accountID]?.operation
                    == .loadStatistics
                {
                    statisticsHistoryFailures[accountID] = nil
                    statisticsHistoryFailedAccounts.remove(accountID)
                }
            case .failure(let error):
                let failure = AppFailure(
                    operation: .loadStatistics, serviceError: .statistics(error)
                )
                if statisticsHistoryFailures[accountID] != failure {
                    statisticsHistoryFailures[accountID] = failure
                    statisticsHistoryFailedAccounts.insert(accountID)
                    Task {
                        await diagnostics.record(
                            .failed(
                                .loadStatistics, category: .sync,
                                failureCode: failure.diagnosticFailureCode))
                    }
                }
            }
        }
    }

    private func receiveStatisticsUpdate(_ update: StatisticsUpdate, id: UUID)
        async
    {
        guard statisticsObservationID == id, !Task.isCancelled else { return }
        applyStatisticsHistory(update)
        guard update.presentationRevision > statisticsLastPresentationRevision
        else { return }
        if let pending = statisticsPendingUpdate,
            pending.revision > update.revision
        {
            return
        }
        statisticsPendingUpdate = update
        guard statisticsLoadingGeneration == nil else { return }
        switch update.presentation {
        case .unprepared: return
        case .invalidated:
            cancelStatisticsDelivery()
            await loadStatistics()
        case .committed:
            await deliverStatisticsUpdate(update, id: id)
        case .live:
            if let deadline = statisticsDeliverySchedule.deadline(
                at: statisticsNow())
            {
                guard statisticsDeliveryTask == nil else { return }
                let deliveryID = UUID()
                statisticsDeliveryID = deliveryID
                let sleep = statisticsSleepUntil
                statisticsDeliveryTask = Task { [weak self] in
                    do { try await sleep(deadline) } catch { return }
                    guard let self, !Task.isCancelled,
                        self.statisticsObservationID == id,
                        self.statisticsDeliveryID == deliveryID,
                        self.statisticsLoadingGeneration == nil,
                        let pending = self.statisticsPendingUpdate
                    else { return }
                    await self.deliverStatisticsUpdate(pending, id: id)
                }
            } else {
                await deliverStatisticsUpdate(update, id: id)
            }
        }
    }

    private func deliverStatisticsUpdate(_ update: StatisticsUpdate, id: UUID)
        async
    {
        guard statisticsObservationID == id, statisticsLoadingGeneration == nil,
            update.presentationRevision > statisticsLastPresentationRevision,
            let query = statisticsObservationQuery
        else { return }
        let value: StatisticsPresentation
        switch update.presentation {
        case .live(let presentation):
            value = presentation
            statisticsDeliverySchedule.didDeliver(at: statisticsNow())
        case .committed(let presentation):
            value = presentation
            statisticsDeliverySchedule = StatisticsLiveDeliverySchedule()
        case .unprepared, .invalidated: return
        }
        cancelStatisticsDelivery()
        statisticsPendingUpdate = nil
        statisticsLastPresentationRevision = update.presentationRevision
        applyStatisticsPresentation(value, query: query)
        await service.acknowledgeStatisticsUpdate(
            id: id, revision: update.presentationRevision)
    }

    private func cancelStatisticsDelivery() {
        statisticsDeliveryTask?.cancel()
        statisticsDeliveryTask = nil
        statisticsDeliveryID = nil
    }

    @discardableResult
    func startStatisticsLiveUpdates(query: StatisticsQuery? = nil) async
        -> UUID?
    {
        guard !Task.isCancelled else { return nil }
        let effectiveQuery =
            query ?? statisticsQuery ?? StatisticsQuery(accountID: account?.id)
        let previousID = statisticsObservationID
        let previousTask = statisticsLiveTask
        statisticsLiveTask = nil
        // A load may restart observation from inside the old consumer task.
        // Cancel it after registration so cancellation cannot reject its successor.
        defer { previousTask?.cancel() }
        if statisticsObservationQuery != effectiveQuery {
            statistics = .loading
            statisticsExploration = .loading
            statisticsLiveSlice = nil
        }
        statisticsQuery = effectiveQuery
        cancelStatisticsDelivery()
        statisticsPendingUpdate = nil
        statisticsLastUpdateRevision = 0
        statisticsLastPresentationRevision = 0
        statisticsDeliverySchedule = StatisticsLiveDeliverySchedule()
        statisticsUpdatesEnabled = true
        statisticsObservationQuery = effectiveQuery
        statisticsObservationAccounts = Set(accounts.map(\.id))
        let id = UUID()
        statisticsObservationID = id
        if let previousID {
            await service.stopStatisticsUpdates(id: previousID)
        }
        let stream = await service.statisticsUpdates(
            id: id, query: effectiveQuery, accountIDs: accounts.map(\.id))
        guard statisticsObservationID == id, !Task.isCancelled else {
            await service.stopStatisticsUpdates(id: id)
            if statisticsObservationID == id { stopStatisticsLiveUpdates() }
            return nil
        }
        statisticsLiveTask = Task { [weak self] in
            for await update in stream {
                guard let self else { return }
                await self.receiveStatisticsUpdate(update, id: id)
            }
        }
        return id
    }

    func stopStatisticsLiveUpdates() {
        let id = statisticsObservationID
        statisticsObservationID = nil
        statisticsObservationQuery = nil
        statisticsObservationAccounts = []
        statisticsUpdatesEnabled = false
        statisticsLoadingGeneration = nil
        statisticsLiveTask?.cancel()
        statisticsLiveTask = nil
        cancelStatisticsDelivery()
        statisticsPendingUpdate = nil
        statisticsLiveSlice = nil
        if let id { Task { await service.stopStatisticsUpdates(id: id) } }
    }

    func refreshStatisticsHistory(
        force: Bool,
        targetAccountID: AccountID? = nil
    ) async {
        statisticsHistoryFailure = nil
        let selected = targetAccountID ?? statisticsQuery?.accountID
        for target in accounts where selected == nil || selected == target.id {
            do {
                statisticsHistoryProgress[target.id] =
                    try await service.importStatisticsHistory(
                        for: target, force: force
                    )
                statisticsHistoryFailedAccounts.remove(target.id)
                statisticsHistoryFailures[target.id] = nil
            } catch let error {
                statisticsHistoryFailedAccounts.insert(target.id)
                let failure = AppFailure(
                    operation: .importStatisticsHistory, serviceError: error)
                statisticsHistoryFailure = failure
                statisticsHistoryFailures[target.id] = failure
                await diagnostics.record(
                    .failed(
                        .importStatisticsHistory, category: .sync,
                        failureCode: failure.diagnosticFailureCode))
            }
        }
        await loadStatistics()
    }

    func exportStatistics(
        for account: ServerAccount,
        query: StatisticsQuery
    ) async -> Data? {
        statisticsArchiveFailure = nil
        do {
            return try await service.exportStatistics(
                for: account, query: query
            )
        } catch let error {
            let diagnosticFailure = AppFailure(
                operation: .exportStatistics, serviceError: error)
            await diagnostics.record(
                .failed(
                    .exportStatistics, category: .sync,
                    failureCode: diagnosticFailure.diagnosticFailureCode,
                    listeningSegmentFailure: diagnosticFailure
                        .listeningSegmentFailure))
            statisticsArchiveFailure = AppFailure(
                operation: .exportStatistics, serviceError: error
            )
            return nil
        }
    }

    func reportStatisticsImportFileFailure() {
        statisticsArchiveFailure = AppFailure(
            .loadStatistics, .localStorageUnavailable
        )
    }

    @discardableResult
    func importStatistics(
        _ data: Data,
        for account: ServerAccount
    ) async -> Bool {
        statisticsArchiveFailure = nil
        do {
            try await service.importStatistics(data, for: account)
            await loadStatistics()
            await synchronizeStatisticsMutationToPrivateCloud()
            return true
        } catch let error {
            let diagnosticFailure = AppFailure(
                operation: .importStatistics, serviceError: error)
            await diagnostics.record(
                .failed(
                    .importStatistics, category: .sync,
                    failureCode: diagnosticFailure.diagnosticFailureCode,
                    listeningSegmentFailure: diagnosticFailure
                        .listeningSegmentFailure))
            statisticsArchiveFailure = AppFailure(
                operation: .importStatistics, serviceError: error
            )
            return false
        }
    }

    @discardableResult
    func resetStatistics(query: StatisticsQuery) async -> Bool {
        statisticsArchiveFailure = nil
        do {
            try await service.resetStatistics(query: query)
            await loadStatistics()
            await synchronizeStatisticsMutationToPrivateCloud()
            return true
        } catch let error {
            let diagnosticFailure = AppFailure(
                operation: .resetStatistics, serviceError: error)
            await diagnostics.record(
                .failed(
                    .resetStatistics, category: .sync,
                    failureCode: diagnosticFailure.diagnosticFailureCode,
                    listeningSegmentFailure: diagnosticFailure
                        .listeningSegmentFailure))
            statisticsArchiveFailure = AppFailure(
                operation: .resetStatistics, serviceError: error
            )
            return false
        }
    }

    private func synchronizeStatisticsMutationToPrivateCloud() async {
        if let current = privateCloudSyncTask {
            await current.value
        }
        await synchronizePrivateCloud()
        if case .failed(let failure) = privateCloudState {
            statisticsArchiveFailure = failure
        }
    }

    func capturePrivateCloudBackup() async throws -> Data {
        try await service.capturePrivateCloudBackup()
    }

    func previewPrivateCloudRestore(_ data: Data) async throws
        -> AppCloudRestoreReview
    {
        try await service.previewPrivateCloudRestore(data)
    }

    func verifyPendingPrivateCloudRestore() async throws
        -> AppCloudRestoreResult
    {
        let result = try await service.verifyPendingPrivateCloudRestore()
        await refreshCloudDataDeletionAvailability()
        return result
    }

    func replacePrivateCloudRestore(_ review: AppCloudRestoreReview)
        async throws -> AppCloudRestoreResult
    {
        guard !isResettingLocalData, privateCloudDataClearState != .clearing
        else {
            throw AppCloudRestoreFailure.unavailable
        }
        let inFlight = privateCloudSyncTask
        privateCloudSyncGeneration &+= 1
        inFlight?.cancel()
        do {
            let result = try await service.replacePrivateCloudRestore(review)
            await finishPrivateCloudRestore(inFlight)
            return result
        } catch {
            await finishPrivateCloudRestore(inFlight)
            throw error
        }
    }

    func checkForRestoreFromAnotherDevice() async throws -> Bool {
        try await service.checkForRestoreFromAnotherDevice()
    }

    func adoptRestoreFromAnotherDevice() async throws -> AppCloudRestoreResult {
        guard !isResettingLocalData, privateCloudDataClearState != .clearing
        else {
            throw AppCloudRestoreFailure.unavailable
        }
        let inFlight = privateCloudSyncTask
        privateCloudSyncGeneration &+= 1
        inFlight?.cancel()
        do {
            let result = try await service.adoptRestoreFromAnotherDevice()
            await finishPrivateCloudRestore(inFlight)
            return result
        } catch {
            await finishPrivateCloudRestore(inFlight)
            throw error
        }
    }

    private func refreshCloudDataDeletionAvailability() async {
        cloudDataDeletionAvailability =
            await service.privateCloudDataDeletionAvailability()
    }

    private func finishPrivateCloudRestore(_ inFlight: Task<Void, Never>?) async
    {
        await inFlight?.value
        privateCloudSyncTask = nil
        canCancelPrivateCloudSynchronization = false
        privateCloudSyncEnabled = await service.isPrivateCloudSyncEnabled()
        await refreshCloudDataDeletionAvailability()
        if !privateCloudSyncEnabled {
            pendingCloudServerConfigurationChanges.removeAll()
            pendingCloudConfigurationConflict = nil
        }
        privateCloudState = privateCloudSyncEnabled ? .idle : .disabled
    }

    func synchronizePrivateCloud() async {
        guard privateCloudSyncAvailable,
            privateCloudSyncEnabled,
            privateCloudSyncTask == nil
        else {
            return
        }
        guard let task = beginPrivateCloudSynchronization() else {
            return
        }
        await task.value
    }

    func shouldPresentCloudStorageUpgradeNotice(
        now: Date = .now
    ) -> Bool {
        cloudStorageUpgradeNoticePending
            && (cloudStorageNoticeReminderAfter.map { now >= $0 } ?? true)
    }

    func cloudStorageUpgradeNoticeDiagnostic(
        now: Date = .now
    ) -> CloudStorageUpgradeNoticeDiagnostic {
        guard cloudStorageUpgradeNoticePending else {
            return CloudStorageUpgradeNotice.hasConfirmedRetirement(
                in: cloudStorageNoticeDefaults) ? .confirmed : .notNeeded
        }
        guard let deadline = cloudStorageNoticeReminderAfter else {
            return .pending
        }
        return shouldPresentCloudStorageUpgradeNotice(now: now)
            ? .snoozeExpired(at: deadline) : .snoozed(until: deadline)
    }

    func deferCloudStorageUpgradeNotice(now: Date = .now) {
        guard cloudStorageUpgradeNoticePending else { return }
        let remindAfter = now.addingTimeInterval(24 * 60 * 60)
        cloudStorageNoticeReminderAfter = remindAfter
        cloudStorageNoticeDefaults.set(
            remindAfter, forKey: Self.cloudStorageNoticeReminderKey)
    }

    func acknowledgeCloudStorageUpgradeNotice() {
        CloudStorageUpgradeNotice.confirmCanonicalRetirement(
            in: cloudStorageNoticeDefaults)
        cloudStorageUpgradeNoticePending = false
        cloudStorageNoticeReminderAfter = nil
        cloudStorageNoticeDefaults.removeObject(
            forKey: Self.cloudStorageNoticeReminderKey)
    }

    func cancelPrivateCloudSynchronization() async {
        guard let task = privateCloudSyncTask else {
            return
        }
        guard canCancelPrivateCloudSynchronization else {
            // A timed-out callback still owns local state until it drains.
            await service.waitForPrivateCloudSynchronizationDrain()
            await task.value
            return
        }
        privateCloudSyncGeneration &+= 1
        canCancelPrivateCloudSynchronization = false
        privateCloudState = .cancelling
        task.cancel()
        await service.cancelPrivateCloudSynchronization()
        await task.value
        privateCloudSyncTask = nil
        privateCloudState = privateCloudSyncEnabled ? .cancelled : .disabled
    }

    private func schedulePrivateCloudSyncAfterLaunch() {
        guard privateCloudSyncAvailable,
            privateCloudSyncEnabled,
            privateCloudSyncTask == nil
        else {
            return
        }
        _ = beginPrivateCloudSynchronization()
    }

    private func beginPrivateCloudSynchronization() -> Task<Void, Never>? {
        guard privateCloudSyncTask == nil, !isResolvingCloudAccountSelection,
            privateCloudDataClearState != .clearing
        else {
            return nil
        }
        privateCloudSyncGeneration &+= 1
        let generation = privateCloudSyncGeneration
        privateCloudState = .syncing
        if case .signedOut = phase, accounts.isEmpty {
            cloudAccountRestoreState = .synchronizing
        }
        canCancelPrivateCloudSynchronization = true
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let shouldReloadStatistics =
                await performPrivateCloudSynchronization(
                    generation: generation
                )
            guard privateCloudSyncGeneration == generation else {
                return
            }
            privateCloudSyncTask = nil
            canCancelPrivateCloudSynchronization = false
            if shouldReloadStatistics {
                await loadStatistics()
            }
        }
        privateCloudSyncTask = task
        return task
    }

    private func performPrivateCloudSynchronization(
        generation: UInt64
    ) async -> Bool {
        do {
            let changes = try await service.synchronizePrivateCloud()
            let configurationConflict =
                await service.pendingPrivateCloudConfigurationConflict()
            guard privateCloudSyncGeneration == generation,
                !Task.isCancelled
            else {
                return false
            }
            let selection = try await service.accountSelection()
            let synchronizedAccounts = selection.accounts
            let active = selection.activeAccount
            guard privateCloudSyncGeneration == generation,
                !Task.isCancelled
            else {
                return false
            }
            cloudStorageUpgradeNoticePending =
                CloudStorageUpgradeNotice.isPending(
                    in: cloudStorageNoticeDefaults)
            queueCloudServerConfigurationChanges(changes)
            pendingCloudConfigurationConflict = configurationConflict
            accounts = synchronizedAccounts
            if !pendingCloudServerConfigurationChanges.isEmpty {
                cloudAccountRestoreState = .awaitingSelection
            } else if let pending = synchronizedAccounts.first(where: {
                $0.connectionState == .reauthenticationRequired
            }) {
                cloudAccountRestoreState = .awaitingCredentials(pending.id)
            } else if case .signedOut = phase, synchronizedAccounts.isEmpty {
                cloudAccountRestoreState = .noAccounts
            } else {
                cloudAccountRestoreState = .idle
            }
            if let active {
                account = active
            }
            playback.reloadSyncedPreferences()
            downloads.reloadSyncedPreferences()
            privateCloudState = .idle
            canCancelPrivateCloudSynchronization = false
            operationObserver?(.privateCloudSynchronizationCompleted)
            return true
        } catch let error {
            guard privateCloudSyncGeneration == generation,
                !Task.isCancelled
            else {
                return false
            }
            if case .privateCloud(let failure) = error,
                failure.operation == .applyFetchedChanges
            {
                let presentation = AppFailure(
                    operation: .privateCloudSync,
                    serviceError: error
                )
                privateCloudState = .stopping(presentation)
                canCancelPrivateCloudSynchronization = false
                await service.waitForPrivateCloudSynchronizationDrain()
                guard privateCloudSyncGeneration == generation else {
                    return false
                }
                privateCloudState = .failed(presentation)
                return false
            }
            if case .privateCloud(let failure) = error,
                failure.cause == .cancelled
            {
                privateCloudState = .cancelled
                return false
            }
            privateCloudState = .failed(
                AppFailure(
                    operation: .privateCloudSync,
                    serviceError: error
                )
            )
            if case .signedOut = phase, accounts.isEmpty {
                cloudAccountRestoreState = .failed(
                    AppFailure(
                        operation: .privateCloudSync,
                        serviceError: error
                    )
                )
            }
            return false
        }
    }

    var pendingRestoredAccount: ServerAccount? {
        accounts.first {
            $0.connectionState == .reauthenticationRequired
        }
    }

    @discardableResult
    func authenticatePendingRestoredAccount(password: String) async -> Bool {
        guard !password.isEmpty, let pending = pendingRestoredAccount,
            !loginStatus.isSubmitting
        else { return false }
        loginStatus = .submitting(.signingIn)
        do {
            let authenticated = try await service.authenticateRestoredAccount(
                pending,
                password: password
            )
            account = authenticated
            accounts.removeAll { $0.id == authenticated.id }
            accounts.append(authenticated)
            accounts.sort(by: Self.sortAccounts)
            phase = .signedIn
            cloudAccountRestoreState = .idle
            loginStatus = .idle
            await downloads.start(accounts: [authenticated])
            await loadLibraries()
            await loadStatistics()
            Task {
                await self.refreshStatisticsHistory(
                    force: false, targetAccountID: authenticated.id
                )
            }
            startLiveUpdates(for: authenticated)
            return true
        } catch let error {
            loginStatus = .failed(
                AppFailure(operation: .reauthenticate, serviceError: error)
            )
            return false
        }
    }

    func resolveCloudServerConfigurationChange(
        _ change: CloudServerConfigurationChange,
        accept: Bool
    ) async {
        privateCloudState = .syncing
        do {
            try await service.resolvePrivateCloudServerConfigurationChange(
                accountID: change.id,
                accept: accept
            )
            pendingCloudServerConfigurationChanges.removeAll {
                $0.id == change.id
            }
            privateCloudState = .idle
            guard accept else {
                return
            }
            await stopLiveUpdatesAndWait()
            hasStarted = false
            phase = .launching
            launchStage = initialLaunchStage
            await start()
        } catch let error {
            privateCloudState = .failed(
                AppFailure(
                    operation: .privateCloudSync,
                    serviceError: error
                )
            )
        }
    }

    func resolveCloudServerConfigurationSelection(
        _ selected: CloudServerConfigurationChange
    ) async -> AppFailure? {
        guard !isResolvingCloudAccountSelection else {
            return AppFailure(
                operation: .privateCloudSync,
                serviceError: .privateCloud(
                    PrivateCloudSyncFailure(
                        operation: .resolveServerConfiguration,
                        cause: .accountSelectionInProgress)))
        }
        isResolvingCloudAccountSelection = true
        defer { isResolvingCloudAccountSelection = false }
        await cancelPrivateCloudSynchronization()
        guard pendingCloudServerConfigurationChanges.contains(selected) else {
            return AppFailure(
                operation: .privateCloudSync,
                serviceError: .privateCloud(
                    PrivateCloudSyncFailure(
                        operation: .resolveServerConfiguration,
                        cause: .accountSelectionChanged)))
        }
        let candidates = pendingCloudServerConfigurationChanges
        privateCloudState = .syncing
        do {
            let otherAccounts = candidates.filter { $0.id != selected.id }
            if !otherAccounts.isEmpty {
                try await service.deferPrivateCloudServerConfigurationChanges(
                    otherAccounts)
            }
            try await service.resolvePrivateCloudServerConfigurationSelection(
                selected.incoming
            )
            pendingCloudServerConfigurationChanges.removeAll()
            let restored =
                try await service
                .authenticateRestoredAccountUsingSynchronizedCredential(
                    selected.incoming
                )
            cloudAccountRestoreState =
                restored == nil
                ? .awaitingCredentials(selected.id) : .idle
            privateCloudState = .idle
            await stopLiveUpdatesAndWait()
            hasStarted = false
            phase = .launching
            launchStage = initialLaunchStage
            await start()
            return nil
        } catch let error {
            let failure = AppFailure(
                operation: .privateCloudSync,
                serviceError: error
            )
            if case .privateCloud(let cloudFailure) = failure.cause,
                cloudFailure.selectionCommitted
            {
                pendingCloudServerConfigurationChanges.removeAll()
                cloudAccountRestoreState = .awaitingCredentials(selected.id)
            }
            privateCloudState = .failed(failure)
            return failure
        }
    }

    var cloudAccountConfigurationOptions: [CloudAccountConfigurationOption] {
        var options: [CloudAccountConfigurationOption] = []
        let localAccounts = accounts.sorted {
            if ($0.id == account?.id) != ($1.id == account?.id) {
                return $0.id == account?.id
            }
            return Self.sortAccounts($0, $1)
        }
        for local in localAccounts {
            if !options.contains(where: {
                $0.account.hasSameCloudConfiguration(as: local)
            }) {
                options.append(.current(local))
            }
        }
        for change in pendingCloudServerConfigurationChanges {
            if !options.contains(where: {
                $0.account.hasSameCloudConfiguration(as: change.incoming)
            }) {
                options.append(.iCloud(change))
            }
        }
        return options
    }

    func resolveCloudAccountConfigurationOption(
        _ option: CloudAccountConfigurationOption
    ) async -> AppFailure? {
        switch option {
        case .iCloud(let change):
            return await resolveCloudServerConfigurationSelection(change)
        case .current(let current):
            guard !isResolvingCloudAccountSelection else {
                return AppFailure(
                    operation: .privateCloudSync,
                    serviceError: .privateCloud(
                        PrivateCloudSyncFailure(
                            operation: .resolveServerConfiguration,
                            cause: .accountSelectionInProgress)))
            }
            isResolvingCloudAccountSelection = true
            defer { isResolvingCloudAccountSelection = false }
            await cancelPrivateCloudSynchronization()
            do throws(AppServiceError) {
                let latest = try await service.accountSelection()
                accounts = latest.accounts
                account = latest.activeAccount
                guard
                    let local = latest.accounts.first(where: {
                        $0.hasSameCloudConfiguration(as: current)
                    })
                else {
                    throw AppServiceError.privateCloud(
                        PrivateCloudSyncFailure(
                            operation: .resolveServerConfiguration,
                            cause: .accountSelectionChanged))
                }
                // Resolve this account by publishing the explicit device choice;
                // other cloud accounts are deferred by snapshot, never ignored
                // permanently or deleted from either device or cloud.
                let others = pendingCloudServerConfigurationChanges.filter {
                    $0.id != current.id
                }
                if !others.isEmpty {
                    try await service
                        .deferPrivateCloudServerConfigurationChanges(others)
                }
                try await service.forcePushPrivateCloudServerConfiguration(
                    local)
                pendingCloudServerConfigurationChanges.removeAll()
                cloudAccountRestoreState =
                    local.connectionState == .reauthenticationRequired
                    ? .awaitingCredentials(local.id) : .idle
                privateCloudState = .idle
                return nil
            } catch {
                let failure = AppFailure(
                    operation: .privateCloudSync, serviceError: error)
                if case .privateCloud(let cloudFailure) = failure.cause,
                    cloudFailure.selectionCommitted
                {
                    pendingCloudServerConfigurationChanges.removeAll()
                    cloudAccountRestoreState = .idle
                }
                privateCloudState = .failed(failure)
                return failure
            }
        }
    }

    func deferCloudAccountSelection() async -> AppFailure? {
        guard !isResolvingCloudAccountSelection else {
            return AppFailure(
                operation: .privateCloudSync,
                serviceError: .privateCloud(
                    PrivateCloudSyncFailure(
                        operation: .deferServerConfiguration,
                        cause: .accountSelectionInProgress)))
        }
        isResolvingCloudAccountSelection = true
        defer { isResolvingCloudAccountSelection = false }
        await cancelPrivateCloudSynchronization()
        do {
            try await service.deferPrivateCloudServerConfigurationChanges(
                pendingCloudServerConfigurationChanges)
            cloudAccountSelectionDeferred = true
            return nil
        } catch {
            let failure = AppFailure(
                operation: .privateCloudSync, serviceError: error)
            privateCloudState = .failed(failure)
            return failure
        }
    }

    func resolveCloudConfigurationConflict(
        _ resolution: CloudConfigurationConflictResolution
    ) async -> AppFailure? {
        privateCloudState = .syncing
        do {
            try await service.resolvePrivateCloudConfigurationConflict(
                resolution
            )
            pendingCloudConfigurationConflict = nil
            playback.reloadSyncedPreferences()
            downloads.reloadSyncedPreferences()
            privateCloudState = .idle
            return nil
        } catch let error {
            pendingCloudConfigurationConflict =
                await service.pendingPrivateCloudConfigurationConflict()
            let failure = AppFailure(
                operation: .privateCloudSync,
                serviceError: error
            )
            privateCloudState = .failed(failure)
            return failure
        }
    }

    private func queueCloudServerConfigurationChanges(
        _ changes: [CloudServerConfigurationChange]
    ) {
        // The service returns the complete durable pending snapshot. Merging
        // would retain decisions that a completed import already consumed.
        pendingCloudServerConfigurationChanges = changes
        if !changes.isEmpty { cloudAccountSelectionDeferred = false }
    }

    func setPrivateCloudSyncEnabled(
        _ enabled: Bool,
        deleteCloudData: Bool = false
    ) async {
        guard privateCloudDataClearState != .clearing else { return }
        if enabled {
            privateCloudDataClearState = .idle
        }
        guard privateCloudSyncAvailable else {
            privateCloudSyncEnabled = false
            pendingCloudServerConfigurationChanges.removeAll()
            pendingCloudConfigurationConflict = nil
            privateCloudState = .disabled
            return
        }
        if deleteCloudData {
            await refreshCloudDataDeletionAvailability()
            guard cloudDataDeletionAvailability == .available else { return }
        }
        privateCloudState = .syncing
        do {
            try await service.setPrivateCloudSyncEnabled(
                enabled,
                deleteCloudData: deleteCloudData
            )
            privateCloudSyncEnabled = enabled
            if !enabled {
                pendingCloudServerConfigurationChanges.removeAll()
                pendingCloudConfigurationConflict = nil
            }
            privateCloudState = enabled ? .idle : .disabled
        } catch let error {
            privateCloudSyncEnabled = await service.isPrivateCloudSyncEnabled()
            await refreshCloudDataDeletionAvailability()
            privateCloudState = .failed(
                AppFailure(
                    operation: .privateCloudSync,
                    serviceError: error
                )
            )
        }
    }

    func clearPrivateCloudData() async {
        guard privateCloudDataClearState != .clearing, !isResettingLocalData
        else { return }
        privateCloudDataClearState = .clearing
        await refreshCloudDataDeletionAvailability()
        guard cloudDataDeletionAvailability == .available else {
            privateCloudDataClearState = .idle
            return
        }
        await cancelPrivateCloudSynchronization()
        do {
            try await service.setPrivateCloudSyncEnabled(
                false, deleteCloudData: true
            )
            pendingCloudServerConfigurationChanges.removeAll()
            pendingCloudConfigurationConflict = nil
            privateCloudSyncEnabled = false
            privateCloudState = .disabled
            privateCloudDataClearState = .cleared
        } catch {
            privateCloudSyncEnabled = await service.isPrivateCloudSyncEnabled()
            await refreshCloudDataDeletionAvailability()
            let failure = AppFailure(
                operation: .privateCloudSync, serviceError: error
            )
            privateCloudState = .failed(failure)
            privateCloudDataClearState = .failed(failure)
        }
    }

    func resetLocalData() async {
        guard !isResettingLocalData, !loginStatus.isSubmitting else {
            return
        }
        isResettingLocalData = true
        localDataResetFailure = nil
        await diagnostics.record(
            .started(.resetAppData, category: .app)
        )

        await cancelPrivateCloudSynchronization()
        do {
            if privateCloudSyncAvailable, privateCloudSyncEnabled {
                try await service.setPrivateCloudSyncEnabled(
                    false,
                    deleteCloudData: false
                )
                privateCloudSyncEnabled = false
                privateCloudState = .disabled
            }
            await invalidatePlaybackStarts()
            await stopLiveUpdatesAndWait()
            await playback.stop()
            for account in accounts {
                await transcription.cancelAndWait(for: account.id)
            }
            await cancelSeriesDownloads()
            guard await downloads.removeAllForLocalDataReset() else {
                let failure = AppFailure(
                    operation: .resetAppData,
                    serviceError: .localDataReset(.downloads)
                )
                localDataResetFailure = failure
                await diagnostics.record(
                    .failed(
                        .resetAppData,
                        category: .app,
                        failureCode: failure.diagnosticFailureCode
                    )
                )
                isResettingLocalData = false
                return
            }
            try await service.resetLocalData()
            let coverFailure: BookCoverCacheResetFailure?
            do {
                try await resetBookCovers()
                coverFailure = nil
            } catch {
                coverFailure = error
            }
            clearLocalPreferences()
            accounts.removeAll()
            account = nil
            resetBrowsingResourcesForAccountChange()
            statistics = .idle
            accountActionStatus = .idle
            loginStatus = .idle
            privateCloudSyncEnabled = false
            privateCloudState = .disabled
            cloudAccountRestoreState = .idle
            pendingCloudServerConfigurationChanges.removeAll()
            pendingCloudConfigurationConflict = nil
            phase = .signedOut
            if let coverFailure {
                let failure = AppFailure(
                    operation: .resetAppData,
                    serviceError: .localDataReset(.bookCovers(coverFailure))
                )
                localDataResetFailure = failure
                await diagnostics.record(
                    .failed(
                        .resetAppData,
                        category: .app,
                        failureCode: failure.diagnosticFailureCode
                    )
                )
            } else {
                await diagnostics.record(
                    .completed(.resetAppData, category: .app)
                )
            }
        } catch let error {
            let failure = AppFailure(
                operation: .resetAppData,
                serviceError: error
            )
            localDataResetFailure = failure
            await diagnostics.record(
                .failed(
                    .resetAppData,
                    category: .app,
                    failureCode: failure.diagnosticFailureCode
                )
            )
        }
        isResettingLocalData = false
    }

    private func clearLocalPreferences() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("bleat.") || key == AppPreferenceKey.colourScheme {
            defaults.removeObject(forKey: key)
        }
        // The cloud database is deliberately retained. Keep synchronization
        // off after reset so it cannot immediately restore the erased local
        // state; the user can explicitly re-enable it in Settings later.
        defaults.set(false, forKey: "bleat.cloudKit.enabled.v1")
        ColourSchemeStore.shared.value = .defaultValue
        setRemoteTelemetryEnabled(false)
    }

    @discardableResult
    func removeAccount(
        _ accountToRemove: ServerAccount? = nil,
        scope: AccountRemovalScope = .thisDevice,
        statistics statisticsDisposition:
            AccountStatisticsDisposition = .keep
    ) async -> Bool {
        guard let account = accountToRemove ?? self.account else {
            accountActionStatus = .failed(
                AppFailure(.removeAccount, .authenticationRequired)
            )
            return false
        }
        guard accountActionStatus != .removing else {
            return false
        }
        accountActionStatus = .removing
        cancelPendingSelectionResume()
        if failedPlaybackRetryRequest?.account.id == account.id {
            failedPlaybackRetryRequest = nil
        }
        await invalidatePlaybackStarts()
        let removingBrowsingAccount = account.id == self.account?.id
        await service.suspendStatisticsHistoryImport(for: account.id)
        seriesDownloadBlockedAccounts.insert(account.id)
        if removingBrowsingAccount {
            await stopLiveUpdatesAndWait()
        } else {
            await service.stopLiveUpdates(for: account.id)
        }
        await diagnostics.record(
            .started(.removeAccount, category: .auth)
        )
        await transcription.cancelAndWait(for: account.id)
        await cancelSeriesDownloads(for: account.id)
        if playback.accountID == account.id {
            await playback.stop()
        }

        do {
            let artworkAccountIDs =
                try await service.artworkAccountIDsForRemoval(
                    of: account.id)
            let deleteStatistics = statisticsDisposition == .delete
            if scope == .allDevices {
                try await service.deletePrivateCloudAccount(
                    account.id,
                    includeStatistics: deleteStatistics
                )
            }
            switch scope {
            case .thisDevice:
                try await service.removeAccountFromThisDevice(
                    account,
                    includeStatistics: deleteStatistics
                )
            case .allDevices:
                try await service.removeAccount(account)
            }
            if deleteStatistics {
                try await service.removeStatistics(accountID: account.id)
            }
            await downloads.removeAll(for: account.id)
            playback.removeLocalData(for: account.id)
            for artworkAccountID in artworkAccountIDs {
                await removeBookCovers(artworkAccountID)
            }
            playbackPositionStore.clearLastPlaying(accountID: account.id)
            accounts.removeAll { $0.id == account.id }
            pendingLocalSessionSyncAccounts[account.id] = nil
            if removingBrowsingAccount {
                self.account = accounts.first
                resetBrowsingResourcesForAccountChange()
            }
            accountActionStatus = .idle
            loginStatus = .idle
            if removingBrowsingAccount {
                if let replacement = self.account {
                    try await service.activateAccount(replacement)
                    phase = .signedIn
                    await downloads.start(accounts: [replacement])
                    await loadLibraries()
                    startLiveUpdates(for: replacement)
                } else {
                    phase = .signedOut
                }
            }
            await diagnostics.record(
                .completed(
                    .removeAccount,
                    category: .auth,
                    count: accounts.count
                )
            )
            seriesDownloadBlockedAccounts.remove(account.id)
            return true
        } catch let error {
            await service.resumeStatisticsHistoryImport(for: account.id)
            let failure = AppFailure(
                operation: .removeAccount, serviceError: error)
            accountActionStatus = .failed(
                failure
            )
            if removingBrowsingAccount, let account = self.account {
                startLiveUpdates(for: account)
            }
            await diagnostics.record(
                .failed(
                    .removeAccount,
                    category: .auth,
                    failureCode: failure.diagnosticFailureCode,
                    listeningSegmentFailure: failure.listeningSegmentFailure
                )
            )
            seriesDownloadBlockedAccounts.remove(account.id)
            return false
        }
    }

    private func startNetworkPathUpdates() {
        guard networkPathUpdatesTask == nil else {
            return
        }
        networkPathUpdatesTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let updates = await service.networkPathUpdates()
            operationObserver?(.networkPathObserverStarted)
            for await state in updates {
                guard !Task.isCancelled else {
                    return
                }
                defer { operationObserver?(.networkPathStateApplied(state)) }
                let previousState = networkPathState
                networkPathState = state
                playback.artworkNetworkAvailable =
                    state.availability != .unavailable
                operationObserver?(.networkPathApplied)
                switch state.change(from: previousState) {
                case .duplicatePath, .qualityOnly: continue
                default: break
                }
                downloads.updateNetworkPathState(state)
                schedulePendingLocalSessionSync(for: accounts)
                scheduleDownloadRecovery(for: accounts)
                await refreshAccountsAfterNetworkChange()
                guard let account else {
                    continue
                }
                if state.allowsRealtimeUpdates,
                    !previousState.allowsRealtimeUpdates
                {
                    startLiveUpdates(for: account)
                    scheduleLiveRefresh(
                        libraryChanged: true,
                        itemIDs: []
                    )
                } else if !state.allowsRealtimeUpdates,
                    previousState.allowsRealtimeUpdates
                {
                    await stopLiveUpdatesAndWait()
                }
                if state.isConstrained {
                    liveUpdateConnectionState =
                        .suspendedForLowDataMode
                } else if !state.allowsRealtimeUpdates {
                    liveUpdateConnectionState = .disconnected
                }
            }
        }
    }

    private func refreshAccountsAfterNetworkChange() async {
        guard let refreshed = try? await service.accounts() else {
            return
        }
        accounts = refreshed.sorted(by: Self.sortAccounts)
        guard let account,
            let replacement = refreshed.first(where: { $0.id == account.id })
        else {
            return
        }
        self.account = replacement
    }

    private func schedulePendingLocalSessionSync(
        for accounts: [ServerAccount]
    ) {
        for account in accounts {
            pendingLocalSessionSyncAccounts[account.id] = account
        }
        schedulePendingLocalSessionSyncWork()
    }

    private func schedulePendingLocalSessionSync(
        for account: ServerAccount
    ) {
        pendingLocalSessionSyncAccounts[account.id] = account
        schedulePendingLocalSessionSyncWork()
    }

    private func schedulePendingLocalSessionSyncWork() {
        guard localSessionSyncTask == nil else {
            return
        }
        localSessionSyncTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            while let next = pendingLocalSessionSyncAccounts.values.first {
                pendingLocalSessionSyncAccounts[next.id] = nil
                operationObserver?(.localSessionSyncStarted(next.id))
                await playback.syncPendingLocalSessions(for: next)
                operationObserver?(.localSessionSyncCompleted(next.id))
            }
            localSessionSyncTask = nil
            if !pendingLocalSessionSyncAccounts.isEmpty {
                schedulePendingLocalSessionSyncWork()
            }
        }
    }

    private func scheduleDownloadRecovery(for accounts: [ServerAccount]) {
        for account in accounts {
            pendingDownloadRecoveryAccounts[account.id] = account
        }
        scheduleDownloadRecoveryWork()
    }

    private func scheduleDownloadRecoveryWork() {
        guard downloadRecoveryTask == nil else {
            return
        }
        downloadRecoveryTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            while let next = pendingDownloadRecoveryAccounts.values.first {
                pendingDownloadRecoveryAccounts[next.id] = nil
                await downloads.recoverAfterNetworkChange(for: [next])
            }
            downloadRecoveryTask = nil
            if !pendingDownloadRecoveryAccounts.isEmpty {
                scheduleDownloadRecoveryWork()
            }
        }
    }

    private func resetSearch() {
        searchGeneration &+= 1
        searchQuery = ""
        searchResults = .idle
    }

    private func clearEntityBrowseFilter() {
        libraryCategoriesGeneration &+= 1
        libraryCategories = .idle
        libraryCategoriesRefreshState = .idle
        selectedLibraryCategory = nil
        guard libraryBrowseFilter.isEntityScoped else {
            return
        }
        libraryBrowseFilter =
            libraryBrowseMode == .title
            ? libraryProgressFilter.map(LibraryBrowseFilter.progress) ?? .all
            : .all
    }

    func setLiveUpdatesActive(_ active: Bool) {
        liveUpdatesAreActive = active
        if active, let account {
            startLiveUpdates(for: account)
            scheduleLiveRefresh(libraryChanged: true, itemIDs: [])
        } else {
            stopLiveUpdates()
        }
    }

    func refreshEndpointDiagnostics() async {
        guard let account else {
            endpointDiagnostics = nil
            return
        }
        endpointDiagnostics = await service.endpointDiagnostics(for: account)
    }

    private func startLiveUpdates(for account: ServerAccount) {
        startEndpointDiagnostics(for: account)
        guard liveUpdatesAreActive,
            networkPathState.allowsRealtimeUpdates
        else {
            if networkPathState.isConstrained {
                liveUpdateConnectionState = .suspendedForLowDataMode
            }
            return
        }
        liveUpdatesTask?.cancel()
        cancelLiveUpdateConnectionSpans()
        let accountID = account.id
        liveUpdatesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let updates = await service.liveUpdates(for: account)
            for await update in updates {
                guard !Task.isCancelled, liveUpdatesAreActive,
                    self.account?.id == accountID
                else {
                    return
                }
                defer { operationObserver?(.liveUpdateConsumed) }
                switch update {
                case .connection(let state):
                    liveUpdateConnectionState = state
                case .connectionAttempt(let attempt):
                    recordLiveUpdateConnectionAttempt(attempt)
                case .event(let event):
                    switch event {
                    case .libraryChanged:
                        scheduleLiveRefresh(libraryChanged: true, itemIDs: [])
                    case .itemsChanged(let change):
                        guard let selectedLibrary,
                            change.libraryIDs.contains(selectedLibrary.id)
                        else {
                            // Playback can belong to a different library from
                            // the current browser. Its cover still needs the
                            // server event, without reloading the other catalog.
                            if let itemID = playback.itemID,
                                change.itemIDs.contains(itemID)
                            {
                                await revalidateCoverArtwork(for: account)
                            }
                            continue
                        }
                        scheduleLiveRefresh(
                            libraryChanged: false,
                            itemIDs: change.itemIDs
                        )
                    case .playbackProgress(let progress):
                        bookFinishedStates[progress.itemID] =
                            progress.isFinished
                        if progress.isFinished {
                            removeFromContinueListening(progress.itemID)
                        }
                        // Local playback owns its position, including downloaded
                        // and paused playback. Server echoes must not fetch it.
                        if playback.isPrepared(
                            accountID: accountID, itemID: progress.itemID
                        ) {
                            applyLocalLiveProgress(progress, account: account)
                            continue
                        }
                        pendingLiveProgressItemIDs.insert(progress.itemID)
                        scheduleLiveRefresh(libraryChanged: false, itemIDs: [])
                    }
                }
            }
        }
    }

    private func recordLiveUpdateConnectionAttempt(
        _ attempt: AudiobookshelfLiveConnectionAttempt
    ) {
        switch attempt.phase {
        case .started:
            liveUpdateConnectionSpans.removeValue(forKey: attempt.id)?
                .end(.cancelled)
            liveUpdateConnectionSpans[attempt.id] =
                remoteTelemetryTracer.beginSpan(
                    operation: .liveUpdateConnection,
                    source: attempt.usage == .local
                        ? .localServer : .primaryServer,
                    retryBucket: attempt.retryBucket
                )
        case .authenticated:
            liveUpdateConnectionSpans.removeValue(forKey: attempt.id)?
                .end(.succeeded)
        case .failed(let failure):
            liveUpdateConnectionSpans.removeValue(forKey: attempt.id)?
                .end(.liveUpdateFailed(failure.remoteTelemetryFailure))
        case .cancelled:
            liveUpdateConnectionSpans.removeValue(forKey: attempt.id)?
                .end(.cancelled)
        }
    }

    private func stopLiveUpdates() {
        liveUpdatesTask?.cancel()
        liveUpdatesTask = nil
        cancelLiveUpdateConnectionSpans()
        endpointDiagnosticsTask?.cancel()
        endpointDiagnosticsTask = nil
        liveUpdateConnectionState = .disconnected
        liveRefreshTask?.cancel()
        liveRefreshTask = nil
        liveRefreshGeneration &+= 1
        pendingLiveLibraryRefresh = false
        pendingLiveItemIDs = []
        pendingLiveProgressItemIDs = []
        pendingLiveFilteredPageRefresh = false
    }

    private func cancelLiveUpdateConnectionSpans() {
        for span in liveUpdateConnectionSpans.values {
            span.end(.cancelled)
        }
        liveUpdateConnectionSpans.removeAll()
    }

    private func stopLiveUpdatesAndWait() async {
        let accountID = account?.id
        stopLiveUpdates()
        if let accountID {
            await service.stopLiveUpdates(for: accountID)
        }
    }

    private func startEndpointDiagnostics(for account: ServerAccount) {
        endpointDiagnosticsTask?.cancel()
        let accountID = account.id
        endpointDiagnosticsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            endpointDiagnostics =
                await service.endpointDiagnostics(for: account)
            let updates =
                await service.endpointDiagnosticsUpdates(for: account)
            for await update in updates {
                guard !Task.isCancelled,
                    self.account?.id == accountID
                else {
                    return
                }
                endpointDiagnostics = update
            }
        }
    }

    private func scheduleLiveRefresh(
        libraryChanged: Bool,
        itemIDs: Set<LibraryItemID>
    ) {
        guard liveUpdatesAreActive, networkPathState.allowsRealtimeUpdates
        else {
            return
        }
        operationObserver?(.liveRefreshScheduled)
        pendingLiveLibraryRefresh =
            pendingLiveLibraryRefresh || libraryChanged
        pendingLiveItemIDs.formUnion(itemIDs)
        // New events join the next batch instead of cancelling catalog work
        // whose pending scope has already been drained by the current batch.
        guard liveRefreshTask == nil else { return }
        liveRefreshGeneration &+= 1
        let generation = liveRefreshGeneration
        liveRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            operationObserver?(.liveRefreshStarted)
            defer {
                operationObserver?(.liveRefreshCompleted)
                if liveRefreshGeneration == generation { liveRefreshTask = nil }
            }
            repeat {
                do { try await Task.sleep(for: .milliseconds(250)) } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await performLiveRefresh()
            } while !Task.isCancelled
                && (pendingLiveLibraryRefresh
                    || !pendingLiveItemIDs.isEmpty
                    || !pendingLiveProgressItemIDs.isEmpty
                    || pendingLiveFilteredPageRefresh)
        }
    }

    private func performLiveRefresh() async {
        guard !Task.isCancelled, liveUpdatesAreActive,
            networkPathState.allowsRealtimeUpdates, let account
        else { return }
        let librariesChanged = pendingLiveLibraryRefresh
        let itemIDs = pendingLiveItemIDs
        let progressItemIDs = pendingLiveProgressItemIDs
        let filteredPageChanged = pendingLiveFilteredPageRefresh
        pendingLiveFilteredPageRefresh = false
        pendingLiveLibraryRefresh = false
        pendingLiveItemIDs = []
        pendingLiveProgressItemIDs = []
        let libraryID = selectedLibrary?.id
        let detailGeneration = bookDetailGeneration
        let catalogChanged = librariesChanged || !itemIDs.isEmpty

        if librariesChanged {
            await refreshLibraries()
        } else if catalogChanged {
            await refreshSelectedLibrary()
        }
        guard !Task.isCancelled, liveUpdatesAreActive,
            self.account?.id == account.id,
            selectedLibrary?.id == libraryID
        else { return }

        if let selectedBookID, let selectedLibrary,
            detailGeneration == bookDetailGeneration
        {
            if librariesChanged || itemIDs.contains(selectedBookID) {
                if let detail = try? await service.bookDetail(
                    for: account,
                    libraryID: selectedLibrary.id,
                    itemID: selectedBookID
                ), !Task.isCancelled, liveUpdatesAreActive,
                    self.account?.id == account.id,
                    detailGeneration == bookDetailGeneration
                {
                    bookDetail = .loaded(detail)
                }
            }
        }
        await refreshLiveProgress(
            progressItemIDs, account: account, libraryID: libraryID)
        guard !Task.isCancelled, liveUpdatesAreActive,
            self.account?.id == account.id,
            selectedLibrary?.id == libraryID
        else { return }
        if filteredPageChanged, !catalogChanged {
            await reloadBooks(preservingLoadedContent: true)
        }
        guard !Task.isCancelled, liveUpdatesAreActive,
            self.account?.id == account.id, selectedLibrary?.id == libraryID
        else { return }
        if catalogChanged,
            !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            await search(query: searchQuery)
        }
    }

    private func applyLocalLiveProgress(
        _ event: AudiobookshelfLivePlaybackProgress, account: ServerAccount
    ) {
        guard let detail = playback.preparedBookDetail,
            detail.id == event.itemID, detail.libraryID == selectedLibrary?.id
        else { return }
        let previous = bookProgressSnapshots[event.itemID] ?? detail.progress
        let position = playback.currentTime
        let progress = LibraryBookProgress(
            id: previous?.id ?? "local-\(detail.id.rawValue)",
            userID: account.user.id, libraryItemID: detail.id,
            bookID: detail.bookID,
            duration: detail.duration,
            progress: event.isFinished
                ? 1
                : (detail.duration > 0
                    ? min(1, position / detail.duration) : 0),
            currentTime: position, isFinished: event.isFinished,
            hideFromContinueListening: previous?.hideFromContinueListening
                ?? false,
            lastUpdateMilliseconds: event.lastUpdateMilliseconds,
            startedAtMilliseconds: previous?.startedAtMilliseconds
                ?? event.lastUpdateMilliseconds,
            finishedAtMilliseconds: event.isFinished
                ? event.lastUpdateMilliseconds : nil
        )
        bookProgressSnapshots[event.itemID] = progress
        if selectedBookID == event.itemID,
            case .loaded(let selected) = bookDetail
        {
            bookDetail = .loaded(selected.replacingProgress(with: progress))
        }
        if !progress.isFinished, !progress.hideFromContinueListening,
            progress.currentTime > 0
        {
            updateContinueListening(detail.summary)
        } else {
            removeFromContinueListening(event.itemID)
        }
        if let filter = libraryProgressFilter,
            progressMatches(filter, progress: previous)
                != progressMatches(filter, progress: progress)
        {
            pendingLiveFilteredPageRefresh = true
            scheduleLiveRefresh(libraryChanged: false, itemIDs: [])
        }
    }

    private func refreshLiveProgress(
        _ itemIDs: Set<LibraryItemID>, account: ServerAccount,
        libraryID: LibraryID?
    ) async {
        var filteredPageChanged = false
        for itemID in itemIDs {
            guard !Task.isCancelled, liveUpdatesAreActive,
                self.account?.id == account.id, selectedLibrary?.id == libraryID
            else { return }
            guard !playback.isPrepared(accountID: account.id, itemID: itemID)
            else {
                continue
            }
            let detailGeneration = bookDetailGeneration
            do {
                let progress = try await service.bookProgress(
                    for: account, itemID: itemID)
                guard !Task.isCancelled, liveUpdatesAreActive,
                    self.account?.id == account.id,
                    selectedLibrary?.id == libraryID,
                    !playback.isPrepared(accountID: account.id, itemID: itemID)
                else { continue }
                if let filter = libraryProgressFilter {
                    filteredPageChanged =
                        filteredPageChanged
                        || progressMatches(
                            filter, progress: bookProgressSnapshots[itemID])
                            != progressMatches(filter, progress: progress)
                }
                bookProgressSnapshots[itemID] = progress
                bookFinishedStates[itemID] = progress?.isFinished ?? false
                if selectedBookID == itemID,
                    detailGeneration == bookDetailGeneration,
                    case .loaded(let detail) = bookDetail
                {
                    bookDetail = .loaded(
                        detail.replacingProgress(with: progress))
                }
                if let progress, !progress.isFinished,
                    !progress.hideFromContinueListening,
                    progress.currentTime > 0,
                    let libraryID
                {
                    let summary: LibraryBookSummary
                    if let known = liveProgressSummary(itemID) {
                        summary = known
                    } else {
                        let detail = try await service.refreshedBookDetail(
                            for: account, libraryID: libraryID, itemID: itemID
                        )
                        summary = detail.summary
                    }
                    guard !Task.isCancelled, liveUpdatesAreActive,
                        self.account?.id == account.id,
                        selectedLibrary?.id == libraryID,
                        summary.libraryID == libraryID
                    else { continue }
                    updateContinueListening(summary)
                } else {
                    removeFromContinueListening(itemID)
                }
            } catch let error {
                guard !Task.isCancelled else { return }
                let failure = AppFailure(
                    operation: .loadBook, serviceError: error)
                await diagnostics.record(
                    .failed(
                        .loadBook, category: .api,
                        failureCode: failure.diagnosticFailureCode
                    ))
            }
        }
        // Only a membership transition in the active progress filter needs its
        // pages re-queried to preserve server sorting, totals and series groups.
        if filteredPageChanged, !Task.isCancelled, liveUpdatesAreActive,
            self.account?.id == account.id, selectedLibrary?.id == libraryID
        {
            await reloadBooks(preservingLoadedContent: true)
        }
    }

    private func progressMatches(
        _ filter: LibraryProgressFilter, progress: LibraryBookProgress?
    ) -> Bool {
        // Pinned audio progress predicates:
        // https://github.com/advplyr/audiobookshelf/blob/v2.36.0/server/utils/queries/libraryItemsBookFilters.js
        let finished = progress?.isFinished ?? false
        let started = (progress?.currentTime ?? 0) > 0
        return switch filter {
        case .finished: finished
        case .notFinished: !finished
        case .inProgress: started && !finished
        case .notStarted: !started && !finished
        }
    }

    private func liveProgressSummary(_ itemID: LibraryItemID)
        -> LibraryBookSummary?
    {
        if case .loaded(let detail) = bookDetail, detail.id == itemID {
            return detail.summary
        }
        if case .loaded(let page) = books,
            let book = page.items.first(where: { $0.id == itemID })
        {
            return book
        }
        if case .loaded(let shelves) = homeShelves,
            let book = shelves.lazy.flatMap(\.items).first(where: {
                $0.id == itemID
            })
        {
            return book
        }
        if case .loaded(let results) = searchResults {
            return results.books.first(where: { $0.id == itemID })
        }
        return nil
    }

    private func orderedHomeShelves(_ shelves: [LibraryBookShelf])
        -> [LibraryBookShelf]
    {
        shelves.map { shelf in
            guard shelf.id == "continue-listening" else { return shelf }
            return LibraryBookShelf(
                id: shelf.id, label: shelf.label,
                labelLocalizationKey: shelf.labelLocalizationKey,
                items: orderedContinueListening(shelf.items), total: shelf.total
            )
        }
    }

    private func orderedContinueListening(_ items: [LibraryBookSummary])
        -> [LibraryBookSummary]
    {
        items.enumerated().sorted { left, right in
            switch (
                bookProgressSnapshots[left.element.id],
                bookProgressSnapshots[right.element.id]
            ) {
            case (.some(let leftProgress), .some(let rightProgress)):
                if leftProgress.lastUpdateMilliseconds
                    != rightProgress.lastUpdateMilliseconds
                {
                    return leftProgress.lastUpdateMilliseconds
                        > rightProgress.lastUpdateMilliseconds
                }
                return left.element.id.rawValue < right.element.id.rawValue
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return left.offset < right.offset
            }
        }.map(\.element)
    }

    private func updateContinueListening(_ book: LibraryBookSummary) {
        guard book.trackCount > 0, case .loaded(var shelves) = homeShelves
        else { return }
        let index = shelves.firstIndex(where: { $0.id == "continue-listening" })
        let previous = index.map { shelves[$0] }
        var items = previous?.items.filter { $0.id != book.id } ?? []
        items.append(book)
        items = orderedContinueListening(items)
        let updated = LibraryBookShelf(
            id: "continue-listening",
            label: previous?.label ?? "Continue Listening",
            labelLocalizationKey: previous?.labelLocalizationKey
                ?? "LabelContinueListening",
            items: Array(items.prefix(10)),
            total: max(previous?.total ?? 0, items.count)
        )
        if let index {
            shelves[index] = updated
        } else {
            shelves.insert(updated, at: 0)
        }
        homeShelves = .loaded(shelves)
    }

    private func makeLibraryItemsPageRequest(
        page: Int,
        limit: Int = 20,
        sort: LibraryItemSort = .addedAt,
        descending: Bool = false,
        filter: LibraryItemFilter? = nil,
        collapseSeries: Bool = true,
        minified: Bool = true
    ) throws(AppServiceError) -> LibraryItemsPageRequest {
        do {
            return try LibraryItemsPageRequest(
                page: page,
                limit: limit,
                sort: sort,
                descending: descending,
                filter: filter,
                collapseSeries: collapseSeries,
                minified: minified
            )
        } catch let error {
            throw .pageRequest(error)
        }
    }

    private func completeEntityPage(
        for account: ServerAccount, library: LibrarySummary,
        filter: LibraryBrowseFilter, refreshing: Bool
    ) async throws(AppServiceError) -> LibraryItemsPage {
        var items: [LibraryBookSummary] = []
        var ids: Set<LibraryItemID> = []
        var number = 0
        var total: Int?
        while true {
            guard !Task.isCancelled else {
                throw .libraryRepository(.cancelled)
            }
            let request = try makeLibraryItemsPageRequest(
                page: number, limit: 100, sort: librarySort,
                descending: librarySortDescending, filter: filter.itemFilter,
                collapseSeries: false)
            let page: LibraryItemsPage
            if refreshing {
                page = try await service.refreshedPage(
                    for: account, libraryID: library.id, request: request)
            } else {
                page = try await service.page(
                    for: account, libraryID: library.id, request: request)
            }
            guard page.page == number, page.limit > 0,
                total == nil || total == page.total,
                page.items.allSatisfy({ ids.insert($0.id).inserted }),
                !page.hasNextPage || !page.items.isEmpty
            else { throw .libraryRepository(.remote(.invalidPage)) }
            total = page.total
            items.append(contentsOf: page.items)
            if !page.hasNextPage { break }
            number += 1
        }
        return LibraryItemsPage(
            items: items, total: items.count, page: 0,
            limit: max(1, items.count))
    }

    private func refreshedLibraryItemsPage(
        for account: ServerAccount,
        library: LibrarySummary,
        filter: LibraryBrowseFilter,
        retaining currentPage: LibraryItemsPage
    ) async throws(AppServiceError) -> LibraryItemsPage {
        let firstRequest = try makeLibraryItemsPageRequest(
            page: 0,
            limit: currentPage.limit,
            sort: librarySort,
            descending: librarySortDescending,
            filter: filter.itemFilter
        )
        let firstPage = try await service.refreshedPage(
            for: account,
            libraryID: library.id,
            request: firstRequest
        )
        guard firstPage.limit > 0 else {
            throw .libraryRepository(.remote(.invalidPage))
        }
        let lastAvailablePage =
            firstPage.total > 0
            ? (firstPage.total - 1) / firstPage.limit
            : 0
        let lastPageToRefresh = min(currentPage.page, lastAvailablePage)
        guard lastPageToRefresh > 0 else {
            return firstPage
        }

        var items = firstPage.items
        var itemIDs = Set(items.map(\.id))
        for pageNumber in 1...lastPageToRefresh {
            guard !Task.isCancelled else {
                throw .libraryRepository(.cancelled)
            }
            let request = try makeLibraryItemsPageRequest(
                page: pageNumber,
                limit: firstPage.limit,
                sort: librarySort,
                descending: librarySortDescending,
                filter: filter.itemFilter
            )
            let nextPage = try await service.refreshedPage(
                for: account,
                libraryID: library.id,
                request: request
            )
            guard nextPage.page == pageNumber,
                nextPage.limit == firstPage.limit,
                nextPage.total == firstPage.total
            else {
                throw .libraryRepository(.remote(.invalidPage))
            }
            for item in nextPage.items where itemIDs.insert(item.id).inserted {
                items.append(item)
            }
        }
        return LibraryItemsPage(
            items: items,
            total: firstPage.total,
            page: lastPageToRefresh,
            limit: firstPage.limit
        )
    }

    private func resetBookDetail() {
        bookDetailGeneration &+= 1
        selectedBookID = nil
        bookDetail = .idle
        bookDetailRefreshState = .idle
        bookBookmarks = .idle
        resetBookEditSaveState()
        bookDeletionState = .idle
    }

    @discardableResult
    private func invalidatePlaybackStarts(
        replacementTarget: PlaybackStartTarget? = nil
    ) async -> UInt64 {
        playbackStartGeneration &+= 1
        let generation = playbackStartGeneration
        playbackStartTask?.cancel()
        playbackStartTask = nil
        let phase = playbackStartPhase
        playbackStartPhase = nil
        playbackStartTarget = replacementTarget
        let previousInvalidation = playbackStartInvalidationTask
        let invalidation = Task { @MainActor [weak self] in
            await previousInvalidation?.value
            guard let self else {
                return
            }
            switch phase {
            case .positioningActivePlayer:
                playback.pause()
            case .preparingPlayback:
                await playback.cancelPreparation()
            case .resolving, nil:
                break
            }
        }
        playbackStartInvalidationTask = invalidation
        await invalidation.value
        if playbackStartGeneration == generation {
            playbackStartInvalidationTask = nil
        }
        return generation
    }

    private func resetSeriesBrowse() {
        seriesPageGeneration &+= 1
        selectedSeries = nil
        seriesBooks = .idle
        seriesPaginationState = .idle
    }

    private func setEmptyLibraryContentIfChanged() {
        let emptyBooks = ResourceState.loaded(
            LibraryItemsPage(items: [], total: 0, page: 0, limit: 20)
        )
        if books != emptyBooks {
            books = emptyBooks
        }
        let emptyShelves = ResourceState<[LibraryBookShelf]>.loaded([])
        if homeShelves != emptyShelves {
            homeShelves = emptyShelves
        }
    }

    private func resetBrowsingResourcesForAccountChange() {
        bookProgressActionGeneration &+= 1
        for task in bookProgressReconciliationTasks.values {
            task.cancel()
        }
        bookProgressReconciliationTasks = [:]
        pendingBookProgressMutations = [:]
        bookProgressMutationStages = [:]
        bookProgressMutationRevisions = [:]
        finishedProgressConflicts = []
        presentedFinishedProgressConflict = nil
        defersFinishedProgressConflictPresentation = false
        bookProgressFailures = []
        presentedBookProgressFailure = nil
        bookProgressUpdateState = .idle
        librariesGeneration &+= 1
        libraryPageGeneration &+= 1
        homeShelvesGeneration &+= 1
        selectedLibrary = nil
        libraries = .idle
        librariesRefreshState = .idle
        books = .idle
        booksRefreshState = .idle
        libraryPaginationState = .idle
        homeShelves = .idle
        homeShelvesRefreshState = .idle
        bookProgressGeneration &+= 1
        bookFinishedStates = [:]
        bookProgressSnapshots = [:]
        clearEntityBrowseFilter()
        libraryBrowseMode = .title
        libraryProgressFilter = nil
        libraryBrowseFilter = .all
        resetSearch()
        resetBookDetail()
        resetSeriesBrowse()
    }

    func isBookFinished(_ itemID: LibraryItemID) -> Bool {
        bookFinishedStates[itemID] ?? false
    }

    func isBookFinished(_ itemID: LibraryItemID, fallback: Bool) -> Bool {
        bookFinishedStates[itemID] ?? fallback
    }

    private func refreshBookProgress(for account: ServerAccount) async {
        bookProgressGeneration &+= 1
        let generation = bookProgressGeneration
        do {
            let progress = try await service.allBookProgress(for: account)
            guard !Task.isCancelled, generation == bookProgressGeneration,
                self.account?.id == account.id
            else {
                return
            }
            bookProgressSnapshots = Dictionary(
                uniqueKeysWithValues: progress.map {
                    ($0.libraryItemID, $0)
                })
            bookFinishedStates = Dictionary(
                uniqueKeysWithValues: progress.map {
                    ($0.libraryItemID, $0.isFinished)
                }
            )
        } catch {
            // Browsing remains available with the last known progress snapshot.
        }
    }

    private static func sortAccounts(
        _ lhs: ServerAccount,
        _ rhs: ServerAccount
    ) -> Bool {
        let usernameOrder = lhs.user.username.localizedStandardCompare(
            rhs.user.username
        )
        if usernameOrder == .orderedSame {
            return lhs.server.url.absoluteString
                < rhs.server.url.absoluteString
        }
        return usernameOrder == .orderedAscending
    }
}

extension AudiobookshelfLiveConnectionFailure {
    fileprivate var remoteTelemetryFailure: RemoteTelemetryLiveUpdateFailure {
        let category: RemoteTelemetryFailureCategory
        let code: RemoteTelemetryLiveUpdateFailureCode
        switch cause {
        case .invalidSocketURL:
            category = .invalidResponse
            code = .invalidSocketURL
        case .credentialsUnavailable:
            category = .authentication
            code = .credentialsUnavailable
        case .authenticationRejected:
            category = .authentication
            code = .authenticationRejected
        case .transportUnavailable:
            category = .transport
            code = .transportUnavailable
        case .malformedPacket:
            category = .invalidResponse
            code = .malformedPacket
        }
        return RemoteTelemetryLiveUpdateFailure(
            category: category,
            code: code,
            stage: stage.remoteTelemetryStage
        )
    }
}

extension AudiobookshelfLiveConnectionFailureStage {
    fileprivate var remoteTelemetryStage: RemoteTelemetryLiveUpdateFailureStage
    {
        switch self {
        case .requestConstruction:
            .requestConstruction
        case .credentialRetrieval:
            .credentialRetrieval
        case .socketReceive:
            .socketReceive
        case .socketSend:
            .socketSend
        case .protocolDecoding:
            .protocolDecoding
        case .authentication:
            .authentication
        case .credentialRecovery:
            .credentialRecovery
        }
    }
}

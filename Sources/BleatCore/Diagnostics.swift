import Foundation
import OSLog

public enum DiagnosticCategory: String, Codable, CaseIterable, Sendable {
    case app
    case auth
    case api
    case playback
    case download
    case sync
}

public enum DiagnosticLevel: String, Codable, Sendable {
    case debug
    case info
    case notice
    case error
    case fault

    fileprivate var osLogType: OSLogType {
        switch self {
        case .debug:
            .debug
        case .info:
            .info
        case .notice:
            .default
        case .error:
            .error
        case .fault:
            .fault
        }
    }
}

public enum DiagnosticOperation: String, Codable, Sendable {
    case networkPathChanged = "network_path_changed"
    case liveSubscription = "live_subscription"
    case remotePlayCommand = "remote_play_command"
    case sceneActive = "scene_active"
    case sceneInactive = "scene_inactive"
    case sceneBackground = "scene_background"
    case publishNowPlaying = "publish_now_playing"
    case clearNowPlaying = "clear_now_playing"
    case processStart = "process_start"
    case restoreSelection = "restore_selection"
    case migratePlaybackPositions = "migrate_playback_positions"
    case remoteCommand = "remote_command"
    case activateAudioSession = "activate_audio_session"
    case appStart = "app_start"
    case restoreAccounts = "restore_accounts"
    case login
    case reauthenticate
    case switchAccount = "switch_account"
    case removeAccount = "remove_account"
    case resetAppData = "reset_app_data"
    case httpRequest = "http_request"
    case loadLibraries = "load_libraries"
    case loadHome = "load_home"
    case loadLibraryPage = "load_library_page"
    case loadCarPlayLibraryPage = "load_carplay_library_page"
    case loadLibraryCategories = "load_library_categories"
    case search
    case loadStatistics = "load_statistics"
    case importStatisticsHistory = "import_statistics_history"
    case exportStatistics = "export_statistics"
    case importStatistics = "import_statistics"
    case resetStatistics = "reset_statistics"
    case reconcileFinishedProgress = "reconcile_finished_progress"
    case loadFinishedProgressCheckpoint = "load_finished_progress_checkpoint"
    case loadBook = "load_book"
    case loadBookmarks = "load_bookmarks"
    case loadTranscriptionJob = "load_transcription_job"
    case checkpointTranscriptionJob = "checkpoint_transcription_job"
    case commitTranscriptionChapter = "commit_transcription_chapter"
    case validateTranscriptionSource = "validate_transcription_source"
    case inspectTranscriptCache = "inspect_transcript_cache"
    case deleteTranscriptCache = "delete_transcript_cache"
    case saveMetadata = "save_metadata"
    case replaceCover = "replace_cover"
    case openPlayback = "open_playback"
    case closePlayback = "close_playback"
    case recoverPlayback = "recover_playback"
    case play
    case pause
    case seek
    case restoreDownloads = "restore_downloads"
    case resumeInterruptedDownloads = "resume_interrupted_downloads"
    case planDownload = "plan_download"
    case startDownload = "start_download"
    case pauseDownload = "pause_download"
    case resumeDownload = "resume_download"
    case cancelDownload = "cancel_download"
    case completeDownload = "complete_download"
    case repairDownload = "repair_download"
    case cleanupDownloads = "cleanup_downloads"
    case syncPlayback = "sync_playback"
    case syncLocalSessions = "sync_local_sessions"
    case syncBookmarks = "sync_bookmarks"
    case privateCloudSync = "private_cloud_sync"
    case exportRecentLogs = "export_recent_logs"
    case removeLegacyDiagnosticDirectory = "remove_legacy_diagnostic_directory"
}

public enum DiagnosticState: String, Codable, Sendable {
    case launching
    case signedOut = "signed_out"
    case signedIn = "signed_in"
    case unavailable
    case idle
    case loading
    case preparing
    case ready
    case buffering
    case playing
    case paused
    case ended
    case failed
    case syncing
    case queued
    case active
    case completed
    case cancelled
}

public enum DiagnosticFailureCode: String, Codable, Sendable {
    case remoteCommandUnavailable = "remote_command_unavailable"
    case remoteCommandInvalid = "remote_command_invalid"
    case invalidLastPlayingRecord = "invalid_last_playing_record"
    case unsupportedLastPlayingVersion = "unsupported_last_playing_version"
    case audioSessionActivationFailed = "audio_session_activation_failed"
    case audioSessionNativeFailure = "audio_session_native_failure"
    case audioSessionRejected = "audio_session_rejected"
    case audioSessionCancelled = "audio_session_cancelled"
    case persistenceUnavailable = "persistence_unavailable"
    case storedDataMigrationFailed = "stored_data_migration_failed"
    case invalidServerAddress = "invalid_server_address"
    case serverUnavailable = "server_unavailable"
    case serverRequiresHTTPS = "server_requires_https"
    case serverNotReady = "server_not_ready"
    case serverUnsupported = "server_unsupported"
    case localLoginUnavailable = "local_login_unavailable"
    case invalidCredentials = "invalid_credentials"
    case secureCredentialStorageUnavailable =
        "secure_credential_storage_unavailable"
    case loginFailed = "login_failed"
    case accountUnavailable = "account_unavailable"
    case libraryUnavailable = "library_unavailable"
    case homeUnavailable = "home_unavailable"
    case searchUnavailable = "search_unavailable"
    case bookUnavailable = "book_unavailable"
    case bookNotFound = "book_not_found"
    case bookAccessDenied = "book_access_denied"
    case bookAuthenticationRequired = "book_authentication_required"
    case bookResponseInvalid = "book_response_invalid"
    case bookStorageUnavailable = "book_storage_unavailable"
    case bookUnavailableOffline = "book_unavailable_offline"
    case bookRequestRejected = "book_request_rejected"
    case playbackDenied = "playback_denied"
    case playbackUnavailable = "playback_unavailable"
    case playbackHourFixtureMissing = "playback_hour_fixture_missing"
    case playbackHalfHourFixtureMissing = "playback_half_hour_fixture_missing"
    case playbackIdentityMismatch = "playback_identity_mismatch"
    case playbackLibraryInaccessible = "playback_library_inaccessible"
    case playbackTagsInaccessible = "playback_tags_inaccessible"
    case playbackExplicitContentDenied = "playback_explicit_content_denied"
    case invalidPlaybackPosition = "invalid_playback_position"
    case unknownPlaybackChapter = "unknown_playback_chapter"
    case invalidPlaybackChapterOffset = "invalid_playback_chapter_offset"
    case playbackRecoveryExhausted = "playback_recovery_exhausted"
    case playbackRecoveryRebuildSeekTimedOut =
        "playback_recovery_rebuild_seek_timed_out"
    case playbackRecoveryRebuildSeekInterrupted =
        "playback_recovery_rebuild_seek_interrupted"
    case playbackRecoveryReplacementSeekTimedOut =
        "playback_recovery_replacement_seek_timed_out"
    case playbackRecoveryReplacementSeekInterrupted =
        "playback_recovery_replacement_seek_interrupted"
    case progressUnavailable = "progress_unavailable"
    case downloadEntryMissingInode = "download_entry_missing_inode"
    case downloadEntryInvalidTaskIdentity =
        "download_entry_invalid_task_identity"
    case downloadAccountContextMissing = "download_account_context_missing"
    case downloadRecordContextMissing = "download_record_context_missing"
    case downloadAccountContextMismatch = "download_account_context_mismatch"
    case mediaUnavailable = "media_unavailable"
    case invalidMetadata = "invalid_metadata"
    case metadataUnavailable = "metadata_unavailable"
    case bookDeletionDenied = "book_deletion_denied"
    case bookDeletionUnavailable = "book_deletion_unavailable"
    case bookmarkUnavailable = "bookmark_unavailable"
    case transcriptionJobMissingAudio = "transcription_job_missing_audio"
    case transcriptionJobSourceChanged = "transcription_job_source_changed"
    case transcriptionJobChapterLayoutChanged =
        "transcription_job_chapter_layout_changed"
    case transcriptionJobInsufficientSourceIdentity =
        "transcription_job_insufficient_source_identity"
    case transcriptionJobInvalidCheckpoint =
        "transcription_job_invalid_checkpoint"
    case transcriptionJobStaleRevision = "transcription_job_stale_revision"
    case transcriptionJobPersistenceFailed =
        "transcription_job_persistence_failed"
    case transcriptCacheInvalidAccountID =
        "transcript_cache_invalid_account_id"
    case transcriptCacheInvalidItemID = "transcript_cache_invalid_item_id"
    case transcriptCacheInvalidTranscript =
        "transcript_cache_invalid_transcript"
    case transcriptCacheInvalidStoredTranscript =
        "transcript_cache_invalid_stored_transcript"
    case transcriptCacheInvalidTaskState =
        "transcript_cache_invalid_task_state"
    case transcriptCacheInvalidStoredTaskState =
        "transcript_cache_invalid_stored_task_state"
    case transcriptCacheEncodingFailed = "transcript_cache_encoding_failed"
    case transcriptCachePersistenceFailed =
        "transcript_cache_persistence_failed"
    case accountRemovalFailed = "account_removal_failed"
    case requestCancelled = "request_cancelled"
    case requestTimedOut = "request_timed_out"
    case requestRateLimited = "request_rate_limited"
    case requestTransportFailed = "request_transport_failed"
    case nonHTTPResponse = "non_http_response"
    case logStorageUnavailable = "log_storage_unavailable"
    case localDataResetDownloadsFailed = "local_data_reset_downloads_failed"
    case localDataResetCredentialsFailed = "local_data_reset_credentials_failed"
    case localDataResetStoreFailed = "local_data_reset_store_failed"
    case localDataResetCoverDirectoryUnavailable =
        "local_data_reset_cover_directory_unavailable"
    case localDataResetCoverRemovalFailed =
        "local_data_reset_cover_removal_failed"
    case legacyDiagnosticDirectoryUnavailable =
        "legacy_diagnostic_directory_unavailable"
    case legacyDiagnosticDirectoryRemovalFailed =
        "legacy_diagnostic_directory_removal_failed"
    case invalidInput = "invalid_input"
    case statisticsResetSplitSession = "statistics_reset_split_session"
    case statisticsHistoryChanged = "statistics_history_changed"
    case libraryCatalogChanged = "library_catalog_changed"
    case statisticsInvalidSample = "statistics_sample_invalid"
    case statisticsInvalidSlice = "statistics_slice_invalid"
    case statisticsInvalidCompletion = "statistics_completion_invalid"
    case statisticsSegmentFailure = "statistics_segment_failure"
    case statisticsPersistenceFailed = "statistics_persistence_failed"
    case statisticsInvalidArchive = "statistics_archive_invalid"
    case statisticsInvalidAccountMapping = "statistics_account_mapping_invalid"
    case authenticationRequired = "authentication_required"
    case permissionDenied = "permission_denied"
    case itemNotFound = "item_not_found"
    case bookMetadataTitleInvalid = "book_metadata_normalization_title_invalid"
    case bookMetadataDurationInvalid =
        "book_metadata_normalization_duration_invalid"
    case bookMetadataTrackCountInvalid =
        "book_metadata_normalization_track_count_invalid"
    case bookMetadataAudioFileCountInvalid =
        "book_metadata_normalization_audio_file_count_invalid"
    case bookMetadataTimestampsInvalid =
        "book_metadata_normalization_timestamps_invalid"
    case invalidServerResponse = "invalid_server_response"
    case carPlayLibraryContextMissing = "carplay_library_context_missing"
    case carPlayItemLimitInsufficient = "carplay_item_limit_insufficient"
    case carPlaySectionLimitInsufficient = "carplay_section_limit_insufficient"
    case carPlayNavigationDepthExceeded = "carplay_navigation_depth_exceeded"
    case carPlayLibraryPageInvalid = "carplay_library_page_invalid"
    case invalidLibraryCategories = "invalid_library_categories"
    case localStorageUnavailable = "local_storage_unavailable"
    case finishedProgressCheckpointInvalid =
        "finished_progress_checkpoint_invalid"
    case unavailableOffline = "unavailable_offline"
    case requestRejected = "request_rejected"
    case uncertainMutation = "uncertain_mutation"
    case authenticationCancelled = "authentication_cancelled"
    case authenticationSessionInProgress = "authentication_session_in_progress"
    case authenticationPresentationUnavailable =
        "authentication_presentation_unavailable"
    case authenticationBrowserFailed = "authentication_browser_failed"
    case authenticationBridgeFailed = "authentication_bridge_failed"
    case authenticationCallbackInvalid = "authentication_callback_invalid"
    case authenticationCredentialInvalid = "authentication_credential_invalid"
    case privateCloudDisabled = "private_cloud_disabled"
    case privateCloudCancelled = "private_cloud_cancelled"
    case privateCloudCallbackTimedOut = "private_cloud_callback_timed_out"
    case privateCloudStopping = "private_cloud_stopping"
    case privateCloudInvalidRecord = "private_cloud_invalid_record"
    case privateCloudAccountSelectionChanged =
        "private_cloud_account_selection_changed"
    case privateCloudAccountSelectionInProgress =
        "private_cloud_account_selection_in_progress"
    case privateCloudConfigurationSelectionChanged =
        "private_cloud_configuration_selection_changed"
    case privateCloudStorageInvalidLegacyMetadata =
        "private_cloud_invalid_legacy_metadata"
    case privateCloudStorageInvalidStoredState =
        "private_cloud_invalid_stored_state"
    case privateCloudStorageInvalidLegacyState =
        "private_cloud_invalid_legacy_state"
    case privateCloudStorageMigrationVerificationFailed =
        "private_cloud_migration_verification_failed"
    case privateCloudMetadataReadFailed = "private_cloud_metadata_read_failed"
    case privateCloudMetadataWriteFailed = "private_cloud_metadata_write_failed"
    case privateCloudStateReadFailed = "private_cloud_state_read_failed"
    case privateCloudStateWriteFailed = "private_cloud_state_write_failed"
    case privateCloudPersistenceFailed = "private_cloud_persistence_failed"
    case privateCloudNonPrivateDatabase =
        "private_cloud_non_private_database"
    case privateCloudEngineUnavailable = "private_cloud_engine_unavailable"
    case privateCloudKitFailed = "private_cloudkit_failed"
    case privateCloudUnexpected = "private_cloud_unexpected"
}

/// Privacy-safe CloudKit detail retained in local diagnostics. Values are
/// derived from typed failures; CloudKit descriptions and userInfo never cross
/// this boundary because they can contain record identifiers.
public struct PrivateCloudDiagnosticDetail: Codable, Equatable, Sendable {
    public let operation: PrivateCloudSyncOperation
    public let cloudKitCode: String?
    public let partialFailureCodes: [String]
    public let retryAfterMilliseconds: Int?
    public let segmentFailure: ListeningSegmentFailure?
    public let unexpectedErrorDomain: String?
    public let unexpectedErrorCode: Int?

    public init(
        operation: PrivateCloudSyncOperation,
        failure: PrivateCloudSyncError? = nil
    ) {
        self.operation = operation
        if case .segmentFailure(let value) = failure {
            segmentFailure = value
        } else {
            segmentFailure = nil
        }
        switch failure {
        case .cloudKit(let failure):
            cloudKitCode = failure.code.diagnosticCode
            partialFailureCodes = failure.partialFailureCodes.map(
                \.diagnosticCode
            )
            retryAfterMilliseconds = failure.retryAfterSeconds.map {
                Int(($0 * 1_000).rounded())
            }
            unexpectedErrorDomain = nil
            unexpectedErrorCode = nil
        case .unexpected(let error):
            cloudKitCode = nil
            partialFailureCodes = []
            retryAfterMilliseconds = nil
            unexpectedErrorDomain = error.domain
            unexpectedErrorCode = error.code
        case .segmentFailure(let failure):
            cloudKitCode = nil
            partialFailureCodes = []
            retryAfterMilliseconds = nil
            unexpectedErrorDomain = failure.systemError?.domain
            unexpectedErrorCode = failure.systemError?.code
        case .storage(let failure):
            cloudKitCode = nil
            partialFailureCodes = []
            retryAfterMilliseconds = nil
            unexpectedErrorDomain = failure.systemError?.domain
            unexpectedErrorCode = failure.systemError?.code
        case .disabled, .cancelled, .callbackTimedOut, .stopping,
            .invalidRecord, .accountSelectionChanged,
            .accountSelectionInProgress, .configurationSelectionChanged, .persistenceFailed,
            .nonPrivateDatabase, .engineUnavailable, .none:
            cloudKitCode = nil
            partialFailureCodes = []
            retryAfterMilliseconds = nil
            unexpectedErrorDomain = nil
            unexpectedErrorCode = nil
        }
    }
}

public enum DiagnosticEndpoint: String, Codable, CaseIterable, Sendable {
    case status
    case login
    case beginOpenID = "begin_openid"
    case completeOpenID = "complete_openid"
    case refresh
    case logout
    case authorize
    case me
    case libraries
    case libraryItems = "library_items"
    case libraryCategories = "library_categories"
    case personalized
    case search
    case item
    case play
    case directPlay = "direct_play"
    case syncSession = "sync_session"
    case closeSession = "close_session"
    case syncLocalSession = "sync_local_session"
    case syncLocalSessions = "sync_local_sessions"
    case progress
    case allProgress = "all_progress"
    case listeningStats = "listening_stats"
    case listeningSessions = "listening_sessions"
    case itemListeningSessions = "item_listening_sessions"
    case yearlyStats = "yearly_stats"
    case bookmarks
    case bookmark
    case deleteBookmark = "delete_bookmark"
    case downloadFile = "download_file"
    case cover
    case metadata
    case openIDSession = "openid_session"
}

public enum DiagnosticHTTPMethod: String, Codable, Sendable {
    case delete = "DELETE"
    case get = "GET"
    case patch = "PATCH"
    case post = "POST"
    case put = "PUT"
    case other = "OTHER"

    public init(_ method: String?) {
        switch method?.uppercased() {
        case "DELETE":
            self = .delete
        case "GET":
            self = .get
        case "PATCH":
            self = .patch
        case "POST":
            self = .post
        case "PUT":
            self = .put
        default:
            self = .other
        }
    }
}

public enum DiagnosticEventName: String, Codable, Sendable {
    case operationStarted = "operation_started"
    case operationCompleted = "operation_completed"
    case operationFailed = "operation_failed"
    case stateTransition = "state_transition"
}

public enum DiagnosticNativeErrorDomain: String, Codable, Sendable {
    case osStatus = "os_status"
    case avFoundation = "av_foundation"
    case cocoa
    case unrecognized
}

public enum DiagnosticStage: String, Codable, Sendable {
    case audioSessionConfiguration = "audio_session_configuration"
    case audioSessionActivation = "audio_session_activation"
    case audioSessionDeactivation = "audio_session_deactivation"
    case pathClassification = "path_classification"
    case endpointProbe = "endpoint_probe"
    case subscriptionStart = "subscription_start"
    case subscriptionStop = "subscription_stop"
    case subscriptionReconnect = "subscription_reconnect"
    case downloadEntryReconciliation = "download_entry_reconciliation"
    case fixtureResourceLookup = "fixture_resource_lookup"
    case contextValidation = "context_validation"
    case requestConstruction = "request_construction"
    case pageRequest = "page_request"
    case pageValidation = "page_validation"
    case listConstruction = "list_construction"
}

public enum DiagnosticNetworkReason: String, Codable, Sendable {
    case initialPath = "initial_path"
    case duplicatePath = "duplicate_path"
    case qualityOnly = "quality_only"
    case connectivityLost = "connectivity_lost"
    case connectivityRecovered = "connectivity_recovered"
    case lowDataModeEntered = "low_data_mode_entered"
    case lowDataModeExited = "low_data_mode_exited"
    case routingChanged = "routing_changed"
    case routeAddressEnumerationFailed = "route_address_enumeration_failed"
    case routeAddressDecodingFailed = "route_address_decoding_failed"
    case costChanged = "cost_changed"
    case endpointChanged = "endpoint_changed"
    case subscriptionStopped = "subscription_stopped"
    case subscriptionRequested = "subscription_requested"
}

public struct DiagnosticEvent: Codable, Equatable, Sendable {
    public let category: DiagnosticCategory
    public let level: DiagnosticLevel
    public let name: DiagnosticEventName
    public let operation: DiagnosticOperation?
    public let endpoint: DiagnosticEndpoint?
    public let method: DiagnosticHTTPMethod?
    public let correlationID: UUID?
    public let statusCode: Int?
    public let durationMilliseconds: Int?
    public let count: Int?
    public let fromState: DiagnosticState?
    public let toState: DiagnosticState?
    public let failureCode: DiagnosticFailureCode?
    public let networkReason: DiagnosticNetworkReason?
    public let stage: DiagnosticStage?
    public let nativeErrorDomain: DiagnosticNativeErrorDomain?
    public let nativeErrorCode: Int?
    public let privateCloud: PrivateCloudDiagnosticDetail?
    public let listeningSegmentFailure: ListeningSegmentFailure?

    private init(
        category: DiagnosticCategory,
        level: DiagnosticLevel,
        name: DiagnosticEventName,
        operation: DiagnosticOperation? = nil,
        endpoint: DiagnosticEndpoint? = nil,
        method: DiagnosticHTTPMethod? = nil,
        correlationID: UUID? = nil,
        statusCode: Int? = nil,
        durationMilliseconds: Int? = nil,
        count: Int? = nil,
        fromState: DiagnosticState? = nil,
        toState: DiagnosticState? = nil,
        failureCode: DiagnosticFailureCode? = nil,
        networkReason: DiagnosticNetworkReason? = nil,
        stage: DiagnosticStage? = nil,
        nativeErrorDomain: DiagnosticNativeErrorDomain? = nil,
        nativeErrorCode: Int? = nil,
        privateCloud: PrivateCloudDiagnosticDetail? = nil,
        listeningSegmentFailure: ListeningSegmentFailure? = nil
    ) {
        self.category = category
        self.level = level
        self.name = name
        self.operation = operation
        self.endpoint = endpoint
        self.method = method
        self.correlationID = correlationID
        self.statusCode = statusCode
        self.durationMilliseconds = durationMilliseconds
        self.count = count
        self.fromState = fromState
        self.toState = toState
        self.failureCode = failureCode
        self.networkReason = networkReason
        self.stage = stage
        self.nativeErrorDomain = nativeErrorDomain
        self.nativeErrorCode = nativeErrorCode
        self.privateCloud = privateCloud
        self.listeningSegmentFailure = listeningSegmentFailure
    }

    public static func network(
        _ reason: DiagnosticNetworkReason, stage: DiagnosticStage
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: .api, level: .debug, name: .operationCompleted,
            operation: stage == .pathClassification
                ? .networkPathChanged : .liveSubscription,
            networkReason: reason, stage: stage
        )
    }

    public static func started(
        _ operation: DiagnosticOperation,
        category: DiagnosticCategory,
        endpoint: DiagnosticEndpoint? = nil,
        method: DiagnosticHTTPMethod? = nil,
        correlationID: UUID? = nil,
        count: Int? = nil
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: category,
            level: .debug,
            name: .operationStarted,
            operation: operation,
            endpoint: endpoint,
            method: method,
            correlationID: correlationID,
            count: count
        )
    }

    public static func completed(
        _ operation: DiagnosticOperation,
        category: DiagnosticCategory,
        endpoint: DiagnosticEndpoint? = nil,
        method: DiagnosticHTTPMethod? = nil,
        correlationID: UUID? = nil,
        statusCode: Int? = nil,
        durationMilliseconds: Int? = nil,
        count: Int? = nil
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: category,
            level: .info,
            name: .operationCompleted,
            operation: operation,
            endpoint: endpoint,
            method: method,
            correlationID: correlationID,
            statusCode: statusCode,
            durationMilliseconds: durationMilliseconds,
            count: count
        )
    }

    public static func failed(
        _ operation: DiagnosticOperation,
        category: DiagnosticCategory,
        failureCode: DiagnosticFailureCode,
        endpoint: DiagnosticEndpoint? = nil,
        method: DiagnosticHTTPMethod? = nil,
        correlationID: UUID? = nil,
        durationMilliseconds: Int? = nil,
        stage: DiagnosticStage? = nil,
        nativeErrorDomain: DiagnosticNativeErrorDomain? = nil,
        nativeErrorCode: Int? = nil,
        listeningSegmentFailure: ListeningSegmentFailure? = nil
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: category,
            level: .error,
            name: .operationFailed,
            operation: operation,
            endpoint: endpoint,
            method: method,
            correlationID: correlationID,
            durationMilliseconds: durationMilliseconds,
            failureCode: failureCode,
            stage: stage,
            nativeErrorDomain: nativeErrorDomain,
            nativeErrorCode: nativeErrorCode,
            listeningSegmentFailure: listeningSegmentFailure
        )
    }

    public static func transition(
        category: DiagnosticCategory,
        from: DiagnosticState,
        to: DiagnosticState
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: category,
            level: .debug,
            name: .stateTransition,
            fromState: from,
            toState: to
        )
    }

    public static func privateCloudStarted(
        operation: PrivateCloudSyncOperation,
        correlationID: UUID
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: .sync,
            level: .debug,
            name: .operationStarted,
            operation: .privateCloudSync,
            correlationID: correlationID,
            privateCloud: PrivateCloudDiagnosticDetail(operation: operation)
        )
    }

    public static func privateCloudCompleted(
        operation: PrivateCloudSyncOperation,
        correlationID: UUID,
        durationMilliseconds: Int,
        recordCount: Int? = nil
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: .sync,
            level: .info,
            name: .operationCompleted,
            operation: .privateCloudSync,
            correlationID: correlationID,
            durationMilliseconds: durationMilliseconds,
            count: recordCount,
            privateCloud: PrivateCloudDiagnosticDetail(operation: operation)
        )
    }

    public static func privateCloudFailed(
        failure: PrivateCloudSyncFailure,
        correlationID: UUID,
        durationMilliseconds: Int,
        recordCount: Int? = nil
    ) -> DiagnosticEvent {
        DiagnosticEvent(
            category: .sync,
            level: failure.cause == .cancelled ? .notice : .error,
            name: .operationFailed,
            operation: .privateCloudSync,
            correlationID: correlationID,
            durationMilliseconds: durationMilliseconds,
            count: recordCount,
            failureCode: failure.cause.diagnosticFailureCode,
            privateCloud: PrivateCloudDiagnosticDetail(
                operation: failure.operation,
                failure: failure.cause
            )
        )
    }

    public var text: String {
        var fields = [
            "level=\(level.rawValue)",
            "category=\(category.rawValue)",
            "event=\(name.rawValue)",
        ]
        if let operation {
            fields.append("operation=\(operation.rawValue)")
        }
        if let networkReason {
            fields.append("network_reason=\(networkReason.rawValue)")
        }
        if let stage {
            fields.append("stage=\(stage.rawValue)")
        }
        if let endpoint {
            fields.append("endpoint=\(endpoint.rawValue)")
        }
        if let method {
            fields.append("method=\(method.rawValue)")
        }
        if let correlationID {
            fields.append(
                "correlation=\(correlationID.uuidString.lowercased())"
            )
        }
        if let statusCode {
            fields.append("status=\(statusCode)")
        }
        if let durationMilliseconds {
            fields.append("duration_ms=\(durationMilliseconds)")
        }
        if let count {
            fields.append("count=\(count)")
        }
        if let fromState {
            fields.append("from=\(fromState.rawValue)")
        }
        if let toState {
            fields.append("to=\(toState.rawValue)")
        }
        if let nativeErrorDomain {
            fields.append("native_domain=\(nativeErrorDomain.rawValue)")
        }
        if let nativeErrorCode {
            fields.append("native_code=\(nativeErrorCode)")
        }
        if let failureCode {
            fields.append("failure=\(failureCode.rawValue)")
        }
        if let listeningSegmentFailure {
            fields.append(
                "segment_failure=\(listeningSegmentFailure.diagnosticCode)")
        }
        if let privateCloud {
            fields.append("cloud_operation=\(privateCloud.operation.rawValue)")
            if let segment = privateCloud.segmentFailure {
                fields.append("segment_failure=\(segment.diagnosticCode)")
            }
            if let cloudKitCode = privateCloud.cloudKitCode {
                fields.append("cloudkit_code=\(cloudKitCode)")
            }
            if !privateCloud.partialFailureCodes.isEmpty {
                fields.append(
                    "cloudkit_partial_codes=\(privateCloud.partialFailureCodes.joined(separator: ","))"
                )
            }
            if let retryAfterMilliseconds =
                privateCloud.retryAfterMilliseconds
            {
                fields.append("retry_after_ms=\(retryAfterMilliseconds)")
            }
            if let unexpectedErrorDomain =
                privateCloud.unexpectedErrorDomain
            {
                fields.append("error_domain=\(unexpectedErrorDomain)")
            }
            if let unexpectedErrorCode = privateCloud.unexpectedErrorCode {
                fields.append("error_code=\(unexpectedErrorCode)")
            }
        }
        return fields.joined(separator: " ")
    }
}

extension PrivateCloudSyncError {
    public var diagnosticFailureCode: DiagnosticFailureCode {
        switch self {
        case .segmentFailure: .statisticsSegmentFailure
        case .disabled: .privateCloudDisabled
        case .cancelled: .privateCloudCancelled
        case .callbackTimedOut: .privateCloudCallbackTimedOut
        case .stopping: .privateCloudStopping
        case .invalidRecord: .privateCloudInvalidRecord
        case .accountSelectionChanged: .privateCloudAccountSelectionChanged
        case .accountSelectionInProgress:
            .privateCloudAccountSelectionInProgress
        case .configurationSelectionChanged:
            .privateCloudConfigurationSelectionChanged
        case .storage(let failure):
            switch failure {
            case .invalidLegacyMetadata:
                .privateCloudStorageInvalidLegacyMetadata
            case .invalidLegacyState: .privateCloudStorageInvalidLegacyState
            case .invalidStoredState: .privateCloudStorageInvalidStoredState
            case .migrationVerificationFailed:
                .privateCloudStorageMigrationVerificationFailed
            case .metadataReadFailed: .privateCloudMetadataReadFailed
            case .metadataWriteFailed: .privateCloudMetadataWriteFailed
            case .stateReadFailed: .privateCloudStateReadFailed
            case .stateWriteFailed: .privateCloudStateWriteFailed
            }
        case .persistenceFailed: .privateCloudPersistenceFailed
        case .nonPrivateDatabase: .privateCloudNonPrivateDatabase
        case .engineUnavailable: .privateCloudEngineUnavailable
        case .cloudKit: .privateCloudKitFailed
        case .unexpected: .privateCloudUnexpected
        }
    }
}

public protocol DiagnosticRecording: Sendable {
    func record(_ event: DiagnosticEvent) async
}

public actor SystemDiagnosticRecorder: DiagnosticRecording {
    public static let shared = SystemDiagnosticRecorder()

    public init() {}

    public func record(_ event: DiagnosticEvent) {
        let logger = Logger(
            subsystem: AppIdentifier,
            category: event.category.rawValue
        )
        logger.log(
            level: event.level.osLogType,
            "\(event.text, privacy: .public)"
        )
    }
}

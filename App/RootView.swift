import BleatCore
import BleatTranscription
import Charts
import Foundation
import SwiftUI
import UniformTypeIdentifiers

let websiteURL = "https://bleat.terminaloutcomes.com"

enum AppDocumentationLink {
    static let openIDSetupGuide = URL(
        string: websiteURL + "/help/oidc-setup/"
    )
}

enum BookDetailPlaybackAction: Equatable {
    case start
    case resume
    case playAgain
    case pause

    static func decide(
        itemID: LibraryItemID,
        currentItemID: LibraryItemID?,
        isPlaybackRequested: Bool,
        progress: LibraryBookProgress?
    ) -> BookDetailPlaybackAction {
        if itemID == currentItemID, isPlaybackRequested {
            return .pause
        }

        guard let progress, progress.progress > 0 else {
            return .start
        }
        return progress.isFinished ? .playAgain : .resume
    }

    var label: String {
        switch self {
        case .start:
            "Start"
        case .resume:
            "Resume"
        case .playAgain:
            "Play Again"
        case .pause:
            "Pause"
        }
    }

    var systemImage: String {
        switch self {
        case .start, .resume, .playAgain:
            "play.fill"
        case .pause:
            "pause.fill"
        }
    }
}

enum AppLifecycleCloudSyncPolicy {
    static func shouldSynchronize(
        wasActive: Bool,
        isActive: Bool
    ) -> Bool {
        wasActive && !isActive
    }
}

// One owner prevents an incoming sync sheet from replacing an unanswered notice.
@MainActor
@Observable
final class CloudPromptPresentation {
    enum Kind: String, Identifiable {
        case storageNotice, accountSelection, configurationConflict
        var id: Self { self }
    }

    struct Entry: Identifiable {
        let id = UUID()
        let kind: Kind
    }

    private(set) var active: Entry?
    private(set) var generation: UInt64 = 0
    private var pending: [Kind] = []
    private(set) var dismissing: Entry?
    private var resolvingID: UUID?
    private var noticeDeferred = false
    private var hasFailure = false

    struct Requests: Equatable {
        let notice: Bool
        let accounts: Bool
        let conflict: Bool
        let failure: Bool
    }

    var isBusy: Bool {
        active != nil || dismissing != nil || resolvingID != nil || hasFailure
    }
    var canPresentFailure: Bool {
        active == nil && dismissing == nil && resolvingID == nil
    }

    func reconcile(
        notice: Bool, accounts: Bool, conflict: Bool, failure: Bool = false
    ) {
        hasFailure = failure
        pending = []
        if notice && !noticeDeferred { pending.append(.storageNotice) }
        if accounts { pending.append(.accountSelection) }
        if conflict { pending.append(.configurationConflict) }
        if let active, !pending.contains(active.kind) { dismiss(active) }
        showNext()
    }

    func deferNotice() {
        noticeDeferred = true
        pending.removeAll { $0 == .storageNotice }
        if let active, active.kind == .storageNotice { dismiss(active) }
    }

    func foreground() { noticeDeferred = false }

    func dismiss(_ entry: Entry, resolving: Bool = false) {
        guard active?.id == entry.id else { return }
        active = nil
        dismissing = entry
        if resolving { resolvingID = entry.id }
    }

    func didDismiss(_ entry: Entry) {
        guard dismissing?.id == entry.id else { return }
        dismissing = nil
        showNext()
    }

    func didResolve(_ entry: Entry) {
        guard resolvingID == entry.id else { return }
        resolvingID = nil
        showNext()
    }

    private func showNext() {
        guard active == nil, dismissing == nil, resolvingID == nil, !hasFailure
        else { return }
        if let next = pending.first {
            generation &+= 1
            active = Entry(kind: next)
        }
    }
}

struct RootView: View {
    @Bindable var model: AppModel
    @State private var navigation = AppNavigationCoordinator()
    @State private var deepLinkInbox = AppDeepLinkInbox.shared
    @State private var isShowingDiagnostics = false
    @State private var cloudAccountSelectionFailure: AppFailure?
    @State private var cloudPrompts = CloudPromptPresentation()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ColourSchemePreference private var colourScheme

    var body: some View {
        Group {
            switch model.phase {
            case .launching:
                LaunchingView(stage: model.launchStage)
                    .tint(colourScheme.color)
            case .signedOut:
                NativeLoginView(model: model).tint(colourScheme.color)
                    .disabled(model.isResettingLocalData)
                    .safeAreaInset(edge: .top) {
                        if let failure = model.localDataResetFailure,
                            case .localDataReset(.bookCovers) = failure.cause
                        {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(
                                    failure.title,
                                    systemImage: failure.systemImage)
                                Text(failure.message)
                                    .accessibilityIdentifier(
                                        "app.resetLocalData.error")
                                Button("Retry Reset") {
                                    Task { await model.resetLocalData() }
                                }
                                .disabled(
                                    model.isResettingLocalData
                                        || model.loginStatus.isSubmitting
                                )
                                .accessibilityIdentifier(
                                    "app.resetLocalData.retry")
                            }
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.regularMaterial)
                        }
                    }
            case .signedIn:
                SignedInView(
                    model: model, navigation: navigation,
                    cloudPrompts: cloudPrompts
                )
                .tint(colourScheme.color)
                #if os(macOS)
                    .id(colourScheme)
                #endif
            case .unavailable(let failure):
                ContentUnavailableView {
                    Label(failure.title, systemImage: failure.systemImage)
                } description: {
                    Text(failure.message)
                } actions: {
                    Button("Try Again") {
                        Task {
                            await model.retryStart()
                        }
                    }
                    .accessibilityIdentifier("app.retry")
                    Button("Diagnostics") {
                        isShowingDiagnostics = true
                    }
                    .accessibilityIdentifier("app.diagnostics")
                }
                .tint(colourScheme.color)
            }
        }
        #if os(iOS)
            .modifier(IPadKeyboardScope(model: model, navigation: navigation))
        #endif
        #if DEBUG || BLEAT_UI_TESTING
            .overlay(alignment: .topTrailing) {
                VStack {
                    if ProcessInfo.processInfo.arguments.contains(
                        "--ui-testing-cloud-account-selection"
                    ), UITestCloudChoiceSyncProbe.shared.completed {
                        Text("Cloud synchronization completed")
                        .accessibilityIdentifier("icloud.fixtureSyncCompleted")
                    }
                    if !model.perfMemoryLabel.isEmpty {
                        Text(model.perfMemoryLabel)
                        .accessibilityIdentifier("perf.memory")
                    }
                    #if os(iOS)
                        if ProcessInfo.processInfo.arguments.contains(
                            "--ui-testing-dynamic-type-audit"
                        ) {
                            Text(String(describing: dynamicTypeSize))
                            .accessibilityIdentifier(
                                "accessibility.dynamicTypeSize")
                            Text(model.playback.state.diagnosticState.rawValue)
                            .accessibilityIdentifier("testing.playback.state")
                        }
                        if ProcessInfo.processInfo.arguments.contains(
                            "--ui-testing-accessibility-audit"
                        ) {
                            Text(
                                legibilityWeight == .bold
                                    ? "enabled" : "disabled"
                            )
                            .accessibilityIdentifier(
                                "accessibility.boldText"
                            )
                            Text(reduceMotion ? "enabled" : "disabled")
                            .accessibilityIdentifier(
                                "accessibility.reduceMotion")
                            Text(
                                colorSchemeContrast == .increased
                                    ? "enabled" : "disabled"
                            )
                            .accessibilityIdentifier(
                                "accessibility.increaseContrast"
                            )
                        }
                    #endif
                }
                .font(.caption2)
                .opacity(0)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if ProcessInfo.processInfo.arguments.contains(
                    "--ui-testing-loaded-playback-failure"
                ), model.playback.hasActiveBook {
                    Button("Fail Playback") {
                        model.playback.fail(.mediaUnavailable)
                    }
                    .accessibilityIdentifier("testing.playback.fail")
                }
                if ProcessInfo.processInfo.arguments.contains(
                    "--ui-testing-delayed-playback-sync"
                ), UITestPlaybackSyncGate.shared.state == .waiting {
                    Button("Complete Sync") {
                        UITestPlaybackSyncGate.shared.release()
                    }
                    .accessibilityIdentifier("testing.playback.completeSync")
                    .accessibilityValue(
                        String(
                            model.playback.runtimeSnapshotForTesting.generation)
                    )
                }
                if ProcessInfo.processInfo.arguments.contains(
                    "--ui-testing-slow-context-download"
                ), UITestContextDownloadGate.shared.isWaiting {
                    Button("Complete Download Preparation") {
                        UITestContextDownloadGate.shared.release()
                    }
                    .accessibilityIdentifier(
                        "testing.download.completePreparation")
                }
            }
        #endif
        .task {
            model.setLiveUpdatesActive(scenePhase == .active)
            model.setRemoteTelemetryForeground(scenePhase == .active)
            await model.start()
            if let route = deepLinkInbox.takePendingRoute() {
                navigation.receive(route: route)
            }
            await navigation.applyPendingRoute(model: model)
        }
        .onOpenURL { url in
            _ = deepLinkInbox.receive(url: url)
        }
        .onChange(of: deepLinkInbox.revision) { _, _ in
            guard let route = deepLinkInbox.takePendingRoute() else {
                return
            }
            navigation.receive(route: route)
            Task { await navigation.applyPendingRoute(model: model) }
        }
        .onChange(of: model.isNavigationReady) { _, ready in
            guard ready else { return }
            Task { await navigation.applyPendingRoute(model: model) }
        }
        .alert(
            "Cannot Open Link",
            isPresented: Binding(
                get: { navigation.deepLinkFailure != nil },
                set: { isPresented in
                    if !isPresented { navigation.deepLinkFailure = nil }
                }
            )
        ) {
            Button("OK") { navigation.deepLinkFailure = nil }
        } message: {
            if let failure = navigation.deepLinkFailure {
                Text(failure.message)
            }
        }
        .onChange(of: cloudPromptCandidates, initial: true) { _, _ in
            reconcileCloudPrompts()
        }
        .sheet(
            item: cloudPromptBinding,
            onDismiss: cloudPromptDismissal
        ) { prompt in
            switch prompt.kind {
            case .storageNotice:
                NavigationStack {
                    Form {
                        Text(SignedInAlert.cloudStorageUpgrade.message)
                        Button("All devices updated — convert history") {
                            model.acknowledgeCloudStorageUpgradeNotice()
                            cloudPrompts.deferNotice()
                        }
                        Button("Later", role: .cancel) {
                            model.deferCloudStorageUpgradeNotice()
                            cloudPrompts.deferNotice()
                        }
                    }
                    .navigationTitle("Cloud storage update")
                }
                .accessibilityIdentifier("cloudStorageUpgradeNotice")
                .interactiveDismissDisabled()
            case .accountSelection:
                CloudAccountSelectionView(
                    candidates: model.cloudAccountConfigurationOptions,
                    onSelect: { selected in
                        let failure =
                            await model.resolveCloudAccountConfigurationOption(
                                selected)
                        if model.pendingCloudServerConfigurationChanges.isEmpty
                        {
                            cloudAccountSelectionFailure = failure
                        }
                        return failure
                    },
                    onCancel: { await model.deferCloudAccountSelection() }
                )
            case .configurationConflict:
                if let conflict = model.pendingCloudConfigurationConflict {
                    CloudConfigurationConflictView(
                        conflict: conflict,
                        onResolve: { resolution in
                            await model.resolveCloudConfigurationConflict(
                                resolution)?.message
                        }
                    )
                    .interactiveDismissDisabled()
                }
            }
        }
        .alert(
            "Cannot Restore iCloud Account",
            isPresented: Binding(
                get: {
                    cloudAccountSelectionFailure != nil
                        && cloudPrompts.canPresentFailure
                },
                set: { isPresented in
                    if !isPresented, cloudPrompts.canPresentFailure {
                        cloudAccountSelectionFailure = nil
                    }
                }
            )
        ) {
            Button("OK") { cloudAccountSelectionFailure = nil }
        } message: {
            if let failure = cloudAccountSelectionFailure {
                Text(failure.message)
            }
        }
        .sheet(isPresented: $isShowingDiagnostics) {
            NavigationStack {
                DiagnosticsView(model: model)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                isShowingDiagnostics = false
                            }
                        }
                    }
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UserDefaults.didChangeNotification
            )
            .receive(on: DispatchQueue.main)
        ) { _ in
            model.reloadRemoteTelemetryConsent()
        }
        .onChange(of: scenePhase) { previousPhase, phase in
            let operation: DiagnosticOperation =
                switch phase {
                case .active: .sceneActive
                case .inactive: .sceneInactive
                case .background: .sceneBackground
                @unknown default: .sceneInactive
                }
            Task {
                await SystemDiagnosticRecorder.shared.record(
                    .completed(operation, category: .app))
            }
            model.setLiveUpdatesActive(phase == .active)
            model.setRemoteTelemetryForeground(phase == .active)
            if phase == .active {
                cloudPrompts.foreground()
                reconcileCloudPrompts()
                model.downloads.reloadSyncedPreferences()
            }
            if AppLifecycleCloudSyncPolicy.shouldSynchronize(
                wasActive: previousPhase == .active,
                isActive: phase == .active
            ) {
                Task {
                    await model.synchronizePrivateCloud()
                }
            }
        }
    }

    private var cloudPromptCandidates: CloudPromptPresentation.Requests {
        .init(
            notice: model.shouldPresentCloudStorageUpgradeNotice(),
            accounts: !model.cloudAccountSelectionDeferred
                && !model.pendingCloudServerConfigurationChanges.isEmpty,
            conflict: model.pendingCloudConfigurationConflict != nil,
            failure: cloudAccountSelectionFailure != nil)
    }

    private func reconcileCloudPrompts() {
        let requests = cloudPromptCandidates
        cloudPrompts.reconcile(
            notice: requests.notice, accounts: requests.accounts,
            conflict: requests.conflict, failure: requests.failure)
    }

    private var cloudPromptDismissal: () -> Void {
        let rendered = cloudPrompts.dismissing ?? cloudPrompts.active
        return {
            guard let rendered else { return }
            reconcileCloudPrompts()
            cloudPrompts.didDismiss(rendered)
        }
    }

    private var cloudPromptBinding: Binding<CloudPromptPresentation.Entry?> {
        let rendered = cloudPrompts.active
        return Binding(
            get: { cloudPrompts.active },
            set: { value in
                guard value == nil, let rendered,
                    cloudPrompts.active?.id == rendered.id
                else { return }
                cloudPrompts.dismiss(
                    rendered, resolving: rendered.kind == .accountSelection)
                if rendered.kind == .accountSelection {
                    Task {
                        cloudAccountSelectionFailure =
                            await model.deferCloudAccountSelection()
                        reconcileCloudPrompts()
                        cloudPrompts.didResolve(rendered)
                    }
                }
            })
    }

}

private struct CloudAccountSelectionView: View {
    let candidates: [CloudAccountConfigurationOption]
    let onSelect: (CloudAccountConfigurationOption) async -> AppFailure?
    let onCancel: () async -> AppFailure?
    @State private var selected: CloudAccountConfigurationOption?
    @State private var isSaving = false
    @State private var selectionFailure: AppFailure?

    var body: some View {
        NavigationStack {
            Form {
                Section("Choose an Account Configuration") {
                    ForEach(Array(candidates.enumerated()), id: \.offset) {
                        _, candidate in
                        Button {
                            selected = candidate
                            selectionFailure = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(
                                    candidate.isCurrent
                                        ? "Current"
                                        : candidate.account.user.username,
                                    systemImage: selected?.matches(candidate)
                                        == true
                                        ? "checkmark.circle.fill"
                                        : "circle"
                                )
                                if candidate.isCurrent {
                                    Text(candidate.account.user.username)
                                }
                                Text(
                                    "Main Server: \(candidate.account.server.url.absoluteString)"
                                )
                                Text(
                                    "Local Server: \(candidate.account.localServer?.url.absoluteString ?? "None")"
                                )
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(
                            "icloud.accountCandidate.\(candidate.isCurrent ? "current." : "")\(candidate.account.id.rawValue)"
                        )
                    }
                }
                .disabled(isSaving)

                if let selectionFailure {
                    Section {
                        Label(
                            selectionFailure.message,
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(
                            "icloud.accountSelection.error")
                    }
                }
            }
            .navigationTitle("Accounts from iCloud")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isSaving = true
                        Task {
                            selectionFailure = await onCancel()
                            isSaving = false
                        }
                    }
                    .disabled(isSaving)
                    .accessibilityIdentifier(
                        "icloud.accountSelection.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Selected") {
                        guard let selected,
                            let currentChoice = candidates.first(where: {
                                $0.matches(selected)
                            })
                        else { return }
                        isSaving = true
                        selectionFailure = nil
                        Task {
                            selectionFailure = await onSelect(currentChoice)
                            isSaving = false
                        }
                    }
                    .disabled(
                        selected == nil
                            || !candidates.contains(where: { candidate in
                                selected?.matches(candidate) == true
                            })
                            || isSaving
                            || selectionFailure?.allowsRetry == false
                    )
                    .accessibilityIdentifier(
                        "icloud.accountSelection.useSelected")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }
}

private struct CloudConfigurationConflictView: View {
    let conflict: CloudConfigurationConflict
    let onResolve: (CloudConfigurationConflictResolution) async -> String?
    @State private var isResolving = false
    @State private var resolutionError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(differences) { difference in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(difference.label)
                                .font(.headline)
                            LabeledContent(
                                "This Device",
                                value: difference.local
                            )
                            LabeledContent(
                                "iCloud",
                                value: difference.iCloud
                            )
                        }
                        .accessibilityElement(children: .combine)
                    }
                } footer: {
                    Text(
                        "Keep This Device uploads this device’s complete settings "
                            + "to iCloud. Use iCloud replaces this device’s settings "
                            + "with the iCloud settings. Future changes still sync."
                    )
                }

                Section {
                    Button("Keep This Device") {
                        beginResolution(.keepThisDevice)
                    }
                    Button("Use iCloud") {
                        beginResolution(.useICloud)
                    }
                }
                .disabled(isResolving)

                if let resolutionError {
                    Section {
                        Label(
                            resolutionError,
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Settings Changed")
        }
    }

    private func beginResolution(
        _ resolution: CloudConfigurationConflictResolution
    ) {
        guard !isResolving else { return }
        isResolving = true
        resolutionError = nil
        Task {
            resolutionError = await onResolve(resolution)
            isResolving = false
        }
    }

    private var differences: [CloudConfigurationDifference] {
        let local = conflict.local
        let cloud = conflict.iCloud
        var values: [CloudConfigurationDifference] = []
        values.appendIfChanged(
            "Playback Speed",
            local: local.defaultPlaybackRate.formatted() + "×",
            iCloud: cloud.defaultPlaybackRate.formatted() + "×"
        )
        values.appendIfChanged(
            "Resume Rewind",
            local: duration(local.resumeRewindSeconds),
            iCloud: duration(cloud.resumeRewindSeconds)
        )
        values.appendIfChanged(
            "Skip Back",
            local: duration(local.skipBackwardSeconds),
            iCloud: duration(cloud.skipBackwardSeconds)
        )
        values.appendIfChanged(
            "Skip Forward",
            local: duration(local.skipForwardSeconds),
            iCloud: duration(cloud.skipForwardSeconds)
        )
        values.appendIfChanged(
            "Previous Headphone Command",
            local: local.previousCommandAction.label,
            iCloud: cloud.previousCommandAction.label
        )
        values.appendIfChanged(
            "Next Headphone Command",
            local: local.nextCommandAction.label,
            iCloud: cloud.nextCommandAction.label
        )
        values.appendIfChanged(
            "Download Network",
            local: networkPolicy(local.downloadNetworkPolicy),
            iCloud: networkPolicy(cloud.downloadNetworkPolicy)
        )
        values.appendIfChanged(
            "Maximum Concurrent Downloads",
            local: String(local.maximumConcurrentDownloads),
            iCloud: String(cloud.maximumConcurrentDownloads)
        )
        values.appendIfChanged(
            "Automatic Download Lookahead",
            local: fileCount(local.automaticDownloadLookahead),
            iCloud: fileCount(cloud.automaticDownloadLookahead)
        )
        values.appendIfChanged(
            "Delete Automatic Downloads",
            local: cleanupPolicy(local.automaticDownloadCleanupPolicy),
            iCloud: cleanupPolicy(cloud.automaticDownloadCleanupPolicy)
        )
        return values
    }

    private func duration(_ seconds: Int) -> String {
        "\(seconds) second\(seconds == 1 ? "" : "s")"
    }

    private func fileCount(_ count: Int) -> String {
        if count == AutomaticDownloadLookaheadPreference.all.rawValue {
            return "All"
        }
        return "\(count) file\(count == 1 ? "" : "s")"
    }

    private func networkPolicy(_ value: String) -> String {
        switch DownloadNetworkPolicy(rawValue: value) {
        case .wifiOnly: "Wi-Fi Only"
        case .allowCellular: "Wi-Fi and Cellular"
        case nil: value
        }
    }

    private func cleanupPolicy(_ value: String) -> String {
        AutomaticDownloadCleanupPolicy(rawValue: value)?.label ?? value
    }
}

private struct CloudConfigurationDifference: Identifiable {
    let label: String
    let local: String
    let iCloud: String

    var id: String { label }
}

extension Array where Element == CloudConfigurationDifference {
    fileprivate mutating func appendIfChanged(
        _ label: String,
        local: String,
        iCloud: String
    ) {
        guard local != iCloud else { return }
        append(
            CloudConfigurationDifference(
                label: label,
                local: local,
                iCloud: iCloud
            )
        )
    }
}

private struct LaunchingView: View {
    let stage: AppLaunchStage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLogoPulsing = false

    private var isUITestLaunch: Bool {
        #if DEBUG || BLEAT_UI_TESTING
            ProcessInfo.processInfo.arguments.contains("--ui-testing-launching")
        #else
            false
        #endif
    }

    var body: some View {
        #if DEBUG || BLEAT_UI_TESTING
            content.onTapGesture {
                guard isUITestLaunch else { return }
                Task { await UITestLaunchGate.shared.release() }
            }
        #else
            content
        #endif
    }

    private var content: some View {
        VStack(spacing: 16) {
            Image("LaunchLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 21))
                .scaleEffect(isLogoPulsing ? 1.04 : 1)
                .opacity(isLogoPulsing ? 1 : 0.94)
                .accessibilityHidden(true)

            Text("Bleat")
                .font(.title.bold())

            ProgressView()

            Text(stage.message)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Starting Bleat. \(stage.message)")
        .accessibilityIdentifier("app.launching")
        .onAppear {
            updateLogoAnimation()
        }
        .onChange(of: reduceMotion) {
            updateLogoAnimation()
        }
        .animation(
            reduceMotion
                ? nil
                : .easeInOut(duration: 1.4).repeatForever(autoreverses: true),
            value: isLogoPulsing
        )
    }

    private func updateLogoAnimation() {
        isLogoPulsing = !reduceMotion && !isUITestLaunch
    }
}

private struct AccountSubmissionButton: View {
    let idleTitle: String
    let status: LoginStatus
    let isDisabled: Bool
    let accessibilityIdentifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let stage = status.submissionStage {
                    ProgressView()
                    Text(stage.label)
                } else {
                    Text(idleTitle)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(isDisabled)
        .accessibilityIdentifier(accessibilityIdentifier)
        .accessibilityLabel(status.submissionStage?.label ?? idleTitle)
    }
}

private struct NativeLoginView: View {
    private enum FocusedField: Hashable {
        case server
        case username
        case password
    }

    @Bindable var model: AppModel
    var navigationTitle = "Bleat"
    var onSignedIn: () -> Void = {}
    var onCancel: (() -> Void)?
    @State private var serverAddress = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isPasswordVisible = false
    @State private var invalidURLErrorMessage: String?
    @State private var autoLaunchedServer: String?
    @FocusState private var focusedField: FocusedField?

    private var isSubmitting: Bool {
        model.loginStatus.isSubmitting
    }

    private var pendingRestoredAccount: ServerAccount? {
        model.pendingRestoredAccount
    }

    private var canSubmit: Bool {
        !serverAddress.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
            && !username.isEmpty
            && !password.isEmpty
            && !isSubmitting
    }

    private var discoveredServer: DiscoveredServer? {
        guard case .loaded(let server) = model.loginDiscovery else {
            return nil
        }
        return server
    }

    private var supportsLocalLogin: Bool {
        discoveredServer?.authenticationMethods.contains(.local) ?? true
    }

    private var supportsOpenIDLogin: Bool {
        discoveredServer?.authenticationMethods.contains(.openID) ?? false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField(
                        "Server URL",
                        text: $serverAddress
                    )
                    .iOSServerURLInput()
                    .focused($focusedField, equals: .server)
                    .submitLabel(.next)
                    .onSubmit {
                        focusedField = supportsLocalLogin ? .username : nil
                    }
                    .accessibilityLabel("Server URL")
                    .accessibilityIdentifier("login.server")
                    .disabled(pendingRestoredAccount != nil)

                    nearbyServers
                }

                if supportsOpenIDLogin {
                    Section {
                        Button(
                            discoveredServer?.authenticationFormData?
                                .openIDButtonText
                                ?? "Sign in with OpenID"
                        ) {
                            let submittedServerAddress = serverAddress
                            Task {
                                if await model.loginWithOpenID(
                                    serverAddress: submittedServerAddress
                                ) {
                                    onSignedIn()
                                }
                            }
                        }
                        .disabled(isSubmitting)
                        .accessibilityIdentifier("login.openid")
                        // the if-let is here because the URL is a result not a constant, so it may not be available at the time of rendering in weird ways
                        if let setupGuideURL =
                            AppDocumentationLink.openIDSetupGuide
                        {
                            Link(destination: setupGuideURL) {
                                Label(
                                    "OpenID Setup Guide",
                                    systemImage: "questionmark.circle"
                                )
                            }
                            .accessibilityIdentifier(
                                "login.openidSetupGuide"
                            )
                        }
                    }
                }

                if supportsLocalLogin {
                    Section("Account") {
                        TextField("Username", text: $username)
                            .textContentType(.username)
                            .iOSNoAutocapitalization()
                            .focused($focusedField, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .password }
                            .accessibilityLabel("Username")
                            .accessibilityIdentifier("login.username")
                            .disabled(pendingRestoredAccount != nil)
                        if isPasswordVisible {
                            TextField("Password", text: $password)
                                .textContentType(.password)
                                .focused($focusedField, equals: .password)
                                .submitLabel(.done)
                                .onSubmit { focusedField = nil }
                                .accessibilityLabel("Password")
                                .accessibilityIdentifier("login.password")
                        } else {
                            SecureField("Password", text: $password)
                                .textContentType(.password)
                                .focused($focusedField, equals: .password)
                                .submitLabel(.done)
                                .onSubmit { focusedField = nil }
                                .accessibilityLabel("Password")
                                .accessibilityIdentifier("login.password")

                        }
                        Button {
                            isPasswordVisible.toggle()
                        } label: {
                            Label(
                                isPasswordVisible
                                    ? "Hide password" : "Show password",
                                systemImage: isPasswordVisible
                                    ? "eye.slash" : "eye"
                            )

                        }
                        .accessibilityLabel(
                            isPasswordVisible
                                ? "Hide password" : "Show password"
                        )
                    }
                }

                if case .failed(let failure) = model.loginStatus {
                    Section {
                        Label(failure.title, systemImage: failure.systemImage)
                        Text(failure.message)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("login.error")
                    }
                }

                if pendingRestoredAccount == nil,
                    model.accounts.isEmpty,
                    model.privateCloudSyncAvailable,
                    model.privateCloudSyncEnabled
                {
                    Section {
                        Button {
                            Task { await model.synchronizePrivateCloud() }
                        } label: {
                            if case .synchronizing =
                                model.cloudAccountRestoreState
                            {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Syncing from iCloud…")
                                }
                            } else {
                                Label(
                                    "Sync from iCloud",
                                    systemImage: "icloud.and.arrow.down"
                                )
                            }
                        }
                        .disabled(
                            model.cloudAccountRestoreState == .synchronizing
                        )
                        .accessibilityIdentifier("login.icloudSync")
                        if case .noAccounts = model.cloudAccountRestoreState {
                            Text("No accounts found in iCloud")
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier(
                                    "login.icloudSync.empty"
                                )
                        }
                        if case .failed(let failure) =
                            model.cloudAccountRestoreState
                        {
                            Label(
                                failure.title, systemImage: failure.systemImage)
                            Text(failure.message)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier(
                                    "login.icloudSync.error"
                                )
                        }
                    }
                }

                Section {
                    AccountSubmissionButton(
                        idleTitle: pendingRestoredAccount == nil
                            ? "Sign In" : "Continue Restore",
                        status: model.loginStatus,
                        isDisabled: !canSubmit || !supportsLocalLogin,
                        accessibilityIdentifier: "login.submit",
                        action: submit
                    )
                    if let pendingRestoredAccount {
                        Button("Use a Different Account", role: .destructive) {
                            Task {
                                _ = await model.removeAccount(
                                    pendingRestoredAccount,
                                    scope: .thisDevice
                                )
                            }
                        }
                        .disabled(isSubmitting)
                        .accessibilityIdentifier(
                            "login.restore.useDifferentAccount"
                        )
                    }
                }

                Section {
                    NavigationLink {
                        DiagnosticsView(model: model)
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                    .accessibilityIdentifier("login.diagnostics")

                }

            }
            .accessibilityIdentifier("login.form")
            #if os(macOS)
                .safeAreaInset(edge: .top, spacing: 0) {
                    Text("Please log into a server")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 48)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("login.subtitle")
                }
            #endif
            .navigationTitle(navigationTitle)
            .task {
                model.startNearbyServerDiscovery()
                if let pending = pendingRestoredAccount {
                    serverAddress = pending.server.url.absoluteString
                    username = pending.user.username
                }
            }
            .task(id: serverAddress) {
                try? await Task.sleep(for: .milliseconds(300))
                await model.discoverLoginServer(serverAddress)
            }
            .onChange(of: model.loginDiscovery) { _, state in
                guard case .loaded(let discovered) = state,
                    discovered.authenticationFormData?.openIDAutoLaunch == true,
                    autoLaunchedServer != discovered.baseURL.url.absoluteString
                else {
                    return
                }
                autoLaunchedServer = discovered.baseURL.url.absoluteString
                let submittedServerAddress = serverAddress
                Task {
                    if await model.loginWithOpenID(
                        serverAddress: submittedServerAddress
                    ) {
                        onSignedIn()
                    }
                }
            }
            .onDisappear {
                model.cancelNearbyServerDiscovery()
            }
            .onChange(of: model.nearbyServerDiscoveryState) {
                _, state in
                guard
                    serverAddress.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ).isEmpty,
                    case .results(let results) = state,
                    let first = results.first
                else {
                    return
                }
                serverAddress = first.server.baseURL.url.absoluteString
            }
            .toolbar {
                if let onCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                }
            }
            .alert(
                "Invalid URL",
                isPresented: .constant(invalidURLErrorMessage != nil),
                actions: {
                    Button("OK") {
                        invalidURLErrorMessage = nil
                    }
                },
                message: {
                    if let message = invalidURLErrorMessage {
                        Text(message)
                    }
                }
            )
        }
    }

    @ViewBuilder
    private var nearbyServers: some View {
        switch model.nearbyServerDiscoveryState {
        case .idle, .searching:
            HStack(spacing: 8) {
                ProgressView()
                Text("Looking for nearby servers")
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("login.nearby.searching")
        case .results(let results):
            ForEach(results) { result in
                Button {
                    serverAddress =
                        result.server.baseURL.url.absoluteString
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.name)
                                .foregroundStyle(.primary)
                            Text(
                                result.server.baseURL.url.absoluteString
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if serverAddress
                            == result.server.baseURL.url.absoluteString
                        {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .accessibilityLabel(
                    "Use \(result.name), \(result.server.baseURL.url.absoluteString)"
                )
                .accessibilityIdentifier("login.nearby.server")
            }
        case .noResults:
            VStack(alignment: .leading, spacing: 8) {
                Text("No nearby servers found")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("login.nearby.noResults")
                retryDiscoveryButton
            }
        case .failed(let failure):
            VStack(alignment: .leading, spacing: 8) {
                Text(failure.title)
                    .font(.headline)
                Text(failure.message)
                    .foregroundStyle(.secondary)
                retryDiscoveryButton
            }
            .accessibilityIdentifier("login.nearby.error")
        }
    }

    private var retryDiscoveryButton: some View {
        Button("Try Again") {
            model.startNearbyServerDiscovery()
        }
        .accessibilityIdentifier("login.nearby.retry")
    }

    private func submit() {
        let submittedServerAddress = serverAddress
        let submittedUsername = username
        let submittedPassword = password

        // Client-side URL validation: must start with https://
        guard let url = URL(string: submittedServerAddress),
            url.scheme?.lowercased() == "https",
            let host = url.host, !host.isEmpty
        else {
            invalidURLErrorMessage = "URL must start with https://"
            return
        }

        Task {
            let signedIn: Bool
            if pendingRestoredAccount != nil {
                signedIn = await model.authenticatePendingRestoredAccount(
                    password: submittedPassword
                )
            } else {
                signedIn = await model.login(
                    serverAddress: submittedServerAddress,
                    username: submittedUsername,
                    password: submittedPassword
                )
            }
            if signedIn {
                onSignedIn()
                password = ""
            }
        }
    }
}

private struct OfflineDownloadsSheet: View {
    @Bindable var model: AppModel
    @State private var showPlayer = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            DownloadsView(model: model)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if model.playback.showsMiniPlayer {
                        MiniPlayerView(
                            playback: model.playback,
                            containerHeight: geometry.size.height,
                            foreground: miniPlayerForeground
                        ) {
                            showPlayer = true
                        }
                    }
                }
        }
        .onChange(of: model.playback.hasActiveBook) { _, hasActiveBook in
            if !hasActiveBook { showPlayer = false }
        }
        .sheet(isPresented: $showPlayer) {
            NowPlaying(
                playback: model.playback,
                retryPlayback: { await model.retryFailedPlayback() }
            )
        }
    }

    private var miniPlayerForeground: Color {
        colorScheme == .light ? .black : .white
    }
}

enum AccountEditorCredentialKind: Equatable {
    case username, password

    #if os(macOS)
        var contentType: NSTextContentType? {
            // macOS 27 AutoFill can throw during observer cleanup while an
            // account sheet closes, leaving a visually stranded modal. Avoid
            // registering these sheet fields with that framework until the
            // native focus/dismissal regression is verified on a fixed OS.
            if #available(macOS 27, *) { return nil }
            return self == .username ? .username : .password
        }
    #else
        var contentType: UITextContentType? {
            self == .username ? .username : .password
        }
    #endif
}

struct AccountEditorCredentialFields: View {
    @Binding var username: String
    @Binding var password: String

    var body: some View {
        Group {
            TextField("Username", text: $username)
                .textContentType(
                    AccountEditorCredentialKind.username.contentType
                )
                .iOSNoAutocapitalization()
                .accessibilityIdentifier("accountEditor.username")
            SecureField("Password", text: $password)
                .textContentType(
                    AccountEditorCredentialKind.password.contentType
                )
                .accessibilityIdentifier("accountEditor.password")
        }
    }
}

private struct AccountEditorView: View {
    @Bindable var model: AppModel
    let account: ServerAccount
    let onSaved: () -> Void
    let onCancel: () -> Void
    @State private var serverAddress: String
    @State private var localServerAddress: String
    @State private var username: String
    @State private var password = ""
    @State private var localValidationFailure: AppFailure?
    @State private var showRemoveAccountConfirmation = false
    @State private var pendingRemovalScope: AccountRemovalScope?

    init(
        model: AppModel,
        account: ServerAccount,
        onSaved: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.model = model
        self.account = account
        self.onSaved = onSaved
        self.onCancel = onCancel
        _serverAddress = State(initialValue: account.server.url.absoluteString)
        _localServerAddress = State(
            initialValue: account.localServer?.url.absoluteString ?? ""
        )
        _username = State(initialValue: account.user.username)
    }

    private var isSubmitting: Bool {
        model.loginStatus.isSubmitting
    }

    private var canSubmit: Bool {
        !serverAddress.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
            && !username.isEmpty
            && (username == account.user.username || !password.isEmpty)
            && !isSubmitting
    }

    private var currentAccount: ServerAccount {
        model.accounts.first(where: { $0.id == account.id }) ?? account
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Servers") {
                    TextField(
                        "Primary server URL",
                        text: $serverAddress
                    )
                    .iOSServerURLInput()
                    .accessibilityIdentifier("accountEditor.server")

                    TextField(
                        "Local server URL (optional)",
                        text: $localServerAddress
                    )
                    .iOSServerURLInput()
                    .accessibilityIdentifier("accountEditor.localServer")

                    if currentAccount.localServer != nil {
                        LabeledContent(
                            "Local server",
                            value: currentAccount.localServerValidated
                                ? "Validated" : "Not yet validated"
                        )
                    }
                }

                credentialsSection

                if case .failed(let failure) = model.loginStatus {
                    Section {
                        Label(failure.title, systemImage: failure.systemImage)
                        Text(failure.message)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier(
                                "accountEditor.error"
                            )
                    }
                }

                Section {
                    AccountSubmissionButton(
                        idleTitle: "Save",
                        status: model.loginStatus,
                        isDisabled: !canSubmit,
                        accessibilityIdentifier: "accountEditor.save",
                        action: { submit() }
                    )
                }

                if account.supportsOpenIDAuthentication,
                    model.account?.id == account.id
                {
                    Section {
                        Button("Sign in with OpenID") {
                            Task {
                                if await model.reauthenticateWithOpenID() {
                                    onSaved()
                                }
                            }
                        }
                        .disabled(isSubmitting)
                        .accessibilityIdentifier("accountEditor.openid")
                    }
                }

                if model.account?.id != account.id {
                    Section {
                        Button("Use This Account") {
                            Task {
                                await model.switchAccount(to: account)
                                onSaved()
                            }
                        }
                        .disabled(model.accountActionStatus == .switching)
                        .accessibilityIdentifier("accountEditor.activate")
                    }
                }

                Section {
                    Button("Remove Account", role: .destructive) {
                        showRemoveAccountConfirmation = true
                    }
                    .disabled(model.accountActionStatus == .removing)
                    .accessibilityIdentifier("accountEditor.removeAccount")
                }

                if case .failed(let failure) = model.accountActionStatus {
                    Section {
                        Label(failure.title, systemImage: failure.systemImage)
                        Text(failure.message)
                            .foregroundStyle(.red)
                    }
                }
            }
            .accessibilityIdentifier("accountEditor.form")
            .navigationTitle("Edit Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
            .confirmationDialog(
                "Local server could not be verified",
                isPresented: Binding(
                    get: { localValidationFailure != nil },
                    set: { isPresented in
                        if !isPresented {
                            localValidationFailure = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button("Save Without Local Verification") {
                    localValidationFailure = nil
                    submit(allowUnvalidatedLocalServer: true)
                }
                Button("Cancel", role: .cancel) {
                    localValidationFailure = nil
                }
            } message: {
                if let localValidationFailure {
                    Text(
                        "\(localValidationFailure.message) The primary details can still be saved. The local address will be kept but disabled until it can be verified."
                    )
                }
            }
            .confirmationDialog(
                "Remove Account?",
                isPresented: $showRemoveAccountConfirmation,
                titleVisibility: .visible
            ) {
                Button("Only on This Device", role: .destructive) {
                    pendingRemovalScope = .thisDevice
                }
                if model.privateCloudSyncEnabled {
                    Button("On All Devices", role: .destructive) {
                        pendingRemovalScope = .allDevices
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Choose where Bleat removes this saved account.")
            }
            .confirmationDialog(
                "Keep Listening History?",
                isPresented: Binding(
                    get: { pendingRemovalScope != nil },
                    set: { presented in
                        if !presented {
                            pendingRemovalScope = nil
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                removalDataButtons
                Button("Cancel", role: .cancel) {
                    pendingRemovalScope = nil
                }
            } message: {
                Text(removalDataMessage)
            }
        }
    }

    private var credentialsSection: some View {
        Section {
            AccountEditorCredentialFields(
                username: $username, password: $password)
        } header: {
            Text("Credentials")
        } footer: {
            Text("Leave password blank to keep the existing saved credentials.")
            #if os(macOS)
                if #available(macOS 27, *) {
                    Text(
                        "Password AutoFill is temporarily unavailable in this editor on this macOS version. You can paste a replacement password."
                    )
                    .accessibilityIdentifier(
                        "accountEditor.autofillUnavailable")
                }
            #endif
        }
    }

    private func submit(allowUnvalidatedLocalServer: Bool = false) {
        let submittedPassword = password
        Task {
            let result = await model.updateAccount(
                account,
                serverAddress: serverAddress,
                localServerAddress: localServerAddress,
                username: username,
                password: submittedPassword,
                allowUnvalidatedLocalServer: allowUnvalidatedLocalServer
            )
            switch result {
            case .saved:
                password = ""
                onSaved()
            case .localServerValidationFailed(let failure):
                localValidationFailure = failure
            case .failed:
                break
            }
        }
    }

    @ViewBuilder
    private var removalDataButtons: some View {
        Button("Keep Listening History", role: .destructive) {
            removeAccount(statistics: .keep)
        }
        Button("Delete Listening History", role: .destructive) {
            removeAccount(statistics: .delete)
        }
    }

    private var removalDataMessage: String {
        "This removes the account and its downloaded books from this device. Choose whether to keep its listening history."
    }

    private func removeAccount(
        statistics statisticsDisposition: AccountStatisticsDisposition
    ) {
        guard let scope = pendingRemovalScope else {
            return
        }
        pendingRemovalScope = nil
        Task {
            if await model.removeAccount(
                account,
                scope: scope,
                statistics: statisticsDisposition
            ) {
                onSaved()
            }
        }
    }
}

struct DiagnosticsView: View {
    @Bindable var model: AppModel
    private let metadata = AppMetadata()

    var body: some View {
        List {
            Section("App") {
                LabeledContent(
                    "Version",
                    value: metadata.version
                )
                LabeledContent("Compiled", value: metadata.formattedCompileDate)
                    .monospacedDigit()
                LabeledContent("Developer", value: metadata.developerName)
                LabeledContent("Bundle ID", value: metadata.bundleIdentifier)
                LabeledContent(
                    "Git Commit",
                    value: metadata.gitCommit
                )
                LabeledContent(
                    "Operating System",
                    value: PlatformDevice.operatingSystem
                )
                LabeledContent("State", value: model.phase.diagnosticsLabel)
            }

            Section("Listening History") {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    ListeningHistoryUpgradeDiagnosticsRows(
                        status: model.cloudStorageUpgradeNoticeDiagnostic(
                            now: context.date))
                }
            }

            Section("Server") {
                LabeledContent(
                    "Version",
                    value: model.account?.serverVersion ?? "Unavailable"
                )
                .accessibilityIdentifier(
                    "diagnostics.serverVersion"
                )
                LabeledContent(
                    "Connection",
                    value: model.account?.connectionState.diagnosticsLabel
                        ?? "No active account"
                )
                LabeledContent(
                    "Saved Accounts",
                    value: String(model.accounts.count)
                )
                LabeledContent(
                    "Last Server Activity",
                    value:
                        model.endpointDiagnostics?.lastConnection?
                        .diagnosticsLabel
                        ?? "Not recorded this launch"
                )
                .accessibilityIdentifier(
                    "diagnostics.lastServerConnection"
                )
                LabeledContent(
                    "Last Authentication",
                    value:
                        model.endpointDiagnostics?.authentication?
                        .diagnosticsLabel
                        ?? "Not recorded this launch"
                )
                .accessibilityIdentifier(
                    "diagnostics.authenticationEndpoint"
                )
                LabeledContent(
                    "Last API Connection",
                    value:
                        model.endpointDiagnostics?.api?.diagnosticsLabel
                        ?? "Not recorded this launch"
                )
                .accessibilityIdentifier("diagnostics.apiEndpoint")
                LabeledContent(
                    "WebSocket",
                    value: model.endpointDiagnostics?.webSocket.diagnosticsLabel
                        ?? "No active account"
                )
                .accessibilityIdentifier("diagnostics.webSocketEndpoint")
                LabeledContent(
                    "WebSocket State",
                    value: model.liveUpdateConnectionState.diagnosticsLabel
                )
                .accessibilityIdentifier("diagnostics.webSocketState")
            }

            Section("Activity") {
                LabeledContent(
                    "Libraries", value: model.libraries.diagnosticsLabel)
                LabeledContent(
                    "Home", value: model.homeShelves.diagnosticsLabel)
                LabeledContent(
                    "Search", value: model.searchResults.diagnosticsLabel)
                LabeledContent(
                    "Playback", value: model.playback.state.diagnosticsLabel)
                LabeledContent(
                    "Playback Sync",
                    value: model.playback.syncState.diagnosticsLabel
                )
                LabeledContent(
                    "Downloads",
                    value: String(model.downloads.records.count)
                )
            }

            if !model.activeDiagnosticErrorCodes.isEmpty {
                Section("Active Errors") {
                    ForEach(model.activeDiagnosticErrorCodes, id: \.self) {
                        code in
                        Text(code)
                    }
                }
            }

            Section("Network") {
                NavigationLink {
                    BonjourTroubleshooterView(model: model)
                } label: {
                    Label(
                        "Bonjour Troubleshooter",
                        systemImage: "bonjour"
                    )
                }
                .accessibilityIdentifier(
                    "diagnostics.bonjourTroubleshooter"
                )
            }

            RemoteTelemetryDiagnosticsSection(model: model)
        }
        #if os(macOS)
            .frame(minWidth: 480, minHeight: 420)
        #endif
        .navigationTitle("Diagnostics")
        .task {
            async let endpointRefresh: Void = model.refreshEndpointDiagnostics()
            async let tokenAvailabilityMonitor: Void =
                model.monitorRemoteTelemetryTokenAvailability()
            _ = await (endpointRefresh, tokenAvailabilityMonitor)
        }
    }
}

private struct ListeningHistoryUpgradeDiagnosticsRows: View {
    let status: CloudStorageUpgradeNoticeDiagnostic

    private var statusLabel: String {
        switch status {
        case .notNeeded: "Not needed"
        case .confirmed: "Confirmed"
        case .pending: "Pending"
        case .snoozed: "Snoozed"
        case .snoozeExpired: "Pending (snooze expired)"
        }
    }

    var body: some View {
        LabeledContent("Migration Prompt", value: statusLabel)
        switch status {
        case .snoozed(let deadline):
            LabeledContent(
                "Snoozed Until",
                value: deadline.formatted(date: .abbreviated, time: .shortened)
            )
        case .snoozeExpired(let deadline):
            LabeledContent(
                "Snooze Expired",
                value: deadline.formatted(date: .abbreviated, time: .shortened)
            )
        case .notNeeded, .confirmed, .pending:
            EmptyView()
        }
    }
}

enum SignedInAlert: Equatable {
    case cloudStorageUpgrade
    case series(AppFailure)
    case cellular(PendingCellularDownload)
    case playback(AppFailure)
    case bookAction(BookActionContextFailure)
    case progress(AppFailure)

    enum Source: Hashable {
        case series, cellular, playback, bookAction, progress,
            cloudStorageUpgrade
    }

    var source: Source {
        switch self {
        case .cloudStorageUpgrade: .cloudStorageUpgrade
        case .series: .series
        case .cellular: .cellular
        case .playback: .playback
        case .bookAction: .bookAction
        case .progress: .progress
        }
    }

    var title: String {
        switch self {
        case .cloudStorageUpgrade: "Cloud storage update"
        case .series(let failure), .playback(let failure),
            .progress(let failure):
            failure.title
        case .cellular: "Allow Cellular Download?"
        case .bookAction(let failure): failure.title
        }
    }

    var message: String {
        switch self {
        case .cloudStorageUpgrade:
            "Update every device to Bleat \(CloudStorageUpgradeNotice.canonicalSegmentsIntroducedInVersion) or later before confirming. Bleat will combine compatible older listening records into continuous segments, retain measured listening totals and meaningful playback boundaries, and remove original records only after iCloud confirms their replacements. Small timer checkpoints are not retained. Custom resets that cut a combined segment require a wider range. Confirmation enables this conversion and cleanup on this device."
        case .series(let failure), .playback(let failure),
            .progress(let failure):
            failure.message
        case .cellular(let pending):
            "\(pending.detail.title) is \(ByteCountFormatter.string(fromByteCount: pending.expectedBytes, countStyle: .file)). It may use cellular data."
        case .bookAction(let failure): failure.message
        }
    }
}

@MainActor
@Observable
final class SignedInAlertQueue {
    struct Entry: Identifiable {
        let id = UUID()
        let alert: SignedInAlert
    }

    private(set) var active: Entry?
    private var pending: [Entry] = []
    private var observed: [SignedInAlert.Source: SignedInAlert] = [:]

    func reconcile(_ candidates: [SignedInAlert]) {
        let current = Dictionary(
            uniqueKeysWithValues: candidates.map { ($0.source, $0) }
        )
        pending.removeAll { current[$0.alert.source] != $0.alert }
        if let active, current[active.alert.source] != active.alert {
            self.active = nil
        }
        for candidate in candidates {
            guard observed[candidate.source] != candidate else { continue }
            pending.append(Entry(alert: candidate))
        }
        observed = current
        showNext()
    }

    func finish(_ entry: Entry) {
        guard active?.id == entry.id else { return }
        active = nil
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.showNext()
        }
    }

    func reset(ignoring candidates: [SignedInAlert] = []) {
        active = nil
        pending = []
        observed = Dictionary(
            uniqueKeysWithValues: candidates.filter {
                $0.source != .cloudStorageUpgrade
            }.map { ($0.source, $0) }
        )
    }

    private func showNext() {
        guard active == nil, !pending.isEmpty else { return }
        active = pending.removeFirst()
    }
}

private struct SignedInView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    let cloudPrompts: CloudPromptPresentation
    @State private var playbackFailure: AppFailure?
    @State private var resumeSignInAccount: ServerAccount?
    @State private var signInAfterPlayerDismissal = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var bookActionPresentation =
        BookActionContextPresentation()
    @State private var alertQueue = SignedInAlertQueue()
    @State private var handledFinishedProgressConflictID: UUID?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            #if os(macOS)
                VStack(spacing: 0) {
                    TopTabBar(selection: $navigation.selectedTab)
                    macTabs(containerHeight: geometry.size.height)
                }
            #else
                mobileTabs(containerHeight: geometry.size.height)
            #endif
        }
        .onChange(of: model.playback.hasActiveBook) { _, hasActiveBook in
            if !hasActiveBook { navigation.showsPlayer = false }
        }
        .sheet(
            isPresented: $navigation.showsPlayer,
            onDismiss: {
                navigation.keyboardPlayerDidDismiss()
                if signInAfterPlayerDismissal {
                    signInAfterPlayerDismissal = false
                    resumeSignInAccount = model.account
                }
            }
        ) {
            if let accountID = model.playback.accountID,
                let libraryID = model.playback.libraryID,
                let itemID = model.playback.itemID
            {
                NowPlaying(
                    playback: model.playback,
                    retryPlayback: { await model.retryFailedPlayback() },
                    signIn: {
                        signInAfterPlayerDismissal = true
                        navigation.showsPlayer = false
                    }
                ) {
                    openPlayingBook(
                        accountID: accountID,
                        libraryID: libraryID,
                        itemID: itemID
                    )
                }
            } else {
                NowPlaying(
                    playback: model.playback,
                    retryPlayback: { await model.retryFailedPlayback() },
                    signIn: {
                        signInAfterPlayerDismissal = true
                        navigation.showsPlayer = false
                    }
                )
            }

        }
        .sheet(item: $resumeSignInAccount) { account in
            AccountEditorView(model: model, account: account) {
                resumeSignInAccount = nil
                Task { _ = await model.retryFailedPlayback() }
            } onCancel: {
                resumeSignInAccount = nil
            }
        }
        .sheet(item: bookActionPresentation.requestBinding) { request in
            BookActionPreparationView(
                model: model,
                request: request,
                presentation: bookActionPresentation
            )
        }
        .confirmationDialog(
            "Download \(model.pendingSeriesDownload?.destination.name ?? "Series")?",
            isPresented: Binding(
                get: { model.pendingSeriesDownload != nil },
                set: { presented in
                    if !presented, model.pendingSeriesDownload != nil {
                        model.cancelPendingSeriesDownload()
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            if let request = model.pendingSeriesDownload {
                Button("Download \(request.books.count) Books") {
                    model.confirmPendingSeriesDownload()
                }
            }
            Button("Cancel", role: .cancel) {
                model.cancelPendingSeriesDownload()
            }
        } message: {
            Text(
                "Existing downloads will be kept. Each book will follow your current download network policy."
            )
        }
        .confirmationDialog(
            model.presentedFinishedProgressConflict?.reason
                == .missingCheckpoint
                ? "Review Progress" : "Progress Changed",
            isPresented: finishedProgressConflictBinding,
            titleVisibility: .visible,
            presenting: model.presentedFinishedProgressConflict
        ) { conflict in
            Button(
                conflict.intendedFinished
                    ? "Mark Finished on Server" : "Mark Unfinished on Server"
            ) {
                handledFinishedProgressConflictID = conflict.id
                Task {
                    await model.resolveFinishedProgressConflict(
                        id: conflict.id, choice: .keepDevice)
                }
            }
            Button("Keep Server Progress") {
                handledFinishedProgressConflictID = conflict.id
                Task {
                    await model.resolveFinishedProgressConflict(
                        id: conflict.id, choice: .useServer)
                }
            }
            Button("Cancel", role: .cancel) {
                handledFinishedProgressConflictID = conflict.id
                Task {
                    await model.resolveFinishedProgressConflict(
                        id: conflict.id, choice: .cancel)
                }
            }
        } message: { conflict in
            Text(finishedProgressConflictMessage(conflict))
        }
        .alert(item: alertBinding) { entry in
            switch entry.alert {
            case .cloudStorageUpgrade:
                Alert(
                    title: Text(entry.alert.title),
                    message: Text(entry.alert.message),
                    primaryButton: .default(
                        Text("All devices updated — convert history")
                    ) {
                        model.acknowledgeCloudStorageUpgradeNotice()
                        alertQueue.finish(entry)
                    },
                    secondaryButton: .cancel(Text("Later")) {
                        // Keep the durable notice pending. The queue defers it
                        // until another foreground presentation or relaunch.
                        alertQueue.finish(entry)
                    })
            case .cellular:
                Alert(
                    title: Text(entry.alert.title),
                    message: Text(entry.alert.message),
                    primaryButton: .default(Text("Download")) {
                        dismissAlert(entry, confirmCellular: true)
                    },
                    secondaryButton: .cancel(Text("Cancel")) {
                        dismissAlert(entry)
                    }
                )
            case .playback(let failure)
            where model.selectionResumeFailure != nil:
                switch failure.playbackRecoveryAction {
                case .retry, .signIn:
                    Alert(
                        title: Text(failure.title),
                        message: Text(failure.message),
                        primaryButton: .default(
                            Text(
                                failure.playbackRecoveryAction == .signIn
                                    ? "Sign In" : "Retry")
                        ) {
                            dismissAlert(entry)
                            if failure.playbackRecoveryAction == .signIn {
                                resumeSignInAccount = model.account
                            } else {
                                Task { _ = await model.retryFailedPlayback() }
                            }
                        },
                        secondaryButton: .cancel(Text("Cancel")) {
                            dismissAlert(entry)
                        })
                case .dismiss:
                    Alert(
                        title: Text(failure.title),
                        message: Text(failure.message),
                        dismissButton: .default(Text("OK")) {
                            dismissAlert(entry)
                        })
                }
            default:
                Alert(
                    title: Text(entry.alert.title),
                    message: Text(entry.alert.message),
                    dismissButton: .default(Text("OK")) {
                        dismissAlert(entry)
                    }
                )
            }
        }
        .accessibilityIdentifier("app.signedIn")
        .environment(bookActionPresentation)
        .onChange(of: model.account?.id) {
            bookActionPresentation.dismiss()
            playbackFailure = nil
            alertQueue.reset(
                ignoring: alertCandidates.filter { $0.source != .cellular })
            alertQueue.reconcile(alertCandidates)
        }
        .onChange(of: alertCandidates) { _, candidates in
            alertQueue.reconcile(candidates)
        }
        .onAppear {
            #if DEBUG || BLEAT_UI_TESTING
                if UITestAppService.seedsSignedInAlerts {
                    playbackFailure = AppFailure(
                        .openPlayback, .mediaUnavailable)
                    bookActionPresentation.presentDownloadFailure(
                        AppFailure(.download, .serverUnavailable)
                    )
                }
            #endif
            alertQueue.reconcile(alertCandidates)
        }
    }

    private func finishedProgressConflictMessage(
        _ conflict: FinishedProgressConflict
    ) -> String {
        let reason =
            conflict.reason == .missingCheckpoint
            ? "This device hasn’t confirmed the server’s progress yet."
            : "Server progress changed since this device last confirmed it."
        let server =
            conflict.server.progress.map {
                "\($0.isFinished ? "Finished" : "Unfinished"), at \($0.currentTime.formatted(.number.precision(.fractionLength(0)))) seconds"
            } ?? "No saved server progress"
        return
            "\(conflict.book.title): \(reason) This device requests \(conflict.intendedFinished ? "Finished" : "Unfinished"). Server: \(server). No progress has been changed. Choose which state to keep."
    }

    private var finishedProgressConflictBinding: Binding<Bool> {
        let presentedID = model.presentedFinishedProgressConflict?.id
        return Binding(
            get: { model.presentedFinishedProgressConflict != nil },
            set: { presented in
                guard !presented, let presentedID,
                    handledFinishedProgressConflictID != presentedID
                else { return }
                Task { @MainActor in
                    // Only an implicit dismissal cancels. A button records its
                    // exact request synchronously before beginning async work;
                    // an older dismissal cannot consume a replacement prompt.
                    await model.resolveFinishedProgressConflict(
                        id: presentedID, choice: .cancel)
                }
            })
    }

    private var alertCandidates: [SignedInAlert] {
        var candidates: [SignedInAlert] = []
        if let failure = model.seriesDownloadFailure {
            candidates.append(.series(failure))
        }
        if let pending = model.downloads.pendingCellularDownload {
            candidates.append(.cellular(pending))
        }
        if scenePhase == .active, let failure = model.selectionResumeFailure {
            candidates.append(.playback(failure))
        } else if let playbackFailure {
            candidates.append(.playback(playbackFailure))
        }
        if let failure = bookActionPresentation.failure {
            candidates.append(.bookAction(failure))
        }
        if let failure = model.bookProgressFailure {
            candidates.append(.progress(failure))
        }
        return candidates
    }

    private var alertBinding: Binding<SignedInAlertQueue.Entry?> {
        let renderedEntry = alertQueue.active
        let renderedCloudGeneration = cloudPrompts.generation
        return Binding(
            get: { cloudPrompts.isBusy ? nil : alertQueue.active },
            set: { entry in
                // A root-owned cloud presentation suspends this alert, not its request.
                guard !cloudPrompts.isBusy else { return }
                if entry == nil, let active = renderedEntry {
                    Task { @MainActor in
                        await Task.yield()
                        guard !cloudPrompts.isBusy,
                            cloudPrompts.generation == renderedCloudGeneration
                        else { return }
                        dismissAlert(active)
                    }
                }
            }
        )
    }

    private func dismissAlert(
        _ entry: SignedInAlertQueue.Entry,
        confirmCellular: Bool = false
    ) {
        guard alertQueue.active?.id == entry.id else { return }
        switch entry.alert {
        case .cloudStorageUpgrade:
            // Only explicit upgrade confirmation acknowledges it; presentation changes
            // can dismiss an alert without a user response.
            break
        case .series:
            model.dismissSeriesDownloadFailure()
        case .cellular(let pending):
            if confirmCellular {
                Task {
                    await model.downloads.confirmCellularDownload(
                        id: pending.id)
                }
            } else {
                model.downloads.cancelCellularDownload(id: pending.id)
            }
        case .playback:
            playbackFailure = nil
            model.dismissSelectionResumeFailure()
        case .bookAction:
            bookActionPresentation.dismissFailure()
        case .progress:
            model.dismissBookProgressFailure()
        }
        alertQueue.finish(entry)
    }

    #if os(macOS)
        private func macTabs(containerHeight: CGFloat) -> some View {
            TabView(selection: $navigation.selectedTab) {
                Tab("Home", systemImage: "house", value: .home) {
                    tabContent(containerHeight: containerHeight) {
                        HomeView(
                            model: model,
                            navigation: navigation,
                            handlePlaybackOutcome: handlePlaybackOutcome
                        )
                    }
                }

                Tab("Library", systemImage: "books.vertical", value: .library) {
                    tabContent(containerHeight: containerHeight) {
                        LibraryView(
                            model: model,
                            navigation: navigation,
                            handlePlaybackOutcome: handlePlaybackOutcome
                        )
                    }
                }

                Tab(
                    "Downloads", systemImage: "arrow.down.circle",
                    value: .downloads
                ) {
                    tabContent(containerHeight: containerHeight) {
                        DownloadsView(model: model)
                    }
                }

                Tab("Settings", systemImage: "gearshape", value: .settings) {
                    tabContent(containerHeight: containerHeight) {
                        SettingsView(model: model, navigation: navigation)
                    }
                }

                Tab(
                    "Search", systemImage: "magnifyingglass", value: .search,
                    role: .search
                ) {
                    tabContent(containerHeight: containerHeight) {
                        SearchView(
                            model: model,
                            navigation: navigation,
                            handlePlaybackOutcome: handlePlaybackOutcome
                        )
                    }
                }
            }
        }
    #else
        @ViewBuilder
        private func mobileTabs(containerHeight: CGFloat) -> some View {
            if #available(iOS 26.1, *) {
                mobileTabView(containerHeight: containerHeight)
                    .tabViewBottomAccessory(
                        isEnabled: model.playback.showsMiniPlayer
                    ) {
                        miniPlayerAccessory(containerHeight: containerHeight)
                    }
            } else if model.playback.showsMiniPlayer {
                mobileTabView(containerHeight: containerHeight)
                    .tabViewBottomAccessory {
                        miniPlayerAccessory(containerHeight: containerHeight)
                    }
            } else {
                mobileTabView(containerHeight: containerHeight)
            }
        }

        private func miniPlayerAccessory(containerHeight: CGFloat) -> some View
        {
            MiniPlayerView(
                playback: model.playback,
                containerHeight: containerHeight,
                foreground: miniPlayerForeground
            ) {
                navigation.showsPlayer = true
            }
        }

        private var miniPlayerForeground: Color {
            colorScheme == .light ? .black : .white
        }

        private func mobileTabView(containerHeight: CGFloat) -> some View {
            TabView(selection: $navigation.selectedTab) {
                Tab(value: .home) {
                    HomeView(
                        model: model,
                        navigation: navigation,
                        handlePlaybackOutcome: handlePlaybackOutcome
                    )
                } label: {
                    mobileTabLabel("Home", systemImage: "house")
                }

                Tab(value: .library) {
                    LibraryView(
                        model: model,
                        navigation: navigation,
                        handlePlaybackOutcome: handlePlaybackOutcome
                    )
                } label: {
                    mobileTabLabel("Library", systemImage: "books.vertical")
                }

                Tab(value: .downloads) {
                    DownloadsView(model: model)
                } label: {
                    mobileTabLabel(
                        "Downloads",
                        systemImage: "arrow.down.circle"
                    )
                }

                Tab(value: .settings) {
                    SettingsView(model: model, navigation: navigation)
                } label: {
                    mobileTabLabel("Settings", systemImage: "gearshape")
                }

                Tab(value: .search, role: .search) {
                    SearchView(
                        model: model,
                        navigation: navigation,
                        handlePlaybackOutcome: handlePlaybackOutcome
                    )
                } label: {
                    mobileTabLabel(
                        "Search",
                        systemImage: "magnifyingglass"
                    )
                }
            }
        }

        private func mobileTabLabel(
            _ title: String,
            systemImage: String
        ) -> some View {
            Label(title, systemImage: systemImage)
                .font(.caption2)
        }
    #endif

    #if os(macOS)
        private func tabContent<Content: View>(
            containerHeight: CGFloat,
            @ViewBuilder content: () -> Content
        ) -> some View {
            content()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if model.playback.showsMiniPlayer {
                        MiniPlayerView(
                            playback: model.playback,
                            containerHeight: containerHeight
                        ) {
                            navigation.showsPlayer = true
                        }
                    }
                }
        }
    #endif

    private func handlePlaybackOutcome(_ outcome: PlaybackStartOutcome) {
        guard let failure = outcome.presentationFailure else { return }
        playbackFailure = failure
    }

    private func openPlayingBook(
        accountID: AccountID,
        libraryID: LibraryID,
        itemID: LibraryItemID
    ) {
        navigation.showsPlayer = false
        navigation.receive(
            route: .book(
                id: itemID,
                target: DeepLinkScope(
                    accountID: accountID,
                    libraryID: libraryID
                )
            )
        )
        Task {
            await navigation.applyPendingRoute(model: model)
        }
    }
}

private struct TopTabBar: View {
    @Binding var selection: AppRootTab

    var body: some View {
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                liquidGlassTabs
            } else {
                legacyTabs
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("app.tabBar")
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var liquidGlassTabs: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 12) {
                ForEach(AppRootTab.macTabs, id: \.self) { tab in
                    Button {
                        selection = tab
                    } label: {
                        Label(tab.title, systemImage: tab.systemImage)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(
                        selection == tab ? Color.accentColor : .primary
                    )
                    .glassEffect(
                        .regular
                            .tint(
                                selection == tab
                                    ? Color.accentColor.opacity(0.22) : nil
                            )
                            .interactive(),
                        in: Capsule()
                    )
                    .accessibilityLabel(tab.title)
                    .accessibilityAddTraits(
                        selection == tab ? .isSelected : []
                    )
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private var legacyTabs: some View {
        Picker("Navigation", selection: $selection) {
            ForEach(AppRootTab.macTabs, id: \.self) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

extension AppRootTab {
    fileprivate static let macTabs: [Self] = [
        .home,
        .library,
        .search,
        .downloads,
    ]

    fileprivate var systemImage: String {
        switch self {
        case .home: "house"
        case .library: "books.vertical"
        case .search: "magnifyingglass"
        case .downloads: "arrow.down.circle"
        case .settings: "gearshape"
        }
    }
}

private enum BookContextAction: Hashable {
    case edit
    case transcribe
}

enum BookActionContextFailure: Equatable {
    case action(AppFailure)
    case removal(DownloadModelFailure)
    case removalControlTransitionInProgress
    case removalPlaybackProtected

    var title: String {
        switch self {
        case .action(let failure): failure.title
        case .removal: "Download removal failed"
        case .removalControlTransitionInProgress: "Download is busy"
        case .removalPlaybackProtected: "Download is in use"
        }
    }

    var message: String {
        switch self {
        case .action(let failure): failure.message
        case .removal(let failure): failure.message
        case .removalControlTransitionInProgress:
            "Wait for the current download action to finish, then try again."
        case .removalPlaybackProtected:
            "Stop playback before removing this download."
        }
    }
}

extension BookActionAvailability {
    fileprivate var canOpenEditor: Bool {
        visibleActions.contains(.editMetadata)
            || visibleActions.contains(.editCover)
            || visibleActions.contains(.deleteFromServer)
    }
}

@MainActor
@Observable
private final class BookActionContextPresentation {
    private struct DownloadPreparationKey: Hashable {
        let accountID: AccountID
        let itemID: LibraryItemID
    }

    struct Request: Identifiable {
        let id = UUID()
        let account: ServerAccount
        let book: LibraryBookSummary
        let action: BookContextAction
    }

    var request: Request?
    private(set) var failure: BookActionContextFailure?
    private var pendingDownloadOperations: Set<DownloadPreparationKey> = []

    var requestBinding: Binding<Request?> {
        Binding(
            get: { self.request },
            set: { self.request = $0 }
        )
    }

    func present(
        action: BookContextAction,
        account: ServerAccount,
        book: LibraryBookSummary
    ) {
        request = Request(account: account, book: book, action: action)
    }

    func dismiss() {
        request = nil
        failure = nil
    }

    func beginDownloadOperation(
        accountID: AccountID,
        itemID: LibraryItemID
    ) -> Bool {
        pendingDownloadOperations.insert(
            DownloadPreparationKey(accountID: accountID, itemID: itemID)
        ).inserted
    }

    func finishDownloadOperation(
        accountID: AccountID,
        itemID: LibraryItemID
    ) {
        pendingDownloadOperations.remove(
            DownloadPreparationKey(accountID: accountID, itemID: itemID)
        )
    }

    func isDownloadOperationPending(
        accountID: AccountID,
        itemID: LibraryItemID
    ) -> Bool {
        pendingDownloadOperations.contains(
            DownloadPreparationKey(accountID: accountID, itemID: itemID)
        )
    }

    func presentDownloadFailure(_ failure: AppFailure) {
        self.failure = .action(failure)
    }

    func presentRemovalFailure(_ failure: DownloadModelFailure) {
        self.failure = .removal(failure)
    }

    func presentRemovalControlTransitionInProgress() {
        failure = .removalControlTransitionInProgress
    }

    func presentRemovalPlaybackProtected() {
        failure = .removalPlaybackProtected
    }

    func dismissFailure() {
        failure = nil
    }
}

private func bookActionFailureCause(
    for access: LibraryItemAccessDecision
) -> AppFailureCause {
    switch access {
    case .allowed: .permissionDenied
    case .inaccessibleLibrary: .inaccessibleLibrary
    case .inaccessibleTags: .inaccessibleTags
    case .explicitContentDenied: .explicitContentDenied
    }
}

private enum BookTranscriptionMenu {
    static var isAvailable: Bool {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(
                "--ui-testing-transcription-unavailable"
            ) {
                return false
            }
            if ProcessInfo.processInfo.arguments.contains(
                "--ui-testing-transcription-available"
            ) {
                return true
            }
        #endif
        return SpeechTranscriptionCapability.isAvailable
    }

    static var title: String {
        isAvailable
            ? "Transcribe"
            : "Transcription unavailable on this device"
    }
}

private struct BookActionContextMenuModifier: ViewModifier {
    @Environment(BookActionContextPresentation.self) private var presentation
    @Bindable var model: AppModel
    let account: ServerAccount
    let book: LibraryBookSummary
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .contextMenu {
                    contextMenuContent
                }
        } else {
            content
        }
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        let availability = BookActionAvailability(
            user: account.user,
            summary: book
        )
        if availability.access == .allowed {
            Button(
                model.isBookFinished(book.id)
                    ? "Mark Unplayed" : "Mark Played",
                systemImage: model.isBookFinished(book.id)
                    ? "arrow.uturn.backward.circle" : "checkmark.circle"
            ) {
                let isFinished = !model.isBookFinished(book.id)
                let contextGeneration = model.bookProgressActionGeneration
                Task {
                    await model.setFinished(
                        isFinished,
                        book: book,
                        expectedAccount: account,
                        expectedContextGeneration: contextGeneration
                    )
                }
            }
            .disabled(model.isBookProgressMutationPending(book.id))
            .accessibilityIdentifier(
                "book.context.\(book.id.rawValue).progress"
            )

            if availability.visibleActions.contains(.download),
                canStartDownload
            {
                Button("Download", systemImage: "arrow.down.circle") {
                    beginDownload()
                }
                .disabled(
                    presentation.isDownloadOperationPending(
                        accountID: account.id,
                        itemID: book.id
                    )
                )
                .accessibilityIdentifier(
                    "book.context.\(book.id.rawValue).download"
                )
            }

            if availability.canOpenEditor {
                Button("Edit", systemImage: "pencil") {
                    begin(.edit)
                }
                .accessibilityIdentifier(
                    "book.context.\(book.id.rawValue).edit"
                )
            }

            Button(
                BookTranscriptionMenu.title,
                systemImage: "waveform.badge.mic"
            ) {
                begin(.transcribe)
            }
            .disabled(!BookTranscriptionMenu.isAvailable)
            .accessibilityIdentifier(
                "book.context.\(book.id.rawValue).transcribe"
            )
        }

        if let record = localDownloadRecord {
            Button(
                "Remove Download",
                systemImage: "trash",
                role: .destructive
            ) {
                beginRemoval(record)
            }
            .disabled(
                isDownloadProtected
                    || removalControlTransitionIsActive(record)
                    || presentation.isDownloadOperationPending(
                        accountID: account.id,
                        itemID: book.id
                    )
            )
            .accessibilityIdentifier(
                "book.context.\(book.id.rawValue).removeDownload"
            )
        }
    }

    private var canStartDownload: Bool {
        guard let record = localDownloadRecord else {
            return true
        }
        guard record.manifest.purpose == .automaticCache else {
            return false
        }
        return model.downloads.automaticCacheState(for: record) != .cached
    }

    private var localDownloadRecord: DownloadedBookRecord? {
        model.downloads.record(accountID: account.id, itemID: book.id)
    }

    private var isDownloadProtected: Bool {
        let target = PlaybackStartTarget(
            accountID: account.id,
            itemID: book.id
        )
        return model.playbackStartTarget == target
            || model.playback.accountID == account.id
                && model.playback.itemID == book.id
    }

    private func removalControlTransitionIsActive(
        _ record: DownloadedBookRecord
    ) -> Bool {
        switch model.downloads.controlSnapshot(for: record).phase {
        case .pausing, .resuming, .cancelling:
            true
        default:
            false
        }
    }

    private func begin(_ action: BookContextAction) {
        presentation.present(action: action, account: account, book: book)
    }

    private func beginDownload() {
        guard
            presentation.beginDownloadOperation(
                accountID: account.id,
                itemID: book.id
            )
        else {
            return
        }
        Task {
            await prepareDownload()
        }
    }

    private func beginRemoval(_ record: DownloadedBookRecord) {
        guard
            !removalControlTransitionIsActive(record),
            presentation.beginDownloadOperation(
                accountID: account.id,
                itemID: book.id
            )
        else {
            return
        }
        Task {
            defer {
                presentation.finishDownloadOperation(
                    accountID: account.id,
                    itemID: book.id
                )
            }
            switch await model.removeDownload(record) {
            case .removed, .unavailable:
                break
            case .playbackProtected:
                guard model.account?.id == account.id else {
                    return
                }
                presentation.presentRemovalPlaybackProtected()
            case .controlTransitionInProgress:
                guard model.account?.id == account.id else {
                    return
                }
                presentation.presentRemovalControlTransitionInProgress()
            case .failed(let failure):
                guard model.account?.id == account.id else {
                    return
                }
                presentation.presentRemovalFailure(failure)
            }
        }
    }

    @MainActor
    private func prepareDownload() async {
        defer {
            presentation.finishDownloadOperation(
                accountID: account.id,
                itemID: book.id
            )
        }
        let preparation = await model.prepareBookAction(
            for: book,
            account: account
        )
        guard model.account?.id == account.id else {
            return
        }
        switch preparation {
        case .failed(let failure):
            presentation.presentDownloadFailure(failure)
        case .loaded(let detail):
            let availability = BookActionAvailability(
                user: account.user,
                detail: detail
            )
            guard availability.access == .allowed else {
                presentation.presentDownloadFailure(
                    AppFailure(
                        .download,
                        bookActionFailureCause(for: availability.access)
                    )
                )
                return
            }
            guard availability.visibleActions.contains(.download) else {
                presentation.presentDownloadFailure(
                    AppFailure(.download, .permissionDenied)
                )
                return
            }
            if let record = model.downloads.record(
                accountID: account.id,
                itemID: detail.id
            ) {
                if record.manifest.purpose == .automaticCache {
                    await model.downloads.downloadFullBook(
                        record,
                        account: account
                    )
                }
            } else {
                await model.downloads.download(
                    detail: detail,
                    account: account
                )
            }
        }
    }
}

private struct BookActionPreparationView: View {
    @Bindable var model: AppModel
    let request: BookActionContextPresentation.Request
    @Bindable var presentation: BookActionContextPresentation

    @State private var preparedDetail: LibraryBookDetail?
    @State private var preparationFailure: AppFailure?
    @State private var isPreparing = true

    @ViewBuilder
    var body: some View {
        if let failure = preparationFailure {
            ContentUnavailableView {
                Label(failure.title, systemImage: failure.systemImage)
            } description: {
                Text(failure.message)
            } actions: {
                if failure.allowsRetry {
                    Button("Try Again") {
                        preparationFailure = nil
                        preparedDetail = nil
                        isPreparing = true
                    }
                    .accessibilityIdentifier(
                        "book.context.\(request.book.id.rawValue).retry"
                    )
                }
                Button("Cancel", role: .cancel) {
                    presentation.dismiss()
                }
            }
            .accessibilityIdentifier(
                "book.context.\(request.book.id.rawValue).error"
            )
        } else if isPreparing {
            ProgressView("Preparing \(request.book.title)")
                .accessibilityIdentifier(
                    "book.context.\(request.book.id.rawValue).loading"
                )
                .task(id: isPreparing) {
                    await prepareSelectedAction()
                }
        } else if let detail = preparedDetail {
            switch request.action {
            case .edit:
                MetadataEditorView(model: model, detail: detail) {
                    presentation.dismiss()
                    model.completeBookDeletion()
                }
            case .transcribe:
                ChapterTranscriptionView(
                    detail: detail,
                    account: request.account,
                    appModel: model,
                    downloads: model.downloads
                )
            }
        }
    }

    @MainActor
    private func prepareSelectedAction() async {
        switch await model.prepareBookAction(
            for: request.book,
            account: request.account
        ) {
        case .failed(let failure):
            preparationFailure = failure
            isPreparing = false
        case .loaded(let detail):
            let availability = BookActionAvailability(
                user: request.account.user,
                detail: detail
            )
            guard availability.access == .allowed else {
                preparationFailure = AppFailure(
                    operation(for: request.action),
                    bookActionFailureCause(for: availability.access)
                )
                isPreparing = false
                return
            }
            switch request.action {
            case .edit:
                guard availability.canOpenEditor else {
                    preparationFailure = AppFailure(
                        .saveMetadata,
                        .permissionDenied
                    )
                    isPreparing = false
                    return
                }
                preparedDetail = detail
                isPreparing = false
            case .transcribe:
                guard BookTranscriptionMenu.isAvailable else {
                    presentation.dismiss()
                    return
                }
                preparedDetail = detail
                isPreparing = false
            }
        }
    }

    private func operation(
        for action: BookContextAction
    ) -> AppFailureOperation {
        switch action {
        case .edit: .saveMetadata
        case .transcribe: .loadBook
        }
    }
}

private struct HomeView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        NavigationStack(path: navigation.pathBinding(for: .home)) {
            HomeContent(
                model: model,
                navigation: navigation,
                handlePlaybackOutcome: handlePlaybackOutcome
            )
            .safeAreaInset(edge: .top, spacing: 0) {
                homeContext
            }
            .navigationDestination(for: BookDestination.self) { destination in
                BookDetailView(
                    model: model,
                    destination: destination,
                    navigation: navigation,
                    origin: .home,
                    handlePlaybackOutcome: handlePlaybackOutcome
                )
                .id(destination.id)
            }
            .navigationDestination(for: SeriesDestination.self) { series in
                SeriesDetailView(
                    model: model,
                    destination: series,
                    navigation: navigation,
                    origin: .home,
                    handlePlaybackOutcome: handlePlaybackOutcome
                )
            }
        }
    }

    @ViewBuilder
    private var homeContext: some View {
        if let account = model.account {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle")
                Text(account.user.username)
                    .lineLimit(1)
                Text("@")
                    .foregroundStyle(.tertiary)
                Text(
                    account.server.url.host
                        ?? account.server.url.absoluteString
                )
                .lineLimit(1)
                .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if let library = model.selectedLibrary {
                    Text(library.name)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("home.account")
        }
    }
}

private struct HomeContent: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        Group {
            switch model.homeShelves {
            case .idle, .loading:
                if downloadedRecords.isEmpty {
                    statusScroll {
                        ProgressView()
                            .accessibilityIdentifier("home.loading")
                    }
                } else {
                    homeScroll(shelves: []) {
                        ProgressView("Loading shelves")
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("home.loading")
                    }
                }
            case .failed(let failure):
                if downloadedRecords.isEmpty {
                    statusScroll {
                        ContentUnavailableView(
                            failure.title,
                            systemImage: failure.systemImage,
                            description: Text(failure.message)
                        )
                        .accessibilityIdentifier("home.error")
                    }
                } else {
                    homeScroll(shelves: []) {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(
                                failure.title, systemImage: failure.systemImage)
                            Text(failure.message)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .accessibilityIdentifier("home.error")
                    }
                }
            case .loaded(let shelves):
                if shelves.isEmpty && downloadedRecords.isEmpty {
                    statusScroll {
                        VStack(spacing: 20) {
                            homeRefreshFailure
                            ContentUnavailableView(
                                "No personalized shelves",
                                systemImage: "books.vertical"
                            )
                            .accessibilityIdentifier("home.empty")
                        }
                    }
                } else {
                    homeScroll(shelves: shelves) {
                        if shelves.isEmpty {
                            Label(
                                "No personalized shelves",
                                systemImage: "books.vertical"
                            )
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                            .accessibilityIdentifier("home.empty")
                        }
                    }
                }
            }
        }
    }

    private var downloadedRecords: [DownloadedBookRecord] {
        guard let accountID = model.account?.id else {
            return []
        }
        return model.downloads.records
            .filter {
                $0.manifest.accountID == accountID
                    && model.downloads.isFullBookAvailable($0)
            }
            .sorted {
                $0.detail.title.localizedStandardCompare(
                    $1.detail.title
                ) == .orderedAscending
            }
    }

    private func homeScroll<Trailing: View>(
        shelves: [LibraryBookShelf],
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        // Audiobookshelf conditionally inserts Continue Series between these
        // shelves, so identify them instead of relying on response positions:
        // https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/models/LibraryItem.js#L330-L418
        let priorityShelfIDs = Set(["continue-listening", "recently-added"])
        let priorityShelves = shelves.filter {
            priorityShelfIDs.contains($0.id)
        }
        let remainingShelves = shelves.filter {
            !priorityShelfIDs.contains($0.id)
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                homeRefreshFailure
                ForEach(priorityShelves, id: \.id) { shelf in
                    shelfContent(shelf)
                }
                if !downloadedRecords.isEmpty {
                    downloadedShelf
                }
                ForEach(remainingShelves, id: \.id) { shelf in
                    shelfContent(shelf)
                }
                trailing()
            }
            .padding(.vertical)
        }
        .accessibilityIdentifier("home.shelves")
        .refreshable {
            await refresh()
        }
    }

    private func statusScroll<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
        }
        .accessibilityIdentifier("home.shelves")
        .refreshable {
            await refresh()
        }
    }

    private func refresh() async {
        await model.refreshSelectedLibraryForPullToRefresh()
    }

    @ViewBuilder
    private var homeRefreshFailure: some View {
        if case .failed(let failure) = model.homeShelvesRefreshState {
            RefreshFailureBanner(
                failure: failure,
                accessibilityIdentifier: "home.refreshError"
            ) {
                Task {
                    await model.refreshSelectedLibrary()
                }
            }
            .padding(.horizontal)
        }
    }

    private var downloadedShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Downloaded")
                .font(.title2.bold())
                .padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(
                        downloadedRecords,
                        id: \.manifest.downloadID
                    ) { record in
                        if let account = model.account {
                            ShelfBookCard(
                                model: model,
                                navigation: navigation,
                                account: account,
                                book: record.detail.summary,
                                navigationIdentifier:
                                    "home.downloaded.\(record.detail.id.rawValue)",
                                playbackIdentifier:
                                    "home.downloaded.\(record.detail.id.rawValue).play",
                                coverLoadPolicy: model.networkPathState
                                    .availability == .unavailable
                                    ? .cacheOnly : .allowNetwork,
                                handlePlaybackOutcome: handlePlaybackOutcome
                            )
                        }
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
        .accessibilityIdentifier("home.downloaded")
    }

    private func shelfContent(_ shelf: LibraryBookShelf) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(shelf.label)
                .font(.title2.bold())
                .padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(shelf.items, id: \.id.rawValue) { book in
                        if let account = model.account {
                            ShelfBookCard(
                                model: model,
                                navigation: navigation,
                                account: account,
                                book: book,
                                navigationIdentifier:
                                    "home.book.\(book.id.rawValue)",
                                playbackIdentifier:
                                    "home.book.\(book.id.rawValue).play",
                                handlePlaybackOutcome: handlePlaybackOutcome
                            )
                        }
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
        .accessibilityIdentifier("home.shelf.\(shelf.id)")
    }
}

private struct ShelfBookCard: View {
    @Bindable var model: AppModel
    let navigation: AppNavigationCoordinator
    let account: ServerAccount
    let book: LibraryBookSummary
    let navigationIdentifier: String
    let playbackIdentifier: String
    var coverLoadPolicy: BookCoverLoadPolicy = .allowNetwork
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Button {
                navigation.showBook(book, from: .home)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Color.clear
                        .frame(width: 148, height: 148)
                    Text(book.title)
                        .font(.headline)
                        .lineLimit(2)
                    if let author = book.authorName {
                        Text(author)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(width: 148, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .accessibilityLabel("Open \(book.title)")
            .accessibilityIdentifier(navigationIdentifier)

            if book.collapsedSeries == nil {
                PlayableBookCoverView(
                    accountID: account.id,
                    server: account.server,
                    itemID: book.id,
                    updatedAtMilliseconds: book.updatedAtMilliseconds,
                    width: 360,
                    height: 360,
                    cornerRadius: 10,
                    loadPolicy: coverLoadPolicy,
                    title: book.title,
                    state: model.coverPlaybackState(
                        accountID: account.id,
                        itemID: book.id
                    ),
                    accessibilityIdentifier: playbackIdentifier,
                    performPlaybackAction: {
                        await model.performBrowsingPlaybackAction(
                            book: book,
                            account: account
                        )
                    },
                    handleOutcome: handlePlaybackOutcome
                )
                .frame(width: 148, height: 148)
            } else {
                BookCoverView(
                    accountID: account.id,
                    server: account.server,
                    itemID: book.id,
                    updatedAtMilliseconds: book.updatedAtMilliseconds,
                    width: 360,
                    height: 360,
                    cornerRadius: 10,
                    loadPolicy: coverLoadPolicy
                )
                .allowsHitTesting(false)
                .frame(width: 148, height: 148)
            }
        }
        .modifier(
            BookActionContextMenuModifier(
                model: model,
                account: account,
                book: book,
                isEnabled: book.collapsedSeries == nil
            )
        )
    }
}

private struct LibraryView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        NavigationStack(path: navigation.pathBinding(for: .library)) {
            VStack(spacing: 0) {
                libraryHeader
                libraryPicker
                libraryControls
                if model.showsLibraryCategories {
                    LibraryCategoryContent(model: model)
                } else {
                    BookListContent(
                        model: model,
                        navigation: navigation,
                        origin: .library,
                        handlePlaybackOutcome: handlePlaybackOutcome
                    )
                }
            }
            .navigationTitle("")
        }
    }

    private var statusLabel: String {
        if let filter = model.libraryProgressFilter {
            return LibraryBrowseFilter.progress(filter).label
        }
        return "All Books"
    }

    private var libraryHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text("Library").accessibilityIdentifier("library.heading").font(
                    .largeTitle.bold()
                ).accessibilityAddTraits(
                    .isHeader)
                Spacer()
                statusMenu
            }
            VStack(alignment: .leading) {
                Text("Library").accessibilityIdentifier("library.heading").font(
                    .largeTitle.bold()
                ).accessibilityAddTraits(
                    .isHeader)
                HStack {
                    Spacer()
                    statusMenu
                }
            }
        }
        .padding(.horizontal)
    }

    private var statusMenu: some View {
        Menu {
            Button {
                Task {
                    await model.setLibraryProgressFilter(nil)
                }
            } label: {
                if model.libraryProgressFilter == nil {
                    Label("All Books", systemImage: "checkmark")
                } else {
                    Text("All Books")
                }
            }
            Divider()
            ForEach(LibraryProgressFilter.allCases, id: \.self) {
                filter in
                Button {
                    Task {
                        await model.setLibraryProgressFilter(
                            filter
                        )
                    }
                } label: {
                    if model.libraryProgressFilter == filter {
                        Label(
                            filter.label,
                            systemImage: "checkmark"
                        )
                    } else {
                        Text(filter.label)
                    }
                }
            }
        } label: {
            Label(
                statusLabel,
                systemImage: "line.3.horizontal.decrease.circle"
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("library.filter")
    }

    @ViewBuilder
    private var libraryControls: some View {
        if model.selectedLibrary != nil {
            VStack(spacing: 4) {
                if model.libraryBrowseFilter.isEntityScoped {
                    HStack(spacing: 8) {
                        Label(
                            model.libraryBrowseFilter.label,
                            systemImage: "line.3.horizontal.decrease.circle"
                        )
                        .font(.subheadline)
                        Spacer()
                        Button(
                            model.selectedLibraryCategory == nil
                                ? "Clear" : "Back"
                        ) {
                            Task {
                                if model.selectedLibraryCategory != nil {
                                    await model.returnToLibraryCategories()
                                } else {
                                    await model.setLibraryBrowseFilter(.all)
                                }
                            }
                        }
                        .accessibilityIdentifier("library.activeFilter.clear")
                    }
                    .padding(.horizontal)
                    .padding(.top, 4)
                }
                HStack {
                    Menu {
                        ForEach(LibraryBrowseMode.allCases, id: \.self) {
                            mode in
                            Button {
                                Task { await model.setLibraryBrowseMode(mode) }
                            } label: {
                                if model.libraryBrowseMode == mode {
                                    Label(mode.label, systemImage: "checkmark")
                                } else {
                                    Text(mode.label)
                                }
                            }
                        }
                    } label: {
                        Text(model.libraryBrowseMode.label)
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("library.browseMode")
                    Spacer()
                    Menu {
                        ForEach(
                            [
                                LibraryItemSort.title,
                                .author,
                                .addedAt,
                                .updatedAt,
                                .duration,
                            ],
                            id: \.self
                        ) { sort in
                            Button {
                                Task {
                                    await model.setLibrarySort(sort)
                                }
                            } label: {
                                if model.librarySort == sort {
                                    Label(
                                        sort.label,
                                        systemImage: "checkmark"
                                    )
                                } else {
                                    Text(sort.label)
                                }
                            }
                        }
                    } label: {
                        Label(
                            model.librarySort.label,
                            systemImage: "arrow.up.arrow.down"
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("library.sort")

                    Button {
                        Task {
                            await model.setLibrarySortDescending(
                                !model.librarySortDescending
                            )
                        }
                    } label: {
                        Image(
                            systemName: model.librarySortDescending
                                ? "arrow.down" : "arrow.up"
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(
                        model.librarySortDescending
                            ? "Descending" : "Ascending"
                    )
                    .accessibilityIdentifier("library.sortDirection")

                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private var libraryPicker: some View {
        if case .loaded(let libraries) = model.libraries,
            libraries.count > 1
        {
            Picker(
                "Library",
                selection: Binding(
                    get: {
                        model.selectedLibrary?.id.rawValue ?? ""
                    },
                    set: { selectedID in
                        guard
                            let library = libraries.first(where: {
                                $0.id.rawValue == selectedID
                            })
                        else {
                            return
                        }
                        Task {
                            await model.selectLibrary(library)
                        }
                    }
                )
            ) {
                ForEach(libraries, id: \.id.rawValue) { library in
                    Text(library.name)
                        .tag(library.id.rawValue)
                }
            }
            .pickerStyle(.menu)
            .padding(.horizontal)
            .accessibilityIdentifier("library.picker")
        }
    }
}

extension LibraryItemSort {
    fileprivate var label: String {
        switch self {
        case .title:
            "Title"
        case .author:
            "Author"
        case .addedAt:
            "Recently Added"
        case .updatedAt:
            "Recently Updated"
        case .duration:
            "Duration"
        case .sequence:
            "Series Sequence"
        }
    }
}

extension LibraryProgressFilter {
    fileprivate var label: String {
        switch self {
        case .finished:
            "Finished"
        case .inProgress:
            "In Progress"
        case .notStarted:
            "Not Started"
        case .notFinished:
            "Not Finished"
        }
    }
}

private struct BookListContent: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    let origin: BookNavigationOrigin
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        Group {
            switch model.libraries {
            case .idle, .loading:
                statusScroll {
                    ProgressView()
                        .accessibilityIdentifier("library.loading")
                }
            case .failed(let failure):
                statusScroll {
                    failureView(failure)
                }
            case .loaded(let libraries):
                if libraries.isEmpty {
                    statusScroll {
                        VStack(spacing: 20) {
                            libraryRefreshFailures
                            ContentUnavailableView(
                                "No audiobook libraries",
                                systemImage: "books.vertical"
                            )
                        }
                    }
                } else {
                    booksContent
                }
            }
        }
        .navigationDestination(for: BookDestination.self) { destination in
            BookDetailView(
                model: model,
                destination: destination,
                navigation: navigation,
                origin: origin,
                handlePlaybackOutcome: handlePlaybackOutcome
            )
            .id(destination.id)
        }
        .navigationDestination(for: SeriesDestination.self) { series in
            SeriesDetailView(
                model: model,
                destination: series,
                navigation: navigation,
                origin: origin,
                handlePlaybackOutcome: handlePlaybackOutcome
            )
        }
    }

    @ViewBuilder
    private var booksContent: some View {
        switch model.books {
        case .idle, .loading:
            statusScroll {
                ProgressView()
                    .accessibilityIdentifier("books.loading")
            }
        case .failed(let failure):
            statusScroll {
                failureView(failure)
            }
        case .loaded(let page):
            if page.items.isEmpty {
                statusScroll {
                    VStack(spacing: 20) {
                        libraryRefreshFailures
                        ContentUnavailableView(
                            "No audiobooks",
                            systemImage: "book.closed"
                        )
                    }
                }
            } else {
                List {
                    libraryRefreshFailures
                    ForEach(page.browseEntries, id: \.book.id.rawValue) {
                        entry in
                        switch entry {
                        case .book(let book):
                            if let account = model.account {
                                BookSummaryRow(
                                    model: model,
                                    navigation: navigation,
                                    book: book,
                                    account: account,
                                    origin: origin,
                                    navigationIdentifier:
                                        "library.book.\(book.id.rawValue)",
                                    navigationAccessibilityLabel:
                                        "Open \(book.title)",
                                    playbackIdentifier:
                                        "library.book.\(book.id.rawValue).play",
                                    handlePlaybackOutcome:
                                        handlePlaybackOutcome
                                )
                            }
                        case .series(let series, representative: let book):
                            NavigationLink(
                                value: SeriesDestination(
                                    libraryID: book.libraryID,
                                    id: series.id,
                                    name: series.name
                                )
                            ) {
                                SeriesSummaryRow(
                                    series: series,
                                    representative: book,
                                    accountID: model.account?.id,
                                    server: model.account?.server
                                )
                            }
                            .accessibilityIdentifier(
                                "library.series.\(series.id.rawValue)"
                            )
                        }
                    }
                    if page.hasNextPage {
                        switch model.libraryPaginationState {
                        case .idle:
                            Button("Load More") {
                                Task {
                                    await model.loadNextBooksPage()
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("books.loadMore")
                        case .loading:
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .accessibilityIdentifier("books.loadingMore")
                        case .failed(let failure):
                            VStack(alignment: .leading, spacing: 8) {
                                Label(
                                    failure.title,
                                    systemImage: failure.systemImage)
                                Text(failure.message)
                                    .foregroundStyle(.secondary)
                                Button("Try Again") {
                                    Task {
                                        await model.loadNextBooksPage()
                                    }
                                }
                                .accessibilityIdentifier(
                                    "books.retryLoadMore"
                                )
                            }
                        }
                    }
                }
                .accessibilityIdentifier("books.list")
                .refreshable {
                    await model.refreshLibrariesForPullToRefresh()
                }
            }
        }
    }

    private func statusScroll<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
        }
        .accessibilityIdentifier("books.list")
        .refreshable {
            await model.refreshLibrariesForPullToRefresh()
        }
    }

    @ViewBuilder
    private var libraryRefreshFailures: some View {
        if case .failed(let failure) = model.librariesRefreshState {
            RefreshFailureBanner(
                failure: failure,
                accessibilityIdentifier: "library.refreshError"
            ) {
                Task {
                    await model.refreshLibraries()
                }
            }
        }
        if case .failed(let failure) = model.booksRefreshState {
            RefreshFailureBanner(
                failure: failure,
                accessibilityIdentifier: "books.refreshError"
            ) {
                Task {
                    await model.refreshSelectedLibrary()
                }
            }
        }
    }

    private func failureView(_ failure: AppFailure) -> some View {
        ContentUnavailableView(
            failure.title,
            systemImage: failure.systemImage,
            description: Text(failure.message)
        )
    }
}

struct RefreshFailureBanner: View {
    let failure: AppFailure
    let accessibilityIdentifier: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(failure.title, systemImage: failure.systemImage)
                Text(failure.message)
            }
            .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if failure.allowsRetry {
                Button("Try Again", action: retry)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct SearchView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void
    @FocusState private var isSearchFocused: Bool

    private var taskContext: SearchTaskContext {
        SearchTaskContext(
            query: navigation.searchQuery,
            libraryID: model.selectedLibrary?.id
        )
    }

    var body: some View {
        NavigationStack(path: navigation.pathBinding(for: .search)) {
            content
                .navigationTitle("Search")
                .navigationDestination(for: BookDestination.self) {
                    destination in
                    BookDetailView(
                        model: model,
                        destination: destination,
                        navigation: navigation,
                        origin: .search,
                        handlePlaybackOutcome: handlePlaybackOutcome
                    )
                    .id(destination.id)
                }
                .navigationDestination(for: SeriesDestination.self) { series in
                    SeriesDetailView(
                        model: model,
                        destination: series,
                        navigation: navigation,
                        origin: .search,
                        handlePlaybackOutcome: handlePlaybackOutcome
                    )
                }
        }
        .searchable(
            text: $navigation.searchQuery,
            prompt: "Books, authors, or series"
        )
        .searchFocused($isSearchFocused)
        #if os(iOS)
            .task(id: navigation.keyboardSearchFocusRequest) {
                if navigation.keyboardSearchFocusRequest != 0,
                    navigation.selectedTab == .search
                {
                    isSearchFocused = true
                }
            }
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSearchFocused {
                HStack {
                    Spacer()
                    Button("Done") {
                        isSearchFocused = false
                    }
                    .accessibilityIdentifier("search.done")
                }
                .padding()
            }
        }
        .task(id: taskContext) {
            await model.search(query: navigation.searchQuery)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.searchResults {
        case .idle:
            ContentUnavailableView(
                "Search audiobooks",
                systemImage: "magnifyingglass"
            )
        case .loading:
            ProgressView()
                .accessibilityIdentifier("search.loading")
        case .failed(let failure):
            ContentUnavailableView(
                failure.title,
                systemImage: failure.systemImage,
                description: Text(failure.message)
            )
            .accessibilityIdentifier("search.error")
        case .loaded(let results):
            if results.isEmpty {
                ContentUnavailableView.search(text: navigation.searchQuery)
                    .accessibilityIdentifier("search.empty")
            } else {
                List {
                    if !results.books.isEmpty,
                        navigation.searchScope == .all
                            || navigation.searchScope == .book
                    {
                        Section {
                            ForEach(results.books, id: \.id) { book in
                                if let account = model.account {
                                    BookSummaryRow(
                                        model: model,
                                        navigation: navigation,
                                        book: book,
                                        account: account,
                                        origin: .search,
                                        navigationIdentifier:
                                            "search.book.\(book.id.rawValue)",
                                        navigationAccessibilityLabel:
                                            "Open \(book.title)",
                                        playbackIdentifier:
                                            "search.book.\(book.id.rawValue).play",
                                        handlePlaybackOutcome:
                                            handlePlaybackOutcome
                                    )
                                }
                            }
                        } header: {
                            searchResultSectionHeader("Books")
                        }
                    }
                    if !results.authors.isEmpty,
                        navigation.searchScope == .all
                            || navigation.searchScope == .author
                    {
                        Section {
                            ForEach(results.authors, id: \.id) { author in
                                Button {
                                    isSearchFocused = false
                                    guard
                                        let libraryID = model.selectedLibrary?
                                            .id
                                    else {
                                        return
                                    }
                                    Task {
                                        await navigation.showAuthor(
                                            id: author.id,
                                            name: author.name,
                                            libraryID: libraryID,
                                            model: model
                                        )
                                    }
                                } label: {
                                    Text(author.name)
                                        .foregroundStyle(.primary)
                                }
                                .buttonStyle(.plain)
                                .frame(
                                    maxWidth: .infinity,
                                    minHeight: 44,
                                    alignment: .leading
                                )
                                .contentShape(Rectangle())
                                .accessibilityLabel(
                                    "Show books by \(author.name)"
                                )
                                .accessibilityIdentifier(
                                    "search.author.\(author.id.rawValue)"
                                )
                            }
                        } header: {
                            searchResultSectionHeader("Authors")
                        }
                    }
                    if !results.series.isEmpty,
                        navigation.searchScope == .all
                            || navigation.searchScope == .series
                    {
                        Section {
                            ForEach(results.series, id: \.id) { series in
                                Button {
                                    guard
                                        let libraryID = model.selectedLibrary?
                                            .id
                                    else {
                                        return
                                    }
                                    navigation.showSeries(
                                        id: series.id,
                                        name: series.name,
                                        libraryID: libraryID,
                                        from: .search
                                    )
                                } label: {
                                    Text(series.name)
                                        .foregroundStyle(.primary)
                                }
                                .buttonStyle(.plain)
                                .frame(
                                    maxWidth: .infinity,
                                    minHeight: 44,
                                    alignment: .leading
                                )
                                .contentShape(Rectangle())
                                .accessibilityLabel(
                                    "Open \(series.name) series"
                                )
                                .accessibilityIdentifier(
                                    "search.series.\(series.id.rawValue)"
                                )
                            }
                        } header: {
                            searchResultSectionHeader("Series")
                        }
                    }
                    if isSearchFocused {
                        Color.clear
                            .frame(height: 160)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .accessibilityHidden(true)
                    }
                }
                .scrollDismissesKeyboard(.immediately)
                .accessibilityIdentifier("search.results")
            }
        }
    }

    private func searchResultSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .foregroundStyle(Color.primary)
            .textCase(nil)
    }
}

private struct SearchTaskContext: Hashable {
    let query: String
    let libraryID: LibraryID?
}

private struct BookSummaryRow: View {
    @Bindable var model: AppModel
    let navigation: AppNavigationCoordinator
    let book: LibraryBookSummary
    let account: ServerAccount
    let origin: BookNavigationOrigin
    let navigationIdentifier: String
    let navigationAccessibilityLabel: String
    let playbackIdentifier: String
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        ZStack(alignment: .leading) {
            Button {
                navigation.showBook(book, from: origin)
            } label: {
                HStack(spacing: 12) {
                    Color.clear
                        .frame(width: 64, height: 64)
                    VStack(alignment: .leading) {
                        Text(book.title)
                        if let author = book.authorName {
                            Text(author)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .accessibilityLabel(navigationAccessibilityLabel)
            .accessibilityIdentifier(navigationIdentifier)

            if book.collapsedSeries == nil {
                PlayableBookCoverView(
                    accountID: account.id,
                    server: account.server,
                    itemID: book.id,
                    updatedAtMilliseconds: book.updatedAtMilliseconds,
                    width: 128,
                    height: 128,
                    title: book.title,
                    state: model.coverPlaybackState(
                        accountID: account.id,
                        itemID: book.id
                    ),
                    accessibilityIdentifier: playbackIdentifier,
                    performPlaybackAction: {
                        await model.performBrowsingPlaybackAction(
                            book: book,
                            account: account
                        )
                    },
                    handleOutcome: handlePlaybackOutcome
                )
                .frame(width: 64, height: 64)
            } else {
                BookCoverView(
                    accountID: account.id,
                    server: account.server,
                    itemID: book.id,
                    updatedAtMilliseconds: book.updatedAtMilliseconds,
                    width: 128,
                    height: 128
                )
                .allowsHitTesting(false)
                .frame(width: 64, height: 64)
            }
        }
        .modifier(
            BookActionContextMenuModifier(
                model: model,
                account: account,
                book: book,
                isEnabled: book.collapsedSeries == nil
            )
        )
    }
}

private struct SeriesSummaryRow: View {
    let series: LibraryCollapsedSeries
    let representative: LibraryBookSummary
    let accountID: AccountID?
    let server: NormalizedServerURL?

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                BookCoverView(
                    accountID: accountID,
                    server: server,
                    itemID: representative.id,
                    updatedAtMilliseconds: representative.updatedAtMilliseconds,
                    width: 128,
                    height: 128
                )
                .frame(width: 64, height: 64)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.secondary.opacity(0.35), lineWidth: 1)
                )
                Image(systemName: "books.vertical.fill")
                    .font(.caption)
                    .padding(4)
                    .background(.thinMaterial, in: Circle())
                    .offset(x: 4, y: 4)
            }
            VStack(alignment: .leading) {
                Text(series.name)
                Text("\(series.numBooks) books")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(series.name), series, \(series.numBooks) books"
        )
    }
}

private struct SeriesDetailView: View {
    @Bindable var model: AppModel
    let destination: SeriesDestination
    @Bindable var navigation: AppNavigationCoordinator
    let origin: BookNavigationOrigin
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var coverSwipeOffset: CGFloat = 0

    var body: some View {
        ZStack {
            content
        }
        .navigationTitle(destination.name)
        .iOSInlineNavigationTitle()
        .task(id: destination) {
            await model.loadSeries(destination)
        }
        .refreshable {
            await model.refreshSeries(destination)
        }
        .toolbar {
            if let account = model.account,
                account.user.permissions.download,
                case .loaded(let page) = model.seriesBooks,
                !page.items.isEmpty
            {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.beginSeriesDownloadPreparation(
                            destination,
                            account: account
                        )
                    } label: {
                        if model.isSeriesDownloadActive(
                            destination,
                            accountID: account.id
                        ) {
                            ProgressView()
                        } else {
                            Label(
                                "Download Series",
                                systemImage: "arrow.down.circle"
                            )
                        }
                    }
                    .disabled(
                        model.isSeriesDownloadActive(
                            destination,
                            accountID: account.id
                        )
                    )
                    .accessibilityIdentifier("series.download")
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.seriesBooks {
        case .idle, .loading:
            ProgressView()
                .accessibilityIdentifier("series.loading")
        case .failed(let failure):
            ContentUnavailableView {
                Label(failure.title, systemImage: failure.systemImage)
            } description: {
                Text(failure.message)
            } actions: {
                if failure.allowsRetry {
                    Button("Try Again") {
                        Task { await model.loadSeries(destination) }
                    }
                }
            }
            .accessibilityIdentifier("series.error")
        case .loaded(let page):
            List {
                if !page.items.isEmpty {
                    Section {
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 0) {
                                ForEach(page.items, id: \.id) { book in
                                    Group {
                                        if let account = model.account {
                                            SeriesCarouselBookCard(
                                                model: model,
                                                navigation: navigation,
                                                account: account,
                                                book: book,
                                                origin: origin,
                                                sequenceLabel:
                                                    sequenceLabel(for: book),
                                                handlePlaybackOutcome:
                                                    handlePlaybackOutcome
                                            )
                                            .rotation3DEffect(
                                                .degrees(coverDepthAngle),
                                                axis: (x: 0, y: 1, z: 0)
                                            )
                                        }
                                    }
                                    .containerRelativeFrame(.horizontal)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.paging)
                        .scrollIndicators(.hidden)
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { value in
                                    guard !shouldReduceMotion else { return }
                                    coverSwipeOffset = value.translation.width
                                }
                                .onEnded { _ in
                                    coverSwipeOffset = 0
                                }
                        )
                        .frame(height: 270)
                        .accessibilityIdentifier(
                            shouldReduceMotion
                                ? "series.coverBrowser.reducedMotion"
                                : "series.coverBrowser.depthMotion"
                        )
                    }
                    .listRowInsets(EdgeInsets())

                    Section("Books") {
                        ForEach(page.items.indices, id: \.self) { index in
                            let book = page.items[index]
                            if let account = model.account {
                                BookSummaryRow(
                                    model: model,
                                    navigation: navigation,
                                    book: book,
                                    account: account,
                                    origin: origin,
                                    navigationIdentifier:
                                        "series.book.\(index)",
                                    navigationAccessibilityLabel:
                                        "Open \(book.title), \(sequenceLabel(for: book))",
                                    playbackIdentifier:
                                        "series.book.\(book.id.rawValue).play",
                                    handlePlaybackOutcome:
                                        handlePlaybackOutcome
                                )
                            }
                        }
                    }
                }
                if page.hasNextPage {
                    seriesLoadMore
                }
            }
            .accessibilityIdentifier("series.results")
        }
    }

    @ViewBuilder
    private var seriesLoadMore: some View {
        switch model.seriesPaginationState {
        case .idle:
            Button("Load More") {
                Task { await model.loadNextSeriesPage() }
            }
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("series.loadMore")
        case .loading:
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        case .failed:
            Button("Try Again") {
                Task { await model.loadNextSeriesPage() }
            }
        }
    }

    private func sequenceLabel(for book: LibraryBookSummary) -> String {
        guard
            let series = book.series.first(where: {
                $0.id == destination.id
            })
        else {
            return "Unnumbered"
        }
        guard let sequence = series.sequence, !sequence.isEmpty else {
            return "Unnumbered"
        }
        return "Book \(sequence)"
    }

    private var coverDepthAngle: Double {
        SeriesCoverMotion.depthAngle(
            swipeOffset: coverSwipeOffset,
            reduceMotion: shouldReduceMotion
        )
    }

    private var shouldReduceMotion: Bool {
        #if DEBUG
            reduceMotion
                || ProcessInfo.processInfo.arguments.contains(
                    "--ui-testing-reduce-motion"
                )
        #else
            reduceMotion
        #endif
    }
}

private struct SeriesCarouselBookCard: View {
    @Bindable var model: AppModel
    let navigation: AppNavigationCoordinator
    let account: ServerAccount
    let book: LibraryBookSummary
    let origin: BookNavigationOrigin
    let sequenceLabel: String
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            Button {
                navigation.showBook(book, from: origin)
            } label: {
                VStack(spacing: 8) {
                    Color.clear
                        .frame(width: 180, height: 180)
                    Text(book.title)
                        .font(.headline)
                    Text(sequenceLabel)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .accessibilityLabel("Open \(book.title), \(sequenceLabel)")
            .accessibilityIdentifier(
                "series.carousel.\(book.id.rawValue)"
            )

            if book.collapsedSeries == nil {
                PlayableBookCoverView(
                    accountID: account.id,
                    server: account.server,
                    itemID: book.id,
                    updatedAtMilliseconds: book.updatedAtMilliseconds,
                    width: 480,
                    height: 480,
                    cornerRadius: 14,
                    title: book.title,
                    state: model.coverPlaybackState(
                        accountID: account.id,
                        itemID: book.id
                    ),
                    accessibilityIdentifier:
                        "series.carousel.\(book.id.rawValue).play",
                    performPlaybackAction: {
                        await model.performBrowsingPlaybackAction(
                            book: book,
                            account: account
                        )
                    },
                    handleOutcome: handlePlaybackOutcome
                )
                .frame(width: 180, height: 180)
            } else {
                BookCoverView(
                    accountID: account.id,
                    server: account.server,
                    itemID: book.id,
                    updatedAtMilliseconds: book.updatedAtMilliseconds,
                    width: 480,
                    height: 480,
                    cornerRadius: 14
                )
                .allowsHitTesting(false)
                .frame(width: 180, height: 180)
            }
        }
        .modifier(
            BookActionContextMenuModifier(
                model: model,
                account: account,
                book: book,
                isEnabled: book.collapsedSeries == nil
            )
        )
    }
}

enum DownloadTransferButtonPresentation: Equatable {
    case stop(isCancelling: Bool)
    case start
    case hidden

    static func select(
        snapshot: DownloadControlSnapshot,
        canStart: Bool,
        hasAccount: Bool,
        isDeleting: Bool
    ) -> Self {
        if snapshot.actions.contains(.cancel) || snapshot.phase == .cancelling {
            return .stop(isCancelling: snapshot.phase == .cancelling)
        }
        if canStart && !isDeleting && hasAccount {
            return .start
        }
        return .hidden
    }
}

private struct DownloadTransferButton: View {
    @Bindable var downloads: DownloadModel
    let record: DownloadedBookRecord
    let account: ServerAccount?
    let canStart: Bool
    let identifierPrefix: String

    var body: some View {
        let snapshot = downloads.controlSnapshot(for: record)
        let presentation = DownloadTransferButtonPresentation.select(
            snapshot: snapshot,
            canStart: canStart,
            hasAccount: account?.id == record.manifest.accountID,
            isDeleting: record.manifest.state == .deleting
        )
        Group {
            switch presentation {
            case .stop(let isCancelling):
                Button {
                    Task {
                        await downloads.cancel(record)
                    }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.title2)
                }
                .disabled(isCancelling)
                .accessibilityLabel(
                    isCancelling ? "Stopping download" : "Stop download"
                )
                .accessibilityIdentifier("\(identifierPrefix).stop")
            case .start:
                if let account {
                    Button {
                        Task {
                            await startDownload(account: account)
                        }
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.title2)
                    }
                    .accessibilityLabel("Download")
                    .accessibilityIdentifier("\(identifierPrefix).start")
                }
            case .hidden:
                EmptyView()
            }
        }
    }

    private func startDownload(account: ServerAccount) async {
        let snapshot = downloads.controlSnapshot(for: record)
        if snapshot.actions.contains(.continueDownload)
            || snapshot.phase == .pauseFailed
        {
            await downloads.continueDownload(record)
        } else if record.manifest.purpose == .automaticCache,
            downloads.automaticCacheState(for: record) != .failed
        {
            await downloads.downloadFullBook(record, account: account)
        } else {
            await downloads.repair(record, account: account)
        }
    }
}

// Keep high-frequency transfer observation below the detail presentation owner.
private struct BookDetailDownloadControls: View {
    @Bindable var downloads: DownloadModel
    let account: ServerAccount
    let detail: LibraryBookDetail

    var body: some View {
        let availability = BookActionAvailability(
            user: account.user,
            detail: detail
        )
        if availability.visibleActions.contains(.download) {
            if let record = downloads.record(
                accountID: account.id,
                itemID: detail.id
            ) {
                if !downloads.isFullBookAvailable(record) {
                    let actions = downloads.controlSnapshot(for: record).actions
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(
                                    systemName: downloadStatusIcon(record)
                                )
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(downloadStatus(record))
                                    Text(downloadBytes(record))
                                        .foregroundStyle(.secondary)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier(
                                "book.detail.downloadStatus"
                            )
                            Spacer()
                            DownloadTransferButton(
                                downloads: downloads,
                                record: record,
                                account: account,
                                canStart: actions.contains(.continueDownload)
                                    || actions.contains(.retry),
                                identifierPrefix: "book.detail.download"
                            )
                        }
                        .font(.subheadline)

                        ProgressView(
                            value: downloads.progress[
                                record.manifest.downloadID
                            ] ?? 0
                        )
                        .accessibilityIdentifier(
                            "book.detail.downloadProgress"
                        )

                    }
                    .padding()
                    .background(
                        .quaternary,
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                }
            } else {
                Button {
                    Task {
                        await downloads.download(
                            detail: detail,
                            account: account
                        )
                    }
                } label: {
                    Label(
                        "Download",
                        systemImage: "arrow.down.circle"
                    )
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Download \(detail.title)")
                .accessibilityIdentifier("book.detail.download")
            }
        }
    }

    private func downloadStatus(
        _ record: DownloadedBookRecord
    ) -> String {
        downloadControlLabel(
            downloads.controlSnapshot(for: record).phase
        )
    }

    private func downloadStatusIcon(
        _ record: DownloadedBookRecord
    ) -> String {
        downloadControlIcon(
            downloads.controlSnapshot(for: record).phase
        )
    }

    private func downloadBytes(
        _ record: DownloadedBookRecord
    ) -> String {
        DownloadByteProgressFormatter.string(
            downloadedBytes: downloads.displayedDownloadedByteLength(
                for: record
            ),
            expectedBytes: downloads.expectedByteLength(for: record)
        )
    }

}

private struct BookDetailLinkLayout: Layout {
    let horizontalSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let rows = rows(
            for: subviews,
            maximumWidth: proposal.width ?? .infinity
        )
        return CGSize(
            width: proposal.width ?? rows.map(\.width).max() ?? 0,
            height: rows.reduce(0) { $0 + $1.height }
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var origin = bounds.origin
        for row in rows(for: subviews, maximumWidth: bounds.width) {
            for element in row.elements {
                element.subview.place(
                    at: origin,
                    anchor: .topLeading,
                    proposal: ProposedViewSize(element.size)
                )
                origin.x += element.size.width + horizontalSpacing
            }
            origin.x = bounds.minX
            origin.y += row.height
        }
    }

    private func rows(
        for subviews: Subviews,
        maximumWidth: CGFloat
    ) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for subview in subviews {
            let size = subview.sizeThatFits(
                ProposedViewSize(width: maximumWidth, height: nil)
            )
            let requiredWidth =
                row.elements.isEmpty
                ? size.width : horizontalSpacing + size.width
            if !row.elements.isEmpty,
                row.width + requiredWidth > maximumWidth
            {
                rows.append(row)
                row = Row()
            }
            row.elements.append(Element(subview: subview, size: size))
            row.width +=
                row.elements.count == 1
                ? size.width : horizontalSpacing + size.width
            row.height = max(row.height, size.height)
        }
        if !row.elements.isEmpty {
            rows.append(row)
        }
        return rows
    }

    private struct Element {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var elements: [Element] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }
}

private struct BookDetailView: View {
    @Bindable var model: AppModel
    let destination: BookDestination
    private var book: LibraryBookSummary { destination.book }
    @Bindable var navigation: AppNavigationCoordinator
    let origin: BookNavigationOrigin
    let handlePlaybackOutcome: (PlaybackStartOutcome) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var serverLinkFailure: BookServerLinkFailure?
    @State private var showMetadataEditor = false
    @State private var showChapterTranscription = false
    @State private var showTranscriptDeletionConfirmation = false
    @State private var detailsAreExpanded = false
    @State private var chaptersAreExpanded = false
    @State private var pendingChapter: PlaybackChapter?
    @State private var showsChapterConfirmation = false

    @ColourSchemePreference private var colourScheme

    var body: some View {
        // A concrete container preserves the load task across content transitions.
        ZStack {
            if model.selectedBookID != book.id {
                ProgressView()
                    .accessibilityIdentifier("book.detail.loading")
            } else {
                switch model.bookDetail {
                case .idle, .loading:
                    ProgressView()
                        .accessibilityIdentifier("book.detail.loading")
                case .failed(let failure):
                    bookDetailFailureView(failure)
                case .loaded(let detail):
                    detailContent(detail, colourScheme: colourScheme)
                }
            }
        }
        .navigationTitle(book.title)
        .iOSInlineNavigationTitle()
        .task(
            id: navigation.isVisibleBook(destination.id, from: origin)
                ? destination.id : nil
        ) {
            guard navigation.isVisibleBook(destination.id, from: origin) else {
                return
            }
            await model.loadBookDetail(book)
            #if DEBUG || BLEAT_UI_TESTING
                if ProcessInfo.processInfo.arguments.contains(
                    "--ui-testing-edit-download-progress")
                {
                    await model.downloads.runEditPresentationDownloadFixture()
                }
            #endif
        }
        .task(id: transcriptPresenceTaskID) {
            guard let detail = loadedDetail,
                let account = model.account
            else {
                return
            }
            await model.transcription.refreshLocalDataPresence(
                detail: detail,
                account: account,
                appModel: model
            )
        }
        .toolbar {
            if let detail = loadedDetail {
                if let account = model.account {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            #if DEBUG || BLEAT_UI_TESTING
                                if ProcessInfo.processInfo.arguments.contains(
                                    "--ui-testing-edit-download-progress")
                                {
                                    Button(
                                        "Advance Download (\(model.downloads.editDownloadFixtureProgress))"
                                    ) {
                                        model.downloads
                                            .advanceEditDownloadFixture()
                                    }
                                    #if os(iOS)
                                        .menuActionDismissBehavior(.disabled)
                                    #endif
                                    .accessibilityIdentifier(
                                        "testing.download.advance")
                                }
                            #endif
                            if canOpenEditor(detail) {
                                Button("Edit", systemImage: "pencil") {
                                    showMetadataEditor = true
                                }
                                .accessibilityIdentifier("book.detail.edit")

                                Button(
                                    isFinished(detail)
                                        ? "Mark Unfinished" : "Mark Finished"
                                ) {
                                    guard let account = model.account else {
                                        return
                                    }
                                    let contextGeneration =
                                        model.bookProgressActionGeneration
                                    Task {
                                        await model.setFinished(
                                            !isFinished(detail),
                                            book: detail.summary,
                                            expectedAccount: account,
                                            expectedContextGeneration:
                                                contextGeneration
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(
                                    model.isBookProgressMutationPending(
                                        detail.id
                                    )
                                )
                                .accessibilityIdentifier(
                                    "book.detail.finished"
                                )
                            }

                            #if os(iOS)
                                Button(
                                    transcriptionMenuTitle,
                                    systemImage: "waveform.badge.mic"
                                ) {
                                    showChapterTranscription = true
                                }
                                .disabled(!transcriptionMenuIsAvailable)
                                .accessibilityIdentifier(
                                    "book.detail.transcription"
                                )

                            #endif

                            Button("View on server", systemImage: "safari") {
                                openBookOnServer(detail, account: account)
                            }
                            .accessibilityIdentifier("book.detail.viewOnServer")

                            #if os(iOS)
                                if hasLocalTranscriptData(detail) {
                                    Button(
                                        "Delete Transcript Data",
                                        systemImage: "trash",
                                        role: .destructive
                                    ) {
                                        showTranscriptDeletionConfirmation =
                                            true
                                    }
                                    .disabled(
                                        isDeletingTranscriptData(detail)
                                    )
                                    .accessibilityIdentifier(
                                        "book.detail.deleteTranscript"
                                    )
                                }
                            #endif
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Book Actions")
                        .accessibilityIdentifier("book.detail.actions")
                    }
                }
            }
        }
        .alert(
            "Server Page Not Opened",
            isPresented: Binding(
                get: { serverLinkFailure != nil },
                set: { if !$0 { serverLinkFailure = nil } }
            )
        ) {
            Button("OK") { serverLinkFailure = nil }
        } message: {
            Text(serverLinkFailure?.message ?? "")
        }
        .sheet(isPresented: $showMetadataEditor) {
            if let detail = loadedDetail {
                MetadataEditorView(
                    model: model,
                    detail: detail
                ) {
                    showMetadataEditor = false
                    model.completeBookDeletion()
                    dismiss()
                }
            }
        }
        #if os(iOS)
            .sheet(isPresented: $showChapterTranscription) {
                if let detail = loadedDetail,
                    let account = model.account
                {
                    ChapterTranscriptionView(
                        detail: detail,
                        account: account,
                        appModel: model,
                        downloads: model.downloads
                    )
                }
            }
        #endif
        .confirmationDialog(
            "Delete Transcript Data?",
            isPresented: $showTranscriptDeletionConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Transcript Data", role: .destructive) {
                guard let detail = loadedDetail,
                    let account = model.account
                else {
                    return
                }
                Task {
                    await model.transcription.deleteLocalData(
                        detail: detail,
                        account: account,
                        appModel: model
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This deletes the local transcript and transcription history for this audiobook. Downloaded audio, bookmarks, and playback position are not affected."
            )
        }
        .alert(
            transcriptDeletionFailure?.title ?? "Transcript Data Not Deleted",
            isPresented: transcriptDeletionFailurePresentation
        ) {
            Button("OK") {
                if let bookKey = transcriptBookKey {
                    model.transcription.dismissDeletionFailure(for: bookKey)
                }
            }
        } message: {
            Text(
                transcriptDeletionFailure?.message
                    ?? "Bleat could not delete the local transcript data."
            )
        }
        .alert(
            transcriptPresenceFailure?.title
                ?? "Transcript Data Status Unavailable",
            isPresented: transcriptPresenceFailurePresentation
        ) {
            Button("OK") {
                if let bookKey = transcriptBookKey {
                    model.transcription.dismissLocalDataPresenceFailure(
                        for: bookKey
                    )
                }
            }
        } message: {
            Text(
                transcriptPresenceFailure?.message
                    ?? "Bleat could not check the local transcript data."
            )
        }
        .alert(
            pendingChapter.map { "Go to “\($0.title)”?" }
                ?? "Go to Chapter?",
            isPresented: $showsChapterConfirmation
        ) {
            Button("Go to Chapter") {
                guard let chapter = pendingChapter,
                    let detail = loadedDetail,
                    let account = model.account
                else {
                    showsChapterConfirmation = false
                    pendingChapter = nil
                    return
                }
                showsChapterConfirmation = false
                pendingChapter = nil
                Task {
                    let outcome = await model.startPlayback(
                        detail: detail,
                        account: account,
                        position: .chapter(chapter)
                    )
                    handlePlaybackOutcome(outcome)
                }
            }
            .accessibilityIdentifier("book.detail.chapter.confirm")
            Button("Cancel", role: .cancel) {
                showsChapterConfirmation = false
                pendingChapter = nil
            }
            .accessibilityIdentifier("book.detail.chapter.cancel")
        }
    }

    private func isFinished(_ detail: LibraryBookDetail) -> Bool {
        model.isBookFinished(
            detail.id,
            fallback: detail.progress?.isFinished ?? false
        )
    }

    @ViewBuilder
    private func bookDetailFailureView(
        _ failure: AppFailure
    ) -> some View {
        if failure.operation == .loadBook {
            ContentUnavailableView {
                Label(
                    failure.title,
                    systemImage: failure.systemImage
                )
            } description: {
                Text(failure.message)
                    .accessibilityIdentifier("book.detail.error.reason")
            } actions: {
                if failure.allowsRetry {
                    Button("Try Again") {
                        Task {
                            await model.loadBookDetail(book)
                        }
                    }
                    .accessibilityIdentifier("book.detail.retry")
                }
            }
            .accessibilityIdentifier("book.detail.error")
        } else {
            ContentUnavailableView(
                failure.title,
                systemImage: failure.systemImage,
                description: Text(failure.message)
            )
            .accessibilityIdentifier("book.detail.error")
        }
    }

    private func openBookOnServer(
        _ detail: LibraryBookDetail,
        account: ServerAccount
    ) {
        do {
            try model.openBookOnServer(detail.id, expectedAccount: account) {
                url in
                openURL(
                    url,
                    completion: BookServerLinkFailure.browserCompletion {
                        serverLinkFailure = $0
                    }
                )
            }
        } catch {
            error.record()
            serverLinkFailure = error
        }
    }

    private var loadedDetail: LibraryBookDetail? {
        guard model.selectedBookID == book.id,
            case .loaded(let detail) = model.bookDetail,
            detail.id == book.id
        else {
            return nil
        }
        return detail
    }

    private func canOpenEditor(_ detail: LibraryBookDetail) -> Bool {
        guard let user = model.account?.user else {
            return false
        }
        return BookActionAvailability(
            user: user,
            detail: detail
        ).canOpenEditor
    }

    private var transcriptionMenuIsAvailable: Bool {
        BookTranscriptionMenu.isAvailable
    }

    private var transcriptionMenuTitle: String {
        transcriptionMenuIsAvailable
            ? "Transcribe Audiobook"
            : "Transcription unavailable on this device"
    }

    private var transcriptBookKey: ChapterTranscriptionBookKey? {
        guard let detail = loadedDetail,
            let account = model.account
        else {
            return nil
        }
        return ChapterTranscriptionBookKey(
            accountID: account.id,
            itemID: detail.id
        )
    }

    private var transcriptPresenceTaskID: String? {
        transcriptBookKey.map {
            "\($0.accountID.rawValue):\($0.itemID.rawValue)"
        }
    }

    private func hasLocalTranscriptData(
        _ detail: LibraryBookDetail
    ) -> Bool {
        guard let account = model.account else {
            return false
        }
        return model.transcription.hasLocalData(
            for: ChapterTranscriptionBookKey(
                accountID: account.id,
                itemID: detail.id
            )
        )
    }

    private func isDeletingTranscriptData(
        _ detail: LibraryBookDetail
    ) -> Bool {
        guard let account = model.account else {
            return false
        }
        return model.transcription.deletionState(
            for: ChapterTranscriptionBookKey(
                accountID: account.id,
                itemID: detail.id
            )
        ) == .deleting
    }

    private var transcriptDeletionFailurePresentation: Binding<Bool> {
        Binding(
            get: {
                guard let bookKey = transcriptBookKey else {
                    return false
                }
                if case .failed = model.transcription.deletionState(
                    for: bookKey
                ) {
                    return true
                }
                return false
            },
            set: { isPresented in
                guard !isPresented, let bookKey = transcriptBookKey else {
                    return
                }
                model.transcription.dismissDeletionFailure(for: bookKey)
            }
        )
    }

    private var transcriptDeletionFailure: ChapterTranscriptLocalDataFailure? {
        guard let bookKey = transcriptBookKey,
            case .failed(let failure) = model.transcription.deletionState(
                for: bookKey
            )
        else {
            return nil
        }
        return failure
    }

    private var transcriptPresenceFailure: ChapterTranscriptLocalDataFailure? {
        guard let bookKey = transcriptBookKey else {
            return nil
        }
        return model.transcription.localDataPresenceFailure(for: bookKey)
    }

    private var transcriptPresenceFailurePresentation: Binding<Bool> {
        Binding(
            get: { transcriptPresenceFailure != nil },
            set: { isPresented in
                guard !isPresented, let bookKey = transcriptBookKey else {
                    return
                }
                model.transcription.dismissLocalDataPresenceFailure(
                    for: bookKey
                )
            }
        )
    }

    private func detailContent(
        _ detail: LibraryBookDetail, colourScheme: ColourScheme
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if case .failed(let failure) = model.bookDetailRefreshState {
                    RefreshFailureBanner(
                        failure: failure,
                        accessibilityIdentifier: "book.detail.refreshError"
                    ) {
                        Task { await model.refreshBookDetail(book) }
                    }
                }
                BookCoverView(
                    accountID: model.account?.id,
                    server: model.account?.server,
                    itemID: detail.id,
                    updatedAtMilliseconds: detail.updatedAtMilliseconds,
                    width: 600,
                    height: 600,
                    cornerRadius: 14
                )
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 220)
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 6) {
                    Text(detail.title)
                        .font(.title.bold())
                        .accessibilityIdentifier("book.detail.title")
                    if let subtitle = detail.subtitle {
                        Text(subtitle)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    if !detail.authors.isEmpty {
                        BookDetailLinkLayout(horizontalSpacing: 4) {
                            ForEach(
                                Array(detail.authors.enumerated()),
                                id: \.offset
                            ) { index, author in
                                Button {
                                    Task {
                                        await navigation.showAuthor(
                                            id: author.id,
                                            name: author.name,
                                            libraryID: detail.libraryID,
                                            model: model
                                        )
                                    }
                                } label: {
                                    Text(
                                        author.name
                                            + (index == detail.authors.count - 1
                                                ? "" : ",")
                                    )
                                    .underline(true, color: .primary)
                                    .frame(
                                        minWidth: 44,
                                        minHeight: 44,
                                        alignment: .leading
                                    )
                                }
                                .buttonStyle(.plain)
                                .frame(
                                    minWidth: 44,
                                    minHeight: 44,
                                    alignment: .leading
                                )
                                .contentShape(Rectangle())
                                .font(.headline)
                                .accessibilityLabel(
                                    "Show books by \(author.name)"
                                )
                                .accessibilityIdentifier(
                                    "book.detail.author.\(index)"
                                )
                            }
                        }
                    }
                    if !detail.series.isEmpty {
                        BookDetailLinkLayout(horizontalSpacing: 4) {
                            ForEach(
                                Array(detail.series.enumerated()),
                                id: \.offset
                            ) { index, series in
                                Button {
                                    navigation.showSeries(
                                        id: series.id,
                                        name: series.name,
                                        libraryID: detail.libraryID,
                                        from: origin
                                    )
                                } label: {
                                    Text(
                                        seriesLinkLabel(series)
                                            + (index == detail.series.count - 1
                                                ? "" : ",")
                                    )
                                    .underline(true, color: .primary)
                                    .frame(
                                        minWidth: 44,
                                        minHeight: 44,
                                        alignment: .leading
                                    )
                                }
                                .buttonStyle(.plain)
                                .frame(
                                    minWidth: 44,
                                    minHeight: 44,
                                    alignment: .leading
                                )
                                .contentShape(Rectangle())
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(
                                    series.sequence.map {
                                        "Open \(series.name) series, book \($0)"
                                    } ?? "Open \(series.name) series"
                                )
                                .accessibilityIdentifier(
                                    "book.detail.series.\(index)"
                                )
                            }
                        }
                    }
                    if !detail.narrators.isEmpty {
                        Text(
                            "Narrated by "
                                + detail.narrators.joined(separator: ", ")
                        )
                        .foregroundStyle(.secondary)
                    }
                }

                VStack(spacing: 12) {
                    playbackAction(detail)
                    playbackProgress(detail, colourScheme: colourScheme)
                    if let account = model.account {
                        BookDetailDownloadControls(
                            downloads: model.downloads,
                            account: account,
                            detail: detail
                        )
                    }

                }
                if let description = detail.descriptionPlain,
                    !description.isEmpty
                {
                    Text(description)
                        .accessibilityIdentifier("book.detail.description")
                }

                detailsGrid(detail)

                chaptersSection(detail)

                bookmarksSection
            }
            .padding()
        }
        .accessibilityIdentifier("book.detail")
        .refreshable {
            await model.refreshBookDetail(book)
        }
    }

    @ViewBuilder
    private func playbackProgress(
        _ detail: LibraryBookDetail,
        colourScheme: ColourScheme
    ) -> some View {
        if let progress = detail.progress {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: progress.progress)
                    .tint(colourScheme.color)
                HStack {
                    if let chapterIndex = PlaybackChapterIndexResolver.resolve(
                        chapters: detail.chapters,
                        wholeBookTime: progress.currentTime
                    ) {
                        Text(
                            "Chapter \(chapterIndex + 1)/\(detail.chapters.count)"
                        )
                        .accessibilityIdentifier(
                            "book.detail.progress.chapter"
                        )
                    }
                    Spacer()
                    Text(
                        "\(min(100, max(0, Int(progress.progress * 100))))%"
                    )
                    .accessibilityIdentifier("book.detail.progress.percentage")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bookmarks")
                .font(.headline)
            switch model.bookBookmarks {
            case .idle, .loading:
                ProgressView()
                    .accessibilityIdentifier("book.detail.bookmarks.loading")
            case .loaded(let bookmarks):
                if bookmarks.isEmpty {
                    Text("No bookmarks")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(
                            "book.detail.bookmarks.empty"
                        )
                } else {
                    ForEach(bookmarks) { bookmark in
                        HStack(alignment: .firstTextBaseline) {
                            Text(bookmark.title)
                            Spacer()
                            Text(durationText(bookmark.time))
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(
                            "book.detail.bookmark"
                        )
                    }
                }
            case .failed(let failure):
                VStack(alignment: .leading, spacing: 8) {
                    Label(failure.title, systemImage: failure.systemImage)
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                    Button("Retry") {
                        Task {
                            await model.loadBookBookmarks()
                        }
                    }
                    .buttonStyle(.bordered)
                }
                .accessibilityIdentifier("book.detail.bookmarks.error")
            }
        }
    }

    @ViewBuilder
    private func detailsGrid(_ detail: LibraryBookDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            disclosureHeader(
                title: "Details",
                isExpanded: $detailsAreExpanded,
                identifier: "book.detail.details.disclosure"
            )
            if detailsAreExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(
                        "Duration", value: durationText(detail.duration)
                    )
                    .accessibilityIdentifier("book.detail.details.duration")
                    LabeledContent(
                        "Audio Files",
                        value: String(detail.audioFileCount)
                    )
                    if let publishedYear = detail.publishedYear {
                        LabeledContent("Published", value: publishedYear)
                    }
                    if let publisher = detail.publisher {
                        LabeledContent("Publisher", value: publisher)
                    }
                    if let language = detail.language {
                        LabeledContent("Language", value: language)
                            .accessibilityIdentifier(
                                "book.detail.details.language"
                            )
                    }
                    if !detail.genres.isEmpty {
                        LabeledContent(
                            "Genres",
                            value: detail.genres.joined(separator: ", ")
                        )
                        .accessibilityIdentifier(
                            "book.detail.details.genres"
                        )
                    }
                    if model.accounts.count > 1,
                        let account = model.account
                    {
                        LabeledContent(
                            "Account",
                            value:
                                "\(account.user.username) · \(account.server.url.host ?? account.server.url.absoluteString)"
                        )
                        .accessibilityIdentifier("book.detail.account")
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    @ViewBuilder
    private func chaptersSection(_ detail: LibraryBookDetail) -> some View {
        if !detail.chapters.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                disclosureHeader(
                    title: "Chapters",
                    value: detail.chapters.count.formatted(),
                    isExpanded: $chaptersAreExpanded,
                    identifier: "book.detail.chapters.disclosure"
                )
                if chaptersAreExpanded {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(detail.chapters, id: \.id) { chapter in
                            Button {
                                pendingChapter = chapter
                                showsChapterConfirmation = true
                            } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(chapter.title)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(chapterDurationText(chapter))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(
                                    maxWidth: .infinity,
                                    minHeight: 44,
                                    alignment: .leading
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier(
                                "book.detail.chapter.\(chapter.id)"
                            )
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
    }

    private func disclosureHeader(
        title: String,
        value: String? = nil,
        isExpanded: Binding<Bool>,
        identifier: String
    ) -> some View {
        Button {
            isExpanded.wrappedValue.toggle()
        } label: {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                if let value {
                    Text(value)
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(
                        .degrees(isExpanded.wrappedValue ? 90 : 0)
                    )
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(
            isExpanded.wrappedValue ? "Expanded" : "Collapsed"
        )
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private func playbackAction(_ detail: LibraryBookDetail) -> some View {
        if let user = model.account?.user {
            let availability = BookActionAvailability(
                user: user,
                detail: detail
            )
            switch availability.access {
            case .allowed:
                let primaryAction = BookDetailPlaybackAction.decide(
                    itemID: detail.id,
                    currentItemID:
                        model.playback.accountID == model.account?.id
                        ? model.playback.itemID : nil,
                    isPlaybackRequested:
                        model.playback.isPlaybackRequested,
                    progress: detail.progress
                )
                if availability.visibleActions.contains(.play),
                    let account = model.account
                {
                    Button {
                        switch primaryAction {
                        case .pause:
                            model.playback.pause()
                        case .start, .resume:
                            Task {
                                let outcome = await model.startPlayback(
                                    detail: detail,
                                    account: account
                                )
                                handlePlaybackOutcome(outcome)
                            }
                        case .playAgain:
                            Task {
                                let outcome = await model.startPlayback(
                                    detail: detail,
                                    account: account,
                                    position: .beginning
                                )
                                handlePlaybackOutcome(outcome)
                            }
                        }
                    } label: {
                        Label(
                            primaryAction.label,
                            systemImage: primaryAction.systemImage
                        )
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        model.playback.state == .preparing
                            && model.playback.accountID == account.id
                            && model.playback.itemID == detail.id
                    )
                    .accessibilityLabel(
                        "\(primaryAction.label) \(detail.title)"
                    )
                    .accessibilityIdentifier("book.detail.play")
                }
            case .inaccessibleLibrary:
                Text("This account cannot access the audiobook's library.")
                    .foregroundStyle(.secondary)
            case .inaccessibleTags:
                Text("This account cannot access the audiobook's tags.")
                    .foregroundStyle(.secondary)
            case .explicitContentDenied:
                Text("This account cannot access explicit audiobooks.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func durationText(_ duration: Double) -> String {
        let totalMinutes = max(0, Int(duration) / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return "\(minutes) min"
        }
        return "\(hours) hr \(minutes) min"
    }

    private func chapterDurationText(
        _ chapter: PlaybackChapter
    ) -> String {
        let seconds = max(
            0,
            Int((chapter.end - chapter.start).rounded())
        )
        if seconds < 60 {
            return "\(seconds) sec"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes) min"
        }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        if remainingMinutes == 0 {
            return "\(hours) hr"
        }
        return "\(hours) hr \(remainingMinutes) min"
    }

    private func seriesLinkLabel(_ series: LibraryBookSeries) -> String {
        guard let sequence = series.sequence, !sequence.isEmpty else {
            return series.name
        }
        return "\(series.name) #\(sequence)"
    }
}

private struct StatisticsView: View {
    @Bindable var model: AppModel
    @State private var selectedAccountID: AccountID?
    @State private var range: StatisticsRange = .lifetime
    @State private var customStart =
        StatisticsQuery.reportingCalendar.date(
            byAdding: .month, value: -1, to: Date()
        ) ?? Date()
    @State private var customEnd = Date()
    @State private var exportDocument: StatisticsJSONDocument?
    @State private var exporting = false
    @State private var importing = false
    @State private var confirmingReset = false

    private var selectedAccount: ServerAccount? {
        model.accounts.first { $0.id == selectedAccountID }
    }

    private var query: StatisticsQuery {
        let start: Date?
        switch range {
        case .lifetime: start = nil
        case .week:
            start = StatisticsQuery.reportingCalendar.date(
                byAdding: .day, value: -7,
                to: StatisticsQuery.reportingCalendar.startOfDay(for: Date())
            )
        case .month:
            start = StatisticsQuery.reportingCalendar.date(
                byAdding: .day, value: -30,
                to: StatisticsQuery.reportingCalendar.startOfDay(for: Date())
            )
        case .custom:
            start = StatisticsQuery.reportingCalendar.startOfDay(
                for: customStart)
        }
        let end =
            range == .custom
            ? StatisticsQuery.reportingCalendar.date(
                byAdding: .day, value: 1,
                to: StatisticsQuery.reportingCalendar.startOfDay(for: customEnd)
            ) : nil
        return StatisticsQuery(
            accountID: selectedAccountID, start: start, end: end
        )
    }

    var body: some View {
        Group {
            switch model.statistics {
            case .idle, .loading:
                ProgressView()
            case .failed(let failure):
                ContentUnavailableView(
                    failure.title,
                    systemImage: failure.systemImage,
                    description: Text(failure.message)
                )
            case .loaded(let summary):
                List {
                    Section {
                        Picker("Account", selection: $selectedAccountID) {
                            Text("All Accounts").tag(nil as AccountID?)
                            ForEach(model.accounts) { account in
                                Text(accountLabel(account))
                                    .tag(Optional(account.id))
                            }
                        }
                        .accessibilityIdentifier("statistics.account")
                        Picker("Range", selection: $range) {
                            ForEach(StatisticsRange.allCases) { value in
                                Text(value.title).tag(value)
                            }
                        }
                        .accessibilityIdentifier("statistics.range")
                        if range == .custom {
                            DatePicker(
                                "From (UTC)", selection: $customStart,
                                displayedComponents: .date)
                            DatePicker(
                                "Through (UTC)", selection: $customEnd,
                                in: customStart..., displayedComponents: .date)
                        }
                    }
                    Section {
                        LabeledContent(
                            "Time Listening",
                            value: duration(
                                summary.realSeconds + liveRealSeconds)
                        )
                        .accessibilityLabel(
                            "Time listening, \(range.title), \(scopeLabel), \(coverageLabel(summary))"
                        )
                        if summary.realTimeCoverage != .thisApp {
                            LabeledContent(
                                "This App",
                                value: duration(
                                    summary.localRealSeconds
                                        + liveRealSeconds)
                            )
                        }
                        LabeledContent(
                            "Audiobook Time",
                            value: duration(
                                summary.audiobookSeconds
                                    + liveAudiobookSeconds)
                        )
                        if let speed = liveAverageSpeed(summary) {
                            LabeledContent(
                                "Average Speed",
                                value: speed.formatted(
                                    .number.precision(
                                        .fractionLength(2)
                                    )
                                ) + "×"
                            )
                        }
                        Text(coverageLabel(summary))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Section("Books") {
                        LabeledContent(
                            "Started",
                            value: summary.booksStarted.formatted()
                        )
                        LabeledContent(
                            "Completed",
                            value: summary.booksCompleted.formatted()
                        )
                        LabeledContent(
                            "Completed Runtime",
                            value: duration(summary.finishedRuntime))
                    }
                    Section("Chapters and Sessions") {
                        LabeledContent(
                            "Chapters Started",
                            value: summary.chaptersStarted.formatted()
                        )
                        LabeledContent(
                            "Chapters Completed",
                            value: summary.chaptersCompleted.formatted()
                        )
                        LabeledContent(
                            "Sessions",
                            value: summary.sessions.formatted()
                        )
                    }
                    if summary.allDeviceBounds.shouldShowUncertainty {
                        Section {
                            Label(
                                "All-device time is between \(duration(summary.allDeviceBounds.lower + liveRealSeconds)) and \(duration(summary.allDeviceBounds.upper + liveRealSeconds)) because Bleat cannot confirm how much of this app’s listening is already included in the server history.",
                                systemImage: "exclamationmark.triangle"
                            )
                        }
                    }
                    if case .loaded(let exploration) = model
                        .statisticsExploration
                    {
                        if !exploration.days.isEmpty {
                            Section("Listening by Day (UTC)") {
                                Chart(exploration.days) {
                                    day in
                                    BarMark(
                                        x: .value("Day", day.date, unit: .day),
                                        y: .value(
                                            "Hours", day.realSeconds / 3600)
                                    )
                                }
                                .frame(height: 180)
                                .accessibilityLabel(
                                    "Daily listening hours in UTC, imported sessions use their recorded date, for \(range.title), \(scopeLabel)"
                                )
                            }
                        }
                        if !exploration.books.isEmpty {
                            Section("Books by Listening Time") {
                                ForEach(exploration.books) { book in
                                    NavigationLink {
                                        List {
                                            LabeledContent(
                                                "Time Listening",
                                                value: duration(
                                                    book.realSeconds))
                                            LabeledContent(
                                                "Audiobook Time",
                                                value: duration(
                                                    book.audiobookSeconds))
                                            LabeledContent(
                                                "Coverage",
                                                value: coverageLabel(
                                                    book.coverage))
                                            LabeledContent(
                                                "Chapters Started in This App",
                                                value: book.chaptersStarted
                                                    .formatted())
                                            LabeledContent(
                                                "Chapters Completed in This App",
                                                value: book.chaptersCompleted
                                                    .formatted())
                                            if let completed = book.completedAt
                                            {
                                                LabeledContent(
                                                    "First Completed",
                                                    value: completed.formatted()
                                                )
                                                LabeledContent(
                                                    "Finished Runtime",
                                                    value: duration(
                                                        book.finishedRuntime))
                                            }
                                            if book.bounds.shouldShowUncertainty
                                            {
                                                LabeledContent(
                                                    "All-device Range",
                                                    value: boundsLabel(
                                                        book.bounds))
                                            }
                                            Text(
                                                "Playback rate and chapter coverage are available only for listening recorded by this app."
                                            )
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                        }
                                        .navigationTitle(book.title)
                                    } label: {
                                        Text(book.title)
                                    }
                                    .accessibilityIdentifier("statistics.book")
                                }
                            }
                        }
                        if !exploration.recentSessions.isEmpty {
                            Section("Recent Sessions") {
                                ForEach(exploration.recentSessions) { session in
                                    NavigationLink {
                                        List {
                                            LabeledContent(
                                                "Started",
                                                value: session.startedAt
                                                    .formatted())
                                            LabeledContent(
                                                "Time Listening",
                                                value: duration(
                                                    session.realSeconds))
                                            LabeledContent(
                                                "Coverage",
                                                value: coverageLabel(
                                                    session.coverage)
                                            )
                                            if let heard = session
                                                .audiobookSeconds
                                            {
                                                LabeledContent(
                                                    "Audiobook Time in This App",
                                                    value: duration(heard))
                                            }
                                            if session.bounds
                                                .shouldShowUncertainty
                                            {
                                                LabeledContent(
                                                    "All-device Range",
                                                    value: boundsLabel(
                                                        session.bounds))
                                            }
                                        }
                                        .navigationTitle(session.title)
                                    } label: {
                                        Text(session.title)
                                    }
                                    .accessibilityIdentifier(
                                        "statistics.session")
                                }
                            }
                        }
                    }
                    if let failure = model.statisticsHistoryFailure {
                        Section {
                            Label(
                                failure.title, systemImage: failure.systemImage)
                            Text(failure.message)
                        }
                    }
                    if let failure = model.statisticsArchiveFailure {
                        Section {
                            Label(
                                failure.title, systemImage: failure.systemImage)
                            Text(failure.message)
                        }
                    }
                    Section("History") {
                        ForEach(model.accounts) { account in
                            if selectedAccountID == nil
                                || selectedAccountID == account.id
                            {
                                let historyState = model.statisticsHistoryState(
                                    for: account)
                                LabeledContent(accountLabel(account)) {
                                    VStack(alignment: .trailing, spacing: 4) {
                                        if case .failed(let failure, _) =
                                            historyState
                                        {
                                            Label(
                                                failure.title,
                                                systemImage: failure.systemImage
                                            )
                                        }
                                        Text(historyLabel(historyState))
                                    }
                                }

                            }
                        }
                    }
                    Section("Your Data") {
                        if let account = selectedAccount {
                            Text(
                                "Exported titles and listening times are personal behavioral data."
                            )
                            .font(.footnote)
                            Button("Export JSON") {
                                Task {
                                    if let data = await model.exportStatistics(
                                        for: account, query: query
                                    ) {
                                        exportDocument = StatisticsJSONDocument(
                                            data: data)
                                        exporting = true
                                    }
                                }
                            }
                            Button("Import JSON") { importing = true }
                            Button(
                                "Reset Listening Statistics", role: .destructive
                            ) {
                                confirmingReset = true
                            }
                            .accessibilityIdentifier("statistics.reset")
                        } else {
                            Text(
                                "Select one account to export, import, or reset its history."
                            )
                        }
                    }
                }
                .refreshable {
                    await model.refreshStatisticsHistory(force: true)
                    await model.synchronizePrivateCloud()
                }
            }
        }
        .environment(\.calendar, StatisticsQuery.reportingCalendar)
        .environment(\.timeZone, .gmt)
        .navigationTitle("Listening Statistics")
        .task {
            guard await model.startStatisticsLiveUpdates(query: query) != nil,
                !Task.isCancelled
            else { return }
            await reload()
            guard !Task.isCancelled else { return }
            await model.refreshStatisticsHistory(force: false)
        }
        .onDisappear { model.stopStatisticsLiveUpdates() }
        .onChange(of: selectedAccountID) { _, _ in
            Task { await reload() }
        }
        .onChange(of: range) { _, _ in
            Task { await reload() }
        }
        .onChange(of: customStart) { _, _ in
            Task { await reload() }
        }
        .onChange(of: customEnd) { _, _ in
            Task { await reload() }
        }
        .fileExporter(
            isPresented: $exporting,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "bleat-listening-statistics"
        ) { _ in exportDocument = nil }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.json]
        ) { result in
            guard let account = selectedAccount else { return }
            Task {
                if case .success(let url) = result {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        var data = Data()
                        for try await byte in handle.bytes {
                            data.append(byte)
                        }
                        _ = await model.importStatistics(data, for: account)
                    } catch {
                        model.reportStatisticsImportFileFailure()
                    }
                } else {
                    model.reportStatisticsImportFileFailure()
                }
            }
        }
        .alert(
            "Reset listening statistics?",
            isPresented: $confirmingReset
        ) {
            Button("Delete \(scopeLabel) Statistics", role: .destructive) {
                Task { _ = await model.resetStatistics(query: query) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This deletes \(scopeLabel) history for \(range.title) from Bleat and its private iCloud copy. Audiobookshelf sessions may return on a later import."
            )
        }
        .accessibilityIdentifier("statistics.view")
    }

    private var scopeLabel: String {
        selectedAccount.map(accountLabel) ?? "All Accounts"
    }

    private var liveRealSeconds: Double {
        guard let slice = model.statisticsLiveSlice,
            query.contains(accountID: slice.accountID, date: slice.startedAt)
        else { return 0 }
        return slice.realSeconds
    }

    private var liveAudiobookSeconds: Double {
        guard let slice = model.statisticsLiveSlice,
            query.contains(accountID: slice.accountID, date: slice.startedAt)
        else { return 0 }
        return slice.audiobookSeconds
    }

    private func historyLabel(_ state: StatisticsHistoryState) -> String {
        func lastImport(_ date: Date?) -> String {
            date.map { "Last imported \($0.formatted())" }
                ?? "No completed import"
        }
        switch state {
        case .notImported: return "Not imported"
        case .incomplete(let progress):
            return
                "Import incomplete: \(progress.completedPages)/\(progress.totalPages) pages. Pull to refresh to resume safely."
        case .current(let date): return lastImport(date)
        case .stale(let date): return "Stale. \(lastImport(date))"
        case .reauthenticationRequired(let date):
            return "Sign-in required. \(lastImport(date))"
        case .failed(let failure, let date):
            return "\(failure.message) \(lastImport(date))"
        }
    }

    private func liveAverageSpeed(_ summary: StatisticsSummary) -> Double? {
        let real = summary.localRealSeconds + liveRealSeconds
        return real > 0
            ? (summary.audiobookSeconds + liveAudiobookSeconds) / real : nil
    }

    private func coverageLabel(_ summary: StatisticsSummary) -> String {
        coverageLabel(summary.realTimeCoverage)
    }

    private func accountLabel(_ account: ServerAccount) -> String {
        "\(account.user.username)@\(account.server.url.host ?? account.server.url.absoluteString)"
    }

    private func boundsLabel(_ bounds: StatisticsTimeBounds) -> String {
        "\(duration(bounds.lower)) – \(duration(bounds.upper))"
    }

    private func coverageLabel(_ coverage: StatisticsCoverage) -> String {
        switch coverage {
        case .thisApp: "This App"
        case .allDevices: "All Devices (imported history)"
        case .approximate: "Approximate all-device time"
        case .stale: "Stale history"
        }
    }

    private func reload() async {
        await model.loadStatistics(query: query)
    }

    private func duration(_ seconds: Double) -> String {
        let totalMinutes = max(0, Int(seconds.rounded())) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return "\(minutes) min"
        }
        return "\(hours) hr \(minutes) min"
    }
}

private enum StatisticsRange: String, CaseIterable, Identifiable {
    case lifetime, week, month, custom
    var id: Self { self }
    var title: String {
        switch self {
        case .lifetime: "Lifetime"
        case .week: "Last 7 Days"
        case .month: "Last 30 Days"
        case .custom: "Custom Dates"
        }
    }
}

private struct StatisticsJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    private let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnknown)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct RemoteTelemetryDiagnosticsSection: View {
    @Bindable var model: AppModel

    var body: some View {
        Section {
            LabeledContent(
                "OpenTelemetry Token",
                value: model.remoteTelemetryTokenAvailability.diagnosticsLabel
            )
            .accessibilityIdentifier("diagnostics.telemetry.token")
            LabeledContent(
                "Share diagnostic telemetry",
                value: model.remoteTelemetryEnabled ? "On" : "Off"
            )
            .accessibilityIdentifier("diagnostics.telemetry.consent")
            #if os(iOS)
                if let settingsURL = URL(
                    string: UIApplication.openSettingsURLString
                ) {
                    Link("Open System Settings", destination: settingsURL)
                        .accessibilityIdentifier(
                            "diagnostics.telemetry.settings")
                }
            #endif
        } header: {
            Text("Privacy")
        } footer: {
            #if os(iOS)
                Text(
                    "Change diagnostic sharing in system Settings under Apps > Bleat. Sharing is optional and does not affect local Diagnostics."
                )
                .accessibilityIdentifier("diagnostics.telemetry.explanation")
            #else
                Text("Remote diagnostic telemetry is unavailable on macOS.")
            #endif
        }
    }
}

private struct PrivateCloudBackupSection: View {
    let model: AppModel
    @State private var confirmingExport = false
    @State private var capturing = false
    @State private var exporting = false
    @State private var importing = false
    @State private var previewURL: URL?
    @State private var reviewing = false
    @State private var otherDevicesPaused = false
    @State private var confirmingRestore = false
    @State private var confirmingAdoption = false
    @State private var restoring = false
    @State private var failure: String?
    @State private var document: StatisticsJSONDocument?
    @State private var review: AppCloudRestoreReview?
    @State private var restoreResult: AppCloudRestoreResult?
    private var working: Bool {
        capturing || exporting || previewURL != nil || reviewing || restoring
    }

    var body: some View {
        Section("iCloud Data") {
            Button("Export iCloud Data…", systemImage: "square.and.arrow.up") {
                confirmingExport = true
            }
            .disabled(working)
            .accessibilityIdentifier("settings.icloud.exportBackup")

            Button(
                "Restore from Export…", systemImage: "doc.text.magnifyingglass"
            ) {
                failure = nil
                review = nil
                restoreResult = nil
                otherDevicesPaused = false
                #if DEBUG
                    if UITestAppService.hasExplicitScenario(),
                        ProcessInfo.processInfo.arguments.contains(where: {
                            $0.hasPrefix(
                                "--ui-testing-isolated-restore-fixture=")
                        })
                    {
                        reviewing = true
                        Task {
                            defer { reviewing = false }
                            do {
                                review =
                                    try await model.previewPrivateCloudRestore(
                                        PrivateCloudIsolatedRestore
                                            .syntheticUITestExport())
                            } catch { failure = failureMessage(error) }
                        }
                        return
                    }
                #endif
                importing = true
            }
            .disabled(working)
            .accessibilityIdentifier("settings.icloud.previewRestore")

            if restoreResult == nil || restoreResult == .unchanged {
                Button("Check for a Restore from Another Device") {
                    Task {
                        do {
                            if try await model.checkForRestoreFromAnotherDevice()
                            {
                                restoreResult = .restoreFromAnotherDevice
                            } else {
                                failure = nil
                                restoreResult = nil
                            }
                        } catch { failure = failureMessage(error) }
                    }
                }
                .disabled(working)
            }
            if capturing { ProgressView("Reading Bleat data from iCloud…") }
            if previewURL != nil || reviewing {
                ProgressView("Checking the backup…")
            }
            if restoring {
                ProgressView("Preparing and verifying the replacement…")
            }
            if let failure { Text(failure).foregroundStyle(.red) }
            if let review, !restoring {
                previewDetails(review.plan)
                Toggle(
                    "I’ve turned off Bleat iCloud sync on my other devices",
                    isOn: $otherDevicesPaused
                )
                .accessibilityIdentifier(
                    "settings.icloud.restoreOtherDevicesPaused")
                Text(
                    "Keep sync off on other devices. Older Bleat versions cannot follow the restored data."
                )
                .foregroundStyle(.secondary)
                Button("Review Sync Pause and Restore…") {
                    confirmingRestore = true
                }
                .disabled(!otherDevicesPaused)
                .accessibilityIdentifier("settings.icloud.restoreReview")
            }
            if let restoreResult {
                switch restoreResult {
                case .unchanged:
                    Text(
                        "The same backup is already selected. Sync is off on this device."
                    )
                case .restartRequired:
                    Text(
                        "iCloud data was restored. Close and reopen Bleat to load it. Sync will stay off."
                    )
                    .accessibilityIdentifier(
                        "settings.icloud.restoreRestartRequired")
                case .restoreFromAnotherDevice:
                    Text(
                        "Another device restored Bleat’s iCloud data. Load it here before turning sync on."
                    )
                    Button("Load Restored iCloud Data…") {
                        confirmingAdoption = true
                    }
                case .pendingVerification:
                    Text(
                        "Bleat hasn’t verified the restore outcome. Keep sync off and check the result before trying another restore."
                    )
                    Button("Check Restore Status") {
                        Task { await checkRestoreStatus() }
                    }
                }
            }
        }
        .confirmationDialog(
            "Disable Sync and Load Restored iCloud Data?",
            isPresented: $confirmingAdoption, titleVisibility: .visible
        ) {
            Button("Disable Sync and Load", role: .destructive) {
                Task {
                    restoring = true
                    defer { restoring = false }
                    do {
                        restoreResult =
                            try await model.adoptRestoreFromAnotherDevice()
                    } catch { failure = failureMessage(error) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Bleat will use a new local app store. Existing downloads and local-only data are kept separately, but will not appear in the restored state. Close and reopen Bleat after loading; sync stays off."
            )
        }
        .confirmationDialog(
            "Export Private iCloud Data?", isPresented: $confirmingExport,
            titleVisibility: .visible
        ) {
            Button("Continue to Save") {
                failure = nil
                capturing = true
            }
        } message: {
            Text(
                "The backup contains private listening history and server profiles, not Keychain credentials or downloads. Keep it private and choose a device-local destination if you don’t want it synced."
            )
        }
        .alert(
            "Disable Sync and Replace iCloud Data?",
            isPresented: $confirmingRestore
        ) {
            Button("Disable Sync and Restore", role: .destructive) {
                guard otherDevicesPaused, review != nil else { return }
                failure = nil
                restoring = true
            }
            .accessibilityIdentifier("settings.icloud.restoreConfirm")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("settings.icloud.restoreCancel")
        } message: {
            Text(
                "Bleat will turn off sync on this device, verify the entire replacement, and switch which iCloud data it uses. The previous cloud and local data are kept separately. Old downloads and local-only data won’t appear in the restored app. Close and reopen Bleat afterward; sync stays off."
            )
        }
        .task {
            await checkRestoreStatus()
        }
        .task(id: capturing) {
            guard capturing else { return }
            defer { capturing = false }
            do {
                let data = try await model.capturePrivateCloudBackup()
                try Task.checkCancellation()
                document = StatisticsJSONDocument(data: data)
                exporting = true
            } catch {
                if !Task.isCancelled { failure = failureMessage(error) }
            }
        }
        .task(id: restoring) {
            guard restoring, let review else { return }
            defer {
                restoring = false
                self.review = nil
                otherDevicesPaused = false
            }
            do {
                restoreResult = try await model.replacePrivateCloudRestore(
                    review)
            } catch AppCloudRestoreFailure.pendingVerification {
                restoreResult = .pendingVerification
            } catch {
                if !Task.isCancelled { failure = failureMessage(error) }
            }
        }
        .fileExporter(
            isPresented: $exporting, document: document, contentTypes: [.json],
            defaultFilename: "bleat-private-icloud-backup"
        ) { result in
            document = nil
            if case .failure = result {
                failure = "Could not save the iCloud backup."
            }
        } onCancellation: {
            document = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) {
            result in
            guard case .success(let url) = result, !working else { return }
            previewURL = url
        }
        .task(id: previewURL) {
            guard let url = previewURL else { return }
            defer { previewURL = nil }
            do {
                let bytes = try await Self.readBackup(at: url)
                let result = try await model.previewPrivateCloudRestore(bytes)
                try Task.checkCancellation()
                review = result
            } catch AppCloudRestoreFailure.pendingVerification {
                restoreResult = .pendingVerification
            } catch {
                if !Task.isCancelled { failure = failureMessage(error) }
            }
        }
    }

    private func checkRestoreStatus() async {
        guard !restoring else { return }
        do {
            let result = try await model.verifyPendingPrivateCloudRestore()
            if result != .unchanged { restoreResult = result }
        } catch {
            if restoreResult == .pendingVerification {
                failure =
                    "Could not verify the previous restore. Sync should stay off."
            }
        }
    }

    private func previewDetails(_ plan: PrivateCloudBackup.ReplacePlan)
        -> some View
    {
        Group {
            LabeledContent(
                "Records in backup", value: plan.source.recordCount.formatted())
            LabeledContent(
                "Records now in iCloud",
                value: plan.current.recordCount.formatted())
            LabeledContent("Would add", value: plan.create.formatted())
            LabeledContent("Would replace", value: plan.replace.formatted())
            LabeledContent("Would remove", value: plan.remove.formatted())
            DisclosureGroup("Records by type") {
                recordCount("Server accounts", .account, plan)
                recordCount("Settings", .configuration, plan)
                recordCount("Listening slices", .listening, plan)
                recordCount("Book completions", .completion, plan)
                recordCount("Remote listening sessions", .remoteSession, plan)
            }
            Text(
                "This replaces the iCloud data Bleat uses. Local-only data and the previous cloud generation are retained separately."
            )
            .foregroundStyle(.secondary)
        }
    }

    private func recordCount(
        _ label: String, _ kind: PrivateCloudBackup.Kind,
        _ plan: PrivateCloudBackup.ReplacePlan
    ) -> some View {
        let current = plan.current.recordsByType[kind.rawValue, default: 0]
        let backup = plan.source.recordsByType[kind.rawValue, default: 0]
        return LabeledContent(
            label,
            value: "\(current.formatted()) now, \(backup.formatted()) in backup"
        )
    }

    @concurrent
    private nonisolated static func readBackup(at url: URL) async throws -> Data
    {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        for try await byte in handle.bytes {
            guard data.count < PrivateCloudBackup.maximumArchiveBytes else {
                throw PrivateCloudBackup.Failure.archiveTooLarge
            }
            data.append(byte)
        }
        return data
    }

    private func failureMessage(_ error: any Error) -> String {
        if case .staleReview = error as? AppCloudRestoreFailure {
            return
                "iCloud data changed since this preview. Select the backup again to review a fresh restore."
        }
        return switch error as? PrivateCloudBackup.Failure {
        case .accountMismatch:
            "This backup belongs to a different iCloud account."
        case .unsupportedVersion: "This is not a supported full iCloud backup."
        case .archiveTooLarge: "This backup exceeds the supported size."
        default: "Bleat could not complete the iCloud data operation."
        }
    }
}

private struct ICloudSettingsView: View {
    @Bindable var model: AppModel
    @State private var showDisableCloudSyncConfirmation = false
    @State private var showClearCloudDataConfirmation = false

    var body: some View {
        Form {
            cloudSection
            PrivateCloudBackupSection(model: model)
            cloudDataClearSection
        }
        .navigationTitle("iCloud")
        .confirmationDialog(
            "Turn Off iCloud Sync?",
            isPresented: $showDisableCloudSyncConfirmation,
            titleVisibility: .visible
        ) {
            Button("Keep Data in iCloud") {
                Task {
                    await model.setPrivateCloudSyncEnabled(
                        false,
                        deleteCloudData: false
                    )
                }
            }
            if model.cloudDataDeletionAvailability == .available {
                Button("Delete Data from iCloud", role: .destructive) {
                    Task {
                        await model.setPrivateCloudSyncEnabled(
                            false,
                            deleteCloudData: true
                        )
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Your statistics, accounts, preferences, and credentials remain on this device."
            )
        }
        .alert(
            "Delete Bleat Data from iCloud?",
            isPresented: $showClearCloudDataConfirmation
        ) {
            Button("Delete Bleat Data from iCloud", role: .destructive) {
                Task { await model.clearPrivateCloudData() }
            }
            .accessibilityIdentifier("settings.icloud.clear.confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Deletes Bleat’s synced data from iCloud and turns off iCloud sync. Data on this device is kept. Other devices with sync enabled can upload data again."
            )
        }
    }

    private var cloudSection: some View {
        Section {
            Toggle(
                "Sync with iCloud",
                isOn: Binding(
                    get: {
                        model.privateCloudSyncEnabled
                    },
                    set: { enabled in
                        if enabled {
                            Task {
                                await model.setPrivateCloudSyncEnabled(true)
                            }
                        } else {
                            showDisableCloudSyncConfirmation = true
                        }
                    }
                )
            )
            .disabled(
                model.privateCloudDataClearState == .clearing
                    || model.privateCloudState == .syncing
                    || model.privateCloudState == .cancelling
                    || model.privateCloudState.isStopping
            )
            .accessibilityIdentifier("settings.icloud.enabled")

            if model.canCancelPrivateCloudSynchronization {
                Button(
                    "Cancel Sync",
                    systemImage: "xmark.circle",
                    role: .destructive
                ) {
                    Task {
                        await model.cancelPrivateCloudSynchronization()
                    }
                }
                .accessibilityIdentifier("settings.icloud.cancel")
            } else if model.privateCloudState == .cancelling {
                ProgressView("Cancelling…")
                    .accessibilityIdentifier("settings.icloud.cancelling")
            } else if model.privateCloudState.isStopping {
                ProgressView("Stopping iCloud sync…")
                    .accessibilityIdentifier("settings.icloud.stopping")
            } else {
                Button(
                    privateCloudSyncButtonTitle,
                    systemImage: "arrow.triangle.2.circlepath"
                ) {
                    Task {
                        await model.synchronizePrivateCloud()
                    }
                }
                .disabled(
                    !model.privateCloudSyncEnabled
                        || model.privateCloudState == .syncing
                        || !privateCloudFailureAllowsRetry
                )
                .accessibilityIdentifier("settings.icloud.syncNow")
            }

            if model.privateCloudState == .cancelled {
                Text("iCloud synchronization was cancelled.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.icloud.cancelled")
            }

            if case .failed(let failure) = model.privateCloudState {
                Label(failure.title, systemImage: failure.systemImage)
                Text(failure.message)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("settings.icloud.error")
            }
            if case .stopping(let failure) = model.privateCloudState {
                Label(failure.title, systemImage: failure.systemImage)
                Text(failure.message)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Sync")
        } footer: {
            Text(
                "Syncs listening statistics, account details, preferences, and native usernames and passwords. Access and refresh tokens stay on this device."
            )
        }
    }

    private var privateCloudSyncButtonTitle: String {
        switch model.privateCloudState {
        case .cancelled, .failed:
            "Retry Sync"
        case .disabled, .idle, .syncing, .cancelling, .stopping:
            "Sync Now"
        }
    }

    private var privateCloudFailureAllowsRetry: Bool {
        if case .failed(let failure) = model.privateCloudState {
            return failure.allowsRetry
        }
        return true
    }

    private var cloudDataClearSection: some View {
        Section("Delete Data") {
            switch model.cloudDataDeletionAvailability {
            case .available:
                Button("Delete Bleat Data from iCloud", role: .destructive) {
                    showClearCloudDataConfirmation = true
                }
                .disabled(
                    model.privateCloudDataClearState == .clearing
                        || model.isResettingLocalData
                )
                .accessibilityIdentifier("settings.icloud.clear")
            case .restoredGeneration:
                Text(
                    "Bleat can’t delete restored iCloud data from this screen."
                )
                .foregroundStyle(.secondary)
            case .restorePending:
                Text(
                    "Finish checking or loading the restore before deleting iCloud data."
                )
                .foregroundStyle(.secondary)
            case .unavailable:
                Text("Bleat can’t check whether iCloud data can be deleted.")
                    .foregroundStyle(.secondary)
            }

            switch model.privateCloudDataClearState {
            case .idle:
                EmptyView()
            case .clearing:
                ProgressView("Deleting Bleat data from iCloud…")
            case .cleared:
                Text("Bleat data deleted from iCloud. iCloud sync is off.")
                    .accessibilityIdentifier("settings.icloud.clear.completed")
            case .failed:
                // The sync section reports the typed failure.
                EmptyView()
            }
        }
    }
}

private struct SettingsView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: AppNavigationCoordinator
    @State private var showAddAccount = false
    @State private var editingAccount: ServerAccount?
    @State private var showResetLocalDataConfirmation = false

    @ColourSchemePreference private var colourScheme

    var body: some View {
        NavigationStack(path: $navigation.settingsPath) {
            Form {
                Section("Accounts") {
                    ForEach(model.accounts, id: \.id) { account in
                        Button {
                            model.prepareAccountLogin()
                            editingAccount = account
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(account.user.username)
                                    Text(account.server.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if account.id == model.account?.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                        .disabled(model.accountActionStatus == .switching)
                        .accessibilityIdentifier(
                            "settings.account.\(account.id.rawValue)"
                        )
                    }
                    Button("Add Account", systemImage: "plus.app") {
                        model.prepareAccountLogin()
                        showAddAccount = true
                    }
                    .accessibilityIdentifier("settings.addAccount")
                }

                if case .failed(let failure) = model.accountActionStatus {
                    Section {
                        Label(failure.title, systemImage: failure.systemImage)
                        Text(failure.message)
                            .foregroundStyle(.red)
                    }
                }

                if model.privateCloudSyncAvailable {
                    Section {
                        NavigationLink {
                            ICloudSettingsView(model: model)
                        } label: {
                            Label("iCloud", systemImage: "icloud")
                        }
                        .accessibilityIdentifier("settings.icloud.open")
                    }
                }

                Section("Appearance") {
                    Picker("Colour Scheme", selection: $colourScheme) {
                        ForEach(ColourScheme.allCases, id: \.self) { scheme in
                            Text(scheme.rawValue.capitalized)
                                .tag(scheme)
                        }
                    }
                    .accessibilityIdentifier("settings.appearance.tint")
                    .tint(colourScheme.color)
                }

                Section("Downloads") {
                    if DownloadModel.supportsNetworkPolicySelection {
                        Toggle(
                            "Wi-Fi Only",
                            isOn: Binding(
                                get: {
                                    model.downloads.networkPolicy == .wifiOnly
                                },
                                set: { wifiOnly in
                                    model.downloads.setNetworkPolicy(
                                        wifiOnly ? .wifiOnly : .allowCellular
                                    )
                                }
                            )
                        )
                        .accessibilityIdentifier(
                            "settings.downloads.wifiOnly"
                        )
                    }

                    let maximumPreference =
                        MaximumConcurrentDownloadsPreference(
                            model.downloads.maximumConcurrentDownloads
                        )
                    Stepper(
                        label: {
                            LabeledContent(
                                "Maximum Concurrent Downloads",
                                value: String(maximumPreference.value)
                            )
                        },
                        onIncrement: maximumPreference.canIncrement
                            ? {
                                model.downloads
                                    .setMaximumConcurrentDownloads(
                                        maximumPreference.incremented.value
                                    )
                            } : nil,
                        onDecrement: maximumPreference.canDecrement
                            ? {
                                model.downloads
                                    .setMaximumConcurrentDownloads(
                                        maximumPreference.decremented.value
                                    )
                            } : nil
                    )
                    .accessibilityLabel("Maximum Concurrent Downloads")
                    .accessibilityValue(
                        String(model.downloads.maximumConcurrentDownloads)
                    )
                    .accessibilityIdentifier(
                        "settings.downloads.maximumConcurrent"
                    )

                    let lookahead = model.downloads.automaticLookahead
                    Stepper(
                        label: {
                            LabeledContent(
                                "Files Ahead",
                                value: lookahead.label
                            )
                        },
                        onIncrement: lookahead.canIncrement
                            ? {
                                model.downloads.setAutomaticLookahead(
                                    lookahead.incremented
                                )
                            } : nil,
                        onDecrement: lookahead.canDecrement
                            ? {
                                model.downloads.setAutomaticLookahead(
                                    lookahead.decremented
                                )
                            } : nil
                    )
                    .accessibilityLabel("Files Ahead")
                    .accessibilityValue(lookahead.label)
                    .accessibilityIdentifier(
                        "settings.downloads.filesAhead"
                    )

                    Picker(
                        "Delete Automatic Downloads",
                        selection: Binding(
                            get: {
                                model.downloads.automaticCleanupPolicy
                            },
                            set: { value in
                                model.downloads.setAutomaticCleanupPolicy(
                                    value
                                )
                            }
                        )
                    ) {
                        ForEach(
                            AutomaticDownloadCleanupPolicy.allCases
                        ) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                    .accessibilityIdentifier(
                        "settings.downloads.automaticCleanup"
                    )

                    NavigationLink {
                        DownloadStorageView(model: model)
                    } label: {
                        LabeledContent(
                            "Manage Downloads",
                            value: downloadStorageText
                        )
                    }
                    .accessibilityIdentifier(
                        "settings.downloads.manage"
                    )
                }

                Section("Playback") {
                    Picker(
                        "Skip Back",
                        selection: Binding(
                            get: {
                                model.playback.skipBackwardInterval
                            },
                            set: { value in
                                model.playback.setSkipBackwardInterval(value)
                            }
                        )
                    ) {
                        ForEach(PlaybackSkipInterval.allCases) { value in
                            Text(value.label).tag(value)
                        }
                    }
                    .accessibilityIdentifier(
                        "settings.playback.skipBackward"
                    )

                    Picker(
                        "Skip Forward",
                        selection: Binding(
                            get: {
                                model.playback.skipForwardInterval
                            },
                            set: { value in
                                model.playback.setSkipForwardInterval(value)
                            }
                        )
                    ) {
                        ForEach(PlaybackSkipInterval.allCases) { value in
                            Text(value.label).tag(value)
                        }
                    }
                    .accessibilityIdentifier(
                        "settings.playback.skipForward"
                    )

                    Picker(
                        "Resume Rewind",
                        selection: Binding(
                            get: {
                                model.playback.resumeRewind
                            },
                            set: { value in
                                model.playback.setResumeRewind(value)
                            }
                        )
                    ) {
                        ForEach(ResumeRewind.allCases) { value in
                            Text(value.label).tag(value)
                        }
                    }
                    .accessibilityIdentifier(
                        "settings.playback.resumeRewind"
                    )
                }

                Section {
                    Picker(
                        "Previous Command",
                        selection: Binding(
                            get: {
                                model.playback.previousCommandAction
                            },
                            set: { value in
                                model.playback.setPreviousCommandAction(value)
                            }
                        )
                    ) {
                        ForEach(HeadphoneCommandAction.allCases) { action in
                            Text(action.label).tag(action)
                        }
                    }
                    .accessibilityIdentifier(
                        "settings.playback.previousCommand"
                    )

                    Picker(
                        "Next Command",
                        selection: Binding(
                            get: {
                                model.playback.nextCommandAction
                            },
                            set: { value in
                                model.playback.setNextCommandAction(value)
                            }
                        )
                    ) {
                        ForEach(HeadphoneCommandAction.allCases) { action in
                            Text(action.label).tag(action)
                        }
                    }
                    .accessibilityIdentifier(
                        "settings.playback.nextCommand"
                    )
                } header: {
                    Text("Headphone Controls")
                } footer: {
                    Text(
                        "AirPods send Previous and Next commands. Bleat cannot identify which AirPod or tap count sent them."
                    )
                }

                Section {
                    settingsDestinationLink(
                        "Listening Stats",
                        systemImage: "chart.bar",
                        destination: .statistics,
                        accessibilityIdentifier: "settings.statistics"
                    )
                    settingsDestinationLink(
                        "About",
                        systemImage: "info.circle",
                        destination: .about,
                        accessibilityIdentifier: "settings.about"
                    )
                    settingsDestinationLink(
                        "Diagnostics",
                        systemImage: "stethoscope",
                        destination: .diagnostics,
                        accessibilityIdentifier: "settings.diagnostics"
                    )
                }

                localDataResetSection
            }
            .accessibilityIdentifier("settings.form")
            .navigationTitle("Settings")
            .navigationDestination(for: DeepLinkSettingsDestination.self) {
                destination in
                switch destination {
                case .root:
                    EmptyView()
                case .diagnostics:
                    DiagnosticsView(model: model)
                case .statistics:
                    StatisticsView(model: model)
                case .about:
                    AboutView()
                }
            }
            .sheet(isPresented: $showAddAccount) {
                NativeLoginView(
                    model: model,
                    navigationTitle: "Add Account"
                ) {
                    showAddAccount = false
                } onCancel: {
                    showAddAccount = false
                }
            }
            .sheet(item: $editingAccount) { account in
                AccountEditorView(
                    model: model,
                    account: account
                ) {
                    editingAccount = nil
                } onCancel: {
                    editingAccount = nil
                }
            }
            .alert(
                "Reset All Local Data?",
                isPresented: $showResetLocalDataConfirmation
            ) {
                Button("Reset All Local Data", role: .destructive) {
                    Task {
                        await model.resetLocalData()
                    }
                }
                .accessibilityIdentifier("settings.resetLocalData.confirm")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("settings.resetLocalData.cancel")
            } message: {
                Text(
                    "This cannot be undone. Also deletes credentials from iCloud Keychain."
                )
                .accessibilityIdentifier("settings.resetLocalData.message")
            }
        }
    }

    private var localDataResetSection: some View {
        Section {
            Button("Reset All Local Data", role: .destructive) {
                showResetLocalDataConfirmation = true
            }
            .disabled(
                model.isResettingLocalData
                    || model.privateCloudDataClearState == .clearing
            )
            .accessibilityIdentifier("settings.resetLocalData")

            if model.isResettingLocalData {
                ProgressView("Resetting local data…")
            }
            if let failure = model.localDataResetFailure {
                Label(failure.title, systemImage: failure.systemImage)
                Text(failure.message)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("settings.resetLocalData.error")
            }
        } header: {
            Text("Data")
        } footer: {
            Text(
                "Erases accounts, downloads, caches, listening data, preferences, and saved credentials. This does not delete data from your Audiobookshelf server or Bleat data in iCloud; Bleat turns off iCloud sync so erased data is not restored. If iCloud Keychain is enabled, saved native credentials are also removed from it."
            )
        }
    }

    private func settingsDestinationLink(
        _ title: String,
        systemImage: String,
        destination: DeepLinkSettingsDestination,
        accessibilityIdentifier: String
    ) -> some View {
        NavigationLink(value: destination) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(colourScheme.color)
            }
        }
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private var downloadStorageText: String {
        ByteCountFormatter.string(
            fromByteCount: storedDownloadBytes(model.downloads.records),
            countStyle: .file
        )
    }

}

private struct DownloadsView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationStack {
            DownloadStorageView(model: model)
        }
    }
}

private struct DownloadStorageView: View {
    @Bindable var model: AppModel
    @State private var showRemoveAllConfirmation = false

    var body: some View {
        Group {
            if model.downloads.records.isEmpty {
                ContentUnavailableView(
                    "No Downloads",
                    systemImage: "arrow.down.circle"
                )
            } else {
                List {
                    storageSummary
                    ForEach(accountGroups, id: \.accountID) { group in
                        Section {
                            ForEach(
                                group.records,
                                id: \.manifest.downloadID
                            ) { record in
                                downloadRow(record)
                            }
                        } header: {
                            Text(accountLabel(group.accountID))
                        } footer: {
                            Text(
                                "\(byteCount(group.storedBytes)) stored"
                            )
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .top) {
            if let failure = model.downloads.presentedFailure {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(failure.title, systemImage: failure.systemImage)
                        Text(failure.message)
                    }
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("downloads.error")
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") {
                        model.downloads.dismissFailure()
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("downloads.error.dismiss")
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
            }
        }
        .navigationTitle("Downloads")
        .confirmationDialog(
            "Remove Downloads?",
            isPresented: $showRemoveAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Downloads", role: .destructive) {
                Task {
                    await model.downloads.removeAll(
                        excluding: protectedDownloadID
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if protectedDownloadID == nil {
                Text(
                    "This removes all audiobook files stored on this device."
                )
            } else {
                Text(
                    "This removes every downloaded audiobook except the one currently playing."
                )
            }
        }
    }

    private var storageSummary: some View {
        Section("Storage") {
            LabeledContent(
                "Audiobooks",
                value: String(model.downloads.records.count)
            )
            LabeledContent("Stored", value: byteCount(totalStoredBytes))
            LabeledContent(
                "Available Offline",
                value: String(completeDownloadCount)
            )
            Button(
                protectedDownloadID == nil
                    ? "Remove All Downloads"
                    : "Remove Other Downloads",
                systemImage: "trash",
                role: .destructive
            ) {
                showRemoveAllConfirmation = true
            }
            .disabled(removableDownloadCount == 0)
            .accessibilityIdentifier("downloads.removeAll")
        }
    }

    private var accountGroups: [DownloadAccountGroup] {
        Dictionary(
            grouping: model.downloads.records,
            by: \.manifest.accountID
        )
        .map {
            DownloadAccountGroup(
                accountID: $0.key,
                records: $0.value
            )
        }
        .sorted {
            accountLabel($0.accountID).localizedStandardCompare(
                accountLabel($1.accountID)
            ) == .orderedAscending
        }
    }

    private var totalStoredBytes: Int64 {
        storedDownloadBytes(model.downloads.records)
    }

    private var completeDownloadCount: Int {
        model.downloads.records.count {
            model.downloads.isFullBookAvailable($0)
        }
    }

    private var protectedDownloadID: DownloadID? {
        guard let accountID = model.playback.accountID,
            let itemID = model.playback.itemID
        else {
            return nil
        }
        return model.downloads.record(
            accountID: accountID,
            itemID: itemID
        )?.manifest.downloadID
    }

    private var removableDownloadCount: Int {
        model.downloads.records.count {
            $0.manifest.downloadID != protectedDownloadID
        }
    }

    @ViewBuilder
    private func downloadRow(_ record: DownloadedBookRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(record.detail.title)
                    .font(.headline)
                Spacer()
                if record.manifest.purpose == .automaticCache {
                    Label("Automatic", systemImage: "arrow.down.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                DownloadTransferButton(
                    downloads: model.downloads,
                    record: record,
                    account: model.account,
                    canStart: downloadCanStart(record),
                    identifierPrefix: "downloads"
                )
            }
            ProgressView(
                value: model.downloads.progress[
                    record.manifest.downloadID
                ]
                    ?? (downloadIsComplete(record) ? 1 : 0)
            )
            .accessibilityIdentifier(
                "downloads.progress.\(record.manifest.downloadID.rawValue)"
            )
            HStack {
                Text(downloadStateLabel(record))
                Spacer()

                Text(
                    "\(byteCount(model.downloads.displayedDownloadedByteLength(for: record))) of \(byteCount(model.downloads.expectedByteLength(for: record)))"
                )
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if record.manifest.downloadID == protectedDownloadID {
                Label("Playing", systemImage: "speaker.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if downloadCanStart(record), !downloadIsActive(record),
                model.account?.id != record.manifest.accountID
            {
                Text("Account required to download.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .swipeActions {
            if record.manifest.downloadID != protectedDownloadID,
                model.downloads.controlSnapshot(for: record).actions.contains(
                    .remove
                )
            {
                Button("Delete", role: .destructive) {
                    Task {
                        await model.removeDownload(record)
                    }
                }
            }
        }
    }

    private func downloadStateLabel(
        _ record: DownloadedBookRecord
    ) -> String {
        downloadControlLabel(
            model.downloads.controlSnapshot(for: record).phase
        )
    }

    private func downloadIsComplete(
        _ record: DownloadedBookRecord
    ) -> Bool {
        if record.manifest.purpose == .automaticCache {
            return model.downloads.automaticCacheState(
                for: record
            ) == .cached
        }
        return model.downloads.isFullBookAvailable(record)
    }

    private func downloadCanStart(
        _ record: DownloadedBookRecord
    ) -> Bool {
        if record.manifest.purpose == .automaticCache {
            return model.downloads.automaticCacheState(for: record) != .cached
        }
        return !downloadIsComplete(record)
    }

    private func downloadIsActive(
        _ record: DownloadedBookRecord
    ) -> Bool {
        let snapshot = model.downloads.controlSnapshot(for: record)
        return snapshot.actions.contains(.cancel)
            || snapshot.phase == .cancelling
    }

    private func accountLabel(_ accountID: AccountID) -> String {
        guard
            let account = model.accounts.first(where: {
                $0.id == accountID
            })
        else {
            return "Saved account"
        }
        let host = account.server.url.host ?? account.server.url.absoluteString
        return "\(account.user.username) · \(host)"
    }

    private func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(
            fromByteCount: max(value, 0),
            countStyle: .file
        )
    }
}

private func downloadControlLabel(_ phase: DownloadControlPhase) -> String {
    switch phase {
    case .waitingToDownload:
        "Waiting to download"
    case .downloading:
        "Downloading"
    case .waitingForNetwork:
        "Waiting for network"
    case .retrying:
        "Retrying download"
    case .pausing:
        "Pausing…"
    case .paused:
        "Paused"
    case .resuming:
        "Continuing…"
    case .cancelling:
        "Stopping…"
    case .cancelled:
        "Stopped"
    case .pauseFailed:
        "Pause failed"
    case .repairNeeded:
        "Repair needed"
    case .failed:
        "Download failed"
    case .complete:
        "Downloaded"
    case .deleting:
        "Removing"
    case .caching:
        "Caching"
    case .cached:
        "Downloaded"
    case .cacheFailed:
        "Cache failed"
    }
}

private func downloadControlIcon(_ phase: DownloadControlPhase) -> String {
    switch phase {
    case .waitingToDownload:
        "clock"
    case .downloading, .caching:
        "arrow.down.circle"
    case .waitingForNetwork:
        "wifi.exclamationmark"
    case .retrying:
        "arrow.clockwise.circle"
    case .pausing, .paused:
        "pause.circle"
    case .resuming:
        "play.circle"
    case .cancelling, .cancelled:
        "xmark.circle"
    case .pauseFailed, .repairNeeded, .failed, .cacheFailed:
        "exclamationmark.circle"
    case .complete, .cached:
        "checkmark.circle.fill"
    case .deleting:
        "trash"
    }
}

enum DownloadByteProgressFormatter {
    private struct Unit {
        let byteCount: Double
        let symbol: String
    }

    static func string(
        downloadedBytes: Int64,
        expectedBytes: Int64
    ) -> String {
        let expectedBytes = max(expectedBytes, 0)
        let unit = unit(for: expectedBytes)
        let downloaded = formattedValue(
            bytes: max(downloadedBytes, 0),
            unit: unit
        )
        let expected = formattedValue(bytes: expectedBytes, unit: unit)
        return "\(downloaded)/\(expected) \(unit.symbol)"
    }

    private static func unit(for expectedBytes: Int64) -> Unit {
        switch expectedBytes {
        case 1_000_000_000_000...:
            Unit(byteCount: 1_000_000_000_000, symbol: "TB")
        case 1_000_000_000...:
            Unit(byteCount: 1_000_000_000, symbol: "GB")
        case 1_000_000...:
            Unit(byteCount: 1_000_000, symbol: "MB")
        case 1_000...:
            Unit(byteCount: 1_000, symbol: "KB")
        default:
            Unit(byteCount: 1, symbol: "bytes")
        }
    }

    private static func formattedValue(bytes: Int64, unit: Unit) -> String {
        let value = Double(bytes) / unit.byteCount
        if value < 10, abs(value - value.rounded()) >= 0.05 {
            return value.formatted(
                .number.precision(.fractionLength(1))
            )
        }
        return value.formatted(.number.precision(.fractionLength(0)))
    }
}

private struct DownloadAccountGroup {
    let accountID: AccountID
    let records: [DownloadedBookRecord]

    var storedBytes: Int64 {
        storedDownloadBytes(records)
    }
}

private func storedDownloadBytes(
    _ records: [DownloadedBookRecord]
) -> Int64 {
    records.reduce(0) { total, record in
        let (sum, overflow) = total.addingReportingOverflow(
            record.manifest.storedByteLength
        )
        return overflow ? Int64.max : sum
    }
}

extension StatisticsRepositoryError {
    var presentationTitle: String {
        switch self {
        case .invalidSample: "Invalid listening sample"
        case .invalidSlice: "Invalid listening slice"
        case .invalidCompletion: "Invalid completion record"
        case .persistenceFailed: "Statistics storage unavailable"
        case .segmentFailure(let failure):
            failure.cause == .partialRangeResetUnsupported
                || failure.cause == .ambiguousResetOverlap
                ? "Reset needs a wider range"
                : "Listening history needs attention"
        case .invalidArchive: "Invalid statistics archive"
        case .invalidAccountMapping: "Archive belongs to another account"
        case .partialSessionResetRequiresFullSession:
            "Reset needs a wider range"
        }
    }

    var presentationMessage: String {
        switch self {
        case .invalidSample: "The playback sample could not be recorded."
        case .invalidSlice:
            "A listening slice failed validation. Existing history was preserved."
        case .invalidCompletion:
            "The completion record failed validation. Existing history was preserved."
        case .persistenceFailed:
            "Bleat could not read or save statistics on this device. Try again."
        case .segmentFailure(let failure):
            switch failure.cause {
            case .partialRangeResetUnsupported, .ambiguousResetOverlap:
                "This range cuts through combined listening history. Select whole UTC reporting days or reset the account. No additional history was deleted."
            case .stalePreparation:
                "Listening history changed during synchronization. Retry to prepare the current history."
            case .readFailed, .writeFailed:
                "Bleat could not read or save listening history on this device. Retry after storage is available."
            case .missingReceipt, .incompleteReplacement:
                "Bleat is waiting for verified replacement history. Existing records have been retained. Retry synchronization."
            case .unsupportedVersion:
                "This history was written by a newer Bleat version. Update Bleat before retrying. Existing records have been retained."
            default:
                "Listening history could not be reconciled safely. Existing records have been retained. The diagnostic records the processing stage and cause."
            }
        case .invalidArchive:
            "The archive has an unsupported version or invalid records. No history was imported."
        case .invalidAccountMapping:
            "Select the account and server from which this archive was exported. No history was imported."
        case .partialSessionResetRequiresFullSession:
            "Select the whole playback session or reset the account."
        }
    }

    var diagnosticFailureCode: DiagnosticFailureCode {
        switch self {
        case .invalidSample: .statisticsInvalidSample
        case .invalidSlice: .statisticsInvalidSlice
        case .invalidCompletion: .statisticsInvalidCompletion
        case .persistenceFailed: .statisticsPersistenceFailed
        case .segmentFailure: .statisticsSegmentFailure
        case .invalidArchive: .statisticsInvalidArchive
        case .invalidAccountMapping: .statisticsInvalidAccountMapping
        case .partialSessionResetRequiresFullSession:
            .statisticsResetSplitSession
        }
    }
}

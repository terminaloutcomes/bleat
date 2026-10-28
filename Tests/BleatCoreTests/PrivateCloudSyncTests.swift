import CloudKit
import Foundation
import SwiftData
import Testing

@testable import BleatCore

@Suite(.serialized)
final class PrivateCloudSyncTests {
    @Test
    func testAcceptedCloudAccountDoesNotPromptAgainOrBecomeAuthenticated()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let incoming = try makeAccount(
            server: "https://restore.example", localServer: nil)
        let record = try makeRecord(
            type: "ServerAccount", name: "account.\(incoming.id.rawValue)",
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: incoming),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)
        #expect(
            await fixture.store.pendingServerConfigurationChanges().count == 1)
        _ = try await fixture.store.acceptServerConfigurationChange(
            accountID: incoming.id, selected: incoming, zoneID: fixture.zoneID)
        for store in [
            fixture.store,
            PrivateCloudSyncStore(
                statistics: fixture.statistics, accounts: fixture.accounts,
                credentialStore: nil, configuration: fixture.configuration,
                defaults: PrivateCloudDefaultsReference(fixture.defaults)),
        ] {
            try await store.applyFetchedRecord(
                record, persistSystemFields: true)
            #expect(await store.pendingServerConfigurationChanges().isEmpty)
            #expect(
                try await fixture.accounts.account(id: incoming.id)?
                    .connectionState == .reauthenticationRequired)
            #expect(try await fixture.accounts.selection().activeAccount == nil)
        }
        // A later endpoint choice for this same pending account must actually
        // apply its URL without inheriting another device's authenticated state.
        let changed = try incoming.updatingLocalServer(
            NormalizedServerURL("https://local.example"), validated: true)
        let changedRecord = try makeRecord(
            type: "ServerAccount", name: record.recordID.recordName,
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: changed),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            changedRecord, persistSystemFields: true)
        _ = try await fixture.store.acceptServerConfigurationChange(
            accountID: incoming.id, selected: changed, zoneID: fixture.zoneID)
        let restored = try await fixture.accounts.account(id: incoming.id)
        #expect(restored?.localServer == changed.localServer)
        #expect(restored?.localServerValidated == false)
        #expect(restored?.connectionState == .reauthenticationRequired)
        #expect(try await fixture.accounts.selection().activeAccount == nil)
    }

    @Test
    func
        testCancelledCloudChoicesSurviveReopenedStoreAndChangedConfigurationPrompts()
        async throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("chooser.store")
        let suite = makeSuite()
        let cleanupDefaults = try #require(UserDefaults(suiteName: suite))
        defer { cleanupDefaults.removePersistentDomain(forName: suite) }
        let original = try makeAccount(
            server: "https://restore.example", localServer: nil)
        let record: CKRecord
        do {
            let fixture = try makeSyncStoreFixture(storeURL: url, suite: suite)
            try await fixture.accounts.save(original)
            let incoming = try original.updatingLocalServer(
                NormalizedServerURL("https://local.example"))
            record = try makeRecord(
                type: "ServerAccount", name: "account.\(incoming.id.rawValue)",
                value: CloudServerAccountRecordPayload(
                    supersededPayloadDigest: nil, account: incoming),
                zoneID: fixture.zoneID)
            try await fixture.store.applyFetchedRecord(
                record, persistSystemFields: true)
            let pending = await fixture.store
                .pendingServerConfigurationChanges()
            #expect(pending.count == 1)
            try await fixture.store.deferServerConfigurationChanges(pending)
            #expect(
                await fixture.store.pendingServerConfigurationChanges().isEmpty)
            try await fixture.store.applyFetchedRecord(
                record, persistSystemFields: true)
            #expect(
                await fixture.store.pendingServerConfigurationChanges().isEmpty)
            let prepared = try await fixture.store.prepareRecords(
                zoneID: fixture.zoneID)
            #expect(!prepared.contains { $0.recordType == "ServerAccount" })
            #expect(
                try await fixture.accounts.account(id: original.id) == original)
        }
        // All store/repository/container owners above have left scope; reopen
        // durable state with new owners as a cold-process restoration witness.
        let fixture = try makeSyncStoreFixture(storeURL: url, suite: suite)
        try await fixture.store.prepareStorage()
        #expect(await fixture.store.pendingServerConfigurationChanges().isEmpty)
        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)
        #expect(await fixture.store.pendingServerConfigurationChanges().isEmpty)
        let changed = try original.updatingLocalServer(
            NormalizedServerURL("https://changed.example"))
        let changedRecord = try makeRecord(
            type: "ServerAccount", name: record.recordID.recordName,
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: changed),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            changedRecord, persistSystemFields: true)
        #expect(
            await fixture.store.pendingServerConfigurationChanges() == [
                CloudServerConfigurationChange(
                    current: original, incoming: changed)
            ])
        _ = try await fixture.store.acceptServerConfigurationChange(
            accountID: changed.id, selected: changed, zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            changedRecord, persistSystemFields: true)
        #expect(await fixture.store.pendingServerConfigurationChanges().isEmpty)
        #expect(try await fixture.accounts.account(id: changed.id) == changed)
        let newerOriginal = try makeRecord(
            type: "ServerAccount", name: record.recordID.recordName,
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: original),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            newerOriginal, persistSystemFields: true)
        #expect(
            await fixture.store.pendingServerConfigurationChanges() == [
                CloudServerConfigurationChange(
                    current: changed, incoming: original)
            ])
    }

    @Test
    func testCloudConfigurationKeepsDeviceConnectionAndEndpointValidation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let remote = try makeAccount(
            server: "https://restore.example",
            localServer: "https://local.example")
        let local = try remote.updatingConnectionState(.offline)
            .updatingLocalServer(remote.localServer, validated: false)
        try await fixture.accounts.save(local)
        let record = try makeRecord(
            type: "ServerAccount", name: "account.\(remote.id.rawValue)",
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: remote),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)
        #expect(await fixture.store.pendingServerConfigurationChanges().isEmpty)
        #expect(try await fixture.accounts.account(id: local.id) == local)
        let metadataOnly = try ServerAccount(
            id: remote.id,
            server: NormalizedServerURL("https://restore.example/"),
            localServer: remote.localServer, localServerValidated: true,
            serverVersion: "2.37.0", authenticationMethods: [.openID, .local],
            user: remote.user)
        let metadataRecord = try makeRecord(
            type: "ServerAccount", name: record.recordID.recordName,
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: metadataOnly),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            metadataRecord, persistSystemFields: true)
        #expect(await fixture.store.pendingServerConfigurationChanges().isEmpty)
        #expect(try await fixture.accounts.account(id: local.id) == local)
    }

    @Test
    func testStaleExplicitCloudSelectionDoesNotAcceptAnotherCandidate()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let incoming = try makeAccount(
            server: "https://restore.example", localServer: nil)
        let record = try makeRecord(
            type: "ServerAccount", name: "account.\(incoming.id.rawValue)",
            value: CloudServerAccountRecordPayload(
                supersededPayloadDigest: nil, account: incoming),
            zoneID: fixture.zoneID)
        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)
        let stale = try incoming.updatingLocalServer(
            NormalizedServerURL("https://stale.example"))
        do {
            _ = try await fixture.store.acceptServerConfigurationChange(
                accountID: incoming.id, selected: stale, zoneID: fixture.zoneID)
            Issue.record(
                "A retired selection must not commit a different candidate")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .accountSelectionChanged)
            #expect(
                error.diagnosticFailureCode
                    == .privateCloudAccountSelectionChanged)
        }
        #expect(try await fixture.accounts.account(id: incoming.id) == nil)
        #expect(
            await fixture.store.pendingServerConfigurationChanges().count == 1)
    }

    @Test
    func testCurrentAndCloudChoicesRetireAllCompetingSnapshots() async throws {
        for useCloud in [false, true] {
            let fixture = try makeSyncStoreFixture()
            defer {
                fixture.defaults.removePersistentDomain(forName: fixture.suite)
            }
            let current = try makeAccount(
                server: "https://restore.example", localServer: nil)
            try await fixture.accounts.save(current)
            let alternatives = try [
                "https://one.example", "https://two.example",
            ].map {
                try current.updatingLocalServer(NormalizedServerURL($0))
            }
            let snapshots = try alternatives.map {
                try makeRecord(
                    type: "ServerAccount",
                    name: "account.\(current.id.rawValue)",
                    value: CloudServerAccountRecordPayload(
                        supersededPayloadDigest: nil, account: $0),
                    zoneID: fixture.zoneID)
            }
            let payloads = try snapshots.map {
                try #require($0[PrivateCloudSyncStore.payloadKey] as? Data)
            }
            for record in snapshots {
                try await fixture.store.applyFetchedRecord(
                    record, persistSystemFields: true)
            }
            #expect(
                await fixture.store.pendingServerConfigurationChanges().count
                    == 2)
            let chosen: ServerAccount
            if useCloud {
                chosen = alternatives[1]
                _ = try await fixture.store.acceptServerConfigurationChange(
                    accountID: current.id, selected: chosen,
                    zoneID: fixture.zoneID)
            } else {
                chosen = current
                _ = try await fixture.store.prepareAccountRecord(
                    current, zoneID: fixture.zoneID)
            }
            for payload in payloads {
                let record = CKRecord(
                    recordType: "ServerAccount", recordID: snapshots[0].recordID
                )
                record[PrivateCloudSyncStore.payloadKey] =
                    payload as CKRecordValue
                try await fixture.store.applyFetchedRecord(
                    record, persistSystemFields: true)
                #expect(
                    await fixture.store.pendingServerConfigurationChanges()
                        .isEmpty)
                #expect(
                    try await fixture.accounts.account(id: current.id) == chosen
                )
            }
            let relaunched = PrivateCloudSyncStore(
                statistics: fixture.statistics, accounts: fixture.accounts,
                credentialStore: nil,
                configuration: fixture.configuration,
                defaults: PrivateCloudDefaultsReference(fixture.defaults))
            for payload in payloads {
                let record = CKRecord(
                    recordType: "ServerAccount", recordID: snapshots[0].recordID
                )
                record[PrivateCloudSyncStore.payloadKey] =
                    payload as CKRecordValue
                try await relaunched.applyFetchedRecord(
                    record, persistSystemFields: true)
                #expect(
                    await relaunched.pendingServerConfigurationChanges().isEmpty
                )
            }
            let changed = try current.updatingLocalServer(
                NormalizedServerURL("https://new.example"))
            let newRecord = try makeRecord(
                type: "ServerAccount", name: "account.\(current.id.rawValue)",
                value: CloudServerAccountRecordPayload(
                    supersededPayloadDigest: nil, account: changed),
                zoneID: fixture.zoneID)
            try await relaunched.applyFetchedRecord(
                newRecord, persistSystemFields: true)
            #expect(
                await relaunched.pendingServerConfigurationChanges() == [
                    CloudServerConfigurationChange(
                        current: chosen, incoming: changed)
                ])
        }
    }

    @Test
    func testCloudChoiceRemovalPreservesOtherAccountDecisions() async throws {
        enum Boundary { case thisDevice, allDevices, fetched, zone }
        for boundary in [Boundary.thisDevice, .allDevices, .fetched, .zone] {
            let fixture = try makeSyncStoreFixture()
            defer {
                fixture.defaults.removePersistentDomain(forName: fixture.suite)
            }
            let accounts = try ["https://one.example", "https://two.example"]
                .map {
                    try makeAccount(server: $0, localServer: nil)
                }
            var records: [CKRecord] = []
            for account in accounts {
                let record = try makeRecord(
                    type: "ServerAccount",
                    name: "account.\(account.id.rawValue)",
                    value: CloudServerAccountRecordPayload(
                        supersededPayloadDigest: nil, account: account),
                    zoneID: fixture.zoneID)
                records.append(record)
                try await fixture.store.applyFetchedRecord(
                    record, persistSystemFields: true)
            }
            let choices = await fixture.store
                .pendingServerConfigurationChanges()
            #expect(choices.count == 2)
            try await fixture.store.deferServerConfigurationChanges(choices)
            switch boundary {
            case .thisDevice:
                try await fixture.store.ignoreAccountOnThisDevice(
                    accounts[0].id, includeStatistics: false)
            case .allDevices:
                try await fixture.store.clearAccountConfigurationChoices(
                    for: accounts[0].id)
            case .fetched:
                try await fixture.store.applyDeletion(
                    recordID: records[0].recordID, recordType: "ServerAccount")
            case .zone:
                try await fixture.store.removeAllRecords()
            }
            let expected = boundary == .zone ? [] : [accounts[1]]
            let storage = PrivateCloudPersistence(container: fixture.container)
            let retained = try #require(
                try storage.data(
                    forKey: "bleat.cloudKit.deferredAccountConfigurations.v1"))
            #expect(
                try JSONDecoder().decode([ServerAccount].self, from: retained)
                    == expected)
            let pending = try #require(
                try storage.data(
                    forKey: "bleat.cloudKit.pendingAccountChanges.v1"))
            #expect(
                try JSONDecoder().decode(
                    [CloudServerConfigurationChange].self, from: pending
                ).map(\.id) == expected.map(\.id))
            try storage.set("preserved", forKey: "unrelated-reset-state")
            let context = ModelContext(fixture.container)
            try PrivateCloudStateRecord.removeAccountConfigurationChoices(
                in: context)
            try context.save()
            #expect(
                try storage.value(forKey: "unrelated-reset-state") as? String
                    == "preserved")
            #expect(try storage.migrationComplete())
            try await fixture.store.clearAccountConfigurationChoices()
            let relaunched = PrivateCloudSyncStore(
                statistics: fixture.statistics, accounts: fixture.accounts,
                credentialStore: nil, configuration: fixture.configuration,
                defaults: PrivateCloudDefaultsReference(fixture.defaults))
            try await relaunched.prepareStorage()
            #expect(
                await relaunched.pendingServerConfigurationChanges().isEmpty)
            try await relaunched.applyFetchedRecord(
                records[1], persistSystemFields: true)
            #expect(
                await relaunched.pendingServerConfigurationChanges().map(\.id)
                    == [
                        accounts[1].id
                    ])
        }
    }

    @Test
    func testCallbackCancellationEscapesDelegateTaskLocalsAndRunsOnce()
        async throws
    {
        let run = PrivateCloudSyncRun()
        let probe = CloudKitCancellationProbe()
        await CloudKitDelegateTestContext.$isInsideDelegate.withValue(true) {
            await run.requestCancellation { await probe.cancel() }
            await run.requestCancellation { await probe.cancel() }
        }
        let returned = BoundedTestCounter()
        let caller = Task {
            await run.waitForCancellation()
            await returned.increment()
        }
        try await withTestCleanup {
            caller.cancel()
            await probe.release()
            let cleanup = await returned.wait(untilAtLeast: 1)
            #expect(
                cleanup.reached,
                "cancellation caller cleanup returning: elapsed \(cleanup.elapsed), limit \(cleanup.timeout)"
            )
            if cleanup.reached { await caller.value }
        } operation: {
            let completion = await returned.wait(untilAtLeast: 1)
            #expect(
                completion.reached,
                "coalesced cancellation caller returning: elapsed \(completion.elapsed), limit \(completion.timeout)"
            )
            guard completion.reached else { return }
            await caller.value
            let calls = await probe.calls
            let inheritedDelegateContext = await probe.inheritedDelegateContext
            #expect(calls == 1)
            #expect(!inheritedDelegateContext)
        }
    }

    @Test
    func testCallbackCancellationCompletesBeforeLifecycleAllowsRetry()
        async throws
    {
        let lifecycle = PrivateCloudSyncLifecycle()
        let run = try await lifecycle.begin()
        let probe = CloudKitCancellationProbe(holdCompletion: true)
        await run.requestCancellation { await probe.cancel() }
        let returned = BoundedTestCounter()
        let caller = Task {
            await run.waitForCancellation()
            await lifecycle.finish(run)
            await run.complete(.success(()))
            await returned.increment()
        }
        try await withTestCleanup {
            caller.cancel()
            await probe.release()
            let cleanup = await returned.wait(untilAtLeast: 1)
            #expect(
                cleanup.reached,
                "cancellation caller cleanup returning: elapsed \(cleanup.elapsed), limit \(cleanup.timeout)"
            )
            if cleanup.reached { await caller.value }
        } operation: {
            let entryWait = await probe.waitForEntry()
            #expect(
                entryWait.reached,
                "CloudKit cancellation did not enter its probe within \(entryWait.timeout); elapsed \(entryWait.elapsed)"
            )
            guard entryWait.reached else { return }
            do {
                _ = try await lifecycle.begin()
                Issue.record("Cancellation must drain before a new run begins")
            } catch let error as PrivateCloudSyncError {
                #expect(error == .stopping)
            }
            await probe.release()
            let completion = await returned.wait(untilAtLeast: 1)
            #expect(
                completion.reached,
                "cancellation lifecycle caller returning after release: elapsed \(completion.elapsed), limit \(completion.timeout)"
            )
            guard completion.reached else { return }
            await caller.value
            _ = try await lifecycle.begin()
        }
    }

    @Test
    func testCallbackWatchdogCancellationEscapesDelegateTaskLocals()
        async throws
    {
        let run = PrivateCloudSyncRun(deadline: .zero)
        let probe = CloudKitCancellationProbe()
        let callbackID = await CloudKitDelegateTestContext.$isInsideDelegate
            .withValue(true) {
                await run.beginCallback { await probe.cancel() }
            }
        try await withTestCleanup {
            await probe.release()
            await run.endCallback(callbackID)
        } operation: {
            let entryWait = await probe.waitForEntry()
            #expect(
                entryWait.reached,
                "watchdog cancellation did not enter its probe within \(entryWait.timeout); elapsed \(entryWait.elapsed)"
            )
            guard entryWait.reached else { return }
            await run.endCallback(callbackID)
            let returned = BoundedTestCounter()
            let caller = Task {
                await run.waitForCancellation()
                await returned.increment()
            }
            try await withTestCleanup {
                caller.cancel()
                await probe.release()
                let cleanup = await returned.wait(untilAtLeast: 1)
                #expect(
                    cleanup.reached,
                    "watchdog caller cleanup returning: elapsed \(cleanup.elapsed), limit \(cleanup.timeout)"
                )
                if cleanup.reached { await caller.value }
            } operation: {
                let completion = await returned.wait(untilAtLeast: 1)
                #expect(
                    completion.reached,
                    "watchdog cancellation caller returning: elapsed \(completion.elapsed), limit \(completion.timeout)"
                )
                guard completion.reached else { return }
                await caller.value
                let inheritedDelegateContext =
                    await probe.inheritedDelegateContext
                #expect(!inheritedDelegateContext)
                let failure = await run.failure()
                #expect(failure?.cause == .callbackTimedOut)
            }
        }
    }

    @Test
    func testRunlessCallbackCancellationIsOwnedUntilReplacementCanProceed()
        async throws
    {
        let owner = PrivateCloudEngineCancellations()
        let probe = CloudKitCancellationProbe(holdCompletion: true)
        let identity = ObjectIdentifier(probe)
        await CloudKitDelegateTestContext.$isInsideDelegate.withValue(true) {
            await owner.request(for: identity) { await probe.cancel() }
            await owner.request(for: identity) { await probe.cancel() }
        }
        let returned = BoundedTestCounter()
        let replacement = Task {
            await owner.drain()
            await returned.increment()
        }
        try await withTestCleanup {
            await probe.release()
            let cleanup = await returned.wait(untilAtLeast: 1)
            #expect(cleanup.reached)
            if cleanup.reached { await replacement.value }
        } operation: {
            let entered = await probe.waitForEntry()
            #expect(entered.reached)
            guard entered.reached else { return }
            let premature = await returned.wait(
                untilAtLeast: 1, timeout: .milliseconds(100))
            #expect(!premature.reached)
            #expect(await probe.calls == 1)
            #expect(await !probe.inheritedDelegateContext)
            await probe.release()
            let completed = await returned.wait(untilAtLeast: 1)
            #expect(completed.reached)
            if completed.reached { await replacement.value }
        }
    }

    @Test
    func testEveryPrivateCloudErrorPreservesDiagnosticFailureCode() {
        let cases: [(PrivateCloudSyncError, DiagnosticFailureCode)] = [
            (.accountSelectionChanged, .privateCloudAccountSelectionChanged),
            (
                .accountSelectionInProgress,
                .privateCloudAccountSelectionInProgress
            ),
            (
                .configurationSelectionChanged,
                .privateCloudConfigurationSelectionChanged
            ),
            (.disabled, .privateCloudDisabled),
            (.cancelled, .privateCloudCancelled),
            (.callbackTimedOut, .privateCloudCallbackTimedOut),
            (.stopping, .privateCloudStopping),
            (.invalidRecord, .privateCloudInvalidRecord),
            (.persistenceFailed, .privateCloudPersistenceFailed),
            (.nonPrivateDatabase, .privateCloudNonPrivateDatabase),
            (.engineUnavailable, .privateCloudEngineUnavailable),
            (
                .cloudKit(CloudKitFailure(CKError(.networkFailure))),
                .privateCloudKitFailed
            ),
            (
                .unexpected(
                    PrivateCloudSystemError(NSError(domain: "test", code: 1))),
                .privateCloudUnexpected
            ),
        ]
        for (error, expected) in cases {
            #expect(error.diagnosticFailureCode == expected)
            let event = DiagnosticEvent.privateCloudFailed(
                failure: PrivateCloudSyncFailure(
                    operation: .synchronize, cause: error),
                correlationID: UUID(),
                durationMilliseconds: 0
            )
            #expect(event.failureCode == expected)
        }
    }

    @Test
    func testCoordinatorAcceptsOnlyPrivateCloudKitDatabaseScope() {
        #expect(
            PrivateCloudSyncCoordinator.configurationFailure(for: .private)
                == nil)
        #expect(
            PrivateCloudSyncCoordinator.configurationFailure(for: .public)
                == .nonPrivateDatabase)
        #expect(
            PrivateCloudSyncCoordinator.configurationFailure(for: .shared)
                == .nonPrivateDatabase)
    }

    @Test
    func testFetchedCallbackDeadlinePausesInBackgroundAndBlocksRetryUntilDrain()
        async throws
    {
        let clock = ControlledDeadlineClock()
        let lifecycle = PrivateCloudSyncLifecycle()
        await lifecycle.setForeground(false)
        let run = try await lifecycle.begin(
            deadline: .milliseconds(30),
            currentInstant: { clock.now() },
            sleep: { try await clock.sleep(for: $0) }
        )
        let callback = await run.beginCallback {}
        let firstWatchdogWait = await clock.waitForSleepCount(1)
        #expect(
            firstWatchdogWait.reached,
            "background watchdog did not register within \(firstWatchdogWait.timeout); elapsed \(firstWatchdogWait.elapsed)"
        )
        guard firstWatchdogWait.reached else {
            await run.endCallback(callback)
            await lifecycle.finish(run)
            return
        }
        clock.advance(by: .seconds(5))
        let resumedWatchdogWait = await clock.waitForSleepCount(2)
        #expect(
            resumedWatchdogWait.reached,
            "background watchdog did not resume after clock advance within \(resumedWatchdogWait.timeout); elapsed \(resumedWatchdogWait.elapsed)"
        )
        guard resumedWatchdogWait.reached else {
            await run.endCallback(callback)
            await lifecycle.finish(run)
            return
        }
        let expiredInBackground = await run.checkDeadline(for: callback)
        #expect(!(expiredInBackground))
        #expect(await run.failure() == nil)

        await lifecycle.setForeground(true)
        clock.advance(by: .milliseconds(30))
        let expiredInForeground = await run.checkDeadline(for: callback)
        #expect(expiredInForeground)
        let result = await run.waitForResult()
        guard case .failure(let failure) = result else {
            Issue.record("Expected a typed callback timeout")
            return
        }
        #expect(failure.operation == .applyFetchedChanges)
        #expect(failure.cause == .callbackTimedOut)
        do {
            _ = try await lifecycle.begin()
            Issue.record("Retry must wait for the old callback")
        } catch {
            #expect(error == .stopping)
        }

        await run.endCallback(callback)
        await lifecycle.finish(run)
        await run.complete(.failure(failure))
        await run.waitForDrain()
        _ = try await lifecycle.begin()
    }

    @Test
    func testFetchedCallbackProgressResetsNoProgressDeadline() async throws {
        let clock = ControlledDeadlineClock()
        let run = PrivateCloudSyncRun(
            deadline: .seconds(1),
            currentInstant: { clock.now() },
            sleep: { try await clock.sleep(for: $0) }
        )
        let callback = await run.beginCallback {}
        let firstWatchdogWait = await clock.waitForSleepCount(1)
        #expect(
            firstWatchdogWait.reached,
            "initial watchdog did not register within \(firstWatchdogWait.timeout); elapsed \(firstWatchdogWait.elapsed)"
        )
        guard firstWatchdogWait.reached else {
            await run.endCallback(callback)
            return
        }
        clock.advance(by: .milliseconds(600))
        try await run.checkCallback(callback)
        clock.advance(by: .milliseconds(600))
        let resetWatchdogWait = await clock.waitForSleepCount(2)
        #expect(
            resetWatchdogWait.reached,
            "watchdog did not observe the reset deadline within \(resetWatchdogWait.timeout); elapsed \(resetWatchdogWait.elapsed)"
        )
        guard resetWatchdogWait.reached else {
            await run.endCallback(callback)
            return
        }
        let expiredAfterProgress = await run.checkDeadline(for: callback)
        #expect(!(expiredAfterProgress))
        let failureAfterProgress = await run.failure()
        #expect(failureAfterProgress == nil)
        clock.advance(by: .milliseconds(400))
        _ = await run.checkDeadline(for: callback)
        let failure = await run.failure()
        #expect(
            failure
                == PrivateCloudSyncFailure(
                    operation: .applyFetchedChanges,
                    cause: .callbackTimedOut
                ))
        await run.endCallback(callback)
    }

    @Test
    func testFetchedCallbackFailureOverridesSuccessfulEngineCompletion()
        async throws
    {
        let run = PrivateCloudSyncRun()
        let failure = PrivateCloudSyncFailure(
            operation: .applyFetchedChanges,
            cause: .invalidRecord
        )
        await run.failCallback(failure)
        await run.complete(.success(()))
        let result = await run.waitForResult()
        guard case .failure(let reported) = result else {
            Issue.record("A failed callback must fail the overall sync")
            return
        }
        #expect(reported == failure)
    }

    @Test
    func testInterruptedFetchedBatchCanReconcileOnRetry() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try (0..<3).map { index in
            let slice = makeSlice(index: index)
            return try makeRecord(
                type: "ListeningSlice",
                name: "slice.\(slice.id.uuidString.lowercased())",
                value: slice,
                zoneID: fixture.zoneID
            )
        }
        let checkpoint = FetchedBatchCheckpoint(failAt: 3)
        do {
            _ = try await fixture.store.applyFetchedRecords(
                records,
                checkActive: { try await checkpoint.check() }
            )
            Issue.record("Expected the interrupted batch to stop")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .callbackTimedOut)
        }
        let beforeRetry = try await fixture.statistics.archive()
        #expect(beforeRetry.slices.isEmpty)

        _ = try await fixture.store.applyFetchedRecords(records)
        let afterRetry = try await fixture.statistics.archive()
        #expect(afterRetry.slices.count == 3)
    }

    @Test
    func testNonPrivateDatabaseHasSpecificDiagnosticCode() {
        let event = DiagnosticEvent.privateCloudFailed(
            failure: PrivateCloudSyncFailure(
                operation: .synchronize,
                cause: .nonPrivateDatabase
            ),
            correlationID: UUID(),
            durationMilliseconds: 0
        )

        #expect(event.failureCode == .privateCloudNonPrivateDatabase)
        #expect(
            PrivateCloudSyncError.nonPrivateDatabase
                .remoteTelemetryFailureCategory == .sourceBug)
    }

    @Test
    func testCloudKitFailurePreservesExactCodeRetryAndPartialCodes() {
        let error = CKError(
            .partialFailure,
            userInfo: [
                CKErrorRetryAfterKey: 2.5,
                CKPartialErrorsByItemIDKey: [
                    "first": CKError(.networkFailure),
                    "second": CKError(.permissionFailure),
                    "duplicate": CKError(.networkFailure),
                ],
            ]
        )

        let failure = CloudKitFailure(error)

        #expect(failure.code == .partialFailure)
        #expect(
            failure.partialFailureCodes == [
                .networkFailure, .permissionFailure,
            ])
        #expect(failure.retryAfterSeconds == 2.5)
        #expect(failure.isRetryable)
    }

    @Test
    func testOnlyConflictPartialFailureAllowsOneReconciliationRetry() {
        let conflict = CloudKitFailure(
            CKError(
                .partialFailure,
                userInfo: [
                    CKPartialErrorsByItemIDKey: [
                        "record": CKError(.serverRecordChanged),
                        "batch": CKError(.batchRequestFailed),
                    ]
                ]
            )
        )
        let mixed = CloudKitFailure(
            CKError(
                .partialFailure,
                userInfo: [
                    CKPartialErrorsByItemIDKey: [
                        "record": CKError(.serverRecordChanged),
                        "permission": CKError(.permissionFailure),
                    ]
                ]
            )
        )

        #expect(conflict.canRetryAfterConflictReconciliation)
        #expect(!(mixed.canRetryAfterConflictReconciliation))
        #expect(
            conflict.sendRecovery(
                hasPendingConfigurationConflict: true,
                attempt: 0
            ) == .awaitUserResolution)
        #expect(
            conflict.sendRecovery(
                hasPendingConfigurationConflict: false,
                attempt: 0
            ) == .retry)
        #expect(
            conflict.sendRecovery(
                hasPendingConfigurationConflict: false,
                attempt: 1
            ) == .fail)
        #expect(
            mixed.sendRecovery(
                hasPendingConfigurationConflict: true,
                attempt: 0
            ) == .fail)
    }

    @Test
    func testCloudKitDiagnosticIncludesOperationAndTypedFailureDetails() {
        let correlationID = UUID()
        let failure = PrivateCloudSyncFailure(
            operation: .applyFetchedChanges,
            cause: .cloudKit(
                CloudKitFailure(
                    CKError(
                        .requestRateLimited,
                        userInfo: [CKErrorRetryAfterKey: 1.25]
                    )
                )
            )
        )

        let event = DiagnosticEvent.privateCloudFailed(
            failure: failure,
            correlationID: correlationID,
            durationMilliseconds: 17,
            recordCount: 23
        )

        #expect(event.operation == .privateCloudSync)
        #expect(event.failureCode == .privateCloudKitFailed)
        #expect(event.privateCloud?.operation == .applyFetchedChanges)
        #expect(event.privateCloud?.cloudKitCode == "request_rate_limited")
        #expect(event.privateCloud?.retryAfterMilliseconds == 1_250)
        #expect(event.count == 23)
        #expect(event.text.contains("cloud_operation=apply_fetched_changes"))
        #expect(event.text.contains("cloudkit_code=request_rate_limited"))
        #expect(!(event.text.contains("localizedDescription")))
    }

    @Test
    func testFailedCloudKitEventRecorderPreservesRecordCount() async throws {
        let diagnostics = PrivateCloudDiagnosticRecorderSpy()
        let recorder = DiagnosticPrivateCloudSyncEventRecorder(
            diagnostics: diagnostics
        )
        let failure = PrivateCloudSyncFailure(
            operation: .uploadChanges,
            cause: .cloudKit(CloudKitFailure(CKError(.networkFailure)))
        )

        await recorder.record(
            PrivateCloudSyncEvent(
                correlationID: UUID(),
                operation: .uploadChanges,
                phase: .failed(failure),
                durationMilliseconds: 42,
                recordCount: 17
            )
        )

        let events = await diagnostics.events()
        let event = try #require(events.first)
        #expect(event.privateCloud?.operation == .uploadChanges)
        #expect(event.count == 17)
        #expect(event.text.contains("count=17"))
    }

    @Test
    func testCloudKitStageDiagnosticIncludesPrivacySafeRecordCount() {
        let event = DiagnosticEvent.privateCloudCompleted(
            operation: .prepareLocalChanges,
            correlationID: UUID(),
            durationMilliseconds: 23,
            recordCount: 17
        )

        #expect(event.text.contains("cloud_operation=prepare_local_changes"))
        #expect(event.text.contains("duration_ms=23"))
        #expect(event.text.contains("count=17"))
    }

    @Test
    func testConfigurationSnapshotDefaultsHeadphoneCommands() async throws {
        let suite = makeSuite()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let store = try makeStore(suite: suite)

        let snapshot = await store.snapshot()

        #expect(snapshot.previousCommandAction == .skipBackward)
        #expect(snapshot.nextCommandAction == .skipForward)
    }

    @Test
    func testConfigurationSnapshotRoundTripsHeadphoneCommands() async throws {
        let sourceSuite = makeSuite()
        let targetSuite = makeSuite()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: sourceSuite)
            UserDefaults.standard.removePersistentDomain(forName: targetSuite)
        }
        let source = try makeStore(suite: sourceSuite)
        let target = try makeStore(suite: targetSuite)
        try await source.apply(
            makeSnapshot(
                previousCommandAction: .previousChapter,
                nextCommandAction: .nextChapter,
                maximumConcurrentDownloads: 15,
                automaticDownloadLookahead:
                    AutomaticDownloadLookaheadPreference.all.rawValue
            )
        )

        let snapshot = await source.snapshot()
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(
            CloudConfigurationSnapshot.self,
            from: encoded
        )
        try await target.apply(decoded)
        let restored = await target.snapshot()

        #expect(restored.previousCommandAction == .previousChapter)
        #expect(restored.nextCommandAction == .nextChapter)
        #expect(restored.maximumConcurrentDownloads == 15)
        #expect(
            restored.automaticDownloadLookahead
                == AutomaticDownloadLookaheadPreference.all.rawValue)
    }

    @Test
    func testConfigurationNormalizesLookaheadBeforeApplying() async throws {
        let suite = makeSuite()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = try makeStore(suite: suite)
        let cases: [(Int, AutomaticDownloadLookaheadPreference)] = [
            (Int.min, .one), (-1, .one), (0, .one), (2, .one),
            (4, .three), (8, .five), (10, .ten), (11, .all), (Int.max, .all),
        ]
        for (input, expected) in cases {
            let payload = LegacyCloudConfigurationSnapshot(
                defaultPlaybackRate: 1,
                resumeRewindSeconds: 10,
                skipBackwardSeconds: 15,
                skipForwardSeconds: 30,
                downloadNetworkPolicy: "wifiOnly",
                automaticDownloadLookahead: input,
                automaticDownloadCleanupPolicy: "afterTwentyFourHours"
            )
            let decoded = try JSONDecoder().decode(
                CloudConfigurationSnapshot.self,
                from: JSONEncoder().encode(payload)
            )
            #expect(decoded.automaticDownloadLookahead == expected.rawValue)
            try await store.apply(decoded)
            let restored = await store.snapshot()
            #expect(restored.automaticDownloadLookahead == expected.rawValue)
        }
    }

    @Test
    func testLegacyConfigurationDefaultsMissingHeadphoneCommands() throws {
        let legacy = LegacyCloudConfigurationSnapshot(
            defaultPlaybackRate: 1.25,
            resumeRewindSeconds: 10,
            skipBackwardSeconds: 15,
            skipForwardSeconds: 30,
            downloadNetworkPolicy: "wifiOnly",
            automaticDownloadLookahead: 5,
            automaticDownloadCleanupPolicy: "afterTwentyFourHours"
        )

        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(
            CloudConfigurationSnapshot.self,
            from: data
        )

        #expect(decoded.previousCommandAction == .skipBackward)
        #expect(decoded.nextCommandAction == .skipForward)
        #expect(decoded.maximumConcurrentDownloads == 5)
    }

    @Test
    func testConfigurationRejectsInvalidHeadphoneCommand() throws {
        let invalid = InvalidCloudConfigurationSnapshot(
            defaultPlaybackRate: 1,
            resumeRewindSeconds: 10,
            skipBackwardSeconds: 15,
            skipForwardSeconds: 30,
            previousCommandAction: "invalid",
            nextCommandAction: "skipForward",
            downloadNetworkPolicy: "wifiOnly",
            automaticDownloadLookahead: 5,
            automaticDownloadCleanupPolicy: "afterTwentyFourHours"
        )
        let data = try JSONEncoder().encode(invalid)

        #expect(
            throws: (any Error).self,
            performing: {
                try JSONDecoder().decode(
                    CloudConfigurationSnapshot.self,
                    from: data
                )
            })
    }

    @Test
    func testRejectingFetchedAccountChangePreservesAndReturnsLocalEdit()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let original = try makeAccount(
            server: "https://remote.example",
            localServer: nil
        )
        try await fixture.accounts.save(original)
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let cloudAccountRecord = try #require(
            records.first { $0.recordType == "ServerAccount" })

        let edited = try makeAccount(
            server: "https://remote.example",
            localServer: "https://local.example"
        )
        try await fixture.accounts.save(edited)
        try await fixture.store.applyFetchedRecord(
            cloudAccountRecord, persistSystemFields: true)

        let preserved = try await fixture.accounts.account(id: edited.id)
        let pending = await fixture.store
            .pendingServerConfigurationChanges()
        #expect(preserved == edited)
        #expect(
            pending == [
                CloudServerConfigurationChange(
                    current: edited,
                    incoming: original
                )
            ])
        let rejected = try await fixture.store
            .rejectServerConfigurationChange(
                accountID: edited.id,
                zoneID: fixture.zoneID
            )
        let preparedAccountRecord = try #require(rejected)
        let data = try #require(
            preparedAccountRecord[PrivateCloudSyncStore.payloadKey] as? Data)
        #expect(
            try JSONDecoder().decode(
                CloudServerAccountRecordPayload.self,
                from: data
            ).account == edited)
    }

    @Test
    func testDelayedSupersededAccountGenerationDoesNotPromptOrRevert()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let original = try makeAccount(
            server: "https://remote.example",
            localServer: nil
        )
        try await fixture.accounts.save(original)
        let initialRecords = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let initialRecord = try #require(
            initialRecords.first { $0.recordType == "ServerAccount" })
        let initialData = try #require(
            initialRecord[PrivateCloudSyncStore.payloadKey] as? Data)
        let initialPayload = try JSONDecoder().decode(
            CloudServerAccountRecordPayload.self,
            from: initialData
        )
        let delayedRecord = CKRecord(
            recordType: initialRecord.recordType,
            recordID: initialRecord.recordID
        )
        delayedRecord[PrivateCloudSyncStore.payloadKey] =
            initialData as CKRecordValue

        let edited = try makeAccount(
            server: "https://remote.example",
            localServer: "https://local.example"
        )
        try await fixture.accounts.save(edited)
        let pushedRecord = try await fixture.store.prepareAccountRecord(
            edited,
            zoneID: fixture.zoneID
        )
        let pushedData = try #require(
            pushedRecord[PrivateCloudSyncStore.payloadKey] as? Data)
        let pushedPayload = try JSONDecoder().decode(
            CloudServerAccountRecordPayload.self,
            from: pushedData
        )

        try await fixture.store.applyFetchedRecord(
            delayedRecord, persistSystemFields: true)

        let stored = try await fixture.accounts.account(id: edited.id)
        let pending = await fixture.store
            .pendingServerConfigurationChanges()
        let retainedRecordValue = try await fixture.store.record(
            for: pushedRecord.recordID
        )
        let retainedRecord = try #require(retainedRecordValue)
        let retainedData = try #require(
            retainedRecord[PrivateCloudSyncStore.payloadKey] as? Data)
        #expect(stored == edited)
        #expect(pending.isEmpty)
        #expect(retainedData == pushedData)
        #expect(pushedPayload.account == edited)
        #expect(
            pushedPayload.supersededGenerationID == initialPayload.generationID)
        #expect(pushedPayload.supersededPayloadDigest != nil)
    }

    @Test
    func testFetchedAccountUpdateRequiresConfirmationBeforeApplying()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let original = try makeAccount(
            server: "https://remote.example",
            localServer: nil
        )
        try await fixture.accounts.save(original)
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let baseline = try #require(
            records.first { $0.recordType == "ServerAccount" })
        let incoming = CKRecord(
            recordType: baseline.recordType,
            recordID: baseline.recordID
        )
        let remoteUpdate = try makeAccount(
            server: "https://remote.example",
            localServer: "https://local.example"
        )
        incoming[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(remoteUpdate) as CKRecordValue

        try await fixture.store.applyFetchedRecord(
            incoming, persistSystemFields: true)
        let stored = try await fixture.accounts.account(id: remoteUpdate.id)
        let pending = await fixture.store
            .pendingServerConfigurationChanges()

        #expect(stored == original)
        #expect(
            pending == [
                CloudServerConfigurationChange(
                    current: original,
                    incoming: remoteUpdate
                )
            ])

        _ = try await fixture.store.acceptServerConfigurationChange(
            accountID: remoteUpdate.id,
            zoneID: fixture.zoneID
        )
        let accepted = try await fixture.accounts.account(
            id: remoteUpdate.id
        )

        #expect(
            accepted
                == (try remoteUpdate.updatingLocalServer(
                    remoteUpdate.localServer, validated: false)))
    }

    @Test
    func testFetchedCloudOnlyAccountRequiresConfirmationBeforeAdding()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let incoming = try makeAccount(
            server: "https://primary.example",
            localServer: "https://local.example"
        )
        let record = CKRecord(
            recordType: "ServerAccount",
            recordID: CKRecord.ID(
                recordName: "account.\(incoming.id.rawValue)",
                zoneID: fixture.zoneID
            )
        )
        record[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(incoming) as CKRecordValue

        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)

        let stored = try await fixture.accounts.account(id: incoming.id)
        let pending = await fixture.store
            .pendingServerConfigurationChanges()
        #expect(stored == nil)
        #expect(
            pending == [
                CloudServerConfigurationChange(
                    current: nil,
                    incoming: incoming
                )
            ])
    }

    @Test
    func testTwoLegacyDeviceAccountsConvergeWithoutDuplicatePrompts()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let canonical = try makeAccount(
            server: "https://remote.example",
            localServer: "https://local.example"
        )
        try await fixture.accounts.save(canonical)
        let firstLegacy =
            try canonical
            .updatingLocalServer(nil)
            .reidentified(as: AccountID(rawValue: "device-one"))
        let secondLegacy = try canonical.reidentified(
            as: AccountID(rawValue: "device-two")
        )
        let firstRecord = try makeRecord(
            type: "ServerAccount",
            name: "account.device-one",
            value: firstLegacy,
            zoneID: fixture.zoneID
        )
        let secondRecord = try makeRecord(
            type: "ServerAccount",
            name: "account.device-two",
            value: secondLegacy,
            zoneID: fixture.zoneID
        )

        let pending = try await fixture.store.applyFetchedRecords([
            firstRecord,
            secondRecord,
        ])
        let changes = await fixture.store.pendingServerConfigurationChanges()
        let canonicalRecordID = CKRecord.ID(
            recordName: "account.\(canonical.id.rawValue)",
            zoneID: fixture.zoneID
        )
        let savedValue = try await fixture.store.record(for: canonicalRecordID)
        let saved = try #require(savedValue)

        #expect(changes.isEmpty)
        #expect(
            Set(
                pending.compactMap {
                    if case .saveRecord(let recordID) = $0 { return recordID }
                    return nil
                }) == [canonicalRecordID])

        let followUp = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [saved],
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        #expect(
            Set(
                followUp.compactMap {
                    if case .deleteRecord(let recordID) = $0 { return recordID }
                    return nil
                }) == [firstRecord.recordID, secondRecord.recordID])
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )
        let restoredDeletions =
            try await restoredStore
            .prepareDeletionChanges(zoneID: fixture.zoneID)
        #expect(
            Set(
                restoredDeletions.compactMap {
                    if case .deleteRecord(let recordID) = $0 { return recordID }
                    return nil
                }) == [firstRecord.recordID, secondRecord.recordID])
        _ = try await restoredStore.reconcileSentRecordZoneChanges(
            savedRecords: [],
            deletedRecordIDs: [firstRecord.recordID, secondRecord.recordID],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        let confirmedDeletions =
            try await restoredStore
            .prepareDeletionChanges(zoneID: fixture.zoneID)
        #expect(confirmedDeletions.isEmpty)
        let data = try #require(
            saved[PrivateCloudSyncStore.payloadKey] as? Data)
        let payload = try JSONDecoder().decode(
            CloudServerAccountRecordPayload.self,
            from: data
        )
        #expect(payload.account == canonical)
        #expect(payload.legacyAccountIDs == [firstLegacy.id, secondLegacy.id])
    }

    @Test(arguments: [false, true])
    func testUnchangedCloudSettingsPreserveRecentLocalEditAfterRelaunch(
        prepareBeforeFetch: Bool
    ) async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let baseline = try #require(
            records.first { $0.recordType == "Configuration" })
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let local = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.25)
        try await fixture.configuration.apply(local)
        if prepareBeforeFetch {
            _ = try await fixture.store.prepareRecords(zoneID: fixture.zoneID)
        }
        let relaunched = PrivateCloudSyncStore(
            statistics: fixture.statistics, accounts: fixture.accounts,
            credentialStore: nil, configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        let incoming = CKRecord(
            recordType: "Configuration", recordID: baseline.recordID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        incoming[PrivateCloudSyncStore.payloadKey] =
            try encoder.encode(
                makeSnapshot(
                    previousCommandAction: .skipBackward,
                    nextCommandAction: .skipForward)) as CKRecordValue
        #expect(
            try await relaunched.applyFetchedRecord(
                incoming, persistSystemFields: true))
        #expect(await fixture.configuration.snapshot() == local)
        #expect(await relaunched.configurationConflict() == nil)
        let pending = try await relaunched.prepareRecords(
            zoneID: fixture.zoneID)
        let outgoing = try #require(
            pending.first { $0.recordType == "Configuration" })
        let data = try #require(
            outgoing[PrivateCloudSyncStore.payloadKey] as? Data)
        #expect(
            try JSONDecoder().decode(
                CloudConfigurationSnapshot.self, from: data) == local)
    }

    @Test(arguments: [1.0, 1.75], [false, true])
    func testServerSettingsConflictDistinguishesEchoAndConcurrentEdit(
        serverRate: Double, fetchBeforeFailure: Bool
    )
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let baseline = try #require(
            initial.first { $0.recordType == "Configuration" })
        let server = CKRecord(
            recordType: baseline.recordType, recordID: baseline.recordID)
        server[PrivateCloudSyncStore.payloadKey] =
            baseline[PrivateCloudSyncStore.payloadKey]
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let local = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.25)
        try await fixture.configuration.apply(local)
        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let client = try #require(
            prepared.first { $0.recordType == "Configuration" })
        let newerLocal = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward, defaultPlaybackRate: 1.5)
        try await fixture.configuration.apply(newerLocal)
        let cloud = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward, defaultPlaybackRate: serverRate)
        server[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(cloud) as CKRecordValue
        if fetchBeforeFailure {
            let fetched = CKRecord(
                recordType: server.recordType, recordID: server.recordID)
            fetched[PrivateCloudSyncStore.payloadKey] =
                server[PrivateCloudSyncStore.payloadKey]
            try await fixture.store.applyFetchedRecord(
                fetched, persistSystemFields: true)
        }
        let retry = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [], deletedRecordIDs: [],
            failedRecordSaves: [
                (
                    record: client,
                    error: serverConflictError(
                        clientRecord: client, serverRecord: server)
                )
            ], failedRecordDeletes: [:])
        if serverRate == 1 {
            #expect(retry == [.saveRecord(client.recordID)])
            #expect(await fixture.store.configurationConflict() == nil)
            let cached = try #require(
                try await fixture.store.record(for: client.recordID))
            let data = try #require(
                cached[PrivateCloudSyncStore.payloadKey] as? Data)
            #expect(
                try JSONDecoder().decode(
                    CloudConfigurationSnapshot.self, from: data) == newerLocal)
        } else {
            #expect(retry.isEmpty)
            #expect(
                await fixture.store.configurationConflict()
                    == CloudConfigurationConflict(
                        local: newerLocal, iCloud: cloud))
        }
        #expect(await fixture.configuration.snapshot() == newerLocal)
    }

    @Test
    func testDurableSettingsBaselineSurvivesMissingTransportMetadata()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let baseline = await fixture.configuration.snapshot()
        try PrivateCloudPersistence(container: fixture.container).set(
            JSONEncoder().encode(baseline),
            forKey: PrivateCloudPersistence.configurationBaselineKey)
        let local = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.25)
        try await fixture.configuration.apply(local)
        let incoming = CKRecord(
            recordType: "Configuration",
            recordID: CKRecord.ID(
                recordName: "configuration.singleton", zoneID: fixture.zoneID))
        incoming[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(baseline) as CKRecordValue
        #expect(
            try await fixture.store.applyFetchedRecord(
                incoming, persistSystemFields: true))
        #expect(await fixture.configuration.snapshot() == local)
        #expect(await fixture.store.configurationConflict() == nil)
    }

    @Test
    func testOlderCloudSettingsSelectionCannotCompleteOverNewerConflict()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let baseline = try #require(
            records.first { $0.recordType == "Configuration" })
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let local = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.25)
        try await fixture.configuration.apply(local)
        let first = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.5)
        let newer = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.75)
        // Deliver a newer conflict at the old selection’s post-apply completion boundary.
        let incoming = CKRecord(
            recordType: baseline.recordType, recordID: baseline.recordID)
        incoming[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(first) as CKRecordValue
        try await fixture.store.applyFetchedRecord(
            incoming, persistSystemFields: true)
        let oldRevision = try #require(
            await fixture.store.configurationConflictRevision())
        incoming[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(newer) as CKRecordValue
        try await fixture.store.applyFetchedRecord(
            incoming, persistSystemFields: true)
        let current = await fixture.store.configurationConflict()
        let persistence = PrivateCloudPersistence(container: fixture.container)
        let baselineBefore = try persistence.data(
            forKey: PrivateCloudPersistence.configurationBaselineKey)
        do {
            try await fixture.store.completeCloudConfigurationSelection(
                revision: oldRevision, snapshot: first)
            Issue.record(
                "Older settings selection must not clear a newer conflict")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .configurationSelectionChanged)
        }
        #expect(await fixture.store.configurationConflict() == current)
        #expect(current?.iCloud == newer)
        let baselineAfter = try #require(
            try persistence.data(
                forKey: PrivateCloudPersistence.configurationBaselineKey))
        let before = try #require(baselineBefore)
        #expect(
            try JSONDecoder().decode(
                CloudConfigurationSnapshot.self, from: baselineAfter)
                == JSONDecoder().decode(
                    CloudConfigurationSnapshot.self, from: before))
    }

    @Test
    func testMissingBaselineNeverTreatsUnsentSettingsAsAcknowledged()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let baseline = try #require(
            initial.first { $0.recordType == "Configuration" })
        let incoming = CKRecord(
            recordType: baseline.recordType, recordID: baseline.recordID)
        incoming[PrivateCloudSyncStore.payloadKey] =
            baseline[PrivateCloudSyncStore.payloadKey]
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let local = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.25)
        try await fixture.configuration.apply(local)
        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let unsent = try #require(
            prepared.first { $0.recordType == "Configuration" })
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [], deletedRecordIDs: [],
            failedRecordSaves: [(unsent, CKError(.batchRequestFailed))],
            failedRecordDeletes: [:])
        try PrivateCloudPersistence(container: fixture.container).removeObject(
            forKey: PrivateCloudPersistence.configurationBaselineKey)
        let relaunched = PrivateCloudSyncStore(
            statistics: fixture.statistics, accounts: fixture.accounts,
            credentialStore: nil, configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        #expect(
            try await !relaunched.applyFetchedRecord(
                incoming, persistSystemFields: true))
        #expect(await fixture.configuration.snapshot() == local)
        #expect(await relaunched.configurationConflict()?.local == local)
    }

    @Test
    func testConfigurationBaselineRecoversFromAcknowledgedMetadata()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let baseline = try #require(
            records.first { $0.recordType == "Configuration" })
        let incoming = CKRecord(
            recordType: baseline.recordType, recordID: baseline.recordID)
        incoming[PrivateCloudSyncStore.payloadKey] =
            baseline[PrivateCloudSyncStore.payloadKey]
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let persistence = PrivateCloudPersistence(container: fixture.container)
        try persistence.removeObject(
            forKey: PrivateCloudPersistence.configurationBaselineKey)
        let local = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.25)
        try await fixture.configuration.apply(local)
        let relaunched = PrivateCloudSyncStore(
            statistics: fixture.statistics, accounts: fixture.accounts,
            credentialStore: nil, configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        _ = try await relaunched.prepareRecords(zoneID: fixture.zoneID)
        #expect(
            try await relaunched.applyFetchedRecord(
                incoming, persistSystemFields: true))
        #expect(await relaunched.configurationConflict() == nil)
        #expect(await fixture.configuration.snapshot() == local)
        #expect(
            try persistence.data(
                forKey: PrivateCloudPersistence.configurationBaselineKey) != nil
        )
        try await relaunched.removeAllRecords()
        #expect(
            try persistence.data(
                forKey: PrivateCloudPersistence.configurationBaselineKey) == nil
        )
    }

    @Test
    func testInvalidConfigurationBaselineFailsWithoutReplacingLocalSettings()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let original = await fixture.configuration.snapshot()
        try PrivateCloudPersistence(container: fixture.container).set(
            Data("{".utf8),
            forKey: PrivateCloudPersistence.configurationBaselineKey)
        do {
            _ = try await fixture.store.prepareRecords(zoneID: fixture.zoneID)
            Issue.record(
                "Invalid settings baseline must not be used for reconciliation")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .storage(.invalidStoredState))
        }
        #expect(await fixture.configuration.snapshot() == original)
    }

    @Test
    func testRemoteOnlyConfigurationEditAppliesAfterPreparation() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let baseline = try #require(
            initial.first { $0.recordType == "Configuration" })
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        _ = try await fixture.store.prepareRecords(zoneID: fixture.zoneID)
        let remote = makeSnapshot(
            previousCommandAction: .skipBackward,
            nextCommandAction: .skipForward,
            defaultPlaybackRate: 1.5)
        let incoming = CKRecord(
            recordType: baseline.recordType, recordID: baseline.recordID)
        incoming[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(remote) as CKRecordValue
        #expect(
            try await !fixture.store.applyFetchedRecord(
                incoming, persistSystemFields: true))
        #expect(await fixture.configuration.snapshot() == remote)
        #expect(await fixture.store.configurationConflict() == nil)
    }

    @Test
    func testFetchedConfigurationConflictWaitsForUserDecision()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let baseline = try #require(
            records.first { $0.recordType == "Configuration" })
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [baseline], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let cloudConfigurationRecord = CKRecord(
            recordType: baseline.recordType, recordID: baseline.recordID)
        cloudConfigurationRecord[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(
                makeSnapshot(
                    previousCommandAction: .nextChapter,
                    nextCommandAction: .previousChapter)) as CKRecordValue
        let localEdit = makeSnapshot(
            previousCommandAction: .previousChapter,
            nextCommandAction: .nextChapter
        )
        try await fixture.configuration.apply(localEdit)

        try await fixture.store.applyFetchedRecord(
            cloudConfigurationRecord,
            persistSystemFields: true
        )
        let preserved = await fixture.configuration.snapshot()
        let conflict = await fixture.store.configurationConflict()

        #expect(preserved == localEdit)
        #expect(
            conflict
                == CloudConfigurationConflict(
                    local: localEdit,
                    iCloud: makeSnapshot(
                        previousCommandAction: .nextChapter,
                        nextCommandAction: .previousChapter
                    )
                ))
    }

    @Test
    func testMatchingServerConflictCachesServerRecordWithoutAnotherSave()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let clientRecord = try #require(
            records.first { $0.recordType == "Configuration" })
        let serverRecord = CKRecord(
            recordType: clientRecord.recordType,
            recordID: clientRecord.recordID
        )
        serverRecord[PrivateCloudSyncStore.payloadKey] =
            clientRecord[PrivateCloudSyncStore.payloadKey]

        let pending = try await fixture.store
            .reconcileSentRecordZoneChanges(
                savedRecords: [],
                deletedRecordIDs: [],
                failedRecordSaves: [
                    (
                        record: clientRecord,
                        error: serverConflictError(
                            clientRecord: clientRecord,
                            serverRecord: serverRecord
                        )
                    )
                ],
                failedRecordDeletes: [:]
            )
        let cached = try await fixture.store.record(for: clientRecord.recordID)

        #expect(pending.isEmpty)
        #expect(cached?.recordID == serverRecord.recordID)
        #expect(cached?.recordChangeTag == serverRecord.recordChangeTag)
    }

    @Test
    func testConfigurationConflictAfterNewLocalEditRebasesAndRetries()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let clientRecord = try #require(
            records.first { $0.recordType == "Configuration" })
        let serverRecord = CKRecord(
            recordType: clientRecord.recordType,
            recordID: clientRecord.recordID
        )
        let serverSnapshot = makeSnapshot(
            previousCommandAction: .nextChapter,
            nextCommandAction: .previousChapter
        )
        serverRecord[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(serverSnapshot) as CKRecordValue
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [serverRecord], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let localEdit = makeSnapshot(
            previousCommandAction: .previousChapter,
            nextCommandAction: .nextChapter
        )
        try await fixture.configuration.apply(localEdit)

        let pending = try await fixture.store
            .reconcileSentRecordZoneChanges(
                savedRecords: [],
                deletedRecordIDs: [],
                failedRecordSaves: [
                    (
                        record: clientRecord,
                        error: serverConflictError(
                            clientRecord: clientRecord,
                            serverRecord: serverRecord
                        )
                    )
                ],
                failedRecordDeletes: [:]
            )
        let cachedValue = try await fixture.store.record(
            for: clientRecord.recordID
        )
        let cached = try #require(cachedValue)
        let cachedData = try #require(
            cached[PrivateCloudSyncStore.payloadKey] as? Data)

        #expect(pending == [.saveRecord(clientRecord.recordID)])
        #expect(cached.recordID == serverRecord.recordID)
        #expect(cached.recordChangeTag == serverRecord.recordChangeTag)
        #expect(
            try JSONDecoder().decode(
                CloudConfigurationSnapshot.self,
                from: cachedData
            ) == localEdit)
    }

    @Test
    func testStructurallyEquivalentSentConfigurationConflictWaitsForDecision()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let clientRecord = try #require(
            records.first { $0.recordType == "Configuration" })
        let clientData = try #require(
            clientRecord[PrivateCloudSyncStore.payloadKey] as? Data)
        let clientJSON = try JSONSerialization.jsonObject(with: clientData)
        let structurallyEquivalentClientData = try JSONSerialization.data(
            withJSONObject: clientJSON,
            options: [.prettyPrinted, .sortedKeys]
        )
        #expect(clientData != structurallyEquivalentClientData)
        clientRecord[PrivateCloudSyncStore.payloadKey] =
            structurallyEquivalentClientData as CKRecordValue
        let serverRecord = CKRecord(
            recordType: clientRecord.recordType,
            recordID: clientRecord.recordID
        )
        let serverSnapshot = makeSnapshot(
            previousCommandAction: .nextChapter,
            nextCommandAction: .previousChapter
        )
        serverRecord[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(serverSnapshot) as CKRecordValue

        let pending = try await fixture.store
            .reconcileSentRecordZoneChanges(
                savedRecords: [],
                deletedRecordIDs: [],
                failedRecordSaves: [
                    (
                        record: clientRecord,
                        error: serverConflictError(
                            clientRecord: clientRecord,
                            serverRecord: serverRecord
                        )
                    )
                ],
                failedRecordDeletes: [:]
            )
        let conflict = await fixture.store.configurationConflict()

        #expect(pending.isEmpty)
        #expect(
            conflict
                == CloudConfigurationConflict(
                    local: makeSnapshot(
                        previousCommandAction: .skipBackward,
                        nextCommandAction: .skipForward
                    ),
                    iCloud: serverSnapshot
                ))
    }

    @Test
    func testUsingICloudResolvesConfigurationConflict() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let prepared = try #require(
            records.first { $0.recordType == "Configuration" })
        let record = CKRecord(
            recordType: prepared.recordType, recordID: prepared.recordID)
        let cloud = makeSnapshot(
            previousCommandAction: .nextChapter,
            nextCommandAction: .previousChapter
        )
        record[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(cloud) as CKRecordValue
        try await fixture.configuration.apply(
            makeSnapshot(
                previousCommandAction: .skipBackward,
                nextCommandAction: .skipForward,
                defaultPlaybackRate: 1.25))
        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)
        #expect(await fixture.store.configurationConflict() != nil)

        let outgoing = try await fixture.store.resolveConfigurationConflict(
            .useICloud, zoneID: fixture.zoneID
        )
        let remainingConflict = await fixture.store.configurationConflict()
        let applied = await fixture.configuration.snapshot()

        #expect(outgoing == nil)
        #expect(remainingConflict == nil)
        #expect(applied == cloud)
    }

    @Test
    func testKeepingThisDevicePreparesCurrentConfigurationForUpload()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let prepared = try #require(
            records.first { $0.recordType == "Configuration" })
        let record = CKRecord(
            recordType: prepared.recordType, recordID: prepared.recordID)
        record[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(
                makeSnapshot(
                    previousCommandAction: .nextChapter,
                    nextCommandAction: .previousChapter)) as CKRecordValue
        let wrongZone = CKRecordZone.ID(
            zoneName: "BleatPrivateData", ownerName: fixture.zoneID.ownerName)
        let unrelated = CKRecord(
            recordType: "Configuration",
            recordID: CKRecord.ID(
                recordName: record.recordID.recordName, zoneID: wrongZone))
        unrelated[PrivateCloudSyncStore.payloadKey] =
            record[PrivateCloudSyncStore.payloadKey]
        try await fixture.store.applyFetchedRecord(
            unrelated, persistSystemFields: true)
        let local = makeSnapshot(
            previousCommandAction: .previousChapter,
            nextCommandAction: .nextChapter
        )
        try await fixture.configuration.apply(local)
        try await fixture.store.applyFetchedRecord(
            record, persistSystemFields: true)

        let outgoingValue = try await fixture.store
            .resolveConfigurationConflict(
                .keepThisDevice, zoneID: fixture.zoneID)
        let outgoing = try #require(outgoingValue)
        #expect(outgoing.recordID.zoneID == fixture.zoneID)
        let payload = try #require(
            outgoing[PrivateCloudSyncStore.payloadKey] as? Data)

        #expect(
            try JSONDecoder().decode(
                CloudConfigurationSnapshot.self,
                from: payload
            ) == local)
        let remainingConflict = await fixture.store.configurationConflict()
        #expect(remainingConflict != nil)
        let revision = try #require(
            await fixture.store.configurationConflictRevision())
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [], deletedRecordIDs: [],
            failedRecordSaves: [(outgoing, CKError(.batchRequestFailed))],
            failedRecordDeletes: [:])
        let relaunched = PrivateCloudSyncStore(
            statistics: fixture.statistics, accounts: fixture.accounts,
            credentialStore: nil, configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        try await relaunched.prepareStorage()
        #expect(await relaunched.configurationConflict() == remainingConflict)
        let currentRevision = try #require(
            await relaunched.configurationConflictRevision())
        #expect(currentRevision != revision)
        try await relaunched.completeConfigurationConflictResolution(
            revision: revision)
        #expect(await relaunched.configurationConflict() == remainingConflict)
        let retry = try #require(
            try await relaunched.resolveConfigurationConflict(.keepThisDevice))
        let unchangedServer = CKRecord(
            recordType: retry.recordType, recordID: retry.recordID)
        unchangedServer[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(
                try #require(remainingConflict).iCloud) as CKRecordValue
        let authorizedRetry =
            try await relaunched.reconcileSentRecordZoneChanges(
                savedRecords: [], deletedRecordIDs: [],
                failedRecordSaves: [
                    (
                        retry,
                        serverConflictError(
                            clientRecord: retry, serverRecord: unchangedServer)
                    )
                ], failedRecordDeletes: [:])
        #expect(authorizedRetry == [.saveRecord(retry.recordID)])
        #expect(
            await relaunched.configurationConflictRevision() == currentRevision)
        _ = try await relaunched.reconcileSentRecordZoneChanges(
            savedRecords: [retry], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        try await relaunched.completeConfigurationConflictResolution(
            revision: currentRevision)
        #expect(await relaunched.configurationConflict() == nil)
        #expect(await fixture.configuration.snapshot() == local)
    }

    @Test
    func testExplicitFetchedRecordPersistenceSurvivesStoreRecreation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let snapshot = await fixture.configuration.snapshot()
        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let record = try #require(
            prepared.first { $0.recordType == "Configuration" })

        try await fixture.store.applyFetchedRecord(
            record,
            persistSystemFields: true
        )
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(
                try #require(UserDefaults(suiteName: fixture.suite))
            )
        )
        let restoredValue = try await restoredStore.record(for: record.recordID)
        let restored = try #require(restoredValue)
        #expect(restored.recordID == record.recordID)
        #expect(restored.recordType == record.recordType)
        #expect(
            try JSONDecoder().decode(
                CloudConfigurationSnapshot.self,
                from: #require(
                    restored[PrivateCloudSyncStore.payloadKey] as? Data)
            ) == snapshot)
        let pending = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(pending.isEmpty)
    }

    @Test
    func testBatchedAccountConflictsPersistCompletedStateAfterRecreation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        for server in ["https://first.example", "https://second.example"] {
            try await fixture.accounts.save(
                makeAccount(server: server, localServer: nil)
            )
        }
        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let accounts = prepared.filter { $0.recordType == "ServerAccount" }
        #expect(accounts.count == 2)
        let serverRecords = accounts.map { client in
            let server = CKRecord(
                recordType: client.recordType,
                recordID: client.recordID
            )
            server[PrivateCloudSyncStore.payloadKey] =
                client[PrivateCloudSyncStore.payloadKey]
            return server
        }
        let pending = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: prepared.filter { $0.recordType != "ServerAccount" },
            deletedRecordIDs: [],
            failedRecordSaves: zip(accounts, serverRecords).map {
                client, server in
                (
                    record: client,
                    error: serverConflictError(
                        clientRecord: client,
                        serverRecord: server
                    )
                )
            },
            failedRecordDeletes: [:]
        )
        #expect(pending.isEmpty)
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(
                try #require(UserDefaults(suiteName: fixture.suite))
            )
        )
        for server in serverRecords {
            let restoredValue = try await restoredStore.record(
                for: server.recordID)
            let restored = try #require(restoredValue)
            #expect(restored.recordID == server.recordID)
            #expect(restored.recordType == server.recordType)
            #expect(
                try JSONDecoder().decode(
                    CloudServerAccountRecordPayload.self,
                    from: #require(
                        restored[PrivateCloudSyncStore.payloadKey] as? Data)
                )
                    == (try JSONDecoder().decode(
                        CloudServerAccountRecordPayload.self,
                        from: #require(
                            server[PrivateCloudSyncStore.payloadKey] as? Data)
                    )))
        }
        let nextSync = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(nextSync.isEmpty)
    }

    @Test
    func testSavedRecordSystemFieldsSurviveStoreRecreation() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let recordID = CKRecord.ID(
            recordName: "configuration.singleton",
            zoneID: fixture.zoneID
        )
        let savedRecord = CKRecord(
            recordType: "Configuration",
            recordID: recordID
        )
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [savedRecord],
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )

        let restored = try await restoredStore.record(for: recordID)

        #expect(restored?.recordID == recordID)
        #expect(restored?.recordType == "Configuration")
    }

    @Test
    func testUnchangedRecordsAreNotPreparedAgainAfterSuccessfulSend()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(initial.map(\.recordType) == ["Configuration"])

        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: initial,
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )

        let unchanged = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(unchanged.isEmpty)

        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )
        let unchangedAfterRelaunch = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(unchangedAfterRelaunch.isEmpty)
    }

    @Test
    func testPendingStatisticsPayloadsSurviveBatchFailureAndCacheEviction()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: fixture.suite)
        }
        let slices = [makeSlice(index: 0), makeSlice(index: 1)]
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: slices, completions: [], remoteSessions: []))
        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let statistics = prepared.filter { $0.recordType == "ListeningSlice" }
        let failed = try #require(statistics.first)
        let unsent = try #require(statistics.last)
        let retry = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: prepared.filter { $0.recordType != "ListeningSlice" },
            deletedRecordIDs: [],
            failedRecordSaves: [(failed, CKError(.batchRequestFailed))],
            failedRecordDeletes: [:])
        #expect(retry.contains(.saveRecord(failed.recordID)))
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics, accounts: fixture.accounts,
            credentialStore: nil, configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        try await restoredStore.prepareStorage()
        for store in [fixture.store, restoredStore] {
            for original in [failed, unsent] {
                let reloaded = try #require(
                    try await store.record(for: original.recordID))
                let payload = try #require(
                    reloaded[PrivateCloudSyncStore.payloadKey] as? Data)
                let originalPayload = try #require(
                    original[PrivateCloudSyncStore.payloadKey] as? Data)
                #expect(
                    try JSONDecoder().decode(ListeningSlice.self, from: payload)
                        == JSONDecoder().decode(
                            ListeningSlice.self, from: originalPayload))
            }
        }
        _ = try await restoredStore.reconcileSentRecordZoneChanges(
            savedRecords: statistics, deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let persistence = PrivateCloudPersistence(container: fixture.container)
        for record in statistics {
            #expect(
                try persistence.metadata(record.recordID)?.retainedPayload
                    == nil)
        }
        #expect(
            try await restoredStore.prepareRecords(zoneID: fixture.zoneID)
                .isEmpty)
    }

    @Test func testFailedPendingStateSavesPreserveRetryState() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: fixture.suite)
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("pending.store")
        let schema = Schema(BleatPersistenceModelCatalog.allModelTypes)
        let account = try makeAccount(
            server: "https://pending.example", localServer: nil)
        let conflict = CloudConfigurationConflict(
            local: makeSnapshot(
                previousCommandAction: .skipBackward,
                nextCommandAction: .skipForward),
            iCloud: makeSnapshot(
                previousCommandAction: .previousChapter,
                nextCommandAction: .nextChapter))
        let change = CloudServerConfigurationChange(
            current: nil, incoming: account)
        do {
            let writable = try ModelContainer(
                for: schema,
                configurations: [
                    ModelConfiguration(
                        schema: schema, url: url, cloudKitDatabase: .none)
                ])
            let storage = PrivateCloudPersistence(container: writable)
            try storage.set(true, forKey: PrivateCloudPersistence.migrationKey)
            try storage.set(
                try JSONEncoder().encode(conflict),
                forKey: "bleat.cloudKit.pendingConfigurationConflict.v1")
            try storage.set(
                try JSONEncoder().encode([change]),
                forKey: "bleat.cloudKit.pendingAccountChanges.v1")
        }
        let container = try ModelContainer(
            for: schema,
            configurations: [
                ModelConfiguration(
                    schema: schema, url: url, allowsSave: false,
                    cloudKitDatabase: .none)
            ])
        let store = PrivateCloudSyncStore(
            statistics: StatisticsRepository(modelContainer: container),
            accounts: AccountStore(modelContainer: container),
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        try await store.prepareStorage()
        let revision = try #require(await store.configurationConflictRevision())
        for _ in 0..<2 {
            do {
                try await store.deferServerConfigurationChanges([change])
                Issue.record(
                    "Read-only cancellation must remain visible and fail durably"
                )
            } catch let error as PrivateCloudSyncError {
                guard case .storage(.stateWriteFailed) = error else {
                    Issue.record(
                        "Expected typed cancellation state write failure")
                    return
                }
            }
            #expect(await store.pendingServerConfigurationChanges() == [change])
            do {
                try await store.completeConfigurationConflictResolution(
                    revision: revision)
                Issue.record(
                    "Read-only conflict removal must fail on every retry")
            } catch let error as PrivateCloudSyncError {
                guard case .storage(.stateWriteFailed(let native)) = error
                else {
                    Issue.record("Expected typed state write failure")
                    return
                }
                #expect(native.domain == NSCocoaErrorDomain)
                #expect(native.code == NSFileWriteNoPermissionError)
            }
            #expect(await store.configurationConflict() == conflict)
            #expect(await store.configurationConflictRevision() == revision)
            do {
                _ = try await store.prepareAccountRecord(
                    account, zoneID: fixture.zoneID)
                Issue.record(
                    "Read-only account resolution must fail on every retry")
            } catch let error as PrivateCloudSyncError {
                guard case .storage(.stateWriteFailed) = error else {
                    Issue.record("Expected typed pending-account write failure")
                    return
                }
            }
            #expect(await store.pendingServerConfigurationChanges() == [change])
            let legacy = AccountID(rawValue: "legacy-pending-account")
            let record = CKRecord(
                recordType: "ServerAccount",
                recordID: CKRecord.ID(
                    recordName: "account.\(legacy.rawValue)",
                    zoneID: fixture.zoneID))
            record[PrivateCloudSyncStore.payloadKey] =
                try JSONEncoder().encode(
                    CloudServerAccountRecordPayload(
                        supersededPayloadDigest: nil,
                        account: account, legacyAccountIDs: [legacy]))
                as CKRecordValue
            do {
                _ = try await store.applyFetchedRecord(
                    record, persistSystemFields: true)
                Issue.record(
                    "Failed mapping save must be attempted again on retry")
            } catch let error as PrivateCloudSyncError {
                guard case .storage(.stateWriteFailed) = error else {
                    Issue.record("Expected typed mapping write failure")
                    return
                }
            }
        }
    }

    @Test func testAccountDeletionAfterCacheEvictionPreservesHistory()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: fixture.suite)
        }
        let account = try makeAccount(
            server: "https://deletion.example", localServer: nil)
        try await fixture.accounts.save(account)
        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID)
        let accountRecord = try #require(
            prepared.first { $0.recordType == "ServerAccount" })
        let inactive = CKRecord(
            recordType: accountRecord.recordType,
            recordID: CKRecord.ID(
                recordName: accountRecord.recordID.recordName,
                zoneID: CKRecordZone.ID(
                    zoneName: "BleatPrivateData",
                    ownerName: fixture.zoneID.ownerName)))
        inactive[PrivateCloudSyncStore.payloadKey] =
            accountRecord[PrivateCloudSyncStore.payloadKey]
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: prepared + [inactive], deletedRecordIDs: [],
            failedRecordSaves: [], failedRecordDeletes: [:])
        let restored = PrivateCloudSyncStore(
            statistics: fixture.statistics, accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults))
        let ids = try await restored.recordIDs(
            for: account.id, includeStatistics: false, zoneID: fixture.zoneID)
        #expect(ids == [accountRecord.recordID])
    }

    @Test
    func testUnconfirmedRecordsRemainPreparedForRetry() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )

        let retry = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )

        #expect(retry.map(\.recordID) == initial.map(\.recordID))
    }

    @Test
    func testOnlyChangedConfigurationIsPreparedAfterBaseline() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: initial,
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        try await fixture.configuration.apply(
            makeSnapshot(
                previousCommandAction: .previousChapter,
                nextCommandAction: .nextChapter
            )
        )

        let changed = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )

        #expect(changed.map(\.recordType) == ["Configuration"])
    }

    @Test
    func testSynchronizedStatisticsAreExcludedFromLaterPreparation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(
            Set(initial.map(\.recordType)) == [
                "ListeningSlice", "Configuration",
            ])

        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: initial,
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )

        let unchanged = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(unchanged.isEmpty)
    }

    @Test
    func testLegacyNilStatisticsSyncStateIsPreparedForReconciliation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        let context = ModelContext(fixture.container)
        let legacyRecord = ListeningSliceRecord(slice)
        legacyRecord.privateCloudSynchronized = nil
        context.insert(legacyRecord)
        try context.save()

        let prepared = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )

        #expect(prepared.contains { $0.recordType == "ListeningSlice" })
    }

    @Test
    func testDirtyStatisticsSurviveRelaunchAndAreReconciledOnce()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let sliceRecord = try #require(
            initial.first { $0.recordType == "ListeningSlice" })
        let otherRecords = initial.filter {
            $0.recordType != "ListeningSlice"
        }
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: otherRecords,
            deletedRecordIDs: [],
            failedRecordSaves: [
                (
                    record: sliceRecord,
                    error: CKError(.networkFailure)
                )
            ],
            failedRecordDeletes: [:]
        )

        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )
        let reconciliation = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(reconciliation.map(\.recordType) == ["ListeningSlice"])

        _ = try await restoredStore.reconcileSentRecordZoneChanges(
            savedRecords: reconciliation,
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        let nextSync = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(nextSync.isEmpty)
    }

    @Test
    func testDeletedStatisticsRemainPendingUntilCloudKitConfirmsDeletion()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        try await fixture.statistics.reset(
            query: StatisticsQuery(accountID: slice.accountID)
        )
        let recordID = CKRecord.ID(
            recordName: "slice.\(slice.id.uuidString.lowercased())",
            zoneID: fixture.zoneID
        )

        let initial = try await fixture.store.prepareDeletionChanges(
            zoneID: fixture.zoneID
        )
        let retry = try await fixture.store.prepareDeletionChanges(
            zoneID: fixture.zoneID
        )
        #expect(initial == [.deleteRecord(recordID)])
        #expect(retry == initial)

        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [],
            deletedRecordIDs: [recordID],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        let confirmed = try await fixture.store.prepareDeletionChanges(
            zoneID: fixture.zoneID
        )
        #expect(confirmed.isEmpty)
    }

    @Test
    func testFetchedRecordDoesNotOverridePendingLocalDeletion()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        try await fixture.statistics.reset(
            query: StatisticsQuery(accountID: slice.accountID)
        )
        let fetched = try makeRecord(
            type: "ListeningSlice",
            name: "slice.\(slice.id.uuidString.lowercased())",
            value: slice,
            zoneID: fixture.zoneID
        )

        _ = try await fixture.store.applyFetchedRecords([fetched])

        let archive = try await fixture.statistics.archive()
        #expect(archive.slices.isEmpty)
        let deletions = try await fixture.store.prepareDeletionChanges(
            zoneID: fixture.zoneID
        )
        #expect(deletions.count == 1)
    }

    @Test
    func testValidFetchedRecordsPersistWhenAnotherRecordIsInvalid()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        let valid = try makeRecord(
            type: "ListeningSlice",
            name: "slice.\(slice.id.uuidString.lowercased())",
            value: slice,
            zoneID: fixture.zoneID
        )
        let invalid = CKRecord(
            recordType: "CompletionMilestone",
            recordID: CKRecord.ID(
                recordName: "completion.invalid",
                zoneID: fixture.zoneID
            )
        )
        invalid[PrivateCloudSyncStore.payloadKey] =
            Data([0x00]) as CKRecordValue

        do {
            _ = try await fixture.store.applyFetchedRecords([valid, invalid])
            Issue.record("Expected the invalid fetched record to be reported")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .invalidRecord)
        }

        let archive = try await fixture.statistics.archive()
        #expect(archive.slices == [slice])
    }

    @Test
    func testDeletingCloudZoneMakesLocalStatisticsUploadableAgain()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: initial,
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        let unchanged = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(unchanged.isEmpty)

        try await fixture.store.removeAllRecords()

        let afterZoneDeletion = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(
            afterZoneDeletion.contains { $0.recordType == "ListeningSlice" })
    }

    @Test
    func testAccountDeletionFindsCleanStatisticsAfterStoreRecreation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        let initial = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: initial,
            deletedRecordIDs: [],
            failedRecordSaves: [],
            failedRecordDeletes: [:]
        )
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )

        let recordIDs = try await restoredStore.recordIDs(
            for: slice.accountID,
            includeStatistics: true,
            zoneID: fixture.zoneID
        )

        #expect(
            recordIDs.contains {
                $0.recordName
                    == "slice.\(slice.id.uuidString.lowercased())"
            })
    }

    @Test
    func testAccountDeletionFindsPendingStatisticsDeletionAfterStoreRecreation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let slice = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [slice],
                completions: [],
                remoteSessions: []
            )
        )
        try await fixture.statistics.reset(
            query: StatisticsQuery(accountID: slice.accountID)
        )
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )

        let recordIDs = try await restoredStore.recordIDs(
            for: slice.accountID,
            includeStatistics: true,
            zoneID: fixture.zoneID
        )

        #expect(
            Set(recordIDs.map(\.recordName)).contains(
                "slice.\(slice.id.uuidString.lowercased())"))
        let resetIDs =
            try await fixture.statistics.archive().resetEnvelopes?.map {
                "slice.\($0.id.uuidString.lowercased())"
            } ?? []
        #expect(
            Set(recordIDs.map(\.recordName))
                == Set(resetIDs + ["slice.\(slice.id.uuidString.lowercased())"])
        )
    }

    @Test
    func testNestedFailurePreservesSpecificOperation() {
        let stageFailure = PrivateCloudSyncFailure(
            operation: .fetchChanges,
            cause: .cloudKit(CloudKitFailure(CKError(.networkFailure)))
        )

        let mapped = PrivateCloudSyncCoordinator.mappedFailure(
            operation: .synchronize,
            error: stageFailure
        )

        #expect(mapped == stageFailure)
    }

    @Test
    func testFetchedStatisticsBatchIsImportedIdempotently() async throws {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try (0..<100).flatMap { index -> [CKRecord] in
            let slice = makeSlice(index: index)
            let completion = CompletionMilestone(
                accountID: slice.accountID,
                itemID: slice.itemID,
                completedAt: slice.startedAt,
                duration: 60,
                title: "Book",
                author: "Author",
                evidence: .naturalEnd
            )
            return try [
                makeRecord(
                    type: "ListeningSlice",
                    name: "slice.\(slice.id.uuidString.lowercased())",
                    value: slice,
                    zoneID: fixture.zoneID
                ),
                makeRecord(
                    type: "CompletionMilestone",
                    name:
                        "completion."
                        + completion.id.uuidString.lowercased(),
                    value: completion,
                    zoneID: fixture.zoneID
                ),
            ]
        }

        _ = try await fixture.store.applyFetchedRecords(records)
        _ = try await fixture.store.applyFetchedRecords(records)
        let archive = try await fixture.statistics.archive()

        #expect(archive.slices.count == 100)
        #expect(archive.completions.count == 100)
    }

    @Test
    func testPendingConfigurationConflictSurvivesStoreRecreation()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let records = try await fixture.store.prepareRecords(
            zoneID: fixture.zoneID
        )
        let clientRecord = try #require(
            records.first { $0.recordType == "Configuration" })
        let serverRecord = CKRecord(
            recordType: clientRecord.recordType,
            recordID: clientRecord.recordID
        )
        let cloud = makeSnapshot(
            previousCommandAction: .nextChapter,
            nextCommandAction: .previousChapter
        )
        serverRecord[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(cloud) as CKRecordValue
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: [],
            deletedRecordIDs: [],
            failedRecordSaves: [
                (
                    record: clientRecord,
                    error: serverConflictError(
                        clientRecord: clientRecord,
                        serverRecord: serverRecord
                    )
                )
            ],
            failedRecordDeletes: [:]
        )

        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )
        try await restoredStore.prepareStorage()
        let restoredConflict = await restoredStore.configurationConflict()
        let prepared = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )

        #expect(
            restoredConflict
                == CloudConfigurationConflict(
                    local: makeSnapshot(
                        previousCommandAction: .skipBackward,
                        nextCommandAction: .skipForward
                    ),
                    iCloud: cloud
                ))
        #expect(!(prepared.contains { $0.recordType == "Configuration" }))
    }

    @Test
    func testInvalidPersistedConfigurationConflictFailsClosed()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        fixture.defaults.set(
            Data([0x00, 0x01]),
            forKey: "bleat.cloudKit.pendingConfigurationConflict.v1"
        )
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )

        do {
            _ = try await restoredStore.prepareRecords(
                zoneID: fixture.zoneID
            )
            Issue.record("Expected invalid persisted conflict to stop uploads")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .storage(.invalidLegacyState))
        }
    }

    @Test
    func testDeletingCloudDataClearsInvalidPersistedConfigurationConflict()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            UserDefaults.standard.removePersistentDomain(
                forName: fixture.suite
            )
        }
        let conflictKey =
            "bleat.cloudKit.pendingConfigurationConflict.v1"
        fixture.defaults.set(Data([0x00, 0x01]), forKey: conflictKey)
        let restoredStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )

        do {
            _ = try await restoredStore.prepareRecords(
                zoneID: fixture.zoneID
            )
            Issue.record("Expected invalid persisted conflict to stop uploads")
        } catch let error as PrivateCloudSyncError {
            #expect(error == .storage(.invalidLegacyState))
        }

        try await restoredStore.removeAllRecords()

        #expect(fixture.defaults.data(forKey: conflictKey) == nil)
        let preparedAfterDeletion = try await restoredStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(
            preparedAfterDeletion.contains {
                $0.recordType == "Configuration"
            })
        let relaunchedStore = PrivateCloudSyncStore(
            statistics: fixture.statistics,
            accounts: fixture.accounts,
            credentialStore: nil,
            configuration: fixture.configuration,
            defaults: PrivateCloudDefaultsReference(fixture.defaults)
        )
        let prepared = try await relaunchedStore.prepareRecords(
            zoneID: fixture.zoneID
        )
        #expect(prepared.contains { $0.recordType == "Configuration" })
    }

    private func makeSuite() -> String {
        "PrivateCloudSyncTests.\(UUID().uuidString)"
    }

    private func makeStore(
        suite: String
    ) throws -> CloudConfigurationStore {
        let defaults = try #require(UserDefaults(suiteName: suite))
        return CloudConfigurationStore(defaults: defaults)
    }

    private func makeSnapshot(
        previousCommandAction: HeadphoneCommandAction,
        nextCommandAction: HeadphoneCommandAction,
        maximumConcurrentDownloads: Int = 5,
        automaticDownloadLookahead: Int = 5,
        defaultPlaybackRate: Double = 1
    ) -> CloudConfigurationSnapshot {
        CloudConfigurationSnapshot(
            defaultPlaybackRate: defaultPlaybackRate,
            resumeRewindSeconds: 10,
            skipBackwardSeconds: 15,
            skipForwardSeconds: 30,
            previousCommandAction: previousCommandAction,
            nextCommandAction: nextCommandAction,
            downloadNetworkPolicy: "wifiOnly",
            maximumConcurrentDownloads: maximumConcurrentDownloads,
            automaticDownloadLookahead: automaticDownloadLookahead,
            automaticDownloadCleanupPolicy: "afterTwentyFourHours"
        )
    }

    private func makeAccount(
        server: String,
        localServer: String?
    ) throws -> ServerAccount {
        let normalizedServer = try NormalizedServerURL(server)
        let user = AuthenticatedUser(
            id: UserID(rawValue: "user"),
            username: "reader",
            type: .user,
            permissions: UserPermissions(
                download: true,
                update: false,
                delete: false,
                upload: false,
                createEReader: false,
                accessAllLibraries: true,
                accessAllTags: true,
                accessExplicitContent: true,
                selectedTagsNotAccessible: false
            ),
            accessibleLibraryIDs: [],
            selectedItemTags: []
        )
        return try ServerAccount(
            id: AccountID.canonical(
                server: normalizedServer,
                userID: user.id
            ),
            server: normalizedServer,
            localServer: try localServer.map(NormalizedServerURL.init),
            localServerValidated: localServer != nil,
            serverVersion: "2.29.0",
            authenticationMethods: [.local],
            user: user
        )
    }

    private func serverConflictError(
        clientRecord: CKRecord,
        serverRecord: CKRecord
    ) -> CKError {
        CKError(
            .serverRecordChanged,
            userInfo: [
                CKRecordChangedErrorClientRecordKey: clientRecord,
                CKRecordChangedErrorServerRecordKey: serverRecord,
            ]
        )
    }

    private func makeRecord<Value: Encodable>(
        type: CKRecord.RecordType,
        name: String,
        value: Value,
        zoneID: CKRecordZone.ID
    ) throws -> CKRecord {
        let record = CKRecord(
            recordType: type,
            recordID: CKRecord.ID(recordName: name, zoneID: zoneID)
        )
        record[PrivateCloudSyncStore.payloadKey] =
            try JSONEncoder().encode(value) as CKRecordValue
        return record
    }

    private func makeSlice(index: Int) -> ListeningSlice {
        let startedAt = Date(timeIntervalSince1970: Double(index))
        return ListeningSlice(
            accountID: AccountID(rawValue: "account"),
            itemID: LibraryItemID(rawValue: "item-\(index)"),
            sessionID: PlaybackSessionID(rawValue: "session-\(index)"),
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(1),
            startPosition: 0,
            endPosition: 1,
            realSeconds: 1,
            audiobookSeconds: 1,
            playbackRate: 1,
            chapterID: nil,
            chapterTitle: nil,
            chapterStart: nil,
            chapterEnd: nil,
            title: "Book",
            author: "Author",
            duration: 60
        )
    }

    @Test
    func accountRemovalRetainsVerifiedResetMetadataAgainstOfflineReupload()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        CloudStorageUpgradeNotice.confirmCanonicalRetirement(
            in: fixture.defaults)
        let original = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [original], completions: [], remoteSessions: []))
        let resets = try await fixture.store.prepareAccountHistoryRetirement(
            original.accountID, zoneID: fixture.zoneID)
        #expect(!resets.isEmpty)
        await #expect(throws: StatisticsRepositoryError.self) {
            try await fixture.store.requireAccountHistoryRetirementReceipt(
                original.accountID)
        }
        _ = try await fixture.store.reconcileSentRecordZoneChanges(
            savedRecords: resets, deletedRecordIDs: [], failedRecordSaves: [],
            failedRecordDeletes: [:])
        try await fixture.store.requireAccountHistoryRetirementReceipt(
            original.accountID)
        let deleted = try await fixture.store.recordIDs(
            for: original.accountID, includeStatistics: true,
            zoneID: fixture.zoneID)
        #expect(Set(deleted).isDisjoint(with: Set(resets.map(\.recordID))))
        #expect(
            deleted.contains {
                $0.recordName == "slice.\(original.id.uuidString.lowercased())"
            })
        let relaunched = StatisticsRepository(modelContainer: fixture.container)
        try await relaunched.importArchive(
            StatisticsArchive(
                slices: [original], completions: [], remoteSessions: []))
        #expect(try await relaunched.archive().slices.isEmpty)
        #expect(!(try await relaunched.archive().resetEnvelopes ?? []).isEmpty)
    }

    @Test func explicitAccountReaddResumesUploadsAndRejectsRetiredFetchState()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let original = makeSlice(index: 0)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [original], completions: [], remoteSessions: []))
        _ = try await fixture.store.prepareRecords(zoneID: fixture.zoneID)
        let id = CKRecord.ID(
            recordName: "slice.\(original.id.uuidString.lowercased())",
            zoneID: fixture.zoneID)
        try await fixture.store.ignoreAccountOnThisDevice(
            original.accountID, includeStatistics: true)
        #expect(try await fixture.store.recordForUpload(for: id) == nil)
        #expect(
            try await fixture.store.accountNeedsSynchronizationResume(
                original.accountID))
        let generation = try await fixture.store
            .resumeAccountAfterAuthentication(original.accountID)
        #expect(
            try await !fixture.store.accountNeedsSynchronizationResume(
                original.accountID))
        #expect(try await fixture.store.recordForUpload(for: id) != nil)
        try await fixture.store.saveEngineState(
            Data("retired".utf8), generation: generation - 1)
        #expect(try await fixture.store.engineState() == nil)
        try await fixture.store.saveEngineState(
            Data("current".utf8), generation: generation)
        #expect(try await fixture.store.engineState() == Data("current".utf8))
    }

    @Test func ignoredAccountStillRetainsRemoteResetProtectionForReadd()
        async throws
    {
        let fixture = try makeSyncStoreFixture()
        defer {
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }
        let original = makeSlice(index: 0)
        let action = ListeningResetAction(
            id: UUID(), start: nil, end: nil, issuedAt: Date())
        let roots = try ListeningSegmentCodec.resetEnvelopes(
            accountID: original.accountID, action: action, ids: [original.id])
        let records = try roots.map {
            try ListeningSegmentCodec.cloudRecord($0, zoneID: fixture.zoneID)
        }
        try await fixture.store.ignoreAccountOnThisDevice(
            original.accountID, includeStatistics: true)
        _ = try await fixture.store.applyFetchedRecords(records)
        #expect(try await fixture.statistics.archive().resetEnvelopes == roots)
        _ = try await fixture.store.resumeAccountAfterAuthentication(
            original.accountID)
        try await fixture.statistics.importArchive(
            StatisticsArchive(
                slices: [original], completions: [], remoteSessions: []))
        #expect(try await fixture.statistics.archive().slices.isEmpty)
    }

    @Test
    func testConcurrentCancellationWaitersCannotReleaseReplacementOwnership()
        async throws
    {
        let owner = PrivateCloudEngineCancellations()
        let first = CloudKitCancellationProbe(holdCompletion: true)
        let second = CloudKitCancellationProbe(holdCompletion: true)
        let lateRelease = CloudKitCancellationProbe(holdCompletion: true)
        let identity = ObjectIdentifier(first)
        await owner.request(for: identity) { await first.cancel() }
        let old = try #require(await owner.snapshot(for: identity))
        let firstCompleted = BoundedTestCounter()
        let secondCompleted = BoundedTestCounter()
        let firstWaiter = Task {
            await owner.wait(for: identity, release: true)
            await firstCompleted.increment()
        }
        // Hold one actual ownership release after its awaited task completes.
        let secondWaiter = Task {
            await old.task.value
            await lateRelease.cancel()
            await owner.release(for: identity, token: old.token)
            await secondCompleted.increment()
        }
        try await withTestCleanup {
            await first.release()
            await second.release()
            await lateRelease.release()
            firstWaiter.cancel()
            secondWaiter.cancel()
            let firstExit = await firstCompleted.wait(untilAtLeast: 1)
            let secondExit = await secondCompleted.wait(untilAtLeast: 1)
            #expect(
                firstExit.reached,
                "First cancellation waiter cleanup: \(firstExit)")
            #expect(
                secondExit.reached,
                "Late cancellation waiter cleanup: \(secondExit)")
            if firstExit.reached { await firstWaiter.value }
            if secondExit.reached { await secondWaiter.value }
            // All held callbacks have been released on both throwing exits
            // and success. A drain regression must fail rather than hang.
            let drained = BoundedTestCounter()
            let drain = Task {
                await owner.drain()
                await drained.increment()
            }
            defer { drain.cancel() }
            let cleanup = await drained.wait(untilAtLeast: 1)
            #expect(cleanup.reached, "Cancellation owner cleanup: \(cleanup)")
            if cleanup.reached { await drain.value }
        } operation: {
            #expect(await first.waitForEntry().reached)
            await first.release()
            let firstExit = await firstCompleted.wait(untilAtLeast: 1)
            try #require(
                firstExit.reached, "First cancellation waiter: \(firstExit)")
            await firstWaiter.value
            #expect(await lateRelease.waitForEntry().reached)
            await owner.request(for: identity) { await second.cancel() }
            let current = try #require(await owner.snapshot(for: identity))
            #expect(current.token != old.token)
            await lateRelease.release()
            let secondExit = await secondCompleted.wait(untilAtLeast: 1)
            try #require(
                secondExit.reached, "Late cancellation waiter: \(secondExit)")
            await secondWaiter.value
            #expect(await owner.snapshot(for: identity)?.token == current.token)
            #expect(await second.waitForEntry().reached)
            await second.release()
            let drained = BoundedTestCounter()
            let drain = Task {
                await owner.drain()
                await drained.increment()
            }
            defer { drain.cancel() }
            let completed = await drained.wait(untilAtLeast: 1)
            try #require(
                completed.reached,
                "Replacement cancellation drain: \(completed)")
            await drain.value
            #expect(await owner.snapshot(for: identity) == nil)
        }
    }

    private func makeSyncStoreFixture(
        storeURL: URL? = nil, suite: String? = nil
    ) throws -> SyncStoreFixture {
        let schema = Schema(BleatPersistenceModelCatalog.allModelTypes)
        let modelConfiguration =
            storeURL.map {
                ModelConfiguration(
                    schema: schema, url: $0, cloudKitDatabase: .none)
            }
            ?? ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
        let container = try ModelContainer(
            for: schema,
            configurations: [modelConfiguration]
        )
        let accounts = AccountStore(modelContainer: container)
        let suite = suite ?? makeSuite()
        let configurationDefaults = try #require(UserDefaults(suiteName: suite))
        let recordDefaults = try #require(UserDefaults(suiteName: suite))
        let configuration = CloudConfigurationStore(
            defaults: configurationDefaults
        )
        let statistics = StatisticsRepository(modelContainer: container)
        return SyncStoreFixture(
            suite: suite,
            zoneID: CKRecordZone.ID(
                zoneName: "test",
                ownerName: CKCurrentUserDefaultName
            ),
            accounts: accounts,
            configuration: configuration,
            container: container,
            defaults: recordDefaults,
            statistics: statistics,
            store: PrivateCloudSyncStore(
                statistics: statistics,
                accounts: accounts,
                credentialStore: nil,
                configuration: configuration,
                defaults: PrivateCloudDefaultsReference(recordDefaults)
            )
        )
    }
}

private enum CloudKitDelegateTestContext {
    @TaskLocal static var isInsideDelegate = false
}

private actor CloudKitCancellationProbe {
    private(set) var calls = 0
    private(set) var inheritedDelegateContext = false
    private let holdCompletion: Bool
    private var completionWaiter: CheckedContinuation<Void, Never>?
    private var completionReleased = false
    private let entryNotifications = BoundedTestCounter()

    init(holdCompletion: Bool = false) {
        self.holdCompletion = holdCompletion
    }

    func cancel() async {
        calls += 1
        inheritedDelegateContext = CloudKitDelegateTestContext.isInsideDelegate
        await entryNotifications.increment()
        if holdCompletion {
            await withCheckedContinuation { continuation in
                if completionReleased {
                    continuation.resume()
                } else {
                    completionWaiter = continuation
                }
            }
        }
    }

    func waitForEntry() async -> BoundedTestWaitResult {
        await entryNotifications.wait(untilAtLeast: 1)
    }

    func release() {
        completionReleased = true
        completionWaiter?.resume()
        completionWaiter = nil
    }
}

private struct SyncStoreFixture {
    let suite: String
    let zoneID: CKRecordZone.ID
    let accounts: AccountStore
    let configuration: CloudConfigurationStore
    let container: ModelContainer
    let defaults: UserDefaults
    let statistics: StatisticsRepository
    let store: PrivateCloudSyncStore
}

private actor PrivateCloudDiagnosticRecorderSpy: DiagnosticRecording {
    private var recordedEvents: [DiagnosticEvent] = []

    func record(_ event: DiagnosticEvent) {
        recordedEvents.append(event)
    }

    func events() -> [DiagnosticEvent] {
        recordedEvents
    }
}

private actor FetchedBatchCheckpoint {
    private var count = 0
    private let failAt: Int

    init(failAt: Int) { self.failAt = failAt }

    func check() throws {
        count += 1
        if count == failAt { throw PrivateCloudSyncError.callbackTimedOut }
    }
}

private struct LegacyCloudConfigurationSnapshot: Encodable {
    let defaultPlaybackRate: Double
    let resumeRewindSeconds: Int
    let skipBackwardSeconds: Int
    let skipForwardSeconds: Int
    let downloadNetworkPolicy: String
    let automaticDownloadLookahead: Int
    let automaticDownloadCleanupPolicy: String
}

private struct InvalidCloudConfigurationSnapshot: Encodable {
    let defaultPlaybackRate: Double
    let resumeRewindSeconds: Int
    let skipBackwardSeconds: Int
    let skipForwardSeconds: Int
    let previousCommandAction: String
    let nextCommandAction: String
    let downloadNetworkPolicy: String
    let automaticDownloadLookahead: Int
    let automaticDownloadCleanupPolicy: String
}

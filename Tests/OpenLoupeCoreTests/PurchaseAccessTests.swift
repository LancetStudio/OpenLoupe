import Foundation
import XCTest
@testable import OpenLoupeCore

final class PurchaseAccessTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLoupePurchaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - Helpers

    private final class InMemoryStorage: @unchecked Sendable {
        private let lock = NSLock()
        var entries: [String: Data] = [:]
        var failReadsWithStatus: OSStatus?
        var failWritesWithStatus: OSStatus?
        var failDeletesWithStatus: OSStatus?

        var secureStorage: PurchaseSecureStorage {
            PurchaseSecureStorage(
                read: { account in
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    if let status = self.failReadsWithStatus {
                        throw PurchaseStorageError.keychain(status)
                    }
                    return self.entries[account]
                },
                write: { account, data in
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    if let status = self.failWritesWithStatus {
                        throw PurchaseStorageError.keychain(status)
                    }
                    self.entries[account] = data
                },
                delete: { account in
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    if let status = self.failDeletesWithStatus {
                        throw PurchaseStorageError.keychain(status)
                    }
                    self.entries.removeValue(forKey: account)
                }
            )
        }
    }

    private func makeAppTx(
        bundleID: String = OpenLoupeStoreConstants.expectedBundleID,
        environment: String = "Production",
        originalAppVersion: String = "1.0.7",
        originalPlatform: String? = "macOS",
        revocationDate: Date? = nil,
        originalPurchaseDate: Date = Date(timeIntervalSince1970: 1_797_000_000),
        signedDate: Date = Date(timeIntervalSince1970: 1_798_000_000),
        owner: String? = nil
    ) -> AppTransactionObservation {
        AppTransactionObservation(
            bundleID: bundleID,
            environment: environment,
            originalAppVersion: originalAppVersion,
            originalPurchaseDate: originalPurchaseDate,
            originalPlatform: originalPlatform,
            revocationDate: revocationDate,
            signedDate: signedDate,
            appTransactionID: owner
        )
    }

    private func makeTrialTx(
        id: String = "trial-1",
        originalID: String = "trial-orig-1",
        environment: String = "Production",
        originalPurchaseDate: Date,
        signedDate: Date? = nil,
        isRevoked: Bool = false,
        owner: String? = nil
    ) -> StoreTransactionObservation {
        StoreTransactionObservation(
            kind: .trial3Days,
            transactionID: id,
            originalTransactionID: originalID,
            environment: environment,
            purchaseDate: originalPurchaseDate,
            originalPurchaseDate: originalPurchaseDate,
            signedDate: signedDate ?? originalPurchaseDate,
            isRevoked: isRevoked,
            appTransactionID: owner
        )
    }

    private func makeLifetimeTx(
        id: String = "life-1",
        originalID: String = "life-orig-1",
        environment: String = "Production",
        purchaseDate: Date = Date(timeIntervalSince1970: 1_798_000_000),
        signedDate: Date? = nil,
        isRevoked: Bool = false,
        owner: String? = nil
    ) -> StoreTransactionObservation {
        StoreTransactionObservation(
            kind: .lifetime,
            transactionID: id,
            originalTransactionID: originalID,
            environment: environment,
            purchaseDate: purchaseDate,
            originalPurchaseDate: purchaseDate,
            signedDate: signedDate ?? purchaseDate,
            isRevoked: isRevoked,
            appTransactionID: owner
        )
    }

    // MARK: - 1. Semantic Version Parsing & Legacy Paid Buyer Grandfathering

    func testSemanticVersionStrictParsingAndOrdering() {
        XCTAssertEqual(OpenLoupeSemanticVersion.parse("1.0"), OpenLoupeSemanticVersion.parse("1.0.0"))
        XCTAssertEqual(OpenLoupeSemanticVersion.parse("1.1"), OpenLoupeSemanticVersion.parse("1.1.0"))
        XCTAssertTrue(OpenLoupeSemanticVersion.parse("1.0.2")! < OpenLoupeSemanticVersion.parse("1.1.0")!)
        XCTAssertTrue(OpenLoupeSemanticVersion.parse("1.0.7")! < OpenLoupeSemanticVersion.parse("1.1.0")!)
        XCTAssertTrue(OpenLoupeSemanticVersion.parse("1.0.7.1")! < OpenLoupeSemanticVersion.parse("1.1.0")!)
        XCTAssertFalse(OpenLoupeSemanticVersion.parse("1.1.0")! < OpenLoupeSemanticVersion.parse("1.1.0")!)
        XCTAssertFalse(OpenLoupeSemanticVersion.parse("1.10.0")! < OpenLoupeSemanticVersion.parse("1.2.0")!)
        // Historical iOS 1.0 build "2" parses as 2.0.0 >= 1.1.0
        XCTAssertFalse(OpenLoupeSemanticVersion.parse("2")! < OpenLoupeSemanticVersion.parse("1.1.0")!)

        // Malformed inputs fail closed (nil)
        XCTAssertNil(OpenLoupeSemanticVersion.parse(""))
        XCTAssertNil(OpenLoupeSemanticVersion.parse("1.0-beta"))
        XCTAssertNil(OpenLoupeSemanticVersion.parse(" 1.0.7"))
        XCTAssertNil(OpenLoupeSemanticVersion.parse("1..0"))
        XCTAssertNil(OpenLoupeSemanticVersion.parse("-1.0.0"))
        XCTAssertNil(OpenLoupeSemanticVersion.parse("1.0.a"))
        XCTAssertNil(OpenLoupeSemanticVersion.parse("١.٠.٧"))
    }

    func testAmbiguousMobileBuildNumbersNeverGrantLegacyMacAccess() {
        for platform: String? in [nil, "unknown", " ", "iOS", "iPadOS"] {
            for build in ["1", "2", "21"] {
                let tx = makeAppTx(originalAppVersion: build, originalPlatform: platform)
                XCTAssertEqual(LegacyPaidAppPolicy.evaluate(tx), .notEligible)
                XCTAssertEqual(LegacyPaidAppPolicy.evaluate(tx, cutoffDate: .distantFuture), .notEligible)
            }
        }
    }

    func testLegacyPaidAppGrandfatheringProtectsExistingBuyersAndBlocksSandboxAndIOS() {
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.0.2", originalPlatform: "macOS")),
            .eligible(originalVersion: "1.0.2")
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.0.7", originalPlatform: "macOS")),
            .eligible(originalVersion: "1.0.7")
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.0.7", originalPlatform: "unknown")),
            .eligible(originalVersion: "1.0.7")
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.0.7", originalPlatform: nil)),
            .eligible(originalVersion: "1.0.7")
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.1.0", originalPlatform: "macOS")),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.1", originalPlatform: "macOS")),
            .notEligible
        )

        // Optional cutoffDate covers paid 1.1.0 rollout buyers while still rejecting iOS & Sandbox
        let cutoff = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(
                makeAppTx(originalAppVersion: "1.1.0", originalPlatform: "macOS", originalPurchaseDate: cutoff.addingTimeInterval(-60)),
                cutoffDate: cutoff
            ),
            .eligible(originalVersion: "1.1.0")
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(
                makeAppTx(originalAppVersion: "1.1.0", originalPlatform: "macOS", originalPurchaseDate: cutoff.addingTimeInterval(60)),
                cutoffDate: cutoff
            ),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(
                makeAppTx(originalAppVersion: "2", originalPlatform: "iOS", originalPurchaseDate: cutoff.addingTimeInterval(-60)),
                cutoffDate: cutoff
            ),
            .notEligible
        )

        // Sandbox & Xcode ALWAYS return "1.0" -> MUST NEVER be grandfathered
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(environment: "Sandbox", originalAppVersion: "1.0", originalPlatform: "macOS")),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(environment: "Xcode", originalAppVersion: "1.0", originalPlatform: "macOS")),
            .notEligible
        )

        // Historical iOS 1.0 (build "2" AND/OR platform "iOS") -> double-blocked
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "2", originalPlatform: "iOS")),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.0", originalPlatform: "iOS")),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "2", originalPlatform: "unknown")),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(bundleID: "org.openloupe.OpenLoupe", originalAppVersion: "1.0.7")),
            .notEligible
        )
        XCTAssertEqual(
            LegacyPaidAppPolicy.evaluate(makeAppTx(originalAppVersion: "1.0.7", revocationDate: Date())),
            .revoked
        )
    }

    func testStaleUnrevokedAppTransactionCannotClearNewerLegacyRevocation() {
        let olderSigned = Date(timeIntervalSince1970: 1_799_000_000)
        let newerSigned = Date(timeIntervalSince1970: 1_800_000_000)
        let evenNewerSigned = Date(timeIntervalSince1970: 1_801_000_000)

        var record = InstallationPurchaseRecord()
        // Newer signed AppTransaction reports paid app was revoked
        record.merge(StoreEntitlementSnapshot(
            appTransaction: makeAppTx(originalAppVersion: "1.0.7", revocationDate: newerSigned, signedDate: newerSigned)
        ))
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true), .revoked)

        // Older stale unrevoked AppTransaction arrives -> MUST NOT clear revocation
        record.merge(StoreEntitlementSnapshot(
            appTransaction: makeAppTx(originalAppVersion: "1.0.7", revocationDate: nil, signedDate: olderSigned)
        ))
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true), .revoked)

        // Strictly newer re-signed unrevoked AppTransaction (e.g., genuine re-grant) restores access
        record.merge(StoreEntitlementSnapshot(
            appTransaction: makeAppTx(originalAppVersion: "1.0.7", revocationDate: nil, signedDate: evenNewerSigned)
        ))
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true),
            .lifetime(source: .legacyPaidApp)
        )
    }

    func testStaleLegacyRefundCannotUndoNewerGrant() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let grant = StoreEntitlementSnapshot(appTransaction: makeAppTx(signedDate: date))
        let older = date.addingTimeInterval(-60)
        let refund = StoreEntitlementSnapshot(appTransaction: makeAppTx(revocationDate: older, signedDate: older))
        var record = InstallationPurchaseRecord()
        record.merge(grant)
        record.merge(refund)
        XCTAssertTrue(record.hasActiveLegacyPaidGrant)
        XCTAssertFalse(record.trialBlockedByRefund)

        // At equal signing times a revocation must still win, in either order.
        record.merge(StoreEntitlementSnapshot(appTransaction: makeAppTx(revocationDate: older, signedDate: date)))
        record.merge(grant)
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true), .revoked)
    }

    func testTrialRevocationWinsAcrossStoreKitSourcesRegardlessOfOrder() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let active = makeTrialTx(originalPurchaseDate: start)
        let revoked = makeTrialTx(originalPurchaseDate: start, signedDate: start.addingTimeInterval(10), isRevoked: true)
        for transactions in [[active, revoked], [revoked, active]] {
            let snapshot = StoreEntitlementSnapshot(transactions: transactions).filtered(to: active.environment)
            var record = InstallationPurchaseRecord()
            record.merge(snapshot)
            let state = PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: start.addingTimeInterval(30))
            XCTAssertEqual(state, .trialExpired(endDate: nil))
            let anchor = try XCTUnwrap(TrialAnchorRecord.anchors(from: record, environment: active.environment).first)
            XCTAssertTrue(anchor.trialRevoked)
        }
    }

    // MARK: - 2. 72-Hour Trial Lifecycle, Clock Skew, Clamping & Clock Rollback Protection

    func testThreeDayTrialExact72HourBoundaryAndClockTampering() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let exactEnd = t0.addingTimeInterval(OpenLoupeStoreConstants.trialDuration)
        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [makeTrialTx(originalPurchaseDate: t0)]))

        // 1. Small clock skew behind Apple server (2 minutes) still allows active trial AND clamps display days to <= 3
        let slightlyBehind = t0.addingTimeInterval(-120)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: slightlyBehind),
            .trial(startDate: t0, endDate: exactEnd)
        )
        XCTAssertEqual(
            PurchaseAccessPolicy.clampedRemainingTrialDays(until: exactEnd, now: slightlyBehind),
            3
        )

        // 2. Deliberate clock rollback >5 min before Apple-signed start -> fail closed
        let rolledBackBeforeStart = t0.addingTimeInterval(-600)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: rolledBackBeforeStart),
            .trialExpired(endDate: exactEnd)
        )

        // 3. 1 second before 72h expiry -> still active
        let justBeforeEnd = exactEnd.addingTimeInterval(-1)
        record.observeClock(now: justBeforeEnd)
        let activeState = PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: justBeforeEnd)
        XCTAssertEqual(activeState, .trial(startDate: t0, endDate: exactEnd))
        XCTAssertTrue(activeState.hasFullAccess(at: justBeforeEnd))

        // 4. Rolling clock back 2 hours after reaching t0 + 71h59m59s -> fail closed
        let rolledBackMidTrial = justBeforeEnd.addingTimeInterval(-7200)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: rolledBackMidTrial),
            .trialExpired(endDate: exactEnd)
        )

        // 5. Exact 72h boundary -> expired and latched
        record.observeClock(now: exactEnd)
        XCTAssertTrue(record.trialExpiredObserved)
        let expiredState = PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: exactEnd)
        XCTAssertEqual(expiredState, .trialExpired(endDate: exactEnd))
        XCTAssertFalse(expiredState.hasFullAccess(at: exactEnd))

        // 6. Rolling clock back to t0 + 1h after expiry was observed -> STILL expired
        let backInsideWindow = t0.addingTimeInterval(3600)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: backInsideWindow),
            .trialExpired(endDate: exactEnd)
        )
    }

    func testReclaimingTrialTransactionPreservesEarliestOriginalPurchaseDate() {
        let originalClaim = Date(timeIntervalSince1970: 1_800_000_000)
        let fourDaysLater = originalClaim.addingTimeInterval(4 * 24 * 60 * 60)

        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(id: "t-2", originalID: "t-orig", originalPurchaseDate: originalClaim, signedDate: fourDaysLater)
        ]))
        record.observeClock(now: fourDaysLater)

        let state = PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: fourDaysLater)
        XCTAssertEqual(state, .trialExpired(endDate: originalClaim.addingTimeInterval(OpenLoupeStoreConstants.trialDuration)))
        XCTAssertFalse(state.hasFullAccess(at: fourDaysLater))
    }

    // MARK: - 3. Lifetime Purchase, Refund Tombstone & Re-Purchase Precedence

    func testRefundNeverFallsBackToTrialAndNewLifetimePurchaseRestoresAccess() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var record = InstallationPurchaseRecord()

        record.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(originalPurchaseDate: t0),
            makeLifetimeTx(id: "tx-1", originalID: "ord-1", purchaseDate: t0.addingTimeInterval(600))
        ]))
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: t0.addingTimeInterval(1200)),
            .lifetime(source: .lifetimePurchase)
        )

        record.merge(StoreEntitlementSnapshot(transactions: [
            makeLifetimeTx(id: "tx-1", originalID: "ord-1", purchaseDate: t0.addingTimeInterval(600), isRevoked: true)
        ]))
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: t0.addingTimeInterval(1800)),
            .revoked
        )

        record.merge(StoreEntitlementSnapshot(transactions: [
            makeLifetimeTx(id: "tx-1-old", originalID: "ord-1", purchaseDate: t0.addingTimeInterval(600), isRevoked: false)
        ]))
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: t0.addingTimeInterval(2400)),
            .revoked
        )

        record.merge(StoreEntitlementSnapshot(transactions: [
            makeLifetimeTx(id: "tx-2", originalID: "ord-2", purchaseDate: t0.addingTimeInterval(3600), isRevoked: false)
        ]))
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: t0.addingTimeInterval(4000)),
            .lifetime(source: .lifetimePurchase)
        )
    }

    func testVerifyingStateBeforeResolutionAndLockedAfterResolution() {
        let empty = InstallationPurchaseRecord()
        XCTAssertEqual(PurchaseAccessPolicy.state(record: empty, isAccessResolved: false), .verifying)
        XCTAssertFalse(PurchaseAccessPolicy.state(record: empty, isAccessResolved: false).hasFullAccess)
        XCTAssertEqual(PurchaseAccessPolicy.state(record: empty, isAccessResolved: true), .locked)
        XCTAssertFalse(PurchaseAccessPolicy.state(record: empty, isAccessResolved: true).hasFullAccess)
    }

    func testEmptyIAPQueriesMustWaitForVerifiedAppTransaction() {
        var record = InstallationPurchaseRecord()
        for snapshot in [StoreEntitlementSnapshot(), StoreEntitlementSnapshot(hasUnverifiedRelevantTransaction: true)] {
            record.merge(snapshot)
            let resolved = PurchaseAccessPolicy.canResolveAccess(record: record, appTransaction: snapshot.appTransaction, iapQueriesComplete: true)
            XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: resolved), .verifying)
        }
        XCTAssertFalse(PurchaseAccessPolicy.canResolveAccess(record: record, appTransaction: makeAppTx(bundleID: "other"), iapQueriesComplete: true))
        XCTAssertFalse(PurchaseAccessPolicy.canResolveAccess(record: record, appTransaction: makeAppTx(environment: "unknown"), iapQueriesComplete: true))
        for app in [makeAppTx(originalAppVersion: "1.1.0"), makeAppTx(environment: "Sandbox")] {
            let partial = PurchaseAccessPolicy.canResolveAccess(record: record, appTransaction: app, iapQueriesComplete: false)
            XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: partial), .verifying)
            let resolved = PurchaseAccessPolicy.canResolveAccess(record: record, appTransaction: app, iapQueriesComplete: true)
            XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: resolved), .locked)
        }
        record.merge(StoreEntitlementSnapshot(appTransaction: makeAppTx()))
        let offline = PurchaseAccessPolicy.canResolveAccess(record: record, appTransaction: nil, iapQueriesComplete: false)
        XCTAssertTrue(offline)
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: offline), .lifetime(source: .legacyPaidApp))
    }

    // MARK: - 4. Cross-Environment Snapshot Filtering & Order-Bound Trial Anchors

    func testCrossEnvironmentSnapshotFilteringRejectsSandboxIAPInProductionSession() {
        let mixed = StoreEntitlementSnapshot(
            transactions: [makeLifetimeTx(id: "sb-1", originalID: "sb-ord", environment: "Sandbox")],
            appTransaction: makeAppTx(environment: "Production", originalAppVersion: "1.1.0")
        )
        let resolved = mixed.resolvedEnvironment(preferred: nil)
        XCTAssertEqual(resolved, "Production")

        let filtered = mixed.filtered(to: resolved!)
        XCTAssertTrue(filtered.lifetimePurchases.isEmpty)
        XCTAssertEqual(filtered.appTransaction?.environment, "Production")

        var record = InstallationPurchaseRecord()
        record.merge(filtered)
        XCTAssertFalse(record.hasPermanentAccess)
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true), .locked)
    }

    func testOrderBoundTrialAnchorIsolatesDifferentSandboxAccountsOnSameMac() throws {
        let memory = InMemoryStorage()
        let anchorStore = TrialAnchorStore(storage: memory.secureStorage)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let tExpired = t0.addingTimeInterval(OpenLoupeStoreConstants.trialDuration + 60)

        // Sandbox Account #1 exhausts trial
        var acct1 = InstallationPurchaseRecord()
        acct1.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(id: "sb-t1", originalID: "acct1-trial", environment: "Sandbox", originalPurchaseDate: t0)
        ]))
        acct1.observeClock(now: tExpired)
        for anchor in TrialAnchorRecord.anchors(from: acct1, environment: "Sandbox") {
            try anchorStore.save(anchor)
        }

        // Sandbox Account #2 signs in on the SAME Mac with NO trial transaction yet -> stays .locked!
        var acct2 = InstallationPurchaseRecord()
        if let staleAcct1Anchor = try anchorStore.load(scope: "Sandbox", trialOriginalID: "acct1-trial") {
            acct2.mergeTrialAnchor(staleAcct1Anchor) // MUST be ignored because acct2 does not own acct1-trial!
        }
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: acct2, isAccessResolved: true, now: tExpired),
            .locked
        )

        // Sandbox Account #2 claims its OWN fresh 3-day trial -> active!
        acct2.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(id: "sb-t2", originalID: "acct2-trial", environment: "Sandbox", originalPurchaseDate: tExpired)
        ]))
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: acct2, isAccessResolved: true, now: tExpired.addingTimeInterval(60)),
            .trial(startDate: tExpired, endDate: tExpired.addingTimeInterval(OpenLoupeStoreConstants.trialDuration))
        )

        // Sandbox Account #1 wipes container and reinstalls -> StoreKit returns acct1-trial -> STILL expired even if clock rolled back!
        var acct1Reinstall = InstallationPurchaseRecord()
        acct1Reinstall.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(id: "sb-t1", originalID: "acct1-trial", environment: "Sandbox", originalPurchaseDate: t0)
        ]))
        let restoredAnchor = try XCTUnwrap(anchorStore.load(scope: "Sandbox", trialOriginalID: "acct1-trial"))
        acct1Reinstall.mergeTrialAnchor(restoredAnchor)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: acct1Reinstall, isAccessResolved: true, now: t0.addingTimeInterval(600)),
            .trialExpired(endDate: t0.addingTimeInterval(OpenLoupeStoreConstants.trialDuration))
        )
    }

    func testDistinctTrialOrdersOnOneInstallationKeepSeparateClocks() throws {
        let memory = InMemoryStorage()
        let anchors = TrialAnchorStore(storage: memory.secureStorage)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let next = start.addingTimeInterval(10 * 86_400)
        let trialA = makeTrialTx(id: "a", originalID: "A", environment: "Sandbox", originalPurchaseDate: start)
        let trialB = makeTrialTx(id: "b", originalID: "B", environment: "Sandbox", originalPurchaseDate: next)
        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [trialA]))
        record.observeClock(now: next)
        let stale = record
        for anchor in TrialAnchorRecord.anchors(from: record, environment: "Sandbox") { try anchors.save(anchor) }

        record.merge(StoreEntitlementSnapshot(transactions: [trialB]))
        record.merge(stale)
        record.observeClock(now: next.addingTimeInterval(60))
        let active = PurchaseAccessState.trial(startDate: next, endDate: next.addingTimeInterval(OpenLoupeStoreConstants.trialDuration))
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: next.addingTimeInterval(60)), active)
        for anchor in TrialAnchorRecord.anchors(from: record, environment: "Sandbox") { try anchors.save(anchor) }

        for trial in [trialA, trialB] {
            var reopened = InstallationPurchaseRecord()
            reopened.merge(StoreEntitlementSnapshot(transactions: [trial]))
            let anchor = try XCTUnwrap(anchors.load(scope: "Sandbox", trialOriginalID: trial.originalTransactionID))
            reopened.mergeTrialAnchor(anchor)
            XCTAssertEqual(anchor.trialStartDate, trial.originalPurchaseDate)
            let state = PurchaseAccessPolicy.state(record: reopened, isAccessResolved: true, now: trial.originalPurchaseDate.addingTimeInterval(60))
            XCTAssertEqual(state.hasFullAccess(at: trial.originalPurchaseDate.addingTimeInterval(60)), trial == trialB)
        }
    }

    func testNewOrderForSameVerifiedAccountDoesNotRestartTrial() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let later = start.addingTimeInterval(4 * 86_400)
        let first = makeTrialTx(originalID: "first", originalPurchaseDate: start, owner: "A")
        let second = makeTrialTx(originalID: "second", originalPurchaseDate: later, owner: "A")
        var old = InstallationPurchaseRecord()
        old.merge(StoreEntitlementSnapshot(transactions: [first]))
        old.observeClock(now: later)
        var live = old
        live.merge(StoreEntitlementSnapshot(transactions: [second]))
        var restored = InstallationPurchaseRecord()
        restored.merge(StoreEntitlementSnapshot(transactions: [second]))
        restored.merge(old)
        for record in [live, restored] {
            XCTAssertEqual(record.allTrialOriginalIDs, ["second"])
            XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: later),
                           .trialExpired(endDate: start.addingTimeInterval(OpenLoupeStoreConstants.trialDuration)))
        }
    }

    func testVerifiedAccountSwitchRetainsOnlyTheMatchingRefund() throws {
        let memory = InMemoryStorage()
        let store = try InstallationPurchaseStore(directory: tempDir, scope: "Production", storage: memory.secureStorage)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let trialA = makeTrialTx(originalID: "trialA", originalPurchaseDate: start, owner: "A")
        let refund = makeLifetimeTx(isRevoked: true, owner: "A")
        let trialB = makeTrialTx(originalID: "trialB", originalPurchaseDate: start, owner: "B")
        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [trialA, refund]))
        try store.save(record)
        record.merge(StoreEntitlementSnapshot(transactions: [trialB]))
        record.merge(try store.load(appTransactionID: record.appTransactionID))
        XCTAssertTrue(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: start).hasFullAccess(at: start))
        let anchorB = try XCTUnwrap(TrialAnchorRecord.anchors(from: record, environment: "Production").first)
        XCTAssertEqual(anchorB.trialOriginalTransactionID, "trialB")
        XCTAssertFalse(anchorB.blockedByRefund)
        try store.save(record)
        XCTAssertEqual(try store.load().appTransactionID, "B")

        // A stale grant for A cannot erase its previous refund after switching back.
        record.merge(StoreEntitlementSnapshot(transactions: [trialA, makeLifetimeTx(owner: "A")]))
        record.merge(try store.load(appTransactionID: record.appTransactionID))
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: start), .revoked)
        try store.save(record)
        XCTAssertEqual(try store.load(appTransactionID: "B").primaryTrialOriginalID, "trialB")
        XCTAssertNil(try store.load(appTransactionID: "C").primaryTrialOriginalID)
        memory.failReadsWithStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try store.save(record))
    }

    func testConflictingPurchaseResultsAndEmptyReceiptDoNotReplaceVerifiedAccess() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var verified = InstallationPurchaseRecord()
        verified.merge(StoreEntitlementSnapshot(transactions: [makeLifetimeTx(owner: "A")]))
        let trial = makeTrialTx(originalPurchaseDate: date, owner: "B")
        for mixed in [
            StoreEntitlementSnapshot(transactions: [trial, makeLifetimeTx(owner: "A")]),
            StoreEntitlementSnapshot(transactions: [trial], appTransaction: makeAppTx(owner: "A")),
            StoreEntitlementSnapshot(transactions: [trial, makeTrialTx(originalID: "another", originalPurchaseDate: date)])
        ] {
            XCTAssertTrue(mixed.hasConflictingOrders)
            var record = verified
            record.merge(mixed)
            XCTAssertEqual(record, verified)
        }
        var offline = verified
        offline.merge(StoreEntitlementSnapshot(appTransaction: makeAppTx(originalAppVersion: "1.1.0", owner: "B")))
        XCTAssertEqual(offline, verified)
    }

    func testCompleteFreeAccountRefreshIsolatesExpiredAndRefundedOwners() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(4 * 86400)
        let freeB = StoreEntitlementSnapshot(appTransaction: makeAppTx(originalAppVersion: "24", originalPlatform: "iOS", owner: "B"))
        for refund in [false, true] {
            let storage = InMemoryStorage()
            let store = try InstallationPurchaseStore(directory: tempDir, scope: "Production", storage: storage.secureStorage)
            let old = refund ? makeLifetimeTx(isRevoked: true, owner: "A") : makeTrialTx(originalPurchaseDate: start, owner: "A")
            var record = InstallationPurchaseRecord()
            record.merge(StoreEntitlementSnapshot(transactions: [old]))
            record.observeClock(now: now)
            let original = record
            try store.save(record)
            record.merge(freeB)
            XCTAssertEqual(record, original)
            var unverified = freeB
            unverified.hasUnverifiedRelevantTransaction = true
            record.merge(unverified, iapQueriesComplete: true)
            XCTAssertEqual(record, original)
            record.merge(freeB, iapQueriesComplete: true)
            record.merge(try store.load(appTransactionID: record.appTransactionID))
            XCTAssertEqual(record.appTransactionID, "B")
            XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now), .locked)
            try store.save(record)
            let cold = try store.load()
            XCTAssertEqual(cold.appTransactionID, "B")
            XCTAssertFalse(cold.hasAnyPersistedEvidence)
            XCTAssertNil(cold.scoped(to: "Sandbox").appTransactionID)
            record = cold
            record.merge(StoreEntitlementSnapshot(appTransaction: makeAppTx(originalAppVersion: "1.1.2", owner: "A")),
                         iapQueriesComplete: true)
            record.merge(try store.load(appTransactionID: record.appTransactionID))
            XCTAssertEqual(record, original.scoped(to: "Production"))
            XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now),
                           PurchaseAccessPolicy.state(record: original, isAccessResolved: true, now: now))
        }
    }

    func testOwnerlessRefundRequiresFullRefreshAndFollowsItsOriginalOrder() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = try InstallationPurchaseStore(directory: tempDir, scope: "Production",
                                                   storage: InMemoryStorage().secureStorage)
        let refund = makeLifetimeTx(isRevoked: true)
        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [refund]))
        let original = record
        try store.save(record, now: now)
        let appB = makeAppTx(originalAppVersion: "1.1.2", owner: "B")
        let trialB = makeTrialTx(originalID: "B-trial", originalPurchaseDate: now, owner: "B")
        let snapshot = StoreEntitlementSnapshot(transactions: [trialB], appTransaction: appB)
        record.merge(snapshot)
        XCTAssertEqual(record, original)
        var partial = snapshot
        partial.hasUnverifiedRelevantTransaction = true
        record.merge(partial, iapQueriesComplete: true)
        XCTAssertEqual(record, original)
        record.merge(snapshot, iapQueriesComplete: true)
        record.merge(try store.load(appTransactionID: "B", matching: record, now: now))
        XCTAssertTrue(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now).hasFullAccess(at: now))
        XCTAssertFalse(try XCTUnwrap(TrialAnchorRecord.anchors(from: record, environment: "Production").first).blockedByRefund)
        try store.save(record, now: now)
        let stale = StoreEntitlementSnapshot(transactions: [makeLifetimeTx(owner: "A")])
        record.merge(stale)
        record.merge(try store.load(appTransactionID: "A", matching: record, now: now))
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now), .revoked)
        XCTAssertEqual(try store.load(appTransactionID: "B").primaryTrialOriginalID, "B-trial")
    }

    func testOwnerlessTrialExpiresWhileClosedWithoutBlockingAnotherVerifiedAccount() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(4 * 86400)
        let store = try InstallationPurchaseStore(directory: tempDir, scope: "Production",
                                                   storage: InMemoryStorage().secureStorage)
        let freeB = StoreEntitlementSnapshot(appTransaction: makeAppTx(originalAppVersion: "1.1.2", owner: "B"))
        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [makeTrialTx(originalPurchaseDate: start)]))
        try store.save(record, now: start)
        record.merge(freeB, iapQueriesComplete: true)
        XCTAssertNil(record.appTransactionID)
        XCTAssertTrue(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: start).hasFullAccess(at: start))
        record = try store.load()
        record.observeClock(now: now)
        record.merge(freeB, iapQueriesComplete: true)
        record.merge(try store.load(appTransactionID: "B", matching: record, now: now))
        XCTAssertEqual(record.appTransactionID, "B")
        XCTAssertEqual(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now), .locked)
        try store.save(record, now: now)
        record.merge(StoreEntitlementSnapshot(transactions: [makeTrialTx(originalPurchaseDate: start, owner: "A")]))
        record.merge(try store.load(appTransactionID: "A", matching: record, now: start))
        XCTAssertTrue(record.trialExpiredObserved)
    }

    func testFreeAccountObservationDoesNotDiscardActiveAccess() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let freeB = StoreEntitlementSnapshot(appTransaction: makeAppTx(originalAppVersion: "1.1.2", owner: "B"))
        for snapshot in [
            StoreEntitlementSnapshot(transactions: [makeLifetimeTx(owner: "A")]),
            StoreEntitlementSnapshot(transactions: [makeTrialTx(originalPurchaseDate: start, owner: "A")]),
            StoreEntitlementSnapshot(appTransaction: makeAppTx(owner: "A"))
        ] {
            var record = InstallationPurchaseRecord()
            record.merge(snapshot)
            let original = record
            record.merge(freeB, iapQueriesComplete: true)
            XCTAssertEqual(record, original)
            XCTAssertTrue(PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: start).hasFullAccess(at: start))
        }
    }

    func testTrialAnchorPreservesPostRefundBlockAcrossMarkerLoss() throws {
        let memory = InMemoryStorage()
        let anchorStore = TrialAnchorStore(storage: memory.secureStorage)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // User starts trial, buys lifetime, then refunds lifetime while still inside 72h window
        var record = InstallationPurchaseRecord()
        record.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(id: "t1", originalID: "trial-orig-A", environment: "Production", originalPurchaseDate: t0),
            makeLifetimeTx(id: "l1", originalID: "life-orig-A", environment: "Production", purchaseDate: t0.addingTimeInterval(600), isRevoked: true)
        ]))
        for anchor in TrialAnchorRecord.anchors(from: record, environment: "Production") {
            try anchorStore.save(anchor)
        }

        // Installation marker is wiped; user only has trial transaction re-loaded -> anchor enforces blockedByRefund -> .revoked!
        var reopened = InstallationPurchaseRecord()
        reopened.merge(StoreEntitlementSnapshot(transactions: [
            makeTrialTx(id: "t1", originalID: "trial-orig-A", environment: "Production", originalPurchaseDate: t0)
        ]))
        let anchor = try XCTUnwrap(anchorStore.load(scope: "Production", trialOriginalID: "trial-orig-A"))
        XCTAssertTrue(anchor.blockedByRefund)
        reopened.mergeTrialAnchor(anchor)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: reopened, isAccessResolved: true, now: t0.addingTimeInterval(1200)),
            .revoked
        )
    }

    func testEnvironmentPartitioningBlocksSandboxLeakIntoProduction() throws {
        let memory = InMemoryStorage()
        let sandboxStore = try InstallationPurchaseStore(
            directory: tempDir,
            scope: "Sandbox",
            storage: memory.secureStorage,
            createIfMissing: true
        )
        var sandboxRecord = InstallationPurchaseRecord()
        sandboxRecord.merge(StoreEntitlementSnapshot(
            transactions: [makeLifetimeTx(id: "sb-1", originalID: "sb-ord-1", environment: "Sandbox")],
            appTransaction: makeAppTx(environment: "Sandbox", originalAppVersion: "1.0")
        ))
        try sandboxStore.save(sandboxRecord)

        let prodStore = try InstallationPurchaseStore(
            directory: tempDir,
            scope: "Production",
            storage: memory.secureStorage,
            createIfMissing: true
        )
        let loadedProd = try prodStore.load()
        XCTAssertFalse(loadedProd.hasPermanentAccess)
        XCTAssertTrue(loadedProd.lifetimeOrders.isEmpty)
        XCTAssertNil(loadedProd.legacyPaidGrantVersion)

        let leaked = sandboxRecord.scoped(to: "Production")
        XCTAssertFalse(leaked.hasPermanentAccess)
    }

    func testInstallationStoreInvalidationRemovesMarkerAndKeychainOnRefundWriteFailure() throws {
        let memory = InMemoryStorage()
        let store = try InstallationPurchaseStore(
            directory: tempDir,
            scope: "Production",
            storage: memory.secureStorage,
            createIfMissing: true
        )
        var granted = InstallationPurchaseRecord()
        granted.merge(StoreEntitlementSnapshot(transactions: [makeLifetimeTx(environment: "Production")]))
        try store.save(granted)
        XCTAssertTrue(try store.load().hasActiveLifetimePurchase)

        memory.failDeletesWithStatus = errSecInteractionNotAllowed
        store.invalidate()
        XCTAssertFalse(InstallationPurchaseStore.hasRecoverableInstallation(in: tempDir))

        let reopened = try InstallationPurchaseStore.openStore(
            directory: tempDir,
            storage: memory.secureStorage,
            receiptURL: nil,
            environment: nil,
            createIfMissing: false,
            isDebugBuild: false
        )
        XCTAssertNil(reopened)
    }

    func testTrialAnchorStoreRefusesToOverwriteOnTransientKeychainReadError() throws {
        let memory = InMemoryStorage()
        let anchorStore = TrialAnchorStore(storage: memory.secureStorage)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try anchorStore.save(TrialAnchorRecord(
            environment: "Production",
            trialOriginalTransactionID: "trial-orig-1",
            trialStartDate: t0,
            highWaterDate: t0.addingTimeInterval(300_000),
            expiredObserved: true
        ))

        memory.failReadsWithStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try anchorStore.save(TrialAnchorRecord(
            environment: "Production",
            trialOriginalTransactionID: "trial-orig-1",
            trialStartDate: t0,
            highWaterDate: t0,
            expiredObserved: false
        )))

        memory.failReadsWithStatus = nil
        let preserved = try XCTUnwrap(anchorStore.load(scope: "Production", trialOriginalID: "trial-orig-1"))
        XCTAssertTrue(preserved.expiredObserved)
    }

    func testTrialExpirySleepNanosecondsBoundsAndHandlesPastOrInfinite() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(
            PurchaseAccessPolicy.trialExpirySleepNanoseconds(until: now.addingTimeInterval(-10), now: now),
            0
        )
        XCTAssertEqual(
            PurchaseAccessPolicy.trialExpirySleepNanoseconds(until: now.addingTimeInterval(3600), now: now),
            3_600_000_000_000
        )
        XCTAssertEqual(
            PurchaseAccessPolicy.trialExpirySleepNanoseconds(until: now.addingTimeInterval(3 * 24 * 3600), now: now),
            UInt64(OpenLoupeStoreConstants.maximumTrialExpirySleep * 1_000_000_000)
        )
    }

    func testPurchaseRefreshGenerationGateRejectsLatePriorAccountSnapshotAfterNewPurchase() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredStart = now.addingTimeInterval(-4 * 24 * 3600)
        var gate = PurchaseRefreshGenerationGate()
        var record = InstallationPurchaseRecord()

        // 1. Pre-purchase refresh starts for Account A (expired trial)
        let prePurchaseGen = gate.beginNextGeneration()
        let lateAccountASnapshot = StoreEntitlementSnapshot(
            transactions: [
                StoreTransactionObservation(
                    kind: .trial3Days,
                    transactionID: "tx-trial-a",
                    originalTransactionID: "orig-trial-a",
                    environment: "Production",
                    purchaseDate: expiredStart,
                    originalPurchaseDate: expiredStart,
                    signedDate: now.addingTimeInterval(-30),
                    isRevoked: false,
                    appTransactionID: "acct-A"
                )
            ],
            appTransaction: AppTransactionObservation(
                bundleID: OpenLoupeStoreConstants.expectedBundleID,
                environment: "Production",
                originalAppVersion: "1.1.2",
                originalPurchaseDate: expiredStart,
                originalPlatform: "iOS",
                revocationDate: nil,
                signedDate: now.addingTimeInterval(-30),
                appTransactionID: "acct-A"
            )
        )

        // 2. Account B completes lifetime purchase: PurchaseManager invalidates in-flight refresh and accepts purchase
        gate.invalidateInFlight()
        let accountBLifetime = StoreEntitlementSnapshot(
            transactions: [
                StoreTransactionObservation(
                    kind: .lifetime,
                    transactionID: "tx-life-b",
                    originalTransactionID: "orig-life-b",
                    environment: "Production",
                    purchaseDate: now,
                    originalPurchaseDate: now,
                    signedDate: now,
                    isRevoked: false,
                    appTransactionID: "acct-B"
                )
            ]
        )
        record.merge(accountBLifetime)
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now),
            .lifetime(source: .lifetimePurchase)
        )

        // 3. Stale Account A refresh completes late -> generation gate MUST reject it before merge!
        XCTAssertFalse(gate.shouldAccept(generation: prePurchaseGen))
        if gate.shouldAccept(generation: prePurchaseGen) {
            record.merge(lateAccountASnapshot, iapQueriesComplete: true)
        }
        XCTAssertEqual(record.appTransactionID, "acct-B")
        XCTAssertEqual(
            PurchaseAccessPolicy.state(record: record, isAccessResolved: true, now: now),
            .lifetime(source: .lifetimePurchase)
        )

        // 4. Subsequent forced refresh generation is accepted cleanly
        let freshGen = gate.beginNextGeneration()
        XCTAssertTrue(gate.shouldAccept(generation: freshGen))
    }
}

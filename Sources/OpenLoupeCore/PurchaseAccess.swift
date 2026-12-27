import Foundation
import Security

/// Canonical StoreKit product identifiers and policy constants for the Mac App Store channel.
/// This file intentionally has zero `StoreKit` imports so all policy, semantic version parsing,
/// trial expiration, legacy paid-buyer grandfathering, and Keychain envelope invariants are
/// deterministically unit-tested via `swift test` without requiring Apple signing.
public enum OpenLoupeStoreConstants {
    public static let expectedBundleID = "com.siweili.product0002"
    public static let trialProductID = "com.siweili.product0002.trial3days"
    public static let lifetimeProductID = "com.siweili.product0002.lifetime"
    public static let supportedEnvironments: Set<String> = ["Production", "Sandbox", "Xcode"]
    public static let trialDuration: TimeInterval = 3 * 24 * 60 * 60
    public static let clockSkewTolerance: TimeInterval = 5 * 60
    public static let freemiumCutoffVersion = OpenLoupeSemanticVersion(major: 1, minor: 1, patch: 0)
    /// Optional rollout cutoff date if `1.1.0` is ever distributed while still paid before switching to Free.
    /// Kept `nil` when using the recommended MANUAL release sequence (switch store price to Free first, then release `1.1.0`).
    public static let freemiumCutoffDate: Date? = nil
    public static let maximumTrialExpirySleep: TimeInterval = 24 * 60 * 60
}

// MARK: - Strict Semantic Version Parsing (For macOS Original App Version Grandfathering)

public struct OpenLoupeSemanticVersion: Equatable, Comparable, Sendable {
    public let components: [Int]

    public init(major: Int, minor: Int = 0, patch: Int = 0) {
        self.components = [max(0, major), max(0, minor), max(0, patch)]
    }

    public init?(components: [Int]) {
        guard !components.isEmpty, components.allSatisfy({ $0 >= 0 }) else { return nil }
        self.components = components
    }

    /// Strictly parses dot-separated non-negative ASCII integer segments (e.g., `"1.0"`, `"1.0.7"`, `"1.1.0"`).
    /// Malformed values (empty, whitespace, suffixes, negative numbers, non-ASCII digits) return `nil` (fail-closed).
    public static func parse(_ raw: String) -> OpenLoupeSemanticVersion? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty else { return nil }
            guard part.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
                return nil
            }
            guard let value = Int(part), value >= 0 else { return nil }
            nums.append(value)
        }
        return OpenLoupeSemanticVersion(components: nums)
    }

    public static func == (lhs: OpenLoupeSemanticVersion, rhs: OpenLoupeSemanticVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for idx in 0..<count {
            let a = idx < lhs.components.count ? lhs.components[idx] : 0
            let b = idx < rhs.components.count ? rhs.components[idx] : 0
            if a != b { return false }
        }
        return true
    }

    public static func < (lhs: OpenLoupeSemanticVersion, rhs: OpenLoupeSemanticVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for idx in 0..<count {
            let a = idx < lhs.components.count ? lhs.components[idx] : 0
            let b = idx < rhs.components.count ? rhs.components[idx] : 0
            if a != b { return a < b }
        }
        return false
    }
}

// MARK: - Access State & Verified Store Observations

public enum LifetimeAccessSource: String, Codable, Equatable, Sendable {
    case lifetimePurchase
    case legacyPaidApp
}

public enum PurchaseAccessState: Equatable, Sendable {
    case verifying
    case locked
    case trial(startDate: Date, endDate: Date)
    case trialExpired(endDate: Date?)
    case revoked
    case lifetime(source: LifetimeAccessSource)

    public var hasFullAccess: Bool {
        hasFullAccess(at: Date())
    }

    public func hasFullAccess(at date: Date) -> Bool {
        switch self {
        case .lifetime:
            return true
        case .trial(_, let endDate):
            return date < endDate
        case .verifying, .locked, .trialExpired, .revoked:
            return false
        }
    }

    public var isLifetime: Bool {
        if case .lifetime = self { return true }
        return false
    }
}

public struct AppTransactionObservation: Codable, Equatable, Sendable {
    public let appTransactionID: String?
    public let bundleID: String
    public let environment: String
    public let originalAppVersion: String
    public let originalPurchaseDate: Date
    public let originalPlatform: String?
    public let revocationDate: Date?
    public let signedDate: Date

    public init(
        bundleID: String,
        environment: String,
        originalAppVersion: String,
        originalPurchaseDate: Date,
        originalPlatform: String?,
        revocationDate: Date?,
        signedDate: Date,
        appTransactionID: String? = nil
    ) {
        self.appTransactionID = appTransactionID
        self.bundleID = bundleID
        self.environment = environment
        self.originalAppVersion = originalAppVersion
        self.originalPurchaseDate = originalPurchaseDate
        self.originalPlatform = originalPlatform
        self.revocationDate = revocationDate
        self.signedDate = signedDate
    }
}

public enum LegacyPaidAppEvaluation: Equatable, Sendable {
    case eligible(originalVersion: String)
    case revoked
    case notEligible
}

/// Evaluates whether a StoreKit-verified `AppTransaction` qualifies as a grandfathered paid-up-front
/// macOS buyer (`1.0.2` / `1.0.7`, i.e., `< 1.1.0`, or optional `originalPurchaseDate < cutoffDate`).
///
/// Safety invariants:
/// - Production only: Sandbox and Xcode environments always return `"1.0"` and must NEVER be grandfathered,
///   ensuring App Review and TestFlight testers experience the 3-day trial and lifetime purchase flow.
/// - Platform guard: explicit non-macOS `originalPlatform` values (e.g., historical `iOS` downloads) are excluded.
/// - Semantic version guard: strict numeric comparison `< 1.1.0` excludes `1.1.0+` AND excludes historical iOS
///   build `"2"` (`2.0.0 >= 1.1.0`). Malformed versions fail closed.
/// - Revocation guard: respects `AppTransaction.revocationDate`.
public enum LegacyPaidAppPolicy {
    public static func evaluate(
        _ observation: AppTransactionObservation,
        expectedBundleID: String = OpenLoupeStoreConstants.expectedBundleID,
        cutoffVersion: OpenLoupeSemanticVersion = OpenLoupeStoreConstants.freemiumCutoffVersion,
        cutoffDate: Date? = OpenLoupeStoreConstants.freemiumCutoffDate
    ) -> LegacyPaidAppEvaluation {
        guard observation.bundleID == expectedBundleID,
              observation.environment == "Production" else {
            return .notEligible
        }

        if let platform = observation.originalPlatform?.trimmingCharacters(in: .whitespacesAndNewlines),
           !platform.isEmpty,
           platform.caseInsensitiveCompare("unknown") != .orderedSame {
            guard platform.caseInsensitiveCompare("macOS") == .orderedSame else {
                return .notEligible
            }
        } else if !observation.originalAppVersion.contains(".") {
            // A bare iOS build number, including "1", is not evidence of a paid Mac version.
            return .notEligible
        }

        let versionMatches: Bool
        if let parsedVersion = OpenLoupeSemanticVersion.parse(observation.originalAppVersion) {
            versionMatches = parsedVersion < cutoffVersion
        } else {
            return .notEligible
        }

        let dateMatches: Bool
        if let cutoffDate,
           observation.originalPurchaseDate.timeIntervalSince1970.isFinite,
           observation.originalPurchaseDate.timeIntervalSince1970 > 0 {
            dateMatches = observation.originalPurchaseDate < cutoffDate
        } else {
            dateMatches = false
        }

        guard versionMatches || dateMatches else {
            return .notEligible
        }

        if observation.revocationDate != nil {
            return .revoked
        }
        return .eligible(originalVersion: observation.originalAppVersion)
    }
}

public enum StoreTransactionKind: String, Codable, Equatable, Sendable {
    case trial3Days
    case lifetime
}

/// Populated exclusively from StoreKit `VerificationResult.verified(Transaction)`.
/// An empty snapshot never represents a refund.
public struct StoreTransactionObservation: Codable, Equatable, Sendable {
    public let appTransactionID: String?
    public let kind: StoreTransactionKind
    public let transactionID: String
    public let originalTransactionID: String
    public let environment: String
    public let purchaseDate: Date
    public let originalPurchaseDate: Date
    public let signedDate: Date
    public let isRevoked: Bool

    public var key: String { "\(kind.rawValue):\(environment):\(transactionID)" }

    public init(
        kind: StoreTransactionKind,
        transactionID: String,
        originalTransactionID: String,
        environment: String,
        purchaseDate: Date,
        originalPurchaseDate: Date,
        signedDate: Date,
        isRevoked: Bool,
        appTransactionID: String? = nil
    ) {
        self.appTransactionID = appTransactionID
        self.kind = kind
        self.transactionID = transactionID
        self.originalTransactionID = originalTransactionID
        self.environment = environment
        self.purchaseDate = purchaseDate
        self.originalPurchaseDate = originalPurchaseDate
        self.signedDate = signedDate
        self.isRevoked = isRevoked
    }
}

public struct StoreEntitlementSnapshot: Equatable, Sendable {
    public var lifetimePurchases: [StoreTransactionObservation]
    public var lifetimeRevocations: [StoreTransactionObservation]
    public var trialTransactions: [StoreTransactionObservation]
    public var appTransaction: AppTransactionObservation?
    /// Feedback only: unverified transactions NEVER enter persisted ownership records.
    public var hasUnverifiedRelevantTransaction: Bool

    public init(
        transactions: [StoreTransactionObservation] = [],
        appTransaction: AppTransactionObservation? = nil,
        hasUnverifiedRelevantTransaction: Bool = false
    ) {
        let lifetimeAll = transactions.filter { $0.kind == .lifetime }
        let revocations = lifetimeAll.filter(\.isRevoked)
        var seenLifetime = Set<String>()
        let activeLifetime = lifetimeAll.filter { obs in
            guard !obs.isRevoked,
                  !revocations.contains(where: {
                      $0.environment == obs.environment
                          && ($0.transactionID == obs.transactionID
                              || $0.originalTransactionID == obs.originalTransactionID)
                  }) else {
                return false
            }
            return seenLifetime.insert(obs.key).inserted
        }

        self.lifetimePurchases = activeLifetime
        self.lifetimeRevocations = revocations
        // currentEntitlements and latest can report different revisions of one order.
        // Let merge reconcile both dates and revocations before deduplicating by order.
        self.trialTransactions = transactions.filter { $0.kind == .trial3Days }
        self.appTransaction = appTransaction
        self.hasUnverifiedRelevantTransaction = hasUnverifiedRelevantTransaction
    }

    public var hasAnyVerifiedEvidence: Bool {
        !lifetimePurchases.isEmpty
            || !lifetimeRevocations.isEmpty
            || !trialTransactions.isEmpty
            || appTransaction != nil
    }

    /// StoreKit queries can straddle an account change. Retry instead of
    /// combining observations from different owners or original trial orders.
    public var hasConflictingOrders: Bool {
        let purchases = lifetimePurchases + lifetimeRevocations + trialTransactions
        var owners = Set(purchases.compactMap(\.appTransactionID).filter { !$0.isEmpty })
        if let id = appTransaction?.appTransactionID, !id.isEmpty { owners.insert(id) }
        return owners.count > 1 || Set(trialTransactions.map(\.originalTransactionID)).count > 1
    }

    /// A free app download alone must not replace the offline purchase cache.
    /// Empty identifiers are possible on older StoreKit receipts.
    fileprivate var purchaseAccountID: String? {
        let purchases = lifetimePurchases + lifetimeRevocations + trialTransactions
        let owners = Set(purchases.compactMap(\.appTransactionID).filter { !$0.isEmpty })
        if owners.count == 1 { return owners.first }
        guard owners.isEmpty, let appTransaction,
              !purchases.isEmpty || LegacyPaidAppPolicy.evaluate(appTransaction) != .notEligible,
              let id = appTransaction.appTransactionID, !id.isEmpty else { return nil }
        return id
    }

    /// Resolves the authoritative environment for this snapshot.
    /// Verified `AppTransaction.environment` takes precedence so a stray Sandbox/Xcode transaction
    /// can never hijack a Production session. If `AppTransaction` is absent, accepts a transaction
    /// environment only when all verified transactions unanimously agree on one supported environment.
    public func resolvedEnvironment(preferred: String? = nil) -> String? {
        if let appEnv = appTransaction?.environment,
           OpenLoupeStoreConstants.supportedEnvironments.contains(appEnv) {
            return appEnv
        }
        if let preferred, OpenLoupeStoreConstants.supportedEnvironments.contains(preferred) {
            return preferred
        }
        let txEnvs = Set(
            (lifetimeRevocations + lifetimePurchases + trialTransactions)
                .map(\.environment)
                .filter { OpenLoupeStoreConstants.supportedEnvironments.contains($0) }
        )
        return txEnvs.count == 1 ? txEnvs.first : nil
    }

    /// Returns a copy keeping ONLY verified observations matching `environment`.
    public func filtered(to environment: String) -> StoreEntitlementSnapshot {
        let matchingTransactions = (lifetimePurchases + lifetimeRevocations + trialTransactions)
            .filter { $0.environment == environment }
        let matchingApp = (appTransaction?.environment == environment) ? appTransaction : nil
        return StoreEntitlementSnapshot(
            transactions: matchingTransactions,
            appTransaction: matchingApp,
            hasUnverifiedRelevantTransaction: hasUnverifiedRelevantTransaction
        )
    }
}

// MARK: - Persisted Entitlement & Trial Records

public struct InstallationPurchaseRecord: Codable, Equatable, Sendable {
    public private(set) var appTransactionID: String?
    // Empty accounts have no order whose environment can scope the owner.
    private var freeAccountEnvironment: String?
    public struct Order: Codable, Hashable, Sendable {
        public let originalID: String
        public let environment: String

        public init(originalID: String, environment: String) {
            self.originalID = originalID
            self.environment = environment
        }
    }

    public var lifetimeOrders: Set<Order> = []
    public var revokedLifetimeOrders: Set<Order> = []
    public var legacyPaidGrantVersion: String?
    public var legacyPaidRevoked: Bool = false
    public var legacyPaidLastSignedDate: Date?

    public var trialOrders: Set<Order> = []
    public var revokedTrialOrders: Set<Order> = []
    public var trialEnvironment: String?
    public var trialStartDate: Date?
    public var trialHighWaterDate: Date?
    public var trialExpiredObserved: Bool = false
    /// Latched when a refund occurs so loading a standalone trial anchor cannot fall back to remaining trial.
    public var trialBlockedByRefund: Bool = false

    public init(
        lifetimeOrders: Set<Order> = [],
        revokedLifetimeOrders: Set<Order> = [],
        legacyPaidGrantVersion: String? = nil,
        legacyPaidRevoked: Bool = false,
        legacyPaidLastSignedDate: Date? = nil,
        trialOrders: Set<Order> = [],
        revokedTrialOrders: Set<Order> = [],
        trialEnvironment: String? = nil,
        trialStartDate: Date? = nil,
        trialHighWaterDate: Date? = nil,
        trialExpiredObserved: Bool = false,
        trialBlockedByRefund: Bool = false,
        appTransactionID: String? = nil
    ) {
        self.appTransactionID = appTransactionID
        self.lifetimeOrders = lifetimeOrders
        self.revokedLifetimeOrders = revokedLifetimeOrders
        self.legacyPaidGrantVersion = legacyPaidGrantVersion
        self.legacyPaidRevoked = legacyPaidRevoked
        self.legacyPaidLastSignedDate = legacyPaidLastSignedDate
        self.trialOrders = trialOrders
        self.revokedTrialOrders = revokedTrialOrders
        self.trialEnvironment = trialEnvironment
        self.trialStartDate = trialStartDate
        self.trialHighWaterDate = trialHighWaterDate
        self.trialExpiredObserved = trialExpiredObserved
        self.trialBlockedByRefund = trialBlockedByRefund
    }

    public var hasActiveLifetimePurchase: Bool {
        !lifetimeOrders.subtracting(revokedLifetimeOrders).isEmpty
    }

    public var hasActiveLegacyPaidGrant: Bool {
        legacyPaidGrantVersion != nil && !legacyPaidRevoked
    }

    public var hasPermanentAccess: Bool {
        hasActiveLifetimePurchase || hasActiveLegacyPaidGrant
    }

    public var hasConfirmedRevocation: Bool {
        !revokedLifetimeOrders.isEmpty || legacyPaidRevoked || trialBlockedByRefund
    }

    public var hasAnyPersistedEvidence: Bool {
        !lifetimeOrders.isEmpty
            || !revokedLifetimeOrders.isEmpty
            || legacyPaidGrantVersion != nil
            || legacyPaidRevoked
            || !trialOrders.isEmpty
            || !revokedTrialOrders.isEmpty
            || trialStartDate != nil
            || trialExpiredObserved
            || trialBlockedByRefund
    }

    public var primaryTrialOriginalID: String? {
        trialOrders.map(\.originalID).sorted().first
            ?? revokedTrialOrders.map(\.originalID).sorted().first
    }

    public var allTrialOriginalIDs: [String] {
        Array(Set(trialOrders.map(\.originalID) + revokedTrialOrders.map(\.originalID))).sorted()
    }

    fileprivate var isInactive: Bool {
        !hasPermanentAccess && (hasConfirmedRevocation || trialExpiredObserved ||
            (!revokedTrialOrders.isEmpty && trialOrders.isEmpty))
    }

    private var knownOrders: Set<Order> {
        lifetimeOrders.union(revokedLifetimeOrders).union(trialOrders).union(revokedTrialOrders)
    }

    fileprivate func matchesLegacyRecord(_ old: Self) -> Bool {
        !knownOrders.isDisjoint(with: old.knownOrders) ||
            (legacyPaidLastSignedDate != nil && old.legacyPaidLastSignedDate != nil)
    }

    public mutating func merge(
        _ snapshot: StoreEntitlementSnapshot,
        iapQueriesComplete: Bool = false,
        expectedBundleID: String = OpenLoupeStoreConstants.expectedBundleID,
        cutoffVersion: OpenLoupeSemanticVersion = OpenLoupeStoreConstants.freemiumCutoffVersion,
        cutoffDate: Date? = OpenLoupeStoreConstants.freemiumCutoffDate
    ) {
        guard !snapshot.hasConflictingOrders else { return }
        let incomingAccount = snapshot.purchaseAccountID
        let verifiedOwner: String? = {
            guard iapQueriesComplete, !snapshot.hasUnverifiedRelevantTransaction,
                  let app = snapshot.appTransaction, app.bundleID == expectedBundleID,
                  OpenLoupeStoreConstants.supportedEnvironments.contains(app.environment),
                  let id = app.appTransactionID, !id.isEmpty else { return nil }
            return id
        }()
        // A verified free download can select an empty account only after a
        // complete refresh. Never discard a paid grant or a live offline trial.
        if incomingAccount == nil, let owner = verifiedOwner, let app = snapshot.appTransaction,
           appTransactionID != owner, isInactive || (appTransactionID != nil && !hasAnyPersistedEvidence) {
            self = Self(appTransactionID: owner)
            freeAccountEnvironment = app.environment
            return
        }
        let sameAccount = appTransactionID != nil && appTransactionID == incomingAccount
        if let owner = incomingAccount {
            if let existing = appTransactionID, existing != owner {
                self = Self()
            } else if appTransactionID == nil, isInactive {
                // Version 1.1.0 cached orders without an owner. A verified new
                // order must not inherit an unrelated trial clock or refund.
                let orders = snapshot.lifetimePurchases + snapshot.lifetimeRevocations + snapshot.trialTransactions
                let known = knownOrders
                let matchingLegacy = legacyPaidRevoked && snapshot.appTransaction.map {
                    LegacyPaidAppPolicy.evaluate($0, expectedBundleID: expectedBundleID,
                                                 cutoffVersion: cutoffVersion, cutoffDate: cutoffDate) != .notEligible
                } == true
                if !matchingLegacy, !orders.isEmpty, !orders.contains(where: {
                    known.contains(Order(originalID: $0.originalTransactionID, environment: $0.environment))
                }) {
                    guard owner == verifiedOwner,
                          orders.allSatisfy({ !$0.originalTransactionID.isEmpty && $0.environment == snapshot.appTransaction?.environment })
                    else { return }
                    self = Self()
                }
            }
            appTransactionID = owner
            freeAccountEnvironment = nil
        } else if let owner = appTransactionID, let other = snapshot.appTransaction?.appTransactionID,
                  !other.isEmpty, owner != other {
            return
        }

        // Older receipts may only identify an order. Share a clock across
        // distinct orders only if StoreKit verified the same account for both.
        let previousOrders = trialOrders.union(revokedTrialOrders)
        if let trial = snapshot.trialTransactions.first, !trial.originalTransactionID.isEmpty,
           OpenLoupeStoreConstants.supportedEnvironments.contains(trial.environment), !previousOrders.isEmpty {
            let order = Order(originalID: trial.originalTransactionID, environment: trial.environment)
            if previousOrders != [order] {
                if sameAccount {
                    trialExpiredObserved = trialExpiredObserved || !revokedTrialOrders.isEmpty
                } else {
                    trialStartDate = nil
                    trialHighWaterDate = nil
                    trialExpiredObserved = false
                    trialBlockedByRefund = !revokedLifetimeOrders.isEmpty || legacyPaidRevoked
                }
                trialOrders.removeAll()
                revokedTrialOrders.formIntersection([order])
            }
        }
        for rev in snapshot.lifetimeRevocations {
            guard !rev.originalTransactionID.isEmpty,
                  OpenLoupeStoreConstants.supportedEnvironments.contains(rev.environment) else { continue }
            revokedLifetimeOrders.insert(.init(originalID: rev.originalTransactionID, environment: rev.environment))
            trialBlockedByRefund = true
            advanceHighWater(with: rev.signedDate)
        }
        for purchase in snapshot.lifetimePurchases where !purchase.isRevoked {
            guard !purchase.originalTransactionID.isEmpty,
                  OpenLoupeStoreConstants.supportedEnvironments.contains(purchase.environment) else { continue }
            lifetimeOrders.insert(.init(originalID: purchase.originalTransactionID, environment: purchase.environment))
            advanceHighWater(with: purchase.signedDate)
        }
        lifetimeOrders.subtract(revokedLifetimeOrders)

        for trial in snapshot.trialTransactions {
            guard !trial.originalTransactionID.isEmpty,
                  OpenLoupeStoreConstants.supportedEnvironments.contains(trial.environment) else { continue }
            let order = Order(originalID: trial.originalTransactionID, environment: trial.environment)
            trialEnvironment = trial.environment
            if trial.isRevoked {
                revokedTrialOrders.insert(order)
            } else {
                trialOrders.insert(order)
            }
            let candidateStart = trial.originalPurchaseDate
            if candidateStart.timeIntervalSince1970.isFinite && candidateStart.timeIntervalSince1970 > 0 {
                if let existing = trialStartDate {
                    trialStartDate = min(existing, candidateStart)
                } else {
                    trialStartDate = candidateStart
                }
            }
            advanceHighWater(with: trial.originalPurchaseDate)
            advanceHighWater(with: trial.signedDate)
        }
        trialOrders.subtract(revokedTrialOrders)

        if let appTx = snapshot.appTransaction {
            if !trialOrders.isEmpty || trialStartDate != nil {
                advanceHighWater(with: appTx.signedDate)
            }
            switch LegacyPaidAppPolicy.evaluate(
                appTx,
                expectedBundleID: expectedBundleID,
                cutoffVersion: cutoffVersion,
                cutoffDate: cutoffDate
            ) {
            case .eligible(let version):
                // Never allow a stale/older unrevoked AppTransaction to clear a newer revocation tombstone.
                if legacyPaidRevoked {
                    if let lastSigned = legacyPaidLastSignedDate, appTx.signedDate > lastSigned {
                        legacyPaidGrantVersion = version
                        legacyPaidRevoked = false
                        legacyPaidLastSignedDate = appTx.signedDate
                    }
                } else {
                    legacyPaidGrantVersion = version
                    if let lastSigned = legacyPaidLastSignedDate {
                        legacyPaidLastSignedDate = max(lastSigned, appTx.signedDate)
                    } else {
                        legacyPaidLastSignedDate = appTx.signedDate
                    }
                }
            case .revoked:
                // A slower refresh may deliver a refund signed before a verified re-grant.
                if let lastSigned = legacyPaidLastSignedDate, appTx.signedDate < lastSigned { break }
                legacyPaidGrantVersion = nil
                legacyPaidRevoked = true
                trialBlockedByRefund = true
                legacyPaidLastSignedDate = appTx.signedDate
            case .notEligible:
                break
            }
        }
    }

    public mutating func merge(_ other: Self) {
        if let current = appTransactionID, let saved = other.appTransactionID, current != saved { return }
        if appTransactionID != nil, other.appTransactionID == nil, other.isInactive, !matchesLegacyRecord(other) { return }
        let sameAccount = appTransactionID != nil && appTransactionID == other.appTransactionID
        appTransactionID = appTransactionID ?? other.appTransactionID
        if other.hasAnyPersistedEvidence {
            freeAccountEnvironment = nil
        } else if !hasAnyPersistedEvidence {
            freeAccountEnvironment = freeAccountEnvironment ?? other.freeAccountEnvironment
        }
        lifetimeOrders.formUnion(other.lifetimeOrders)
        revokedLifetimeOrders.formUnion(other.revokedLifetimeOrders)
        lifetimeOrders.subtract(revokedLifetimeOrders)

        // Reconcile legacy grant/revocation using signedDate ordering when available.
        let otherIsNewer: Bool
        switch (legacyPaidLastSignedDate, other.legacyPaidLastSignedDate) {
        case (.some(let mine), .some(let theirs)):
            otherIsNewer = theirs > mine
        case (.none, .some):
            otherIsNewer = true
        default:
            otherIsNewer = false
        }

        if other.legacyPaidRevoked && !legacyPaidRevoked {
            if legacyPaidLastSignedDate == nil || (other.legacyPaidLastSignedDate ?? .distantFuture) >= (legacyPaidLastSignedDate ?? .distantPast) {
                legacyPaidRevoked = true
                legacyPaidGrantVersion = nil
            }
        } else if legacyPaidRevoked && !other.legacyPaidRevoked {
            if otherIsNewer, let otherVersion = other.legacyPaidGrantVersion {
                legacyPaidRevoked = false
                legacyPaidGrantVersion = otherVersion
            }
        } else if !legacyPaidRevoked, let otherVersion = other.legacyPaidGrantVersion {
            legacyPaidGrantVersion = legacyPaidGrantVersion ?? otherVersion
        }
        if let theirs = other.legacyPaidLastSignedDate {
            if let mine = legacyPaidLastSignedDate {
                legacyPaidLastSignedDate = max(mine, theirs)
            } else {
                legacyPaidLastSignedDate = theirs
            }
        }

        let currentOrders = trialOrders.union(revokedTrialOrders)
        let savedOrders = other.trialOrders.union(other.revokedTrialOrders)
        if !currentOrders.isEmpty, !savedOrders.isEmpty, currentOrders != savedOrders {
            guard sameAccount else { return }
            trialExpiredObserved = trialExpiredObserved || !other.revokedTrialOrders.isEmpty
        } else {
            trialOrders.formUnion(other.trialOrders)
            revokedTrialOrders.formUnion(other.revokedTrialOrders)
            trialOrders.subtract(revokedTrialOrders)
        }
        if trialEnvironment == nil {
            trialEnvironment = other.trialEnvironment
        }

        if let otherStart = other.trialStartDate,
           otherStart.timeIntervalSince1970.isFinite,
           otherStart.timeIntervalSince1970 > 0 {
            if let existing = trialStartDate {
                trialStartDate = min(existing, otherStart)
            } else {
                trialStartDate = otherStart
            }
        }
        if let otherHighWater = other.trialHighWaterDate {
            advanceHighWater(with: otherHighWater)
        }
        if other.trialExpiredObserved {
            trialExpiredObserved = true
        }
        if other.trialBlockedByRefund || !revokedLifetimeOrders.isEmpty || legacyPaidRevoked {
            trialBlockedByRefund = true
        }
    }

    /// Merges a verified order-bound `TrialAnchorRecord` ONLY when it matches a trial order
    /// owned by this account/record (preventing cross-account contamination on shared/review Macs).
    public mutating func mergeTrialAnchor(_ anchor: TrialAnchorRecord) {
        guard OpenLoupeStoreConstants.supportedEnvironments.contains(anchor.environment) else { return }
        let matchingOrder = Order(originalID: anchor.trialOriginalTransactionID, environment: anchor.environment)
        guard trialOrders.contains(matchingOrder) || revokedTrialOrders.contains(matchingOrder) else {
            return
        }
        if trialEnvironment == nil || trialEnvironment == anchor.environment {
            trialEnvironment = anchor.environment
        }
        if let anchorStart = anchor.trialStartDate,
           anchorStart.timeIntervalSince1970.isFinite,
           anchorStart.timeIntervalSince1970 > 0 {
            if let existing = trialStartDate {
                trialStartDate = min(existing, anchorStart)
            } else {
                trialStartDate = anchorStart
            }
        }
        if let anchorHighWater = anchor.highWaterDate {
            advanceHighWater(with: anchorHighWater)
        }
        if anchor.expiredObserved {
            trialExpiredObserved = true
        }
        if anchor.blockedByRefund {
            trialBlockedByRefund = true
        }
        if anchor.trialRevoked {
            revokedTrialOrders.insert(matchingOrder)
            trialOrders.subtract(revokedTrialOrders)
        }
    }

    /// Updates monotonic high-water timestamp and latches `trialExpiredObserved` once the 72h boundary is reached.
    /// Must be invoked AFTER any `await` suspension using freshly sampled `Date()`.
    public mutating func observeClock(
        now: Date,
        duration: TimeInterval = OpenLoupeStoreConstants.trialDuration
    ) {
        guard let start = trialStartDate,
              start.timeIntervalSince1970.isFinite,
              start.timeIntervalSince1970 > 0 else {
            return
        }
        if now >= start {
            advanceHighWater(with: now)
        }
        let endDate = start.addingTimeInterval(duration)
        let effectiveNow = max(now, trialHighWaterDate ?? start, start)
        if effectiveNow >= endDate {
            trialExpiredObserved = true
        }
    }

    public func scoped(to environment: String) -> Self {
        if !hasAnyPersistedEvidence, freeAccountEnvironment == environment { return self }
        let isProduction = (environment == "Production")
        let scopedLifetime = lifetimeOrders.filter { $0.environment == environment }
        let scopedRevokedLifetime = revokedLifetimeOrders.filter { $0.environment == environment }
        let scopedTrialOrders = trialOrders.filter { $0.environment == environment }
        let scopedRevokedTrials = revokedTrialOrders.filter { $0.environment == environment }
        let matchesTrialScope = !scopedTrialOrders.isEmpty
            || !scopedRevokedTrials.isEmpty
            || (trialEnvironment == environment)
        let scopedLegacyRevoked = isProduction ? legacyPaidRevoked : false
        return Self(
            lifetimeOrders: scopedLifetime,
            revokedLifetimeOrders: scopedRevokedLifetime,
            legacyPaidGrantVersion: isProduction ? legacyPaidGrantVersion : nil,
            legacyPaidRevoked: scopedLegacyRevoked,
            legacyPaidLastSignedDate: isProduction ? legacyPaidLastSignedDate : nil,
            trialOrders: scopedTrialOrders,
            revokedTrialOrders: scopedRevokedTrials,
            trialEnvironment: matchesTrialScope ? environment : nil,
            trialStartDate: matchesTrialScope ? trialStartDate : nil,
            trialHighWaterDate: matchesTrialScope ? trialHighWaterDate : nil,
            trialExpiredObserved: matchesTrialScope ? trialExpiredObserved : false,
            trialBlockedByRefund: !scopedRevokedLifetime.isEmpty || scopedLegacyRevoked || (matchesTrialScope && trialBlockedByRefund),
            appTransactionID: (matchesTrialScope || !scopedLifetime.isEmpty || !scopedRevokedLifetime.isEmpty ||
                (isProduction && (legacyPaidGrantVersion != nil || legacyPaidRevoked))) ? appTransactionID : nil
        )
    }

    private mutating func advanceHighWater(with date: Date) {
        guard date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970 > 0 else { return }
        if let existing = trialHighWaterDate {
            if date > existing {
                trialHighWaterDate = date
            }
        } else {
            trialHighWaterDate = date
        }
    }
}

/// Non-installation-bound, **(environment, trialOriginalTransactionID)**-scoped trial anchor persisted
/// in device-only Keychain.
/// - Survives app container wipes for the SAME Apple Account / trial order (prevents clock rollback & post-refund trial fallback).
/// - Isolated per `trialOriginalTransactionID` so switching to a fresh Apple Account / App Review Sandbox account
///   on a reused Mac never inherits a previous account's expired trial.
public struct TrialAnchorRecord: Codable, Equatable, Sendable {
    public let environment: String
    public let trialOriginalTransactionID: String
    public var trialStartDate: Date?
    public var highWaterDate: Date?
    public var expiredObserved: Bool
    public var trialRevoked: Bool
    public var blockedByRefund: Bool

    public init(
        environment: String,
        trialOriginalTransactionID: String,
        trialStartDate: Date? = nil,
        highWaterDate: Date? = nil,
        expiredObserved: Bool = false,
        trialRevoked: Bool = false,
        blockedByRefund: Bool = false
    ) {
        self.environment = environment
        self.trialOriginalTransactionID = trialOriginalTransactionID
        self.trialStartDate = trialStartDate
        self.highWaterDate = highWaterDate
        self.expiredObserved = expiredObserved
        self.trialRevoked = trialRevoked
        self.blockedByRefund = blockedByRefund
    }

    public static func anchors(from record: InstallationPurchaseRecord, environment: String) -> [TrialAnchorRecord] {
        let scoped = record.scoped(to: environment)
        let ids = scoped.allTrialOriginalIDs
        // Legacy caches may already contain more than one order sharing an
        // ambiguous clock. Never broadcast it to individual Keychain anchors.
        guard ids.count == 1 else { return [] }
        return ids.map { origID in
            let order = InstallationPurchaseRecord.Order(originalID: origID, environment: environment)
            let isRevoked = scoped.revokedTrialOrders.contains(order)
            return TrialAnchorRecord(
                environment: environment,
                trialOriginalTransactionID: origID,
                trialStartDate: scoped.trialStartDate,
                highWaterDate: scoped.trialHighWaterDate,
                expiredObserved: scoped.trialExpiredObserved,
                trialRevoked: isRevoked,
                blockedByRefund: scoped.hasConfirmedRevocation
            )
        }
    }
}

// MARK: - Policy Evaluation

/// Monotonic generation gate used by `PurchaseManager` to reject stale out-of-order StoreKit
/// refresh snapshots (for example, a pre-purchase or prior-account refresh completing after
/// a newer verified purchase or forced refresh).
public struct PurchaseRefreshGenerationGate: Equatable, Sendable {
    public private(set) var currentGeneration: UInt64 = 0

    public init() {}

    @discardableResult
    public mutating func beginNextGeneration() -> UInt64 {
        currentGeneration &+= 1
        return currentGeneration
    }

    public mutating func invalidateInFlight() {
        currentGeneration &+= 1
    }

    public func shouldAccept(generation: UInt64) -> Bool {
        generation == currentGeneration
    }
}

public enum PurchaseAccessPolicy {
    /// With no saved evidence, ruling out a purchase requires both paid-app
    /// history and complete, verified IAP queries.
    public static func canResolveAccess(
        record: InstallationPurchaseRecord, appTransaction: AppTransactionObservation?, iapQueriesComplete: Bool
    ) -> Bool {
        if record.hasAnyPersistedEvidence { return true }
        guard iapQueriesComplete, let appTransaction else { return false }
        return appTransaction.bundleID == OpenLoupeStoreConstants.expectedBundleID
            && OpenLoupeStoreConstants.supportedEnvironments.contains(appTransaction.environment)
    }

    public static func state(
        record: InstallationPurchaseRecord,
        isAccessResolved: Bool,
        now: Date = Date(),
        duration: TimeInterval = OpenLoupeStoreConstants.trialDuration,
        clockSkewTolerance: TimeInterval = OpenLoupeStoreConstants.clockSkewTolerance
    ) -> PurchaseAccessState {
        // 1. Active verified Lifetime IAP always wins (even after prior refund or expired trial).
        if record.hasActiveLifetimePurchase {
            return .lifetime(source: .lifetimePurchase)
        }

        // 2. Grandfathered pre-1.1.0 paid macOS buyer.
        if record.hasActiveLegacyPaidGrant {
            return .lifetime(source: .legacyPaidApp)
        }

        // 3. Confirmed refund / revocation must NOT silently fall back to an unused or remaining trial.
        if record.hasConfirmedRevocation {
            return .revoked
        }

        // 4. Revoked 3-day trial without an active trial order cannot restart.
        if !record.revokedTrialOrders.isEmpty && record.trialOrders.isEmpty {
            return .trialExpired(endDate: nil)
        }

        // 5. Verified 3-day Trial IAP (`originalPurchaseDate + 72h`) with clock-rollback protection.
        if let startDate = record.trialStartDate {
            guard startDate.timeIntervalSince1970.isFinite,
                  startDate.timeIntervalSince1970 > 0 else {
                return .trialExpired(endDate: nil)
            }
            let endDate = startDate.addingTimeInterval(duration)
            if record.trialExpiredObserved {
                return .trialExpired(endDate: endDate)
            }
            // Deliberate clock rollback behind Apple-signed trial start beyond tolerance fails closed.
            if now < startDate.addingTimeInterval(-clockSkewTolerance) {
                return .trialExpired(endDate: endDate)
            }
            // Deliberate clock rollback behind previously observed high-water clock beyond tolerance fails closed.
            if let highWater = record.trialHighWaterDate,
               now < highWater.addingTimeInterval(-clockSkewTolerance) {
                return .trialExpired(endDate: endDate)
            }
            let effectiveNow = max(now, record.trialHighWaterDate ?? startDate, startDate)
            return effectiveNow < endDate ? .trial(startDate: startDate, endDate: endDate) : .trialExpired(endDate: endDate)
        }

        if record.trialExpiredObserved {
            return .trialExpired(endDate: nil)
        }

        // 6. Still verifying StoreKit / AppTransaction on cold launch with empty cache.
        if !isAccessResolved {
            return .verifying
        }

        return .locked
    }

    public static func clampedRemainingTrialDays(
        until endDate: Date,
        now: Date = Date(),
        maxDays: Int = 3
    ) -> Int {
        let remaining = endDate.timeIntervalSince(now)
        guard remaining > 0 else { return 0 }
        let rawDays = Int(ceil(remaining / (24 * 60 * 60)))
        return min(max(1, rawDays), max(1, maxDays))
    }

    public static func trialExpirySleepNanoseconds(
        until endDate: Date,
        now: Date = Date(),
        maximumSleep: TimeInterval = OpenLoupeStoreConstants.maximumTrialExpirySleep
    ) -> UInt64 {
        let rawDelay = endDate.timeIntervalSince(now)
        let boundedDelay: TimeInterval
        if rawDelay.isFinite {
            boundedDelay = min(max(rawDelay, 0), maximumSleep)
        } else {
            boundedDelay = rawDelay == .infinity ? maximumSleep : 0
        }
        return UInt64(boundedDelay * 1_000_000_000)
    }
}

// MARK: - Device-Only Keychain Secure Storage Abstraction

public struct PurchaseSecureStorage: Sendable {
    public var read: @Sendable (String) throws -> Data?
    public var write: @Sendable (String, Data) throws -> Void
    public var delete: @Sendable (String) throws -> Void

    public init(
        read: @escaping @Sendable (String) throws -> Data?,
        write: @escaping @Sendable (String, Data) throws -> Void,
        delete: @escaping @Sendable (String) throws -> Void
    ) {
        self.read = read
        self.write = write
        self.delete = delete
    }

    public static func dataProtectionKeychain(
        service: String = "\(OpenLoupeStoreConstants.expectedBundleID).purchase-unlock-v1"
    ) -> PurchaseSecureStorage {
        @Sendable func baseQuery(_ account: String) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: false,
                kSecUseDataProtectionKeychain as String: true
            ]
        }

        return PurchaseSecureStorage(
            read: { account in
                var query = baseQuery(account)
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var value: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &value)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess, let data = value as? Data else {
                    throw PurchaseStorageError.keychain(status)
                }
                return data
            },
            write: { account, data in
                let attributes: [String: Any] = [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                ]
                let status = SecItemUpdate(baseQuery(account) as CFDictionary, attributes as CFDictionary)
                if status == errSecItemNotFound {
                    let item = baseQuery(account).merging(attributes) { _, new in new }
                    let added = SecItemAdd(item as CFDictionary, nil)
                    guard added == errSecSuccess else {
                        throw PurchaseStorageError.keychain(added)
                    }
                } else if status != errSecSuccess {
                    throw PurchaseStorageError.keychain(status)
                }
            },
            delete: { account in
                let status = SecItemDelete(baseQuery(account) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw PurchaseStorageError.keychain(status)
                }
            }
        )
    }
}

public enum PurchaseStorageError: Error, Equatable {
    case invalidRecord
    case keychain(OSStatus)
}

/// Installation-bound, environment-partitioned Keychain cache for verified offline access.
public final class InstallationPurchaseStore {
    private struct Envelope: Codable {
        var version = 1
        let installationID: String
        let scope: String
        let bundleID: String
        let lifetimeProductID: String
        let trialProductID: String
        let record: InstallationPurchaseRecord
        var previousAccounts: [String: InstallationPurchaseRecord]?
        var unassignedHistory: InstallationPurchaseRecord?
    }

    private let marker: URL
    private let installationID: String
    public let scope: String
    private let bundleID: String
    private let storage: PurchaseSecureStorage
    private var account: String { "\(scope):\(installationID)" }

    public static func markerURL(for scope: String, in directory: URL) -> URL {
        if scope == "Production" {
            return directory.appendingPathComponent("installation-id")
        }
        return directory.appendingPathComponent("installation-id-\(scope.lowercased())")
    }

    public init(
        directory: URL,
        scope: String,
        storage: PurchaseSecureStorage,
        bundleID: String = OpenLoupeStoreConstants.expectedBundleID,
        createIfMissing: Bool = true
    ) throws {
        guard OpenLoupeStoreConstants.supportedEnvironments.contains(scope) else {
            throw PurchaseStorageError.invalidRecord
        }
        self.scope = scope
        self.bundleID = bundleID
        self.storage = storage
        self.marker = Self.markerURL(for: scope, in: directory)

        if let existing = try Self.existingInstallationID(at: marker) {
            self.installationID = existing
        } else {
            guard createIfMissing else { throw PurchaseStorageError.invalidRecord }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let newID = UUID().uuidString.lowercased()
            try Data(newID.utf8).write(to: marker, options: .atomic)
            self.installationID = newID
        }

        if createIfMissing {
            var excludedDirectory = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? excludedDirectory.setResourceValues(values)
        }
    }

    private static func existingInstallationID(at marker: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: marker.path),
              let value = String(data: try Data(contentsOf: marker), encoding: .utf8),
              UUID(uuidString: value) != nil else {
            return nil
        }
        return value
    }

    public static func hasRecoverableInstallation(in directory: URL) -> Bool {
        OpenLoupeStoreConstants.supportedEnvironments.contains { scope in
            (try? existingInstallationID(at: markerURL(for: scope, in: directory))) != nil
        }
    }

    private func readEnvelope() throws -> Envelope? {
        guard let data = try storage.read(account) else { return nil }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1,
              envelope.installationID == installationID,
              envelope.scope == scope,
              envelope.bundleID == bundleID,
              envelope.lifetimeProductID == OpenLoupeStoreConstants.lifetimeProductID,
              envelope.trialProductID == OpenLoupeStoreConstants.trialProductID,
              isValid(envelope.record),
              envelope.unassignedHistory.map({ $0.appTransactionID == nil && $0.isInactive && isValid($0) }) ?? true,
              (envelope.previousAccounts ?? [:]).allSatisfy({ id, record in
                  !id.isEmpty && id == record.appTransactionID && isValid(record)
              }) else {
            throw PurchaseStorageError.invalidRecord
        }
        return envelope
    }

    private func isValid(_ record: InstallationPurchaseRecord) -> Bool {
        record.lifetimeOrders.allSatisfy { !$0.originalID.isEmpty && $0.environment == scope }
            && record.revokedLifetimeOrders.allSatisfy { !$0.originalID.isEmpty && $0.environment == scope }
            && record.trialOrders.allSatisfy { !$0.originalID.isEmpty && $0.environment == scope }
            && record.revokedTrialOrders.allSatisfy { !$0.originalID.isEmpty && $0.environment == scope }
            && (record.trialEnvironment == nil || record.trialEnvironment == scope)
            && (scope == "Production" || (record.legacyPaidGrantVersion == nil && !record.legacyPaidRevoked))
    }

    public func load(appTransactionID: String? = nil, matching current: InstallationPurchaseRecord? = nil,
                     now: Date = Date()) throws -> InstallationPurchaseRecord {
        guard let envelope = try readEnvelope() else { return .init() }
        var result = envelope.record
        if let id = appTransactionID, envelope.record.appTransactionID != id {
            if result.appTransactionID == nil { result.observeClock(now: now) }
            if let saved = envelope.previousAccounts?[id] {
                result = saved
            } else if result.appTransactionID != nil ||
                      (result.isInactive && current?.matchesLegacyRecord(result) != true) {
                result = .init()
            }
        }
        if let history = envelope.unassignedHistory, var current, current.appTransactionID == appTransactionID,
           current.matchesLegacyRecord(history) {
            current.merge(result)
            current.merge(history)
            return current
        }
        return result
    }

    public func save(_ record: InstallationPurchaseRecord, now: Date = Date()) throws {
        if FileManager.default.fileExists(atPath: marker.path) {
            guard try Data(contentsOf: marker) == Data(installationID.utf8) else {
                throw PurchaseStorageError.invalidRecord
            }
        }
        let scoped = record.scoped(to: scope)
        // Keep refund and expiry evidence when another verified account becomes
        // active. Existing v1 entries without an account remain readable.
        let existing: Envelope?
        do {
            existing = try readEnvelope()
        } catch is DecodingError {
            existing = nil
        } catch PurchaseStorageError.invalidRecord {
            existing = nil
        }
        var previous = existing?.previousAccounts ?? [:]
        var history = existing?.unassignedHistory
        if var saved = existing?.record, saved.appTransactionID == nil, scoped.appTransactionID != nil {
            saved.observeClock(now: now)
            if saved.isInactive { history = saved }
        }
        if let saved = existing?.record, saved.hasAnyPersistedEvidence, let id = saved.appTransactionID {
            previous[id] = saved
        }
        if let id = scoped.appTransactionID { previous.removeValue(forKey: id) }
        let envelope = Envelope(
            installationID: installationID,
            scope: scope,
            bundleID: bundleID,
            lifetimeProductID: OpenLoupeStoreConstants.lifetimeProductID,
            trialProductID: OpenLoupeStoreConstants.trialProductID,
            record: scoped,
            previousAccounts: previous.isEmpty ? nil : previous,
            unassignedHistory: history
        )
        try storage.write(account, JSONEncoder().encode(envelope))
        if !FileManager.default.fileExists(atPath: marker.path) {
            try Data(installationID.utf8).write(to: marker, options: .atomic)
        }
    }

    public func invalidate() {
        // Invalidate marker BEFORE/ALONGSIDE Keychain delete so a failed delete never resurrects a stale grant.
        try? FileManager.default.removeItem(at: marker)
        try? storage.delete(account)
    }

    public static func liveDirectory() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        .appendingPathComponent("OpenLoupePurchaseUnlock-v1", isDirectory: true)
    }

    public static var defaultIsDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    public static func openStore(
        directory: URL,
        storage: PurchaseSecureStorage,
        receiptURL: URL?,
        environment: String?,
        createIfMissing: Bool,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) throws -> InstallationPurchaseStore? {
        if let scope = environment ?? receiptEnvironment(at: receiptURL, isDebugBuild: isDebugBuild) {
            guard OpenLoupeStoreConstants.supportedEnvironments.contains(scope) else { return nil }
            return try InstallationPurchaseStore(
                directory: directory,
                scope: scope,
                storage: storage,
                createIfMissing: createIfMissing
            )
        }
        guard !createIfMissing,
              let fallbackScope = cachedRecoveryScope(at: receiptURL, isDebugBuild: isDebugBuild),
              (try? existingInstallationID(at: markerURL(for: fallbackScope, in: directory))) != nil else {
            return nil
        }
        let store = try InstallationPurchaseStore(
            directory: directory,
            scope: fallbackScope,
            storage: storage,
            createIfMissing: false
        )
        let record = try store.load()
        guard record.hasAnyPersistedEvidence else { return nil }
        return store
    }

    public static func cachedRecoveryScope(
        at url: URL?,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> String? {
        if let receiptScope = receiptEnvironment(at: url, isDebugBuild: isDebugBuild) {
            return receiptScope
        }
        guard !isDebugBuild else { return nil }
        if url?.lastPathComponent == "sandboxReceipt" {
            return "Sandbox"
        }
        return "Production"
    }

    public static func receiptEnvironment(
        at url: URL?,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> String? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        if url.lastPathComponent == "sandboxReceipt" {
            if isDebugBuild, url.deletingLastPathComponent().lastPathComponent == "StoreKit" {
                return nil
            }
            return "Sandbox"
        }
        guard url.lastPathComponent == "receipt" else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        if data.range(of: Data("ProductionSandbox".utf8)) != nil
            || data.range(of: Data("ProductionVPPSandbox".utf8)) != nil {
            return "Sandbox"
        }
        return isDebugBuild ? nil : "Production"
    }
}

/// Order-bound, environment-scoped, non-installation-bound device-only Keychain anchor for trial
/// high-water clock, expiration, and post-refund trial prohibition across container wipes.
public final class TrialAnchorStore {
    private struct Envelope: Codable {
        var version = 2
        let bundleID: String
        let trialProductID: String
        let anchor: TrialAnchorRecord
    }

    private let storage: PurchaseSecureStorage
    private let bundleID: String

    public init(
        storage: PurchaseSecureStorage,
        bundleID: String = OpenLoupeStoreConstants.expectedBundleID
    ) {
        self.storage = storage
        self.bundleID = bundleID
    }

    private func account(for scope: String, trialOriginalID: String) -> String {
        "trial-anchor-v2:\(scope):\(trialOriginalID)"
    }

    public func load(scope: String, trialOriginalID: String) throws -> TrialAnchorRecord? {
        guard OpenLoupeStoreConstants.supportedEnvironments.contains(scope),
              !trialOriginalID.isEmpty else {
            return nil
        }
        guard let data = try storage.read(account(for: scope, trialOriginalID: trialOriginalID)) else {
            return nil
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 2,
              envelope.bundleID == bundleID,
              envelope.trialProductID == OpenLoupeStoreConstants.trialProductID,
              envelope.anchor.environment == scope,
              envelope.anchor.trialOriginalTransactionID == trialOriginalID else {
            throw PurchaseStorageError.invalidRecord
        }
        return envelope.anchor
    }

    public func save(_ anchor: TrialAnchorRecord) throws {
        guard OpenLoupeStoreConstants.supportedEnvironments.contains(anchor.environment),
              !anchor.trialOriginalTransactionID.isEmpty else {
            throw PurchaseStorageError.invalidRecord
        }
        let existing: TrialAnchorRecord?
        do {
            existing = try load(scope: anchor.environment, trialOriginalID: anchor.trialOriginalTransactionID)
        } catch is DecodingError {
            existing = nil
        } catch PurchaseStorageError.invalidRecord {
            existing = nil
        }
        var merged = anchor
        if let existing {
            if let existingStart = existing.trialStartDate {
                if let newStart = merged.trialStartDate {
                    merged.trialStartDate = min(existingStart, newStart)
                } else {
                    merged.trialStartDate = existingStart
                }
            }
            if let existingHigh = existing.highWaterDate {
                if let newHigh = merged.highWaterDate {
                    merged.highWaterDate = max(existingHigh, newHigh)
                } else {
                    merged.highWaterDate = existingHigh
                }
            }
            merged.expiredObserved = existing.expiredObserved || merged.expiredObserved
            merged.trialRevoked = existing.trialRevoked || merged.trialRevoked
            merged.blockedByRefund = existing.blockedByRefund || merged.blockedByRefund
        }
        let envelope = Envelope(
            bundleID: bundleID,
            trialProductID: OpenLoupeStoreConstants.trialProductID,
            anchor: merged
        )
        try storage.write(
            account(for: merged.environment, trialOriginalID: merged.trialOriginalTransactionID),
            JSONEncoder().encode(envelope)
        )
    }
}

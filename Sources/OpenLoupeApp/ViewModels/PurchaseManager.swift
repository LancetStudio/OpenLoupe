import Foundation
import Observation
import OpenLoupeCore
#if OPENLOUPE_APPSTORE
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import OSLog
import StoreKit
#endif

public enum PurchaseOfferPresentationTarget: Equatable, Sendable {
    case mainWindow
    case mainWindowOwner(UUID)
    case settingsWindow

    public var isMainWindow: Bool {
        switch self {
        case .mainWindow, .mainWindowOwner:
            return true
        case .settingsWindow:
            return false
        }
    }
}

#if OPENLOUPE_APPSTORE

private enum PurchaseDeadlineError: Error {
    case timedOut
}

/// Releases callers at a strict deadline even if a StoreKit async call ignores cancellation.
private final class PurchaseDeadlineBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?
    private var tasks: [Task<Void, Never>] = []

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        let completed = result
        if completed == nil { self.continuation = continuation }
        lock.unlock()
        if let completed { continuation.resume(with: completed) }
    }

    func track(_ tasks: [Task<Void, Never>]) {
        lock.lock()
        let completed = result != nil
        if !completed { self.tasks = tasks }
        lock.unlock()
        if completed { tasks.forEach { $0.cancel() } }
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        let tasks = self.tasks
        self.continuation = nil
        self.tasks = []
        lock.unlock()
        continuation?.resume(with: result)
        tasks.forEach { $0.cancel() }
    }
}

@MainActor
private enum PurchaseDeadline {
    static func run<Value: Sendable>(
        timeout: TimeInterval,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        let box = PurchaseDeadlineBox<Value>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                let request = Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        box.resolve(.success(try await operation()))
                    } catch {
                        box.resolve(.failure(error))
                    }
                }
                let timer = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .seconds(timeout))
                        box.resolve(.failure(PurchaseDeadlineError.timedOut))
                    } catch {
                        // Operation completed or was cancelled.
                    }
                }
                box.track([request, timer])
            }
        } onCancel: {
            box.resolve(.failure(CancellationError()))
        }
    }
}

private enum PurchaseCancellationCheck {
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let storeError = error as? StoreKitError,
           case .userCancelled = storeError {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == SKErrorDomain
            && nsError.code == SKError.paymentCancelled.rawValue
    }
}

private struct PartialSnapshotOutcome: Sendable {
    let snapshot: StoreEntitlementSnapshot
    let iapQueryFailed: Bool
    let hasUnverifiedIAP: Bool
}

private enum StoreKitObservationAdapter {
    private static let logger = Logger(
        subsystem: OpenLoupeStoreConstants.expectedBundleID,
        category: "Purchases"
    )

    static func transactionObservation(from transaction: Transaction) -> StoreTransactionObservation? {
        guard transaction.appBundleID == OpenLoupeStoreConstants.expectedBundleID,
              transaction.productType == .nonConsumable else {
            return nil
        }
        let kind: StoreTransactionKind
        switch transaction.productID {
        case OpenLoupeStoreConstants.lifetimeProductID:
            kind = .lifetime
        case OpenLoupeStoreConstants.trialProductID:
            kind = .trial3Days
        default:
            return nil
        }
        return StoreTransactionObservation(
            kind: kind,
            transactionID: String(transaction.id),
            originalTransactionID: String(transaction.originalID),
            environment: transaction.environment.rawValue,
            purchaseDate: transaction.purchaseDate,
            originalPurchaseDate: transaction.originalPurchaseDate,
            signedDate: transaction.signedDate,
            isRevoked: transaction.revocationDate != nil,
            appTransactionID: transaction.appTransactionID
        )
    }

    private static func appTransactionRevocationDate(_ appTransaction: AppTransaction) -> Date? {
        #if compiler(>=6.4)
        if let date = appTransaction.revocationDate { return date }
        #endif
        if let json = try? JSONSerialization.jsonObject(with: appTransaction.jsonRepresentation) as? [String: Any],
           let raw = json["appRevocationDate"], !(raw is NSNull) {
            if let ms = raw as? Int64 { return Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0) }
            if let ms = raw as? Double { return Date(timeIntervalSince1970: ms / 1000.0) }
            if let s = raw as? String, let ms = Int64(s) { return Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0) }
        }
        return nil
    }

    static func appTransactionObservation(from appTransaction: AppTransaction) -> AppTransactionObservation? {
        guard appTransaction.bundleID == OpenLoupeStoreConstants.expectedBundleID,
              OpenLoupeStoreConstants.supportedEnvironments.contains(appTransaction.environment.rawValue) else {
            return nil
        }
        let platform: String
        if #available(macOS 15.4, iOS 18.4, *) {
            platform = appTransaction.originalPlatform.rawValue
        } else {
            platform = appTransaction.originalPlatformStringRepresentation
        }
        return AppTransactionObservation(
            bundleID: appTransaction.bundleID,
            environment: appTransaction.environment.rawValue,
            originalAppVersion: appTransaction.originalAppVersion,
            originalPurchaseDate: appTransaction.originalPurchaseDate,
            originalPlatform: platform,
            revocationDate: appTransactionRevocationDate(appTransaction),
            signedDate: appTransaction.signedDate,
            appTransactionID: appTransaction.appTransactionID
        )
    }

    /// Queries each StoreKit source independently with its own deadline so a timeout in one
    /// source never discards verified purchases, revocations, or `AppTransaction` from others.
    @MainActor
    static func currentSnapshot(perSourceTimeout: TimeInterval = 5.0,
                                refreshedApp: AppTransactionObservation? = nil) async -> PartialSnapshotOutcome {
        async let entitlementsResult: Result<([StoreTransactionObservation], Bool), Error> = {
            do {
                let res = try await PurchaseDeadline.run(timeout: perSourceTimeout) {
                    var obs: [StoreTransactionObservation] = []
                    var hasUnverified = false
                    for await item in Transaction.currentEntitlements {
                        switch item {
                        case .verified(let tx):
                            if let mapped = transactionObservation(from: tx) {
                                obs.append(mapped)
                            }
                        case .unverified(let tx, let err):
                            if tx.productID == OpenLoupeStoreConstants.lifetimeProductID
                                || tx.productID == OpenLoupeStoreConstants.trialProductID {
                                hasUnverified = true
                            }
                            logUnverified(err)
                        }
                    }
                    return (obs, hasUnverified)
                }
                return .success(res)
            } catch {
                return .failure(error)
            }
        }()

        async let latestLifetimeResult: Result<(StoreTransactionObservation?, Bool), Error> = fetchLatest(
            productID: OpenLoupeStoreConstants.lifetimeProductID,
            timeout: perSourceTimeout
        )

        async let latestTrialResult: Result<(StoreTransactionObservation?, Bool), Error> = fetchLatest(
            productID: OpenLoupeStoreConstants.trialProductID,
            timeout: perSourceTimeout
        )

        async let appTxResult: Result<(AppTransactionObservation?, Bool), Error> = {
            if let refreshedApp { return .success((refreshedApp, false)) }
            return await fetchSharedAppTransaction(timeout: perSourceTimeout)
        }()

        let (ent, latLife, latTrial, appTx) = await (
            entitlementsResult,
            latestLifetimeResult,
            latestTrialResult,
            appTxResult
        )

        var observations: [StoreTransactionObservation] = []
        var hasUnverified = false
        var iapQueryFailed = false
        var appObs: AppTransactionObservation?

        switch ent {
        case .success(let (obs, unv)):
            observations.append(contentsOf: obs)
            hasUnverified = hasUnverified || unv
        case .failure:
            iapQueryFailed = true
        }

        for latestRes in [latLife, latTrial] {
            switch latestRes {
            case .success(let (obs, unv)):
                if let obs { observations.append(obs) }
                hasUnverified = hasUnverified || unv
            case .failure:
                iapQueryFailed = true
            }
        }

        let hasUnverifiedIAP = hasUnverified
        if case .success(let (obs, unv)) = appTx {
            appObs = obs
            hasUnverified = hasUnverified || unv || obs == nil
        }

        var snapshot = StoreEntitlementSnapshot(
            transactions: observations,
            appTransaction: appObs,
            hasUnverifiedRelevantTransaction: hasUnverified
        )
        if let scope = snapshot.resolvedEnvironment(), snapshot.filtered(to: scope).hasConflictingOrders {
            // Account changed between queries. Don't persist the mixed result.
            snapshot = StoreEntitlementSnapshot(hasUnverifiedRelevantTransaction: true)
            return PartialSnapshotOutcome(snapshot: snapshot, iapQueryFailed: iapQueryFailed, hasUnverifiedIAP: true)
        }
        return PartialSnapshotOutcome(
            snapshot: snapshot,
            iapQueryFailed: iapQueryFailed,
            hasUnverifiedIAP: hasUnverifiedIAP
        )
    }

    @MainActor
    static func fetchLatest(
        productID: String,
        timeout: TimeInterval
    ) async -> Result<(StoreTransactionObservation?, Bool), Error> {
        do {
            let value = try await PurchaseDeadline.run(timeout: timeout) { () async -> (StoreTransactionObservation?, Bool) in
                guard let result = await Transaction.latest(for: productID) else {
                    return (nil, false)
                }
                switch result {
                case .verified(let tx):
                    return (transactionObservation(from: tx), false)
                case .unverified(_, let err):
                    logUnverified(err)
                    return (nil, true)
                }
            }
            return .success(value)
        } catch {
            return .failure(error)
        }
    }

    @MainActor
    static func fetchSharedAppTransaction(
        timeout: TimeInterval
    ) async -> Result<(AppTransactionObservation?, Bool), Error> {
        do {
            let value = try await PurchaseDeadline.run(timeout: timeout) { () async throws -> (AppTransactionObservation?, Bool) in
                let result = try await AppTransaction.shared
                switch result {
                case .verified(let appTx):
                    return (appTransactionObservation(from: appTx), false)
                case .unverified(_, let err):
                    logUnverified(err)
                    return (nil, true)
                }
            }
            return .success(value)
        } catch {
            return .failure(error)
        }
    }

    static func refreshAppTransaction() async throws -> AppTransactionObservation? {
        let result = try await AppTransaction.refresh()
        switch result {
        case .verified(let appTx):
            return appTransactionObservation(from: appTx)
        case .unverified(_, let error):
            logUnverified(error)
            return nil
        }
    }

    private static func logUnverified<T>(_ error: VerificationResult<T>.VerificationError) {
        let category: String
        switch error {
        case .revokedCertificate: category = "revoked_certificate"
        case .invalidDeviceVerification: category = "device_verification"
        case .invalidSignature: category = "signature_verification"
        case .invalidCertificateChain: category = "certificate_chain"
        case .invalidEncoding: category = "encoding"
        case .missingRequiredProperties: category = "missing_properties"
        @unknown default: category = "other_verification"
        }
        // Never log unverified payloads, receipts, order IDs, or account metadata.
        logger.notice("StoreKit verification failed: \(category, privacy: .public)")
    }
}

/// Localization keys stored instead of pre-rendered strings so live EN <-> zh-Hans switching updates all notices immediately.
private enum PurchaseNoticeKey: String, Equatable {
    case pending = "Purchase is pending approval."
    case productsEmpty = "Unable to load purchase options from the App Store right now. Please try again later."
    case productsConnectFailed = "Unable to connect to the App Store. Please check your network and try again."
    case verificationUnverified = "Unable to verify purchase records right now. Please try again later."
    case verificationOffline = "Unable to connect to the App Store to verify previous purchases."
    case restoreSuccess = "Purchase restored."
    case restoreTrialSuccess = "Active 3-day free trial restored."
    case restoreTrialExpired = "Your 3-day free trial has already ended. Unlock permanently to continue."
    case restoreRevoked = "Your previous purchase was refunded or revoked."
    case restoreNotFound = "No restorable purchases were found for this Apple Account."
    case restoreCancelled = "Restore cancelled. You can try again anytime."
    case restoreFailed = "Restore failed. Please try again later."
    case productUnavailable = "This purchase option is temporarily unavailable. Please try again later."
    case trialTermsUnavailable = "Unable to verify App Store trial and lifetime pricing right now. Please try again."
    case purchaseVerifyFailed = "Purchase verification failed. Please try again later."
    case trialAlreadyUsed = "This Apple Account has already used its 3-day free trial."
    case existingBuyerUnlocked = "Existing Mac App Store purchase verified. All features are permanently unlocked."
    case purchaseIncomplete = "Purchase did not complete. Please try again."
    case purchaseCancelled = "Purchase cancelled."
    case purchaseFailed = "Purchase failed. Please try again later."
}

@MainActor
@Observable
public final class PurchaseManager {
    public static let shared = PurchaseManager()

    public let isStoreDistributionEnabled = true

    public private(set) var accessState: PurchaseAccessState = .verifying
    public private(set) var products: [Product] = []
    public private(set) var isLoading = false
    public private(set) var isLoadingProducts = false
    public private(set) var isAccessResolved = false
    public private(set) var verificationRetriesExhausted = false
    public private(set) var offerPresentationTarget: PurchaseOfferPresentationTarget?
    /// Incremented whenever effective access transitions from entitled -> unentitled.
    public private(set) var accessRevocationTick: UInt64 = 0
    /// Incremented whenever effective access transitions from unentitled -> entitled (clears expired banners across windows).
    public private(set) var accessRestoredTick: UInt64 = 0

    private var feedbackKey: PurchaseNoticeKey?
    private var productLoadMessageKey: PurchaseNoticeKey?
    private var verificationErrorKey: PurchaseNoticeKey?
    private var iapVerificationErrorKey: PurchaseNoticeKey?

    @ObservationIgnored private let logger = Logger(
        subsystem: OpenLoupeStoreConstants.expectedBundleID,
        category: "Purchases"
    )
    @ObservationIgnored private let recoveryRequestTimeout: TimeInterval = 30
    @ObservationIgnored private let keychainStorage = PurchaseSecureStorage.dataProtectionKeychain()
    @ObservationIgnored private lazy var trialAnchorStore = TrialAnchorStore(storage: keychainStorage)
    @ObservationIgnored private var unlockStore: InstallationPurchaseStore?
    @ObservationIgnored private var unlockStoreLoadedCleanly = false
    @ObservationIgnored private var verifiedStoreEnvironment: String?
    @ObservationIgnored private var retained = InstallationPurchaseRecord()
    @ObservationIgnored private var lastPublishedEntitled = false
    @ObservationIgnored private var launchPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var entitlementRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var entitlementRefreshTaskGeneration: UInt64 = 0
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private var transactionUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var storefrontUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var trialExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var verificationRetryTask: Task<Void, Never>?
    @ObservationIgnored private var verificationRetryCount = 0
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var completedCatalogGeneration: UInt64?
    @ObservationIgnored private var refreshGate = PurchaseRefreshGenerationGate()
    @ObservationIgnored private let observerTokens = ObserverTokenBox()
    @ObservationIgnored private var mainWindowOwners: [UUID] = []
    @ObservationIgnored private var activeMainWindowOwner: UUID?
    @ObservationIgnored private var pendingUnlockAction: (@MainActor () -> Void)?
    @ObservationIgnored private var pendingUnlockWindowID: UUID?
    @ObservationIgnored private var visibleOfferWindows = Set<UUID>()
    @ObservationIgnored private var actionsAfterDismissal: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private let expirationDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private init() {
        loadCachedAccessSynchronously()
        startStoreKitListeners()
        observeSystemLifecycleAndClock()
        Task { @MainActor [weak self] in
            await self?.prepareForLaunch()
        }
    }

    deinit {
        transactionUpdatesTask?.cancel()
        storefrontUpdatesTask?.cancel()
        trialExpiryTask?.cancel()
        verificationRetryTask?.cancel()
        catalogTask?.cancel()
    }

    // MARK: - Computed Status & Dynamic Localization

    public var hasFullAccess: Bool {
        accessState.hasFullAccess(at: Date())
    }

    public var trialProduct: Product? {
        products.first { $0.id == OpenLoupeStoreConstants.trialProductID }
    }

    public var lifetimeProduct: Product? {
        products.first { $0.id == OpenLoupeStoreConstants.lifetimeProductID }
    }

    /// Apple Guideline 3.1.1 compliance guard:
    /// Trial may ONLY start when the 3-day Trial IAP is verified at zero price (`price == 0`)
    /// AND the downstream lifetime unlock price is loaded and disclosed to the user.
    public var canStartTrialWithDisclosedTerms: Bool {
        guard let trialProduct,
              trialProduct.price == 0,
              let lifetimeProduct,
              !lifetimeProduct.displayPrice.isEmpty else {
            return false
        }
        return true
    }

    public var displayedMessage: String? {
        guard let key = feedbackKey ?? productLoadMessageKey ?? verificationErrorKey else {
            return nil
        }
        return AppLanguageStore.shared.string(key.rawValue)
    }

    public var lifetimeButtonTitle: String {
        guard let lifetimeProduct else {
            return AppLanguageStore.shared.string("Unlock Permanently")
        }
        return AppLanguageStore.shared.format("Unlock Permanently · %@", lifetimeProduct.displayPrice)
    }

    public var trialButtonTitle: String {
        AppLanguageStore.shared.string("Start 3-Day Free Trial")
    }

    public var statusLabel: String {
        statusLabel(at: Date())
    }

    public func statusLabel(at now: Date) -> String {
        let lang = AppLanguageStore.shared
        switch accessState {
        case .verifying:
            return lang.string("Verifying Purchase…")
        case .locked:
            return lang.string("3-Day Free Trial Available")
        case .trial(_, let endDate):
            return remainingTrialLabel(until: endDate, now: now)
        case .trialExpired:
            return lang.string("3-Day Free Trial Ended")
        case .revoked:
            return lang.string("Purchase Revoked")
        case .lifetime(let source):
            switch source {
            case .lifetimePurchase:
                return lang.string("Lifetime Unlocked")
            case .legacyPaidApp:
                return lang.string("Lifetime Unlocked (Existing Buyer)")
            }
        }
    }

    public func remainingTrialLabel(until endDate: Date, now: Date = Date()) -> String {
        let lang = AppLanguageStore.shared
        let remaining = endDate.timeIntervalSince(now)
        guard remaining > 0 else {
            return lang.string("3-Day Free Trial Ended")
        }
        if remaining >= 24 * 60 * 60 {
            let days = PurchaseAccessPolicy.clampedRemainingTrialDays(until: endDate, now: now, maxDays: 3)
            return days == 1
                ? lang.string("Free Trial · 1 day left")
                : lang.format("Free Trial · %lld days left", Int64(days))
        }
        if remaining >= 60 * 60 {
            let hours = min(24, max(1, Int(ceil(remaining / (60 * 60)))))
            return hours == 1
                ? lang.string("Free Trial · 1 hour left")
                : lang.format("Free Trial · %lld hours left", Int64(hours))
        }
        return lang.string("Free Trial · Less than 1 hour left")
    }

    public func formattedExpirationDate(_ date: Date) -> String {
        let locale = AppLanguageStore.shared.effectiveLocale
        if expirationDateFormatter.locale != locale {
            expirationDateFormatter.locale = locale
        }
        return expirationDateFormatter.string(from: date)
    }

    // MARK: - Multi-Window Offer Presentation

    public var isShowingOffer: Bool {
        offerPresentationTarget != nil
    }

    public var isShowingSettingsWindowOffer: Bool {
        get { offerPresentationTarget == .settingsWindow }
        set { setOfferPresentation(for: .settingsWindow, isPresented: newValue) }
    }

    public func registerMainWindow(_ owner: UUID) {
        if !mainWindowOwners.contains(owner) {
            mainWindowOwners.append(owner)
        }
        if activeMainWindowOwner == nil {
            activeMainWindowOwner = owner
        }
        if offerPresentationTarget == .mainWindow {
            offerPresentationTarget = .mainWindowOwner(activeMainWindowOwner ?? owner)
        }
    }

    public func activateMainWindow(_ owner: UUID) {
        guard mainWindowOwners.contains(owner) else { return }
        activeMainWindowOwner = owner
    }

    public func unregisterMainWindow(_ owner: UUID) {
        visibleOfferWindows.remove(owner)
        actionsAfterDismissal[owner] = nil
        mainWindowOwners.removeAll { $0 == owner }
        if activeMainWindowOwner == owner {
            activeMainWindowOwner = mainWindowOwners.last
        }
        if offerPresentationTarget == .mainWindowOwner(owner) {
            offerPresentationTarget = nil
        }
        if pendingUnlockWindowID == owner {
            pendingUnlockAction = nil
            pendingUnlockWindowID = nil
        }
    }

    public func isShowingMainWindowOffer(for owner: UUID) -> Bool {
        offerPresentationTarget == .mainWindowOwner(owner)
    }

    public func setMainWindowOffer(_ isPresented: Bool, for owner: UUID) {
        setOfferPresentation(for: .mainWindowOwner(owner), isPresented: isPresented)
    }

    public func mainWindowOfferDidAppear(for owner: UUID) {
        visibleOfferWindows.insert(owner)
    }

    public func mainWindowOfferDidDismiss(for owner: UUID) {
        visibleOfferWindows.remove(owner)
        guard let action = actionsAfterDismissal.removeValue(forKey: owner),
              mainWindowOwners.contains(owner), !isShowingMainWindowOffer(for: owner),
              checkAccessNow() else { return }
        action()
    }

    public func presentOffer(
        in target: PurchaseOfferPresentationTarget = .mainWindow,
        onUnlocked: (@MainActor () -> Void)? = nil
    ) {
        let resolved = resolvedPresentationTarget(target)
        let alreadyShowingSameTarget = (offerPresentationTarget == resolved)

        // Atomically verify target can be accepted BEFORE updating pendingUnlockAction,
        // so a blocked main-window request never hijacks an already-open Settings offer sheet.
        guard canPresentOffer(for: resolved) else {
            return
        }

        if let onUnlocked {
            pendingUnlockAction = onUnlocked
            if case .mainWindowOwner(let id) = resolved {
                pendingUnlockWindowID = id
            } else {
                pendingUnlockWindowID = nil
            }
        } else if !alreadyShowingSameTarget {
            pendingUnlockAction = nil
            pendingUnlockWindowID = nil
        }

        if alreadyShowingSameTarget {
            // Avoid flickering prices or wiping active feedback on repeated shortcut presses.
            if products.isEmpty && !isLoadingProducts {
                Task { @MainActor [weak self] in
                    await self?.loadProducts()
                }
            }
            return
        }

        offerPresentationTarget = resolved
        feedbackKey = nil
        invalidateProductCatalog()
        Task { @MainActor [weak self] in
            await self?.loadProducts()
        }
    }

    private func canPresentOffer(for target: PurchaseOfferPresentationTarget) -> Bool {
        if target.isMainWindow, offerPresentationTarget == .settingsWindow {
            return false
        }
        if case .mainWindowOwner(let owner) = target,
           !mainWindowOwners.contains(owner) {
            return false
        }
        return true
    }

    private func resolvedPresentationTarget(
        _ target: PurchaseOfferPresentationTarget
    ) -> PurchaseOfferPresentationTarget {
        if target == .mainWindow, let activeMainWindowOwner {
            return .mainWindowOwner(activeMainWindowOwner)
        }
        return target
    }

    private func setOfferPresentation(
        for target: PurchaseOfferPresentationTarget,
        isPresented: Bool
    ) {
        if isPresented {
            guard canPresentOffer(for: target) else { return }
            offerPresentationTarget = target
        } else if offerPresentationTarget == target {
            offerPresentationTarget = nil
            pendingUnlockAction = nil
            pendingUnlockWindowID = nil
        }
    }

    private func completePendingUnlockIfEntitled() {
        guard hasFullAccess else { return }
        let activeTarget = offerPresentationTarget
        offerPresentationTarget = nil
        guard let action = pendingUnlockAction else { return }
        let expectedWindowID = pendingUnlockWindowID
        pendingUnlockAction = nil
        pendingUnlockWindowID = nil
        if let expectedWindowID {
            guard mainWindowOwners.contains(expectedWindowID),
                  activeTarget == .mainWindowOwner(expectedWindowID) else { return }
            // File panels and the export sheet must wait until the purchase sheet has left.
            if visibleOfferWindows.contains(expectedWindowID) {
                actionsAfterDismissal[expectedWindowID] = action
                return
            }
        }
        action()
    }

    // MARK: - Access Checks & Cold-Launch Resolution

    @discardableResult
    public func checkAccessNow() -> Bool {
        reconcileClockNow()
        return hasFullAccess
    }

    @discardableResult
    public func requireFullAccess(
        in target: PurchaseOfferPresentationTarget = .mainWindow,
        onUnlocked: (@MainActor () -> Void)? = nil
    ) -> Bool {
        reconcileClockNow()
        if hasFullAccess {
            return true
        }
        presentOffer(in: target, onUnlocked: onUnlocked)
        return false
    }

    public func ensureAccessResolved() async {
        if isAccessResolved {
            reconcileClockNow()
            return
        }
        await refreshEntitlements()
    }

    // MARK: - Launch, Catalog & Passive Refresh

    public func prepareForLaunch() async {
        if let launchPreparationTask {
            await launchPreparationTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.hasFullAccess {
                self.isAccessResolved = true
                Task { @MainActor [weak self] in
                    await self?.refreshEntitlements()
                }
            } else {
                await self.refreshEntitlements()
            }
            await self.loadProducts()
        }
        launchPreparationTask = task
        await task.value
        launchPreparationTask = nil
    }

    public func loadProducts() async {
        if let catalogTask {
            await catalogTask.value
            return
        }
        catalogGeneration &+= 1
        let generation = catalogGeneration
        isLoadingProducts = true
        productLoadMessageKey = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ids = [
                    OpenLoupeStoreConstants.trialProductID,
                    OpenLoupeStoreConstants.lifetimeProductID
                ]
                let loaded = try await PurchaseDeadline.run(timeout: self.recoveryRequestTimeout) {
                    try await Product.products(for: ids)
                }
                guard self.catalogGeneration == generation else { return }
                self.products = loaded
                if loaded.isEmpty {
                    self.productLoadMessageKey = .productsEmpty
                }
            } catch {
                guard self.catalogGeneration == generation else { return }
                self.productLoadMessageKey = .productsConnectFailed
            }
            guard self.catalogGeneration == generation else { return }
            self.completedCatalogGeneration = generation
            self.isLoadingProducts = false
            self.catalogTask = nil
        }
        catalogTask = task
        await task.value
    }

    public func retryVerification() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        feedbackKey = nil
        verificationRetryTask?.cancel()
        verificationRetryTask = nil
        verificationRetryCount = 0
        verificationRetriesExhausted = false
        await refreshEntitlements(forceNew: true)
        if products.isEmpty {
            await loadProducts()
        }
    }

    @discardableResult
    public func refreshEntitlements(forceNew: Bool = false) async -> Bool {
        await refreshEntitlements(refreshedApp: nil, forceNew: forceNew)
    }

    private func invalidateInFlightEntitlementRefresh() {
        refreshGate.invalidateInFlight()
        entitlementRefreshTask?.cancel()
        entitlementRefreshTask = nil
        entitlementRefreshTaskGeneration = 0
    }

    @discardableResult
    private func refreshEntitlements(
        refreshedApp: AppTransactionObservation?,
        forceNew: Bool = false
    ) async -> Bool {
        if forceNew || refreshedApp != nil {
            invalidateInFlightEntitlementRefresh()
        } else {
            // If an existing refresh is superseded while we wait (e.g. by Transaction.updates or
            // a forced refresh), follow the replacement task so callers never proceed on stale state.
            var hops = 0
            while let existingTask = entitlementRefreshTask, hops < 4 {
                hops += 1
                let accepted = await existingTask.value
                if accepted || Task.isCancelled {
                    return accepted
                }
            }
            if entitlementRefreshTask != nil {
                return false
            }
        }
        let generation = refreshGate.beginNextGeneration()
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            let outcome = await StoreKitObservationAdapter.currentSnapshot(perSourceTimeout: 5.0, refreshedApp: refreshedApp)
            guard !Task.isCancelled, self.refreshGate.shouldAccept(generation: generation) else { return false }
            let nowAfterAwait = Date()

            if outcome.snapshot.hasAnyVerifiedEvidence {
                self.accept(outcome.snapshot, now: nowAfterAwait,
                            iapQueriesComplete: !outcome.hasUnverifiedIAP && !outcome.iapQueryFailed)
            }

            self.iapVerificationErrorKey = outcome.hasUnverifiedIAP ? .verificationUnverified
                : outcome.iapQueryFailed ? .verificationOffline : nil
            if self.retained.hasPermanentAccess {
                self.verificationErrorKey = nil
            } else if outcome.snapshot.hasUnverifiedRelevantTransaction {
                self.verificationErrorKey = .verificationUnverified
            } else if outcome.snapshot.appTransaction == nil {
                self.verificationErrorKey = .verificationOffline
            } else {
                self.verificationErrorKey = self.iapVerificationErrorKey
            }

            self.updateResolution(appTransaction: outcome.snapshot.appTransaction, now: nowAfterAwait)
            if self.pendingUnlockAction != nil {
                self.completePendingUnlockIfEntitled()
            }
            return true
        }
        entitlementRefreshTask = task
        entitlementRefreshTaskGeneration = generation
        let accepted = await task.value
        if entitlementRefreshTaskGeneration == generation {
            entitlementRefreshTask = nil
            entitlementRefreshTaskGeneration = 0
        }
        if !accepted && !Task.isCancelled, let replacement = entitlementRefreshTask {
            return await replacement.value
        }
        return accepted
    }

    private func updateResolution(appTransaction: AppTransactionObservation?, now: Date) {
        // A transient read failure can hide an earlier refund for this owner.
        let waitingForCache = unlockStore != nil && !unlockStoreLoadedCleanly && !retained.hasAnyPersistedEvidence
        if waitingForCache { verificationErrorKey = .verificationOffline }
        isAccessResolved = !waitingForCache && PurchaseAccessPolicy.canResolveAccess(
            record: retained, appTransaction: appTransaction, iapQueriesComplete: iapVerificationErrorKey == nil
        )
        if isAccessResolved {
            if verificationErrorKey == nil, feedbackKey == .verificationUnverified || feedbackKey == .verificationOffline {
                feedbackKey = nil
            }
            verificationRetryCount = 0
            verificationRetriesExhausted = false
            verificationRetryTask?.cancel()
            verificationRetryTask = nil
        } else {
            scheduleVerificationRetryIfNeeded()
        }
        recomputeState(now: now)
    }

    private func scheduleVerificationRetryIfNeeded() {
        guard !isAccessResolved, verificationRetryTask == nil else { return }
        guard verificationRetryCount < 3 else {
            verificationRetriesExhausted = true
            return
        }
        verificationRetriesExhausted = false
        verificationRetryCount += 1
        let delaySeconds = TimeInterval(verificationRetryCount * 5)
        verificationRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.verificationRetryTask = nil
            guard !self.isAccessResolved else { return }
            await self.refreshEntitlements(forceNew: true)
        }
    }

    // MARK: - User-Initiated Actions (Trial IAP, Lifetime IAP, Restore)

    public func startTrial() async {
        guard !isLoading else { return }
        reconcileClockNow()
        guard accessState == .locked else {
            if hasFullAccess {
                completePendingUnlockIfEntitled()
            }
            return
        }
        await purchase(productID: OpenLoupeStoreConstants.trialProductID)
    }

    public func purchaseLifetime() async {
        await purchase(productID: OpenLoupeStoreConstants.lifetimeProductID)
    }

    public func restorePurchases() async {
        guard !isLoading else { return }
        isLoading = true
        feedbackKey = nil
        defer { isLoading = false }

        do {
            try await PurchaseDeadline.run(timeout: recoveryRequestTimeout) {
                try await AppStore.sync()
            }
            try Task.checkCancellation()

            await refreshEntitlements(forceNew: true)
            try Task.checkCancellation()

            // Whenever user does not yet have permanent lifetime access (even if currently in 3-day trial!),
            // explicitly refresh AppTransaction during user-initiated Restore Purchases to recover legacy paid buyers.
            if !accessState.isLifetime {
                guard let refreshedApp = try await PurchaseDeadline.run(timeout: recoveryRequestTimeout, operation: {
                    try await StoreKitObservationAdapter.refreshAppTransaction()
                }) else {
                    feedbackKey = .verificationUnverified
                    return
                }
                try Task.checkCancellation()
                if case .eligible = LegacyPaidAppPolicy.evaluate(refreshedApp) {
                    let now = Date()
                    accept(StoreEntitlementSnapshot(appTransaction: refreshedApp), now: now)
                    verificationErrorKey = accessState.isLifetime ? nil : iapVerificationErrorKey
                    updateResolution(appTransaction: refreshedApp, now: now)
                }
                // Query with the exact receipt returned by Restore. A legacy
                // refund doesn't rule out a later lifetime purchase.
                if !accessState.isLifetime {
                    let converged = await refreshEntitlements(refreshedApp: refreshedApp, forceNew: true)
                    try Task.checkCancellation()
                    if !converged {
                        _ = await refreshEntitlements()
                        try Task.checkCancellation()
                    }
                    if !accessState.isLifetime, let verificationErrorKey {
                        feedbackKey = verificationErrorKey
                        return
                    }
                }
            }

            switch accessState {
            case .lifetime:
                feedbackKey = .restoreSuccess
                completePendingUnlockIfEntitled()
            case .trial:
                feedbackKey = .restoreTrialSuccess
                completePendingUnlockIfEntitled()
            case .trialExpired:
                feedbackKey = .restoreTrialExpired
            case .revoked:
                feedbackKey = .restoreRevoked
            case .locked, .verifying:
                feedbackKey = verificationErrorKey ?? .restoreNotFound
            }
        } catch {
            feedbackKey = PurchaseCancellationCheck.isCancellation(error)
                ? .restoreCancelled
                : .restoreFailed
        }
    }

    private func purchase(productID: String) async {
        guard !isLoading, !accessState.isLifetime, accessState != .verifying else { return }
        isLoading = true
        feedbackKey = nil
        defer { isLoading = false }

        // Recheck paid-app history and both IAPs before opening a purchase sheet.
        // If the refresh was superseded and no accepted snapshot completed, abort instead of using stale state.
        let refreshed = await refreshEntitlements()
        guard !Task.isCancelled else { return }
        if !refreshed {
            let retried = await refreshEntitlements(forceNew: true)
            guard !Task.isCancelled else { return }
            if !retried {
                feedbackKey = verificationErrorKey ?? .verificationOffline
                return
            }
        }
        if accessState.isLifetime {
            feedbackKey = .existingBuyerUnlocked
            completePendingUnlockIfEntitled()
            return
        }
        if let verificationErrorKey {
            feedbackKey = verificationErrorKey
            return
        }

        await ensureProductsLoadedForPurchase()
        guard !Task.isCancelled else { return }

        // StoreKit updates may have unlocked the app while the catalog was loading.
        reconcileClockNow()
        if accessState.isLifetime {
            completePendingUnlockIfEntitled()
            return
        }
        guard isAccessResolved, verificationErrorKey == nil else {
            feedbackKey = verificationErrorKey ?? .verificationOffline
            return
        }
        if productID == OpenLoupeStoreConstants.trialProductID {
            guard accessState == .locked else {
                completePendingUnlockIfEntitled()
                return
            }
            // Re-verify Apple Guideline 3.1.1 terms before purchasing trial:
            // Trial MUST be zero-priced AND lifetime price MUST be loaded and disclosed.
            guard canStartTrialWithDisclosedTerms else {
                feedbackKey = productLoadMessageKey ?? .trialTermsUnavailable
                return
            }
        }

        guard let product = products.first(where: { $0.id == productID }) else {
            feedbackKey = productLoadMessageKey ?? .productUnavailable
            return
        }

        do {
            let result = try await product.purchase()
            let nowAfterPurchase = Date()
            switch result {
            case .success(let verification):
                guard case .verified(let transaction) = verification,
                      let observation = StoreKitObservationAdapter.transactionObservation(from: transaction) else {
                    feedbackKey = .purchaseVerifyFailed
                    return
                }
                // Invalidate any pre-purchase in-flight refresh before accepting the verified purchase,
                // then run a fresh snapshot so late prior-account results can never overwrite it.
                invalidateInFlightEntitlementRefresh()
                accept(StoreEntitlementSnapshot(transactions: [observation]), now: nowAfterPurchase)
                await transaction.finish()
                await refreshEntitlements(forceNew: true)
                if hasFullAccess {
                    completePendingUnlockIfEntitled()
                } else if productID == OpenLoupeStoreConstants.trialProductID,
                          case .trialExpired = accessState {
                    feedbackKey = .trialAlreadyUsed
                }
            case .pending:
                if !accessState.isLifetime {
                    feedbackKey = .pending
                }
            case .userCancelled:
                break
            @unknown default:
                feedbackKey = .purchaseIncomplete
            }
        } catch {
            feedbackKey = PurchaseCancellationCheck.isCancellation(error)
                ? .purchaseCancelled
                : .purchaseFailed
        }
    }

    private func ensureProductsLoadedForPurchase() async {
        if catalogTask == nil && trialProduct != nil && lifetimeProduct != nil { return }
        while !Task.isCancelled {
            await loadProducts()
            if catalogTask == nil && completedCatalogGeneration == catalogGeneration {
                return
            }
        }
    }

    private func invalidateProductCatalog() {
        catalogGeneration &+= 1
        catalogTask?.cancel()
        catalogTask = nil
        completedCatalogGeneration = nil
        products = []
        productLoadMessageKey = nil
        isLoadingProducts = false
    }

    // MARK: - Persistence & State Reconciliation

    private func loadCachedAccessSynchronously() {
        let now = Date()
        if let dir = try? InstallationPurchaseStore.liveDirectory(),
           let store = try? InstallationPurchaseStore.openStore(
                directory: dir,
                storage: keychainStorage,
                receiptURL: Bundle.main.appStoreReceiptURL,
                environment: nil,
                createIfMissing: false
           ) {
            unlockStore = store
            do {
                let saved = try store.load()
                retained.merge(saved)
                unlockStoreLoadedCleanly = true
            } catch is DecodingError {
                unlockStoreLoadedCleanly = true
            } catch PurchaseStorageError.invalidRecord {
                unlockStoreLoadedCleanly = true
            } catch {
                unlockStoreLoadedCleanly = false
            }
            mergeMatchingTrialAnchors(for: store.scope)
        }

        let wasExpiredObserved = retained.trialExpiredObserved
        retained.observeClock(now: now)
        if !wasExpiredObserved && retained.trialExpiredObserved,
           let store = unlockStore, unlockStoreLoadedCleanly {
            try? store.save(retained, now: now)
            persistTrialAnchors(for: store.scope)
        }
        let cachedEntitled = retained.hasPermanentAccess || PurchaseAccessPolicy.state(
            record: retained,
            isAccessResolved: true,
            now: now
        ).hasFullAccess(at: now)
        isAccessResolved = cachedEntitled
        let initialState = PurchaseAccessPolicy.state(
            record: retained,
            isAccessResolved: isAccessResolved,
            now: now
        )
        accessState = initialState
        lastPublishedEntitled = initialState.hasFullAccess(at: now)
        scheduleTrialExpiryTimer(now: now)
    }

    private func mergeMatchingTrialAnchors(for scope: String) {
        for origID in retained.allTrialOriginalIDs {
            if let anchor = try? trialAnchorStore.load(scope: scope, trialOriginalID: origID) {
                retained.mergeTrialAnchor(anchor)
            }
        }
    }

    private func persistTrialAnchors(for scope: String) {
        for anchor in TrialAnchorRecord.anchors(from: retained, environment: scope) {
            try? trialAnchorStore.save(anchor)
        }
    }

    private func accept(_ rawSnapshot: StoreEntitlementSnapshot, now: Date, iapQueriesComplete: Bool = false) {
        // Resolve authoritative environment BEFORE merging so cross-environment transactions
        // (e.g., Sandbox IAP during a Production session) can never mix into memory or Keychain.
        guard let resolvedScope = rawSnapshot.resolvedEnvironment(preferred: verifiedStoreEnvironment) else {
            // No unambiguous environment yet; only reconcile clock on existing state.
            retained.observeClock(now: now)
            recomputeState(now: now)
            return
        }

        let snapshot = rawSnapshot.filtered(to: resolvedScope)
        verifiedStoreEnvironment = resolvedScope

        if unlockStore?.scope != resolvedScope {
            retained = retained.scoped(to: resolvedScope)
            unlockStore = nil
            unlockStoreLoadedCleanly = false
            let shouldCreate = snapshot.hasAnyVerifiedEvidence || retained.hasAnyPersistedEvidence
            if let dir = try? InstallationPurchaseStore.liveDirectory() {
                unlockStore = try? InstallationPurchaseStore.openStore(
                    directory: dir,
                    storage: keychainStorage,
                    receiptURL: Bundle.main.appStoreReceiptURL,
                    environment: resolvedScope,
                    createIfMissing: shouldCreate
                )
            }
        }

        // On a cold start the installation may predate account identifiers.
        // Reconcile the old clock before deciding whether that record is still live.
        if let store = unlockStore, !unlockStoreLoadedCleanly,
           let saved = try? store.load(appTransactionID: retained.appTransactionID, matching: retained, now: now) {
            retained.merge(saved)
            mergeMatchingTrialAnchors(for: resolvedScope)
            unlockStoreLoadedCleanly = true
        }
        let previousOwner = retained.appTransactionID
        retained.observeClock(now: now)
        retained.merge(snapshot, iapQueriesComplete: iapQueriesComplete)
        if let store = unlockStore {
            do {
                retained.merge(try store.load(appTransactionID: retained.appTransactionID, matching: retained, now: now))
                unlockStoreLoadedCleanly = true
            } catch is DecodingError {
                unlockStoreLoadedCleanly = true
            } catch PurchaseStorageError.invalidRecord {
                unlockStoreLoadedCleanly = true
            } catch {
                // Transient Keychain read failure: preserve unread persisted record by refusing to save over it.
                unlockStoreLoadedCleanly = false
            }
        }

        mergeMatchingTrialAnchors(for: resolvedScope)
        retained.observeClock(now: now)

        let hasRelevantRevocation = !snapshot.lifetimeRevocations.isEmpty
            || (retained.legacyPaidRevoked && snapshot.appTransaction?.revocationDate != nil)
            || (!retained.hasPermanentAccess && snapshot.trialTransactions.contains(where: \.isRevoked))

        let selectedNewOwner = retained.appTransactionID != nil && retained.appTransactionID != previousOwner
        if retained.hasAnyPersistedEvidence || selectedNewOwner, let store = unlockStore {
            if unlockStoreLoadedCleanly {
                do {
                    try store.save(retained, now: now)
                } catch {
                    if hasRelevantRevocation {
                        store.invalidate()
                    }
                    logger.error("Failed to persist verified purchase state to Keychain.")
                }
            } else if hasRelevantRevocation {
                store.invalidate()
                logger.error("Invalidated local unlock cache after revocation during transient Keychain read failure.")
            }
        }

        persistTrialAnchors(for: resolvedScope)
        recomputeState(now: now)
    }

    private func reconcileClockNow() {
        let now = Date()
        let beforeExpired = retained.trialExpiredObserved
        retained.observeClock(now: now)

        if retained.trialExpiredObserved && !beforeExpired {
            if let store = unlockStore, retained.hasAnyPersistedEvidence {
                if !unlockStoreLoadedCleanly {
                    // Retry loading cleanly before ever writing back to Keychain.
                    do {
                        retained.merge(try store.load(appTransactionID: retained.appTransactionID, matching: retained, now: now))
                        unlockStoreLoadedCleanly = true
                        retained.observeClock(now: now)
                    } catch is DecodingError {
                        unlockStoreLoadedCleanly = true
                    } catch PurchaseStorageError.invalidRecord {
                        unlockStoreLoadedCleanly = true
                    } catch {
                        unlockStoreLoadedCleanly = false
                    }
                }
                if unlockStoreLoadedCleanly {
                    try? store.save(retained, now: now)
                }
            }
            if let scope = unlockStore?.scope ?? verifiedStoreEnvironment {
                persistTrialAnchors(for: scope)
            }
        }
        recomputeState(now: now)
    }

    private func recomputeState(now: Date) {
        let nextState = PurchaseAccessPolicy.state(
            record: retained,
            isAccessResolved: isAccessResolved,
            now: now
        )
        accessState = nextState
        if nextState.isLifetime, feedbackKey == .pending {
            feedbackKey = nil
        }

        let nowEntitled = nextState.hasFullAccess(at: now)
        if lastPublishedEntitled && !nowEntitled {
            accessRevocationTick &+= 1
        } else if !lastPublishedEntitled && nowEntitled {
            accessRestoredTick &+= 1
        }
        lastPublishedEntitled = nowEntitled
        scheduleTrialExpiryTimer(now: now)
    }

    private func scheduleTrialExpiryTimer(now: Date) {
        trialExpiryTask?.cancel()
        trialExpiryTask = nil
        guard case .trial(_, let endDate) = accessState else { return }
        let sleepNs = PurchaseAccessPolicy.trialExpirySleepNanoseconds(until: endDate, now: now)
        trialExpiryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: sleepNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.trialExpiryTask = nil
            self.reconcileClockNow()
            await self.refreshEntitlements()
        }
    }

    // MARK: - Listeners (Transaction.updates, Storefront, Active, Clock, Wake)

    private func startStoreKitListeners() {
        transactionUpdatesTask = Task { @MainActor [weak self] in
            for await result in Transaction.updates {
                guard let self, !Task.isCancelled else { return }
                if case .verified(let transaction) = result,
                   let observation = StoreKitObservationAdapter.transactionObservation(from: transaction) {
                    // Reject cross-environment updates if authoritative store environment is already established.
                    if let established = self.verifiedStoreEnvironment, observation.environment != established {
                        await transaction.finish()
                        continue
                    }
                    if let owner = observation.appTransactionID, !owner.isEmpty,
                       self.retained.appTransactionID != owner, self.retained.hasAnyPersistedEvidence ||
                       self.retained.appTransactionID != nil {
                        // A delayed update alone cannot select the current account.
                        await self.refreshEntitlements(forceNew: true)
                        if self.retained.appTransactionID == owner { await transaction.finish() }
                        continue
                    }
                    let now = Date()
                    self.invalidateInFlightEntitlementRefresh()
                    self.accept(StoreEntitlementSnapshot(transactions: [observation]), now: now)
                    await transaction.finish()
                    if self.hasFullAccess {
                        self.completePendingUnlockIfEntitled()
                    }
                    await self.refreshEntitlements(forceNew: true)
                }
            }
        }

        storefrontUpdatesTask = Task { @MainActor [weak self] in
            for await _ in Storefront.updates {
                guard let self, !Task.isCancelled else { return }
                guard !self.isLoading else { continue }
                self.invalidateProductCatalog()
                if self.isShowingOffer {
                    await self.loadProducts()
                }
            }
        }
    }

    private func observeSystemLifecycleAndClock() {
        let nc = NotificationCenter.default
        #if os(macOS)
        let active = NSApplication.didBecomeActiveNotification
        let clockChange = Notification.Name.NSSystemClockDidChange
        #else
        let active = UIApplication.didBecomeActiveNotification
        let clockChange = UIApplication.significantTimeChangeNotification
        #endif
        observerTokens.addNotification(
            nc.addObserver(
                forName: active,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.reconcileClockNow()
                    // Returning from Face ID / Touch ID / payment sheet posts didBecomeActive
                    // while purchase/restore is in flight; never wipe products or race refresh then.
                    guard !self.isLoading else { return }
                    await self.refreshEntitlements()
                    if self.isShowingOffer && !self.isLoading {
                        self.invalidateProductCatalog()
                        await self.loadProducts()
                    }
                }
            }
        )

        observerTokens.addNotification(
            nc.addObserver(
                forName: clockChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.reconcileClockNow()
                    await self.refreshEntitlements()
                }
            }
        )

        #if os(macOS)
        observerTokens.addWorkspace(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.reconcileClockNow()
                    await self.refreshEntitlements()
                }
            }
        )
        #endif
    }
}

private final class ObserverTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var notificationTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []

    func addNotification(_ token: NSObjectProtocol) {
        lock.lock()
        notificationTokens.append(token)
        lock.unlock()
    }

    func addWorkspace(_ token: NSObjectProtocol) {
        lock.lock()
        workspaceTokens.append(token)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let ncTokens = notificationTokens
        let wsTokens = workspaceTokens
        notificationTokens.removeAll()
        workspaceTokens.removeAll()
        lock.unlock()
        for token in ncTokens {
            NotificationCenter.default.removeObserver(token)
        }
        #if os(macOS)
        for token in wsTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        #endif
    }
}

#else

/// Open-source GitHub / Apache-2.0 channel stub: zero StoreKit linkage, zero paywall, always unlocked.
@MainActor
@Observable
public final class PurchaseManager {
    public static let shared = PurchaseManager()

    public let isStoreDistributionEnabled = false
    public let accessState: PurchaseAccessState = .lifetime(source: .lifetimePurchase)
    public let isAccessResolved = true
    public let verificationRetriesExhausted = false
    public let accessRevocationTick: UInt64 = 0
    public let accessRestoredTick: UInt64 = 0

    public var hasFullAccess: Bool { true }
    public var isShowingOffer: Bool { false }
    public var isShowingSettingsWindowOffer: Bool {
        get { false }
        set {}
    }

    private init() {}

    public func registerMainWindow(_ owner: UUID) {}
    public func activateMainWindow(_ owner: UUID) {}
    public func unregisterMainWindow(_ owner: UUID) {}
    public func isShowingMainWindowOffer(for owner: UUID) -> Bool { false }
    public func setMainWindowOffer(_ isPresented: Bool, for owner: UUID) {}
    public func presentOffer(
        in target: PurchaseOfferPresentationTarget = .mainWindow,
        onUnlocked: (@MainActor () -> Void)? = nil
    ) {
        onUnlocked?()
    }
    @discardableResult
    public func checkAccessNow() -> Bool { true }
    @discardableResult
    public func requireFullAccess(
        in target: PurchaseOfferPresentationTarget = .mainWindow,
        onUnlocked: (@MainActor () -> Void)? = nil
    ) -> Bool {
        true
    }
    public func ensureAccessResolved() async {}
    public func prepareForLaunch() async {}
}

#endif

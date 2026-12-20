import Foundation
import LavaSecFilterPipeline
import LavaSecKit
import SwiftUI

@MainActor
protocol LavaSecurityPlusHubBridging: AnyObject {
    var hasLavaSecurityPlus: Bool { get }
    func persistPaidPlanFlag(_ isPaid: Bool) throws
}

@MainActor
final class LavaSecurityPlusController: ObservableObject {
    // Starts EMPTY on purpose — it holds offers actually loaded from StoreKit, not the display
    // fallback. The paywall's on-appear guard loads products only while this is empty, and
    // `displayedOffers` substitutes the hardcoded fallback list whenever it's empty, so the UI
    // still shows something before the load completes. Pre-seeding it with the fallback offers (as
    // it was) made `.isEmpty` never true, so `loadLavaSecurityPlusProducts()` never ran and the
    // paywall showed hardcoded fallback prices ($3.99/$29.99) forever instead of live StoreKit
    // prices — and never surfaced the yearly-paid-monthly offer.
    @Published private(set) var lavaSecurityPlusOffers: [LavaSecurityPlusOffer] = []
    @Published private(set) var isLoadingLavaSecurityPlusProducts = false
    @Published private(set) var hasCheckedLavaSecurityPlusEntitlements = false
    @Published private(set) var isRefreshingLavaSecurityPlusEntitlements = false
    /// Expiry of the active auto-renewable Lava Security Plus entitlement (nil when
    /// there is no active entitlement). Drives the subscriber "Expiration" line and
    /// gates the Manage Subscription control.
    @Published private(set) var lavaSecurityPlusExpiresAt: Date?
    @Published private(set) var isPurchasingLavaSecurityPlus = false
    @Published private(set) var lavaSecurityPlusMessage: String?
    @Published private(set) var lavaSecurityPlusMessageIsError = false

    // The StoreKit boundary (products, Transaction.currentEntitlements/updates,
    // purchase/restore). Owned here: `startLavaSecurityPlusStore()` installs its
    // entitlement listener + starts its updates task, and the store cancels that task
    // in ITS deinit when this controller (its only owner) deallocates — the listener
    // and the load task below hold `self` weakly, so nothing keeps the pair alive.
    private let lavaSecurityPlusStore = LavaSecurityPlusStore()

    // The hub outlives this controller (AppViewModel owns it strongly), so an unowned
    // back-reference avoids a retain cycle without weak-optional noise on every call.
    private unowned let hub: any LavaSecurityPlusHubBridging

    init(hub: any LavaSecurityPlusHubBridging) {
        self.hub = hub
    }

    // MARK: - Paywall & billing

    func loadLavaSecurityPlusProducts() async {
        isLoadingLavaSecurityPlusProducts = true
        await lavaSecurityPlusStore.loadProducts()
        lavaSecurityPlusOffers = lavaSecurityPlusStore.offers
        isLoadingLavaSecurityPlusProducts = false
    }

    func refreshLavaSecurityPlusEntitlements() async {
        guard !isRefreshingLavaSecurityPlusEntitlements else {
            return
        }

        isRefreshingLavaSecurityPlusEntitlements = true
        defer {
            isRefreshingLavaSecurityPlusEntitlements = false
        }

        // `.unconfirmed`: this is the bare `currentEntitlements` read (startup + Upgrade screen) with no
        // preceding `AppStore.sync()`, so a negative result must not demote a previously-entitled user.
        let entitlement = await lavaSecurityPlusStore.refreshEntitlements(confidence: .unconfirmed)
        applyLavaSecurityPlusEntitlement(entitlement, confidence: .unconfirmed)
        hasCheckedLavaSecurityPlusEntitlements = true
    }

    func purchaseLavaSecurityPlus(_ offer: LavaSecurityPlusOffer) async {
        guard !isPurchasingLavaSecurityPlus else {
            return
        }

        isPurchasingLavaSecurityPlus = true
        let feedbackID = LavaFeedbackCoordinator.shared.begin("plus.purchase")
        lavaSecurityPlusMessage = nil
        lavaSecurityPlusMessageIsError = false
        defer {
            isPurchasingLavaSecurityPlus = false
        }

        do {
            let result = try await lavaSecurityPlusStore.purchase(
                offer,
                appAccountToken: nil
            )
            lavaSecurityPlusOffers = lavaSecurityPlusStore.offers

            switch result {
            case .purchased(let entitlement):
                LavaFeedbackCoordinator.shared.finish("plus.purchase", feedbackID, entitlement.isActive ? .succeeded : .attentionRequired)
                applyLavaSecurityPlusEntitlement(entitlement, confidence: .confirmed)
                if entitlement.isActive {
                    // The subscriber thank-you section already announces the
                    // active state, so skip the redundant confirmation line.
                    lavaSecurityPlusMessage = nil
                    lavaSecurityPlusMessageIsError = false
                } else {
                    // Producer-side status strings localize AT ASSIGNMENT: the render is a
                    // verbatim Text(variable) on the Upgrade page, which resolves no key
                    // (the i18n round-3 render-path class), and interpolations must be
                    // format keys at the producer.
                    lavaSecurityPlusMessage = "No active Lava Security Plus purchase was found.".lavaLocalized
                    lavaSecurityPlusMessageIsError = true
                }
            case .pending:
                lavaSecurityPlusMessage = "The App Store purchase is pending approval.".lavaLocalized
                lavaSecurityPlusMessageIsError = false
            case .cancelled:
                lavaSecurityPlusMessage = "Purchase cancelled".lavaLocalized
                lavaSecurityPlusMessageIsError = false
            }
        } catch {
            lavaSecurityPlusMessage = "Could not complete purchase: %@".lavaLocalizedFormat(error.localizedDescription)
            LavaFeedbackCoordinator.shared.finish("plus.purchase", feedbackID, .failed, cancelled: error is CancellationError)
            lavaSecurityPlusMessageIsError = true
        }
    }

    func restoreLavaSecurityPlusPurchases() async {
        guard !isPurchasingLavaSecurityPlus else {
            return
        }

        isPurchasingLavaSecurityPlus = true
        let feedbackID = LavaFeedbackCoordinator.shared.begin("plus.restore")
        lavaSecurityPlusMessage = "Checking the App Store for purchases.".lavaLocalized
        lavaSecurityPlusMessageIsError = false
        defer {
            isPurchasingLavaSecurityPlus = false
        }

        do {
            let entitlement = try await lavaSecurityPlusStore.restorePurchases()
            LavaFeedbackCoordinator.shared.finish("plus.restore", feedbackID, entitlement.isActive ? .succeeded : .attentionRequired)
            applyLavaSecurityPlusEntitlement(entitlement, confidence: .confirmed)
            lavaSecurityPlusMessage = entitlement.isActive
                ? "Lava Security Plus is restored.".lavaLocalized
                : "No active Lava Security Plus purchase was found.".lavaLocalized
            lavaSecurityPlusMessageIsError = !entitlement.isActive
        } catch {
            lavaSecurityPlusMessage = "Could not restore purchases: %@".lavaLocalizedFormat(error.localizedDescription)
            LavaFeedbackCoordinator.shared.finish("plus.restore", feedbackID, .failed, cancelled: error is CancellationError)
            lavaSecurityPlusMessageIsError = true
        }
    }

    func clearLavaSecurityPlusMessage() {
        lavaSecurityPlusMessage = nil
        lavaSecurityPlusMessageIsError = false
    }


    // MARK: - Store lifecycle & entitlement application

    /// Called once from the hub's NON-headless init (the entitlement listener persists
    /// the paid flag via the hub, so the headless background-refresh instance must
    /// never install it — see the hub's init gating comment). Installs the listener,
    /// starts the store's Transaction.updates task, and kicks off the initial
    /// product-load + entitlement refresh.
    func startLavaSecurityPlusStore() {
        lavaSecurityPlusOffers = lavaSecurityPlusStore.offers
        lavaSecurityPlusStore.entitlementChanged = { [weak self] entitlement, confidence in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                self.applyLavaSecurityPlusEntitlement(entitlement, confidence: confidence)
            }
        }
        lavaSecurityPlusStore.start()

        Task { [weak self] in
            guard let self else {
                return
            }

            await self.loadLavaSecurityPlusProducts()
            await self.refreshLavaSecurityPlusEntitlements()
        }
    }

    private func applyLavaSecurityPlusEntitlement(
        _ entitlement: LavaSecurityPlusEntitlement,
        confidence: EntitlementReadingConfidence
    ) {
        var hasLavaSecurityPlus = entitlement.isActive
        #if DEBUG || LAVA_QA_TOOLS
        // A locally built QA app has no App Store receipt, so `entitlement.isActive` is false
        // and this sync REVOKES a plan the operator deliberately forced with
        // `-LavaQAForcePaidPlan`. It fired seven times in one device session, each logged only
        // as `chained-upstream-disabled {cause: notEntitled}` from the downstream reconcile —
        // so chaining kept switching itself off mid-test and the cause was two hops away from
        // the symptom. Honour the override rather than fight it.
        //
        // QA-gated and opt-in: without the launch argument this is byte-for-byte the old
        // behaviour, and a Release build cannot reach it at all.
        if !hasLavaSecurityPlus, UserDefaults.standard.bool(forKey: "LavaQAForcePaidPlan") {
            hasLavaSecurityPlus = true
        }
        #endif
        // Only an authoritative (`.confirmed`) reading may demote a previously-entitled user. A bare
        // `currentEntitlements` pass (`.unconfirmed`) that comes back empty is treated as "unknown, keep
        // what's stored", so a cold/unsynced StoreKit cache cannot silently strip a paying subscriber's
        // tier (freezing over-cap filters, dropping Plus UI to Free) or — post-Phase-4 — destructively
        // clear their chaining preference. Mirrors the transient-false guard in
        // `reconcileChainedUpstreamAfterEligibilityChange`. See `EntitlementApplicationPolicy`.
        // pinned: EntitlementApplicationPolicyTests.testAnUnconfirmedEmptyReadingKeepsAPaidUser
        let resolvedHasLavaSecurityPlus = EntitlementApplicationPolicy.resolvedHasLavaSecurityPlus(
            computed: hasLavaSecurityPlus,
            persisted: hub.hasLavaSecurityPlus,
            confidence: confidence)

        // Surface the auto-renewable expiry (before the early-return, so the subscriber UI stays current
        // even when the active flag is unchanged — e.g. a renewal that only moves the expiry date). An
        // active reading sets it; a real demote clears it; but an UNCONFIRMED empty read we are KEEPING as
        // Plus must NOT blank the expiry — that would flash "Plus, no renewal date" on the exact transient
        // this guard exists to absorb — so leave the last-known value untouched.
        if entitlement.isActive {
            if lavaSecurityPlusExpiresAt != entitlement.expiresAt {
                lavaSecurityPlusExpiresAt = entitlement.expiresAt
            }
        } else if !resolvedHasLavaSecurityPlus, lavaSecurityPlusExpiresAt != nil {
            lavaSecurityPlusExpiresAt = nil
        }

        guard hub.hasLavaSecurityPlus != resolvedHasLavaSecurityPlus else {
            return
        }

        // Persist-only through the hub — deliberately NO configuration-reload signal;
        // the rationale lives on the LavaSecurityPlusHubBridging conformance in
        // AppViewModel.swift, with the persist code.
        do {
            try hub.persistPaidPlanFlag(resolvedHasLavaSecurityPlus)
        } catch {
            lavaSecurityPlusMessage = "Could not save plan state: %@".lavaLocalizedFormat(error.localizedDescription)
            lavaSecurityPlusMessageIsError = true
        }
    }

}

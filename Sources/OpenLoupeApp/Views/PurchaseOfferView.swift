#if OPENLOUPE_APPSTORE
import OpenLoupeCore
import StoreKit
import SwiftUI

struct PurchaseOfferView: View {
    private var purchase = PurchaseManager.shared
    private var languageStore = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    headerSection
                    featureListCard
                    disclosureCard
                    actionsSection
                }
                .frame(maxWidth: 500)
                .padding(.horizontal, OpenLoupeDesign.sheetContentInset)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .background(.background)
            .navigationTitle("Purchase & Trial")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 620)
        #endif
        .environment(\.locale, languageStore.effectiveLocale)
    }

    // MARK: - Header (Live Minute-Granularity Refresh While Trial Active)

    private var headerSection: some View {
        VStack(spacing: 10) {
            LoupeMark().frame(width: 76, height: 76)

            VStack(spacing: 4) {
                Text("OpenLoupe")
                    .font(OpenLoupeDesign.workspaceTitleFont)

                if case .trial = purchase.accessState {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(purchase.statusLabel(at: context.date))
                            .font(.headline)
                            .foregroundStyle(statusTint)
                    }
                } else if purchase.accessState == .verifying && purchase.verificationRetriesExhausted {
                    Text("Unable to Verify Purchases")
                        .font(.headline)
                        .foregroundStyle(.orange)
                } else {
                    Text(purchase.statusLabel)
                        .font(.headline)
                        .foregroundStyle(statusTint)
                }
            }

            Text(statusSubtitle)
                .font(OpenLoupeDesign.rowDetailFont)
                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var statusTint: Color {
        switch purchase.accessState {
        case .lifetime:
            return .green
        case .trial, .locked, .verifying:
            return OpenLoupeDesign.primaryTint
        case .trialExpired, .revoked:
            return .orange
        }
    }

    private var statusSubtitle: String {
        switch purchase.accessState {
        case .verifying:
            if purchase.verificationRetriesExhausted {
                return purchase.displayedMessage
                    ?? languageStore.string("Unable to verify App Store purchase status. Check your connection and retry or restore purchases.")
            }
            return languageStore.string("Checking App Store purchase history…")
        case .locked:
            return languageStore.string("Try all features free for 3 days, then unlock permanently with a one-time purchase. No subscription and no automatic charge.")
        case .trial(_, let endDate):
            return languageStore.format(
                "All features are unlocked until %@. Your trial will not auto-renew or charge automatically.",
                purchase.formattedExpirationDate(endDate)
            )
        case .trialExpired:
            return languageStore.string("Your 3-day free trial has ended. Opening new slides, screenshots, and snapshot exports are paused until you unlock permanently.")
        case .revoked:
            return languageStore.string("Your previous purchase was refunded or revoked. Opening new slides, screenshots, and snapshot exports are paused.")
        case .lifetime(let source):
            switch source {
            case .lifetimePurchase:
                return languageStore.string("All features are permanently unlocked for this Apple Account.")
            case .legacyPaidApp:
                return languageStore.string("Thank you for purchasing OpenLoupe previously. All features remain permanently unlocked.")
            }
        }
    }

    // MARK: - Included Features

    private var captureDescription: String {
        #if os(iOS)
        "Viewport, marquee region, fixed pixel or µm frame"
        #else
        "Viewport, marquee region, fixed px / µm viewfinder, sequential folder auto-save & clipboard"
        #endif
    }

    private var featureListCard: some View {
        VStack(spacing: 0) {
            featureRow(
                title: "Native Whole-Slide Viewing",
                detail: "3DHISTECH MRXS, Aperio SVS, Hamamatsu NDPI, OME-TIFF & BigTIFF",
                systemImage: "doc.viewfinder"
            )
            Divider().padding(.leading, 40)
            featureRow(
                title: "Metal GPU Multiplex Fluorescence",
                detail: "Unlimited channels, pseudocolor presets, Solo mode, levels, gamma & Auto-Contrast",
                systemImage: "sparkles"
            )
            Divider().padding(.leading, 40)
            featureRow(
                title: "Consistent Scientific Capture",
                detail: captureDescription,
                systemImage: "viewfinder"
            )
            Divider().padding(.leading, 40)
            featureRow(
                title: "Lossless High-Res Snapshot Export",
                detail: "1×–4× PNG & TIFF export with calibrated µm scale bar",
                systemImage: "arrow.down.doc"
            )
        }
        .workspaceSectionCard(padding: 14)
    }

    private func featureRow(title: String, detail: String, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(OpenLoupeDesign.primaryTint)
                .frame(width: 26)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(languageStore.string(title))
                    .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                Text(languageStore.string(detail))
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)

            Spacer(minLength: 0)

            Image(systemName: "checkmark")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Guideline 3.1.1 Clear Pre-Trial Terms Disclosure

    @ViewBuilder
    private var disclosureCard: some View {
        if !purchase.accessState.isLifetime {
            VStack(alignment: .leading, spacing: 6) {
                Text("Trial & Purchase Details")
                    .font(OpenLoupeDesign.rowDetailFont.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(disclosureBody)
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .workspaceSectionCard(padding: 12)
        }
    }

    private var disclosureBody: String {
        #if os(iOS)
        if let price = purchase.lifetimeProduct?.displayPrice {
            return languageStore.format("Confirm the free trial to start 72 hours of full access. Opening new slides, screenshots, clipboard copy, and exporting pause when it ends. Unlock permanently for %@. No automatic charge or renewal.", price)
        }
        return languageStore.string("Try all features free for 3 days, then unlock permanently with a one-time purchase. No subscription and no automatic charge.")
        #else
        if let price = purchase.lifetimeProduct?.displayPrice {
            return languageStore.format(
                "• Duration: 3 days (72 hours) of full access after confirming the free 3-day Trial in-app purchase (no payment charged).\n• When the trial ends: opening new slides, screenshots, clipboard copy, and snapshot exports are paused; Settings, Restore Purchases, and closing open slides remain available.\n• After trial: one-time purchase of %@ permanently unlocks all features with no subscription and no automatic renewal.",
                price
            )
        }
        return languageStore.string(
            "• Duration: 3 days (72 hours) of full access after confirming the free 3-day Trial in-app purchase (no payment charged).\n• When the trial ends: opening new slides, screenshots, clipboard copy, and snapshot exports are paused; Settings, Restore Purchases, and closing open slides remain available.\n• After trial: one-time lifetime purchase permanently unlocks all features with no subscription and no automatic renewal."
        )
        #endif
    }

    // MARK: - Purchase, Trial & Restore Actions

    private var actionsSection: some View {
        VStack(spacing: 10) {
            if purchase.accessState == .verifying {
                VStack(spacing: 8) {
                    if !purchase.verificationRetriesExhausted {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Checking App Store purchase history…")
                                .font(OpenLoupeDesign.rowDetailFont)
                                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        }

                        Button {
                            Task { await purchase.retryVerification() }
                        } label: {
                            Text("Retry Verification")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                        .softCapsuleActionButton(controlSize: .regular, expandWidth: true)
                        .disabled(purchase.isLoading)
                    } else {
                        Button {
                            Task { await purchase.retryVerification() }
                        } label: {
                            Text("Retry Verification")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                        .prominentCapsuleActionButton(controlSize: .large, expandWidth: true)
                        .disabled(purchase.isLoading)
                    }
                }
                .padding(.vertical, 6)
            }

            if purchase.accessState == .locked {
                Button {
                    Task { await purchase.startTrial() }
                } label: {
                    Text(purchase.trialButtonTitle)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .prominentCapsuleActionButton(controlSize: .large, expandWidth: true)
                .disabled(purchase.isLoading || purchase.isLoadingProducts || !purchase.canStartTrialWithDisclosedTerms)
                .accessibilityIdentifier("purchase.trial")
            }

            if !purchase.accessState.isLifetime && purchase.accessState != .verifying {
                if !purchase.isLoadingProducts && (purchase.lifetimeProduct == nil
                    || (purchase.accessState == .locked && !purchase.canStartTrialWithDisclosedTerms)) {
                    Button {
                        Task { await purchase.loadProducts() }
                    } label: {
                        Text("Reload App Store Pricing")
                            .fontWeight(.medium)
                            .frame(maxWidth: .infinity)
                    }
                    .softCapsuleActionButton(controlSize: .regular, expandWidth: true)
                    .disabled(purchase.isLoading)
                }
                if purchase.accessState == .locked {
                    Button {
                        Task { await purchase.purchaseLifetime() }
                    } label: {
                        Text(purchase.lifetimeButtonTitle)
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .softCapsuleActionButton(controlSize: .large, expandWidth: true)
                    .disabled(purchase.isLoading || purchase.isLoadingProducts || purchase.lifetimeProduct == nil)
                    .accessibilityIdentifier("purchase.buy")
                } else {
                    Button {
                        Task { await purchase.purchaseLifetime() }
                    } label: {
                        Text(purchase.lifetimeButtonTitle)
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .prominentCapsuleActionButton(controlSize: .large, expandWidth: true)
                    .disabled(purchase.isLoading || purchase.isLoadingProducts || purchase.lifetimeProduct == nil)
                    .accessibilityIdentifier("purchase.buy")
                }
            } else if purchase.accessState.isLifetime {
                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .prominentCapsuleActionButton(controlSize: .large, expandWidth: true)
            }

            Button {
                Task { await purchase.restorePurchases() }
            } label: {
                Text("Restore Purchases")
                    .font(OpenLoupeDesign.rowTitleFont.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(OpenLoupeDesign.primaryTint)
            .disabled(purchase.isLoading)
            .accessibilityIdentifier("purchase.restore")

            if purchase.isLoading || purchase.isLoadingProducts {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(purchase.isLoading ? "Processing…" : "Loading App Store prices…")
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                }
                .padding(.top, 2)
            }

            if let message = purchase.displayedMessage {
                Text(message)
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("One-time purchase. Restore a lifetime unlock or an eligible Mac purchase with the same Apple Account.")
                .font(.caption)
                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }
}
#endif

import ActivityKit
import AppIntents
import LavaSecKit
import SwiftUI
import UIKit
import WidgetKit

@main
struct LavaSecWidgetBundle: WidgetBundle {
    var body: some Widget {
        LavaProtectionLiveActivityWidget()
    }
}

struct LavaProtectionLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LavaActivityAttributes.self) { context in
            LavaLiveActivityLockScreenView(state: context.state, activityID: context.activityID, isStale: context.isStale)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    LavaLiveActivityExpandedView(state: context.state, activityID: context.activityID, isStale: context.isStale)
                }
            } compactLeading: {
                LavaLiveActivityCompactGuardianView(state: context.state)
            } compactTrailing: {
                LavaLiveActivityStatusGlyphView(state: context.state, fontSize: LavaIconSize.control)
            } minimal: {
                LavaLiveActivityStatusGlyphView(state: context.state, fontSize: LavaIconSize.small)
            }
            .keylineTint(context.state.shieldStyle.dynamicIslandStatusGlyphColor.opacity(0.55))
        }
    }

}

private struct LavaLiveActivityCompactGuardianView: View {
    let state: LavaActivityAttributes.ContentState

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { timeline in
            let protectionState = state.effectiveProtectionState(now: timeline.date)
            // Read the app-language pin PER RENDER (every 1 s timeline tick): the widget
            // process resolves its own bundle to the SYSTEM language — it never inherits
            // the app's per-app language override — and it outlives reboots. A pre-unlock
            // render reads the locked suite as nil and falls back to ambient; the first
            // post-unlock tick reads the pin and the activity self-heals in ≤1 s without a
            // process restart (incident plan Phase 3, lavasec-infra
            // plans/2026-07-14-reboot-first-unlock-data-reset-incident-plan.md).
            let languageCode = LavaNotificationLanguage.pinnedCode(in: LavaSecAppGroup.sharedDefaults)
            SoftShieldGuardian(
                size: 22,
                state: protectionState.guardianState,
                animates: false,
                minimumFeatureScale: 0.42,
                maskExpressionWhenPrivacyRedacted: true,
                keepsShieldVisibleWhenRedacted: true,
                shieldStyle: state.shieldStyle
            )
            .frame(width: 24, height: 24, alignment: .center)
            // The compact trailing glyph is labeled for VoiceOver; the mascot was
            // not, leaving the compactLeading element unlabeled.
            .accessibilityLabel(Self.accessibilityLabel(for: protectionState, languageCode: languageCode))
        }
    }

    private static func accessibilityLabel(
        for protectionState: LavaActivityAttributes.ProtectionState,
        languageCode: String?
    ) -> String {
        switch protectionState {
        case .on:
            LavaCoreStrings.localized("widget.state.on", languageCode: languageCode)
        case .paused:
            LavaCoreStrings.localized("widget.state.paused", languageCode: languageCode)
        case .restarting:
            LavaCoreStrings.localized("widget.a11y.restarting", languageCode: languageCode)
        }
    }
}

private struct LavaLiveActivityStatusGlyphView: View {
    let state: LavaActivityAttributes.ContentState
    let fontSize: CGFloat

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { timeline in
            let protectionState = state.effectiveProtectionState(now: timeline.date)
            // Per-render pin read — see LavaLiveActivityCompactGuardianView for the full
            // rationale (system-language widget process; ≤1 s post-unlock self-heal).
            let languageCode = LavaNotificationLanguage.pinnedCode(in: LavaSecAppGroup.sharedDefaults)
            Image(systemName: statusSymbolName(for: protectionState))
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(state.shieldStyle.dynamicIslandStatusGlyphColor)
                .accessibilityLabel(statusAccessibilityLabel(for: protectionState, languageCode: languageCode))
        }
    }

    private func statusSymbolName(for protectionState: LavaActivityAttributes.ProtectionState) -> String {
        switch protectionState {
        case .on:
            "checkmark"
        case .paused:
            "pause.fill"
        case .restarting:
            "arrow.triangle.2.circlepath"
        }
    }

    private func statusAccessibilityLabel(
        for protectionState: LavaActivityAttributes.ProtectionState,
        languageCode: String?
    ) -> String {
        switch protectionState {
        case .on:
            LavaCoreStrings.localized("widget.status.on", languageCode: languageCode)
        case .paused:
            LavaCoreStrings.localized("widget.status.paused", languageCode: languageCode)
        case .restarting:
            LavaCoreStrings.localized("widget.status.restarting", languageCode: languageCode)
        }
    }
}

private struct LavaLiveActivityLockScreenView: View {
    let state: LavaActivityAttributes.ContentState
    let activityID: String
    let isStale: Bool

    var body: some View {
        LavaLiveActivityExpandedView(state: state, activityID: activityID, isStale: isStale)
            .padding(16)
    }
}

private struct LavaLiveActivityExpandedView: View {
    let state: LavaActivityAttributes.ContentState
    let activityID: String
    let isStale: Bool

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { timeline in
            let protectionState = state.effectiveProtectionState(now: timeline.date)
            let canRestart = !isStale && LavaSecAppGroup.readProtectionStatusPublication()?
                .displaysReconnect(clock: ProtectionStatusPublicationClock.capture()) == true
            // Per-render pin read — see LavaLiveActivityCompactGuardianView for the full
            // rationale (system-language widget process; ≤1 s post-unlock self-heal).
            let languageCode = LavaNotificationLanguage.pinnedCode(in: LavaSecAppGroup.sharedDefaults)
            HStack(alignment: .center, spacing: LavaLiveActivityStyle.expandedMascotContentSpacing) {
                SoftShieldGuardian(
                    size: 76,
                    state: protectionState.guardianState,
                    animates: false,
                    maskExpressionWhenPrivacyRedacted: true,
                    keepsShieldVisibleWhenRedacted: true,
                    shieldStyle: state.shieldStyle
                )
                .frame(width: 82, height: 86)
                // Decorative mascot: the protection state is already carried by the title
                // text below and the Dynamic Island status glyph, so keep the duplicate
                // out of VoiceOver rather than announcing an unlabeled image.
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 10) {
                    Text(expandedTitle(for: protectionState, languageCode: languageCode))
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        // The title is this surface's protection-state readout; expose it as a
                        // header so VoiceOver announces the state as the heading of the activity.
                        .accessibilityAddTraits(.isHeader)

                    // Action row. The Dynamic Island is reliable for user-initiated
                    // actions (a tap wakes the app to run the intent) even though it
                    // can't keep connectivity status fresh, so it leads with actions,
                    // not status.
                    Group {
                        switch protectionState {
                        case .on:
                            if !state.pauseRequiresAuthentication {
                                // Pause is the primary action and takes the row; Restart
                                // recedes to a small secondary icon beside it.
                                HStack(spacing: LavaLiveActivityStyle.expandedActionButtonSpacing) {
                                    if let confirmation = state.pauseConfirmation,
                                       !isStale,
                                       confirmation.accepts(token: confirmation.token, now: timeline.date) {
                                        confirmPauseButton(confirmation: confirmation, languageCode: languageCode)
                                    } else {
                                        pauseButton(
                                            title: pauseButtonTitle(forMinutes: state.pauseMinutes, languageCode: languageCode),
                                            accessibilityLabel: pauseButtonAccessibilityLabel(forMinutes: state.pauseMinutes, languageCode: languageCode)
                                        )
                                    }
                                    if canRestart {
                                        restartIconButton(languageCode: languageCode)
                                    }
                                }
                            } else if canRestart {
                                // Pause is locked behind authentication, so Restart stands
                                // alone — promote it to a full labelled control.
                                restartLabeledButton(languageCode: languageCode)
                            }
                        case .paused:
                            // The only meaningful action is Resume; it fills the row.
                            resumeButton(languageCode: languageCode)
                        case .restarting:
                            // Restart is in progress — the title carries the status and no
                            // action is offered until it settles.
                            EmptyView()
                        }
                    }
                    .padding(.trailing, LavaLiveActivityStyle.expandedActionTrailingInset)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .activityBackgroundTint(LavaLiveActivityStyle.lockScreenBackgroundTint)
        .activitySystemActionForegroundColor(LavaLiveActivityStyle.lavaGreen)
    }

    // Duration-only short title ("15分" / "15 min"): the pause.fill glyph carries the verb, so the
    // full phrase only crowded the squeezed action row (it shares the row with the Restart icon)
    // and truncated in longer locales. This is the #423 intent, restored AFTER the 2026-07-21 ja
    // investigation settled the real constraint: the Live Activity button renderer draws short
    // SPACE-LESS ja text runs as a bare "…", so the ja short value carries a deliberate,
    // test-pinned TRAILING space ("%d分 " — mirroring the ja resume value; the internally-spaced
    // "%d 分" variant regressed to "15…" on device because its space made a break point whose
    // final bare-分 segment collapsed the same way — see the ja catalog comment and
    // LavaCoreStringsTests). Record: lavasec-infra
    // plans/2026-07-21-live-activity-ja-label-probe-removal-contract.md.
    private func pauseButtonTitle(forMinutes minutes: Int, languageCode: String?) -> String {
        LavaCoreStrings.localizedFormat("widget.action.pauseForMinutesShort", languageCode: languageCode, minutes)
    }

    // Dropping the visible verb is a VISUAL space fix, not an accessibility one: VoiceOver hears
    // the full "Pause for N min" phrase (below), so the glyph-only shorthand never reaches
    // assistive tech. Safe to resolve separately per the settled investigation: the a11y label is
    // never DRAWN (the renderer quirk only affects drawn short space-less ja values), and the
    // full phrase contains a space in every locale regardless (Codex on #437).
    // pinned: AccessibilityLiveActivitySourceTests.testPauseButtonCarriesLocalizedAccessibilityLabel
    private func pauseButtonAccessibilityLabel(forMinutes minutes: Int, languageCode: String?) -> String {
        LavaCoreStrings.localizedFormat("widget.action.pauseForMinutes", languageCode: languageCode, minutes)
    }

    @ViewBuilder
    private func pauseButton(title: String, accessibilityLabel: String) -> some View {
        Button(intent: PauseLavaProtectionIntent(activityID: activityID)) {
            pauseActivityActionLabel(title)
        }
        .controlSize(.regular)
        .tint(LavaLiveActivityStyle.lavaGreen)
        .buttonBorderShape(.roundedRectangle(radius: LavaLiveActivityStyle.expandedActionButtonCornerRadius))
        // Speak the full localized "Pause for N min" phrase as the button's VoiceOver label so the
        // primary control names its ACTION — the duration-only visible title alone would announce
        // "15 分, button" with no verb, and the decorative pause glyph is not announced.
        .accessibilityLabel(accessibilityLabel)
    }

    private func confirmPauseButton(confirmation: LiveActivityPauseConfirmation, languageCode: String?) -> some View {
        Button(intent: ConfirmLavaProtectionPauseIntent(token: confirmation.token, activityID: activityID)) {
            liveActivityActionLabel(LavaCoreStrings.localized("widget.action.confirmPause", languageCode: languageCode))
                .foregroundStyle(LavaLiveActivityStyle.confirmPauseForeground)
        }
        .accessibilityLabel(
            LavaCoreStrings.localized("widget.action.confirmPause", languageCode: languageCode)
                + ": " + pauseButtonAccessibilityLabel(forMinutes: state.pauseMinutes, languageCode: languageCode)
        )
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .tint(LavaLiveActivityStyle.confirmPauseBackground)
        .buttonBorderShape(.roundedRectangle(radius: LavaLiveActivityStyle.expandedActionButtonCornerRadius))
    }

    @ViewBuilder
    private func resumeButton(languageCode: String?) -> some View {
        Button(intent: ResumeLavaProtectionIntent()) {
            liveActivityActionLabel(LavaCoreStrings.localized("widget.action.resume", languageCode: languageCode))
        }
        .controlSize(.regular)
        .tint(LavaLiveActivityStyle.lavaGreen)
        .buttonBorderShape(.roundedRectangle(radius: LavaLiveActivityStyle.expandedActionButtonCornerRadius))
    }

    // Secondary recovery control shown beside Pause: a small grey icon so it never
    // competes with the primary green Pause. Reuses the existing reconnect command
    // (a full tunnel stop→start); a tap wakes the app to run it even from a locked
    // state, which is why the Dynamic Island can offer it reliably.
    @ViewBuilder
    private func restartIconButton(languageCode: String?) -> some View {
        Button(intent: ReconnectLavaProtectionIntent()) {
            Image(systemName: "arrow.clockwise")
                .font(.system(
                    size: LavaLiveActivityStyle.expandedActionSymbolFontSize,
                    weight: .semibold,
                    design: .rounded
                ))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .accessibilityLabel(LavaCoreStrings.localized("widget.action.restart", languageCode: languageCode))
        }
        .controlSize(.small)
        .tint(LavaLiveActivityStyle.lavaSecondaryGray)
        .buttonBorderShape(.roundedRectangle(radius: LavaLiveActivityStyle.expandedActionButtonCornerRadius))
    }

    // When Pause is locked behind authentication, Restart is the only action, so it
    // gets a full labelled button — still grey/secondary so it reads as recovery
    // rather than a primary control.
    @ViewBuilder
    private func restartLabeledButton(languageCode: String?) -> some View {
        Button(intent: ReconnectLavaProtectionIntent()) {
            restartActivityActionLabel(LavaCoreStrings.localized("widget.action.restart", languageCode: languageCode))
        }
        .controlSize(.regular)
        .tint(LavaLiveActivityStyle.lavaSecondaryGray)
        .buttonBorderShape(.roundedRectangle(radius: LavaLiveActivityStyle.expandedActionButtonCornerRadius))
    }

    // Pre-#423 label bodies, restored verbatim for the bisection — see the revert rationale on
    // pauseButtonTitle. The #427/#428/#431 modifier changes are deliberately absent: none of them
    // cured the ja field failure, and the experiment's value is a one-variable delta from the
    // state that provably rendered ja.
    private func restartActivityActionLabel(_ title: String) -> some View {
        HStack(spacing: LavaLiveActivityStyle.expandedActionLabelSpacing) {
            Image(systemName: "arrow.clockwise")
                .font(.system(
                    size: LavaLiveActivityStyle.expandedActionSymbolFontSize,
                    weight: .semibold,
                    design: .rounded
                ))

            Text(title)
                .font(.system(
                    size: LavaLiveActivityStyle.expandedActionFontSize,
                    weight: .semibold,
                    design: .rounded
                ))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private func pauseActivityActionLabel(_ title: String) -> some View {
        HStack(spacing: LavaLiveActivityStyle.expandedActionLabelSpacing) {
            Image(systemName: "pause.fill")
                .font(.system(
                    size: LavaLiveActivityStyle.expandedActionSymbolFontSize,
                    weight: .semibold,
                    design: .rounded
                ))

            Text(title)
                .font(.system(
                    size: LavaLiveActivityStyle.expandedActionFontSize,
                    weight: .semibold,
                    design: .rounded
                ))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private func liveActivityActionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(
                size: LavaLiveActivityStyle.expandedActionFontSize,
                weight: .semibold,
                design: .rounded
            ))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
    }

    private func expandedTitle(
        for protectionState: LavaActivityAttributes.ProtectionState,
        languageCode: String?
    ) -> String {
        switch protectionState {
        case .on:
            LavaCoreStrings.localized("widget.state.on", languageCode: languageCode)
        case .paused:
            LavaCoreStrings.localized("widget.state.paused", languageCode: languageCode)
        case .restarting:
            LavaCoreStrings.localized("widget.state.restartingTitle", languageCode: languageCode)
        }
    }
}

private enum LavaLiveActivityStyle {
    static let expandedMascotContentSpacing: CGFloat = 12
    // Gap between the primary Pause button and the secondary Restart icon when both
    // are shown in the On state.
    static let expandedActionButtonSpacing: CGFloat = 12
    // Balance the visible mascot's leading margin and keep every action state's
    // trailing edge aligned, including the combined Pause/Restart row.
    static let expandedActionTrailingInset: CGFloat = 12

    static let expandedActionFontSize: CGFloat = 16
    static let expandedActionSymbolFontSize: CGFloat = 15
    static let expandedActionLabelSpacing: CGFloat = 8
    static let expandedActionButtonCornerRadius: CGFloat = 14

    static let lockScreenBackgroundTint = Color(
        uiColor: UIColor { traits in
            let alpha: CGFloat = traits.userInterfaceStyle == .dark ? 0.34 : 0.52
            return UIColor.systemBackground.withAlphaComponent(alpha)
        }
    )

    // The same two native action colors drive the adaptive tint and the reversed
    // Confirm treatment; do not introduce a separate palette for confirmation.
    static let actionLightGreen = UIColor(red: 0.45, green: 0.86, blue: 0.63, alpha: 1)
    static let actionStrongGreen = UIColor(red: 0.12, green: 0.40, blue: 0.28, alpha: 1)
    static let lavaGreen = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? actionLightGreen : actionStrongGreen
        }
    )

    // Pause uses the native tinted button fill. Confirm promotes that existing tint
    // to a prominent light fill and uses the strong role for its text in both modes.
    static let confirmPauseBackground = Color(uiColor: actionLightGreen)
    static let confirmPauseForeground = Color(uiColor: actionStrongGreen)

    // Muted neutral tint for the secondary Restart control so it reads as recovery,
    // not a primary action, against the prominent green Pause/Resume.
    static let lavaSecondaryGray = Color(
        uiColor: UIColor { traits in
            let white: CGFloat = traits.userInterfaceStyle == .dark ? 0.62 : 0.46
            return UIColor(white: white, alpha: 1)
        }
    )
}

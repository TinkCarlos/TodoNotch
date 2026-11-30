import SwiftUI
import TodoNotchCore

// MARK: - Option A Theme Tokens (Precision Graphite Top-Light Cockpit)

private enum ThemeA {
    static let canvasBg = Color(red: 11/255, green: 12/255, blue: 15/255)
    static let panelTop = Color(red: 20/255, green: 23/255, blue: 31/255)
    static let panelBottom = Color(red: 16/255, green: 18/255, blue: 24/255)
    static let barBg = Color(red: 14/255, green: 16/255, blue: 22/255)
    static let recessedBg = Color(red: 10/255, green: 11/255, blue: 14/255)

    static let hairline = Color.white.opacity(0.065)
    static let outerBorder = Color.white.opacity(0.11)
    static let topHighlight = Color.white.opacity(0.13)

    static let cobalt = Color(red: 59/255, green: 130/255, blue: 246/255)     // #3B82F6
    static let cobaltSoft = Color(red: 59/255, green: 130/255, blue: 246/255).opacity(0.18)
    static let cobaltText = Color(red: 147/255, green: 197/255, blue: 253/255)
    static let emerald = Color(red: 34/255, green: 197/255, blue: 94/255)     // #22C55E
    static let amber = Color(red: 245/255, green: 158/255, blue: 11/255)      // #F59E0B
    static let coralRed = Color(red: 239/255, green: 68/255, blue: 68/255)    // #EF4444

    static let textPrimary = Color(red: 243/255, green: 244/255, blue: 246/255)
    static let textSecondary = Color(red: 156/255, green: 163/255, blue: 175/255)
    static let textMuted = Color(red: 107/255, green: 114/255, blue: 128/255)
    static let zeroAlert = Color(red: 139/255, green: 147/255, blue: 163/255)
    static let controlBorder = Color.white.opacity(0.20)
    static let dropdownBg = Color(red: 23/255, green: 27/255, blue: 37/255)
}

// MARK: - Tactile Button Style (Respects Reduce Motion)

struct TactilePressStyle: ButtonStyle {
    var scale: CGFloat = 0.96
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect((configuration.isPressed && !reduceMotion) ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: configuration.isPressed)
    }
}

// MARK: - Notch / Top-Bar Pill (0px downward protrusion preserved)

struct NotchPillView: View {
    @ObservedObject var vm: AppViewModel
    let physicalNotchWidth: CGFloat
    let earWidth: CGFloat
    let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if physicalNotchWidth > 0 {
                HStack(spacing: 0) {
                    RobotFaceView(presentation: vm.robotPresentation, placement: .notch)
                        .frame(width: earWidth)

                    Spacer().frame(width: physicalNotchWidth)

                    badge(width: earWidth, checkmarkSize: 10.5)
                }
            } else {
                HStack(spacing: 6) {
                    RobotFaceView(presentation: vm.robotPresentation, placement: .external)
                    badge(width: 32, checkmarkSize: 10)
                }
                .padding(.horizontal, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 11,
                bottomTrailingRadius: 11,
                topTrailingRadius: 0
            )
            .fill(Color.black)
        )
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
        .preferredColorScheme(.dark)
    }

    private func badge(width: CGFloat, checkmarkSize: CGFloat) -> some View {
        Group {
            if vm.totalBadgeCount > 0 {
                Text(verbatim: String(vm.totalBadgeCount))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundColor(vm.hasUnreadSevereAlerts ? ThemeA.coralRed : ThemeA.amber)
                    .contentTransition(reduceMotion ? .identity : .numericText())
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: checkmarkSize, weight: .bold))
                    .foregroundColor(ThemeA.emerald)
            }
        }
        .frame(width: width)
        .accessibilityLabel(Text("\(vm.totalBadgeCount)"))
    }
}

// MARK: - 5s Non-Activating Light Toast with Dynamic Countdown Bar

struct LightToastView: View {
    @ObservedObject var vm: AppViewModel
    let onOpenMain: () -> Void

    static let navigationSize = CGSize(width: 400, height: 108)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 1.0

    var body: some View {
        Group {
            if let notice = vm.desktopNavigationToast {
                navigationNotice(title: notice.title, message: notice.message, presentation: notice.presentation)
                    .frame(width: Self.navigationSize.width, height: Self.navigationSize.height)
            } else {
                completionToast
            }
        }
        .background(
            LinearGradient(
                colors: [Color(red: 23/255, green: 26/255, blue: 34/255), Color(red: 17/255, green: 19/255, blue: 25/255)],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(0.97)
        )
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [vm.toastHovered ? ThemeA.cobalt.opacity(0.65) : ThemeA.topHighlight, ThemeA.hairline],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        )
        .preferredColorScheme(.dark)
    }

    private func navigationNotice(
        title: String, message: String, presentation: DesktopNavigationRules.Presentation
    ) -> some View {
        let error = presentation == .errorToast
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: error ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(error ? ThemeA.coralRed : ThemeA.amber)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ThemeA.textPrimary)
                Text(message).font(.system(size: 11))
                    .foregroundStyle(ThemeA.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if presentation == .accessibilityToast {
                    Button(L10n.taskNavigationOpenSettings(vm.activeLanguage)) {
                        vm.openAccessibilitySettings()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11, weight: .medium))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: vm.dismissDesktopNavigationToast) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ThemeA.textSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.taskNavigationDismiss(vm.activeLanguage))
            .help(L10n.taskNavigationDismiss(vm.activeLanguage))
        }
        .padding(.horizontal, 14)
    }

    private var completionToast: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(ThemeA.emerald)
                    .frame(width: 22, height: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(vm.toastTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(ThemeA.textPrimary)
                            .lineLimit(1)
                        if vm.toastCoalescedCount > 0 {
                            Text("+\(vm.toastCoalescedCount)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(ThemeA.emerald)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(ThemeA.emerald.opacity(0.16))
                                .overlay(Capsule().stroke(ThemeA.emerald.opacity(0.32), lineWidth: 0.75))
                                .clipShape(Capsule())
                        }
                    }
                    Text(vm.toastSummary)
                        .font(.system(size: 11))
                        .foregroundColor(ThemeA.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ThemeA.textMuted)
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)

            // Dynamic 5s / 2s countdown bar
            GeometryReader { geo in
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [ThemeA.cobalt, ThemeA.emerald],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(0, geo.size.width * progress), height: 2)
            }
            .frame(height: 2)
        }
        .frame(width: 360, height: 52)
        .contentShape(Rectangle())
        .onAppear { restartCountdown(duration: 5.0) }
        .onChange(of: vm.toastToken) { _, _ in restartCountdown(duration: 5.0) }
        .onChange(of: vm.toastHovered) { _, hovered in
            if hovered {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    progress = 1.0
                }
            } else if vm.toastVisible {
                restartCountdown(duration: 2.0)
            }
        }
        .onTapGesture {
            vm.dismissToastNow()
            onOpenMain()
        }
        .onHover { vm.setToastHovered($0) }
    }

    private func restartCountdown(duration: TimeInterval) {
        progress = 1.0
        guard !reduceMotion else { return }
        let token = vm.toastToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            guard vm.toastToken == token, vm.desktopNavigationToast == nil, !vm.toastHovered else { return }
            withAnimation(.linear(duration: duration)) {
                progress = 0.0
            }
        }
    }
}

// MARK: - Main Overlay Panel (Option A: Precision Graphite Top-Light Cockpit)

struct MainOverlayView: View {
    @ObservedObject var vm: AppViewModel
    let onClose: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabNS
    @Namespace private var filterNS

    @State private var activeTab: Int
    @State private var expandedTaskKey: String? = nil
    @State private var expandedPausedSources: Set<TaskSource> = []
    @FocusState private var settingsFieldFocus: SettingsField?
    @State private var healthHovered = false
    @State private var selectedSourceFilter: TaskSource? = nil
    @State private var refreshSpinCount = 0

    init(vm: AppViewModel, initialTab: Int = 0, onClose: @escaping @MainActor () -> Void) {
        self.vm = vm
        self.onClose = onClose
        self._activeTab = State(initialValue: initialTab)
    }

    private var lang: AppLanguage { vm.activeLanguage }

    private static let shortDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            hairlineDivider
            slidingTabBar

            if !vm.inlineNotice.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                    Text(vm.inlineNotice)
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                }
                .foregroundColor(ThemeA.amber)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(ThemeA.amber.opacity(0.11))
                .overlay(alignment: .bottom) { hairlineDivider }
            }

            Group {
                if activeTab == 0 {
                    scheduledTasksTab
                } else if activeTab == 1 {
                    unfinishedTodosTab
                } else {
                    settingsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            hairlineDivider
            footerBar
        }
        .frame(width: 476, height: 568)
        .background(
            LinearGradient(
                colors: [ThemeA.panelTop, ThemeA.panelBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [ThemeA.topHighlight, ThemeA.outerBorder, Color.black.opacity(0.45)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .disabled(vm.retryConfirm != nil)
        .accessibilityHidden(vm.retryConfirm != nil)
        .overlay {
            if let pending = vm.retryConfirm {
                retryConfirmation(pending)
            }
        }
        .onExitCommand {
            if !vm.dismissOverlayLayer() { onClose() }
        }
        .onChange(of: vm.showOnboarding) { _, show in
            if show {
                switchTab(2)
                vm.showOnboarding = false
            }
        }
        .preferredColorScheme(.dark)
    }

    private func retryConfirmation(_ pending: RetryConfirmState) -> some View {
        ZStack {
            Color.black.opacity(0.63).contentShape(Rectangle()).onTapGesture {}
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.retryAgain(lang)).font(.headline)
                Text(pending.message)
                    .font(.system(size: 12))
                    .foregroundStyle(ThemeA.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(L10n.retryCancel(lang), action: vm.cancelPendingRetry)
                        .keyboardShortcut(.cancelAction)
                    Button(L10n.retryConfirmAction(lang), action: vm.confirmPendingRetry)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("confirm-event-retry")
                }
            }
            .padding(16)
            .frame(width: 340)
            .background(ThemeA.panelBottom, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ThemeA.hairline))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func eventSummary(_ event: RunEvent) -> String {
        if event.status == .running {
            if let live = vm.liveDispatch(for: event), "dispatch:\(live.dispatchId)" == event.eventId {
                return dispatchStatusText(live)
            }
            return L10n.dispatchStatusLabel(.running, lang)
        }
        return vm.failureReason(for: event) ?? L10n.displayEventSummary(event.summary, status: event.status, lang: lang)
    }

    @ViewBuilder
    private func eventRetryRelation(_ event: RunEvent) -> some View {
        if event.retryOfEventId != nil || event.retryDispatchId != nil {
            HStack(spacing: 6) {
                if event.retryOfEventId != nil { Text(L10n.retryChildMark(lang)) }
                if event.retryDispatchId != nil { Text(L10n.retryParentMark(lang)) }
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(ThemeA.textMuted)
        }
    }

    @ViewBuilder
    private func eventRetryAction(_ event: RunEvent) -> some View {
        if vm.attemptingRetryEventIds.contains(event.eventId) {
            Text(L10n.retryAttempting(lang))
                .font(.system(size: 10))
                .foregroundStyle(ThemeA.textMuted)
                .accessibilityIdentifier("event-retry-preparing-\(event.eventId)")
        } else if let childId = event.retryDispatchId {
            let child = vm.event(eventId: "dispatch:\(childId)")
            if child?.status == .running {
                Text(child.map(eventSummary) ?? L10n.dispatchStatusLabel(.running, lang))
                    .font(.system(size: 10))
                    .foregroundStyle(ThemeA.cobaltText)
            }
        } else if vm.canRetry(event) {
            Button(L10n.retryAgain(lang)) { vm.retryFailedEvent(event) }
                .buttonStyle(TactilePressStyle())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ThemeA.cobaltText)
                .help(L10n.retryRunHelp(lang))
                .accessibilityIdentifier("event-retry-\(event.eventId)")
        }
    }

    @ViewBuilder
    private func originalFailure(for dispatch: TodoDispatchRecord) -> some View {
        if !dispatch.parentEventId.isEmpty, let parent = vm.event(eventId: dispatch.parentEventId) {
            HStack(alignment: .top, spacing: 6) {
                Text(L10n.retryParentMark(lang))
                    .fontWeight(.semibold)
                Text(eventSummary(parent))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !parent.logPath.isEmpty {
                    Button(action: { vm.openFileSafely(parent.logPath) }) {
                        Image(systemName: "terminal")
                    }
                    .buttonStyle(TactilePressStyle())
                    .help(L10n.openLogHelp(lang))
                    .accessibilityLabel(L10n.openLogHelp(lang))
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(ThemeA.textSecondary)
        }
    }

    private func dispatchStatusText(_ dispatch: TodoDispatchRecord) -> String {
        if RetryRules.isUnconfirmed(dispatch) {
            return L10n.pendingRun(lang)
        }
        return L10n.dispatchStatusLabel(dispatch.status, lang)
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(ThemeA.hairline)
            .frame(height: 1)
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 9) {
            RobotFaceView(presentation: vm.robotPresentation, placement: .header)
            Text("TodoNotch")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(ThemeA.textPrimary)

            HStack(spacing: 5) {
                statChip(icon: "exclamationmark.triangle.fill", count: vm.unreadAlertEvents.count,
                         name: L10n.unreadAlertsCount(lang),
                         color: vm.hasUnreadSevereAlerts ? ThemeA.coralRed : ThemeA.amber, tab: 1)
                statChip(icon: "person.fill", count: vm.personalTodosOpen.count,
                         name: L10n.personalTodosCount(lang), color: ThemeA.amber, tab: 1)
                statChip(icon: "hammer.fill", count: vm.projectTodosOpen.count,
                         name: L10n.projectTodosCount(lang), color: ThemeA.cobaltText, tab: 1)
            }

            Spacer(minLength: 4)

            // Quick manual language toggle (CN <-> EN)
            Button(action: {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    vm.toggleQuickLanguage()
                }
            }) {
                Text(lang == .zhHans ? "中" : "EN")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(ThemeA.textSecondary)
                    .frame(width: 26, height: 24)
                    .background(Color.white.opacity(0.045))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.hairline, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())
            .help(L10n.quickLanguageHelp(lang))
            .accessibilityLabel(L10n.quickLanguageHelp(lang))

            Button(action: {
                if !reduceMotion {
                    withAnimation(.easeOut(duration: 0.55)) {
                        refreshSpinCount += 1
                    }
                }
                vm.refreshAllNow()
            }) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(ThemeA.textSecondary)
                    .rotationEffect(.degrees(reduceMotion ? 0 : Double(refreshSpinCount) * 360))
                    .frame(width: 26, height: 24)
                    .background(Color.white.opacity(0.045))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.hairline, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())
            .keyboardShortcut("r", modifiers: .command)
            .help(L10n.refreshHelp(lang))
            .accessibilityLabel(L10n.refreshHelp(lang))

            Button(action: onClose) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(ThemeA.textPrimary)
                    .frame(width: 26, height: 24)
                    .background(Color.white.opacity(0.07))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.11), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())
            .help(L10n.collapseHelp(lang))
            .accessibilityLabel(L10n.collapseHelp(lang))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(ThemeA.barBg)
    }

    private func statChip(icon: String, count: Int, name: String, color: Color, tab: Int) -> some View {
        Button(action: { switchTab(tab) }) {
            HStack(spacing: 3.5) {
                Image(systemName: icon).font(.system(size: 9))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }
            .foregroundStyle(count > 0 ? color : ThemeA.zeroAlert)
            .padding(.horizontal, 6.5)
            .frame(minHeight: 20)
            .background(count > 0 ? color.opacity(0.13) : .white.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(count > 0 ? color.opacity(0.23) : ThemeA.outerBorder))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(TactilePressStyle())
        .help(name)
        .accessibilityLabel(name)
        .accessibilityValue(Text("\(count)"))
    }

    // MARK: - Sliding Indicator Tab Bar

    private var slidingTabBar: some View {
        HStack(spacing: 4) {
            tabButton(icon: "clock.arrow.circlepath", title: L10n.tabTasks(lang), idx: 0, badge: vm.tasks.filter { $0.sourceStatus == "active" }.count, shortcut: "1")
            tabButton(icon: "checklist", title: L10n.tabTodos(lang), idx: 1, badge: vm.unreadAlertEvents.count + vm.personalTodosOpen.count + vm.projectTodosOpen.count, shortcut: "2")
            tabButton(icon: "gearshape", title: L10n.tabSettings(lang), idx: 2, badge: 0, shortcut: "3")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(ThemeA.recessedBg.opacity(0.65))
        .overlay(alignment: .bottom) { hairlineDivider }
    }

    private func switchTab(_ idx: Int) {
        if idx != 2 {
            vm.openSettingsDropdownID = nil
        }
        if reduceMotion {
            activeTab = idx
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                activeTab = idx
            }
        }
    }

    private func tabButton(icon: String, title: String, idx: Int, badge: Int, shortcut: KeyEquivalent) -> some View {
        let selected = activeTab == idx
        return Button(action: { switchTab(idx) }) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 0.5)
                        .background(selected ? ThemeA.cobalt.opacity(0.32) : Color.white.opacity(0.08))
                        .foregroundColor(selected ? .white : ThemeA.textSecondary)
                        .clipShape(Capsule())
                }
            }
            .foregroundColor(selected ? ThemeA.textPrimary : ThemeA.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 29)
            .padding(.horizontal, 6)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(ThemeA.cobaltSoft)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(ThemeA.cobalt.opacity(0.45), lineWidth: 1)
                        )
                        .matchedGeometryEffect(id: "activeTabIndicator", in: tabNS)
                } else {
                    Color.clear
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(TactilePressStyle(scale: 0.98))
        .keyboardShortcut(shortcut, modifiers: .command)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Tab 0: Scheduled Tasks (Hairline List + 2pt Left Accent + 7-Day Rhythm Strip)

    private var scheduledTasksTab: some View {
        let orderedSources: [TaskSource] = [.antigravity, .codex, .claude, .workbuddy, .zcode, .launchd, .custom]
        let presentSources = orderedSources.filter { src in vm.tasks.contains(where: { $0.source == src }) }
        let effectiveFilter = (presentSources.count > 1 && selectedSourceFilter.map { presentSources.contains($0) } == true) ? selectedSourceFilter : nil
        let visibleSources = effectiveFilter.map { [$0] } ?? presentSources

        return VStack(spacing: 0) {
            if presentSources.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        sourceFilterChip(title: L10n.allFilter(lang), count: vm.tasks.count, source: nil)
                        ForEach(presentSources, id: \.self) { src in
                            let cnt = vm.tasks.filter { $0.source == src }.count
                            sourceFilterChip(title: L10n.sourceName(src, lang), count: cnt, source: src)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background(ThemeA.recessedBg.opacity(0.42))
                .overlay(alignment: .bottom) { hairlineDivider }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if vm.tasks.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "clock.badge.questionmark")
                                .font(.system(size: 24))
                                .foregroundColor(ThemeA.textMuted)
                            Text(L10n.noTasksFound(lang))
                                .font(.system(size: 12))
                                .foregroundColor(ThemeA.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 72)
                    } else {
                        ForEach(visibleSources, id: \.self) { src in
                            let groupTasks = vm.tasks.filter { $0.source == src }
                            let activeTasks = groupTasks.filter { $0.sourceStatus == "active" }
                            let pausedTasks = groupTasks.filter { $0.sourceStatus != "active" }
                            let pausedExpanded = expandedPausedSources.contains(src)
                            if !groupTasks.isEmpty {
                                VStack(alignment: .leading, spacing: 0) {
                                    HStack(spacing: 6) {
                                        Image(systemName: toolIcon(src))
                                            .font(.system(size: 10.5, weight: .bold))
                                        Text(L10n.sourceName(src, lang))
                                            .font(.system(size: 11, weight: .semibold))
                                        Spacer()
                                        Text("\(activeTasks.count)/\(groupTasks.count)")
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundColor(ThemeA.textMuted)
                                    }
                                    .foregroundColor(toolColor(src))
                                    .padding(.bottom, 6)

                                    VStack(spacing: 0) {
                                        ForEach(Array(activeTasks.enumerated()), id: \.element.id) { idx, task in
                                            if idx > 0 {
                                                hairlineDivider
                                            }
                                            taskHairlineRow(task)
                                        }

                                        if !pausedTasks.isEmpty {
                                            if !activeTasks.isEmpty {
                                                hairlineDivider
                                            }
                                            Button(action: {
                                                let toggle = {
                                                    if pausedExpanded {
                                                        expandedPausedSources.remove(src)
                                                    } else {
                                                        expandedPausedSources.insert(src)
                                                    }
                                                }
                                                if reduceMotion {
                                                    toggle()
                                                } else {
                                                    withAnimation(.easeInOut(duration: 0.2)) {
                                                        toggle()
                                                    }
                                                }
                                            }) {
                                                HStack(spacing: 6) {
                                                    Image(systemName: "pause.circle")
                                                        .font(.system(size: 10.5))
                                                        .foregroundColor(ThemeA.textMuted)
                                                    Text(L10n.pausedTasksToggle(pausedTasks.count, lang))
                                                        .font(.system(size: 11, weight: .medium))
                                                        .foregroundColor(ThemeA.textSecondary)
                                                    Spacer()
                                                    Image(systemName: "chevron.right")
                                                        .font(.system(size: 9, weight: .semibold))
                                                        .foregroundColor(ThemeA.textMuted)
                                                        .rotationEffect(.degrees(pausedExpanded ? 90 : 0))
                                                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: pausedExpanded)
                                                }
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 7.5)
                                                .background(ThemeA.recessedBg.opacity(0.65))
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(TactilePressStyle(scale: 0.99))

                                            if pausedExpanded {
                                                ForEach(pausedTasks) { task in
                                                    hairlineDivider
                                                    taskHairlineRow(task)
                                                }
                                                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                                            }
                                        }
                                    }
                                    .overlay(alignment: .top) { hairlineDivider }
                                    .overlay(alignment: .bottom) { hairlineDivider }
                                }
                            }
                        }
                    }
                }
            .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .onChange(of: presentSources) { _, next in
            if next.count <= 1 || (selectedSourceFilter != nil && !next.contains(selectedSourceFilter!)) {
                selectedSourceFilter = nil
            }
        }
    }

    private func sourceFilterChip(title: String, count: Int, source: TaskSource?) -> some View {
        let selected = selectedSourceFilter == source
        return Button(action: {
            if reduceMotion {
                selectedSourceFilter = source
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    selectedSourceFilter = source
                }
            }
        }) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .opacity(selected ? 0.95 : 0.72)
            }
            .foregroundColor(selected ? .white : ThemeA.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(ThemeA.cobalt)
                        .matchedGeometryEffect(id: "sourceFilterPill", in: filterNS)
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.035))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.hairline, lineWidth: 0.8))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(TactilePressStyle(scale: 0.97))
    }

    private func taskHairlineRow(_ task: MonitoredTask) -> some View {
        let isExpanded = expandedTaskKey == task.taskKey
        let isActive = task.sourceStatus == "active"
        let dispatch = vm.dispatchesByKey[task.taskKey]
        let isManualRunning = dispatch?.status == .running || dispatch?.status == .stopping
        let accentBarColor = isManualRunning
            ? ThemeA.cobalt
            : (isActive ? statusColor(task.lastRunStatus) : ThemeA.textMuted.opacity(0.45))
        let rhythm = vm.sevenDayRhythm(for: task.taskKey)

        let toggleExpand = {
            let willExpand = !isExpanded
            if reduceMotion {
                expandedTaskKey = willExpand ? task.taskKey : nil
            } else {
                withAnimation(.easeInOut(duration: 0.22)) {
                    expandedTaskKey = willExpand ? task.taskKey : nil
                }
            }
            if willExpand {
                vm.loadTaskConversationTurnsAsync(for: task)
            }
        }

        return VStack(spacing: 0) {
            HStack(spacing: 9) {
                HStack(spacing: 9) {
                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 6) {
                            Text(L10n.displayTaskName(task.displayName, source: task.source, lang: lang))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(isActive ? ThemeA.textPrimary : ThemeA.textMuted)
                                .lineLimit(1)

                            let rowBadge: (color: Color, label: String)? = {
                                if let dispatch, isManualRunning {
                                    let isStopping = dispatch.status == .stopping || vm.stoppingKeys.contains(task.taskKey)
                                    return (
                                        isStopping ? ThemeA.amber : dispatchStatusColor(dispatch.status),
                                        isStopping ? L10n.stoppingLabel(lang) : dispatchStatusText(dispatch)
                                    )
                                }
                                if task.lastRunStatus == .running {
                                    return (ThemeA.cobalt, L10n.dispatchStatusLabel(.running, lang))
                                }
                                if let dispatch {
                                    let needsAction = dispatch.status == .needsAttention || RetryRules.isUnconfirmed(dispatch)
                                    if needsAction || (task.lastRunAt ?? 0) <= dispatch.updatedAt {
                                        return (dispatchStatusColor(dispatch.status), dispatchStatusText(dispatch))
                                    }
                                }
                                return nil
                            }()
                            if let rowBadge {
                                HStack(spacing: 3.5) {
                                    Circle().fill(rowBadge.color).frame(width: 5, height: 5)
                                    Text(rowBadge.label)
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .foregroundColor(rowBadge.color)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(rowBadge.color.opacity(0.14))
                                .clipShape(Capsule())
                            }
                        }

                        HStack(spacing: 6) {
                            Image(systemName: isActive ? "play.fill" : "pause.fill")
                                .font(.system(size: 7.5))
                                .foregroundColor(isActive ? ThemeA.emerald : ThemeA.textMuted)
                            if !task.scheduleExpr.isEmpty {
                                Text(L10n.displayScheduleExpr(task.scheduleExpr, source: task.source, lang: lang))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(ThemeA.textMuted)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    // 7-day execution rhythm micro-strip
                    HStack(spacing: 2.5) {
                        ForEach(0..<7, id: \.self) { i in
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(rhythmColor(rhythm[i]))
                                .frame(width: 4.5, height: 11)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { toggleExpand() }

                if vm.canRunScheduledTask(task) {
                    if isManualRunning {
                        if vm.canStopDispatchDirectly(dispatch) {
                            let isStopping = dispatch?.status == .stopping || vm.stoppingKeys.contains(task.taskKey)
                            Button(action: {
                                vm.stopDispatch(forKey: task.taskKey)
                            }) {
                                Image(systemName: isStopping ? "hourglass" : "stop.fill")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(ThemeA.coralRed)
                                    .frame(width: 24, height: 24)
                                    .background(ThemeA.coralRed.opacity(0.18))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.coralRed.opacity(0.45), lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(TactilePressStyle())
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                            .disabled(isStopping)
                            .opacity(isStopping ? 0.55 : 1.0)
                            .help(isStopping ? L10n.stoppingLabel(lang) : L10n.stopTaskHelp(lang))
                        } else {
                            Button(action: {
                                vm.openAntigravityDesktop(notice: true)
                            }) {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(ThemeA.cobaltText)
                                    .frame(width: 24, height: 24)
                                    .background(ThemeA.cobalt.opacity(0.14))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.cobalt.opacity(0.35), lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(TactilePressStyle())
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                            .help(L10n.openInAntigravityToStopHelp(lang))
                        }
                    } else {
                        Button(action: {
                            vm.dispatchScheduledTask(task)
                        }) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 24, height: 24)
                                .background(ThemeA.cobalt)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(TactilePressStyle())
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                        .help(L10n.runTaskNowHelp(lang))
                    }
                } else if task.source == .workbuddy {
                    Button(action: {
                        vm.openWorkBuddyApp()
                    }) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 10.5))
                            .foregroundColor(ThemeA.cobaltText)
                            .frame(width: 24, height: 24)
                            .background(ThemeA.cobalt.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(TactilePressStyle())
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                    .help(L10n.openWorkBuddyHelp(lang))
                }

                Button(action: { vm.cycleTaskLevel(task) }) {
                    Image(systemName: levelIcon(task.notifyLevel))
                        .font(.system(size: 11))
                        .foregroundColor(levelColor(task.notifyLevel))
                        .frame(width: 24, height: 24)
                        .background(levelColor(task.notifyLevel).opacity(task.notifyLevel == .muted ? 0.08 : 0.13))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(
                                    task.notifyLevel == .muted
                                        ? ThemeA.hairline
                                        : levelColor(task.notifyLevel).opacity(0.28),
                                    lineWidth: 0.75
                                )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(TactilePressStyle())
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .help(L10n.taskLevelHelp(task.notifyLevel, lang))

                Button(action: { toggleExpand() }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(ThemeA.textMuted)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isExpanded)
                        .frame(width: 18, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityIdentifier("expand-\(task.taskKey)")
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 9.5)

            if isExpanded {
                let weekRuns = vm.recentWeekEvents(for: task.taskKey)
                let taskTurns = vm.conversationTurnsByKey[task.taskKey] ?? []
                VStack(alignment: .leading, spacing: 6) {
                    if let dispatch {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(L10n.latestManualRunLabel(lang))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(ThemeA.cobaltText)
                                if !dispatch.parentEventId.isEmpty {
                                    Text(L10n.retryChildMark(lang))
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(ThemeA.textMuted)
                                }
                                let isStopping = dispatch.status == .stopping || vm.stoppingKeys.contains(task.taskKey)
                                Text(isStopping ? L10n.stoppingLabel(lang) : dispatchStatusText(dispatch))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(isStopping ? ThemeA.amber : dispatchStatusColor(dispatch.status))
                                Spacer()
                                let openPath = !dispatch.transcriptPath.isEmpty ? dispatch.transcriptPath : dispatch.logPath
                                if !openPath.isEmpty {
                                    Button(action: { vm.openFileSafely(openPath) }) {
                                        Text(L10n.openFullTranscript(lang))
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundColor(ThemeA.cobaltText)
                                    }
                                    .buttonStyle(TactilePressStyle())
                                }
                            }
                            originalFailure(for: dispatch)
                            if let event = vm.event(eventId: "dispatch:\(dispatch.dispatchId)"),
                               let reason = vm.failureReason(for: event) {
                                Text(reason)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(ThemeA.coralRed)
                                    .fixedSize(horizontal: false, vertical: true)
                                eventRetryAction(event)
                            } else if dispatch.status != .running && dispatch.status != .stopping {
                                let text = taskTurns.last(where: { $0.role == "assistant" })?.text ?? dispatch.summary
                                if !text.isEmpty {
                                    Text(text)
                                        .font(.system(size: 10.5))
                                        .foregroundColor(ThemeA.textPrimary.opacity(0.9))
                                        .lineLimit(4)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(7)
                        .background(ThemeA.recessedBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }

                    if weekRuns.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "tray").font(.system(size: 10))
                            Text(L10n.noWeekRuns(lang)).font(.system(size: 10.5))
                            Spacer(minLength: 4)
                            desktopTaskButton(for: task, accessibilityId: "desktop-task-empty-\(task.taskKey)")
                        }
                        .foregroundColor(ThemeA.textMuted)
                        .padding(.vertical, 3)
                    } else {
                        ForEach(weekRuns) { ev in
                            let dateStr = Self.shortDateFmt.string(from: Date(timeIntervalSince1970: TimeInterval(ev.occurredAt)))
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(statusColor(ev.status))
                                    .frame(width: 5.5, height: 5.5)
                                Text(dateStr)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(ThemeA.textMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    eventRetryRelation(ev)
                                    Text(eventSummary(ev))
                                        .font(.system(size: 11))
                                        .foregroundColor(ThemeA.textPrimary.opacity(0.88))
                                        .fixedSize(horizontal: false, vertical: true)
                                    eventRetryAction(ev)
                                }
                                Spacer(minLength: 4)
                                desktopTaskButton(for: task, accessibilityId: "desktop-task-\(ev.eventId)", labelSuffix: dateStr)
                                if !ev.artifactPath.isEmpty {
                                    Button(action: { vm.openFileSafely(ev.artifactPath) }) {
                                        Image(systemName: "doc")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(ThemeA.cobaltText)
                                    }
                                    .buttonStyle(TactilePressStyle())
                                    .help(L10n.openArtifactHelp(lang))
                                }
                                if !ev.logPath.isEmpty {
                                    Button(action: { vm.openFileSafely(ev.logPath) }) {
                                        Image(systemName: "terminal")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(ThemeA.textSecondary)
                                    }
                                    .buttonStyle(TactilePressStyle())
                                    .help(L10n.openLogHelp(lang))
                                }
                                if ev.pushStatus == "failed" {
                                    Button(action: { vm.retryPush(for: ev) }) {
                                        Image(systemName: "paperplane")
                                            .font(.system(size: 11))
                                            .foregroundColor(ThemeA.amber)
                                    }
                                    .buttonStyle(TactilePressStyle())
                                    .help(L10n.retryPushHelp(lang))
                                    .accessibilityLabel(L10n.retryPushHelp(lang))
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(.leading, 11)
                .padding(.trailing, 8)
                .padding(.vertical, 6)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.11)).frame(width: 1)
                }
                .padding(.leading, 12)
                .padding(.bottom, 9)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(isExpanded ? Color.white.opacity(0.03) : Color.white.opacity(0.015))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(accentBarColor)
                .frame(width: 2)
        }
    }

    @ViewBuilder
    private func desktopTaskButton(for task: MonitoredTask, accessibilityId: String, labelSuffix: String? = nil) -> some View {
        if task.source == .codex || task.source == .antigravity {
            let locating = vm.navigatingDesktopTaskKey == task.taskKey
            let help = locating ? L10n.taskNavigationInProgress(lang) : L10n.openDesktopTaskHelp(lang)
            let label = labelSuffix.map { "\(help) · \(task.displayName) · \($0)" } ?? "\(help) · \(task.displayName)"
            Button(action: { vm.openScheduledTaskInDesktop(task, onOpened: onClose) }) {
                if locating && !reduceMotion {
                    ProgressView().controlSize(.mini).frame(width: 13, height: 13)
                } else {
                    Image(systemName: locating ? "hourglass" : "arrow.up.right.square")
                        .font(.system(size: 10.5))
                        .foregroundColor(ThemeA.cobaltText)
                }
            }
            .buttonStyle(TactilePressStyle())
            .disabled(locating)
            .help(help)
            .accessibilityLabel(label)
            .accessibilityIdentifier(accessibilityId)
        }
    }

    private func rhythmColor(_ status: RunStatus?) -> Color {
        switch status {
        case .error, .missed: return ThemeA.coralRed
        case .attention: return ThemeA.amber
        case .running: return ThemeA.cobalt
        case .success: return ThemeA.emerald
        case .stopped, .unknown, nil: return Color.white.opacity(0.09)
        }
    }

    // MARK: - Tab 1: Alerts & Unfinished Todos

    private var unfinishedTodosTab: some View {
        VStack(spacing: 0) {
            if !vm.selectedTodoKeys.isEmpty {
                todoSelectionActionBar
                hairlineDivider
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !vm.unreadAlertEvents.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                sectionLabel(
                                    icon: "exclamationmark.triangle.fill",
                                    title: L10n.alertsSection(lang),
                                    count: vm.unreadAlertEvents.count,
                                    color: vm.hasUnreadSevereAlerts ? ThemeA.coralRed : ThemeA.amber
                                )
                                Spacer()
                                Button(action: {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                        vm.markAllRead()
                                    }
                                }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "checkmark.circle")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text(L10n.markAllReadLabel(lang))
                                            .font(.system(size: 10.5, weight: .semibold))
                                    }
                                    .foregroundColor(ThemeA.emerald)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(ThemeA.emerald.opacity(0.12))
                                    .overlay(Capsule().stroke(ThemeA.emerald.opacity(0.32), lineWidth: 0.8))
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(TactilePressStyle())
                                .accessibilityIdentifier("alerts-mark-all-read")
                            }
                            ForEach(vm.unreadAlertEvents) { ev in
                                let isAttention = ev.status == .attention
                                let cardAccent = isAttention ? ThemeA.amber : ThemeA.coralRed
                                let titleColor = isAttention
                                    ? Color(red: 254/255, green: 243/255, blue: 199/255)
                                    : Color(red: 254/255, green: 226/255, blue: 226/255)
                                let summaryColor = isAttention
                                    ? Color(red: 253/255, green: 211/255, blue: 77/255)
                                    : Color(red: 252/255, green: 165/255, blue: 165/255)
                                HStack(spacing: 9) {
                                    VStack(alignment: .leading, spacing: 2.5) {
                                        Text(L10n.displayTaskName(ev.taskName, source: ev.source, lang: lang))
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(titleColor)
                                        eventRetryRelation(ev)
                                        Text(eventSummary(ev))
                                            .font(.system(size: 11))
                                            .foregroundColor(summaryColor)
                                            .fixedSize(horizontal: false, vertical: true)
                                        eventRetryAction(ev)
                                    }
                                    Spacer(minLength: 4)
                                    if let task = vm.tasks.first(where: { $0.taskKey == ev.taskKey }),
                                       vm.canRunScheduledTask(task) {
                                        desktopTaskButton(for: task, accessibilityId: "desktop-alert-\(ev.eventId)")
                                    }
                                    if let running = vm.liveDispatch(for: ev) {
                                        if vm.canStopDispatchDirectly(running) {
                                            Button(action: { vm.stopDispatch(forKey: running.todoKey) }) {
                                                Image(systemName: "stop.fill")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(ThemeA.coralRed)
                                                    .frame(width: 25, height: 25)
                                                    .background(ThemeA.coralRed.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
                                            }
                                            .buttonStyle(TactilePressStyle())
                                            .help(L10n.stopTaskHelp(lang))
                                            .accessibilityLabel(L10n.stopTaskHelp(lang))
                                        } else if running.status == .stopping {
                                            Image(systemName: "hourglass")
                                                .foregroundStyle(ThemeA.coralRed)
                                                .accessibilityLabel(L10n.stoppingLabel(lang))
                                        }
                                    }
                                    if !ev.logPath.isEmpty {
                                        Button(action: { vm.openFileSafely(ev.logPath) }) {
                                            Image(systemName: "terminal")
                                                .font(.system(size: 11))
                                                .foregroundColor(ThemeA.textSecondary)
                                                .frame(width: 25, height: 25)
                                                .background(Color.white.opacity(0.05))
                                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.hairline, lineWidth: 1))
                                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                        }
                                        .buttonStyle(TactilePressStyle())
                                        .help(L10n.openLogHelp(lang))
                                    }
                                    Button(action: {
                                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                            vm.markEventRead(ev)
                                        }
                                    }) {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundColor(ThemeA.emerald)
                                            .frame(width: 25, height: 25)
                                            .background(ThemeA.emerald.opacity(0.12))
                                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.emerald.opacity(0.35), lineWidth: 1))
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    }
                                    .buttonStyle(TactilePressStyle())
                                    .help(L10n.markReadHelp(lang))
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 9)
                                .background(cardAccent.opacity(0.09))
                                .overlay(RoundedRectangle(cornerRadius: 9).stroke(cardAccent.opacity(0.28), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                            }
                        }
                    }

                    if !vm.personalTodosOpen.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            sectionLabel(icon: "person.fill", title: L10n.personalSection(lang), count: vm.personalTodosOpen.count, color: ThemeA.amber)
                                .padding(.bottom, 6)
                            VStack(spacing: 0) {
                                ForEach(Array(vm.personalTodosOpen.enumerated()), id: \.element.id) { idx, item in
                                    if idx > 0 { hairlineDivider }
                                    todoHairlineRow(item, accent: ThemeA.amber)
                                }
                            }
                            .overlay(alignment: .top) { hairlineDivider }
                            .overlay(alignment: .bottom) { hairlineDivider }
                        }
                    }

                    if !vm.projectTodosOpen.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            sectionLabel(icon: "hammer.fill", title: L10n.projectSection(lang), count: vm.projectTodosOpen.count, color: ThemeA.cobalt)
                                .padding(.bottom, 6)
                            VStack(spacing: 0) {
                                ForEach(Array(vm.projectTodosOpen.enumerated()), id: \.element.id) { idx, item in
                                    if idx > 0 { hairlineDivider }
                                    todoHairlineRow(item, accent: ThemeA.cobalt)
                                }
                            }
                            .overlay(alignment: .top) { hairlineDivider }
                            .overlay(alignment: .bottom) { hairlineDivider }
                        }
                    }

                    if vm.unreadAlertEvents.isEmpty && vm.personalTodosOpen.isEmpty && vm.projectTodosOpen.isEmpty {
                        VStack(spacing: 9) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 28))
                                .foregroundColor(ThemeA.emerald)
                            Text(L10n.allClear(lang))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(ThemeA.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 72)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private var todoSelectionActionBar: some View {
        HStack(spacing: 8) {
            Text(L10n.selectedCount(vm.selectedTodoKeys.count, lang))
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(ThemeA.cobaltText)

            Spacer()

            Button(action: {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    vm.clearTodoSelection()
                }
            }) {
                Text(L10n.clearSelection(lang))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(ThemeA.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.hairline, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())

            Button(action: {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    vm.markSelectedTodosDone()
                }
            }) {
                Text(L10n.markDoneSelected(lang))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(ThemeA.emerald)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ThemeA.emerald.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeA.emerald.opacity(0.32), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())

            Button(action: {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    vm.dispatchSelectedTodos()
                }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 9.5))
                    Text(L10n.executeSelected(vm.selectedTodoKeys.count, lang))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background(ThemeA.cobalt)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7.5)
        .background(ThemeA.cobalt.opacity(0.10))
    }

    private func todoHairlineRow(_ item: TodoItem, accent: Color) -> some View {
        let isSelected = vm.selectedTodoKeys.contains(item.todoKey)
        let dispatch = vm.dispatchesByKey[item.todoKey]
        let isRunning = dispatch?.status == .running || dispatch?.status == .stopping
        let isExpanded = vm.expandedTodoKey == item.todoKey
        let cleanDisplay = TodoMarkdownParser.stripSourceSuffix(item.text)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 9) {
                Button(action: {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78)) {
                        vm.toggleTodoSelection(item)
                    }
                }) {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundColor(isSelected ? ThemeA.cobalt : ThemeA.textMuted)
                        .padding(.top, 2)
                }
                .buttonStyle(TactilePressStyle(scale: 0.90))
                .disabled(isRunning)
                .help(L10n.selectTodoForBatchHelp(lang))
                .accessibilityLabel(L10n.selectTodoForBatchHelp(lang))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(item.project)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(accent)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(accent.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        if let dispatch {
                            todoDispatchPill(dispatch: dispatch, isExpanded: isExpanded) {
                                if reduceMotion {
                                    vm.toggleConversationDrawer(for: item)
                                } else {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        vm.toggleConversationDrawer(for: item)
                                    }
                                }
                            }
                            .layoutPriority(1)
                        } else {
                            Text(L10n.todoCardDispatchLabel(nil, lang))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(ThemeA.textSecondary)
                                .fixedSize()
                                .layoutPriority(1)
                        }

                        if dispatch == nil, let src = item.sources.last {
                            Button(action: {
                                if reduceMotion {
                                    vm.toggleConversationDrawer(for: item)
                                } else {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        vm.toggleConversationDrawer(for: item)
                                    }
                                }
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "bubble.left")
                                        .font(.system(size: 9))
                                    Text("\(src.agent) · \(src.sessionPrefix)")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 8, weight: .semibold))
                                }
                                .foregroundColor(ThemeA.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.white.opacity(0.05))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ThemeA.hairline, lineWidth: 0.75))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(TactilePressStyle())
                            .help(L10n.viewConversationHelp(lang))
                        }

                        Spacer(minLength: 4)

                        let isStopping = dispatch?.status == .stopping || vm.stoppingKeys.contains(item.todoKey)
                        let canStop = vm.canStopDispatchDirectly(dispatch)
                        let opensConversation = dispatch?.status == .needsAttention && canOpenCodexConversation(dispatch)
                        let canRun = dispatch.map(RetryRules.occupiesRunSlot) != true
                        let ranBefore = dispatch?.executionStarted == true
                        let runLabel = canRun ? (ranBefore ? L10n.rerunTodoHelp(lang) : L10n.runTodoNowHelp(lang))
                            : L10n.todoCardDispatchLabel(dispatch, lang)
                        let runIcon = canRun ? (ranBefore ? "arrow.clockwise" : "play.fill") : "lock"
                        let actionLabel = isStopping ? L10n.stoppingLabel(lang)
                            : isRunning ? L10n.stopTaskHelp(lang)
                            : opensConversation ? L10n.openCodexTodoThread(lang) : runLabel
                        let actionIcon = isStopping ? "hourglass" : isRunning ? "stop.fill"
                            : opensConversation ? "arrow.up.right.square" : runIcon
                        Button(action: {
                            if isRunning { vm.stopDispatch(forKey: item.todoKey) }
                            else if opensConversation, let dispatch { Task { await vm.openCodexTodoThread(dispatch) } }
                            else { vm.dispatchTodo(item) }
                        }) {
                            Image(systemName: actionIcon)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(isRunning ? ThemeA.coralRed : ThemeA.cobaltText)
                                .frame(width: 24, height: 20)
                                .background((isRunning ? ThemeA.coralRed : ThemeA.cobalt).opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(TactilePressStyle())
                        .disabled(isStopping || (isRunning ? !canStop : !canRun && !opensConversation))
                        .help(actionLabel)
                        .accessibilityLabel("\(actionLabel) · \(cleanDisplay)")
                        .accessibilityIdentifier(opensConversation ? "todo-open-codex-\(item.todoKey)" : "todo-run-\(item.todoKey)")

                        Button(action: {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.72)) {
                                vm.toggleTodo(item)
                            }
                        }) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(ThemeA.emerald)
                                .frame(width: 20, height: 18)
                                .background(ThemeA.emerald.opacity(0.12))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(ThemeA.emerald.opacity(0.28), lineWidth: 0.75))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(TactilePressStyle())
                        .help(L10n.markTodoDoneHelp(lang))
                        .accessibilityLabel("\(L10n.markTodoDoneHelp(lang)) · \(cleanDisplay)")
                        .disabled(isRunning)
                    }

                    Text(cleanDisplay.isEmpty ? item.text : cleanDisplay)
                        .font(.system(size: 11.5))
                        .foregroundColor(ThemeA.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 8.5)
            .padding(.horizontal, 4)

            if isExpanded {
                todoConversationDrawer(item: item, dispatch: dispatch)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(isSelected ? ThemeA.cobalt.opacity(0.06) : Color.clear)
    }

    private func dispatchStatusColor(_ status: TodoDispatchStatus) -> Color {
        switch status {
        case .running, .stopping: return ThemeA.cobalt
        case .completed: return ThemeA.emerald
        case .needsAttention: return ThemeA.amber
        case .failed: return ThemeA.coralRed
        case .stopped: return ThemeA.textSecondary
        }
    }

    private func canOpenCodexConversation(_ dispatch: TodoDispatchRecord?) -> Bool {
        guard let dispatch, dispatch.agent == "codex" else { return false }
        return DesktopNavigationRules.codexThreadURL(sessionId: dispatch.sessionId) != nil
    }

    private func todoDispatchPill(dispatch: TodoDispatchRecord, isExpanded: Bool, onTap: @escaping () -> Void) -> some View {
        let isStopping = dispatch.status == .stopping || vm.stoppingKeys.contains(dispatch.todoKey)
        let color = isStopping ? ThemeA.amber : dispatchStatusColor(dispatch.status)
        let status = isStopping ? L10n.stoppingLabel(lang) : L10n.todoCardDispatchLabel(dispatch, lang)
        let agent = L10n.speakerAgent(dispatch.agent)
        return Button(action: onTap) {
            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
                Text("\(status) · \(agent)")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(color.opacity(0.32), lineWidth: 0.75))
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(TactilePressStyle())
        .help(L10n.viewConversationHelp(lang))
        .accessibilityLabel("\(status) · \(agent)")
    }

    private func todoConversationDrawer(item: TodoItem, dispatch: TodoDispatchRecord?) -> some View {
        let turns = vm.conversationTurnsByKey[item.todoKey] ?? []
        let agentName = L10n.speakerAgent(dispatch?.agent ?? item.sources.last?.agent ?? "")
        let sidPrefix = String((dispatch?.sessionId ?? item.sources.last?.sessionPrefix ?? "").prefix(8))

        return VStack(alignment: .leading, spacing: 7) {
            if let dispatch {
                originalFailure(for: dispatch)
                if !dispatch.parentEventId.isEmpty {
                    Text("\(L10n.retryChildMark(lang)) · \(dispatchStatusText(dispatch))")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(dispatchStatusColor(dispatch.status))
                }
            }
            let event = dispatch.flatMap { vm.event(eventId: "dispatch:\($0.dispatchId)") }
            let reason = event.flatMap(vm.failureReason)
            if let event, let reason {
                Text(reason)
                    .font(.system(size: 10.5))
                    .foregroundColor(ThemeA.coralRed)
                    .fixedSize(horizontal: false, vertical: true)
                eventRetryAction(event)
            }
            if turns.isEmpty {
                if reason == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 10))
                        Text(dispatch?.summary.isEmpty == false ? dispatch!.summary : L10n.noConversationYet(lang))
                            .font(.system(size: 10.5))
                            .lineLimit(3)
                    }
                    .foregroundColor(ThemeA.textMuted)
                }
            } else {
                ForEach(turns) { turn in
                    let isUser = turn.role == "user"
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isUser ? L10n.speakerUser(lang) : agentName)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(isUser ? ThemeA.amber : ThemeA.cobaltText)
                        Text(turn.text)
                            .font(.system(size: 10.5))
                            .foregroundColor(ThemeA.textPrimary.opacity(0.90))
                            .lineLimit(6)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(isUser ? Color.white.opacity(0.03) : ThemeA.cobalt.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }

            HStack(spacing: 8) {
                if !sidPrefix.isEmpty {
                    Text(sidPrefix)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(ThemeA.textMuted)
                }
                Spacer()
                if let dispatch, canOpenCodexConversation(dispatch) {
                    Button(L10n.openCodexTodoThread(lang)) {
                        Task { await vm.openCodexTodoThread(dispatch) }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(ThemeA.cobaltText)
                    .buttonStyle(TactilePressStyle())
                    .accessibilityIdentifier("todo-open-codex-drawer-\(item.todoKey)")
                }
                Button(action: { vm.openConversationFile(for: item) }) {
                    HStack(spacing: 3.5) {
                        Text(L10n.openFullTranscript(lang))
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 9.5))
                    }
                    .foregroundColor(ThemeA.cobaltText)
                }
                .buttonStyle(TactilePressStyle())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ThemeA.recessedBg)
        .overlay(alignment: .leading) {
            Rectangle().fill(ThemeA.cobalt.opacity(0.55)).frame(width: 2)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .padding(.leading, 22)
        .padding(.trailing, 4)
        .padding(.bottom, 8)
    }

    // MARK: - Tab 2: Settings (Language i18n + Lmemory + DND/Display + Webhook)

    private var settingsTab: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        languageSettings(scroll)
                        hairlineDivider
                        lmemorySettings
                        hairlineDivider
                        dndDisplaySettings(scroll)
                        hairlineDivider
                        todoAutoCompleteSettings
                        hairlineDivider
                        webhookSettings(scroll)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .id("settingsTop")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onAppear { scroll.scrollTo("settingsTop", anchor: .top) }

                hairlineDivider
                settingsSaveBar(scroll)
            }
        }
    }

    private func languageSettings(_ scroll: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                sectionLabel(icon: "globe", title: L10n.languageSection(lang), count: 0, color: ThemeA.cobaltText)
                Spacer()
                Text(L10n.languageHint(mode: vm.config.languageMode, country: vm.config.detectedIPCountry,
                                       effective: lang, lang: lang))
                    .font(.system(size: 10))
                    .foregroundStyle(ThemeA.textSecondary)
                    .lineLimit(1)
            }

            DarkDropdown(
                id: "language",
                label: L10n.languageSection(lang),
                openId: $vm.openSettingsDropdownID,
                selection: Binding(get: { vm.config.languageMode }, set: { vm.setLanguageMode($0) }),
                options: [
                    (LanguageMode.auto, L10n.languageAuto(lang)),
                    (LanguageMode.zhHans, L10n.languageZh(lang)),
                    (LanguageMode.en, L10n.languageEn(lang))
                ],
                scroll: scroll
            )
        }
    }

    private var lmemorySettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(icon: "brain.head.profile", title: L10n.lmemorySection(lang), count: 0, color: ThemeA.cobaltText)

            if let env = vm.detectedEnv {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                    ForEach(env.agents, content: agentStatusCard)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.vaultPathLabel(lang))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ThemeA.textSecondary)
                    .accessibilityHidden(true)
                settingsInput(.vaultPath, label: L10n.vaultPathLabel(lang)) {
                    TextField("", text: $vm.config.vaultPath)
                }
            }

            HStack(spacing: 7) {
                SettingsButton(
                    title: vm.isDeploying ? L10n.deploying(lang) : L10n.backupAndDeploy(lang),
                    icon: "arrow.down.circle",
                    action: { vm.runOneClickDeploy() }
                )
                .disabled(vm.isDeploying)

                SettingsButton(title: L10n.redetect(lang), icon: "viewfinder", action: vm.prepareOnboarding)
                    .help(L10n.redetectHelp(lang))
            }

            if !vm.deployResults.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(vm.deployResults) { r in
                        HStack(spacing: 5) {
                            Image(systemName: r.status == "ok" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundColor(r.status == "ok" ? ThemeA.emerald : ThemeA.amber)
                            Text("\(r.agent): \(r.message)")
                                .font(.system(size: 10.5))
                                .foregroundColor(ThemeA.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private func agentStatusCard(_ agent: AgentDetection) -> some View {
        let status = L10n.agentConnectionStatus(agent, lang)
        let color = agent.lmemoryConnected ? ThemeA.emerald : (agent.installed ? ThemeA.amber : ThemeA.textSecondary)
        return HStack(spacing: 5) {
            Text(agent.displayName)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(status)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(0.28)))
            Circle().fill(color).frame(width: 6, height: 6)
        }
        .foregroundStyle(ThemeA.textPrimary)
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background(.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ThemeA.controlBorder))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(agent.displayName)
        .accessibilityValue(status)
    }

    private func dndDisplaySettings(_ scroll: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionLabel(icon: "moon.zzz", title: L10n.dndScreenSection(lang), count: 0, color: ThemeA.cobaltText)
                .padding(.bottom, 3)

            DarkCheckbox(title: L10n.focusDND(lang), isOn: $vm.config.focusMode)
            DarkCheckbox(title: L10n.scheduledDND(lang), isOn: $vm.config.dndEnabled)

            if vm.config.dndEnabled {
                HStack(spacing: 7) {
                    settingsInput(.dndStart, label: L10n.dndStartLabel(lang)) {
                        TextField("22:00", text: $vm.config.dndStart)
                    }
                    .frame(width: 66)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 10))
                        .foregroundStyle(ThemeA.textSecondary)
                        .accessibilityHidden(true)

                    settingsInput(.dndEnd, label: L10n.dndEndLabel(lang)) {
                        TextField("08:30", text: $vm.config.dndEnd)
                    }
                    .frame(width: 66)
                }
                if !vm.dndErrorMsg.isEmpty {
                    Text(vm.dndErrorMsg)
                        .font(.system(size: 10.5))
                        .foregroundStyle(ThemeA.coralRed)
                }
            }

            let screenOptions: [(String, String)] = [("all", L10n.allScreens(lang))] + NSScreen.screens.map { screen in
                let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
                return ("locked:\(id)", L10n.lockedScreen(screen.localizedName, lang))
            }
            DarkDropdown(id: "screenMode", label: L10n.screenModeLabel(lang), openId: $vm.openSettingsDropdownID,
                         selection: $vm.config.screenMode, options: screenOptions, scroll: scroll)
                .padding(.top, 3)
        }
    }

    private var todoAutoCompleteSettings: some View {
        let enabled = vm.config.todoAutoCompleteEnabled
        let parsedDays = TodoStalePolicy.parseDays(vm.todoAutoCompleteDaysDraft, lang: lang).days
            ?? vm.config.todoAutoCompleteDays
        return VStack(alignment: .leading, spacing: 6) {
            sectionLabel(icon: "clock.badge.checkmark", title: L10n.todoAutoCompleteSection(lang),
                         count: 0, color: ThemeA.cobaltText)

            DarkCheckbox(title: L10n.todoAutoCompleteToggle(lang), isOn: $vm.config.todoAutoCompleteEnabled)
                .accessibilityIdentifier("settings-todo-autocomplete-toggle")

            HStack(spacing: 7) {
                Text(L10n.todoAutoCompleteDaysLabel(lang))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ThemeA.textSecondary)

                stepperButton(
                    systemImage: "minus",
                    help: L10n.todoAutoCompleteDecreaseHelp(lang),
                    accessibilityId: "settings-todo-autocomplete-decrease",
                    disabled: !enabled || parsedDays <= TodoStalePolicy.minDays
                ) {
                    vm.adjustTodoAutoCompleteDays(-1)
                }

                settingsInput(.todoAutoCompleteDays, label: L10n.todoAutoCompleteDaysLabel(lang)) {
                    TextField("\(TodoStalePolicy.defaultDays)", text: $vm.todoAutoCompleteDaysDraft)
                        .multilineTextAlignment(.center)
                }
                .frame(width: 44)
                .disabled(!enabled)
                .accessibilityIdentifier("settings-todo-autocomplete-days")

                stepperButton(
                    systemImage: "plus",
                    help: L10n.todoAutoCompleteIncreaseHelp(lang),
                    accessibilityId: "settings-todo-autocomplete-increase",
                    disabled: !enabled || parsedDays >= TodoStalePolicy.maxDays
                ) {
                    vm.adjustTodoAutoCompleteDays(1)
                }

                Text(L10n.todoAutoCompleteDaysUnit(lang))
                    .font(.system(size: 11))
                    .foregroundStyle(ThemeA.textSecondary)
            }
            .opacity(enabled ? 1.0 : 0.48)

            Text(L10n.todoAutoCompleteHint(lang))
                .font(.system(size: 10))
                .foregroundStyle(ThemeA.textMuted)
                .fixedSize(horizontal: false, vertical: true)

            if !vm.todoAutoCompleteErrorMsg.isEmpty {
                Text(vm.todoAutoCompleteErrorMsg)
                    .font(.system(size: 10.5))
                    .foregroundStyle(ThemeA.coralRed)
            }
        }
    }

    private func stepperButton(
        systemImage: String,
        help: String,
        accessibilityId: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(disabled ? ThemeA.textMuted : ThemeA.textPrimary)
                .frame(width: 26, height: 26)
                .background(.white.opacity(disabled ? 0.025 : 0.055), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ThemeA.controlBorder))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(TactilePressStyle())
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(accessibilityId)
    }

    private func webhookSettings(_ scroll: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionLabel(icon: "paperplane", title: L10n.pushSection(lang), count: 0, color: ThemeA.cobaltText)
            DarkCheckbox(title: "Webhook", isOn: $vm.config.webhookEnabled)

            if vm.config.webhookEnabled {
                DarkDropdown(id: "webhookKind", label: L10n.webhookKindLabel(lang), openId: $vm.openSettingsDropdownID,
                             selection: $vm.config.webhookKind,
                             options: WebhookKind.allCases.map { ($0, $0.label(for: lang)) }, scroll: scroll)

                if !vm.maskedWebhookPreview.isEmpty {
                    Text(vm.maskedWebhookPreview)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(ThemeA.textSecondary)
                }
            }

            if vm.config.webhookEnabled || vm.settingsErrorField == .webhookURL {
                settingsInput(.webhookURL, label: "Webhook URL") {
                    SecureField(L10n.webhookPlaceholder(lang), text: $vm.webhookURLDraft)
                }
            }

            if vm.config.webhookEnabled {
                HStack {
                    Spacer()
                    SettingsButton(title: L10n.testPush(lang), icon: "paperplane") {
                        if !vm.testWebhookNow() { revealSettingsError(scroll) }
                    }
                }
            }
        }
    }

    private func settingsInput<Content: View>(_ field: SettingsField, label: String, @ViewBuilder input: () -> Content) -> some View {
        input()
            .textFieldStyle(.plain)
            .focused($settingsFieldFocus, equals: field)
            .accessibilityLabel(label)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(ThemeA.textPrimary)
            .padding(.horizontal, 9)
            .frame(minHeight: 26)
            .background(ThemeA.recessedBg, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(settingsFieldFocus == field ? ThemeA.cobalt : ThemeA.controlBorder)
                    .allowsHitTesting(false)
            }
            .id(field)
    }

    private func revealSettingsError(_ scroll: ScrollViewProxy) {
        guard let field = vm.settingsErrorField else { return }
        vm.openSettingsDropdownID = nil
        DispatchQueue.main.async {
            guard activeTab == 2, vm.settingsErrorField == field else { return }
            scroll.scrollTo(field, anchor: .center)
            settingsFieldFocus = field
        }
    }

    private func settingsSaveBar(_ scroll: ScrollViewProxy) -> some View {
        HStack(spacing: 10) {
            if !vm.settingsStatusMsg.isEmpty {
                Text(vm.settingsStatusMsg)
                    .font(.system(size: 10.5))
                    .foregroundStyle(vm.settingsStatusIsError ? ThemeA.coralRed : ThemeA.emerald)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer()
            }

            Button(action: {
                if !vm.saveSettingsAndSecrets() { revealSettingsError(scroll) }
            }) {
                Label(
                    vm.saveFeedbackActive ? L10n.savedFeedback(lang) : L10n.saveSettings(lang),
                    systemImage: vm.saveFeedbackActive ? "checkmark.circle.fill" : "checkmark"
                )
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(minHeight: 27)
                .background(
                    LinearGradient(
                        colors: vm.saveFeedbackActive
                            ? [ThemeA.emerald, Color(red: 22/255, green: 163/255, blue: 74/255)]
                            : [Color(red: 37/255, green: 99/255, blue: 235/255),
                               Color(red: 29/255, green: 78/255, blue: 216/255)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.22), lineWidth: 0.75))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: vm.saveFeedbackActive)
            }
            .buttonStyle(TactilePressStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(ThemeA.recessedBg.opacity(0.6))
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button(action: {
                if vm.health.state == .missing || vm.health.logPath.isEmpty {
                    switchTab(2)
                } else {
                    vm.openFileSafely(vm.health.logPath)
                }
            }) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(vm.health.state == .healthy ? ThemeA.emerald : (vm.health.state == .failed ? ThemeA.coralRed : ThemeA.amber))
                        .frame(width: 6, height: 6)
                    Text(L10n.lmemoryHealthLabel(vm.health.state, lang))
                        .font(.system(size: 10.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(healthHovered ? ThemeA.textPrimary : ThemeA.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 21)
                .background(.white.opacity(healthHovered ? 0.09 : 0.035), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(healthHovered ? ThemeA.controlBorder : ThemeA.outerBorder))
                .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(TactilePressStyle())
            .onHover { healthHovered = $0 }
            .help(L10n.healthTooltip(vm.health, lang))
            .accessibilityLabel(L10n.lmemoryHealthLabel(vm.health.state, lang))

            Spacer()

            if !vm.todoMarkdownPath.isEmpty {
                Button(action: { vm.openFileSafely(vm.todoMarkdownPath) }) {
                    HStack(spacing: 4) {
                        Text(L10n.dailyTodoFileLabel(lang))
                            .font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundColor(ThemeA.cobaltText)
                }
                .buttonStyle(TactilePressStyle())
                .help(L10n.openTodoMdHelp(lang))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(ThemeA.barBg)
    }

    // MARK: - Icon & Color Helpers

    private func sectionLabel(icon: String, title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10.5))
            Text(count > 0 ? "\(title) \(count)" : title)
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundColor(color)
    }

    private func toolIcon(_ source: TaskSource) -> String {
        switch source {
        case .antigravity: return "sparkles"
        case .codex: return "terminal"
        case .claude: return "bubble.left.and.text.bubble.right"
        case .workbuddy: return "briefcase"
        case .zcode: return "chevron.left.forwardslash.chevron.right"
        case .launchd: return "gearshape.2"
        case .custom: return "bolt"
        }
    }

    private func toolColor(_ source: TaskSource) -> Color {
        switch source {
        case .antigravity: return ThemeA.cobaltText
        case .codex: return Color(red: 167/255, green: 139/255, blue: 250/255)
        case .claude: return Color(red: 251/255, green: 146/255, blue: 60/255)
        case .workbuddy: return Color(red: 52/255, green: 211/255, blue: 153/255)
        case .zcode: return Color(red: 251/255, green: 191/255, blue: 36/255)
        case .launchd: return ThemeA.amber
        case .custom: return ThemeA.emerald
        }
    }

    private func statusColor(_ status: RunStatus) -> Color {
        switch status {
        case .error, .missed: return ThemeA.coralRed
        case .attention: return ThemeA.amber
        case .success: return ThemeA.emerald
        case .running: return ThemeA.cobalt
        case .stopped, .unknown: return ThemeA.textMuted
        }
    }

    private func levelIcon(_ lv: NotifyLevel) -> String {
        switch lv {
        case .priority: return "star.fill"
        case .normal: return "bell.fill"
        case .muted: return "bell.slash.fill"
        }
    }

    private func levelColor(_ lv: NotifyLevel) -> Color {
        switch lv {
        case .priority: return ThemeA.amber
        case .normal: return ThemeA.textSecondary
        case .muted: return ThemeA.textMuted
        }
    }
}

// MARK: - Theme-Matched Custom Controls (No Native Aqua Widgets)

private struct SettingsButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(ThemeA.textPrimary)
                .padding(.horizontal, 10)
                .frame(minHeight: 26)
                .background(.white.opacity(hovered ? 0.10 : 0.055), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? ThemeA.cobalt : ThemeA.controlBorder))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(TactilePressStyle())
        .focused($focused)
        .onHover { hovered = $0 }
    }
}

private struct DarkCheckbox: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(DarkCheckboxStyle())
    }
}

private struct DarkCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        DarkCheckboxRow(configuration: configuration)
    }
}

private struct DarkCheckboxRow: View {
    let configuration: ToggleStyle.Configuration

    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        Button(action: { configuration.isOn.toggle() }) {
            HStack(spacing: 8) {
                shape
                    .fill(configuration.isOn ? ThemeA.cobalt : ThemeA.recessedBg)
                    .frame(width: 15, height: 15)
                    .overlay(shape.strokeBorder(configuration.isOn ? ThemeA.cobalt : ThemeA.controlBorder))
                    .overlay {
                        if configuration.isOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }

                configuration.label
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ThemeA.textPrimary)

                Spacer(minLength: 0)
            }
            .frame(minHeight: 24)
            .background(hovered ? .white.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(focused ? ThemeA.cobalt : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle(scale: 0.99))
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.checkbox)
        }
    }
}

private struct DarkDropdown<Value: Hashable>: View {
    private enum FocusTarget: Hashable {
        case trigger, option(Value)
    }

    let id: String
    let label: String
    @Binding var openId: String?
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    let scroll: ScrollViewProxy

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: FocusTarget?
    @State private var hoveredOption: Value?
    @State private var triggerHovered = false

    private var isOpen: Bool { openId == id }
    private var currentOption: (value: Value, label: String)? {
        options.first(where: { $0.value == selection }) ?? options.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Text(currentOption?.label ?? "")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ThemeA.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ThemeA.textSecondary)
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isOpen)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(minHeight: 26)
                .background(ThemeA.recessedBg, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(
                        isOpen || focus == .trigger ? ThemeA.cobalt : (triggerHovered ? .white.opacity(0.28) : ThemeA.controlBorder)
                    )
                }
                .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(TactilePressStyle(scale: 0.99))
            .focused($focus, equals: .trigger)
            .onKeyPress(.return) { toggle(); return .handled }
            .onKeyPress(.downArrow) { moveFocus(1) }
            .onKeyPress(.upArrow) { moveFocus(-1) }
            .onHover { triggerHovered = $0 }
            .accessibilityLabel(label)
            .accessibilityValue(currentOption?.label ?? "")
            .help(currentOption?.label ?? label)

            if isOpen {
                VStack(spacing: 1) {
                    ForEach(options, id: \.value, content: optionRow)
                }
                .padding(4)
                .background(ThemeA.dropdownBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ThemeA.controlBorder))
                .shadow(color: .black.opacity(0.28), radius: 7, y: 3)
                .onAppear {
                    if let option = currentOption {
                        scroll.scrollTo(FocusTarget.option(option.value))
                    }
                }
            }
        }
        .onChange(of: openId) { oldValue, newValue in
            if oldValue == id && newValue == nil {
                focus = .trigger
            }
        }
        .onChange(of: focus) { _, target in
            if let target, case .option = target { scroll.scrollTo(target) }
        }
    }

    private func toggle() {
        openId = isOpen ? nil : id
        focus = .trigger
    }

    private func moveFocus(_ direction: Int) -> KeyPress.Result {
        guard let current = currentOption else { return .ignored }
        if !isOpen { openId = id }
        if case .option(let value) = focus,
           let index = options.firstIndex(where: { $0.value == value }),
           options.indices.contains(index + direction) {
            focus = .option(options[index + direction].value)
        } else if focus == .trigger {
            let value = current.value
            DispatchQueue.main.async {
                if isOpen && focus == .trigger { focus = .option(value) }
            }
        }
        return .handled
    }

    private func optionRow(_ option: (value: Value, label: String)) -> some View {
        let isSelected = option.value == selection
        let target = FocusTarget.option(option.value)
        let shape = RoundedRectangle(cornerRadius: 5)
        return Button(action: { select(option.value) }) {
            HStack(spacing: 8) {
                Text(option.label)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? ThemeA.cobaltText : ThemeA.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(ThemeA.cobaltText)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .frame(minHeight: 22)
            .background(isSelected ? ThemeA.cobaltSoft : (hoveredOption == option.value ? .white.opacity(0.065) : .clear), in: shape)
            .overlay(shape.strokeBorder(focus == target ? ThemeA.cobalt : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focus, equals: target)
        .onKeyPress(.return) {
            select(option.value)
            return .handled
        }
        .onKeyPress(.downArrow) { moveFocus(1) }
        .onKeyPress(.upArrow) { moveFocus(-1) }
        .onHover { hovered in
            if hovered { hoveredOption = option.value }
            else if hoveredOption == option.value { hoveredOption = nil }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(option.label)
        .id(target)
    }

    private func select(_ value: Value) {
        selection = value
        openId = nil
    }
}

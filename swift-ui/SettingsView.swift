import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: QuotaStore
    @ObservedObject var uiState: PopoverUIState
    let p: YosemitePalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var versionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.3.0"
    }

    var body: some View {
        VStack(spacing: 10) {
            displayCard
            quotasCard
            statsAndSystemCard
        }
    }

    // MARK: - Card 1: Display, Threshold & Polling

    private var displayCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("显示与提醒")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.ink)

            settingSegmentedRow(title: "额度视图") {
                HStack(spacing: 2) {
                    segmentButton(
                        title: "已用量",
                        selected: store.settings.quotaViewMode == .used,
                        targetId: "settings.view.used"
                    ) {
                        store.setQuotaViewMode(.used)
                    }
                    segmentButton(
                        title: "剩余量",
                        selected: store.settings.quotaViewMode == .remaining,
                        targetId: "settings.view.remaining"
                    ) {
                        store.setQuotaViewMode(.remaining)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(p.surface)
                )
            }

            settingSegmentedRow(title: "已用预警阈值") {
                HStack(spacing: 2) {
                    ForEach([(80, "80%"), (85, "85%"), (90, "90%"), (0, "关")], id: \.0) { value, label in
                        segmentButton(
                            title: label,
                            selected: store.settings.alertThreshold == value,
                            targetId: "settings.alert.\(value)"
                        ) {
                            store.setAlertThreshold(value)
                        }
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(p.surface)
                )
            }

            settingSegmentedRow(title: "刷新频率") {
                HStack(spacing: 2) {
                    ForEach([(60, "1分"), (180, "3分"), (300, "5分"), (600, "10分")], id: \.0) { sec, label in
                        segmentButton(
                            title: label,
                            selected: store.settings.refreshIntervalSec == sec,
                            targetId: "settings.refresh.\(sec)"
                        ) {
                            store.setRefreshInterval(sec)
                        }
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(p.surface)
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(cardBackground)
    }

    // MARK: - Card 2: Subscription Quota Visibility & Order

    private var quotasCard: some View {
        let items = store.orderedCatalogQuotas
        let visibleCount = items.filter { !$0.isHidden }.count

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("订阅额度")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.ink)
                Spacer()
                Text("隐藏或调整顺序")
                    .font(.system(size: 10))
                    .foregroundStyle(p.subtle)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 5)

            VStack(spacing: 1) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    let isLastVisible = !item.isHidden && visibleCount <= 1
                    HStack(spacing: 6) {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                                store.toggleQuotaHidden(id: item.id)
                            }
                        } label: {
                            Image(systemName: item.isHidden ? "eye.slash" : "eye")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(item.isHidden ? p.subtle : p.lavender)
                                .frame(width: 24, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isLastVisible)
                        .opacity(isLastVisible ? 0.35 : 1.0)
                        .e2eTarget("settings.quota.toggle.\(item.id)")
                        .help(isLastVisible ? "至少保留一项显示" : (item.isHidden ? "显示" : "隐藏"))

                        Text(item.shortTag)
                            .font(.system(size: 9, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(item.isHidden ? p.subtle : p.muted)
                            .frame(width: 28, height: 15)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(p.surface)
                            )

                        Text(item.label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(item.isHidden ? p.subtle : p.ink)
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        reorderPair(
                            upTarget: "settings.quota.up.\(item.id)",
                            downTarget: "settings.quota.down.\(item.id)",
                            canMoveUp: idx > 0,
                            canMoveDown: idx < items.count - 1,
                            onUp: {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                    store.moveQuota(id: item.id, delta: -1)
                                }
                            },
                            onDown: {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                    store.moveQuota(id: item.id, delta: 1)
                                }
                            }
                        )
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 25)
                    .opacity(item.isHidden ? 0.65 : 1.0)
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 7)
        }
        .background(cardBackground)
    }

    // MARK: - Card 3: Local Stats Agents & System Actions

    private var statsAndSystemCard: some View {
        let agents = store.orderedAgentCatalog

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("本地用量统计")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.ink)
                Spacer()
                yosemiteSwitch(
                    isOn: store.settings.showLocalStats,
                    targetId: "settings.stats.toggle"
                ) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        store.toggleShowLocalStats()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, store.settings.showLocalStats ? 5 : 9)

            if store.settings.showLocalStats {
                VStack(spacing: 1) {
                    ForEach(Array(agents.enumerated()), id: \.element.id) { idx, ag in
                        HStack(spacing: 6) {
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                                    store.toggleAgentHidden(id: ag.id)
                                }
                            } label: {
                                Image(systemName: ag.isHidden ? "eye.slash" : "eye")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(ag.isHidden ? p.subtle : p.lavender)
                                    .frame(width: 24, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .e2eTarget("settings.agent.toggle.\(ag.id)")
                            .help(ag.isHidden ? "显示" : "隐藏")

                            Circle()
                                .fill(p.agentColor(ag.id))
                                .frame(width: 6, height: 6)
                                .opacity(ag.isHidden ? 0.32 : 1.0)

                            Text(ag.label)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(ag.isHidden ? p.subtle : p.ink)
                                .lineLimit(1)

                            Spacer(minLength: 6)

                            reorderPair(
                                upTarget: "settings.agent.up.\(ag.id)",
                                downTarget: "settings.agent.down.\(ag.id)",
                                canMoveUp: idx > 0,
                                canMoveDown: idx < agents.count - 1,
                                onUp: {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                        store.moveAgent(id: ag.id, delta: -1)
                                    }
                                },
                                onDown: {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                        store.moveAgent(id: ag.id, delta: 1)
                                    }
                                }
                            )
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .opacity(ag.isHidden ? 0.65 : 1.0)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 7)
            }

            divider

            HStack(spacing: 8) {
                Text("开机自动启动")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(p.ink)
                Spacer()
                yosemiteSwitch(
                    isOn: store.isAutostartEnabled,
                    targetId: "settings.autostart.toggle"
                ) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        store.toggleAutostart()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            divider

            HStack(spacing: 6) {
                Text("QuotaBar v\(versionString)")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(p.subtle)
                Spacer()
                footerActionButton(title: "检查更新", danger: false, targetId: "settings.check_update") {
                    store.requestCheckUpdate()
                }
                footerActionButton(title: "退出", danger: true, targetId: "settings.quit") {
                    store.requestQuit()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(cardBackground)
    }

    // MARK: - Controls

    private func settingSegmentedRow<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(p.muted)
            Spacer(minLength: 6)
            content()
        }
    }

    private func segmentButton(title: String, selected: Bool, targetId: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                action()
            }
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(selected ? p.ink : p.muted)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(selected ? (colorScheme == .dark ? Color.white.opacity(0.16) : p.cardHover) : Color.clear)
                        .shadow(color: selected ? Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08) : .clear, radius: 1, x: 0, y: 0.5)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .strokeBorder(selected && colorScheme == .dark ? p.lineStrong : .clear, lineWidth: 0.6)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .e2eTarget(targetId)
    }

    private func reorderPair(
        upTarget: String,
        downTarget: String,
        canMoveUp: Bool,
        canMoveDown: Bool,
        onUp: @escaping () -> Void,
        onDown: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 2) {
            Button(action: onUp) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(canMoveUp ? p.muted : p.subtle.opacity(0.32))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canMoveUp)
            .e2eTarget(upTarget)
            .help("上移")

            Button(action: onDown) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(canMoveDown ? p.muted : p.subtle.opacity(0.32))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canMoveDown)
            .e2eTarget(downTarget)
            .help("下移")
        }
    }

    private func yosemiteSwitch(isOn: Bool, targetId: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? p.lavenderBar : p.track)
                    .frame(width: 30, height: 17)
                Circle()
                    .fill(Color.white)
                    .frame(width: 13, height: 13)
                    .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 0.5)
                    .padding(2)
            }
            .frame(width: 32, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .e2eTarget(targetId)
    }

    private func footerActionButton(title: String, danger: Bool, targetId: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(danger ? p.danger : p.ink)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(danger ? p.dangerSoft : p.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(danger ? p.dangerBorder : p.line, lineWidth: 0.75)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .e2eTarget(targetId)
    }

    private var divider: some View {
        Rectangle()
            .fill(p.line)
            .frame(height: 0.75)
            .padding(.horizontal, 12)
    }

    private var cardBackground: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(p.card)
                .shadow(color: p.cardShadow, radius: 2, x: 0, y: 1)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(p.line, lineWidth: 0.75)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [p.cardRimTop, .clear],
                        startPoint: .top,
                        endPoint: .center
                    ),
                    lineWidth: 0.75
                )
                .padding(0.75)
        }
    }
}

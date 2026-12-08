import AppKit
import SwiftUI

struct CardView: View {
    @ObservedObject var bridge: EngineBridge
    @ObservedObject var appearance: AppearanceSettings
    let onOpenSettings: () -> Void
    let onTogglePin: (Bool) -> Void
    let onLayoutMetrics: (CGFloat, Bool) -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    @State private var showOriginPopover = false
    @State private var hoveredRowId: String?
    @State private var scrollContentHeight: CGFloat = 380
    @State private var scrollViewportHeight: CGFloat = 380
    @State private var cardSize: CGSize = CGSize(width: 636, height: 540)

    private var effectiveColorScheme: ColorScheme {
        appearance.themeMode.colorScheme ?? systemColorScheme
    }

    private var palette: CardThemePalette {
        CardThemePalette(
            colorScheme: effectiveColorScheme,
            materialStyle: appearance.materialStyle,
            backgroundOpacity: appearance.backgroundOpacity
        )
    }

    private var density: UIDensity { appearance.density }
    private var corners: CornerStyle { appearance.cornerStyle }

    private let quickCities: [(code: String, name: String)] = [
        ("SZX", "深圳"), ("HKG", "香港"), ("CAN", "广州"),
        ("MFM", "澳门"), ("SHA", "上海"), ("BJS", "北京"),
        ("HGH", "杭州"), ("CTU", "成都"), ("XMN", "厦门")
    ]

    private struct OriginBoard: Identifiable {
        let code: String
        let name: String
        let source: String
        var id: String { code }
    }

    private var originBoards: [OriginBoard] {
        let codes = bridge.activeOriginCodes
        let snapMap: [String: OriginEntry] = Dictionary(
            uniqueKeysWithValues: (bridge.snapshot?.origins ?? []).map { ($0.code, $0) }
        )
        let primaryCode = bridge.config?.effectivePrimaryOriginCode ?? codes.first ?? "SZX"
        let isAuto = bridge.isAutoLocationEnabled

        return codes.map { code in
            let name = AirportCatalog.shared.displayName(for: code)
            let src: String
            if isAuto && code == primaryCode {
                src = bridge.config?.resolvedOriginSource ?? snapMap[code]?.source ?? "fallback"
            } else if isAuto {
                src = "extra"
            } else {
                src = "manual"
            }
            return OriginBoard(code: code, name: name, source: src)
        }
    }

    private func reportNaturalMetrics() {
        guard scrollContentHeight > 10 else { return }
        let measuredChrome: CGFloat
        if cardSize.height > 120 && scrollViewportHeight > 10 {
            measuredChrome = max(108, cardSize.height - scrollViewportHeight)
        } else {
            measuredChrome = (bridge.statusBanner != nil ? 168 : 136) + (density == .large ? 16 : 0)
        }
        let naturalHeight = ceil(measuredChrome + max(scrollContentHeight, 130))
        onLayoutMetrics(naturalHeight, shouldShowBargainsSection)
    }

    var body: some View {
        GeometryReader { cardGeo in
            let availW = max(320, cardGeo.size.width)
            let colCount: CGFloat = shouldShowBargainsSection ? 3 : 2
            let colWidth = max(
                140,
                (availW - density.outerPadding * 2 - density.groupPadding * 2 - (colCount - 1) * 17) / colCount
            )
            let showSparkline = colWidth >= (density == .large ? 275 : 246)
            let showColSubtitle = colWidth >= (density == .large ? 265 : 238)
            let showColTime = colWidth >= 205
            let compactHeader = availW < 560

            VStack(alignment: .leading, spacing: density.sectionSpacing) {
                headerBar(compact: compactHeader)
                    .fixedSize(horizontal: false, vertical: true)

                if let banner = bridge.statusBanner {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: density.font(11)))
                            .foregroundStyle(palette.accentCyan)
                        Text(banner)
                            .font(.system(size: density.font(11), weight: .medium))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.bannerFill)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .fixedSize(horizontal: false, vertical: true)
                }

                pinnedColumnsHeader(showSubtitle: showColSubtitle, showTime: showColTime)
                    .fixedSize(horizontal: false, vertical: true)

                originBoardsScrollBody(showSparkline: showSparkline)

                footerBar(compact: compactHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(density.outerPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .foregroundStyle(palette.primaryText)
            .background(cardBackdrop)
            .clipShape(RoundedRectangle(cornerRadius: corners.outerRadius, style: .continuous))
            .onAppear {
                cardSize = cardGeo.size
                reportNaturalMetrics()
            }
            .onChange(of: cardGeo.size) { _, newSize in
                cardSize = newSize
            }
        }
        .preferredColorScheme(appearance.themeMode.colorScheme)
        .onChange(of: showOriginPopover) { _, open in
            appearance.isOriginPopoverOpen = open
        }
        .onChange(of: shouldShowBargainsSection) { _, _ in
            reportNaturalMetrics()
        }
        .onChange(of: bridge.statusBanner) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                reportNaturalMetrics()
            }
        }
        .onChange(of: appearance.density) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                reportNaturalMetrics()
            }
        }
    }

    private var cardBackdrop: some View {
        ZStack {
            VisualEffectBackground(
                material: palette.visualEffectMaterial,
                blendingMode: .behindWindow,
                cornerRadius: corners.outerRadius,
                alphaValue: palette.visualEffectAlpha
            )
            RoundedRectangle(cornerRadius: corners.outerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: palette.backdropGradientColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            RoundedRectangle(cornerRadius: corners.outerRadius, style: .continuous)
                .strokeBorder(palette.outerInnerHighlight, lineWidth: 1.0)
                .padding(0.75)
            RoundedRectangle(cornerRadius: corners.outerRadius, style: .continuous)
                .strokeBorder(palette.outerBorder, lineWidth: 0.75)
        }
    }

    // MARK: - Top Header Bar (Multi-Origin Selector + Window Controls)

    private func headerBar(compact: Bool) -> some View {
        let boards = originBoards
        let maxChips = compact ? 2 : 4
        let ctrlSize = density.headerControlSize

        return HStack(spacing: 7) {
            Button {
                showOriginPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "airplane.departure")
                        .font(.system(size: density.font(11.5), weight: .semibold))
                        .foregroundStyle(palette.accentCyan)

                    HStack(spacing: 4) {
                        ForEach(boards.prefix(maxChips)) { b in
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(b.source == "corelocation" ? palette.locationGreen : palette.accentCyan)
                                    .frame(width: 5, height: 5)
                                Text(b.name)
                                    .font(.system(size: density.font(12), weight: .bold))
                                    .foregroundStyle(palette.primaryText)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.originChipFill)
                            .clipShape(Capsule())
                        }
                        if boards.count > maxChips {
                            Text("+\(boards.count - maxChips)")
                                .font(.system(size: density.font(10.5), weight: .semibold))
                                .foregroundStyle(palette.secondaryText)
                        }
                    }

                    HStack(spacing: 2) {
                        Image(systemName: "plus")
                            .font(.system(size: density.font(9), weight: .bold))
                        if !compact {
                            Text("多选出发地")
                                .font(.system(size: density.font(10.5), weight: .medium))
                        }
                    }
                    .foregroundStyle(palette.secondaryText)
                    .padding(.leading, 2)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.headerControlFill)
                .overlay(
                    Capsule().strokeBorder(palette.headerPillBorder, lineWidth: 0.5)
                )
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("点击勾选或取消多个出发城市（每个城市独立展示随时出发与固定日期）")
            .popover(isPresented: $showOriginPopover, arrowEdge: .bottom) {
                originQuickMenu
            }

            Spacer(minLength: 4)

            if appearance.isLocked {
                Button {
                    appearance.isLocked = false
                } label: {
                    Image(systemName: "lock.fill")
                        .font(.system(size: density.font(11), weight: .medium))
                        .foregroundStyle(palette.accentCyan)
                        .frame(width: ctrlSize, height: ctrlSize)
                        .background(palette.headerControlFill)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("浮窗位置与大小已锁定（点击解锁以拖拽移动或缩放）")
            }

            // Pin on top / Desktop layer toggle
            Button {
                bridge.isPinnedOnTop.toggle()
                onTogglePin(bridge.isPinnedOnTop)
            } label: {
                Image(systemName: bridge.isPinnedOnTop ? "pin.fill" : "pin")
                    .font(.system(size: density.font(12), weight: .medium))
                    .foregroundStyle(bridge.isPinnedOnTop ? palette.pinOrange : palette.secondaryText)
                    .frame(width: ctrlSize, height: ctrlSize)
                    .background(palette.headerControlFill)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(bridge.isPinnedOnTop ? "当前：置顶浮窗（点击切回桌面层）" : "当前：桌面层（点击临时置顶）")

            // Manual refresh all button
            Button {
                let optionHeld = NSEvent.modifierFlags.contains(.option)
                bridge.manualRefresh(mode: "all", bypassCooldown: optionHeld)
            } label: {
                ZStack {
                    if bridge.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: density.font(12), weight: .semibold))
                            .foregroundStyle(bridge.cooldownRemaining > 0 ? palette.secondaryText : palette.primaryText)
                    }
                }
                .frame(width: ctrlSize, height: ctrlSize)
                .background(palette.headerControlStrongFill)
                .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(bridge.isRefreshing)
            .help(
                bridge.cooldownRemaining > 0
                    ? "冷却中 (\(bridge.cooldownRemaining)s)，按住 Option 点击可强制刷新"
                    : "立即刷新全部出发地往返票价（按住 Option 点击忽略冷却）"
            )

            // Settings button
            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: density.font(12), weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: ctrlSize, height: ctrlSize)
                    .background(palette.headerControlFill)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("航线、多出发地与外观个性设置")
        }
    }

    private var originQuickMenu: some View {
        let activeCodes = Set(bridge.activeOriginCodes)
        let autoBinding = Binding<Bool>(
            get: { bridge.isAutoLocationEnabled },
            set: { bridge.setAutoIncludeLocation($0) }
        )

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("出发城市（支持多选）")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("已选 \(activeCodes.count) 城")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Toggle(isOn: autoBinding) {
                HStack(spacing: 5) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.green)
                    Text("自动包含当前定位")
                        .font(.system(size: 12))
                }
            }
            .toggleStyle(.checkbox)

            Divider()

            Text("勾选城市将在卡片中独立成组展示")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(quickCities, id: \.code) { city in
                    let isSelected = activeCodes.contains(city.code)
                    Button {
                        bridge.toggleOriginCity(city.code)
                    } label: {
                        HStack(spacing: 3) {
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            Text(city.name)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .foregroundStyle(isSelected ? .white : .primary)
                        .background(
                            isSelected
                                ? Color.accentColor.opacity(0.75)
                                : Color.primary.opacity(0.08)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(
                                    isSelected ? Color.accentColor.opacity(0.9) : Color.clear,
                                    lineWidth: 0.75
                                )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Button {
                showOriginPopover = false
                onOpenSettings()
            } label: {
                HStack {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 11))
                    Text("搜索添加更多出发城市…")
                        .font(.system(size: 11.5))
                    Spacer()
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .frame(width: 248)
        .preferredColorScheme(appearance.themeMode.colorScheme)
    }

    // MARK: - Pinned Parallel Columns Header (随时出发 | 固定日期 | 同期羊毛)

    private func pinnedColumnsHeader(showSubtitle: Bool, showTime: Bool) -> some View {
        let winDays = bridge.snapshot?.explore.windowDays ?? bridge.config?.explore.windowDays ?? 30
        let isExpRT = bridge.snapshot?.explore.isRoundTrip ?? ((bridge.config?.explore.effectiveTripType ?? "roundtrip") == "roundtrip")
        let stayMin = bridge.snapshot?.explore.stayMinDays ?? bridge.config?.explore.effectiveStayMin ?? 3
        let stayMax = bridge.snapshot?.explore.stayMaxDays ?? bridge.config?.explore.effectiveStayMax ?? 7
        let fixedCount = bridge.snapshot?.fixed.items.count ?? bridge.config?.fixed.routes.count ?? 0
        let showBargains = shouldShowBargainsSection

        return HStack(spacing: 8) {
            // Column 1 Header: 随时出发
            columnHeaderCell(
                icon: "sparkles",
                iconColor: palette.accentCyan,
                title: "随时出发",
                subtitle: isExpRT ? "未来\(winDays)天往返 · \(stayMin)-\(stayMax)天" : "未来\(winDays)天单程",
                showSubtitle: showSubtitle,
                showTime: showTime,
                updatedAt: bridge.snapshot?.explore.updatedAt,
                isRefreshing: bridge.refreshingSection == "explore" || bridge.refreshingSection == "all",
                onRefresh: { bridge.manualRefresh(mode: "explore", bypassCooldown: true) }
            )

            Rectangle()
                .fill(palette.divider)
                .frame(width: 0.75, height: 18)

            // Column 2 Header: 固定日期
            columnHeaderCell(
                icon: "calendar",
                iconColor: palette.pinOrange,
                title: "固定日期",
                subtitle: "往返追踪 (\(fixedCount))",
                showSubtitle: showSubtitle,
                showTime: showTime,
                updatedAt: bridge.snapshot?.fixed.updatedAt,
                isRefreshing: bridge.refreshingSection == "fixed" || bridge.refreshingSection == "all",
                onRefresh: { bridge.manualRefresh(mode: "fixed", bypassCooldown: true) }
            )

            if showBargains {
                Rectangle()
                    .fill(palette.divider)
                    .frame(width: 0.75, height: 18)

                // Column 3 Header: 同期羊毛
                bargainsColumnHeaderCell(showSubtitle: showSubtitle, showTime: showTime)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.columnHeaderFill)
        .clipShape(RoundedRectangle(cornerRadius: corners.headerBarRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corners.headerBarRadius, style: .continuous)
                .strokeBorder(palette.columnHeaderBorder, lineWidth: 0.5)
        )
    }

    private func bargainsColumnHeaderCell(showSubtitle: Bool, showTime: Bool) -> some View {
        let scope = bridge.config?.effectiveBargains.scope
            ?? bridge.snapshot?.bargains?.effectiveScope
            ?? "intl"
        let isRefreshing = bridge.refreshingSection == "bargains"
            || bridge.refreshingSection == "fixed"
            || bridge.refreshingSection == "all"
        let tm = Formatters.shortTime(bridge.snapshot?.bargains?.updatedAt)

        return HStack(spacing: 5) {
            Image(systemName: "flame.fill")
                .font(.system(size: density.font(10.5), weight: .semibold))
                .foregroundStyle(palette.bargainAmber)
            Text("同期羊毛")
                .font(.system(size: density.font(12), weight: .bold))
                .lineLimit(1)

            Button {
                bridge.cycleBargainScope()
            } label: {
                Text(BargainConfig.scopeLabel(scope))
                    .font(.system(size: density.font(9), weight: .semibold))
                    .foregroundStyle(palette.bargainAmber)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(palette.bargainAmber.opacity(palette.isDark ? 0.16 : 0.14))
                    .overlay(
                        Capsule().strokeBorder(palette.bargainAmber.opacity(0.35), lineWidth: 0.5)
                    )
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(bridge.isRefreshing)
            .help("当前范围：\(BargainConfig.scopeLongLabel(scope))（点击快速切换：境外 / 全部 / 国内）")

            if showSubtitle {
                Text("同固定日期")
                    .font(.system(size: density.font(9.5), weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 2)

            if showTime && !tm.isEmpty {
                Text(tm)
                    .font(.system(size: density.font(9.5), design: .monospaced))
                    .foregroundStyle(palette.tertiaryText)
            }

            Button {
                bridge.manualRefresh(mode: "bargains", bypassCooldown: true)
            } label: {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.62)
                        .frame(width: 15, height: 15)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: density.font(9.5), weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 15, height: 15)
                }
            }
            .buttonStyle(.plain)
            .disabled(bridge.isRefreshing)
            .help("仅重新扫描「同期羊毛」")
        }
        .frame(maxWidth: .infinity)
    }

    private func columnHeaderCell(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String,
        showSubtitle: Bool,
        showTime: Bool,
        updatedAt: String?,
        isRefreshing: Bool,
        onRefresh: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: density.font(10.5), weight: .semibold))
                .foregroundStyle(iconColor)
            Text(title)
                .font(.system(size: density.font(12), weight: .bold))
                .lineLimit(1)
            if showSubtitle {
                Text(subtitle)
                    .font(.system(size: density.font(9.5), weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 2)

            let tm = Formatters.shortTime(updatedAt)
            if showTime && !tm.isEmpty {
                Text(tm)
                    .font(.system(size: density.font(9.5), design: .monospaced))
                    .foregroundStyle(palette.tertiaryText)
            }

            Button(action: onRefresh) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.62)
                        .frame(width: 15, height: 15)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: density.font(9.5), weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 15, height: 15)
                }
            }
            .buttonStyle(.plain)
            .disabled(bridge.isRefreshing)
            .help("仅刷新「\(title)」")
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Scrollable Per-Origin Parallel Boards (Elastic Height)

    private func originBoardsScrollBody(showSparkline: Bool) -> some View {
        let boards = originBoards
        let multiOrigin = boards.count > 1

        return ScrollView(.vertical, showsIndicators: scrollContentHeight > scrollViewportHeight + 2) {
            VStack(alignment: .leading, spacing: density.sectionSpacing + 1) {
                ForEach(boards) { board in
                    originGroupView(board: board, multiOrigin: multiOrigin, showSparkline: showSparkline)
                }
            }
            .padding(.bottom, 2)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            scrollContentHeight = geo.size.height
                            reportNaturalMetrics()
                        }
                        .onChange(of: geo.size.height) { _, newH in
                            if abs(scrollContentHeight - newH) >= 1 {
                                scrollContentHeight = newH
                                reportNaturalMetrics()
                            }
                        }
                }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            GeometryReader { vpGeo in
                Color.clear
                    .onAppear {
                        scrollViewportHeight = vpGeo.size.height
                        reportNaturalMetrics()
                    }
                    .onChange(of: vpGeo.size.height) { _, newH in
                        if abs(scrollViewportHeight - newH) >= 1 {
                            scrollViewportHeight = newH
                        }
                    }
            }
        )
    }

    private func originGroupView(board: OriginBoard, multiOrigin: Bool, showSparkline: Bool) -> some View {
        let exploreItems = bridge.snapshot?.explore.items ?? []
        let fixedItems = bridge.snapshot?.fixed.items ?? []

        return VStack(alignment: .leading, spacing: 7) {
            // Origin Group Header
            HStack(spacing: 6) {
                Image(systemName: board.source == "corelocation" ? "location.fill" : "airplane.departure")
                    .font(.system(size: density.font(10.5), weight: .semibold))
                    .foregroundStyle(board.source == "corelocation" ? palette.locationGreen : palette.accentCyan)

                Text("\(board.name)出发")
                    .font(.system(size: density.font(12.5), weight: .bold))
                Text(board.code)
                    .font(.system(size: density.font(9.5), weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(palette.codeBadgeFill)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                Text(OriginSnapshot.badge(for: board.source))
                    .font(.system(size: density.font(9.5), weight: .medium))
                    .foregroundStyle(palette.secondaryText)

                Spacer()

                if multiOrigin {
                    Button {
                        bridge.toggleOriginCity(board.code)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: density.font(9), weight: .semibold))
                            .foregroundStyle(palette.secondaryText)
                            .frame(width: 18, height: 18)
                            .background(palette.headerControlFill)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("取消「\(board.name)出发」")
                }
            }
            .padding(.horizontal, 2)

            // Parallel Columns for this Origin (2 Columns or 3 Columns with 同期羊毛)
            HStack(alignment: .top, spacing: 8) {
                // COLUMN 1: 随时出发 (Explore)
                VStack(spacing: density.rowSpacing) {
                    if exploreItems.isEmpty {
                        emptyCell(text: bridge.isRefreshing ? "正在查询往返低价..." : "暂无随时出发目的地")
                    } else {
                        ForEach(exploreItems) { item in
                            exploreCell(
                                item: item,
                                originCode: board.code,
                                multiOrigin: multiOrigin,
                                showSparkline: showSparkline
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)

                Rectangle()
                    .fill(palette.subtleDivider)
                    .frame(width: 0.75)
                    .padding(.vertical, 2)

                // COLUMN 2: 固定日期 (Fixed)
                VStack(spacing: density.rowSpacing) {
                    if fixedItems.isEmpty {
                        emptyCell(text: bridge.isRefreshing ? "正在查询固定日期..." : "暂无固定日期航线")
                    } else {
                        ForEach(fixedItems) { item in
                            fixedCell(
                                item: item,
                                originCode: board.code,
                                multiOrigin: multiOrigin,
                                showSparkline: showSparkline
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)

                // COLUMN 3: 同期羊毛 (Same-Date Bargains)
                if shouldShowBargainsSection {
                    Rectangle()
                        .fill(palette.subtleDivider)
                        .frame(width: 0.75)
                        .padding(.vertical, 2)

                    bargainsColumn(originCode: board.code)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .padding(density.groupPadding)
        .background(palette.groupFill)
        .clipShape(RoundedRectangle(cornerRadius: corners.groupRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corners.groupRadius, style: .continuous)
                .strokeBorder(palette.groupBorder, lineWidth: 0.75)
        )
    }

    private func emptyCell(text: String) -> some View {
        HStack {
            Spacer()
            Text(text)
                .font(.system(size: density.font(11)))
                .foregroundStyle(palette.secondaryText)
                .padding(.vertical, 16)
            Spacer()
        }
        .background(palette.emptyCellFill)
        .clipShape(RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous))
    }

    // MARK: - Left Column Row: Explore (Per Origin)

    private func exploreCell(
        item: ExploreItem,
        originCode: String,
        multiOrigin: Bool,
        showSparkline: Bool
    ) -> some View {
        let rowKey = "exp:\(originCode):\(item.id)"
        let hovered = hoveredRowId == rowKey
        let isSameCity = (item.to == originCode)

        let offer = item.originOffers?.first(where: { $0.origin == originCode })
        let fallbackMatch = (offer == nil && (item.bestOrigin == nil || item.bestOrigin == originCode))

        let status = offer?.status ?? (fallbackMatch ? item.status : nil)
        let price: Double? = isSameCity ? nil : (offer != nil ? offer?.price : (fallbackMatch ? item.price : nil))
        let depDate = offer?.departDate ?? (fallbackMatch ? item.departDate : nil)
        let retDate = offer?.returnDate ?? (fallbackMatch ? item.returnDate : nil)
        let isRT = (item.tripType ?? "roundtrip") == "roundtrip" && !(retDate ?? "").isEmpty
        let isStale = isSameCity ? false : (offer?.isStale ?? (fallbackMatch ? item.isStale : false))
        let lastValidAt = offer?.lastValidAt ?? (fallbackMatch ? item.lastValidAt : nil)
        let below = isSameCity ? false : (offer?.belowThreshold ?? (fallbackMatch ? item.belowThreshold : false))
        let is30dLow = isSameCity ? false : (offer?.is30dLow ?? (fallbackMatch ? item.is30dLow : false))
        let isGoodPrice: Bool = isSameCity ? false : (offer?.isGoodPrice ?? (fallbackMatch ? item.isGoodPrice : nil) ?? (below || is30dLow))
        let cycleAvg = isSameCity ? nil : (offer?.cycleAvg ?? (fallbackMatch ? item.cycleAvg : nil))
        let cycleMin = isSameCity ? nil : (offer?.cycleMin ?? (fallbackMatch ? item.cycleMin : nil))
        let cycleMax = isSameCity ? nil : (offer?.cycleMax ?? (fallbackMatch ? item.cycleMax : nil))
        let cycleDiffPct = isSameCity ? nil : (offer?.cycleDiffPct ?? (fallbackMatch ? item.cycleDiffPct : nil))
        let cycleSource = isSameCity ? nil : (offer?.cycleSource ?? (fallbackMatch ? item.cycleSource : nil))
        let dataSource = offer?.source ?? (fallbackMatch ? item.source : nil)
        let isOwPair = (dataSource == "ctrip_fuzzy_ow_pair")
        let hasCycleRef = (cycleSource != nil && cycleSource != "insufficient")
        let providerQuotes = offer?.providerQuotes ?? (fallbackMatch ? item.providerQuotes : nil)
        let delta = isSameCity ? nil : (offer?.delta ?? (fallbackMatch ? item.delta : nil))
        let sparkline = isSameCity ? [] : (offer?.sparkline ?? (fallbackMatch ? item.sparkline : []))
        let jumpUrl = offer?.jumpUrl ?? (fallbackMatch ? item.jumpUrl : nil)

        let validPrices = (item.originOffers ?? []).filter { !$0.isStale && $0.price != nil }
        let isCheapestOrigin = multiOrigin && validPrices.count > 1 && !isStale && price != nil && item.bestOrigin == originCode

        return Button {
            bridge.openBookingURL(jumpUrl)
        } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 4) {
                        Text(item.toName)
                            .font(.system(size: density.font(13), weight: .semibold))
                            .lineLimit(1)
                        Text(item.to)
                            .font(.system(size: density.font(9), weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.secondaryText)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 0.5)
                            .background(palette.codeBadgeFill)
                            .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        if isOwPair && !isSameCity && price != nil {
                            Text("拼价")
                                .font(.system(size: density.font(8.5), weight: .semibold))
                                .foregroundStyle(palette.bargainAmber)
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(palette.bargainAmber.opacity(0.14))
                                .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        }
                        if isCheapestOrigin {
                            Text("最省")
                                .font(.system(size: density.font(8.5), weight: .bold))
                                .foregroundStyle(palette.goodPrice)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(palette.cheapestBadgeBg)
                                .clipShape(Capsule())
                        }
                    }

                    if isSameCity {
                        Text("当前出发城市")
                            .font(.system(size: density.font(10)))
                            .foregroundStyle(palette.secondaryText)
                    } else if price == nil {
                        Text(bridge.isRefreshing ? "查询中..." : (status == "unavailable" ? "暂无日历价" : "待刷新"))
                            .font(.system(size: density.font(10)))
                            .foregroundStyle(palette.secondaryText)
                    } else {
                        Text(Formatters.dateRange(depDate, retDate, includeDays: isRT))
                            .font(.system(size: density.font(10), weight: .medium))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 2)

                if showSparkline && sparkline.count >= 2 {
                    SparklineView(
                        values: sparkline,
                        isGood: isGoodPrice,
                        goodColor: palette.goodPrice,
                        highColor: palette.highPrice,
                        flatColor: palette.sparklineFlat
                    )
                    .frame(width: 28, height: 15)
                }

                VStack(alignment: .trailing, spacing: 1.5) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        if isRT && price != nil {
                            Text(isOwPair ? "拼往返" : "往返")
                                .font(.system(size: density.font(8.5)))
                                .foregroundStyle(palette.secondaryText)
                        }
                        Text(Formatters.price(price))
                            .font(.system(size: density.font(14.5), weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(priceColor(
                                price: price,
                                isGoodPrice: isGoodPrice,
                                stale: isStale,
                                referenceOnly: isOwPair && !hasCycleRef && !below
                            ))
                    }

                    badgeLine(
                        below: below,
                        low30d: is30dLow,
                        isGoodPrice: isGoodPrice,
                        cycleAvg: cycleAvg,
                        cycleDiffPct: cycleDiffPct,
                        stale: isStale,
                        lastValidAt: lastValidAt,
                        delta: delta,
                        threshold: item.threshold,
                        price: price,
                        dataSource: dataSource,
                        cycleSource: cycleSource
                    )
                }
            }
            .padding(.horizontal, density.cellPaddingH)
            .padding(.vertical, density.cellPaddingV)
            .background(hovered ? palette.cellHoverFill : palette.cellFill)
            .clipShape(RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous)
                    .strokeBorder(
                        palette.cellStroke(
                            below: below,
                            isGoodPrice: isGoodPrice,
                            hasPrice: price != nil,
                            stale: isStale,
                            hovered: hovered
                        ),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .help(cycleTooltip(
            price: price,
            isGoodPrice: isGoodPrice,
            cycleAvg: cycleAvg,
            cycleMin: cycleMin,
            cycleMax: cycleMax,
            cycleDiffPct: cycleDiffPct,
            cycleSource: cycleSource,
            dataSource: dataSource,
            providerQuotes: providerQuotes,
            stale: isStale
        ))
        .onHover { isIn in hoveredRowId = isIn ? rowKey : nil }
    }

    // MARK: - Middle Column Row: Fixed Date (Per Origin)

    private func fixedCell(
        item: FixedItem,
        originCode: String,
        multiOrigin: Bool,
        showSparkline: Bool
    ) -> some View {
        let rowKey = "fix:\(originCode):\(item.id)"
        let hovered = hoveredRowId == rowKey
        let isSameCity = (item.to == originCode)
        let isExpired = (item.status == "expired")

        let offer = item.originOffers?.first(where: { $0.origin == originCode })
        let fallbackMatch = (offer == nil && (item.bestOrigin == nil || item.bestOrigin == originCode))

        let status = offer?.status ?? (fallbackMatch ? item.status : nil)
        let price: Double? = (isSameCity || isExpired)
            ? nil
            : (offer != nil ? offer?.price : (fallbackMatch ? (item.focusPrice ?? item.price) : nil))
        let retDate = offer?.returnDate ?? item.returnDate
        let isRT = !(retDate ?? "").isEmpty
        let isStale = (isSameCity || isExpired) ? false : (offer?.isStale ?? (fallbackMatch ? item.isStale : false))
        let lastValidAt = offer?.lastValidAt ?? (fallbackMatch ? item.lastValidAt : nil)
        let below = (isSameCity || isExpired) ? false : (offer?.belowThreshold ?? (fallbackMatch ? item.belowThreshold : false))
        let is30dLow = (isSameCity || isExpired) ? false : (offer?.is30dLow ?? (fallbackMatch ? item.is30dLow : false))
        let isGoodPrice: Bool = (isSameCity || isExpired) ? false : (offer?.isGoodPrice ?? (fallbackMatch ? item.isGoodPrice : nil) ?? (below || is30dLow))
        let cycleAvg = (isSameCity || isExpired) ? nil : (offer?.cycleAvg ?? (fallbackMatch ? item.cycleAvg : nil))
        let cycleMin = (isSameCity || isExpired) ? nil : (offer?.cycleMin ?? (fallbackMatch ? item.cycleMin : nil))
        let cycleMax = (isSameCity || isExpired) ? nil : (offer?.cycleMax ?? (fallbackMatch ? item.cycleMax : nil))
        let cycleDiffPct = (isSameCity || isExpired) ? nil : (offer?.cycleDiffPct ?? (fallbackMatch ? item.cycleDiffPct : nil))
        let cycleSource = (isSameCity || isExpired) ? nil : (offer?.cycleSource ?? (fallbackMatch ? item.cycleSource : nil))
        let dataSource = offer?.source ?? (fallbackMatch ? item.source : nil)
        let isOwPair = (dataSource == "ctrip_fuzzy_ow_pair")
        let hasCycleRef = (cycleSource != nil && cycleSource != "insufficient")
        let providerQuotes = offer?.providerQuotes ?? (fallbackMatch ? item.providerQuotes : nil)
        let delta = (isSameCity || isExpired) ? nil : (offer?.delta ?? (fallbackMatch ? item.delta : nil))
        let sparkline = (isSameCity || isExpired) ? [] : (offer?.sparkline ?? (fallbackMatch ? item.sparkline : []))
        let jumpUrl = offer?.jumpUrl ?? (fallbackMatch ? item.jumpUrl : nil)

        let isDirect = offer?.isDirect ?? (fallbackMatch ? item.isDirect : nil)
        let directMin = offer?.directMin ?? (fallbackMatch ? item.directMin : nil)
        let airline = offer?.airline ?? (fallbackMatch ? item.airline : nil)
        let flightNo = offer?.flightNo ?? (fallbackMatch ? item.flightNo : nil)
        let departTime = offer?.departTime ?? (fallbackMatch ? item.departTime : nil)
        let durationMin = offer?.durationMin ?? (fallbackMatch ? item.durationMin : nil)

        let validPrices = (item.originOffers ?? []).filter { !$0.isStale && $0.price != nil }
        let isCheapestOrigin = multiOrigin && validPrices.count > 1 && !isStale && price != nil && item.bestOrigin == originCode

        return Button {
            bridge.openBookingURL(jumpUrl)
        } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 4) {
                        Text(item.toName)
                            .font(.system(size: density.font(13), weight: .semibold))
                            .lineLimit(1)
                        Text(Formatters.dateRange(item.date, retDate, includeDays: false))
                            .font(.system(size: density.font(10), weight: .medium))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                        if let isDirect, !isSameCity, !isExpired, price != nil {
                            Text(isDirect ? "直飞" : "中转")
                                .font(.system(size: density.font(8.5), weight: .semibold))
                                .foregroundStyle(isDirect ? palette.accentCyan : palette.secondaryText)
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(isDirect ? palette.accentCyan.opacity(0.14) : palette.neutralTagFill)
                                .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        } else if isOwPair && !isSameCity && !isExpired && price != nil {
                            Text("拼价")
                                .font(.system(size: density.font(8.5), weight: .semibold))
                                .foregroundStyle(palette.bargainAmber)
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(palette.bargainAmber.opacity(0.14))
                                .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        }
                        if isCheapestOrigin {
                            Text("最省")
                                .font(.system(size: density.font(8.5), weight: .bold))
                                .foregroundStyle(palette.goodPrice)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(palette.cheapestBadgeBg)
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 3) {
                        if isExpired {
                            Text("日期已过期")
                                .font(.system(size: density.font(10)))
                                .foregroundStyle(palette.pinOrange)
                        } else if isSameCity {
                            Text("当前出发城市")
                                .font(.system(size: density.font(10)))
                                .foregroundStyle(palette.secondaryText)
                        } else if price == nil {
                            Text(bridge.isRefreshing ? "查询中..." : (status == "unavailable" ? "暂无实时价" : "待刷新"))
                                .font(.system(size: density.font(10)))
                                .foregroundStyle(palette.secondaryText)
                        } else {
                            let flightDesc = [airline ?? "", flightNo ?? "", departTime ?? ""]
                                .filter { !$0.isEmpty }
                                .joined(separator: " ")
                            Text(flightDesc.isEmpty ? (isOwPair ? "单程拼价参考" : (isRT ? "往返参考最低" : "单程参考最低")) : flightDesc)
                                .font(.system(size: density.font(9.5)))
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(1)

                            if let dur = Formatters.duration(durationMin) {
                                Text(dur)
                                    .font(.system(size: density.font(9), weight: .medium))
                                    .foregroundStyle((durationMin ?? 0) >= 600 ? palette.pinOrange : palette.tertiaryText)
                                    .lineLimit(1)
                            }
                            if isDirect == false, let dMin = directMin {
                                Text("直¥\(Int(dMin.rounded()))")
                                    .font(.system(size: density.font(9), weight: .medium))
                                    .foregroundStyle(palette.accentCyan)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                Spacer(minLength: 2)

                if showSparkline && sparkline.count >= 2 {
                    SparklineView(
                        values: sparkline,
                        isGood: isGoodPrice,
                        goodColor: palette.goodPrice,
                        highColor: palette.highPrice,
                        flatColor: palette.sparklineFlat
                    )
                    .frame(width: 26, height: 15)
                }

                VStack(alignment: .trailing, spacing: 1.5) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        if isRT && price != nil {
                            Text(isOwPair ? "拼往返" : "往返")
                                .font(.system(size: density.font(8.5)))
                                .foregroundStyle(palette.secondaryText)
                        }
                        Text(Formatters.price(price))
                            .font(.system(size: density.font(14.5), weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(priceColor(
                                price: price,
                                isGoodPrice: isGoodPrice,
                                stale: isStale,
                                referenceOnly: isOwPair && !hasCycleRef && !below
                            ))
                    }

                    badgeLine(
                        below: below,
                        low30d: is30dLow,
                        isGoodPrice: isGoodPrice,
                        cycleAvg: cycleAvg,
                        cycleDiffPct: cycleDiffPct,
                        stale: isStale,
                        lastValidAt: lastValidAt,
                        delta: delta,
                        threshold: item.threshold,
                        price: price,
                        dataSource: dataSource,
                        cycleSource: cycleSource
                    )
                }
            }
            .padding(.horizontal, density.cellPaddingH)
            .padding(.vertical, density.cellPaddingV)
            .background(hovered ? palette.cellHoverFill : palette.cellFill)
            .clipShape(RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous)
                    .strokeBorder(
                        palette.cellStroke(
                            below: below,
                            isGoodPrice: isGoodPrice,
                            hasPrice: price != nil,
                            stale: isStale,
                            hovered: hovered
                        ),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .help(cycleTooltip(
            price: price,
            isGoodPrice: isGoodPrice,
            cycleAvg: cycleAvg,
            cycleMin: cycleMin,
            cycleMax: cycleMax,
            cycleDiffPct: cycleDiffPct,
            cycleSource: cycleSource,
            dataSource: dataSource,
            providerQuotes: providerQuotes,
            stale: isStale
        ))
        .onHover { isIn in hoveredRowId = isIn ? rowKey : nil }
    }

    // MARK: - Column 3: Same-Date Bargains (Parallel 3rd Column)

    private var shouldShowBargainsSection: Bool {
        let enabled = bridge.config?.effectiveBargains.enabled
            ?? bridge.snapshot?.bargains?.effectiveEnabled
            ?? true
        let hasFixedRoutes = !(bridge.config?.fixed.routes.isEmpty ?? true)
            || !(bridge.snapshot?.fixed.items.isEmpty ?? true)
        return enabled && hasFixedRoutes
    }

    private func bargainsColumn(originCode: String) -> some View {
        let deals = bridge.snapshot?.bargains?.byOrigin?[originCode] ?? []
        let isScanning = bridge.refreshingSection == "bargains"
            || bridge.refreshingSection == "fixed"
            || bridge.refreshingSection == "all"

        return VStack(spacing: density.rowSpacing) {
            if deals.isEmpty {
                emptyCell(text: isScanning ? "正在扫描同期羊毛..." : "暂无同期羊毛推荐")
            } else {
                ForEach(deals) { deal in
                    bargainCell(deal: deal)
                }
            }
        }
    }

    private func bargainCell(deal: BargainItem) -> some View {
        let rowKey = "barg:\(deal.id)"
        let hovered = hoveredRowId == rowKey

        return HStack(spacing: 4) {
            Button {
                bridge.openBookingURL(deal.jumpUrl)
            } label: {
                HStack(spacing: 5) {
                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 4) {
                            Text(deal.toName)
                                .font(.system(size: density.font(13), weight: .semibold))
                                .lineLimit(1)
                            Text(Formatters.dateRange(deal.departDate, deal.returnDate, includeDays: false))
                                .font(.system(size: density.font(10), weight: .medium))
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(1)
                            if let isDirect = deal.isDirect {
                                Text(isDirect ? "直飞" : "中转")
                                    .font(.system(size: density.font(8), weight: .semibold))
                                    .foregroundStyle(isDirect ? palette.accentCyan : palette.secondaryText)
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 0.5)
                                    .background(isDirect ? palette.accentCyan.opacity(0.14) : palette.neutralTagFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                            }
                        }

                        HStack(spacing: 4) {
                            bargainBadgePill(kind: deal.bargainKind, tag: deal.bargainTag)
                            Text(bargainMetaText(deal))
                                .font(.system(size: density.font(9.5)))
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 2)

                    VStack(alignment: .trailing, spacing: 1.5) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            if deal.isRoundTrip {
                                Text("往返")
                                    .font(.system(size: density.font(8.5)))
                                    .foregroundStyle(palette.secondaryText)
                            }
                            Text(Formatters.price(deal.price))
                                .font(.system(size: density.font(14.5), weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(bargainPriceColor(deal))
                        }

                        bargainDiffLine(deal)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                bridge.promoteBargainToFixed(deal)
            } label: {
                Image(systemName: hovered ? "plus.circle.fill" : "plus.circle")
                    .font(.system(size: density.font(12), weight: .medium))
                    .foregroundStyle(hovered ? palette.accentCyan : palette.tertiaryText)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("一键加入「固定日期」正式追踪：\(deal.toName) (\(Formatters.dateRange(deal.departDate, deal.returnDate, includeDays: false)))")
        }
        .padding(.leading, density.cellPaddingH)
        .padding(.trailing, max(4, density.cellPaddingH - 3))
        .padding(.vertical, density.cellPaddingV)
        .background(palette.bargainRowFill(kind: deal.bargainKind, hovered: hovered))
        .clipShape(RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corners.cellRadius, style: .continuous)
                .strokeBorder(
                    palette.bargainRowBorder(kind: deal.bargainKind, hovered: hovered),
                    lineWidth: 0.75
                )
        )
        .help(bargainTooltip(deal))
        .onHover { isIn in hoveredRowId = isIn ? rowKey : nil }
    }

    private func bargainBadgePill(kind: String, tag: String) -> some View {
        let fg: Color
        let bg: Color
        let label: String
        switch kind {
        case "both":
            fg = palette.bargainAmber
            bg = palette.bargainAmber.opacity(palette.isDark ? 0.20 : 0.14)
            label = "🔥\(tag)"
        case "drop":
            fg = palette.goodPrice
            bg = palette.goodPrice.opacity(palette.isDark ? 0.18 : 0.13)
            label = "📉\(tag)"
        case "cheap":
            fg = palette.accentCyan
            bg = palette.accentCyan.opacity(palette.isDark ? 0.16 : 0.13)
            label = "💰\(tag)"
        default:
            fg = palette.secondaryText
            bg = palette.neutralTagFill
            label = tag
        }

        return Text(label)
            .font(.system(size: density.font(8.5), weight: .bold))
            .foregroundStyle(fg)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(bg)
            .clipShape(Capsule())
    }

    private func bargainMetaText(_ deal: BargainItem) -> String {
        var parts: [String] = []
        if let country = deal.country, !country.isEmpty {
            parts.append(country)
        }
        if deal.verified == true, let dur = Formatters.duration(deal.durationMin) {
            parts.append(dur)
        } else if let avg = deal.cycleAvg {
            parts.append("均¥\(Int(avg.rounded()))")
        }
        return parts.isEmpty ? "同日期低价" : parts.joined(separator: " · ")
    }

    private func bargainPriceColor(_ deal: BargainItem) -> Color {
        switch deal.bargainKind {
        case "both": return palette.bargainAmber
        case "drop", "cheap": return palette.goodPrice
        default: return palette.primaryText
        }
    }

    @ViewBuilder
    private func bargainDiffLine(_ deal: BargainItem) -> some View {
        if let diff = deal.cycleDiffPct {
            let pctInt = Int(diff.rounded())
            if pctInt <= -1 {
                Text("省 \(abs(pctInt))%")
                    .font(.system(size: density.font(9), weight: .bold))
                    .foregroundStyle(palette.goodPrice)
            } else if pctInt <= 12 {
                Text(pctInt == 0 ? "持平均价" : "均+\(pctInt)%")
                    .font(.system(size: density.font(9), weight: .medium))
                    .foregroundStyle(palette.secondaryText)
            } else {
                Text("均+\(pctInt)%")
                    .font(.system(size: density.font(9), weight: .medium))
                    .foregroundStyle(palette.bargainAmber)
            }
        } else {
            let vLabel = (deal.source?.hasPrefix("google") == true) ? "Google已核验" : "飞猪已核验"
            Text(deal.verified == true ? vLabel : "点击订票")
                .font(.system(size: density.font(9)))
                .foregroundStyle(palette.tertiaryText)
        }
    }

    private func bargainTooltip(_ deal: BargainItem) -> String {
        var parts: [String] = []
        let dt = Formatters.dateRange(deal.departDate, deal.returnDate, includeDays: deal.isRoundTrip)
        let loc = [deal.toName, deal.to, deal.country ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        parts.append("同期羊毛：\(loc) · \(dt)")
        let reason: String
        switch deal.bargainKind {
        case "both": reason = "双料神价（同时满足白菜价上限 + 相对 180 天周期暴跌）"
        case "drop": reason = "周期暴跌捡漏（相对 180 天均价大幅打折）"
        case "cheap": reason = "绝对白菜价（低于设定预算上限）"
        default: reason = "该固定日期下全网低价备选"
        }
        parts.append("命中口径：\(reason)")
        if let avg = deal.cycleAvg {
            var ref = "180天均价 ¥\(Int(avg.rounded()))"
            if let diff = deal.cycleDiffPct {
                let sign = diff > 0 ? "+" : ""
                ref += "（当前 \(sign)\(String(format: "%.1f", diff))%）"
            }
            parts.append(ref)
        }
        if let km = deal.distanceKm, km > 0 {
            parts.append("航距约 \(Int(km.rounded()))km")
        }
        if deal.verified == true {
            let fl = [deal.airline ?? "", deal.flightNo ?? "", Formatters.duration(deal.durationMin) ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !fl.isEmpty {
                let vTag = (deal.source?.hasPrefix("google") == true) ? "Google核验" : "飞猪核验"
                parts.append("\(vTag)：\(fl)")
            }
        }
        parts.append("数据源：\(sourceLabel(deal.source)) · 点击直达订票，点右侧 + 可加入固定追踪")
        return parts.joined(separator: " ｜ ")
    }

    // MARK: - Helpers

    private func priceColor(price: Double?, isGoodPrice: Bool, stale: Bool, referenceOnly: Bool = false) -> Color {
        if price == nil || stale { return palette.secondaryText }
        if referenceOnly { return palette.primaryText }
        return isGoodPrice ? palette.goodPrice : palette.highPrice
    }

    private func sourceLabel(_ source: String?) -> String {
        switch source ?? "" {
        case "flyai_rt", "flyai": return "飞猪实时航班"
        case "flyai_bargain_rt", "flyai_bargain": return "飞猪核验羊毛"
        case "flyai_range_rt", "flyai_range": return "飞猪区间搜索"
        case "google_flights_rt", "google_flights": return "Google Flights"
        case "google_flights_explore_rt", "google_flights_explore": return "Google 探索低价"
        case "google_bargain_rt", "google_bargain": return "Google 核验羊毛"
        case "ctrip_fuzzy_rt", "ctrip_fuzzy": return "携程低价探索"
        case "ctrip_fuzzy_ow_pair": return "携程单程拼价"
        case "ctrip_bargain_rt", "ctrip_bargain": return "携程全网低价扫描"
        case "ctrip_fuzzy_rt_fallback", "ctrip_fuzzy_fallback": return "携程兜底报价"
        case "csair_min": return "南航官网最低价"
        default: return "实时抓取"
        }
    }

    private func cycleSourceLabel(_ source: String?) -> String {
        switch source ?? "" {
        case "history_90d": return "本机90天历史周期"
        case "cycle_180d": return "180天跨月季节周期"
        case "google_insights": return "Google 历史参考区间"
        case "history_recent": return "近期采集历史"
        case "cycle_180d_flat": return "180天平稳票价"
        default: return "历史数据积累中"
        }
    }

    private func cycleTooltip(
        price: Double?,
        isGoodPrice: Bool,
        cycleAvg: Double?,
        cycleMin: Double?,
        cycleMax: Double?,
        cycleDiffPct: Double?,
        cycleSource: String?,
        dataSource: String?,
        providerQuotes: [ProviderQuote]? = nil,
        stale: Bool
    ) -> String {
        guard price != nil else { return "后台低价日历暂无该航线数据，点击直接前往携程实时查价" }
        var parts: [String] = []
        let isOwPair = (dataSource == "ctrip_fuzzy_ow_pair")
        let hasCycleRef = (cycleSource != nil && cycleSource != "insufficient")
        if stale {
            parts.append("当前显示上次缓存旧价")
        } else if isOwPair && !hasCycleRef {
            parts.append("单程拼价参考（冷门航线无往返日历缓存，由去程+返程单程低价拼接估算）")
        } else {
            if isOwPair {
                parts.append("单程拼价参考（去程+返程单程低价拼接）")
            }
            let verdict = isGoodPrice ? "历史好价" : "非历史好价"
            if let diff = cycleDiffPct {
                let sign = diff > 0 ? "+" : ""
                parts.append("周期判定：\(verdict)（较均价 \(sign)\(String(format: "%.1f", diff))%）")
            } else {
                parts.append("周期判定：\(verdict)")
            }
        }
        if let quotes = providerQuotes, quotes.count >= 2 {
            let cmp = quotes.map { "\($0.label) \(Formatters.price($0.price))" }.joined(separator: " / ")
            parts.append("多源比价：\(cmp)")
        }
        if let avg = cycleAvg, hasCycleRef {
            var rangeText = "参考均价 ¥\(Int(avg.rounded()))"
            if let lo = cycleMin, let hi = cycleMax {
                rangeText += "（区间 ¥\(Int(lo.rounded()))~¥\(Int(hi.rounded()))）"
            }
            parts.append(rangeText)
        }
        parts.append("基准：\(cycleSourceLabel(cycleSource))")
        parts.append("数据源：\(sourceLabel(dataSource)) · 点击直达核价订票")
        return parts.joined(separator: " ｜ ")
    }

    @ViewBuilder
    private func badgeLine(
        below: Bool,
        low30d: Bool,
        isGoodPrice: Bool,
        cycleAvg: Double?,
        cycleDiffPct: Double?,
        stale: Bool,
        lastValidAt: String?,
        delta: Double?,
        threshold: Double?,
        price: Double?,
        dataSource: String? = nil,
        cycleSource: String? = nil
    ) -> some View {
        let isOwPair = (dataSource == "ctrip_fuzzy_ow_pair")
        let hasCycleRef = (cycleSource != nil && cycleSource != "insufficient")
        HStack(spacing: 3) {
            if price == nil {
                if stale {
                    Text("点击实时查")
                        .font(.system(size: density.font(9), weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                }
            } else if stale {
                let tm = Formatters.shortTime(lastValidAt)
                Text(tm.isEmpty ? "旧缓存" : "旧价 \(tm)")
                    .font(.system(size: density.font(9), weight: .medium))
                    .foregroundStyle(palette.pinOrange)
            } else if below {
                Text("💰破阈")
                    .font(.system(size: density.font(9), weight: .bold))
                    .foregroundStyle(palette.goodPrice)
            } else if low30d {
                Text("🔥30天新低")
                    .font(.system(size: density.font(9), weight: .bold))
                    .foregroundStyle(palette.goodPrice)
            } else if isOwPair && !hasCycleRef {
                Text("单程拼价参考")
                    .font(.system(size: density.font(9), weight: .medium))
                    .foregroundStyle(palette.bargainAmber)
            } else if let diffPct = cycleDiffPct, price != nil {
                let pctInt = Int(diffPct.rounded())
                if isGoodPrice {
                    Text(pctInt < 0 ? "好价 \(pctInt)%" : "周期好价")
                        .font(.system(size: density.font(9), weight: .semibold))
                        .foregroundStyle(palette.goodPrice)
                } else if pctInt > 0 {
                    Text("均价+\(pctInt)%")
                        .font(.system(size: density.font(9), weight: .semibold))
                        .foregroundStyle(palette.highPrice.opacity(0.92))
                } else if let avg = cycleAvg {
                    Text("均¥\(Int(avg.rounded()))")
                        .font(.system(size: density.font(9), weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                } else {
                    Text("非好价")
                        .font(.system(size: density.font(9), weight: .medium))
                        .foregroundStyle(palette.highPrice.opacity(0.88))
                }
            } else if let delta, abs(delta) >= 1 {
                Text(delta < 0 ? "↓¥\(Int(abs(delta).rounded()))" : "↑¥\(Int(delta.rounded()))")
                    .font(.system(size: density.font(9), weight: .semibold))
                    .foregroundStyle(delta < 0 ? palette.goodPrice : palette.highPrice.opacity(0.92))
            } else if let th = threshold, let p = price, p > th {
                Text("距阈¥\(Int((p - th).rounded()))")
                    .font(.system(size: density.font(9)))
                    .foregroundStyle(palette.secondaryText)
            } else if price != nil {
                Text("点击比价")
                    .font(.system(size: density.font(9)))
                    .foregroundStyle(palette.tertiaryText)
            }
        }
    }

    // MARK: - Footer

    private func footerBar(compact: Bool) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 6) {
                Circle()
                    .fill(bridge.isRefreshing ? palette.accentCyan : palette.locationGreen.opacity(0.85))
                    .frame(width: 6, height: 6)
                Text(
                    bridge.isRefreshing
                        ? "正在抓取各出发地最新往返票价..."
                        : (compact
                            ? "\(Formatters.relativeTime(bridge.snapshot?.updatedAt, now: context.date)) · 点击航线订票"
                            : "\(Formatters.relativeTime(bridge.snapshot?.updatedAt, now: context.date)) · 点击任意航线直达对应出发地往返订票页")
                )
                .font(.system(size: density.font(10)))
                .foregroundStyle(palette.secondaryText)
                .lineLimit(1)
                Spacer()
                Button {
                    onOpenSettings()
                } label: {
                    Text("+ 管理航线")
                        .font(.system(size: density.font(10.5), weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 1)
        }
    }
}

struct SparklineView: View {
    let values: [Double]
    let isGood: Bool
    var goodColor: Color = Color(red: 0.30, green: 0.90, blue: 0.56)
    var highColor: Color = Color(red: 1.00, green: 0.42, blue: 0.42)
    var flatColor: Color = Color.white.opacity(0.32)

    var body: some View {
        GeometryReader { geo in
            let minV = values.min() ?? 0
            let maxV = values.max() ?? 1
            let isFlat = (maxV - minV) < 0.5
            let span = max(maxV - minV, 1)

            Path { path in
                for (i, v) in values.enumerated() {
                    let x = values.count == 1 ? geo.size.width / 2 : geo.size.width * CGFloat(i) / CGFloat(values.count - 1)
                    let y: CGFloat
                    if isFlat {
                        y = geo.size.height / 2
                    } else {
                        let normY = CGFloat((v - minV) / span)
                        y = geo.size.height - (normY * (geo.size.height - 4) + 2)
                    }
                    if i == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(
                isFlat
                    ? flatColor
                    : (isGood ? goodColor : highColor.opacity(0.88)),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
        }
    }
}

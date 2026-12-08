import AppKit
import SwiftUI

enum SettingsTab: Hashable {
    case origin
    case explore
    case fixed
    case bargains
    case appearance
}

@MainActor
final class SettingsRouter: ObservableObject {
    @Published var selectedTab: SettingsTab = .origin
}

struct SettingsView: View {
    @ObservedObject var bridge: EngineBridge
    @ObservedObject var appearance: AppearanceSettings
    @ObservedObject var router: SettingsRouter
    let onResetSize: () -> Void
    let onResetPosition: () -> Void

    // Draft inputs for adding items only (config controls use direct Bindings -> zero onAppear misfires)
    @State private var newOriginQuery: String = ""
    @State private var selectedOriginCity: CityOption? = nil

    @State private var newExploreCity: String = ""
    @State private var selectedExploreCity: CityOption? = nil
    @State private var newExploreThreshold: String = ""
    @State private var exploreCityError: String? = nil
    @State private var isResolvingExplore: Bool = false
    @State private var editingExploreCode: String? = nil

    @State private var newFixedCity: String = ""
    @State private var selectedFixedCity: CityOption? = nil
    @State private var newFixedIsRoundTrip: Bool = true
    @State private var newFixedDate: Date = Calendar.current.date(byAdding: .day, value: 14, to: Date()) ?? Date()
    @State private var newFixedReturnDate: Date = Calendar.current.date(byAdding: .day, value: 18, to: Date()) ?? Date()
    @State private var newFixedThreshold: String = ""
    @State private var newFixedFlight: String = ""
    @State private var newFixedDirectOnly: Bool = false
    @State private var fixedCityError: String? = nil
    @State private var isResolvingFixed: Bool = false
    @State private var editingFixedRouteId: String? = nil

    private let popularOrigins: [(code: String, name: String)] = [
        ("SZX", "深圳"), ("HKG", "香港"), ("CAN", "广州"), ("MFM", "澳门"),
        ("SHA", "上海"), ("BJS", "北京"), ("HGH", "杭州"), ("CTU", "成都"),
        ("CKG", "重庆"), ("WUH", "武汉"), ("XMN", "厦门"), ("NKG", "南京")
    ]

    private let stayPresets: [(label: String, min: Int, max: Int)] = [
        ("2-4 天", 2, 4),
        ("3-5 天", 3, 5),
        ("3-7 天", 3, 7),
        ("5-10 天", 5, 10)
    ]

    var body: some View {
        TabView(selection: $router.selectedTab) {
            originTab
                .tabItem { Label("出发地与定位", systemImage: "location") }
                .tag(SettingsTab.origin)
            exploreTab
                .tabItem { Label("随时出发", systemImage: "sparkles") }
                .tag(SettingsTab.explore)
            fixedTab
                .tabItem { Label("固定日期", systemImage: "calendar") }
                .tag(SettingsTab.fixed)
            bargainsTab
                .tabItem { Label("同期羊毛", systemImage: "flame") }
                .tag(SettingsTab.bargains)
            appearanceTab
                .tabItem { Label("外观与个性", systemImage: "paintbrush") }
                .tag(SettingsTab.appearance)
        }
        .padding(16)
        .frame(width: 624, height: 590)
        .preferredColorScheme(appearance.themeMode.colorScheme)
        .onChange(of: router.selectedTab) { _, _ in
            editingExploreCode = nil
            editingFixedRouteId = nil
        }
    }

    // MARK: - Direct Config Bindings (never misfire on appear or external sync)

    private var autoLocationBinding: Binding<Bool> {
        Binding(
            get: { bridge.isAutoLocationEnabled },
            set: { newVal in
                guard newVal != bridge.isAutoLocationEnabled else { return }
                bridge.setAutoIncludeLocation(newVal)
            }
        )
    }

    private var notifyEnabledBinding: Binding<Bool> {
        Binding(
            get: { bridge.config?.notifications.enabled ?? true },
            set: { val in
                guard var cfg = bridge.config, cfg.notifications.enabled != val else { return }
                cfg.notifications.enabled = val
                bridge.saveConfigAndRefresh(cfg, refreshMode: nil)
            }
        )
    }

    private var exploreWindowBinding: Binding<Int> {
        Binding(
            get: { bridge.config?.explore.windowDays ?? 30 },
            set: { days in
                guard var cfg = bridge.config, cfg.explore.windowDays != days else { return }
                cfg.explore.windowDays = days
                bridge.saveConfigAndRefresh(cfg, refreshMode: "explore")
            }
        )
    }

    private var exploreTripTypeBinding: Binding<String> {
        Binding(
            get: { bridge.config?.explore.effectiveTripType ?? "roundtrip" },
            set: { t in
                guard var cfg = bridge.config, cfg.explore.effectiveTripType != t else { return }
                cfg.explore.tripType = t
                bridge.saveConfigAndRefresh(cfg, refreshMode: "explore")
            }
        )
    }

    private var exploreStayPresetBinding: Binding<String> {
        Binding(
            get: {
                let sMin = bridge.config?.explore.effectiveStayMin ?? 3
                let sMax = bridge.config?.explore.effectiveStayMax ?? 7
                return "\(sMin)-\(sMax)"
            },
            set: { raw in
                guard var cfg = bridge.config else { return }
                let parts = raw.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 2 else { return }
                if cfg.explore.effectiveStayMin == parts[0] && cfg.explore.effectiveStayMax == parts[1] { return }
                cfg.explore.stayMinDays = parts[0]
                cfg.explore.stayMaxDays = parts[1]
                bridge.saveConfigAndRefresh(cfg, refreshMode: "explore")
            }
        )
    }

    private var exploreIntervalBinding: Binding<Double> {
        Binding(
            get: { bridge.config?.explore.intervalHours ?? 4.0 },
            set: { hrs in
                guard var cfg = bridge.config, cfg.explore.intervalHours != hrs else { return }
                cfg.explore.intervalHours = hrs
                bridge.saveConfigAndRefresh(cfg, refreshMode: nil)
            }
        )
    }

    private var fixedIntervalBinding: Binding<Double> {
        Binding(
            get: { bridge.config?.fixed.intervalHours ?? 1.5 },
            set: { hrs in
                guard var cfg = bridge.config, cfg.fixed.intervalHours != hrs else { return }
                cfg.fixed.intervalHours = hrs
                bridge.saveConfigAndRefresh(cfg, refreshMode: nil)
            }
        )
    }

    private var fixedMaxDurationBinding: Binding<Int> {
        Binding(
            get: { bridge.config?.fixed.effectiveMaxDurationMin ?? 0 },
            set: { mins in
                guard var cfg = bridge.config, cfg.fixed.effectiveMaxDurationMin != mins else { return }
                cfg.fixed.maxDurationMin = mins
                bridge.saveConfigAndRefresh(cfg, refreshMode: "fixed")
            }
        )
    }

    private var bargainEnabledBinding: Binding<Bool> {
        Binding(
            get: { bridge.config?.effectiveBargains.enabled ?? true },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.enabled != val else { return }
                barg.enabled = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: val ? "bargains" : nil)
            }
        )
    }

    private var bargainScopeBinding: Binding<String> {
        Binding(
            get: { bridge.config?.effectiveBargains.scope ?? "intl" },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.scope != val else { return }
                barg.scope = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: "bargains")
            }
        )
    }

    private var bargainMaxItemsBinding: Binding<Int> {
        Binding(
            get: { bridge.config?.effectiveBargains.maxItems ?? 3 },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.maxItems != val else { return }
                barg.maxItems = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: "bargains")
            }
        )
    }

    private var bargainMaxPriceIntlBinding: Binding<Double> {
        Binding(
            get: { bridge.config?.effectiveBargains.maxPriceIntl ?? 1600 },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.maxPriceIntl != val else { return }
                barg.maxPriceIntl = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: "bargains")
            }
        )
    }

    private var bargainMaxPriceDomesticBinding: Binding<Double> {
        Binding(
            get: { bridge.config?.effectiveBargains.maxPriceDomestic ?? 650 },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.maxPriceDomestic != val else { return }
                barg.maxPriceDomestic = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: "bargains")
            }
        )
    }

    private var bargainMinDiscountBinding: Binding<Double> {
        Binding(
            get: { bridge.config?.effectiveBargains.minDiscountPct ?? 20.0 },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.minDiscountPct != val else { return }
                barg.minDiscountPct = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: "bargains")
            }
        )
    }

    private var bargainVerifyFlyaiBinding: Binding<Bool> {
        Binding(
            get: { bridge.config?.effectiveBargains.verifyFlyai ?? false },
            set: { val in
                guard var cfg = bridge.config else { return }
                var barg = cfg.effectiveBargains
                guard barg.verifyFlyai != val else { return }
                barg.verifyFlyai = val
                cfg.bargains = barg
                bridge.saveConfigAndRefresh(cfg, refreshMode: "bargains")
            }
        )
    }

    // MARK: - Tab 1: Multi-Origin & Location

    private var originTab: some View {
        let activeCodes = bridge.activeOriginCodes
        let activeSet = Set(activeCodes)

        return Form {
            Section("多出发地选择（自动比价，取各出发地最低价）") {
                Toggle("自动包含当前定位城市（CoreLocation 优先，免疫 VPN）", isOn: autoLocationBinding)

                HStack(spacing: 6) {
                    Text("已生效：")
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(activeCodes, id: \.self) { code in
                                let name = AirportCatalog.shared.displayName(for: code)
                                HStack(spacing: 4) {
                                    Text("\(name) (\(code))")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .fixedSize()
                                    if activeCodes.count > 1 {
                                        Button {
                                            bridge.toggleOriginCity(code)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.18))
                                .clipShape(Capsule())
                            }
                        }
                    }
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 6) {
                    ForEach(popularOrigins, id: \.code) { city in
                        let selected = activeSet.contains(city.code)
                        Button {
                            bridge.toggleOriginCity(city.code)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                Text(city.name)
                                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("搜索全球出发城市（支持中文 / 英文 / 拼音 / 国家名 / 三字码，离线 + 联网补全）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    CitySearchField(
                        placeholder: "搜索城市或机场，如 内罗毕 / Nairobi / nlb / 肯尼亚 / NBO",
                        query: $newOriginQuery,
                        selectedCity: $selectedOriginCity,
                        existingCodes: activeSet,
                        actionButtonTitle: "添加",
                        maxDropdownHeight: 190
                    ) { chosen in
                        bridge.addOriginCity(chosen)
                    }
                }
            }

            Section("定位工具") {
                LabeledContent("主定位来源") {
                    Text(bridge.originHeaderBadge)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button("用 CoreLocation 重新定位") {
                        bridge.resolveLocationWithCoreLocation(triggerFetchIfChanged: true)
                    }
                    Button("用 IP 估算定位") {
                        bridge.resolveLocationWithIPFallback()
                    }
                    Spacer()
                    Button("系统定位权限") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }

            Section("系统降价通知") {
                Toggle("跌破心理价位或创 30 天新低时发送 macOS 通知", isOn: notifyEnabledBinding)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Explore (Flexible N Days Round-Trip / One-Way)

    private var exploreTab: some View {
        let isRT = (bridge.config?.explore.effectiveTripType ?? "roundtrip") == "roundtrip"
        let existingExploreCodes = Set((bridge.config?.explore.destinations ?? []).map {
            AirportCatalog.shared.normalize($0.code).code
        })

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Picker("行程", selection: exploreTripTypeBinding) {
                    Text("往返").tag("roundtrip")
                    Text("单程").tag("oneway")
                }
                .pickerStyle(.segmented)
                .frame(width: 118)

                Picker("窗口", selection: exploreWindowBinding) {
                    Text("未来 7 天").tag(7)
                    Text("未来 14 天").tag(14)
                    Text("未来 30 天").tag(30)
                    Text("未来 60 天").tag(60)
                }
                .frame(width: 150)

                if isRT {
                    Picker("停留", selection: exploreStayPresetBinding) {
                        ForEach(stayPresets, id: \.label) { p in
                            Text(p.label).tag("\(p.min)-\(p.max)")
                        }
                    }
                    .frame(width: 130)
                }

                Picker("频率", selection: exploreIntervalBinding) {
                    Text("每 3h").tag(3.0)
                    Text("每 4h").tag(4.0)
                    Text("每 6h").tag(6.0)
                }
                .frame(width: 110)
            }

            List {
                ForEach(bridge.config?.explore.destinations ?? []) { dest in
                    let normCode = AirportCatalog.shared.normalize(dest.code).code
                    let displayName = AirportCatalog.shared.displayName(for: dest.code, fallbackName: dest.name)
                    HStack(spacing: 8) {
                        Text(displayName)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Text(normCode)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        InlineThresholdEditor(
                            threshold: dest.threshold,
                            isEditing: Binding(
                                get: { editingExploreCode == dest.code },
                                set: { active in
                                    if active {
                                        editingExploreCode = dest.code
                                    } else if editingExploreCode == dest.code {
                                        editingExploreCode = nil
                                    }
                                }
                            )
                        ) { newValue in
                            bridge.updateExploreThreshold(code: dest.code, threshold: newValue)
                        }
                        Button(role: .destructive) {
                            removeExplore(code: dest.code)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("删除目的地")
                    }
                }
            }
            .frame(minHeight: 120)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 8) {
                CitySearchField(
                    placeholder: "搜索全球目的地（如 大阪 / 内罗毕 / nlb / 肯尼亚 / KIX）",
                    query: $newExploreCity,
                    selectedCity: $selectedExploreCity,
                    existingCodes: existingExploreCodes,
                    actionButtonTitle: nil,
                    maxDropdownHeight: 168
                ) { _ in
                    exploreCityError = nil
                }

                HStack(spacing: 8) {
                    TextField(isRT ? "往返心理价位 ¥ (可选)" : "单程心理价位 ¥ (可选)", text: $newExploreThreshold)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 168)

                    if let err = exploreCityError {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    if isResolvingExplore {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("添加目的地") {
                        addExplore()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newExploreCity.trimmingCharacters(in: .whitespaces).isEmpty || isResolvingExplore)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onChange(of: newExploreCity) { _, _ in
                exploreCityError = nil
            }
        }
    }

    // MARK: - Tab 3: Fixed-Date Routes (Round-Trip Native)

    private var fixedTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("更新频率", selection: fixedIntervalBinding) {
                    Text("每 1h").tag(1.0)
                    Text("每 1.5h").tag(1.5)
                    Text("每 2h").tag(2.0)
                }
                .frame(width: 145)

                Picker("最长飞行", selection: fixedMaxDurationBinding) {
                    Text("智能防绕路").tag(0)
                    Text("≤ 8 小时").tag(480)
                    Text("≤ 12 小时").tag(720)
                    Text("≤ 16 小时").tag(960)
                    Text("≤ 24 小时").tag(1440)
                    Text("不限时长").tag(-1)
                }
                .frame(width: 175)
                .help("自动过滤超长绕路中转的伪低价；「智能防绕路」会按航线最短耗时自适应放宽跨洲航班")

                Spacer()
                Button("清理过期") {
                    pruneExpiredFixed()
                }
                Button("立即刷新") {
                    bridge.manualRefresh(mode: "fixed", bypassCooldown: true)
                }
            }

            List {
                ForEach(bridge.config?.fixed.routes ?? []) { route in
                    let normCode = AirportCatalog.shared.normalize(route.to).code
                    let displayName = AirportCatalog.shared.displayName(for: route.to, fallbackName: route.toName)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("\(displayName) (\(normCode))")
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                if !route.returnDate.isEmpty {
                                    Text("\(route.date) ~ \(route.returnDate)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("\(route.date) · 单程")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                if route.directOnly {
                                    Text("仅直飞")
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.blue.opacity(0.15))
                                        .clipShape(Capsule())
                                }
                                if !route.focusFlight.isEmpty {
                                    Text("🎯 \(route.focusFlight)")
                                        .font(.caption2)
                                        .foregroundStyle(.cyan)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 4)
                        InlineThresholdEditor(
                            threshold: route.threshold,
                            isEditing: Binding(
                                get: { editingFixedRouteId == route.id },
                                set: { active in
                                    if active {
                                        editingFixedRouteId = route.id
                                    } else if editingFixedRouteId == route.id {
                                        editingFixedRouteId = nil
                                    }
                                }
                            )
                        ) { newValue in
                            bridge.updateFixedThreshold(routeId: route.id, threshold: newValue)
                        }
                        Button(role: .destructive) {
                            removeFixed(route: route)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("删除航线")
                    }
                }
            }
            .frame(minHeight: 110)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 8) {
                CitySearchField(
                    placeholder: "搜索全球目的地（如 东京 / 内罗毕 / 肯尼亚 / TYO / NBO）",
                    query: $newFixedCity,
                    selectedCity: $selectedFixedCity,
                    actionButtonTitle: nil,
                    maxDropdownHeight: 152
                ) { _ in
                    fixedCityError = nil
                }

                HStack(spacing: 8) {
                    Picker("", selection: $newFixedIsRoundTrip) {
                        Text("往返").tag(true)
                        Text("单程").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 96)

                    HStack(spacing: 4) {
                        Text("去程")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        DatePicker("", selection: $newFixedDate, in: Date()..., displayedComponents: .date)
                            .labelsHidden()
                            .frame(width: 112)
                            .onChange(of: newFixedDate) { _, newDep in
                                if newFixedReturnDate <= newDep {
                                    newFixedReturnDate = Calendar.current.date(byAdding: .day, value: 4, to: newDep) ?? newDep
                                }
                            }
                    }

                    if newFixedIsRoundTrip {
                        HStack(spacing: 4) {
                            Text("返程")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            DatePicker("", selection: $newFixedReturnDate, in: newFixedDate..., displayedComponents: .date)
                                .labelsHidden()
                                .frame(width: 112)
                        }
                    }

                    Spacer(minLength: 0)
                }

                HStack(spacing: 8) {
                    TextField("阈值 ¥ (可选)", text: $newFixedThreshold)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                    TextField("航班号 (可选)", text: $newFixedFlight)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 112)
                    Toggle("仅直飞", isOn: $newFixedDirectOnly)
                        .toggleStyle(.checkbox)

                    Spacer(minLength: 0)

                    if isResolvingFixed {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("添加航线") {
                        addFixed()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newFixedCity.trimmingCharacters(in: .whitespaces).isEmpty || isResolvingFixed)
                }

                if let err = fixedCityError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onChange(of: newFixedCity) { _, _ in
                fixedCityError = nil
            }
        }
    }

    // MARK: - Tab 4: Same-Date Bargains (Aligned with Fixed Dates)

    private var bargainsTab: some View {
        let windows = bridge.snapshot?.bargains?.dateWindows ?? []
        let enabled = bridge.config?.effectiveBargains.enabled ?? true

        return Form {
            Section("同期羊毛发现（自动对齐「固定日期」往返时间）") {
                Toggle("开启同期羊毛推荐（在桌面卡片右侧第 3 列并排展示）", isOn: bargainEnabledBinding)

                Picker("目的地扫描范围", selection: bargainScopeBinding) {
                    Text("仅境外/港澳台").tag("intl")
                    Text("国内 + 境外全部").tag("all")
                    Text("仅国内").tag("domestic")
                }
                .pickerStyle(.segmented)
                .disabled(!enabled)

                Picker("每个出发地展示条数", selection: bargainMaxItemsBinding) {
                    Text("2 条").tag(2)
                    Text("3 条").tag(3)
                    Text("4 条").tag(4)
                    Text("5 条").tag(5)
                }
                .disabled(!enabled)
            }

            Section("双重羊毛识别口径（满足其一即命中，双命中标为「🔥神价」）") {
                Picker("口径 1 · 境外白菜价往返上限", selection: bargainMaxPriceIntlBinding) {
                    Text("¥1,000").tag(1000.0)
                    Text("¥1,200").tag(1200.0)
                    Text("¥1,600（推荐）").tag(1600.0)
                    Text("¥2,000").tag(2000.0)
                    Text("¥2,500").tag(2500.0)
                }
                .disabled(!enabled)

                Picker("口径 1 · 国内白菜价往返上限", selection: bargainMaxPriceDomesticBinding) {
                    Text("¥500").tag(500.0)
                    Text("¥650（推荐）").tag(650.0)
                    Text("¥800").tag(800.0)
                    Text("¥1,000").tag(1000.0)
                }
                .disabled(!enabled)

                Picker("口径 2 · 相对 180 天均价暴跌门槛", selection: bargainMinDiscountBinding) {
                    Text("低于均价 15%").tag(15.0)
                    Text("低于均价 20%（推荐）").tag(20.0)
                    Text("低于均价 25%").tag(25.0)
                    Text("低于均价 30%").tag(30.0)
                }
                .disabled(!enabled)
            }

            Section("实时复核与状态") {
                Toggle("用飞猪 FlyAI 二次核验 Top 羊毛（直飞/航司/时长，风控时自动保留携程低价）", isOn: bargainVerifyFlyaiBinding)
                    .disabled(!enabled)

                if !windows.isEmpty {
                    LabeledContent("当前对齐日期") {
                        Text(
                            windows
                                .map { Formatters.dateRange($0.departDate, $0.returnDate, includeDays: false) }
                                .joined(separator: " / ")
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Spacer()
                    Button("立即扫描同期羊毛") {
                        bridge.manualRefresh(mode: "bargains", bypassCooldown: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!enabled || bridge.isRefreshing)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 5: Appearance & Personalization

    private var appearanceTab: some View {
        let activePreset = appearance.activePreset

        return Form {
            Section("一键风格预设") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                    ForEach(AppearancePreset.allCases) { preset in
                        let isSelected = (activePreset == preset)
                        Button {
                            appearance.applyPreset(preset)
                        } label: {
                            VStack(spacing: 5) {
                                Image(systemName: preset.iconName)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                Text(preset.label)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? Color.primary : .secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 4)
                            .background(
                                isSelected
                                    ? Color.accentColor.opacity(0.16)
                                    : Color.primary.opacity(0.05)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08),
                                        lineWidth: isSelected ? 1.2 : 0.6
                                    )
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }

            Section("主题与视觉风格") {
                Picker("外观主题", selection: $appearance.themeMode) {
                    ForEach(ThemeMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 4) {
                    Picker("背景材质", selection: $appearance.materialStyle) {
                        ForEach(BackgroundMaterialStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(appearance.materialStyle.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Picker("界面密度", selection: $appearance.density) {
                    ForEach(UIDensity.allCases) { d in
                        Text(d.label).tag(d)
                    }
                }
                .pickerStyle(.segmented)

                Picker("卡片圆角", selection: $appearance.cornerStyle) {
                    ForEach(CornerStyle.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("透明度与自动淡出（实时预览）") {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        Text("背景不透明度")
                            .frame(width: 90, alignment: .leading)
                        Slider(value: $appearance.backgroundOpacity, in: 0.15...1.0, step: 0.01)
                        Text("\(Int((appearance.backgroundOpacity * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                    Text("仅调节底色与毛玻璃浓度，文字和价格始终保持清晰")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Text("整体不透明度")
                        .frame(width: 90, alignment: .leading)
                    Slider(value: $appearance.windowOpacity, in: 0.35...1.0, step: 0.01)
                    Text("\(Int((appearance.windowOpacity * 100).rounded()))%")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                Toggle("鼠标移开时自动变淡（悬停立即恢复清晰）", isOn: $appearance.idleDimmingEnabled)

                if appearance.idleDimmingEnabled {
                    HStack(spacing: 10) {
                        Text("未悬停透明度")
                            .frame(width: 90, alignment: .leading)
                        Slider(value: $appearance.idleOpacity, in: 0.25...0.95, step: 0.01)
                        Text("\(Int((appearance.idleOpacity * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }

            Section("浮窗大小与防误触") {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("当前浮窗尺寸") {
                        let w = Int(appearance.currentCardSize.width.rounded())
                        let h = Int(appearance.currentCardSize.height.rounded())
                        Text("\(w) × \(h) pt（\(appearance.hasCustomSize ? "自定义" : "自动适配")）")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text("光标移至浮窗 4 个角即可自由拖拽缩放，双击任意角落可一键恢复自动尺寸")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("锁定浮窗位置与大小（防止日常点击时误拖）", isOn: $appearance.isLocked)

                HStack(spacing: 10) {
                    Button("恢复自动尺寸") {
                        onResetSize()
                    }
                    .disabled(!appearance.hasCustomSize)

                    Button("重置到右上角") {
                        onResetPosition()
                    }

                    Spacer()

                    Button("恢复默认外观") {
                        appearance.resetAppearanceToDefaults()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Mutations (Validated via AirportCatalog + Online Fallback + Deduplicated)

    private func commitExplore(option: CityOption) {
        guard var cfg = bridge.config else { return }
        AirportCatalog.shared.registerOnlineCity(option)
        let code = option.code.uppercased()
        let name = option.name.isEmpty ? code : option.name
        let th = Double(newExploreThreshold.trimmingCharacters(in: .whitespaces))
        cfg.explore.destinations.removeAll {
            AirportCatalog.shared.normalize($0.code).code == code
        }
        cfg.explore.destinations.append(
            ExploreDestinationConfig(code: code, name: name, threshold: th)
        )
        newExploreCity = ""
        selectedExploreCity = nil
        newExploreThreshold = ""
        exploreCityError = nil
        editingExploreCode = nil
        bridge.saveConfigAndRefresh(cfg, refreshMode: "explore")
    }

    private func addExplore() {
        let raw = newExploreCity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, bridge.config != nil else { return }
        if let sel = selectedExploreCity {
            commitExplore(option: sel)
            return
        }
        if let exact = AirportCatalog.shared.resolveExact(raw) {
            commitExplore(option: exact)
            return
        }
        isResolvingExplore = true
        exploreCityError = nil
        Task { @MainActor in
            let resolver = CitySearchService()
            let hit = await resolver.resolveDirectly(raw)
            self.isResolvingExplore = false
            if let resolved = hit {
                self.commitExplore(option: resolved)
            } else {
                self.exploreCityError = "未识别「\(raw)」，请从下拉列表选择或输入 3 位三字码"
            }
        }
    }

    private func removeExplore(code: String) {
        guard var cfg = bridge.config else { return }
        if editingExploreCode == code {
            editingExploreCode = nil
        }
        let normCode = AirportCatalog.shared.normalize(code).code
        cfg.explore.destinations.removeAll {
            $0.code == code || AirportCatalog.shared.normalize($0.code).code == normCode
        }
        bridge.saveConfigAndRefresh(cfg, refreshMode: "explore")
    }

    private func commitFixed(option: CityOption) {
        guard var cfg = bridge.config else { return }
        AirportCatalog.shared.registerOnlineCity(option)
        let code = option.code.uppercased()
        let name = option.name.isEmpty ? code : option.name
        let depStr = Formatters.ymd.string(from: newFixedDate)
        let retStr = newFixedIsRoundTrip ? Formatters.ymd.string(from: max(newFixedReturnDate, newFixedDate)) : ""
        let th = Double(newFixedThreshold.trimmingCharacters(in: .whitespaces))
        let fl = newFixedFlight.trimmingCharacters(in: .whitespaces).uppercased()

        let candidate = FixedRouteConfig(
            to: code,
            toName: name,
            date: depStr,
            returnDate: retStr,
            tripType: newFixedIsRoundTrip ? "roundtrip" : "oneway",
            cabin: "economy",
            directOnly: newFixedDirectOnly,
            focusFlight: fl,
            threshold: th
        )

        // Deduplicate by normalized target + dates + directOnly + focusFlight
        cfg.fixed.routes.removeAll { existing in
            AirportCatalog.shared.normalize(existing.to).code == candidate.to
                && existing.date == candidate.date
                && existing.returnDate == candidate.returnDate
                && existing.directOnly == candidate.directOnly
                && existing.focusFlight.uppercased() == candidate.focusFlight
        }
        cfg.fixed.routes.append(candidate)

        newFixedCity = ""
        selectedFixedCity = nil
        newFixedThreshold = ""
        newFixedFlight = ""
        newFixedDirectOnly = false
        fixedCityError = nil
        editingFixedRouteId = nil
        bridge.saveConfigAndRefresh(cfg, refreshMode: "fixed")
    }

    private func addFixed() {
        let raw = newFixedCity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, bridge.config != nil else { return }
        if let sel = selectedFixedCity {
            commitFixed(option: sel)
            return
        }
        if let exact = AirportCatalog.shared.resolveExact(raw) {
            commitFixed(option: exact)
            return
        }
        isResolvingFixed = true
        fixedCityError = nil
        Task { @MainActor in
            let resolver = CitySearchService()
            let hit = await resolver.resolveDirectly(raw)
            self.isResolvingFixed = false
            if let resolved = hit {
                self.commitFixed(option: resolved)
            } else {
                self.fixedCityError = "未识别「\(raw)」，请从下拉列表选择或输入 3 位三字码"
            }
        }
    }

    private func removeFixed(route: FixedRouteConfig) {
        guard var cfg = bridge.config else { return }
        if editingFixedRouteId == route.id {
            editingFixedRouteId = nil
        }
        cfg.fixed.routes.removeAll { $0.id == route.id }
        bridge.saveConfigAndRefresh(cfg, refreshMode: "fixed")
    }

    private func pruneExpiredFixed() {
        guard var cfg = bridge.config else { return }
        let todayStr = Formatters.ymd.string(from: Date())
        let before = cfg.fixed.routes.count
        cfg.fixed.routes.removeAll { !$0.date.isEmpty && $0.date < todayStr }
        let removed = before - cfg.fixed.routes.count
        if removed > 0 {
            editingFixedRouteId = nil
            bridge.saveConfigAndRefresh(cfg, refreshMode: "fixed")
            bridge.flashBanner("已清理 \(removed) 条过期固定航线")
        } else {
            bridge.flashBanner("没有已过期的固定航线")
        }
    }
}

// MARK: - Inline Threshold Editor (Shared by Explore & Fixed Route Lists)

private struct InlineThresholdEditor: View {
    let threshold: Double?
    @Binding var isEditing: Bool
    let onSave: (Double?) -> Void

    @State private var draftText: String = ""
    @State private var isHovering: Bool = false
    @State private var invalidInput: Bool = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isEditing {
                HStack(spacing: 4) {
                    if invalidInput {
                        Text("需为正数")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                    }

                    Text("¥")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)

                    TextField("留空清除", text: $draftText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 78)
                        .focused($isFocused)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(invalidInput ? Color.orange.opacity(0.9) : Color.clear, lineWidth: 1.2)
                        )
                        .onSubmit {
                            commitEdit()
                        }
                        .onKeyPress(.escape) {
                            cancelEdit()
                            return .handled
                        }
                        .onChange(of: draftText) { _, _ in
                            if invalidInput {
                                invalidInput = false
                            }
                        }

                    Button {
                        commitEdit()
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.green)
                    }
                    .buttonStyle(.borderless)
                    .help("保存阈值（回车），留空可清除")

                    Button {
                        cancelEdit()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("取消修改（Esc）")
                }
            } else {
                Button {
                    beginEditing()
                } label: {
                    if let th = threshold {
                        HStack(spacing: 4) {
                            Text("阈值 \(Formatters.price(th))")
                                .font(.system(size: 12.5))
                                .monospacedDigit()
                                .foregroundStyle(isHovering ? .primary : .secondary)
                            Image(systemName: "pencil")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(isHovering ? Color.accentColor : .secondary.opacity(0.65))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            isHovering
                                ? Color.accentColor.opacity(0.14)
                                : Color.primary.opacity(0.05)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isHovering ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                    lineWidth: 0.75
                                )
                        )
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                    } else {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .semibold))
                            Text("设阈值")
                                .font(.system(size: 11.5))
                        }
                        .foregroundStyle(isHovering ? Color.accentColor : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            isHovering
                                ? Color.accentColor.opacity(0.14)
                                : Color.primary.opacity(0.04)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isHovering ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.08),
                                    lineWidth: 0.75
                                )
                        )
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHovering = hovering
                }
                .help(threshold != nil ? "点击原地修改心理价位阈值（留空保存可清除）" : "点击为该航线设置心理价位阈值")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .onChange(of: isEditing) { _, active in
            if active {
                draftText = threshold.map { "\(Int($0.rounded()))" } ?? ""
                invalidInput = false
                DispatchQueue.main.async {
                    isFocused = true
                }
            } else {
                isFocused = false
                invalidInput = false
            }
        }
    }

    private func beginEditing() {
        draftText = threshold.map { "\(Int($0.rounded()))" } ?? ""
        invalidInput = false
        isEditing = true
        DispatchQueue.main.async {
            isFocused = true
        }
    }

    private func cancelEdit() {
        isFocused = false
        invalidInput = false
        isEditing = false
    }

    private func commitEdit() {
        let cleaned = draftText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "¥", with: "")
            .replacingOccurrences(of: "￥", with: "")
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "，", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.isEmpty {
            isFocused = false
            invalidInput = false
            isEditing = false
            onSave(nil)
            return
        }

        guard let parsed = Double(cleaned), parsed.isFinite, parsed > 0 else {
            invalidInput = true
            isFocused = true
            return
        }

        isFocused = false
        invalidInput = false
        isEditing = false
        onSave(parsed)
    }
}

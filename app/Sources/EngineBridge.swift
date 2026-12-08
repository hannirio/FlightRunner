import AppKit
import Foundation
import SwiftUI

@MainActor
final class EngineBridge: ObservableObject {
    @Published var snapshot: FlightSnapshot?
    @Published var config: WidgetConfig?
    @Published var isRefreshing: Bool = false
    @Published var refreshingSection: String? = nil  // "all" | "explore" | "fixed" | "bargains"
    @Published var statusBanner: String?
    @Published var cooldownRemaining: Int = 0
    @Published var isPinnedOnTop: Bool = UserDefaults.standard.bool(forKey: "FlightRunner.PinnedOnTop")

    let dataDir: URL
    let configURL: URL
    let latestURL: URL
    let logDir: URL
    let projectDir: URL
    let monitorScript: URL

    let locationService = LocationService()

    private var lastManualRefreshAt: Date?
    private let manualCooldownSeconds: TimeInterval = 60
    private var dirWatchSource: DispatchSourceFileSystemObject?
    private var dirWatchFD: Int32 = -1
    private var fallbackWatchTimer: Timer?
    private var cooldownTimer: Timer?
    private var scheduleCheckTimer: Timer?
    private var lastLatestMtime: Date?
    private var lastConfigMtime: Date?

    init() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        if let customHome = [env["FLIGHT_RUNNER_HOME"], env["FLIGHT_WIDGET_HOME"]]
            .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }) {
            self.dataDir = URL(fileURLWithPath: (customHome as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.dataDir = home.appendingPathComponent(".flight-widget", isDirectory: true)
        }
        self.configURL = dataDir.appendingPathComponent("config.json")
        self.latestURL = dataDir.appendingPathComponent("latest.json")
        self.logDir = dataDir.appendingPathComponent("logs", isDirectory: true)

        var projectCandidates: [URL] = []
        let plistProjectDir = (Bundle.main.object(forInfoDictionaryKey: "FlightRunnerProjectDir") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "FlightWidgetProjectDir") as? String)
        if let dir = plistProjectDir, !dir.isEmpty, dir != "__PROJECT_DIR__" {
            projectCandidates.append(URL(fileURLWithPath: dir, isDirectory: true))
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        projectCandidates.append(cwd)
        projectCandidates.append(cwd.deletingLastPathComponent())
        projectCandidates.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent())
        projectCandidates.append(dataDir.appendingPathComponent("runtime", isDirectory: true))
        projectCandidates.append(home.appendingPathComponent("Desktop/FlightRunner", isDirectory: true))
        projectCandidates.append(home.appendingPathComponent("Desktop/flight-widget", isDirectory: true))

        if let resolved = projectCandidates.first(where: {
            fm.fileExists(atPath: $0.appendingPathComponent("engine/monitor.py").path)
        }) {
            self.projectDir = resolved
        } else {
            self.projectDir = cwd
        }
        self.monitorScript = projectDir.appendingPathComponent("engine/monitor.py")

        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        reloadFromDisk()
        startDirectoryWatcher()
        startDualFrequencyTimers()
        observeSystemWake()

        // Run initial CoreLocation check if in auto mode; fetch if no snapshot exists yet
        if config?.originMode == "auto" {
            resolveLocationWithCoreLocation(triggerFetchIfChanged: true)
        }
        if snapshot == nil {
            manualRefresh(mode: "all", bypassCooldown: true)
        }
    }

    deinit {
        dirWatchSource?.cancel()
    }

    // MARK: - Computed Helpers (prefer live config over lagging snapshot for origin display)

    var activeOriginCodes: [String] {
        if let cfg = config {
            return cfg.activeOriginCodes
        }
        if let snapOrigins = snapshot?.origins, !snapOrigins.isEmpty {
            return snapOrigins.map { $0.code }
        }
        if let code = snapshot?.origin.code {
            return [code]
        }
        return ["SZX"]
    }

    var activeOriginNames: [String] {
        if let cfg = config {
            return cfg.activeOriginNames
        }
        if let snapOrigins = snapshot?.origins, !snapOrigins.isEmpty {
            return snapOrigins.map { $0.name }
        }
        return [snapshot?.origin.name ?? "深圳"]
    }

    var originHeaderTitle: String {
        let names = activeOriginNames
        if names.count <= 2 {
            return names.joined(separator: " + ")
        }
        return "\(names[0]) + \(names[1]) +\(names.count - 2)"
    }

    var originHeaderBadge: String {
        if let cfg = config {
            return cfg.primarySourceBadge
        }
        return snapshot?.origin.sourceBadge ?? "默认"
    }

    var isAutoLocationEnabled: Bool {
        (config?.originMode ?? snapshot?.origin.mode ?? "auto") == "auto"
    }

    var menuBarTitle: String {
        guard let snap = snapshot else { return "FlightRunner" }

        // Prioritize any below-threshold deal across both Explore and Fixed
        let exploreCandidates: [(name: String, price: Double, below: Bool)] = snap.explore.items
            .filter { $0.status == "ok" || $0.status == "stale" }
            .compactMap { it in
                guard let p = it.price else { return nil }
                return (it.toName, p, it.belowThreshold && !it.isStale)
            }
        let fixedCandidates: [(name: String, price: Double, below: Bool)] = snap.fixed.items
            .filter { $0.status == "ok" || $0.status == "stale" }
            .compactMap { it in
                guard let p = it.focusPrice ?? it.price else { return nil }
                return (it.toName, p, it.belowThreshold && !it.isStale)
            }

        let all = exploreCandidates + fixedCandidates
        if let bestBelow = all.filter({ $0.below }).min(by: { $0.price < $1.price }) {
            return "💰\(bestBelow.name) ¥\(Int(bestBelow.price.rounded()))"
        }
        if let bestExplore = exploreCandidates.min(by: { $0.price < $1.price }) {
            return "\(bestExplore.name) ¥\(Int(bestExplore.price.rounded()))"
        }
        if let bestFixed = fixedCandidates.min(by: { $0.price < $1.price }) {
            return "\(bestFixed.name) ¥\(Int(bestFixed.price.rounded()))"
        }
        return activeOriginNames.first ?? "FlightRunner"
    }

    // MARK: - Disk Reloading & Zero-Poll Directory Watcher

    func reloadFromDisk() {
        let fm = FileManager.default
        if let data = try? Data(contentsOf: configURL),
           let cfg = try? JSONDecoder().decode(WidgetConfig.self, from: data) {
            self.config = cfg
            self.lastConfigMtime = (try? fm.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date
        }
        if let data = try? Data(contentsOf: latestURL),
           let snap = try? JSONDecoder().decode(FlightSnapshot.self, from: data) {
            self.snapshot = snap
            self.lastLatestMtime = (try? fm.attributesOfItem(atPath: latestURL.path)[.modificationDate]) as? Date
        }
    }

    private func startDirectoryWatcher() {
        let fd = open(dataDir.path, O_EVTONLY)
        if fd >= 0 {
            self.dirWatchFD = fd
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .attrib],
                queue: DispatchQueue.main
            )
            src.setEventHandler { [weak self] in
                self?.checkExternalFileChanges()
            }
            src.setCancelHandler { [fd] in
                close(fd)
            }
            src.resume()
            self.dirWatchSource = src
        }

        // Gentle 30s fallback safety check (minimal wakeups)
        fallbackWatchTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkExternalFileChanges()
            }
        }
    }

    private func checkExternalFileChanges() {
        let fm = FileManager.default
        var changed = false
        if let m1 = (try? fm.attributesOfItem(atPath: latestURL.path)[.modificationDate]) as? Date,
           m1 != lastLatestMtime {
            changed = true
        }
        if let m2 = (try? fm.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date,
           m2 != lastConfigMtime {
            changed = true
        }
        if changed {
            reloadFromDisk()
        }
    }

    // MARK: - Dual-Frequency In-App Scheduler (Explore / Fixed honoring config intervals)

    private func startDualFrequencyTimers() {
        scheduleCheckTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runDueScheduledFetches()
            }
        }
    }

    private func observeSystemWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if self?.config?.originMode == "auto" {
                    self?.resolveLocationWithCoreLocation(triggerFetchIfChanged: true)
                }
                self?.runDueScheduledFetches()
            }
        }
    }

    func runDueScheduledFetches() {
        guard !isRefreshing, let cfg = config else { return }
        let now = Date()

        let exploreStale: Bool = {
            guard let ts = snapshot?.explore.updatedAt,
                  let dt = Formatters.isoLocal.date(from: ts) else { return true }
            return now.timeIntervalSince(dt) >= cfg.explore.intervalHours * 3600
        }()

        let fixedStale: Bool = {
            guard let ts = snapshot?.fixed.updatedAt,
                  let dt = Formatters.isoLocal.date(from: ts) else { return true }
            return now.timeIntervalSince(dt) >= cfg.fixed.intervalHours * 3600
        }()

        if exploreStale && fixedStale {
            runFetch(mode: "all", notify: true, ifDue: true)
        } else if fixedStale {
            runFetch(mode: "fixed", notify: true, ifDue: true)
        } else if exploreStale {
            runFetch(mode: "explore", notify: true, ifDue: true)
        }
    }

    // MARK: - CoreLocation & Multi-Origin Actions

    func resolveLocationWithCoreLocation(triggerFetchIfChanged: Bool) {
        let prevOrigin = config?.resolvedOrigin ?? snapshot?.origin.code ?? "SZX"
        locationService.requestCurrentLocation { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let fix):
                self.runPythonCommand([
                    "resolve-coords",
                    "--lat", String(format: "%.5f", fix.lat),
                    "--lon", String(format: "%.5f", fix.lon),
                    "--country", fix.countryCode,
                    "--save"
                ], timeoutSeconds: 20) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.reloadFromDisk()
                        let newOrigin = self.config?.resolvedOrigin ?? prevOrigin
                        if let name = self.config?.resolvedOriginName {
                            self.flashBanner("系统定位：\(name) (\(newOrigin))")
                        }
                        if triggerFetchIfChanged && newOrigin != prevOrigin {
                            self.runFetch(mode: "all", notify: false, ifDue: false)
                        }
                    }
                }
            case .failure(let err):
                self.flashBanner("CoreLocation \(err.localizedDescription)，保持 \(self.config?.resolvedOriginName ?? "深圳")")
            }
        }
    }

    func resolveLocationWithIPFallback() {
        flashBanner("正在通过 IP 估算位置...")
        runPythonCommand(["resolve-ip", "--save"], timeoutSeconds: 20) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.reloadFromDisk()
                if let name = self.config?.resolvedOriginName, let code = self.config?.resolvedOrigin {
                    self.flashBanner("IP 定位：\(name) (\(code))")
                    self.runFetch(mode: "all", notify: false, ifDue: false)
                } else {
                    self.flashBanner("IP 定位失败")
                }
            }
        }
    }

    func setOriginAuto() {
        setAutoIncludeLocation(true)
    }

    func setAutoIncludeLocation(_ enabled: Bool) {
        guard var cfg = config else {
            runPythonCommand(["config", "set-origin", "--mode", enabled ? "auto" : "manual"], timeoutSeconds: 15) { [weak self] _ in
                Task { @MainActor in
                    self?.reloadFromDisk()
                    if enabled {
                        self?.resolveLocationWithCoreLocation(triggerFetchIfChanged: true)
                    }
                }
            }
            return
        }

        if enabled {
            let currentActive = cfg.activeOriginCodes
            let primary = AirportCatalog.shared.normalize(cfg.resolvedOrigin.isEmpty ? cfg.fallbackOrigin : cfg.resolvedOrigin).code
            cfg.originMode = "auto"
            cfg.extraOrigins = currentActive.filter { $0 != primary }
            saveConfigAndRefresh(cfg, refreshMode: nil)
            resolveLocationWithCoreLocation(triggerFetchIfChanged: true)
            flashBanner("已开启自动定位：\(cfg.activeOriginNames.joined(separator: " + "))")
        } else {
            let currentActive = cfg.activeOriginCodes
            cfg.originMode = "manual"
            cfg.manualOrigins = currentActive.isEmpty ? ["SZX"] : currentActive
            cfg.manualOrigin = cfg.manualOrigins?.first ?? "SZX"
            cfg.resolvedOrigin = cfg.manualOrigin
            cfg.resolvedOriginName = AirportCatalog.shared.displayName(for: cfg.manualOrigin)
            cfg.resolvedOriginSource = "manual"
            saveConfigAndRefresh(cfg, refreshMode: "all")
            flashBanner("已切换手动出发地：\(cfg.activeOriginNames.joined(separator: " + "))")
        }
    }

    func toggleOriginCity(_ rawCity: String) {
        guard var cfg = config else { return }
        let norm = AirportCatalog.shared.normalize(rawCity)
        let code = norm.code

        if cfg.originMode == "auto" {
            let autoPrimary = AirportCatalog.shared.normalize(cfg.effectivePrimaryOriginCode).code
            if code == autoPrimary {
                // Unchecking the auto-located city: switch to manual mode keeping the other selected origins if any
                let others = cfg.resolvedExtraOrigins.filter { $0 != code }
                if others.isEmpty {
                    flashBanner("至少保留 1 个出发城市")
                    return
                }
                cfg.originMode = "manual"
                cfg.manualOrigins = others
                cfg.manualOrigin = others[0]
                cfg.resolvedOrigin = others[0]
                cfg.resolvedOriginName = AirportCatalog.shared.displayName(for: others[0])
                cfg.resolvedOriginSource = "manual"
            } else {
                var extras = cfg.resolvedExtraOrigins
                if let idx = extras.firstIndex(of: code) {
                    extras.remove(at: idx)
                } else {
                    extras.append(code)
                }
                cfg.extraOrigins = extras
            }
        } else {
            var list = cfg.resolvedManualOrigins
            if let idx = list.firstIndex(of: code) {
                if list.count <= 1 {
                    flashBanner("至少保留 1 个出发城市")
                    return
                }
                list.remove(at: idx)
            } else {
                list.append(code)
            }
            cfg.manualOrigins = list
            cfg.manualOrigin = list[0]
            cfg.resolvedOrigin = list[0]
            cfg.resolvedOriginName = AirportCatalog.shared.displayName(for: list[0])
            cfg.resolvedOriginSource = "manual"
        }

        let summary = cfg.activeOriginNames.joined(separator: " + ")
        flashBanner("出发地已更新：\(summary)")
        saveConfigAndRefresh(cfg, refreshMode: "all")
    }

    func addOriginCity(_ option: CityOption) {
        guard let cfg = config else { return }
        AirportCatalog.shared.registerOnlineCity(option)
        let code = option.code.uppercased()
        guard AirportCatalog.isValidIATACode(code) else {
            flashBanner("无效的城市代码：\(option.code)")
            return
        }
        if cfg.activeOriginCodes.contains(code) {
            flashBanner("\(AirportCatalog.shared.displayName(for: code, fallbackName: option.name)) 已在出发地列表中")
            return
        }
        toggleOriginCity(code)
    }

    func addOriginCity(_ rawCity: String) {
        guard let cfg = config else { return }
        let trimmed = rawCity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let code: String
        if let exact = AirportCatalog.shared.resolveExact(trimmed) {
            code = exact.code
        } else if AirportCatalog.isValidIATACode(trimmed) {
            code = trimmed.uppercased()
        } else {
            flashBanner("未识别城市「\(trimmed)」，请从搜索列表选择或输入 3 位三字码")
            return
        }
        if cfg.activeOriginCodes.contains(code) {
            flashBanner("\(AirportCatalog.shared.displayName(for: code)) 已在出发地列表中")
            return
        }
        toggleOriginCity(code)
    }

    // MARK: - Same-Date Bargains Actions

    func cycleBargainScope() {
        guard var cfg = config else { return }
        var barg = cfg.effectiveBargains
        let nextScope: String
        switch barg.scope {
        case "intl": nextScope = "all"
        case "all": nextScope = "domestic"
        default: nextScope = "intl"
        }
        barg.scope = nextScope
        cfg.bargains = barg
        flashBanner("同期羊毛范围已切换：\(BargainConfig.scopeLongLabel(nextScope))")
        saveConfigAndRefresh(cfg, refreshMode: "bargains")
    }

    func promoteBargainToFixed(_ deal: BargainItem) {
        guard var cfg = config else { return }
        let norm = AirportCatalog.shared.normalize(deal.to)
        let targetCode = (norm.code == deal.to.uppercased()) ? deal.to.uppercased() : norm.code
        let targetName = deal.toName.isEmpty ? norm.name : deal.toName
        let retDate = deal.returnDate ?? ""
        let tripType = deal.isRoundTrip ? "roundtrip" : "oneway"

        let candidate = FixedRouteConfig(
            to: targetCode,
            toName: targetName,
            date: deal.departDate,
            returnDate: retDate,
            tripType: tripType,
            cabin: "economy",
            directOnly: false,
            focusFlight: "",
            threshold: nil
        )

        cfg.fixed.routes.removeAll { existing in
            AirportCatalog.shared.normalize(existing.to).code == candidate.to
                && existing.date == candidate.date
                && existing.returnDate == candidate.returnDate
                && !existing.directOnly
                && existing.focusFlight.isEmpty
        }
        cfg.fixed.routes.append(candidate)

        let dateLabel = Formatters.dateRange(deal.departDate, deal.returnDate, includeDays: false)
        flashBanner("已将 \(targetName) (\(dateLabel)) 加入固定日期追踪")
        saveConfigAndRefresh(cfg, refreshMode: "fixed")
    }

    // MARK: - In-Place Threshold Updates (zero-fetch lossless snapshot sync)

    func updateExploreThreshold(code: String, threshold: Double?) {
        guard var cfg = config else { return }
        let normCode = AirportCatalog.shared.normalize(code).code
        guard let idx = cfg.explore.destinations.firstIndex(where: {
            $0.code == code || AirportCatalog.shared.normalize($0.code).code == normCode
        }) else {
            return
        }

        let sanitized: Double? = threshold.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        guard cfg.explore.destinations[idx].threshold != sanitized else { return }

        cfg.explore.destinations[idx].threshold = sanitized
        let destName = AirportCatalog.shared.displayName(
            for: cfg.explore.destinations[idx].code,
            fallbackName: cfg.explore.destinations[idx].name
        )

        guard saveConfigAndRefresh(cfg, refreshMode: nil) else { return }
        syncSnapshotThresholds(exploreCode: normCode, fixedRoute: nil, defaultStayDays: nil, threshold: sanitized)

        if let th = sanitized {
            flashBanner("已更新 \(destName) 阈值：\(Formatters.price(th))")
        } else {
            flashBanner("已清除 \(destName) 心理价位阈值")
        }
    }

    func updateFixedThreshold(routeId: String, threshold: Double?) {
        guard var cfg = config else { return }
        guard let idx = cfg.fixed.routes.firstIndex(where: { $0.id == routeId }) else { return }

        let sanitized: Double? = threshold.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        guard cfg.fixed.routes[idx].threshold != sanitized else { return }

        cfg.fixed.routes[idx].threshold = sanitized
        let route = cfg.fixed.routes[idx]
        let destName = AirportCatalog.shared.displayName(for: route.to, fallbackName: route.toName)
        let dateLabel = Formatters.dateRange(route.date, route.returnDate.isEmpty ? nil : route.returnDate, includeDays: false)

        guard saveConfigAndRefresh(cfg, refreshMode: nil) else { return }
        syncSnapshotThresholds(
            exploreCode: nil,
            fixedRoute: route,
            defaultStayDays: cfg.fixed.defaultStayDays,
            threshold: sanitized
        )

        if let th = sanitized {
            flashBanner("已更新 \(destName) (\(dateLabel)) 阈值：\(Formatters.price(th))")
        } else {
            flashBanner("已清除 \(destName) (\(dateLabel)) 心理价位阈值")
        }
    }

    /// Losslessly patches `threshold`, `below_threshold`, and fallback `is_good_price` in `~/.flight-widget/latest.json`
    /// without dropping any unmodeled Python fields or triggering a network scrape.
    private func syncSnapshotThresholds(
        exploreCode: String?,
        fixedRoute: FixedRouteConfig?,
        defaultStayDays: Int?,
        threshold: Double?
    ) {
        guard let rawData = try? Data(contentsOf: latestURL),
              var root = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return
        }

        func jsonDouble(_ val: Any?) -> Double? {
            guard let num = val as? NSNumber else { return nil }
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            return num.doubleValue
        }

        func patchOfferList(_ offers: Any?, threshold: Double?, disabled: Bool) -> Any? {
            guard var list = offers as? [[String: Any]] else { return offers }
            for i in list.indices {
                let isStale = (list[i]["is_stale"] as? Bool) ?? false
                let price = jsonDouble(list[i]["price"])
                let below = !disabled && !isStale && price != nil && threshold != nil && price! <= threshold!
                list[i]["below_threshold"] = below
                let cycleSrc = list[i]["cycle_source"] as? String
                if cycleSrc == "insufficient" || cycleSrc == "cycle_180d_flat" {
                    list[i]["is_good_price"] = below
                }
            }
            return list
        }

        var modified = false

        if let targetCode = exploreCode,
           var exploreObj = root["explore"] as? [String: Any],
           var items = exploreObj["items"] as? [[String: Any]] {
            for i in items.indices {
                let itemTo = (items[i]["to"] as? String) ?? ""
                guard AirportCatalog.shared.normalize(itemTo).code == targetCode else { continue }
                let status = (items[i]["status"] as? String) ?? ""
                let disabled = (status == "same_city")
                let isStale = (items[i]["is_stale"] as? Bool) ?? false
                let price = jsonDouble(items[i]["price"])
                let below = !disabled && !isStale && price != nil && threshold != nil && price! <= threshold!

                items[i]["threshold"] = threshold ?? NSNull()
                items[i]["below_threshold"] = below
                let cycleSrc = items[i]["cycle_source"] as? String
                if cycleSrc == "insufficient" || cycleSrc == "cycle_180d_flat" {
                    items[i]["is_good_price"] = below
                }
                if let patchedOffers = patchOfferList(items[i]["origin_offers"], threshold: threshold, disabled: disabled) {
                    items[i]["origin_offers"] = patchedOffers
                }
                modified = true
            }
            if modified {
                exploreObj["items"] = items
                root["explore"] = exploreObj
            }
        }

        if let route = fixedRoute,
           var fixedObj = root["fixed"] as? [String: Any],
           var items = fixedObj["items"] as? [[String: Any]] {
            let normTo = AirportCatalog.shared.normalize(route.to).code
            let focusUp = route.focusFlight.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let effectiveRet: String = {
                if !route.returnDate.isEmpty { return route.returnDate }
                if route.isRoundTrip, let dep = Formatters.ymd.date(from: route.date) {
                    let stay = max(1, min(30, defaultStayDays ?? 4))
                    if let d = Calendar.current.date(byAdding: .day, value: stay, to: dep) {
                        return Formatters.ymd.string(from: d)
                    }
                }
                return ""
            }()

            for i in items.indices {
                let itemTo = (items[i]["to"] as? String) ?? ""
                let itemDate = (items[i]["date"] as? String) ?? ""
                let itemRet = (items[i]["return_date"] as? String) ?? ""
                let itemDirect = (items[i]["direct_only"] as? Bool) ?? false
                let itemFocus = ((items[i]["focus_flight"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

                guard AirportCatalog.shared.normalize(itemTo).code == normTo,
                      itemDate == route.date,
                      (itemRet == route.returnDate || itemRet == effectiveRet),
                      itemDirect == route.directOnly,
                      itemFocus == focusUp else {
                    continue
                }

                let status = (items[i]["status"] as? String) ?? ""
                let disabled = (status == "expired" || status == "same_city")
                let isStale = (items[i]["is_stale"] as? Bool) ?? false
                let rawPrice = jsonDouble(items[i]["price"])
                let focusPrice = jsonDouble(items[i]["focus_price"])
                let effPrice = (!focusUp.isEmpty && focusPrice != nil) ? focusPrice : rawPrice
                let below = !disabled && !isStale && effPrice != nil && threshold != nil && effPrice! <= threshold!

                items[i]["threshold"] = threshold ?? NSNull()
                items[i]["below_threshold"] = below
                let cycleSrc = items[i]["cycle_source"] as? String
                if cycleSrc == "insufficient" || cycleSrc == "cycle_180d_flat" {
                    items[i]["is_good_price"] = below
                }
                if let patchedOffers = patchOfferList(items[i]["origin_offers"], threshold: threshold, disabled: disabled) {
                    items[i]["origin_offers"] = patchedOffers
                }
                modified = true
            }
            if modified {
                fixedObj["items"] = items
                root["fixed"] = fixedObj
            }
        }

        guard modified,
              let outData = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        do {
            try outData.write(to: latestURL, options: .atomic)
            self.lastLatestMtime = (try? FileManager.default.attributesOfItem(atPath: latestURL.path)[.modificationDate]) as? Date
            if let decoded = try? JSONDecoder().decode(FlightSnapshot.self, from: outData) {
                self.snapshot = decoded
            }
        } catch {
            // Non-fatal: config.json already persisted; next scheduled refresh will also reflect the new threshold.
        }
    }

    // MARK: - Config Persistence

    @discardableResult
    func saveConfigAndRefresh(_ updated: WidgetConfig, refreshMode: String?) -> Bool {
        do {
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(updated)
            try data.write(to: configURL, options: .atomic)
            self.config = updated
            self.lastConfigMtime = (try? FileManager.default.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date
            if let mode = refreshMode {
                manualRefresh(mode: mode, bypassCooldown: true)
            }
            return true
        } catch {
            flashBanner("保存配置失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Fetch Execution & Cooldown

    func manualRefresh(mode: String, bypassCooldown: Bool = false) {
        guard !isRefreshing else { return }
        if !bypassCooldown, let last = lastManualRefreshAt {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < manualCooldownSeconds {
                let remain = Int(ceil(manualCooldownSeconds - elapsed))
                self.cooldownRemaining = remain
                flashBanner("防频控冷却中，\(remain) 秒后可再次刷新")
                return
            }
        }
        lastManualRefreshAt = Date()
        startCooldownCountdown()
        runFetch(mode: mode, notify: true, ifDue: false)
    }

    private func startCooldownCountdown() {
        cooldownTimer?.invalidate()
        cooldownRemaining = Int(manualCooldownSeconds)
        cooldownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                if self.cooldownRemaining > 0 {
                    self.cooldownRemaining -= 1
                } else {
                    t.invalidate()
                }
            }
        }
    }

    private func runFetch(mode: String, notify: Bool, ifDue: Bool) {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshingSection = mode
        var args = ["fetch", "--mode", mode]
        if notify { args.append("--notify") }
        if ifDue { args.append("--if-due") }

        runPythonCommand(args, timeoutSeconds: 150) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                self.isRefreshing = false
                self.refreshingSection = nil
                self.reloadFromDisk()
                if !ifDue {
                    if success {
                        self.flashBanner(mode == "bargains" ? "已更新同期羊毛机票" : "已更新最新往返票价")
                    } else {
                        self.flashBanner("刷新失败，已保留缓存价格")
                    }
                }
            }
        }
    }

    /// Safely executes monitor.py while draining stdout/stderr concurrently (prevents 64KB Pipe deadlock)
    /// and enforcing a hard timeout so `isRefreshing` can never hang indefinitely.
    private func runPythonCommand(
        _ arguments: [String],
        timeoutSeconds: TimeInterval = 120,
        completion: @escaping (Bool) -> Void
    ) {
        let scriptPath = monitorScript.path
        let projPath = projectDir.path
        let logFileURL = logDir.appendingPathComponent("app-engine.log")
        let logDirectory = logDir

        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [scriptPath] + arguments

            var env = ProcessInfo.processInfo.environment
            let extraPath = "\(projPath)/node_modules/.bin:/usr/local/bin:/opt/homebrew/bin:\(NSHomeDirectory())/.local/bin"
            env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
            } catch {
                completion(false)
                return
            }

            // Concurrently drain both pipes so child can never block on full OS pipe buffer
            let drainGroup = DispatchGroup()
            var errData = Data()

            drainGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                _ = outPipe.fileHandleForReading.readDataToEndOfFile()
                drainGroup.leave()
            }

            drainGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                drainGroup.leave()
            }

            var timedOut = false
            let killer = DispatchWorkItem {
                if proc.isRunning {
                    timedOut = true
                    proc.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: killer)

            proc.waitUntilExit()
            killer.cancel()
            drainGroup.wait()

            let ok = (!timedOut && proc.terminationStatus == 0)
            if !ok {
                let errText = String(data: errData, encoding: .utf8) ?? ""
                let entry = "[\(ISO8601DateFormatter().string(from: Date()))] cmd=\(arguments.joined(separator: " ")) status=\(proc.terminationStatus) timedOut=\(timedOut)\n\(errText)\n"
                try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
                if let data = entry.data(using: .utf8) {
                    if FileManager.default.fileExists(atPath: logFileURL.path),
                       let fh = try? FileHandle(forWritingTo: logFileURL) {
                        fh.seekToEndOfFile()
                        fh.write(data)
                        try? fh.close()
                    } else {
                        try? data.write(to: logFileURL)
                    }
                }
            }
            completion(ok)
        }
    }

    func openBookingURL(_ urlStr: String?) {
        guard let urlStr, !urlStr.isEmpty, let url = URL(string: urlStr) else { return }
        NSWorkspace.shared.open(url)
    }

    func flashBanner(_ text: String) {
        statusBanner = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self.statusBanner == text {
                self.statusBanner = nil
            }
        }
    }
}

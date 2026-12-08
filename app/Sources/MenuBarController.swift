import AppKit
import Combine
import Foundation

@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let bridge: EngineBridge
    private let appearance: AppearanceSettings
    private let cardController: DesktopCardWindowController
    private let onOpenSettings: (SettingsTab?) -> Void
    private var cancellables = Set<AnyCancellable>()

    init(
        bridge: EngineBridge,
        appearance: AppearanceSettings,
        cardController: DesktopCardWindowController,
        onOpenSettings: @escaping (SettingsTab?) -> Void
    ) {
        self.bridge = bridge
        self.appearance = appearance
        self.cardController = cardController
        self.onOpenSettings = onOpenSettings
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        setupStatusButton()
        rebuildMenu()
        observeState()
    }

    private func setupStatusButton() {
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: "airplane", accessibilityDescription: "FlightRunner")
        button.imagePosition = .imageLeading
        button.title = " \(bridge.menuBarTitle)"
    }

    private func observeState() {
        bridge.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateTitleAndMenu()
            }
            .store(in: &cancellables)

        bridge.$config
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateTitleAndMenu()
            }
            .store(in: &cancellables)

        bridge.$isRefreshing
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateTitleAndMenu()
            }
            .store(in: &cancellables)

        bridge.$isPinnedOnTop
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.rebuildMenu()
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            appearance.$themeMode,
            appearance.$isLocked,
            appearance.$customWidth2Col,
            appearance.$customWidth3Col
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.rebuildMenu()
        }
        .store(in: &cancellables)

        appearance.$customHeight
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.rebuildMenu()
            }
            .store(in: &cancellables)
    }

    private func updateTitleAndMenu() {
        if let button = statusItem.button {
            button.title = bridge.isRefreshing ? " 刷新中…" : " \(bridge.menuBarTitle)"
        }
        rebuildMenu()
    }

    func rebuildMenu() {
        let menu = NSMenu()

        let header = NSMenuItem(
            title: "📍 出发地：\(bridge.originHeaderTitle) · \(bridge.originHeaderBadge)",
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)

        if let items = bridge.snapshot?.explore.items, !items.isEmpty {
            menu.addItem(.separator())
            let isRT = bridge.snapshot?.explore.isRoundTrip ?? true
            let winDays = bridge.snapshot?.explore.windowDays ?? 30
            let sub = NSMenuItem(
                title: "✨ 随时出发 · 未来 \(winDays) 天\(isRT ? "往返" : "单程")",
                action: nil,
                keyEquivalent: ""
            )
            sub.isEnabled = false
            menu.addItem(sub)

            for item in items.prefix(6) {
                let p = Formatters.price(item.price)
                let d = Formatters.dateRange(item.departDate, item.returnDate, includeDays: false)
                let orig = (bridge.activeOriginCodes.count > 1 && item.bestOriginName != nil)
                    ? "[\(item.bestOriginName!)] " : ""
                let flag = item.belowThreshold ? " 💰" : (item.is30dLow ? " 🔥" : "")
                let row = NSMenuItem(
                    title: "  \(orig)\(item.toName) (\(item.to))   \(p)  [\(d)]\(flag)",
                    action: #selector(openItemLink(_:)),
                    keyEquivalent: ""
                )
                row.target = self
                row.representedObject = item.jumpUrl
                menu.addItem(row)
            }
        }

        if let fixedItems = bridge.snapshot?.fixed.items, !fixedItems.isEmpty {
            menu.addItem(.separator())
            let sub = NSMenuItem(title: "📅 固定日期往返追踪", action: nil, keyEquivalent: "")
            sub.isEnabled = false
            menu.addItem(sub)

            for item in fixedItems.prefix(6) {
                let p = Formatters.price(item.focusPrice ?? item.price)
                let d = Formatters.dateRange(item.date, item.returnDate, includeDays: false)
                let orig = (bridge.activeOriginCodes.count > 1 && item.bestOriginName != nil)
                    ? "[\(item.bestOriginName!)] " : ""
                let flag = item.belowThreshold ? " 💰" : (item.is30dLow ? " 🔥" : "")
                let row = NSMenuItem(
                    title: "  \(orig)\(item.toName)   \(p)  [\(d)]\(flag)",
                    action: #selector(openItemLink(_:)),
                    keyEquivalent: ""
                )
                row.target = self
                row.representedObject = item.jumpUrl
                menu.addItem(row)
            }
        }

        menu.addItem(.separator())

        let refreshAll = NSMenuItem(title: "立即刷新全部往返价格", action: #selector(refreshAllAction), keyEquivalent: "r")
        refreshAll.target = self
        refreshAll.isEnabled = !bridge.isRefreshing
        menu.addItem(refreshAll)

        let locateItem = NSMenuItem(title: "重新 CoreLocation 定位", action: #selector(relocateAction), keyEquivalent: "l")
        locateItem.target = self
        menu.addItem(locateItem)

        menu.addItem(.separator())

        let toggleCard = NSMenuItem(
            title: cardController.isVisible ? "隐藏桌面卡片" : "显示桌面卡片",
            action: #selector(toggleCardAction),
            keyEquivalent: ""
        )
        toggleCard.target = self
        menu.addItem(toggleCard)

        let pinItem = NSMenuItem(
            title: bridge.isPinnedOnTop ? "切回桌面层（窗口下方）" : "置顶悬浮（窗口上方）",
            action: #selector(togglePinAction),
            keyEquivalent: ""
        )
        pinItem.target = self
        menu.addItem(pinItem)

        let lockItem = NSMenuItem(
            title: "锁定位置与大小",
            action: #selector(toggleLockAction),
            keyEquivalent: ""
        )
        lockItem.target = self
        lockItem.state = appearance.isLocked ? .on : .off
        menu.addItem(lockItem)

        let themeRoot = NSMenuItem(title: "外观主题（\(appearance.themeMode.label)）", action: nil, keyEquivalent: "")
        let themeSubmenu = NSMenu()
        for mode in ThemeMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(selectThemeAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (appearance.themeMode == mode) ? .on : .off
            themeSubmenu.addItem(item)
        }
        themeRoot.submenu = themeSubmenu
        menu.addItem(themeRoot)

        let resetSize = NSMenuItem(title: "恢复默认卡片大小", action: #selector(resetSizeAction), keyEquivalent: "")
        resetSize.target = self
        resetSize.isEnabled = appearance.hasCustomSize
        menu.addItem(resetSize)

        let resetPos = NSMenuItem(title: "重置卡片位置到右上角", action: #selector(resetPosAction), keyEquivalent: "")
        resetPos.target = self
        menu.addItem(resetPos)

        menu.addItem(.separator())

        let appearanceItem = NSMenuItem(title: "外观与个性设置…", action: #selector(openAppearanceSettingsAction), keyEquivalent: "")
        appearanceItem.target = self
        menu.addItem(appearanceItem)

        let settingsItem = NSMenuItem(title: "设置航线与多出发地…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "退出 FlightRunner", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func openItemLink(_ sender: NSMenuItem) {
        if let urlStr = sender.representedObject as? String {
            bridge.openBookingURL(urlStr)
        }
    }

    @objc private func refreshAllAction() {
        bridge.manualRefresh(mode: "all", bypassCooldown: true)
    }

    @objc private func relocateAction() {
        bridge.resolveLocationWithCoreLocation(triggerFetchIfChanged: true)
    }

    @objc private func toggleCardAction() {
        cardController.toggleVisibility()
        rebuildMenu()
    }

    @objc private func togglePinAction() {
        bridge.isPinnedOnTop.toggle()
        UserDefaults.standard.set(bridge.isPinnedOnTop, forKey: "FlightRunner.PinnedOnTop")
        cardController.applyPlacementLevel(pinnedOnTop: bridge.isPinnedOnTop)
        rebuildMenu()
    }

    @objc private func toggleLockAction() {
        appearance.isLocked.toggle()
        rebuildMenu()
    }

    @objc private func selectThemeAction(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = ThemeMode(rawValue: raw) {
            appearance.themeMode = mode
            rebuildMenu()
        }
    }

    @objc private func resetSizeAction() {
        cardController.resetToDefaultSize()
        cardController.showCard()
        rebuildMenu()
    }

    @objc private func resetPosAction() {
        cardController.resetToTopRight()
        cardController.showCard()
        rebuildMenu()
    }

    @objc private func openAppearanceSettingsAction() {
        onOpenSettings(.appearance)
    }

    @objc private func openSettingsAction() {
        onOpenSettings(.origin)
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}

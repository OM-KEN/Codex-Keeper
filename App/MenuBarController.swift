import AppKit
import SwiftUI
import Combine
import UserNotifications

@MainActor final class MenuBarController: NSObject, NSMenuDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let statusQuotaView = MenuBarQuotaView()
    private let menu = NSMenu()
    private var summaryHost: NSHostingView<MenuSummaryView>?
    private let summaryItem = NSMenuItem()
    private var quotaHost: MenuQuotaHostView?
    private let quotaItem = NSMenuItem()
    private let quotaSeparator = NSMenuItem.separator()
    private var tokenHistoryHost: TokenUsageMenuView?
    private let tokenHistoryItem = NSMenuItem()
    private let tokenHistorySeparator = NSMenuItem.separator()
    private var cancelResumeItem: NSMenuItem?
    private var versionItem: NSMenuItem?
    private var settingsWindow: NSWindow?
    private var aboutWindow: NSWindow?
    private var cliPathWindow: NSWindow?
    private var tasksWindow: NSWindow?
    private var tokenHistoryWindow: NSWindow?
    private var settingsWindowFrame: NSRect?
    private var aboutWindowFrame: NSRect?
    private var cliPathWindowFrame: NSRect?
    private var tasksWindowFrame: NSRect?
    private var tokenHistoryWindowFrame: NSRect?
    private let appState: AppState
    private let updateService = AppUpdateService()
    private var updateScheduled = false
    private var updateChecksEnabled: Bool?
    private var menuIsTracking = false
    private var importantUpdatePromptScheduled = false
    private let importantUpdateWindow = ImportantUpdateWindowController()
    private var notifiedCurrentPing = false
    private var notifiedPingNode: [String: Date] = [:]
    private var executionFailureSeen = false
    private var presentation = MenuPresentation()
    private var cancellables = Set<AnyCancellable>()

    init(state: AppState) { appState = state; super.init() }

    func setup() {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        if let button = statusItem.button { statusQuotaView.attach(to: button) }
        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
        appState.execution.$running.removeDuplicates().sink { [weak self] running in
            guard let self else { return }
            if running { self.notifiedCurrentPing = false }
            // Capture before persisted attempts remove the executing tasks from the available list.
            _ = self.makeSummary(running: running)
        }.store(in: &cancellables)
        appState.execution.$lastFailure.sink { [weak self] _ in
            self?.executionFailureSeen = false
        }.store(in: &cancellables)
        appState.execution.$warning.receive(on: DispatchQueue.main).sink { [weak self] warning in
            guard let self, let warning, self.appState.execution.running,
                  self.appState.execution.activeMode == .keepAlive, !self.notifiedCurrentPing else { return }
            self.notifiedCurrentPing = true
            let content = UNMutableNotificationContent()
            content.title = L10n.text("Codex Keeper 正在确认中")
            content.body = warning
            content.sound = .default
            notifications.add(UNNotificationRequest(identifier: "keeper-ping-wait-" + UUID().uuidString,
                content: content, trigger: nil))
        }.store(in: &cancellables)
        for result in appState.execution.pingResults where result.needsAttention || result.acknowledgedAt != nil {
            notifiedPingNode[result.accountID ?? ""] = result.node
        }
        appState.execution.$lastPingResult.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] result in
            guard let self, let result else { return }
            let identifier = "keeper-ping-result-" + String(result.node.timeIntervalSince1970)
            if result.succeeded || result.acknowledgedAt != nil {
                notifications.removePendingNotificationRequests(withIdentifiers: [identifier])
                notifications.removeDeliveredNotifications(withIdentifiers: [identifier])
                return
            }
            let account = result.accountID ?? ""
            guard result.needsAttention, self.notifiedPingNode[account] != result.node else { return }
            self.notifiedPingNode[account] = result.node
            let content = UNMutableNotificationContent()
            content.title = L10n.text("保活结果")
            content.body = result.message
            notifications.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }.store(in: &cancellables)
        appState.$recoveryReminderTasks.receive(on: DispatchQueue.main).sink { [weak self] tasks in
            self?.sendRecoveryReminders(for: tasks)
        }.store(in: &cancellables)
        Publishers.Merge(appState.objectWillChange, updateService.objectWillChange).sink { [weak self] _ in
            guard let self, !self.updateScheduled else { return }
            self.updateScheduled = true
            RunLoop.main.perform(inModes: [.common]) {
                // Main run loop also delivers updates while NSMenu tracks the pointer.
                MainActor.assumeIsolated {
                    self.updateScheduled = false
                    self.rebuildMenu()
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }.store(in: &cancellables)
        rebuildMenu()
        if CommandLine.arguments.contains("--show-settings") { openKeeperSettings() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if appState.enabled { executionFailureSeen = true }
        rebuildMenu()
    }
    func menuWillOpen(_ menu: NSMenu) {
        menuIsTracking = true
        statusQuotaView.setHighlighted(true)
        if appState.enabled {
            quotaHost?.menuWillOpen(); tokenHistoryHost?.menuWillOpen()
            appState.refresh(source: "menu_open")
        }
    }
    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false
        appState.execution.acknowledgePingResult()
        statusQuotaView.setHighlighted(false); quotaHost?.menuDidClose()
        tokenHistoryHost?.menuDidClose()
        scheduleImportantUpdatePrompt()
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow { settingsWindowFrame = window.frame; settingsWindow = nil }
        else if window === aboutWindow { aboutWindowFrame = window.frame; aboutWindow = nil }
        else if window === cliPathWindow { cliPathWindowFrame = window.frame; cliPathWindow = nil }
        else if window === tasksWindow { tasksWindowFrame = window.frame; tasksWindow = nil }
        else if window === tokenHistoryWindow { tokenHistoryWindowFrame = window.frame; tokenHistoryWindow = nil }
        else { return }
        window.contentView = nil
        for index in window.titlebarAccessoryViewControllers.indices.reversed() { window.removeTitlebarAccessoryViewController(at: index) }
    }
    func shutdown() { tokenHistoryHost?.menuDidClose(); updateService.stop(); appState.tokenHistory.stop(); appState.execution.stopOwnedTasks() }
    func confirmQuit() -> Bool {
        let names = appState.execution.independentTaskNames
        guard !names.isEmpty else { return true }
        let alert = NSAlert(); alert.alertStyle = .informational
        alert.messageText = L10n.format("退出会停止 %d 个任务", names.count)
        alert.informativeText = names.joined(separator: "\n")
        alert.addButton(withTitle: L10n.text("暂不退出"))
        alert.addButton(withTitle: L10n.text("退出并停止任务"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    private func sendRecoveryReminders(for tasks: [BlockedSession]) {
        for task in tasks {
            let key = task.episodeKey
            guard let reminder = appState.claimRecoveryReminder(for: key) else { continue }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                guard self.appState.recoveryReminderIsCurrent(for: key, phase: reminder.phase),
                      settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                    self.appState.finishRecoveryReminder(for: key, phase: reminder.phase, delivered: false)
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = L10n.text("有暂停的任务等你处理")
                content.body = task.displayName + "\n" + reminder.message + "\n" + L10n.text("点击查看任务或调整续跑方式。")
                content.sound = .default
                content.userInfo = ["keeper_action": "recovery-decision"]
                do {
                    try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "keeper-recovery-" + key, content: content, trigger: nil))
                    self.appState.finishRecoveryReminder(for: key, phase: reminder.phase, delivered: true)
                } catch {
                    self.appState.finishRecoveryReminder(for: key, phase: reminder.phase, delivered: false)
                }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.content.userInfo["keeper_action"] as? String == "recovery-decision" {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appState.openRecoveryDecisions { self.openTasks() }
            }
        }
        completionHandler()
    }

    @discardableResult private func row(_ title: String, action: Selector? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = action != nil
        menu.addItem(item)
        return item
    }

    private func rebuildMenu() {
        let enabled = UserDefaults.standard.bool(forKey: "enabled")
        if updateChecksEnabled != enabled {
            let reenabled = updateChecksEnabled == false && enabled
            updateChecksEnabled = enabled
            if enabled { updateService.startAutomaticChecks(checkImmediately: reenabled) } else { updateService.stop() }
        }
        if !enabled { quotaHost?.menuDidClose() }
        let summary = makeSummary()
        let statusText = appState.execution.running ? L10n.text(summary.headline) : summary.statusText
        let action = summary.action.isEmpty ? summary.headline : summary.action
        let statusQuota = enabled ? summary.statusQuota : nil
        statusQuotaView.update(statusQuota, title: enabled ? " " + statusText : "",
            image: NSImage(systemSymbolName: summary.statusSymbol, accessibilityDescription: L10n.text(action)))
        let quotaText = statusQuota.map {
            L10n.format("%@剩余额度", L10n.text($0.name)) + " \(Int(max(0, min(100, $0.remaining)).rounded()))%"
        }
        let statusDescription = "Codex Keeper · " + L10n.text(action) + (summary.isTime ? " · " + summary.statusText : "") +
            (quotaText.map { " · " + $0 } ?? "") + (summary.warning.isEmpty ? "" : " · " + summary.warning)
        statusItem.button?.toolTip = statusDescription
        statusItem.button?.setAccessibilityLabel(statusDescription)
        let view = MenuSummaryView(summary: summary,
            openTasks: { [weak self] in self?.menu.cancelTracking(); self?.openTasks() },
            openHistory: { [weak self] point in
                self?.menu.cancelTracking()
                DispatchQueue.main.async { [weak self] in self?.openTasks(history: point) }
            },
            showError: { [weak self] in self?.menu.cancelTracking(); self?.showExecutionIssue() },
            refresh: { [weak self] in self?.refreshUsage() })
        let host: NSHostingView<MenuSummaryView>
        if let existing = summaryHost {
            host = existing
            host.rootView = view
        } else {
            host = NSHostingView(rootView: view)
            summaryHost = host
            summaryItem.view = host
            menu.addItem(summaryItem)
            menu.addItem(quotaSeparator)
            cancelResumeItem = row(L10n.text("取消下一次自动继续"), action: #selector(useKeepAlive))
            let quotaHost = MenuQuotaHostView(quotas: summary.quotas, accountID: summary.quotaAccountID)
            self.quotaHost = quotaHost
            quotaItem.view = quotaHost
            menu.addItem(quotaItem)
            menu.addItem(tokenHistorySeparator)
            let tokenHost = TokenUsageMenuView(analysis: appState.tokenHistory.analysis)
            tokenHost.openHistory = { [weak self] in
                self?.menu.cancelTracking()
                DispatchQueue.main.async { [weak self] in self?.openTokenHistory() }
            }
            tokenHistoryHost = tokenHost; tokenHistoryItem.view = tokenHost
            menu.addItem(tokenHistoryItem)
            menu.addItem(.separator())
            row(L10n.text("设置…"), action: #selector(openKeeperSettings)).keyEquivalent = ","
            versionItem = row(L10n.format("版本 %@", AppVersion.currentString), action: #selector(openAbout))
            row(L10n.text("退出 Codex Keeper"), action: #selector(quitApp)).keyEquivalent = "q"
        }
        host.layoutSubtreeIfNeeded()
        host.frame.size = NSSize(width: 304, height: host.fittingSize.height)
        cancelResumeItem?.title = L10n.text(appState.nextAction?.needsRecoveryDecision == true ? "选择续跑方式…" : "取消下一次自动继续")
        cancelResumeItem?.isHidden = !enabled || !appState.automaticResumeEnabled || appState.selectedTasks.isEmpty
        cancelResumeItem?.isEnabled = !appState.selectedTasks.allSatisfy { appState.execution.isContentLocked($0, accountID: appState.displayAccountID) }
        quotaHost?.update(quotas: summary.quotas, accountID: summary.quotaAccountID)
        quotaItem.isHidden = summary.quotas.isEmpty
        quotaSeparator.isHidden = summary.quotas.isEmpty && cancelResumeItem?.isHidden != false
        tokenHistoryHost?.update(appState.tokenHistory.analysis)
        tokenHistoryItem.isHidden = !enabled
        tokenHistorySeparator.isHidden = !enabled
        let hasUpdate = updateService.showsMenuUpdateIndicator
        let versionTitle = MenuVersionTextFormatter.string(version: AppVersion.currentString, hasUpdate: hasUpdate)
        versionItem?.title = versionTitle
        versionItem?.attributedTitle = nil
        if hasUpdate, let image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: L10n.text("有新版本"))?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.white, .systemGreen])) {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: -2, width: 13, height: 13)
            let title = NSMutableAttributedString(string: versionTitle + " ", attributes: [.font: NSFont.menuFont(ofSize: 0)])
            title.append(NSAttributedString(attachment: attachment))
            versionItem?.attributedTitle = title
        }
        scheduleImportantUpdatePrompt()
    }

    private func scheduleImportantUpdatePrompt() {
        guard !importantUpdatePromptScheduled, importantUpdateWindow.window?.isVisible != true else { return }
        importantUpdatePromptScheduled = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.importantUpdatePromptScheduled = false
                self.presentImportantUpdateIfPossible()
            }
        }
    }

    private func presentImportantUpdateIfPossible() {
        guard appState.enabled, !menuIsTracking, importantUpdateWindow.window?.isVisible != true, !appState.execution.running,
              NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0.attachedSheet != nil }),
              let release = updateService.claimImportantUpdatePrompt() else { return }
        importantUpdateWindow.show(release)
    }

    private func makeSummary(running: Bool? = nil) -> MenuSummary {
        let defaults = UserDefaults.standard
        let enabled = defaults.bool(forKey: "enabled")
        var summary = presentation.build(plan: appState.nextAction, usage: appState.usage.snapshot,
            schedule: appState.schedule, tasks: appState.selectedTasks, availableTasks: appState.availableTasks,
            choices: appState.choices, enabled: enabled, keepAliveEnabled: appState.keepAliveEnabled, autoResume: defaults.bool(forKey: "autoResume"),
            earlyRecoveryPolicy: defaults.string(forKey: "earlyRecoveryPolicy") ?? "ask",
            confirmations: appState.execution.confirmations,
            usageError: appState.usage.lastError, usageErrorIsTransient: appState.usage.lastErrorIsTransient,
            sessionError: appState.nextAction?.mode == .resume ? appState.sessions.detectionError : nil,
            running: running ?? appState.execution.running, executionMode: appState.execution.activeMode,
            executionFailure: appState.execution.activeMode == .resume || appState.execution.recordingFailure != nil ? nil : appState.execution.visibleFailure,
            executionFailureIsCurrent: !executionFailureSeen || appState.execution.activeMode == nil,
            executionWarning: appState.execution.warning,
            executionNotice: appState.execution.activeMode == .resume || appState.execution.recordingFailure != nil ? nil : appState.execution.visibleNotice,
            refreshing: appState.usage.refreshing, refreshMessage: appState.usage.refreshMessage,
            displayUsage: appState.usage.displaySnapshot, pushHealthy: appState.usage.pushHealthy,
            accountContext: appState.authenticatedAccountID)
        guard enabled else { return summary }
        let recordFailures = [appState.execution.recordingFailure].compactMap { $0 }
        if !recordFailures.isEmpty {
            summary.error = ([summary.error] + recordFailures).filter { !$0.isEmpty }.joined(separator: "\n")
            summary.hasStatusIssue = true
        }
        summary.applyResumeTasks(operations: appState.currentOperations, pending: appState.availableTasks, choices: appState.choices,
            enabled: appState.enabled, autoResume: appState.automaticResumeEnabled)
        if appState.automaticResumeEnabled, appState.pendingStateFailure != nil || appState.sessions.detectionError != nil {
            summary.tasks = [L10n.text("自动继续暂不可用")]; summary.tasksNeedAttention = true
        }
        summary.applyPingHistory(appState.execution.pingResults, accountID: appState.authenticatedAccountID ?? appState.displayAccountID ?? appState.execution.lastPingResult?.accountID)
        summary.applyResumeHistory(appState.visibleOperations, accountID: appState.displayAccountID, confirmations: appState.execution.confirmations)
        return summary
    }

    private func openTokenHistory() {
        if tokenHistoryWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 800),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = L10n.text("Token 用量历史")
            window.contentView = NSHostingView(rootView: TokenUsageHistoryView(history: appState.tokenHistory))
            window.minSize = NSSize(width: 860, height: 720)
            window.isReleasedWhenClosed = false
            if let frame = tokenHistoryWindowFrame { window.setFrame(frame, display: false) } else { window.center() }
            tokenHistoryWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        tokenHistoryWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func showExecutionIssue() {
        if (try? CodexLocator.binary()) == nil {
            openCLIPath()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("Codex Keeper 遇到问题")
        alert.informativeText = L10n.text(makeSummary().error)
        alert.addButton(withTitle: L10n.text("好"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
    private func openCLIPath() {
        if cliPathWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = L10n.text("设置 Codex 路径")
            window.isReleasedWhenClosed = false
            if let frame = cliPathWindowFrame { window.setFrame(frame, display: false) } else { window.center() }
            cliPathWindow = window
        }
        let previousPath = UserDefaults.standard.string(forKey: CodexLocator.fallbackPathKey)
        let host = NSHostingView(rootView: CodexCLIPathView(
            cancel: { [weak self] in self?.cliPathWindow?.close() },
            saved: { [weak self] in
                self?.cliPathWindow?.close()
                // Changed paths already trigger AppState's immediate refresh notification.
                if previousPath == UserDefaults.standard.string(forKey: CodexLocator.fallbackPathKey) {
                    self?.refreshUsage()
                }
            }))
        cliPathWindow?.contentView = host
        cliPathWindow?.setContentSize(host.fittingSize)
        NSApp.activate(ignoringOtherApps: true)
        cliPathWindow?.makeKeyAndOrderFront(nil)
    }
    private func refreshUsage() {
        presentation.requestRefreshFeedback()
        appState.refresh(manual: true, source: "button")
        rebuildMenu()
    }
    @objc private func useKeepAlive() {
        if appState.nextAction?.needsRecoveryDecision == true { openTasks(); return }
        let tasks = appState.selectedTasks
        guard let plan = appState.cancellationPlan else {
            appState.refresh()
            let alert = NSAlert()
            alert.messageText = L10n.text("正在同步")
            alert.informativeText = L10n.text("同步完成后即可确认取消时间。")
            alert.addButton(withTitle: L10n.text("好")); alert.runModal()
            return
        }
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        let full = DateFormatter(); full.dateFormat = L10n.text("M月d日 HH:mm")
        func time(_ date: Date) -> String {
            Calendar.current.isDateInToday(date) ? clock.string(from: date) : full.string(from: date)
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("取消下一次自动继续？")
        if let keepAlive = plan.keepAlive {
            alert.informativeText = L10n.format("关闭当前任务的本轮开关，取消 %@ 的自动继续。额度恢复前可在任务列表重新打开，恢复后关闭的任务会移出列表。Keeper 将在 %@ 按计划保活。", time(plan.resume), time(keepAlive))
        } else {
            alert.informativeText = L10n.format("关闭当前任务的本轮开关，取消 %@ 的自动继续。额度恢复前可在任务列表重新打开，恢复后关闭的任务会移出列表。", time(plan.resume))
        }
        alert.addButton(withTitle: L10n.text("取消自动继续"))
        alert.addButton(withTitle: L10n.text("保留自动继续"))
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { appState.useKeepAlive(for: tasks) }
    }
    @objc private func openTasks() { openTasks(history: nil) }
    private func openTasks(history: MenuTimelinePoint?) {
        if let history, history.kind == .pingRecord || history.kind == .completedKeepAlive {
            let alert = NSAlert()
            alert.messageText = L10n.text("保活记录")
            alert.informativeText = history.timeLabel + "\n" + (history.pingResult?.message ?? L10n.text(history.label))
            alert.addButton(withTitle: L10n.text("好"))
            NSApp.activate(ignoringOtherApps: true); alert.runModal()
            return
        }
        if tasksWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 572, height: 340), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = L10n.text("自动继续任务")
            let progress = NSTitlebarAccessoryViewController()
            progress.layoutAttribute = .right
            progress.view = NSHostingView(rootView: ResumeTasksProgressView(state: appState))
            progress.view.setFrameSize(NSSize(width: 140, height: 28))
            window.addTitlebarAccessoryViewController(progress)
            window.isReleasedWhenClosed = false
            if let frame = tasksWindowFrame { window.setFrame(frame, display: false) } else { window.center() }
            tasksWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        tasksWindow?.contentView = NSHostingView(rootView: ResumeTasksView(state: appState,
            historyIDs: history?.operationIDs, historyAccountID: appState.displayAccountID,
            historyLabel: history.map { $0.timeLabel + " · " + L10n.text($0.label) }))
        if let progress = tasksWindow?.titlebarAccessoryViewControllers.first {
            progress.view = NSHostingView(rootView: ResumeTasksProgressView(state: appState, historyIDs: history?.operationIDs))
            progress.view.setFrameSize(NSSize(width: 140, height: 28))
        }
        tasksWindow?.makeKeyAndOrderFront(nil)
    }
    @objc func openKeeperSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 540), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = L10n.text("Codex Keeper 设置")
            window.contentView = NSHostingView(rootView: SettingsView())
            window.isReleasedWhenClosed = false
            if let frame = settingsWindowFrame { window.setFrame(frame, display: false) } else { window.center() }
            window.collectionBehavior.insert(.moveToActiveSpace)
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
    @objc private func openAbout() {
        if aboutWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 380), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = L10n.text("关于 Codex Keeper")
            window.contentView = NSHostingView(rootView: AboutView(updateService: updateService))
            window.isReleasedWhenClosed = false
            if let frame = aboutWindowFrame { window.setFrame(frame, display: false) } else { window.center() }
            window.collectionBehavior.insert(.moveToActiveSpace)
            aboutWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        aboutWindow?.makeKeyAndOrderFront(nil)
    }
    @objc private func quitApp() { NSApp.terminate(nil) }
}

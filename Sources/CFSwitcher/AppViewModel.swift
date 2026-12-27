import AppKit
import CFSwitcherCore
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppViewModel {
    private(set) var state = PersistedAppState()
    private(set) var liveStatus = LiveStatus()
    var selectedTool: SwitchTargetTool = .cf
    var renamingAccountID: UUID?
    private(set) var isLoggingIn = false
    private(set) var detectedAuthURL: URL?
    private(set) var statusMessage: String?
    private(set) var isErrorStatus = false
    private(set) var loadError: String?
    private(set) var launchStatus = SMAppService.mainApp.status

    private let storage: SecureStorage
    private let coordinator: AccountSwitchCoordinator
    private let cliRunner: CLILoginRunner
    private var operation: Task<Void, Never>?
    private var statusClearTask: Task<Void, Never>?

    init() {
        let storage = SecureStorage()
        self.storage = storage
        coordinator = AccountSwitchCoordinator(storage: storage)
        cliRunner = CLILoginRunner(storage: storage)
        reload()
    }

    var isBusy: Bool { operation != nil }
    var canEdit: Bool { !isBusy && loadError == nil }

    var currentAccounts: [SavedAccount] {
        state.accounts(for: selectedTool)
    }

    var currentActiveID: UUID? {
        state.activeAccountID(for: selectedTool)
    }

    var menuBarTitle: String? {
        guard state.preferences.showNameInMenuBar,
              let id = state.activeCFID ?? state.activeCloudflaredID,
              let account = state.accounts.first(where: { $0.id == id }) else { return nil }
        return account.name.count > 12 ? String(account.name.prefix(12)) + "…" : account.name
    }

    var menuBarIconName: String {
        state.activeCFID != nil || state.activeCloudflaredID != nil ? "cloud.bolt.fill" : "cloud.fill"
    }

    func reload() {
        guard !isBusy else { return }
        do {
            (state, liveStatus) = try coordinator.inspectAndReconcileState(storage.loadState())
            loadError = nil
            if liveStatus.needsAsyncCFVerify {
                operation = Task {
                    defer { operation = nil }
                    do {
                        (state, liveStatus) = try await coordinator.verifyAndSyncLiveCF(in: state)
                    } catch {
                        flash(error.localizedDescription, isError: true)
                    }
                }
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    func switchTo(_ account: SavedAccount) {
        guard currentActiveID != account.id else { return }
        perform {
            _ = try await self.coordinator.switchToAccount(account.id, in: self.state)
        }
    }

    func saveCurrentLive() {
        let tool = selectedTool
        perform {
            _ = try await self.coordinator.importLiveCredential(for: tool, in: self.state)
        }
    }

    func startLoginNewAccount(replacing existingID: UUID? = nil) {
        let tool = selectedTool
        perform(login: true) { [self] in
            let onURL: @Sendable (URL) -> Void = { [weak self] url in
                Task { @MainActor in
                    guard let self, self.isLoggingIn else { return }
                    self.detectedAuthURL = url
                }
            }
            let content: String
            switch tool {
            case .cf:
                content = try await cliRunner.runCFLogin(activateImmediately: false, onAuthURLDetected: onURL)
            case .cloudflared:
                content = try await cliRunner.runCloudflaredLogin(activateImmediately: false, onAuthURLDetected: onURL)
            }
            try Task.checkCancellation()
            _ = try await coordinator.addAccountFromContent(
                tool: tool, content: content, markActive: true, writeToLiveDisk: true,
                replacing: existingID, in: state
            )
        }
    }

    func cancelLogin() {
        guard isLoggingIn else { return }
        operation?.cancel()
    }

    private func perform(login: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard canEdit else { return }
        isLoggingIn = login
        operation = Task {
            do {
                try await action()
            } catch {
                if !Task.isCancelled {
                    flash(error.localizedDescription, isError: true)
                }
            }
            isLoggingIn = false
            detectedAuthURL = nil
            operation = nil
            reload()
        }
    }

    func rename(_ account: SavedAccount, to newName: String) {
        renamingAccountID = nil
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = state.accounts.firstIndex(where: { $0.id == account.id }) else { return }
        updateState { $0.accounts[index].name = trimmed }
    }

    func delete(_ account: SavedAccount) {
        guard canEdit else { return }
        do {
            state = try coordinator.deleteAccount(account.id, in: state)
            reload()
        } catch {
            flash(error.localizedDescription, isError: true)
        }
    }

    func toggleShowNameInMenuBar(_ value: Bool) {
        updateState { $0.preferences.showNameInMenuBar = value }
    }

    private func updateState(_ change: (inout PersistedAppState) -> Void) {
        guard canEdit else { return }
        var updated = state
        change(&updated)
        do {
            try storage.saveState(updated)
            state = updated
        } catch {
            flash(error.localizedDescription, isError: true)
        }
    }

    func refreshLaunchAtLogin() {
        launchStatus = SMAppService.mainApp.status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        refreshLaunchAtLogin()
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            flash("请从 CFSwitcher.app 设置开机自启", isError: true)
            return
        }
        if enabled && launchStatus == .requiresApproval {
            openLoginItems()
            return
        }
        guard enabled != (launchStatus == .enabled) else { return }
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            refreshLaunchAtLogin()
            if launchStatus == .requiresApproval {
                flash("请在系统设置的登录项中允许 CF Switcher")
            }
        } catch {
            refreshLaunchAtLogin()
            if launchStatus == .requiresApproval {
                openLoginItems()
            } else {
                flash("设置开机自启失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flash("已复制")
    }

    func openURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func openConfigFolder() {
        do {
            try storage.ensureDirectories()
            openURL(storage.paths.storageRootURL)
        } catch {
            flash(error.localizedDescription, isError: true)
        }
    }

    func quit() {
        cancelLogin()
        let pending = operation
        Task {
            await pending?.value
            NSApplication.shared.terminate(nil)
        }
    }

    private func flash(_ message: String, isError: Bool = false) {
        statusClearTask?.cancel()
        statusMessage = message
        isErrorStatus = isError
        statusClearTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            statusMessage = nil
        }
    }
}

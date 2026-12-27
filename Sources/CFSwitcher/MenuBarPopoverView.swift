import CFSwitcherCore
import ServiceManagement
import SwiftUI

struct MenuBarPopoverView: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $viewModel.selectedTool) {
                ForEach(SwitchTargetTool.allCases) { tool in
                    Text(tool.title).tag(tool)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            .disabled(viewModel.isLoggingIn)

            Divider().opacity(0.5)

            if viewModel.isLoggingIn {
                loginView
            } else if let error = viewModel.loadError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
            } else {
                accountListView
                    .disabled(!viewModel.canEdit)
            }

            if let msg = viewModel.statusMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(viewModel.isErrorStatus ? .red : .secondary)
                    .lineLimit(3)
                    .help(msg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.04))
            }

            Divider().opacity(0.5)

            bottomBar
        }
        .frame(width: 280)
        .onAppear {
            viewModel.reload()
            viewModel.refreshLaunchAtLogin()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.refreshLaunchAtLogin()
        }
    }

    // MARK: - Account List

    private var accountListView: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if viewModel.currentAccounts.isEmpty {
                    VStack(spacing: 10) {
                        Text("暂无账号")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)

                        if viewModel.liveStatus.hasUnsaved(for: viewModel.selectedTool) {
                            Button("导入本机当前登录") {
                                viewModel.saveCurrentLive()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ForEach(viewModel.currentAccounts) { account in
                        AccountRow(
                            viewModel: viewModel,
                            account: account,
                            isActive: viewModel.currentActiveID == account.id
                        )
                    }
                }
            }
            .padding(8)
        }
        .frame(minHeight: 120, maxHeight: 300)
    }

    // MARK: - Login Progress

    private var loginView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)

            Text("等待浏览器授权…")
                .font(.system(size: 12, weight: .medium))

            HStack(spacing: 8) {
                if let url = viewModel.detectedAuthURL {
                    Button("打开链接") {
                        viewModel.openURL(url)
                    }
                    .controlSize(.small)

                    Button("复制链接") {
                        viewModel.copy(url.absoluteString)
                    }
                    .controlSize(.small)
                }

                Button("取消") {
                    viewModel.cancelLogin()
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    // MARK: - Footer

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.startLoginNewAccount()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("添加账号")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.plain)
            .disabled(!viewModel.canEdit)

            if !viewModel.currentAccounts.isEmpty && viewModel.liveStatus.hasUnsaved(for: viewModel.selectedTool) {
                Button {
                    viewModel.saveCurrentLive()
                } label: {
                    Text("导入当前")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!viewModel.canEdit)
            }

            Spacer()

            if viewModel.isBusy && !viewModel.isLoggingIn {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 20, height: 20)
            } else {
                Button {
                    viewModel.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isBusy)
                .help("刷新账号")
            }

            Menu {
                Toggle(
                    viewModel.launchStatus == .requiresApproval ? "开机自启（待批准）" : "开机自启",
                    isOn: Binding(
                        get: { viewModel.launchStatus == .enabled },
                        set: { viewModel.setLaunchAtLogin($0) }
                    )
                )

                if viewModel.launchStatus == .requiresApproval {
                    Button("在系统设置中批准登录项…") {
                        viewModel.openLoginItems()
                    }
                }

                Toggle(
                    "状态栏显示账号名",
                    isOn: Binding(
                        get: { viewModel.state.preferences.showNameInMenuBar },
                        set: { viewModel.toggleShowNameInMenuBar($0) }
                    )
                )
                .disabled(!viewModel.canEdit)

                Divider()

                Button("打开配置目录") {
                    viewModel.openConfigFolder()
                }

                Divider()

                Button("退出") {
                    viewModel.quit()
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("设置")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct AccountRow: View {
    @Bindable var viewModel: AppViewModel
    let account: SavedAccount
    let isActive: Bool

    @State private var draftName: String = ""
    @State private var isHovered: Bool = false
    @FocusState private var isFocused: Bool

    private var isRenaming: Bool {
        viewModel.renamingAccountID == account.id
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13))
                .foregroundStyle(isActive ? Color.green : Color.secondary.opacity(0.4))

            if isRenaming {
                TextField("名称", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .focused($isFocused)
                    .onSubmit {
                        viewModel.rename(account, to: draftName)
                    }
                    .onExitCommand {
                        viewModel.renamingAccountID = nil
                    }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.name)
                        .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)

                    if let sub = account.subtitle, !sub.isEmpty, sub != account.name {
                        Text(sub)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            rowMenu
                .opacity(isHovered || isRenaming ? 1 : 0.45)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    isActive
                        ? Color.accentColor.opacity(0.12)
                        : (isHovered ? Color.primary.opacity(0.05) : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if !isRenaming {
                viewModel.switchTo(account)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            menuItems
        }
        .onChange(of: isRenaming) { _, renaming in
            if renaming {
                draftName = account.name
                isFocused = true
            }
        }
    }

    private var rowMenu: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private var menuItems: some View {
        Button("重命名") {
            draftName = account.name
            viewModel.renamingAccountID = account.id
        }

        Button("重新登录") {
            viewModel.startLoginNewAccount(replacing: account.id)
        }

        if let accountID = account.accountID {
            Button("复制 Account ID") {
                viewModel.copy(accountID)
            }
        }

        Divider()

        Button("删除", role: .destructive) {
            viewModel.delete(account)
        }
    }
}

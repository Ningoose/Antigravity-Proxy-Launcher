import SwiftUI

struct ClashVergeSettingsView: View {
    @EnvironmentObject private var appState: LauncherAppState
    @State private var isPresentingSetup = false
    @State private var isConfirmingMigration = false
    @State private var isConfirmingResync = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(.blue)
                Text("Clash Verge 多订阅")
                    .font(.headline)
                if appState.isClashVergeBusy {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(action: { appState.refreshClashVerge() }) {
                    ButtonLabel(icon: "arrow.clockwise", text: "刷新")
                }
                .secondaryActionStyle()
                .disabled(appState.isClashVergeBusy)
            }

            if let runtime = appState.clashRuntime {
                runtimeView(runtime)
            } else {
                Text("将多个订阅合并为一个总控配置。日常切换订阅和节点只调用 Mihomo API，不重启 Verge。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                HStack {
                    Button(action: { isPresentingSetup.toggle() }) {
                        ButtonLabel(icon: "plus.rectangle.on.rectangle", text: isPresentingSetup ? "收起设置" : "创建总控配置")
                    }
                    .primaryActionStyle()
                    .disabled(appState.isClashVergeBusy || appState.clashPreview == nil)
                    if appState.clashManifest != nil {
                        Text("总控配置当前未启用，请在 Clash Verge 中启用“Antigravity 总控”")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    }
                }
            }

            if isPresentingSetup, let preview = appState.clashPreview {
                setupView(preview)
            }

            if let status = appState.clashVergeStatusMessage {
                Label(status, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
                    .lineLimit(3)
            }
            if let error = appState.clashVergeErrorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.gray.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.15), lineWidth: 1))
        .onAppear { appState.refreshClashVerge() }
        .alert("确认创建总控配置？", isPresented: $isConfirmingMigration) {
            Button("取消", role: .cancel) {}
            Button("备份、迁移并重启") {
                isPresentingSetup = false
                appState.migrateClashVerge()
            }
        } message: {
            Text("将自动备份现有配置，并正常重启一次 Clash Verge。原主策略组会保留为“原配置”兜底项；若加载失败，将尝试自动恢复。")
        }
        .alert("重新同步并重启一次？", isPresented: $isConfirmingResync) {
            Button("取消", role: .cancel) {}
            Button("重新同步") { appState.resynchronizeClashVerge() }
        } message: {
            Text("远程订阅平时由 Mihomo 自动更新。此操作会重新读取远程订阅的本地备用缓存及 inline 订阅，并备份配置、正常重启一次 Clash Verge。")
        }
    }

    @ViewBuilder
    private func runtimeView(_ runtime: ClashVergeRuntimeSnapshot) -> some View {
        if let subscriptions = appState.clashManifest?.subscriptions {
            settingRow(label: "当前订阅") {
                Picker("", selection: Binding(
                    get: { runtime.selectedSubscription?.id ?? "" },
                    set: { id in
                        if id.isEmpty {
                            appState.selectClashOriginalConfiguration()
                        } else if let subscription = subscriptions.first(where: { $0.id == id }) {
                            appState.selectClashSubscription(subscription)
                        }
                    }
                )) {
                    Text("原配置").tag("")
                    ForEach(subscriptions) { subscription in
                        Text(subscription.name).tag(subscription.id)
                    }
                }
                .labelsHidden()
                .disabled(appState.isClashVergeBusy)
            }
        }

        if let subscription = runtime.selectedSubscription {
            let group = runtime.groups[subscription.groupName]
            settingRow(label: "节点") {
                Picker("", selection: Binding(
                    get: { group?.now ?? "" },
                    set: { name in
                        if let node = group?.nodes.first(where: { $0.name == name }) {
                            appState.selectClashNode(node)
                        }
                    }
                )) {
                    if group?.nodes.isEmpty != false {
                        Text("暂无可用节点").tag("")
                    }
                    ForEach(group?.nodes ?? []) { node in
                        Text(node.delay.map { "\(node.name) · \($0)ms" } ?? node.name).tag(node.name)
                    }
                }
                .labelsHidden()
                .disabled(appState.isClashVergeBusy || group?.nodes.isEmpty != false)
            }
            if let delay = group?.nodes.first(where: { $0.name == group?.now })?.delay {
                Text("当前节点延迟：\(delay)ms")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("当前使用原配置兜底组。选择订阅后即可继续选择对应节点。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }

        HStack(spacing: 8) {
            Text(upstreamText(runtime))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            Button("同步上游端口") { appState.syncClashUpstreamFromRuntime() }
                .secondaryActionStyle()
                .disabled(appState.isClashVergeBusy)
            Button("重新同步") { isConfirmingResync = true }
                .secondaryActionStyle()
                .disabled(appState.isClashVergeBusy)
        }
    }

    private func setupView(_ preview: ClashVergeMigrationPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("选择要合并的订阅")
                .font(.system(size: 12, weight: .semibold))
            ForEach(preview.profiles) { profile in
                Toggle(isOn: Binding(
                    get: { appState.clashSelectedProfileIDs.contains(profile.uid) },
                    set: { selected in
                        if selected {
                            appState.clashSelectedProfileIDs.insert(profile.uid)
                        } else {
                            appState.clashSelectedProfileIDs.remove(profile.uid)
                        }
                    }
                )) {
                    HStack {
                        Text(profile.name)
                        Text(profile.type == "remote" ? "远程" : "本地 · inline")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }

            settingRow(label: "主策略组") {
                Picker("", selection: $appState.clashMainGroupName) {
                    ForEach(preview.mainGroupNames, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
            }
            Text("总控沿用主策略组名称，因此现有规则继续生效。本地订阅会转换成 inline provider，远程订阅由 Mihomo 自动更新。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: { isConfirmingMigration = true }) {
                ButtonLabel(icon: "checkmark.shield", text: "预览确认：迁移并重启一次")
            }
            .primaryActionStyle()
            .disabled(appState.clashSelectedProfileIDs.isEmpty || appState.clashMainGroupName.isEmpty)
        }
        .padding(12)
        .background(Color.blue.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func upstreamText(_ runtime: ClashVergeRuntimeSnapshot) -> String {
        if let port = runtime.mixedPort { return "Mixed 127.0.0.1:\(port)" }
        if let port = runtime.socksPort { return "SOCKS5 127.0.0.1:\(port)" }
        if let port = runtime.httpPort { return "HTTP 127.0.0.1:\(port)" }
        return "未开放本机代理端口"
    }

    private func settingRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            content()
        }
    }
}

import SwiftUI

/// Account list and the two role assignments.
///
/// This screen exists because the two questions the app has to answer sound like
/// one: *whose music do I see* and *whose membership pays for it*. A single
/// "current account" switch cannot express "browse the free account, stream with
/// the member account", so the roles are presented as two separate choices over
/// one list of accounts.
struct OnlineAccountsView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library

    /// The role a login sheet is being opened for, if any.
    @State private var loginRole: OnlineAccountRole?
    @State private var isVerifying = false

    private var session: OnlineSession { online.session }

    var body: some View {
        Form {
            Group {
                contentSection
                playbackSection
                if !session.accounts.isEmpty {
                    accountSection
                }
                footerSection
            }
            // 与其他设置页一致：把每行的 grouped 不透明底卡转成半透明，
            // 否则共享壁纸背景透出来后行内仍是纯黑块
            .pageRow()
        }
        // 与其他设置页共用壁纸/页面背景，否则裸 Form 保留系统 grouped 底色（深色下发黑）
        .pageSurface()
        .navigationTitle("账号与权益")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $loginRole) { role in
            OnlineLoginSheet(role: role)
        }
        .task {
            // Entering this screen is an explicit request to know whether the
            // entitlement account still works, so the throttle is bypassed once.
            await online.verifyPlaybackAccount(force: true)
        }
    }

    // MARK: - 内容账号

    private var contentSection: some View {
        Section {
            if session.accounts.isEmpty {
                Button {
                    loginRole = .content
                } label: {
                    Label("登录账号", systemImage: "person.crop.circle.badge.plus")
                }
            } else {
                ForEach(session.accounts) { account in
                    roleRow(account, role: .content)
                }
            }
        } header: {
            Text("内容账号")
        } footer: {
            Text(
                "歌单、每日推荐、最近播放和「我喜欢的音乐」都来自这个账号；"
                    + "收藏、加入歌单、新建歌单等写入也落在它身上。"
            )
            .font(Ty.caption)
        }
    }

    // MARK: - 权益账号

    private var playbackSection: some View {
        Section {
            roleRow(nil, role: .playback)
            ForEach(session.accounts) { account in
                roleRow(account, role: .playback)
            }

            if let playback = session.playbackAccount,
               playback.slot != session.contentAccount?.slot,
               !playback.isMemberEntitled {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playback.credential == .expired ? "登录已失效" : "会员已过期")
                            .font(Ty.rowSubtitle)
                        Text("播放会回退到内容账号的权限，会员歌曲只能试听。")
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                Button(isVerifying ? "正在检查…" : "重新检查会员状态") {
                    isVerifying = true
                    Task { @MainActor in
                        await online.verifyPlaybackAccount(force: true)
                        isVerifying = false
                    }
                }
                .disabled(isVerifying)
            }
        } header: {
            Text("播放权益账号")
        } footer: {
            Text(
                "播放时优先用这个账号的会员权限取流，但不会读取它的推荐和歌单。"
                    + "选择「跟随内容账号」时，行为和只有一个账号时一样。"
            )
            .font(Ty.caption)
        }
    }

    /// One selectable role row.
    ///
    /// `account == nil` is only meaningful for `.playback`, where it means
    /// "follow the content account". That state is not stored as a separate
    /// flag: the session represents it as "the playback slot is the content
    /// slot", and a cleared slot reads the same way, so both are shown as this
    /// one option.
    private func roleRow(_ account: OnlineAccount?, role: OnlineAccountRole) -> some View {
        let followsContent = session.playbackAccountSlot == nil
            || session.playbackAccountSlot == session.contentAccountSlot

        let isSelected: Bool
        switch (role, account) {
        case (.content, .some(let account)):
            isSelected = account.slot == session.contentAccountSlot
        case (.content, .none):
            isSelected = false
        case (.playback, .none):
            isSelected = followsContent
        case (.playback, .some(let account)):
            isSelected = !followsContent && account.slot == session.playbackAccountSlot
        }

        return Button {
            online.setAccount(account, for: role)
        } label: {
            HStack(spacing: Sp.m) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account?.displayName ?? "跟随内容账号（不共享）")
                        .font(Ty.rowSubtitle)
                        .foregroundStyle(.primary)
                    Text(subtitle(for: account, role: role))
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: Sp.s)
                if let account {
                    VipBadge(level: account.vipLevel)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func subtitle(for account: OnlineAccount?, role: OnlineAccountRole) -> String {
        guard let account else { return "只用内容账号自己的权限" }
        if role == .playback, !account.isMemberEntitled {
            return account.credential == .expired ? "登录已失效 · 不可用于取流" : "非会员 · 共享无效果"
        }
        return account.membershipSummary
    }

    // MARK: - 账号管理

    private var accountSection: some View {
        Section {
            Button {
                loginRole = .content
            } label: {
                Label("添加内容账号", systemImage: "person.crop.circle.badge.plus")
            }
            Button {
                loginRole = .playback
            } label: {
                Label("添加会员账号", systemImage: "crown")
            }

            ForEach(session.accounts) { account in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.displayName)
                            .font(Ty.rowSubtitle)
                        Text("uid \(account.userID) · \(roles(of: account))")
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Sp.s)
                    Button("重新登录") {
                        // Re-login is the same call as adding: the session
                        // deduplicates by uid, keeps the existing role, and only
                        // claims a role that is free — so this cannot move an
                        // account from one role to the other by accident.
                        loginRole = account.slot == session.contentAccountSlot ? .content : .playback
                    }
                    .buttonStyle(.borderless)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        remove(account)
                    } label: {
                        Label("移除", systemImage: "trash")
                    }
                }
            }

            Button(role: .destructive) {
                Task { @MainActor in await online.signOutAllAccounts() }
            } label: {
                Label("退出所有账号", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } header: {
            Text("账号")
        } footer: {
            Text(
                "账号凭证保存在本机钥匙串，不会同步到其他设备。"
                    + "重新登录同一个账号会覆盖它的凭证，不会重复添加。"
            )
            .font(Ty.caption)
        }
    }

    private func roles(of account: OnlineAccount) -> String {
        var names: [String] = []
        if account.slot == session.contentAccountSlot { names.append("内容") }
        if account.slot == session.playbackAccountSlot { names.append("权益") }
        return names.isEmpty ? "未使用" : names.joined(separator: " · ")
    }

    private func remove(_ account: OnlineAccount) {
        online.removeAccount(account)
        library.notify("已移除账号「\(account.displayName)」")
    }

    // MARK: - 状态

    private var footerSection: some View {
        Section("状态") {
            LabeledContent("内容账号") {
                Text(session.contentAccount?.displayName ?? "未登录")
            }
            LabeledContent("取流身份") {
                Text(playbackSummary)
            }
            if let warning = online.entitlementWarning {
                Text(warning)
                    .font(Ty.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var playbackSummary: String {
        guard let playback = session.playbackAccount else { return "未登录" }
        if playback.slot == session.contentAccount?.slot {
            return "内容账号自己"
        }
        guard playback.isMemberEntitled else { return "回退到内容账号" }
        return "\(playback.displayName) 的会员"
    }
}

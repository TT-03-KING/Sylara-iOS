import SwiftUI

/// The 我的 tab: the signed-in account's homepage, with Settings behind the
/// gear in the top-right corner.
///
/// Settings used to be its own tab, which pushed the bar to six items and made
/// iOS collapse everything into "更多". Moving the profile out of Settings and
/// Settings behind this page keeps five tabs and matches where people look for
/// their account.
struct ProfileTabView: View {
    @Environment(OnlineMusicService.self) private var online

    var body: some View {
        Group {
            if let account = online.contentAccount, account.userID > 0 {
                OnlineProfileView(userID: account.userID, isSelf: true)
            } else {
                signedOutState
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("设置")
            }
        }
    }

    private var signedOutState: some View {
        EmptyStateView(
            icon: "person.crop.circle.badge.questionmark",
            title: "还没有登录",
            message: "到「在线」页登录网易云账号，就能在这里看到个人主页、关注与私信。"
        )
        .background { PageBackgroundLayer() }
        .navigationTitle("我的")
        .navigationBarTitleDisplayMode(.inline)
    }
}

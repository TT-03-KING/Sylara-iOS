import SwiftUI

/// The LAN sync screen: enable, pair a device for the first time, manage
/// trusted devices.
///
/// The model mirrors the product decision: a first sync is always manual
/// (tapping a device in the list *is* the trust grant); afterwards both sides
/// exchange collections automatically whenever they are on the same network.
struct LANSyncView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LANSyncService.self) private var lanSync

    var body: some View {
        Form {
            Section {
                Toggle("开启局域网同步", isOn: Binding(
                    get: { settings.lanSyncEnabled },
                    set: { enabled in
                        settings.lanSyncEnabled = enabled
                        if enabled { lanSync.start() } else { lanSync.stop() }
                    }
                ))
            } footer: {
                Text("在同一个 Wi-Fi 下，已配对的设备会自动互相同步喜爱和歌单。首次同步需要手动配对。")
            }
            .pageRow()

            Section {
                ForEach(lanSync.peers) { peer in
                    peerRow(peer)
                }
                if lanSync.peers.isEmpty {
                    Text("正在搜索附近设备…确保对方也开启了局域网同步。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("附近设备")
            }

            if !lanSync.trustedKeys.isEmpty {
                Section {
                    ForEach(sortedTrustedKeys, id: \.self) { key in
                        HStack {
                            Label(
                                peerName(for: key),
                                systemImage: "checkmark.shield"
                            )
                            .foregroundStyle(.primary)
                            Spacer()
                            Button("移除", role: .destructive) {
                                lanSync.forgetPeer(key: key)
                            }
                            .font(.footnote)
                        }
                    }
                } header: {
                    Text("已信任设备")
                } footer: {
                    Text("移除后，这台设备不再自动同步，需要重新手动配对。")
                }
            }

            if let message = lanSync.lastMessage {
                Section {
                    Label(message, systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("局域网同步")
        .navigationBarTitleDisplayMode(.inline)
        .pageSurface()
        .onAppear {
            if settings.lanSyncEnabled { lanSync.start() }
        }
        .onDisappear {
            // Leaving the screen stops advertising; auto sync resumes the next
            // time the screen is opened. Continuous background advertising is
            // more battery than the feature is worth.
            lanSync.stop()
        }
    }

    private var sortedTrustedKeys: [String] {
        lanSync.trustedKeys.sorted()
    }

    private func peerName(for key: String) -> String {
        lanSync.peers.first(where: { $0.key == key })?.name ?? "设备 \(key.suffix(4))"
    }

    @ViewBuilder
    private func peerRow(_ peer: LANSyncService.Peer) -> some View {
        HStack(spacing: Sp.s) {
            Image(systemName: peer.isTrusted ? "checkmark.shield.fill" : "iphone")
                // Both branches must be the same concrete style type: `.green`
                // is a Color while `.secondary` is a hierarchical style, and a
                // ternary mixing them does not compile.
                .foregroundStyle(peer.isTrusted ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                    .font(.body)
                Text(peer.isTrusted ? "已信任 · 自动同步" : "未配对")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !peer.isTrusted {
                Button("配对") {
                    lanSync.pair(with: peer.key)
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

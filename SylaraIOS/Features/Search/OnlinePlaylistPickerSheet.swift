import SwiftUI

/// Picks which of the account's own playlists a track should be added to.
///
/// Only playlists the account can actually write to are listed: a collected
/// playlist belongs to someone else, and 我喜欢的音乐 has its own route (the
/// like call) rather than accepting track inserts. Offering either here would
/// produce a request that fails after the user has already committed to it.
struct OnlinePlaylistPickerSheet: View {
    /// 一批歌。单首只是长度为 1 的批次——多选加入和单首加入走同一个选择器。
    let tracks: [OnlineTrack]

    @Environment(\.dismiss) private var dismiss
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library

    @State private var isWorking = false
    /// Shown inline rather than in an alert: this screen already owns one alert
    /// (the name prompt), and a second on the same view cancels the first.
    @State private var errorMessage: String?
    @State private var showsCreate = false
    @State private var newName = ""

    private var writablePlaylists: [NeteasePlaylist] {
        online.myPlaylists.filter(\.supportsTrackEditing)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        newName = ""
                        showsCreate = true
                    } label: {
                        Label("新建歌单", systemImage: "plus.circle")
                    }
                    .disabled(isWorking)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(Ty.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    if writablePlaylists.isEmpty {
                        EmptyStateView(
                            icon: "text.badge.plus",
                            title: "还没有可用的歌单",
                            message: "新建一个歌单，就能把这首歌收进去了。",
                            compact: true
                        )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(writablePlaylists) { playlist in
                            let alreadyThere = alreadyContains(playlist)
                            Button {
                                guard !alreadyThere else { return }
                                add(to: playlist)
                            } label: {
                                HStack(spacing: Sp.m) {
                                    RemoteArtwork(url: playlist.coverURL, side: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.displayName)
                                            .font(Ty.rowTitle)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(alreadyThere ? "已在其中" : "\(playlist.trackCount) 首")
                                            .font(Ty.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    if alreadyThere {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            // Knowable only for playlists already opened this
                            // session; the rows are cached from the detail
                            // screen and patched by `addToPlaylist`.
                            .disabled(isWorking || alreadyThere)
                        }
                    }
                } header: {
                    Text("我的歌单")
                }
            }
            .listStyle(.plain)
            .navigationTitle("加入歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .overlay {
                if isWorking {
                    ProgressView()
                        .padding(Sp.l)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.card))
                }
            }
            // A new playlist is created and then filled in one step: making the
            // user create it, come back, and pick it again is two round trips
            // for one intention.
            .alert("新建歌单", isPresented: $showsCreate) {
                TextField("歌单名称", text: $newName)
                Button("取消", role: .cancel) { newName = "" }
                Button("创建并加入") { createAndAdd() }
            } message: {
                Text("歌单会建在你的网易云账号里，并立即加入这首歌。")
            }
        }
    }

    private func report(_ error: Error, title: String) {
        errorMessage = "\(title)：\(error.localizedDescription)"
        AppLog.log("\(title): \(error.localizedDescription)")
    }

    /// True when the cached contents of this playlist already hold every track
    /// being added. Unknown playlists answer false, so they stay tappable.
    private func alreadyContains(_ playlist: NeteasePlaylist) -> Bool {
        guard let ids = online.cachedTrackIDs(in: playlist.id) else { return false }
        return tracks.allSatisfy { ids.contains($0.externalID) }
    }

    private func add(to playlist: NeteasePlaylist) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            defer { isWorking = false }
            do {
                try await online.addToPlaylist(playlist, tracks: tracks)
                library.notify("已加入《\(playlist.displayName)》\(tracks.count) 首")
                dismiss()
            } catch {
                report(error, title: "加入歌单失败")
            }
        }
    }

    private func createAndAdd() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            defer { isWorking = false }
            do {
                let created = try await online.createPlaylist(named: name)
                try await online.addToPlaylist(created, tracks: tracks)
                library.notify("已新建《\(created.displayName)》并加入 \(tracks.count) 首")
                dismiss()
            } catch {
                report(error, title: "加入歌单失败")
            }
        }
    }
}

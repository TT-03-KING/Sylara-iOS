import Foundation
import Observation
import UIKit
import WebKit

/// The signed-in accounts of the online source, and which of them is used for
/// what.
///
/// This type used to hold exactly one cookie string, because one account meant
/// one identity. Supporting the setup this exists for — *browse as the free
/// account, stream with the member account* — needs two answers instead of one:
///
/// * `contentAccount` — whose playlists, daily picks, likes and recent plays
///   are read, and whose account every write lands on.
/// * `playbackAccount` — whose cookie resolves a stream URL, and nothing else.
///
/// Both point into `accounts` by local slot id, so one account can hold both
/// roles (the ordinary case) and the roles can be changed without re-logging in.
/// Cookies stay in the keychain, one entry per slot.
@MainActor
@Observable
final class OnlineSession {
    /// Account metadata plus role pointers. Non-secret, and small.
    private static var storageKey: String { SettingKey.onlineAccounts.rawValue }
    /// The pre-multi-account keychain entry, migrated on first launch.
    private static let legacyCookieAccount = "online.session.cookie"

    private(set) var accounts: [OnlineAccount] = []
    private(set) var contentAccountSlot: UUID?
    private(set) var playbackAccountSlot: UUID?

    /// Bumped whenever the identity layout changes. The service uses it to throw
    /// away caches that were produced by the previous layout — a playlist list
    /// fetched as account A is not account B's list, even for the same id.
    private(set) var identityEpoch = 0

    /// Slots whose cookie is known to be rejected, with the moment the skip
    /// expires.
    ///
    /// In memory only: a relaunch is exactly the moment the user may have fixed
    /// the login elsewhere, and persisting a penalty across launches would keep
    /// the member account out of rotation long after it started working again.
    @ObservationIgnored private var skipUntil: [UUID: Date] = [:]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
        migrateLegacyCookieIfNeeded()
    }

    // MARK: - 读取

    var contentAccount: OnlineAccount? {
        guard let slot = contentAccountSlot else { return nil }
        return accounts.first { $0.slot == slot }
    }

    var playbackAccount: OnlineAccount? {
        guard let slot = playbackAccountSlot else { return nil }
        return accounts.first { $0.slot == slot }
    }

    /// Kept as the single "is there an account at all" question, meaning the
    /// content account: everything that needs a login to *browse* hangs off it.
    var isLoggedIn: Bool { contentAccount != nil }

    /// The content account's cookie. Empty when signed out.
    var contentCookie: String {
        guard let slot = contentAccountSlot else { return "" }
        return cookie(for: slot)
    }

    /// The playback account's cookie, or empty when none is designated.
    var playbackCookie: String {
        guard let slot = playbackAccountSlot else { return "" }
        return cookie(for: slot)
    }

    /// True when playback is actually borrowing a *different* account's rights.
    /// The UI shows the "权益共享" state only in this case.
    var isSharingEntitlement: Bool {
        guard let playback = playbackAccountSlot, let content = contentAccountSlot else {
            return false
        }
        return playback != content && (playbackAccount?.isMemberEntitled ?? false)
    }

    /// The most capable membership among the signed-in accounts.
    ///
    /// Separate from `contentAccount.vipLevel` on purpose: the badge answers
    /// "can this app play a members-only song right now", and that is decided by
    /// whichever account streams — with a free account supplying the shelves,
    /// the content account's tier would read "非会员" while every song played in
    /// full. Expired memberships are excluded, so a lapsed SVIP does not keep a
    /// gold badge alive.
    var bestEntitlement: NeteaseVipLevel {
        accounts
            .filter(\.isMemberEntitled)
            .map(\.vipLevel)
            .max { $0.rank < $1.rank } ?? .none
    }

    /// Every signed-in account, cookies included, for a settings export.
    ///
    /// All of them rather than just the content account: the point of a backup
    /// is to get the *setup* back — "listen with this one, stream with that
    /// one" is part of the setup, and restoring only half of it would leave the
    /// user wondering why every member-only song previews again.
    func portableAccounts() -> [PortableOnlineAccount] {
        accounts.compactMap { account in
            let value = cookie(for: account.slot)
            guard !value.isEmpty else { return nil }
            return PortableOnlineAccount(
                cookie: value,
                nickname: account.nickname,
                userID: account.userID,
                vipLevel: account.vipLevel.rawValue,
                vipExpireTime: account.vipExpiresAt,
                isContent: account.slot == contentAccountSlot,
                isPlayback: account.slot == playbackAccountSlot
            )
        }
    }

    func account(slot: UUID) -> OnlineAccount? {
        accounts.first { $0.slot == slot }
    }

    func cookie(for slot: UUID) -> String {
        KeychainStore.string(for: Self.cookieKey(slot)) ?? ""
    }

    /// Whether a slot may still be used for streaming.
    ///
    /// An account marked expired is skipped until it is added again — that is
    /// what stops a dead member cookie from costing one rejected request per
    /// song. The window keeps it cheap to recover too.
    func isUsableForPlayback(_ slot: UUID) -> Bool {
        if let until = skipUntil[slot], until > Date() { return false }
        return !cookie(for: slot).isEmpty
    }

    // MARK: - 写入

    /// Adds a cookie and its resolved profile, or updates the existing record
    /// for the same provider account.
    ///
    /// Deduplicating by `userID` matters on two paths: logging into an account
    /// that is already in the list, and the migration of the old single-cookie
    /// record, which starts life with `userID == 0` and only learns its id when
    /// the first profile request lands.
    @discardableResult
    func register(
        cookie: String,
        profile: NeteaseAccountProfile,
        role: OnlineAccountRole
    ) -> OnlineAccount? {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let uid = profile.account.userID
        let existing = accounts.first { $0.userID > 0 && $0.userID == uid }

        var record: OnlineAccount
        if let existing {
            var updated = existing
            updated.nickname = profile.account.nickname
            updated.avatarURLString = profile.account.avatarURL?.absoluteString
            updated.vipLevel = profile.account.vipLevel
            updated.vipExpiresAt = profile.expiresAt
            updated.credential = .valid
            updated.lastVerifiedAt = Date()
            record = updated
            replace(record)
            AppLog.log("Online account re-authenticated: uid \(uid)")
        } else {
            record = OnlineAccount(
                slot: UUID(),
                userID: uid,
                nickname: profile.account.nickname,
                avatarURLString: profile.account.avatarURL?.absoluteString,
                vipLevel: profile.account.vipLevel,
                vipExpiresAt: profile.expiresAt,
                credential: .valid,
                lastVerifiedAt: Date(),
                addedAt: Date()
            )
            accounts.append(record)
            AppLog.log(
                "Online account added: uid \(uid), vip=\(profile.account.vipLevel.rawValue), "
                    + "expires=\(profile.expiresAt.map { "\($0)" } ?? "nil")"
            )
        }

        KeychainStore.set(trimmed, for: Self.cookieKey(record.slot))
        skipUntil[record.slot] = nil

        // A role the user just picked is honoured. Re-authenticating an existing
        // account is different: it must not steal a role that already belongs to
        // another account (that is how "refresh the member login" would silently
        // move the content account). It only claims a role that is free, which
        // is what happens when a second account is added for the other purpose.
        switch role {
        case .content:
            if contentAccountSlot == nil || contentAccountSlot == record.slot {
                contentAccountSlot = record.slot
            }
        case .playback:
            // Claiming the streaming role is allowed while nobody is streaming
            // through a separate account yet — that is the "add the member
            // account" flow, and it is the whole point of pressing that button.
            // Once sharing is running, a re-login of the same account keeps it
            // and a different account does not silently take it over.
            let alreadySharing = playbackAccountSlot != nil
                && playbackAccountSlot != contentAccountSlot
            if !alreadySharing || playbackAccountSlot == record.slot {
                playbackAccountSlot = record.slot
            }
        }
        normalizeRoles(preferred: record.slot)
        persist()
        identityEpoch += 1
        return record
    }

    /// Fills in the profile of a record that was created without one — the
    /// migrated legacy cookie, or an import.
    func updateProfile(slot: UUID, profile: NeteaseAccountProfile) {
        guard let index = accounts.firstIndex(where: { $0.slot == slot }) else { return }
        accounts[index].userID = profile.account.userID
        accounts[index].nickname = profile.account.nickname
        accounts[index].avatarURLString = profile.account.avatarURL?.absoluteString
        accounts[index].vipLevel = profile.account.vipLevel
        accounts[index].vipExpiresAt = profile.expiresAt
        accounts[index].credential = .valid
        accounts[index].lastVerifiedAt = Date()
        skipUntil[slot] = nil
        // Two records may now share a uid (legacy record + a fresh login of the
        // same account). Keep the one the roles point at.
        collapseDuplicateUIDs(keeping: slot)
        persist()
    }

    func setContentAccount(_ slot: UUID?) {
        // If playback was following the old content account, it keeps following
        // the new one. Otherwise switching which account you browse with would
        // silently promote the previous account into an entitlement donor.
        let wasFollowing = playbackAccountSlot == contentAccountSlot
        contentAccountSlot = slot
        if wasFollowing {
            playbackAccountSlot = slot
        }
        normalizeRoles(preferred: slot)
        persist()
        identityEpoch += 1
    }

    func setPlaybackAccount(_ slot: UUID?) {
        // `nil` means "follow the content account", which is stored as *being*
        // the content account. One representation, so the two states cannot
        // drift apart (a nil pointer and a pointer that happens to equal the
        // content slot would otherwise both mean "not sharing", and code that
        // compared them directly would disagree with code that did not).
        playbackAccountSlot = slot ?? contentAccountSlot
        persist()
        identityEpoch += 1
    }

    func markExpired(_ slot: UUID) {
        guard let index = accounts.firstIndex(where: { $0.slot == slot }) else { return }
        accounts[index].credential = .expired
        // Ten minutes: long enough that a queue of songs does not hammer a dead
        // cookie, short enough that a login performed on another device starts
        // working again in the same session.
        skipUntil[slot] = Date().addingTimeInterval(600)
        persist()
        AppLog.log("Online account marked expired: \(accounts[index].displayName)")
    }

    func markValid(_ slot: UUID) {
        guard let index = accounts.firstIndex(where: { $0.slot == slot }) else { return }
        accounts[index].credential = .valid
        accounts[index].lastVerifiedAt = Date()
        skipUntil[slot] = nil
        persist()
    }

    /// Removes an account and repairs the role pointers.
    ///
    /// The pointers are repaired rather than cleared wholesale: removing the
    /// member account must not sign the user out of the content account, and
    /// removing the content account must not silently take the stream privilege
    /// with it.
    func remove(_ slot: UUID) {
        KeychainStore.remove(Self.cookieKey(slot))
        skipUntil[slot] = nil
        accounts.removeAll { $0.slot == slot }

        if contentAccountSlot == slot {
            contentAccountSlot = accounts.first?.slot
        }
        if playbackAccountSlot == slot {
            // Fall back to another member account if there is one; otherwise
            // playback goes back to following the content account.
            playbackAccountSlot = accounts
                .first { $0.isMemberEntitled && $0.slot != contentAccountSlot }?
                .slot
        }
        normalizeRoles(preferred: contentAccountSlot)
        persist()
        identityEpoch += 1
        AppLog.log("Online account removed; accounts=\(accounts.count)")
    }

    /// Signs every account out and clears the login web view's storage.
    ///
    /// Both halves matter: leaving the web data store in place means the next
    /// time the login sheet opens, the site is still signed in and the sheet
    /// closes instantly — which reads as "the logout did not work".
    func signOutAll() async {
        for account in accounts {
            KeychainStore.remove(Self.cookieKey(account.slot))
        }
        accounts = []
        contentAccountSlot = nil
        playbackAccountSlot = nil
        skipUntil = [:]
        persist()
        identityEpoch += 1
        await Self.clearWebData()
        AppLog.log("Online session signed out")
    }

    // MARK: - 角色不变式

    /// Keeps the two pointers coherent after any mutation.
    ///
    /// Invariants, in order of priority:
    /// 1. A pointer never refers to a removed account.
    /// 2. If an account exists, something is the content account — browsing with
    ///    no account is a different state (anonymous) and should not be reached
    ///    while accounts are present.
    /// 3. Sharing is never switched on behind the user's back: the playback
    ///    pointer only moves to a *different* account when the user picks one.
    ///    Auto-assigning the first member here would make "不共享" impossible to
    ///    express, because any later mutation would silently undo it.
    /// 4. While accounts exist, the playback pointer is never empty — "not
    ///    sharing" is expressed as pointing at the content account.
    private func normalizeRoles(preferred: UUID?) {
        if let slot = contentAccountSlot, !accounts.contains(where: { $0.slot == slot }) {
            contentAccountSlot = nil
        }
        if let slot = playbackAccountSlot, !accounts.contains(where: { $0.slot == slot }) {
            playbackAccountSlot = nil
        }
        if contentAccountSlot == nil {
            contentAccountSlot = preferred.flatMap { slot in
                accounts.first { $0.slot == slot }?.slot
            } ?? accounts.first?.slot
        }
        // Invariant 4: while accounts exist, the playback pointer is never
        // empty — "not sharing" is expressed as pointing at the content account.
        if playbackAccountSlot == nil {
            playbackAccountSlot = contentAccountSlot
        }
    }

    // MARK: - 持久化

    private struct Persisted: Codable {
        var accounts: [OnlineAccount]
        var contentAccountSlot: UUID?
        var playbackAccountSlot: UUID?
    }

    private func load() {
        guard let data = defaults.data(forKey: Self.storageKey),
              let stored = try? JSONDecoder().decode(Persisted.self, from: data) else {
            return
        }
        accounts = stored.accounts
        contentAccountSlot = stored.contentAccountSlot
        playbackAccountSlot = stored.playbackAccountSlot
        normalizeRoles(preferred: contentAccountSlot)
        for account in accounts where !cookie(for: account.slot).isEmpty {
            AppLog.log("Online account restored: \(account.displayName)")
        }
    }

    private func persist() {
        let stored = Persisted(
            accounts: accounts,
            contentAccountSlot: contentAccountSlot,
            playbackAccountSlot: playbackAccountSlot
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Turns the single pre-multi-account cookie into an account record.
    ///
    /// The uid is unknown until a profile request succeeds, so the record starts
    /// with `userID == 0` and is filled in by the first `refreshAccount`. The
    /// user sees no difference: they are still signed in, with the same shelves.
    private func migrateLegacyCookieIfNeeded() {
        guard accounts.isEmpty,
              let legacy = KeychainStore.string(for: Self.legacyCookieAccount),
              !legacy.isEmpty else {
            return
        }
        let record = OnlineAccount(
            slot: UUID(),
            userID: 0,
            nickname: "",
            avatarURLString: nil,
            vipLevel: .none,
            vipExpiresAt: nil,
            credential: .unknown,
            lastVerifiedAt: nil,
            addedAt: Date()
        )
        accounts = [record]
        contentAccountSlot = record.slot
        playbackAccountSlot = record.slot
        KeychainStore.set(legacy, for: Self.cookieKey(record.slot))
        KeychainStore.remove(Self.legacyCookieAccount)
        persist()
        AppLog.log("Migrated the single-account cookie into the account list")
    }

    private func replace(_ record: OnlineAccount) {
        guard let index = accounts.firstIndex(where: { $0.slot == record.slot }) else {
            accounts.append(record)
            return
        }
        accounts[index] = record
    }

    /// Merges records that describe the same provider account, keeping `slot`.
    private func collapseDuplicateUIDs(keeping slot: UUID) {
        guard let keeper = accounts.first(where: { $0.slot == slot }), keeper.userID > 0 else {
            return
        }
        let duplicates = accounts.filter { $0.userID == keeper.userID && $0.slot != slot }
        guard !duplicates.isEmpty else { return }
        for duplicate in duplicates {
            // A duplicate that holds a role keeps it: the role is what the user
            // chose, and it must survive the merge.
            if contentAccountSlot == duplicate.slot { contentAccountSlot = slot }
            if playbackAccountSlot == duplicate.slot { playbackAccountSlot = slot }
            KeychainStore.remove(Self.cookieKey(duplicate.slot))
            accounts.removeAll { $0.slot == duplicate.slot }
            AppLog.log("Merged duplicate online account uid \(keeper.userID)")
        }
        persist()
    }

    private static func cookieKey(_ slot: UUID) -> String {
        "account.\(slot.uuidString).cookie"
    }

    private static func clearWebData() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }
}

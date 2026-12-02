import Foundation
import MultipeerConnectivity
import UIKit
import Observation

/// LAN sync over MultipeerConnectivity.
///
/// Content is exactly what the manual file transfer carries — `LibraryTransferEnvelope`
/// (favorites + playlists, metadata only). Trust model, per the product decision:
///
/// 1. Two devices discover each other only while sync is enabled.
/// 2. A **first** sync is manual: the user taps the peer in the pairing list,
///    both sides exchange their collections, and each side records the other's
///    stable key. That act *is* the trust grant.
/// 3. Afterwards, whenever a trusted peer shows up on the same network, both
///    sides exchange collections automatically and silently (the merge itself
///    is idempotent: favorites union, playlists merged by name).
///
/// The stable key is a random UUID minted once per install — device names lie
/// ("iPhone" twice), keys do not. A peer whose key is unknown never receives
/// automatic invites, and its automatic offers are ignored until the user
/// pairs manually.
@MainActor
@Observable
final class LANSyncService: NSObject {
    /// One discovered peer as the UI shows it.
    struct Peer: Identifiable, Equatable {
        let key: String
        let name: String
        let isTrusted: Bool
        let isConnected: Bool

        var id: String { key }
    }

    private(set) var peers: [Peer] = []
    private(set) var status: Status = .idle
    private(set) var lastMessage: String?

    enum Status: Equatable {
        case idle
        case waitingForPairing
        case syncing(with: String)
        case failed(String)
    }

    @ObservationIgnored private var advertiser: MCNearbyServiceAdvertiser?
    @ObservationIgnored private var browser: MCNearbyServiceBrowser?
    @ObservationIgnored private var session: MCSession?
    @ObservationIgnored private let defaults: UserDefaults
    /// Set once the service is wired so received data can be imported.
    @ObservationIgnored var importCollections: ((Data) -> Void)?
    @ObservationIgnored var exportCollections: (() throws -> Data)?

    static let serviceType = "sylara-sync"

    private var selfKey: String {
        if let existing = defaults.string(forKey: SettingKey.lanSyncSelfKey.rawValue) {
            return existing
        }
        let minted = UUID().uuidString
        defaults.set(minted, forKey: SettingKey.lanSyncSelfKey.rawValue)
        return minted
    }

    /// Keys of devices that completed a first manual sync with this one.
    private(set) var trustedKeys: Set<String>
    /// Set while a manual pairing invite is in flight. An unknown peer's
    /// invitation is accepted only when it matches this key — that is how the
    /// user's tap ("I want to pair with this device") reaches the delegate,
    /// which otherwise cannot tell a tap from an ambient offer.
    @ObservationIgnored private var pendingPairKey: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.trustedKeys = Set(defaults.stringArray(forKey: SettingKey.lanSyncTrustedPeers.rawValue) ?? [])
        super.init()
    }

    // MARK: - 生命周期

    func start() {
        guard session == nil else { return }
        let peerID = MCPeerID(displayName: "\(selfKey)|\(peerDisplayName)")
        let session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        self.session = session

        let info = ["key": selfKey]
        let advertiser = MCNearbyServiceAdvertiser(peer: peerID, discoveryInfo: info, serviceType: Self.serviceType)
        advertiser.delegate = self
        advertiser.startAdvertisingPeer()

        let browser = MCNearbyServiceBrowser(peer: peerID, serviceType: Self.serviceType)
        browser.delegate = self
        browser.startBrowsingForPeers()

        self.advertiser = advertiser
        self.browser = browser
        status = .waitingForPairing
        AppLog.log("LAN sync started as \(peerDisplayName)")
    }

    func stop() {
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        session?.disconnect()
        advertiser = nil
        browser = nil
        session = nil
        discoveredPeersByKey = [:]
        peers = []
        status = .idle
    }

    private var peerDisplayName: String {
        let configured = defaults.string(forKey: SettingKey.deviceName.rawValue) ?? ""
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return UIDevice.current.model
    }

    // MARK: - 手动配对

    /// The first-time flow: the user taps a peer, both sides exchange their
    /// collections once, and each side trusts the other from then on.
    func pair(with key: String) {
        guard let peer = peers.first(where: { $0.key == key }) else { return }
        guard let session, let browser else { return }
        // iOS 的 `MCNearbyServiceBrowser` 没有可查询的已发现列表，发现结果
        // 全靠 delegate 逐个上报——这里用的是我们自己维护的那份。
        guard let target = discoveredPeersByKey[key] else {
            status = .failed("对方已离开，刷新后重试")
            return
        }
        pendingPairKey = key
        status = .syncing(with: peer.name)
        browser.invitePeer(target, to: session, withContext: nil, timeout: 30)
    }

    /// Marks a peer as trusted — the record of a completed first manual sync.
    private func trustPeer(key: String) {
        guard !trustedKeys.contains(key) else { return }
        trustedKeys.insert(key)
        persistTrustedKeys()
        rebuildPeerList()
        AppLog.log("LAN sync: trusted peer \(key)")
    }

    func forgetPeer(key: String) {
        trustedKeys.remove(key)
        persistTrustedKeys()
        rebuildPeerList()
    }

    // MARK: - 内部

    /// The key the remote peer announced. `MCPeerID.displayName` carries it as
    /// `key|name`, because discovery info alone is lost across a session
    /// accept — the display name travels with every delegate callback.
    private func peerKey(of peerID: MCPeerID) -> String? {
        let parts = peerID.displayName.split(separator: "|", maxSplits: 1)
        return parts.first.map(String.init)
    }

    private func peerName(of peerID: MCPeerID) -> String {
        let parts = peerID.displayName.split(separator: "|", maxSplits: 1)
        if parts.count > 1 { return String(parts[1]) }
        return peerID.displayName
    }

    /// Peers seen via the browser delegate, keyed by their announced key. iOS
    /// has no queryable "discovered peers" list, so the delegate callbacks are
    /// the only source.
    @ObservationIgnored private var discoveredPeersByKey: [String: MCPeerID] = [:]

    private func rebuildPeerList() {
        let discovered = discoveredPeersByKey.compactMap { key, peerID -> Peer? in
            guard key != selfKey else { return nil }
            let connected = session?.connectedPeers.contains(peerID) ?? false
            return Peer(key: key, name: peerName(of: peerID), isTrusted: trustedKeys.contains(key), isConnected: connected)
        }
        peers = discovered.sorted {
            if $0.isConnected != $1.isConnected { return $0.isConnected }
            return $0.name < $1.name
        }
    }

    private func persistTrustedKeys() {
        defaults.set(Array(trustedKeys).sorted(), forKey: SettingKey.lanSyncTrustedPeers.rawValue)
    }

    /// Sends this device's collections to every connected peer.
    ///
    /// Trusted exchange is symmetric and idempotent, so "who invited whom"
    /// does not matter: whichever side sees a connection first pushes.
    private func pushCollections() {
        guard let session, !session.connectedPeers.isEmpty else { return }
        guard let export = exportCollections else { return }
        do {
            let data = try export()
            try session.send(data, toPeers: session.connectedPeers, with: .reliable)
            AppLog.log("LAN sync pushed \(data.count) bytes to \(session.connectedPeers.count) peers")
        } catch {
            status = .failed("发送失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - MCSessionDelegate

extension LANSyncService: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Task { @MainActor in
            rebuildPeerList()
            switch state {
            case .connected:
                guard let key = peerKey(of: peerID) else { return }
                // A manual pairing invite just landed: the exchange that
                // follows is the trust act, so record the peer now and the
                // reply from the other side will be imported.
                if pendingPairKey == key {
                    pendingPairKey = nil
                    trustPeer(key: key)
                }
                if trustedKeys.contains(key) {
                    status = .syncing(with: peerName(of: peerID))
                    pushCollections()
                    status = .waitingForPairing
                }
            case .notConnected:
                if pendingPairKey == peerKey(of: peerID) {
                    pendingPairKey = nil
                    if case .syncing = status { status = .waitingForPairing }
                } else if case .syncing = status {
                    status = .waitingForPairing
                }
            default:
                break
            }
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        Task { @MainActor in
            let key = peerKey(of: peerID)
            let name = peerName(of: peerID)
            // A pending manual pairing counts as the trust act: this device
            // invited (or accepted) this peer on purpose, so its payload — and
            // its identity — are accepted now.
            if let key, pendingPairKey == key {
                pendingPairKey = nil
                trustPeer(key: key)
            }
            guard let key, trustedKeys.contains(key) else {
                AppLog.log("LAN sync: data from untrusted peer \(name); ignored")
                status = .failed("收到来自未配对设备（\(name)）的数据，已忽略。请先手动配对。")
                return
            }
            status = .syncing(with: name)
            importCollections?(data)
            lastMessage = "已从「\(name)」合并最新改动"
            status = .waitingForPairing
        }
    }

    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

// MARK: - MCNearbyServiceAdvertiserDelegate

extension LANSyncService: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        Task { @MainActor in
            let key = peerKey(of: peerID)
            // Trusted peers are accepted straight away — that is the auto sync.
            // Unknown peers are accepted only when the user tapped them in the
            // pairing list, i.e. `pair(with:)` is waiting for this exact key.
            let accepted = (key != nil && trustedKeys.contains(key!)) || pendingPairKey == key
            if accepted {
                invitationHandler(true, session)
            } else {
                // Rejected: an unpaired device must not get a session. The user
                // sees the peer in the list and can pair from there.
                invitationHandler(false, nil)
            }
        }
    }
}

// MARK: - MCNearbyServiceBrowserDelegate

extension LANSyncService: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor in
            // Record the peer first: iOS keeps no discoverable list, this dict
            // is what the pairing screen and `pair(with:)` read.
            if let key = peerKey(of: peerID) {
                discoveredPeersByKey[key] = peerID
            }
            rebuildPeerList()
            // Auto sync: a trusted peer just showed up on the network. Invite
            // it; the exchange happens in the session-connected callback.
            if let key = peerKey(of: peerID), trustedKeys.contains(key), let session {
                browser.invitePeer(peerID, to: session, withContext: nil, timeout: 30)
            }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            discoveredPeersByKey = discoveredPeersByKey.filter { $0.value != peerID }
            rebuildPeerList()
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        Task { @MainActor in
            status = .failed("无法开始搜索设备：\(error.localizedDescription)")
        }
    }
}


import Foundation
import Channel
import HubService
#if canImport(Network) && canImport(Darwin)
import Network
#endif
#if canImport(NetworkExtension)
import NetworkExtension
#endif
import Observation

@Observable
@MainActor
final class HubNets {
  static let main = HubNets()
  /// Whether this platform can join a Hub Network: through NetworkExtension's packet tunnel on Apple platforms, the
  /// hub-net agent on Linux. Windows has neither yet, so its app hides Hub Network.
  nonisolated static var isAvailable: Bool { HubNetworkBackend.current != nil }

  private(set) var vpn = false
  private(set) var joinProgress: NativeJoinProgress?
  private var activeJoin: Task<Hub, Error>?
  private var activeJoinTokenId: String?

  init() {
    Task { [weak self] in
      guard let self else { return }
      self.vpn = (try? await Self.vpnActive()) ?? false
    }
  }

  func vpn(enabled: Bool) async throws {
    if HubNetworkBackend.current?.agent != nil { throw HubNetError.unavailableThroughAgent }
    let tunnel = try PacketTunnelController()
    if enabled {
      try await tunnel.start()
    } else {
      await tunnel.stop()
    }
    vpn = enabled
  }

  static func vpnActive() async throws -> Bool {
    if let agent = HubNetworkBackend.current?.agent {
      return try await agent.list().contains { $0.status == .connected }
    }
    return await (try PacketTunnelController()).status == .connected
  }

  /// Starts or resumes one native Apple Hub Network join.
  ///
  /// Calls are serialized on MainActor. Repeating same canonical invitation
  /// shares in-flight transaction; different invitation fails closed.
  func join(link: String) async throws -> Hub {
    if activeJoin == nil {
      joinProgress = .init(transactionId: "", state: .validating)
    }
    let decoded = try NetworkInvitationParser.decode(link)
    if let activeJoin {
      guard activeJoinTokenId == decoded.replayId else {
        throw NativeJoinError.transactionConflict
      }
      return try await activeJoin.value
    }

    let task = Task { @MainActor [weak self] in
      guard let self else { throw CancellationError() }
      return try await NativeJoinCoordinator.current.run(
        decoded,
        { progress in self.joinProgress = progress }
      )
    }
    activeJoinTokenId = decoded.replayId
    activeJoin = task
    defer {
      activeJoin = nil
      activeJoinTokenId = nil
    }
    return try await task.value
  }

  func refresh() async {
    vpn = (try? await Self.vpnActive()) ?? false
  }

  /// Reset Data: the tunnel and its profile are gone
  func reset() {
    vpn = false
    joinProgress = nil
  }
}

@Observable
@MainActor
final class HubNet {
  struct Address: Hashable, Sendable {
    let ipv4: String
    let ipv6: String
  }

  struct Device: Hashable, Identifiable, Sendable {
    var id: String { key }

    let key: String
    let name: String?
    let platform: String?
    let endpoint: String
    let overlayAddresses: [String]
    let capability: GatewayCapability

    let gateway: GatewayStatus
    let overlayAddress: String

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.key == rhs.key
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(key)
    }
  }

  let hub: Hub
  private var nets: HubNets { .main }
  private var vpnRenewalTask: Task<Void, Never>?
  /// Counts the choices of whose internet to use, so a choice that finishes after a newer one leaves it alone
  @ObservationIgnored private var gatewayChoice = 0
  private var isResumingGateway = false
  /// The device whose internet this device chose last on this hub, kept until it stops using it
  private var chosenGateway: String? {
    get { UserDefaults.standard.string(forKey: "HubNet.gateway.\(hub.settings.address.absoluteString)") }
    set { UserDefaults.standard.set(newValue, forKey: "HubNet.gateway.\(hub.settings.address.absoluteString)") }
  }
  private var inviterAgentWatcherTask: Task<Void, Never>?
  private var linksWatcherTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  @ObservationIgnored private var tunnelObserver: NSObjectProtocol?
  @ObservationIgnored private var tunnelWasConnected = false
  @ObservationIgnored private var registration: Task<Void, Error>?
  /// A restore runs to its end: what it does (saving the profile, restarting the tunnel) would start it again
  @ObservationIgnored private var isRestoring = false

  private(set) var isJoined = false
  /// Why this device's tunnel is down while Hub Network is on here, or that it's starting it again: it went down
  /// without the user turning it off in Hub (the extension ended, or the VPN was stopped in Settings). `nil` while it runs.
  private(set) var tunnelProblem: String?
  @ObservationIgnored private var tunnelDownTask: Task<Void, Never>?
  /// `tunnelDownTask` waits to check the tunnel
  @ObservationIgnored private var tunnelDownPending = false
  /// Restarts after the tunnel failed, this launch: an extension that keeps failing isn't started again and again
  @ObservationIgnored private var tunnelRecoveries = 0
  @ObservationIgnored private var isRecoveringTunnel = false
  /// Watches that the tunnel carries traffic to the hub while it says connected (`watchTraffic`)
  @ObservationIgnored private var trafficWatchTask: Task<Void, Never>?
  /// `tunnelProblem` is the traffic watch's: it clears it once the hub answers again
  @ObservationIgnored private var tunnelProblemIsTraffic = false
  private(set) var isSharing = false
  /// The device whose internet this one uses. Where the hub-net agent runs Hub Network the agent keeps the choice and
  /// has it back before the hub's list says which device that is: it's known as soon as the list comes.
  private(set) var vpn: Device? {
    get {
      guard let key = agentMembership?.internet?.gatewayKey, agentMembership?.status != .paused else { return usedInternet }
      return usedInternet?.key == key ? usedInternet : devices.first { $0.key == key }
    }
    set { usedInternet = newValue }
  }
  private var usedInternet: Device?
  /// Whether this device uses its own internet while the device whose internet it uses can't be reached; otherwise
  /// its traffic waits for that device
  private(set) var fallsBack = HubNet.gatewayFallback

  /// The fallback setting, the same for every hub, as gateway profiles take it
  nonisolated static var gatewayFallback: Bool { UserDefaults.standard.bool(forKey: "HubNet.gatewayFallback") }
  private(set) var address: Address?
  private(set) var sharedTcp = Set<Int>()
  private(set) var sharedUdp = Set<Int>()
  /// This device's membership as the hub-net agent lists it, where the agent runs Hub Network (Linux)
  private(set) var agentMembership: HubNetDaemon.Membership?

  /// Takes the hub-net agent's view of this hub's network: on it while the agent has the membership
  func apply(agent membership: HubNetDaemon.Membership?) {
    agentMembership = membership
    let membership = membership?.status == .paused ? nil : membership
    isJoined = membership != nil
    isSharing = membership?.gatewayAllowed ?? false
    address = membership.flatMap { membership in
      membership.overlayIpv4.flatMap { $0.isEmpty ? nil : Address(ipv4: $0, ipv6: membership.overlayIpv6 ?? "") }
    }
    vpn = membership?.internet.flatMap { internet in
      devices.first { $0.key == internet.gatewayKey } ?? (usedInternet?.key == internet.gatewayKey ? usedInternet : nil)
    }
    if membership == nil {
      sharedTcp = []
      sharedUdp = []
    }
  }

  /// A port the hub-net agent shares or stopped sharing: TCP and UDP together
  func apply(agentPort port: Int, shared: Bool) {
    if shared {
      sharedTcp.insert(port)
      sharedUdp.insert(port)
    } else {
      sharedTcp.remove(port)
      sharedUdp.remove(port)
    }
  }

  var devices: Set<Device> {
    Set(
      GatewaySelectionController.reachable(
        statuses: hub.state.networkGateways.value,
        agents: hub.state.networkAgents.value
      ).map { reachable in
        let agent = hub.state.networkAgents.value.first {
          $0.key == reachable.status.key
            && $0.key == reachable.status.key
        }
        return Device(
          key: reachable.status.key,
          
          name: agent?.name,
          platform: agent?.platform,
          endpoint: reachable.peerEndpoint,
          overlayAddresses: agent?.overlayAddresses ?? [],
          capability: reachable.status.capability,
          gateway: reachable.status,
          overlayAddress: reachable.overlayAddress
        )
      }
    )
  }

  init(hub: Hub) {
    self.hub = hub
    // A tunnel that comes up after the hub's connection (started from Settings, back after a rebuild or a wake)
    // finds the hub without its registration: restore it then too
#if canImport(NetworkExtension)
    // Status changes reach only a configuration the app keeps loaded
    Task { await PacketTunnelController.watchStatus() }
    tunnelObserver = NotificationCenter.default.addObserver(
      forName: .NEVPNStatusDidChange, object: nil, queue: .main
    ) { [weak self] notification in
      let status = (notification.object as? NEVPNConnection)?.status
      MainActor.assumeIsolated {
        guard let self else { return }
        // Only the change to connected: saving a profile posts the same status again and again
        let wasConnected = self.tunnelWasConnected
        self.tunnelWasConnected = status == .connected
        if status == .connected {
          // Up again: no check needed, unless it's the recovery starting it
          if !self.isRecoveringTunnel { self.tunnelDownTask?.cancel() }
          // Found stopped outside Hub, then up again (VPN On Demand, Settings): on again here too, not Off over a
          // running tunnel
          if !self.isJoined, self.tunnelProblem != nil {
            Task { [weak self] in await self?.restoreIfActive() }
          }
          self.tunnelProblem = nil
        } else if status == .disconnected || status == .invalid {
          // Also when this launch hasn't seen it connected: it may have been up since before the app started
          self.tunnelWentDown()
        }
        // Back up (after choosing whose internet to use, Stop, a restart): a hub reached through the tunnel lost its
        // connection meanwhile, and its client would wait out the backoff its failed attempts built up
        if status == .connected, !wasConnected, !self.hub.isConnected, !self.hub.isDemo,
           (try? PacketTunnelController().installedConfiguration())?.hubURL == self.hub.settings.address {
          self.hub.client.reconnectNow()
        }
        guard status == .connected, !wasConnected, self.hub.isConnected, !self.isRestoring else { return }
        self.reconnectTask = Task { [weak self] in await self?.restoreAfterConnecting() }
      }
    }
#endif
  }

  /// `node`: the hub's node when the caller just set it, since `hub/net/node` may not have streamed it back yet
  func joinNetwork(enabled: Bool, node: String? = nil) async throws {
    if let agent = HubNetworkBackend.current?.agent {
      try await joinNetwork(enabled: enabled, through: agent)
      return
    }
    let tunnel = try PacketTunnelController()
    if enabled {
      if !hub.isConnected, await tunnel.status != .notInstalled,
         (try? tunnel.installedConfiguration())?.hubURL == hub.settings.address {
        // A hub this device reaches only through Hub Network (its overlay address, ws://100.96.0.1:1997, away from the
        // hub's own network) doesn't answer while the tunnel is down, and registering first waited for it for good:
        // the switch stayed on Connecting…. The membership is installed: start the tunnel with it, and once the hub
        // answers through it, its connection registers this device again (restoreAfterConnecting)
        try await tunnel.start()
        print("[HubNet] started the tunnel for \(hub.settings.name), which answers only through it")
      } else {
        // The profile saves whether this device serves invitations, which needs the hub's node: learn it first, or a
        // device that joins right after its owner sets the node never registers its inviter
        var node = node
        if node == nil { node = await Self.currentNodeEndpoint(hub: hub, timeout: .seconds(2)) }
        if let node {
          HubService.Group.HubNetworkNodeEndpointStore.shared.set(node)
        }
        // A request waits for the hub's connection, ignoring cancellation: bounded, so a hub that stops answering
        // midway ends in an error instead of Connecting… for good
        let name = hub.settings.name
        let unreachable: @Sendable () -> Error = { HubNetError.hubUnreachable(name) }
        if await tunnel.status == .notInstalled {
          try await tunnel.authorizeAndInstallLocalHub(hub: hub, unreachable: unreachable)
        } else {
          // The same one-at-a-time registration a reconnect and the agent use
          try await bounded(.seconds(30), timedOut: unreachable) { [weak self] in
            try await self?.registerAgain(tunnel: tunnel)
          }
        }
        try await tunnel.start()
      }
      if hub.isOnHubMachine {
        hub.networkAppAgent.enable(tunnel: tunnel)
      }
      try refreshAddress(from: tunnel)
      isJoined = true
      tunnelProblem = nil
      await refreshGlobalVPN()
      startInviterAgentWatcher()
      startLinksWatcher()
      startTrafficWatch()
      print("done")
    } else {
      inviterAgentWatcherTask?.cancel()
      inviterAgentWatcherTask = nil
      linksWatcherTask?.cancel()
      linksWatcherTask = nil
      trafficWatchTask?.cancel()
      trafficWatchTask = nil
      if vpn != nil {
        try await disableVpn()
      }
      if isSharing {
        try await shareNetwork(enabled: false)
      }
      for port in sharedTcp.sorted() {
        try await shareTcp(port: port, enabled: false)
      }
      for port in sharedUdp.sorted() {
        try await shareUdp(port: port, enabled: false)
      }
      await hub.networkAppAgent.disable(tunnel: tunnel)
      await tunnel.stop()
      UserDefaults.standard.set(true, forKey: PacketTunnelController.turnedOffKey)
      isJoined = false
      tunnelDownTask?.cancel()
      tunnelProblem = nil
      address = nil
      await refreshGlobalVPN()
    }
  }

  /// `label`: the app's name, which the share carries so other devices show it (`shareName`); `policy`: who may use a
  /// new share (the hub keeps an existing one's)
  func shareTcp(port: Int, enabled: Bool, label: String? = nil, policy: HubNetworkPolicy? = nil) async throws {
    print("HubNet.shareTcp", port, enabled)
    try await share(port: port, protocol: .tcp, enabled: enabled, label: label, policy: policy)
  }

  func shareUdp(port: Int, enabled: Bool, label: String? = nil, policy: HubNetworkPolicy? = nil) async throws {
    print("HubNet.shareUdp", port, enabled)
    try await share(port: port, protocol: .udp, enabled: enabled, label: label, policy: policy)
  }

  /// A port's share name: `tcp-8096`, or with the app's name `tcp-8096:Jellyfin`. Hubs take any name up to 128 bytes;
  /// other devices read the name after the colon (`NetworkAppNames.name(share:port:)`), older apps the port.
  nonisolated static func shareName(protocol networkProtocol: String, port: Int, label: String?) -> String {
    let base = "\(networkProtocol)-\(port)"
    var label = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !label.isEmpty else { return base }
    while (base + ":" + label).utf8.count > 128 { label.removeLast() }
    return base + ":" + label
  }

  /// The app's name a share carries, `nil` for a plain port's (`tcp-8096`) and every other kind of share
  nonisolated static func label(ofShare name: String) -> String? {
    guard let colon = name.firstIndex(of: ":"), name.hasPrefix("tcp-") || name.hasPrefix("udp-") else { return nil }
    let label = name[name.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
    return label.isEmpty ? nil : label
  }

  /// Whether a share name is this port's, with or without the app's name
  nonisolated static func isShare(_ name: String, protocol networkProtocol: String, port: Int) -> Bool {
    let base = "\(networkProtocol)-\(port)"
    return name == base || name.hasPrefix(base + ":")
  }

  func shareNetwork(enabled: Bool) async throws {
    print("HubNet.shareNetwork", enabled)
    if let agent = HubNetworkBackend.current?.agent {
      try await shareNetwork(enabled: enabled, through: agent)
      return
    }
    let controller = GatewayServingController()
    try await controller.setEnabled(enabled, hub: hub, tunnel: PacketTunnelController())
    isSharing = enabled
  }

  func createInviteCode() async throws -> String {
    guard isJoined else { throw HubNetError.notJoined }
    if HubNetworkBackend.current?.agent != nil { return try await createInviteCodeThroughAgent() }
    if hub.isOnHubMachine {
      // This app is the hub's agent: wait for its own lease, which signs the invitation
      let deadline = ContinuousClock.now.advanced(by: .seconds(5))
      var identity: PacketTunnelBootstrapIdentity?
      while identity == nil {
        identity = hub.networkAppAgent.availableIdentity
        guard ContinuousClock.now < deadline else {
          throw HubNetError.localAgentUnavailable
        }
        try await Task.sleep(for: .milliseconds(25))
      }
      try await waitForInvitationAgent(identity)
    } else {
      // Another device asks the agent on the hub's machine, as the owner's Mac does: this device never binds as the
      // hub's agent (only the hub's machine may), so it has no lease of its own to wait for
      guard hub.api.contains("hub/net/list") else { throw HubNetError.invitationsNotAllowed }
      if hub.api.contains("hub/net/local-agent") {
        try await waitForInvitationAgent(nil)
      }
    }
    let agent = try await localInviter()
    guard let node = await Self.currentNodeEndpoint(hub: hub) else {
      throw HubNetError.nodeNotSet
    }
    HubService.Group.HubNetworkNodeEndpointStore.shared.set(node)
    let link = try await hub.createNetworkInvitation(service: agent.id)
    guard (try? NetworkInvitationParser.decode(link)) != nil else {
      throw HubNetError.invalidInvitation
    }
    return link
  }

  func vpn(through device: Device) async throws {
    print("HubNet.vpn through", device)
    if let agent = HubNetworkBackend.current?.agent {
      try await use(internetOf: device, through: agent)
      return
    }
    guard let device = devices.first(where: { $0.id == device.id }) else {
      throw HubNetError.deviceUnavailable
    }
    let reachable = ReachableGateway(
      status: device.gateway,
      overlayAddress: device.overlayAddress,
      peerEndpoint: device.endpoint
    )
    let tunnel = try PacketTunnelController()
    // A later choice (another device, this device's own internet) or Cancel wins over this one, also when the hub
    // grants it late
    gatewayChoice += 1
    let choice = gatewayChoice
    if (try? tunnel.installedConfiguration())?.gatewayGrant?.gatewayKey == device.key {
      // Already through it (a relaunch): a new grant is enough, the tunnel and its flows stay
      try await GatewaySelectionController().renew(reachable, hub: hub, tunnel: tunnel)
    } else {
      try await GatewaySelectionController().select(reachable, hub: hub, tunnel: tunnel) { [weak self] in
        self?.gatewayChoice == choice
      }
      if Task.isCancelled, gatewayChoice == choice {
        // Cancelled while the tunnel switched over: back to this device's own internet
        try? await GatewaySelectionController().disable(tunnel: tunnel)
        try? refreshAddress(from: tunnel)
        throw CancellationError()
      }
    }
    guard gatewayChoice == choice else { throw CancellationError() }
    vpn = device
    chosenGateway = device.key
    vpnRenewalTask?.cancel()
    vpnRenewalTask = Task { [weak self] in
      // A grant lasts a month and the tunnel goes on without the app: while it runs, it renews the grant once half
      // has passed. A failed renewal is tried again the next hour
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3600))
        guard !Task.isCancelled, let self,
              let grant = (try? PacketTunnelController().installedConfiguration())?.gatewayGrant,
              grant.gatewayKey == device.key else {
          return
        }
        guard Self.halfSpent(grant), let current = self.devices.first(where: { $0.id == device.id }) else { continue }
        do {
          try await GatewaySelectionController().renew(
            ReachableGateway(
              status: current.gateway,
              overlayAddress: current.overlayAddress,
              peerEndpoint: current.endpoint
            ),
            hub: self.hub,
            tunnel: PacketTunnelController()
          )
          self.vpn = current
        } catch {
          print("[HubNet] renewing \(current.name ?? "the gateway")'s grant: \(error)")
        }
      }
    }
    try refreshAddress(from: PacketTunnelController())
    await refreshGlobalVPN()
  }

  /// Whether half of the grant's lifetime has passed
  static func halfSpent(_ grant: GatewayGrant, now: Date = Date()) -> Bool {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let issuedAt = formatter.date(from: grant.issuedAt), let expiresAt = formatter.date(from: grant.expiresAt) else {
      return true
    }
    return now >= issuedAt.addingTimeInterval(expiresAt.timeIntervalSince(issuedAt) / 2)
  }

  /// Sets the fallback, also for the gateway in use: the running tunnel takes it without restarting
  func setFallsBack(_ enabled: Bool) async throws {
    UserDefaults.standard.set(enabled, forKey: "HubNet.gatewayFallback")
    fallsBack = enabled
    if let agent = HubNetworkBackend.current?.agent {
      if let vpn { try await use(internetOf: vpn, through: agent) }
      return
    }
    let tunnel = try PacketTunnelController()
    guard let current = try? tunnel.installedConfiguration(), current.usesGateway else { return }
    let updated = current.withGatewayFallback(enabled)
    guard await !tunnel.renewGateway(configuration: updated) else { return }
    // Not running: the next start reads it
    try HubNetworkProfileStore().save(updated)
  }

  func disableVpn() async throws {
    print("HubNet.disableVpn")
    vpnRenewalTask?.cancel()
    vpnRenewalTask = nil
    chosenGateway = nil
    gatewayChoice += 1
    if let agent = HubNetworkBackend.current?.agent {
      try await use(internetOf: nil, through: agent)
      return
    }
    let tunnel = try PacketTunnelController()
    try await GatewaySelectionController().disable(tunnel: tunnel)
    vpn = nil
    try refreshAddress(from: tunnel)
    await refreshGlobalVPN()
  }

  func service() -> HubService.Group {
    hub.service.group(enabled: isJoined)
  }

  /// The hub's Hub Network address, `ws://<overlay>:<port>`, while this device's tunnel belongs to the hub at
  /// `address` and links to the hub's machine. The hub's client tries it when `address` doesn't answer, e.g. on
  /// cellular when `address` is a LAN address.
  static func alternateURLs(for address: URL) async -> [URL] {
    // The hub this device runs has no other way in, and its own client shouldn't depend on the extension answering
    guard !isLoopback(address) else { return [] }
    guard let tunnel = try? PacketTunnelController(),
          let profile = try? tunnel.installedConfiguration(), profile.hubURL == address else { return [] }
    let status: LinkedMachines
    do {
      status = try JSONDecoder().decode(LinkedMachines.self, from: try await tunnel.linkStatus())
    } catch {
      print("[HubNet] no links to try for \(address): \(error)")
      return []
    }
    // A member opens its link to the hub's machine; the routes are that machine's overlay addresses
    return status.peers.filter(\.opens).compactMap { peer in
      guard let ipv4 = peer.routes.first(where: { !$0.contains(":") })?.split(separator: "/").first,
            var components = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return nil }
      components.host = String(ipv4)
      if components.port == nil { components.port = 1997 }
      return components.url
    }
  }

  /// `ws://127.0.0.1:1997`, `ws://localhost:1997`, `ws://[::1]:1997`: a hub on this device
  nonisolated static func isLoopback(_ address: URL) -> Bool {
    guard let host = address.host?.lowercased() else { return false }
    return host == "localhost" || host == "::1" || host == "[::1]" || host.hasPrefix("127.")
  }

  private struct LinkedMachines: Decodable {
    struct Peer: Decodable {
      let opens: Bool
      let routes: [String]
    }
    let peers: [Peer]
  }

  func restoreIfActive() async {
#if DEBUG && !os(tvOS) && canImport(Network) && canImport(Darwin)
    // Its watchers would push this copy's member and link lists into the running app's tunnel, starting from empty
    if NetTest.readsLogsOnly { return }
#endif
    if let agent = HubNetworkBackend.current?.agent {
      await refreshUntilConnected(agent)
      return
    }
    guard let tunnel = try? PacketTunnelController(),
          let profile = try? tunnel.installedConfiguration(),
          profile.hubURL == hub.settings.address else { return }
    if await tunnel.status != .connected {
      guard await startStoppedTunnel(tunnel) else { return }
    }
    // A joined non-owner device must not bind as the Apple local agent; the
    // bind API is only present for owners, so gate on it to avoid a
    // misleading `unavailable` state. Nor may a device away from the hub's
    // machine: the hub's agent runs where the hub runs.
    if hub.api.contains("hub/net/apple-agent/bind"), hub.isOnHubMachine {
      hub.networkAppAgent.enable(tunnel: tunnel)
    }
    address = Self.address(from: profile)
    isJoined = true
    tunnelProblem = nil
    isSharing = profile.servesGateway
    if profile.usesGateway {
      vpn = devices.first { $0.key == profile.gatewayGrant?.gatewayKey }
    }
    await refreshGlobalVPN()
    // After a relaunch the inviter still has to mirror members into the extension
    startInviterAgentWatcher()
    startLinksWatcher()
    startTrafficWatch()
  }

  /// Set by turning Hub Network off (`setOn(false)`), with what it shared, until the switch turns it on again. A join
  /// through an invitation or Debug's `--net-test` turns it on without clearing it
  var pausedKey: String { "network.paused.\(hub.settings.address.absoluteString)" }
  /// Hubs whose stopped tunnel this launch already started, so a tunnel the user stops elsewhere (Settings → VPN) stays
  /// stopped until the next launch
  private static var startedStoppedTunnels: Set<URL> = []

  /// Whether the user turned Hub Network off here: what the last start or turn-off recorded, or on a device that has
  /// recorded neither yet, whether the switch left its paused shares
  private var wasTurnedOff: Bool {
    let defaults = UserDefaults.standard
    if defaults.object(forKey: PacketTunnelController.turnedOffKey) != nil {
      return defaults.bool(forKey: PacketTunnelController.turnedOffKey)
    }
    return defaults.object(forKey: pausedKey) != nil
  }

  /// Hub Network stays on through what stops its tunnel without the user turning it off: installing an update of the
  /// app ends the extension, and iOS starts it again only for VPN On Demand (a device that uses another's internet).
  /// The switch still read On while every Hub Network address timed out, a hub reached through it included. Once per
  /// launch: starts the tunnel unless Hub Network was turned off here, and answers whether it connected.
  private func startStoppedTunnel(_ tunnel: PacketTunnelController) async -> Bool {
    let url = hub.settings.address
    guard !hub.isDemo, !wasTurnedOff, !Self.startedStoppedTunnels.contains(url) else { return false }
    switch await tunnel.status {
    case .disconnected, .invalid: break
    default: return false
    }
    Self.startedStoppedTunnels.insert(url)
    do {
      try await tunnel.start()
    } catch {
      print("[HubNet] couldn't start the stopped tunnel for \(hub.settings.name): \(error)")
      return false
    }
    for _ in 0..<40 {
      if await tunnel.status == .connected {
        print("[HubNet] started the stopped tunnel for \(hub.settings.name)")
        return true
      }
      try? await Task.sleep(for: .milliseconds(250))
    }
    print("[HubNet] the stopped tunnel for \(hub.settings.name) didn't connect")
    return false
  }

#if canImport(NetworkExtension)
  /// The tunnel went down. After a few seconds (this app's own profile changes stop it and start it again at once), if
  /// it's still down while Hub Network is on here: a tunnel that failed (the extension crashed, "Plugin failed") is
  /// started again, a few times per launch; one stopped outside Hub (Settings, `scutil --nc stop`) stays stopped, and
  /// the switch says Off. Either way the card and the page say so instead of On.
  /// The status repeats while the tunnel is down (each load of its configuration anywhere in the app posts it again,
  /// every few seconds while the hub's client looks for links): the first starts the check, and the repeats leave it
  /// be until it's done. Restarting the wait on each one put the check off for as long as the tunnel stayed down, and
  /// cancelling a recovery under way left it down (H-021).
  private func tunnelWentDown() {
    if let tunnelDownTask, !tunnelDownTask.isCancelled, tunnelDownPending { return }
    tunnelDownTask?.cancel()
    tunnelDownPending = true
    tunnelDownTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(3))
      guard !Task.isCancelled, let self else { return }
      await self.recoverTunnel()
      self.tunnelDownPending = false
    }
  }

  private func recoverTunnel() async {
    guard !isRecoveringTunnel else { return }
    isRecoveringTunnel = true
    defer { isRecoveringTunnel = false }
    guard isJoined, HubNetworkBackend.current?.agent == nil, !hub.isDemo, registration == nil, !isRestoring,
          !wasTurnedOff,
          let tunnel = try? PacketTunnelController(),
          let profile = try? tunnel.installedConfiguration(), profile.hubURL == hub.settings.address else { return }
    switch await tunnel.status {
    case .disconnected, .invalid: break
    default: return
    }
    let failure = await tunnel.lastDisconnectError()
    // Ended without being stopped: an extension killed along with the app (a relaunch from Xcode or devicectl) or by an
    // update never got `stopTunnel`. iOS 27 reports that as error 12 (internal error); where the system reports no
    // error, the extension's own record still tells it from a stop (H-021)
    let ended = failure == nil && PacketTunnelController.extensionWasEnded
    guard failure != nil || ended else {
      // Stopped: by this app (it starts it again or meant it), or outside Hub
      if let stopped = PacketTunnelController.stopRequested, ContinuousClock.now - stopped < .seconds(30) { return }
      print("[HubNet] the tunnel for \(hub.settings.name) was stopped outside Hub")
      isJoined = false
      tunnelProblem = String(localized: "Hub Network was turned off outside Hub, in Settings or by another app. Turn it on to reconnect.")
      return
    }
    let reason = failure?.localizedDescription ?? String(localized: "its extension ended")
    print("[HubNet] the tunnel for \(hub.settings.name) went down: \(failure.map { "\($0)" } ?? "the extension ended without stopping")")
    guard tunnelRecoveries < 5 else {
      isJoined = false
      tunnelProblem = String(localized: "Hub Network keeps stopping (\(reason)). Turn it on to try again.")
      return
    }
    tunnelRecoveries += 1
    tunnelProblem = String(localized: "Hub Network stopped unexpectedly. Reconnecting…")
    for attempt in 0..<3 {
      guard !Task.isCancelled, isJoined, !wasTurnedOff else { return }
      do {
        try await tunnel.start()
        print("[HubNet] started the tunnel for \(hub.settings.name) again")
        tunnelProblem = nil
        return
      } catch {
        print("[HubNet] couldn't start the tunnel for \(hub.settings.name) again: \(error)")
        try? await Task.sleep(for: .seconds(2 << attempt))
      }
    }
    guard !Task.isCancelled, await tunnel.status != .connected else { return }
    isJoined = false
    tunnelProblem = String(localized: "Hub Network stopped unexpectedly (\(reason)) and couldn’t start again. Turn it on to try again.")
  }
#endif

  /// Watches that the tunnel carries traffic while it says it's connected (H-021): after Hub launched, the iPhone's and
  /// the iPad's cards said "On · 0 devices" with the VPN connected, while their hub (ws://100.96.0.1:1997, reached only
  /// through the tunnel) stayed Offline and the Mac couldn't ping them; only turning Hub Network off and on brought
  /// traffic back. A hub reached through the overlay that doesn't answer while WireGuard has neither a recent
  /// handshake nor new bytes from the hub's machine is a stalled tunnel: it is restarted (what off and on did), a few
  /// times per launch, and the card says Reconnecting… and then why, instead of On.
  private func startTrafficWatch() {
#if canImport(NetworkExtension)
    trafficWatchTask?.cancel()
    trafficWatchTask = Task { [weak self] in
      var watch = TrafficWatch()
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(TrafficWatch.interval))
        guard !Task.isCancelled, let self else { return }
        await self.checkTunnelDown()
        await self.checkTraffic(&watch)
      }
    }
#endif
  }

#if canImport(NetworkExtension)
  /// What the traffic watch remembers between two checks.
  struct TrafficWatch {
    static let interval: Double = 20
    /// A stall this long (no handshake within `handshakeAge`, no bytes in) restarts the tunnel
    static let stallAge: Duration = .seconds(90)
    /// WireGuard renews a handshake every 2 minutes while traffic flows (the links keep it alive every 25 s)
    static let handshakeAge: TimeInterval = 180
    /// Restarts per launch, and the time between two
    static let maximumRestarts = 3
    static let restartSpacing: Duration = .seconds(300)
    var stalledSince: ContinuousClock.Instant?
    var rxBytes: Int?
    var restarts = 0
    var lastRestart: ContinuousClock.Instant?
  }

  /// A tunnel found down that no status change reported (none arrives while the app holds no configuration, e.g. right
  /// after a relaunch whose termination took the extension with it): the same recovery as a reported one
  private func checkTunnelDown() async {
    guard isJoined, !isRecoveringTunnel, let tunnel = try? PacketTunnelController() else { return }
    switch await tunnel.status {
    case .disconnected, .invalid: break
    default: return
    }
    print("[HubNet] found the tunnel for \(hub.settings.name) down")
    await recoverTunnel()
  }

  private func checkTraffic(_ watch: inout TrafficWatch) async {
    // Only where the tunnel is this app's, the hub is another machine's, and its address is on the overlay: a hub on
    // the LAN or the internet that doesn't answer says nothing about the tunnel
    guard isJoined, HubNetworkBackend.current?.agent == nil, !hub.isDemo, !hub.isOnHubMachine, registration == nil,
          !isRestoring, !wasTurnedOff, let host = hub.settings.address.host(), Self.isOverlay(host: host),
          let tunnel = try? PacketTunnelController(), await tunnel.status == .connected else {
      watch.stalledSince = nil
      watch.rxBytes = nil
      return
    }
    let traffic = await Self.hubTraffic(tunnel: tunnel, host: host)
    let received = traffic.rxBytes.map { rx in watch.rxBytes.map { rx > $0 } ?? false } ?? false
    watch.rxBytes = traffic.rxBytes
    let handshaken = traffic.lastHandshake.map { Date().timeIntervalSince($0) < TrafficWatch.handshakeAge } ?? false
    if hub.isConnected || handshaken || received {
      watch.stalledSince = nil
      if tunnelProblemIsTraffic {
        tunnelProblemIsTraffic = false
        tunnelProblem = nil
      }
      return
    }
    let now = ContinuousClock.now
    guard let since = watch.stalledSince else {
      watch.stalledSince = now
      return
    }
    guard now - since >= TrafficWatch.stallAge else { return }
    let name = hub.settings.name
    let handshake = traffic.lastHandshake.map { "\(Int(Date().timeIntervalSince($0))) s ago" } ?? "never"
    print("[HubNet] the tunnel carries nothing to \(name) (\(host)): handshake \(handshake), rx \(traffic.rxBytes.map(String.init) ?? "-")")
    if watch.restarts < TrafficWatch.maximumRestarts,
       watch.lastRestart.map({ now - $0 >= TrafficWatch.restartSpacing }) ?? true {
      watch.restarts += 1
      watch.lastRestart = now
      watch.stalledSince = nil
      watch.rxBytes = nil
      tunnelProblemIsTraffic = true
      tunnelProblem = String(localized: "Hub Network isn’t reaching \(name). Reconnecting…")
      await tunnel.stop()
      do {
        try await tunnel.start()
        print("[HubNet] restarted the stalled tunnel for \(name)")
        // Its status observer clears the problem on connecting: the next checks set it again if the restart didn't help
      } catch {
        print("[HubNet] couldn't restart the stalled tunnel for \(name): \(error)")
      }
      return
    }
    tunnelProblemIsTraffic = true
    tunnelProblem = String(localized: "Hub Network is on, but nothing reaches \(name) through it. Check that the device running \(name) is on and online, or turn Hub Network off and on.")
  }

  /// The WireGuard peer that carries `host` (the link to the hub's machine): its last handshake and the bytes received
  /// from it, as the extension's link status lists them.
  private static func hubTraffic(tunnel: PacketTunnelController, host: String) async -> (lastHandshake: Date?, rxBytes: Int?) {
    struct Status: Decodable {
      struct Peer: Decodable {
        let wireGuardKey: String
        let routes: [String]
        let lastHandshake: Date?
      }
      struct WireGuardPeer: Decodable {
        let wireGuardKey: String
        let allowedIPs: [String]
        let rxBytes: Int
      }
      let peers: [Peer]
      let wireGuard: [WireGuardPeer]?
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let data = try? await tunnel.linkStatus(), let status = try? decoder.decode(Status.self, from: data) else {
      return (nil, nil)
    }
    let route = { (routes: [String]) in routes.contains { $0.split(separator: "/").first.map(String.init) == host } }
    let link = status.peers.first { route($0.routes) }
    let peer = status.wireGuard?.first { $0.wireGuardKey == link?.wireGuardKey }
      ?? status.wireGuard?.first { route($0.allowedIPs) }
    return (link?.lastHandshake, peer?.rxBytes)
  }
#endif

  /// An address in Hub Network's overlay: 100.96.0.0/11 or fd48:5542:4e45::/48.
  nonisolated static func isOverlay(host: String) -> Bool {
    let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    var v4 = in_addr(), v6 = in6_addr()
    if inet_pton(AF_INET, host, &v4) == 1 {
      return withUnsafeBytes(of: v4) { $0[0] == 100 && ($0[1] & 0b1110_0000) == 96 }
    }
    if inet_pton(AF_INET6, host, &v6) == 1 {
      return withUnsafeBytes(of: v6) { $0.starts(with: [0xfd, 0x48, 0x55, 0x42, 0x4e, 0x45]) }
    }
    return false
  }

  func connectionChanged(_ connected: Bool) {
    guard connected else {
      reconnectTask?.cancel()
      hub.networkAppAgent.channelConnectionChanged(false)
      return
    }
    reconnectTask = Task { [weak self] in await self?.restoreAfterConnecting() }
  }

  /// The hub forgets a member when its connection drops, hub-server and HubServer alike: its registration, its agent
  /// binding and the internet it offers. Each new connection binds them again, the registration before the agent.
  private func restoreAfterConnecting() async {
    guard !isRestoring else { return }
    isRestoring = true
    defer {
      isRestoring = false
      hub.networkAppAgent.channelConnectionChanged(true)
    }
    if let agent = HubNetworkBackend.current?.agent {
      await refresh(from: agent)
      return
    }
    guard let tunnel = try? PacketTunnelController(),
          let profile = try? tunnel.installedConfiguration(),
          profile.hubURL == hub.settings.address,
          await tunnel.status == .connected else {
      print("[HubNet] connected: no tunnel up for \(hub.settings.name)")
      return
    }
    print("[HubNet] connected: registering on \(hub.settings.name) again")
    do {
      try await registerAgain(tunnel: tunnel)
    } catch {
      print("HubNet: couldn't register on the hub again:", error)
      return
    }
    guard !Task.isCancelled else { return }
    await restoreIfActive()
    print("[HubNet] restored: joined=\(isJoined) sharing=\(isSharing)")
    if isSharing {
      do {
        try await GatewayServingController().advertise(hub: hub)
      } catch {
        print("HubNet: couldn't offer this device's internet again:", error)
      }
    }
    // Apart from this reconnection: choosing the gateway restarts the tunnel, and with it the connection
    Task { [weak self] in await self?.resumeGateway() }
  }

  /// After a relaunch, or once the grant lapsed while the app wasn't running (`HubNetworkProfileStore.load`): uses the
  /// internet of the device chosen last again as soon as the hub lists it, which renews the grant and keeps renewing it
  private func resumeGateway() async {
    guard vpnRenewalTask == nil, !isResumingGateway, let key = chosenGateway else { return }
    isResumingGateway = true
    defer { isResumingGateway = false }
    for _ in 0..<20 {
      if let device = devices.first(where: { $0.key == key }) {
        do {
          try await vpn(through: device)
          print("[HubNet] using \(device.name ?? key.prefix(12).description)'s internet again")
        } catch {
          print("HubNet: couldn't use the chosen device's internet again:", error)
        }
        return
      }
      try? await Task.sleep(for: .seconds(1))
    }
    print("[HubNet] the device chosen for internet isn't offering it")
  }

  /// Registers this device's membership on the hub again (it forgets it with each connection), keeping the profile's
  /// inviter: that follows the coordinator, which only joining used to learn, so learn it first.
  /// One at a time: a reconnect, the agent and a page may all ask at once, and parallel installs of the VPN
  /// configuration fail as stale and stop each other's tunnel. A caller that comes during one waits for it.
  func registerAgain(tunnel: PacketTunnelController) async throws {
    if let registration {
      try await registration.value
      return
    }
    let task = Task { @MainActor [hub] in
      if let node = await Self.currentNodeEndpoint(hub: hub, timeout: .seconds(3)) {
        HubService.Group.HubNetworkNodeEndpointStore.shared.set(node)
      }
      try await tunnel.restoreInstalledLocalMembership(hub: hub)
      // It stops the tunnel when the profile had to change: start it with the new one
      if await tunnel.status != .connected { try await tunnel.start() }
    }
    registration = task
    defer { registration = nil }
    try await task.value
  }

  func apiCapabilitiesChanged() {
    // The bind API can arrive after the connection: the hub's machine starts its agent then
    if isJoined, hub.isOnHubMachine, hub.api.contains("hub/net/apple-agent/bind"),
       hub.networkAppAgent.state == .disabled, let tunnel = try? PacketTunnelController() {
      hub.networkAppAgent.enable(tunnel: tunnel)
    }
    hub.networkAppAgent.apiCapabilitiesChanged()
  }

  private func share(
    port: Int,
    protocol networkProtocol: NetworkProtocol,
    enabled: Bool,
    label: String? = nil,
    policy: HubNetworkPolicy? = nil
  ) async throws {
    let validatedPort = try Self.validatedPort(port)
    guard isJoined else { throw HubNetError.notJoined }
    var ports = networkProtocol == .tcp ? sharedTcp : sharedUdp
    guard ports.contains(port) != enabled else { return }
    if let agent = HubNetworkBackend.current?.agent {
      // The agent shares a port's TCP and UDP together
      try await share(port: validatedPort, enabled: enabled, through: agent)
      return
    }
    if enabled {
      try await hub.service.network.publish(
        NetworkShare(
          name: Self.shareName(protocol: networkProtocol.rawValue, port: port, label: label),
          protocol: networkProtocol,
          target: LocalTarget(port: validatedPort),
          policy: policy?.servicePolicy ?? .private
        )
      )
      ports.insert(port)
    } else {
      // The name it was published under, the app's name included
      let name = hub.service.network.declaredShares.first {
        $0.protocol == networkProtocol && Self.isShare($0.name, protocol: networkProtocol.rawValue, port: port)
      }?.name ?? "\(networkProtocol.rawValue)-\(port)"
      try await hub.service.network.remove(name)
      ports.remove(port)
    }
    if networkProtocol == .tcp {
      sharedTcp = ports
    } else {
      sharedUdp = ports
    }
  }

  private func refreshAddress(from tunnel: PacketTunnelController) throws {
    print("HubNet.refreshAddress")
    address = Self.address(from: try tunnel.installedConfiguration())
  }

  private static func address(
    from profile: HubNetworkProfileConfiguration
  ) -> Address? {
    address(ipv4: profile.overlayIPv4Address, ipv6: profile.overlayIPv6Address)
  }

  static func address(ipv4 rawIPv4: String, ipv6 rawIPv6: String) -> Address? {
    let ipv4 = rawIPv4.split(separator: "/").first.map(String.init)
    let ipv6 = rawIPv6.split(separator: "/").first.map(String.init)
    guard let ipv4, let ipv6,
          IPv4Address(ipv4) != nil,
          IPv6Address(ipv6) != nil else { return nil }
    return Address(ipv4: ipv4, ipv6: ipv6)
  }

  static func validatedPort(_ port: Int) throws -> UInt16 {
    guard let port = UInt16(exactly: port), port > 0 else {
      throw HubNetError.invalidPort(port)
    }
    return port
  }

  static func date(from string: String) -> Date? {
    ISO8601DateFormatter.js.date(from: string)
  }

  /// The agent on the hub's machine that signs invitations (`hub/net/list`, from 127.0.0.1). Subscribes itself: the
  /// page that opens Add a Device doesn't keep the list
  private func localInviter() async throws -> HubNetInfo {
    let subscription = hub.state.hubNetAgents.subscribe(hub: hub)
    defer { withExtendedLifetime(subscription) {} }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while true {
      if let inviter = hub.state.hubNetAgents.value.first(where: { $0.localIp == "127.0.0.1" }) {
        return inviter
      }
      guard ContinuousClock.now < deadline else { throw HubNetError.localAgentUnavailable }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  /// Waits until the hub's agent can sign invitations: this app's own lease (`identity`) on the hub's machine, or
  /// whichever agent the hub's machine runs (`nil`). Gives up after 10 seconds: the stream may never say so.
  private func waitForInvitationAgent(
    _ identity: PacketTunnelBootstrapIdentity?
  ) async throws {
    let subscription = hub.state.networkLocalAgent.subscribe(hub: hub)
    defer { withExtendedLifetime(subscription) {} }
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while true {
      let status = hub.state.networkLocalAgent.value
      if status.canIssueInvitation,
         identity == nil || (status.tunnelInstanceId == identity?.tunnelInstanceId && status.generation == identity?.generation) {
        return
      }
      guard ContinuousClock.now < deadline else { throw HubNetError.localAgentUnavailable }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  /// The node `hub/net/node` names (v57.dev's by default), `nil` from a hub older than that default with none set
  private static func currentNodeEndpoint(hub: Hub, timeout: Duration = .seconds(5)) async -> String? {
    let subscription = hub.state.hubNetNode.subscribe(hub: hub)
    defer { withExtendedLifetime(subscription) {} }
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
      if let node = hub.state.hubNetNode.value, !node.isEmpty {
        return node
      }
      try? await Task.sleep(for: .milliseconds(25))
    }
    return nil
  }

  /// Sets or clears (`nil`) the node invitations name. Owners only.
  func setNode(_ endpoint: String?) async throws {
    let endpoint = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
    try await hub.client.send("hub/net/node/set", endpoint?.isEmpty == false ? endpoint : nil)
    // A joined device's inviter registers with the node its profile names: apply the new one to the running tunnel.
    // Clearing it goes back to the default.
    let applied = endpoint?.isEmpty == false ? endpoint ?? HubNetworkNodeEndpoint.default : HubNetworkNodeEndpoint.default
    guard isJoined, applied != HubService.Group.HubNetworkNodeEndpointStore.shared.current() else { return }
    try await joinNetwork(enabled: true, node: applied)
  }

  private func refreshGlobalVPN() async {
    print("refreshGlobalVPN")
    await nets.refresh()
  }

  /// Forwards `network/links` to the extension while joined: the grants that let this device link to the hub's machine
  /// directly, and where to meet it. The extension keeps them, so it can link from a network where the hub itself is
  /// out of reach.
  private func startLinksWatcher() {
    linksWatcherTask?.cancel()
    linksWatcherTask = Task { [weak self] in
      guard let hub = self?.hub else { return }
      var latest: HubNetworkPeerLinks?
      var sent: HubNetworkPeerLinks?
      // The device's own list decides what opens here, also when it changes between two `network/links`
      let send = { (links: HubNetworkPeerLinks) async in
        let links = Self.withDevicePorts(links, hub: hub)
        // The tunnel may still be starting: retry until it takes them
        for _ in 0..<10 where links != sent {
          if (try? await PacketTunnelController().setLinks(links)) != nil {
            sent = links
            break
          }
          try? await Task.sleep(for: .seconds(2))
        }
      }
      let listChanges = Task {
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(5))
          if let latest { await send(latest) }
        }
      }
      defer { listChanges.cancel() }
      while !Task.isCancelled {
        do {
          for try await links: HubNetworkPeerLinks in hub.client.values("network/links") {
            latest = links
            await send(links)
          }
        } catch {
          print("network/links: \(error)")
        }
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  /// `links` with this device's list in place of anything the Hub put there. A Hub running on this device opens what it
  /// opened before this list existed, once
  private static func withDevicePorts(_ links: HubNetworkPeerLinks, hub: Hub) -> HubNetworkPeerLinks {
    let onThisDevice = hub.settings.address.host().map(DevicePorts.isThisDevice(host:)) ?? false
    if onThisDevice {
      DevicePorts.main.seedFromOwnHub(links.grants.flatMap(\.aToB).map { DevicePorts.Port(protocol: $0.protocol, port: $0.port) })
    }
    var links = links
    links.devicePorts = DevicePorts.main.list(hubPort: onThisDevice ? hub.settings.address.port.map(UInt16.init) ?? 1997 : nil)
      .map { .init(protocol: $0.protocol, port: $0.port) }
    return links
  }

  /// While serving as the hub's inviter, mirror every member from
  /// `network/agents/list` into the extension as a WireGuard peer. Members
  /// reach hub-server and shared ports only through this host, after their
  /// temporary bootstrap peer expires.
  private func startInviterAgentWatcher() {
    // The inviter takes joiners through, a gateway answers its clients: both need every member as a peer
    guard (try? PacketTunnelController()) != nil,
          let profile = try? PacketTunnelController().installedConfiguration(),
          profile.inviterEnabled || profile.servesGateway else {
      return
    }
    inviterAgentWatcherTask?.cancel()
    inviterAgentWatcherTask = Task { [weak self] in
      guard let self else { return }
      let hub = self.hub
      let subscription = hub.state.networkAgents.subscribe(hub: hub)
      defer { withExtendedLifetime(subscription) {} }
      var sent: [HubNetworkPeer]?
      while !Task.isCancelled {
        let peers = hub.state.networkAgents.value
          .filter { $0.key != hub.key && !$0.wireGuardKey.isEmpty && !$0.overlayAddresses.isEmpty }
          .map { agent in
            HubNetworkPeer(
              publicKey: agent.wireGuardKey,
              endpoint: "",
              allowedIPs: agent.overlayAddresses.map { $0.contains(":") ? "\($0)/128" : "\($0)/32" }
            )
          }
          .sorted { $0.publicKey < $1.publicKey }
        if peers != sent, (try? await PacketTunnelController().setMemberPeers(peers)) != nil {
          sent = peers
        }
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

#if DEBUG
  /// `--demo`: this device's side of the hub's network as the boards draw it, without a tunnel. The pages' actions
  /// change it the same way.
  func demo(
    joined: Bool? = nil, sharing: Bool? = nil, vpn: Device?? = nil, address: Address? = nil, tcp: Set<Int>? = nil,
    fallsBack: Bool? = nil
  ) {
    if let joined { isJoined = joined }
    if let fallsBack { self.fallsBack = fallsBack }
    if let sharing { isSharing = sharing }
    if let vpn { self.vpn = vpn }
    if let address { self.address = address }
    if let tcp { sharedTcp = tcp }
  }
#endif
}

extension HubNetworkPolicy {
  /// The same policy as HubService publishes it
  var servicePolicy: NetworkPolicy {
    switch mode {
    case .hub: .hub
    case .group: group.flatMap { $0.isEmpty ? nil : NetworkPolicy.group($0) } ?? .private
    case .keys: keys.flatMap { $0.isEmpty ? nil : NetworkPolicy.keys($0) } ?? .private
    case .private: .private
    case .disabled: .disabled
    }
  }
}

enum HubNetError: LocalizedError, Equatable {
  case deviceUnavailable
  case invalidInvitation
  case invalidPort(Int)
  /// This device may not ask the hub for invitations (`hub/net/list`)
  case invitationsNotAllowed
  case localAgentUnavailable
  case notJoined
  case nodeNotSet
  /// The hub didn't answer in time (its name)
  case hubUnreachable(String)
  /// What the hub-net agent does by itself: its networks go on and off one by one
  case unavailableThroughAgent
  /// The person chose Don't Allow when iOS or macOS asked to add the VPN configuration
  case vpnNotAllowed

  var errorDescription: String? {
    switch self {
    case .deviceUnavailable:
      "Selected Hub Network device is no longer available."
    case .invalidInvitation:
      "Hub returned an invalid invitation."
    case .invalidPort(let port):
      "Port \(port) must be between 1 and 65535."
    case .invitationsNotAllowed:
      "This device can’t add devices to the hub’s network. An owner can allow it in Access, or add the device from the hub’s own device."
    case .localAgentUnavailable:
      "The hub’s device isn’t ready to make invitations yet. Check that Hub Network is on there, then try again."
    case .notJoined:
      "Join Hub Network before sharing ports."
    case .nodeNotSet:
      "This Hub has no Hub Network node. An owner has to set one before invitations work."
    case .hubUnreachable(let name):
      "\(name) didn’t answer, so Hub Network couldn’t turn on. Check that it’s running and reachable, then try again."
    case .unavailableThroughAgent:
      "Turn each hub’s network on or off on its own page."
    case .vpnNotAllowed:
      "Hub Network needs the VPN configuration to connect your devices. Turn it on again and choose Allow."
    }
  }
}

extension Hub {
  /// True when this app runs on the hub's machine (the hub this app runs, or a hub-server beside it), the only place
  /// the hub's Hub Network agent can be: the Hub app there stands in for hub-net. Elsewhere a device only joins.
  var isOnHubMachine: Bool {
    guard let host = settings.address.host()?.lowercased() else { return false }
    return host == "127.0.0.1" || host == "localhost" || host == "::1"
  }
}

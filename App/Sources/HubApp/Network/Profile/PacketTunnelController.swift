import Foundation
#if canImport(NetworkExtension)
@preconcurrency import NetworkExtension
#endif

#if canImport(NetworkExtension)
@MainActor
final class PacketTunnelController: PacketTunnelControlling {
  static let providerBundleIdentifier = "dev.v57.Hub.PacketTunnelExtension"
  static let localizedDescription = "Hub Network"

  private let store: HubNetworkProfileStore
  private var manager: NETunnelProviderManager?

  init(store: HubNetworkProfileStore) {
    self.store = store
  }

  convenience init() throws {
    try self.init(store: HubNetworkProfileStore())
  }

  /// Whether the system keeps the tunnel up on its own (VPN On Demand)
  var isOnDemandEnabled: Bool {
    get async { (try? await loadManager())?.isOnDemandEnabled ?? false }
  }

  var status: PacketTunnelStatus {
    get async {
      do {
        guard let manager = try await loadManager() else {
          return .notInstalled
        }
        return Self.status(for: manager.connection.status)
      } catch {
        return .invalid
      }
    }
  }

  func install(configuration: HubNetworkProfileConfiguration) async throws {
    try configuration.validate()
    // A failed install puts this back: removing it would leave the tunnel with no profile at all
    let previous = try? store.load()
    try store.save(configuration)

    do {
      do {
        try await saveManager(for: configuration)
      } catch let error as NSError where error.domain == NEVPNErrorDomain
        && error.code == NEVPNError.configurationStale.rawValue {
        // Saved elsewhere since this one loaded it (another install, Settings): load it again and retry once
        manager = nil
        try await saveManager(for: configuration)
      }
    } catch {
      if let previous { try? store.save(previous) } else { try? store.remove() }
      // Don't Allow on the VPN prompt comes back as a failed write ("permission denied")
      let error = error as NSError
      if error.domain == NEVPNErrorDomain, error.code == NEVPNError.configurationReadWriteFailed.rawValue {
        throw HubNetError.vpnNotAllowed
      }
      throw error
    }
  }

  private func saveManager(for configuration: HubNetworkProfileConfiguration) async throws {
    do {
      let manager = try await loadManager() ?? NETunnelProviderManager()
      let tunnelProtocol = NETunnelProviderProtocol()
      tunnelProtocol.providerBundleIdentifier = Self.providerBundleIdentifier
      tunnelProtocol.serverAddress = configuration.hubURL.host ?? configuration.hubURL.absoluteString
      tunnelProtocol.providerConfiguration = [
        "profileVersion": configuration.version,
        "profileFile": HubNetworkAppGroup.profileFile,
      ]

      manager.localizedDescription = Self.localizedDescription
      manager.protocolConfiguration = tunnelProtocol
      manager.isEnabled = true
      Self.keepConnected(manager, configuration.usesGateway)
      try await save(manager)
      try await load(manager)
      self.manager = manager
    }
  }

  /// Stages validated membership data for an in-place native-join commit.
  /// Provider reads this shared file before replacing temporary bootstrap peer.
  func stageNativeJoinMembership(
    configuration: HubNetworkProfileConfiguration
  ) throws {
    try configuration.validate()
    try store.save(configuration)
  }

  func start() async throws {
    print("PacketTunnelController.start")
    guard let manager = try await loadManager() else {
      throw PacketTunnelControllerError.notInstalled
    }
    let usesGateway = (try? store.load())?.usesGateway == true
    if !manager.isEnabled || manager.isOnDemandEnabled != usesGateway {
      if !manager.isEnabled {
        // Turned off by the system (another VPN chosen in Settings) or left so by an older build's failed join:
        // starting means enabling it again, while there's a membership to run
        guard (try? store.loadWithoutValidation()) != nil else { throw PacketTunnelControllerError.disabled }
        manager.isEnabled = true
      }
      Self.keepConnected(manager, usesGateway)
      try await save(manager)
      try await load(manager)
    }
    try manager.connection.startVPNTunnel()
    try await waitForConnection(manager, expected: .connected)
    UserDefaults.standard.set(false, forKey: Self.turnedOffKey)
  }

  /// `true` once the user turned Hub Network off on this device (`HubNet.joinNetwork(enabled: false)`), `false` from the
  /// next start on, whoever starts it (the switch, a join, an invitation); absent on devices that haven't started or
  /// stopped it since. A tunnel that's down while this isn't `true` was stopped by something else, such as an update
  static let turnedOffKey = "HubNet.tunnelTurnedOff"

  /// When this app last stopped the tunnel itself (to replace its profile, turn it off, leave): a tunnel that goes down
  /// soon after is one of those, which start it again or mean it to stay down
  static var stopRequested: ContinuousClock.Instant?

  /// The configuration kept loaded for `NEVPNStatusDidChange`, which reaches only connections of managers the app holds.
  /// Every controller drops its own after use, so a tunnel that went down while none was loaded went unnoticed: after
  /// a relaunch that ended the extension with the app (H-021), nothing started it again.
  private static var watched: NETunnelProviderManager?
  private static var configurationObserver: NSObjectProtocol?

  /// Keeps Hub Network's configuration loaded from now on, reloaded whenever a configuration changes, so the tunnel's
  /// status changes reach the app
  static func watchStatus() async {
    if configurationObserver == nil {
      configurationObserver = NotificationCenter.default.addObserver(
        forName: .NEVPNConfigurationChange, object: nil, queue: .main
      ) { _ in
        Task { @MainActor in watched = try? await PacketTunnelController().loadManager() }
      }
    }
    if watched == nil {
      watched = try? await PacketTunnelController().loadManager()
    }
  }

  /// Whether the extension's process ended while its tunnel ran: it records starting and `stopTunnel` (which a stop by
  /// this app, Settings or `scutil --nc stop` calls), not being killed along with the app or by an update
  static var extensionWasEnded: Bool {
    UserDefaults(suiteName: HubNetworkAppGroup.identifier)?.bool(forKey: "HubNet.extensionRunning") == true
  }

  /// Why the tunnel last went down: the system's error when it failed (`pluginFailed` when the extension ended),
  /// `nil` when it was stopped, by this app, Settings or `scutil --nc stop`
  func lastDisconnectError() async -> Error? {
    guard let manager = try? await loadManager() else { return nil }
    return await withCheckedContinuation { continuation in
      manager.connection.fetchLastDisconnectError { error in continuation.resume(returning: error) }
    }
  }

  func replaceAndStart(
    configuration: HubNetworkProfileConfiguration
  ) async throws {
    if let manager = try await loadManager(),
       manager.connection.status != .disconnected {
      // On Demand would start the old one again; installing sets it for the new one
      if manager.isOnDemandEnabled {
        Self.keepConnected(manager, false)
        try await save(manager)
        try await load(manager)
      }
      Self.stopRequested = .now
      manager.connection.stopVPNTunnel()
      try await waitForConnection(manager, expected: .disconnected)
    }
    try await install(configuration: configuration)
    try await start()
  }

  /// Stops the tunnel and waits until it is down (at most 15 seconds), so a join or start right after doesn't find
  /// it still disconnecting
  func stop() async {
    guard let manager = try? await loadManager() else { return }
    // On Demand would start it again
    if manager.isOnDemandEnabled {
      Self.keepConnected(manager, false)
      try? await save(manager)
    }
    guard manager.connection.status != .disconnected, manager.connection.status != .invalid else { return }
    Self.stopRequested = .now
    manager.connection.stopVPNTunnel()
    try? await waitForConnection(manager, expected: .disconnected)
  }

  /// Through another device's internet, the system keeps the tunnel up (VPN On Demand): it starts it again after the
  /// extension ends, a restart or a network change, without the app
  private static func keepConnected(_ manager: NETunnelProviderManager, _ enabled: Bool) {
    manager.onDemandRules = enabled ? [NEOnDemandRuleConnect()] : nil
    manager.isOnDemandEnabled = enabled
  }

  /// Waits for a tunnel that is going down to finish, at most 15 seconds
  func waitUntilDisconnected() async {
    guard let manager = try? await loadManager(), manager.connection.status == .disconnecting else { return }
    try? await waitForConnection(manager, expected: .disconnected)
  }

  /// Stops the tunnel, disables the system VPN profile and deletes the shared
  /// membership file.
  ///
  /// The profile itself stays installed: creating a new one shows the system
  /// "Add VPN Configurations" consent prompt, while reusing an existing one
  /// does not. `install(configuration:)` re-enables it.
  func remove() async throws {
    if let manager = try await loadManager() {
      if manager.isEnabled || manager.isOnDemandEnabled {
        Self.keepConnected(manager, false)
        manager.isEnabled = false
        try await save(manager)
      }
      Self.stopRequested = .now
      manager.connection.stopVPNTunnel()
    }
    try store.remove()
  }

  /// Deletes the system VPN profile. The next install asks for consent again.
  ///
  /// Only needed when the installed profile belongs to a differently signed
  /// build (macOS rejects it with a tunnel activation failure).
  func deleteSystemProfile() async throws {
    if let manager = try await loadManager() {
      Self.stopRequested = .now
      manager.connection.stopVPNTunnel()
      try await remove(manager)
    }
    self.manager = nil
    try store.remove()
  }

  /// Updates explicit gateway-serving intent in shared extension state.
  ///
  /// Caller must remove Hub advertisement before disabling and advertise only
  /// after this method succeeds.
  func setGatewayServing(_ enabled: Bool) async throws {
    let current = try store.load()
    let updated = current.withGatewayServing(enabled)
    try store.save(updated)

    guard let manager = try await loadManager() else {
      if enabled {
        try? store.save(current)
        throw PacketTunnelControllerError.notInstalled
      }
      return
    }
    guard manager.connection.status == .connected else {
      if enabled {
        try? store.save(current)
        throw PacketTunnelControllerError.notConnected
      }
      return
    }

    do {
      try await restart(manager)
      let status = try await providerGatewayStatus(manager)
      guard status == (enabled ? .available : .disabled) else {
        throw PacketTunnelControllerError.gatewayRuntimeUnavailable
      }
    } catch {
      try? store.save(current)
      try? await restart(manager)
      throw error
    }
  }

  func gatewayServingStatus() async -> GatewayServingState {
    let enabled = (try? store.load().servesGateway) == true
    return Self.gatewayServingStatus(enabled: enabled, tunnelStatus: await status)
  }

  func installedConfiguration() throws -> HubNetworkProfileConfiguration {
    try store.load()
  }

  func installedConfigurationForMigration() throws
    -> HubNetworkProfileConfiguration {
    try store.loadWithoutValidation()
  }

  func bootstrapReadiness() async throws -> AppleAppAgentReadinessAssertion {
    let response = try await sendBootstrapMessage(
      PacketTunnelBootstrapMessage(command: .readiness)
    )
    guard let readiness = response.readiness,
          readiness.tunnelInstanceId == response.tunnelInstanceId,
          readiness.generation == response.generation else {
      throw PacketTunnelControllerError.bootstrapResponseMismatch
    }
    return readiness
  }

  func bootstrapHealth(
    identity: PacketTunnelBootstrapIdentity
  ) async throws -> PacketTunnelBootstrapHealth {
    let response = try await sendBootstrapMessage(
      PacketTunnelBootstrapMessage(
        command: .health,
        tunnelInstanceId: identity.tunnelInstanceId,
        generation: identity.generation
      ),
      expected: identity
    )
    guard let health = response.health else {
      throw PacketTunnelControllerError.bootstrapRuntimeUnavailable
    }
    return health
  }

  /// Live online-inviter registration state from the extension. The owner
  /// waits for `registered == true` before issuing an invitation so the node
  /// accepts the joiner's `session.open`.
  func inviterStatus() async throws -> PacketTunnelInviterStatus {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    let request = try JSONEncoder().encode(GatewayProviderMessage(command: "inviterStatus"))
    let response = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(request) { data in
          guard let data else {
            continuation.resume(
              throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable
            )
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
    return try JSONDecoder().decode(PacketTunnelInviterStatus.self, from: response)
  }

  /// Gives the extension every network member's WireGuard key and overlay
  /// addresses. The hub host keeps one peer per member: members reach hub-server
  /// and shared ports only through it, after their bootstrap peer expires.
  func setMemberPeers(_ peers: [HubNetworkPeer]) async throws {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    struct Request: Codable {
      let command: String
      let peers: [HubNetworkPeer]
    }
    struct Response: Codable {
      let ok: Bool
    }
    let request = try JSONEncoder().encode(Request(command: "memberPeers", peers: peers))
    let response = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(request) { data in
          guard let data else {
            continuation.resume(
              throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable
            )
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
    _ = try JSONDecoder().decode(Response.self, from: response)
  }

  /// Hands `network/links` to the extension, which checks every grant against the hub key it pinned before it links
  func setLinks(_ links: HubNetworkPeerLinks) async throws {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    struct Request: Encodable {
      let command: String
      let links: HubNetworkPeerLinks
    }
    let request = try JSONEncoder().encode(Request(command: "links", links: links))
    _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(request) { data in
          guard let data else {
            continuation.resume(throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable)
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  /// Tells the running extension the cameras whose alerts it follows changed (the app's keychain item, Camera alerts.swift)
  func reloadCameraAlerts() async throws {
    _ = try await providerData("cameraAlerts")
  }

  /// The extension's links: presence at the coordinator and each linked device (NETTEST)
  /// Saves a renewed gateway grant and hands it to the running extension, which keeps its tunnel and flows; false
  /// when the extension doesn't take it (another gateway, not running), and the caller restarts the tunnel instead
  func renewGateway(configuration: HubNetworkProfileConfiguration) async -> Bool {
    guard await status == .connected, (try? store.load())?.gatewayGrant?.gatewayKey == configuration.gatewayGrant?.gatewayKey,
          (try? store.save(configuration)) != nil else { return false }
    return (try? await providerData("gatewayRenewed")) != nil
  }

  /// Where this device's traffic goes while it uses a gateway: `connected` (through it), `fallback` (its own network
  /// while the gateway doesn't answer), `blocking` or `disabled`
  func exitStatus() async throws -> Data {
    try await providerData("exitStatus")
  }

  /// The extension's gateway counters (`GatewayStats` in `gateway.go`) while this device serves its internet
  func gatewayStats() async throws -> Data {
    try await providerData("gatewayStats")
  }

  func linkStatus() async throws -> Data {
    try await providerData("linkStatus")
  }

  private func providerData(_ command: String) async throws -> Data {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    let request = try JSONEncoder().encode(GatewayProviderMessage(command: command))
    // An extension that stopped answering (one left running overnight on the hub's iPad) never calls back. The hub
    // client asks for `linkStatus` before every connection attempt, so without a limit it waited forever, Offline
    // until Hub was relaunched
    let answer = ProviderAnswer()
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
      answer.wait(continuation)
      Task {
        try? await Task.sleep(for: .seconds(Self.providerAnswerTimeout))
        answer.resume(throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable)
      }
      do {
        try session.sendProviderMessage(request) { data in
          guard let data else {
            answer.resume(throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable)
            return
          }
          answer.resume(returning: data)
        }
      } catch {
        answer.resume(throwing: error)
      }
    }
  }

  /// Seconds the extension gets to answer a status request
  static let providerAnswerTimeout: TimeInterval = 4

  func startNativeJoin(_ start: PacketTunnelNativeJoinStart) async throws
    -> PacketTunnelNativeJoinStatus {
    try await sendNativeJoinMessage(.init(
      command: .start, tunnelInstanceId: start.tunnelInstanceId,
      generation: start.generation, transactionId: start.transactionId,
      start: start
    ))
  }

  func nativeJoinStatus(
    transactionId: String,
    identity: PacketTunnelBootstrapIdentity
  ) async throws -> PacketTunnelNativeJoinStatus {
    try await sendNativeJoinMessage(.init(
      command: .status, tunnelInstanceId: identity.tunnelInstanceId,
      generation: identity.generation, transactionId: transactionId
    ))
  }

  func cancelNativeJoin(_ cancel: PacketTunnelNativeJoinCancel) async throws
    -> PacketTunnelNativeJoinStatus {
    try await sendNativeJoinMessage(.init(
      command: .cancel, tunnelInstanceId: cancel.tunnelInstanceId,
      generation: cancel.generation, transactionId: cancel.transactionId,
      cancel: cancel
    ))
  }

  func commitNativeJoin(_ commit: PacketTunnelNativeJoinCommit) async throws
    -> PacketTunnelNativeJoinStatus {
    try await sendNativeJoinMessage(.init(
      command: .commit, tunnelInstanceId: commit.tunnelInstanceId,
      generation: commit.generation, transactionId: commit.transactionId,
      commit: commit
    ))
  }

  static func gatewayServingStatus(
    enabled: Bool,
    tunnelStatus: PacketTunnelStatus
  ) -> GatewayServingState {
    guard enabled else { return .disabled }
    switch tunnelStatus {
    case .connected:
      return .available
    case .connecting, .reasserting:
      return .enabling
    case .disconnecting:
      return .disabling
    case .notInstalled, .disconnected, .invalid:
      return .unavailable
    }
  }

  private func loadManager() async throws -> NETunnelProviderManager? {
    if let manager { return manager }
    let result = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<
        UnsafeSendable<[NETunnelProviderManager]>,
        Error
      >) in
      NETunnelProviderManager.loadAllFromPreferences { managers, error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(
            returning: UnsafeSendable(value: managers ?? [])
          )
        }
      }
    }
    let managers = result.value
    let manager = managers.first {
      ($0.protocolConfiguration as? NETunnelProviderProtocol)?
        .providerBundleIdentifier == Self.providerBundleIdentifier
    }
    self.manager = manager
    return manager
  }

  private func save(_ manager: NETunnelProviderManager) async throws {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Void, Error>) in
      manager.saveToPreferences { error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  private func load(_ manager: NETunnelProviderManager) async throws {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Void, Error>) in
      manager.loadFromPreferences { error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  private func remove(_ manager: NETunnelProviderManager) async throws {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Void, Error>) in
      manager.removeFromPreferences { error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume()
        }
      }
    }
  }

  private func waitForConnection(
    _ manager: NETunnelProviderManager,
    expected: NEVPNStatus
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    var observedTransition = false
    while ContinuousClock.now < deadline {
      let status = manager.connection.status
      if status == expected { return }
      if status == .connecting || status == .reasserting
        || status == .disconnecting {
        observedTransition = true
      }
      if status == .invalid
        || (expected == .connected && observedTransition && status == .disconnected) {
        throw PacketTunnelControllerError.tunnelActivationFailed
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw PacketTunnelControllerError.tunnelActivationTimedOut
  }

  private func restart(_ manager: NETunnelProviderManager) async throws {
    Self.stopRequested = .now
    manager.connection.stopVPNTunnel()
    try await waitForConnection(manager, expected: .disconnected)
    try manager.connection.startVPNTunnel()
    try await waitForConnection(manager, expected: .connected)
  }

  private func providerGatewayStatus(
    _ manager: NETunnelProviderManager
  ) async throws -> GatewayServingState {
    guard let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.gatewayRuntimeUnavailable
    }
    let request = try JSONEncoder().encode(
      GatewayProviderMessage(command: "gatewayStatus")
    )
    let response = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(request) { data in
          guard let data else {
            continuation.resume(
              throwing: PacketTunnelControllerError.gatewayRuntimeUnavailable
            )
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
    return try JSONDecoder().decode(GatewayProviderStatus.self, from: response).state
  }

  private func sendBootstrapMessage(
    _ message: PacketTunnelBootstrapMessage,
    expected: PacketTunnelBootstrapIdentity? = nil
  ) async throws -> PacketTunnelBootstrapResponse {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    let responseData = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(try JSONEncoder().encode(message)) { data in
          guard let data else {
            continuation.resume(
              throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable
            )
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
    let response = try JSONDecoder().decode(
      PacketTunnelBootstrapResponse.self,
      from: responseData
    )
    guard response.version == PacketTunnelBootstrapMessage.version,
          response.command == message.command else {
      throw PacketTunnelControllerError.bootstrapResponseMismatch
    }
    if let expected {
      guard response.tunnelInstanceId == expected.tunnelInstanceId,
            response.generation == expected.generation else {
        throw PacketTunnelControllerError.bootstrapResponseMismatch
      }
    }
    return response
  }

  private func sendNativeJoinMessage(
    _ message: PacketTunnelNativeJoinMessage
  ) async throws -> PacketTunnelNativeJoinStatus {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    let data = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(try JSONEncoder().encode(message)) { data in
          guard let data else {
            continuation.resume(
              throwing: PacketTunnelControllerError.bootstrapRuntimeUnavailable
            )
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
    let response: PacketTunnelNativeJoinResponse
    do {
      response = try JSONDecoder().decode(PacketTunnelNativeJoinResponse.self, from: data)
    } catch {
      print("[HN9XX] native-join response decode failed: \(error)")
      print("[HN9XX] raw response: \(data.base64EncodedString())")
      throw error
    }
    guard response.version == PacketTunnelNativeJoinMessage.version,
          response.command == message.command,
          response.transactionId == message.transactionId,
          response.tunnelInstanceId == message.tunnelInstanceId,
          response.generation == message.generation,
          response.status.transactionId == message.transactionId,
          response.status.tunnelInstanceId == message.tunnelInstanceId,
          response.status.generation == message.generation else {
      throw PacketTunnelControllerError.bootstrapResponseMismatch
    }
    return response.status
  }

#if DEBUG
  /// Pulls the extension's in-memory diagnostics buffer (acceptance use).
  /// Returns nil when the tunnel is not connected.
  func extensionDiagnostics() async -> String? {
    guard let manager = try? await loadManager(),
          let session = manager.connection as? NETunnelProviderSession else {
      return nil
    }
    // A freshly loaded manager's connection starts `.connecting`; give it a
    // moment to attach to the live tunnel before giving up.
    for _ in 0..<20 {
      if manager.connection.status == .connected { break }
      try? await Task.sleep(for: .milliseconds(100))
    }
    guard manager.connection.status == .connected else { return nil }
    return await withCheckedContinuation { continuation in
      do {
        try session.sendProviderMessage(Data("hn9xx-diag".utf8)) { data in
          continuation.resume(returning: data.flatMap { String(data: $0, encoding: .utf8) })
        }
      } catch {
        continuation.resume(returning: nil)
      }
    }
  }

  /// Signed-host acceptance probe for shared Keychain access.
  ///
  /// Response contains only public key and signature. No private key bytes
  /// cross the provider-message boundary.
  func keychainProof() async throws -> KeychainProof {
    guard let manager = try await loadManager(),
          manager.connection.status == .connected,
          let session = manager.connection as? NETunnelProviderSession else {
      throw PacketTunnelControllerError.notConnected
    }
    let response = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Data, Error>) in
      do {
        try session.sendProviderMessage(
          try JSONEncoder().encode(GatewayProviderMessage(command: "keychainProof"))
        ) { data in
          guard let data else {
            continuation.resume(
              throwing: PacketTunnelControllerError.gatewayRuntimeUnavailable
            )
            return
          }
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
    return try JSONDecoder().decode(KeychainProof.self, from: response)
  }
#endif

  static func status(for status: NEVPNStatus) -> PacketTunnelStatus {
    switch status {
    case .invalid: .invalid
    case .disconnected: .disconnected
    case .connecting: .connecting
    case .connected: .connected
    case .reasserting: .reasserting
    case .disconnecting: .disconnecting
    @unknown default: .invalid
    }
  }
}
#else
/// Where there's no NetworkExtension (Linux, Windows) there is no Hub Network tunnel in the app: making a controller
/// fails, so every `try? PacketTunnelController()` is nil and the network pages show Hub Network as unavailable.
/// The same API, so the code around it builds unchanged.
@MainActor
final class PacketTunnelController: PacketTunnelControlling {
  static let providerBundleIdentifier = "dev.v57.Hub.PacketTunnelExtension"
  static let localizedDescription = "Hub Network"
  static let turnedOffKey = "HubNet.tunnelTurnedOff"
  private static var unavailable: PacketTunnelControllerError { .bootstrapRuntimeUnavailable }

  init(store: HubNetworkProfileStore) {}
  convenience init() throws { throw Self.unavailable }

  var isOnDemandEnabled: Bool { get async { false } }
  var status: PacketTunnelStatus { get async { .notInstalled } }
  func install(configuration: HubNetworkProfileConfiguration) async throws { throw Self.unavailable }
  func stageNativeJoinMembership(configuration: HubNetworkProfileConfiguration) throws { throw Self.unavailable }
  func start() async throws { throw Self.unavailable }
  func replaceAndStart(configuration: HubNetworkProfileConfiguration) async throws { throw Self.unavailable }
  func stop() async {}
  static var stopRequested: ContinuousClock.Instant?
  func lastDisconnectError() async -> Error? { nil }
  func waitUntilDisconnected() async {}
  func remove() async throws {}
  func deleteSystemProfile() async throws {}
  func setGatewayServing(_ enabled: Bool) async throws { throw Self.unavailable }
  func gatewayServingStatus() async -> GatewayServingState { .unavailable }
  func installedConfiguration() throws -> HubNetworkProfileConfiguration { throw Self.unavailable }
  func installedConfigurationForMigration() throws -> HubNetworkProfileConfiguration { throw Self.unavailable }
  func bootstrapReadiness() async throws -> AppleAppAgentReadinessAssertion { throw Self.unavailable }
  func bootstrapHealth(identity: PacketTunnelBootstrapIdentity) async throws -> PacketTunnelBootstrapHealth {
    throw Self.unavailable
  }
  func inviterStatus() async throws -> PacketTunnelInviterStatus { throw Self.unavailable }
  func setMemberPeers(_ peers: [HubNetworkPeer]) async throws { throw Self.unavailable }
  func setLinks(_ links: HubNetworkPeerLinks) async throws { throw Self.unavailable }
  func renewGateway(configuration: HubNetworkProfileConfiguration) async -> Bool { false }
  func exitStatus() async throws -> Data { throw Self.unavailable }
  func gatewayStats() async throws -> Data { throw Self.unavailable }
  func linkStatus() async throws -> Data { throw Self.unavailable }
  func extensionDiagnostics() async -> String? { nil }
#if DEBUG
  func keychainProof() async throws -> KeychainProof { throw Self.unavailable }
#endif

  static func gatewayServingStatus(enabled: Bool, tunnelStatus: PacketTunnelStatus) -> GatewayServingState {
    enabled ? .unavailable : .disabled
  }
}
#endif

/// The continuation of a provider message, resumed by whichever comes first: the extension's answer or the timeout
private final class ProviderAnswer: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Data, Error>?

  func wait(_ continuation: CheckedContinuation<Data, Error>) {
    lock.withLock { self.continuation = continuation }
  }

  func resume(returning data: Data) {
    take()?.resume(returning: data)
  }

  func resume(throwing error: Error) {
    take()?.resume(throwing: error)
  }

  private func take() -> CheckedContinuation<Data, Error>? {
    lock.withLock {
      defer { continuation = nil }
      return continuation
    }
  }
}

enum PacketTunnelControllerError: Error, Equatable {
  case notInstalled
  case disabled
  case notConnected
  case gatewayRuntimeUnavailable
  case bootstrapRuntimeUnavailable
  case bootstrapResponseMismatch
  case tunnelActivationFailed
  case tunnelActivationTimedOut
}

extension PacketTunnelControllerError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .notInstalled:
      "Hub Network profile is not installed."
    case .disabled:
      "Hub Network profile is disabled."
    case .notConnected:
      "Connect to Hub Network before changing Internet Gateway."
    case .gatewayRuntimeUnavailable:
      "Internet Gateway could not start in the network extension."
    case .bootstrapRuntimeUnavailable:
      "Hub Network extension is unavailable."
    case .bootstrapResponseMismatch:
      "Hub Network extension returned an invalid response."
    case .tunnelActivationFailed:
      "Hub Network connection failed."
    case .tunnelActivationTimedOut:
      "Hub Network connection timed out."
    }
  }
}

private struct GatewayProviderMessage: Codable, Sendable {
  let command: String
}

private struct GatewayProviderStatus: Codable, Sendable {
  let state: GatewayServingState
}

#if DEBUG
struct KeychainProof: Codable, Sendable {
  static let message = Data("hub-network/readiness-keychain-proof/v1".utf8)
  let publicKey: String
  let signature: String
}
#endif

private struct UnsafeSendable<Value>: @unchecked Sendable {
  let value: Value
}

/// `network/links` as the hub sends it (Core/HubServer `PeerLinks.swift`), passed to the extension with this device's list
struct HubNetworkPeerLinks: Codable, Equatable, Sendable {
  struct Grant: Codable, Equatable, Sendable {
    struct Side: Codable, Equatable, Sendable {
      let key: String
      let wireGuardKey: String
      let member: String
      let addresses: [String]
    }
    struct Port: Codable, Equatable, Sendable {
      let `protocol`: String
      let port: UInt16
    }
    let version: Int
    let grantId: String
    let hubKey: String
    let hubNetworkId: String
    let purpose: String
    let a: Side
    let b: Side
    let aViaB: [String]
    let bViaA: [String]
    let aToB: [Port]
    let bToA: [Port]
    let issuedAt: String
    let expiresAt: String
    let signature: String
  }
  let version: Int
  let hubKey: String
  let hubNetworkId: String
  let coordinator: String
  let hubHost: Bool
  let grants: [Grant]
  /// What this device lets open (`DevicePorts`), set here and never taken from the Hub
  var devicePorts: [Grant.Port]? = nil
  /// What this device and its Hub share, so the coordinator says nothing about either to anyone else. Passed on as is
  var presenceSecret: String? = nil
}

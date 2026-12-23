//
//  HubNetLibrary.swift
//  Hub
//
//  Hub Network on Android: the hub-net agent (Network/hub-net, Go) runs in this app's process, as `libhubnet.so`,
//  with WireGuard of its own (wireguard-go) on the tunnel Android gives an app that the user lets set up a VPN. The app
//  drives it through its command socket, as the service on Linux; the socket and what the agent keeps (each network's
//  WireGuard and service keys) are in the app's own storage, which no other app can read.
//
//  The agent starts when it's needed: with a network this device is on, or the first one it joins. Android gives an
//  app one tunnel, so one hub's network is on at a time, as on iPhone; turning another on pauses the first.
//
//  Not here: `.hub.invalid` names (Android has no DNS for one suffix).
//

#if os(Android)
import Android
import Foundation
import HubService
import PlatformVPN
import VaultHub

enum HubNetLibrary {
  /// Everything the agent keeps
  static let folder = URL.homeDirectory.appendingPathComponent("net", isDirectory: true)
  static var commandSocket: String { folder.appendingPathComponent("command.sock").path }
  /// Where the hub this app runs asks who its machine's agent is
  static var agentSocket: String { folder.appendingPathComponent("agent.sock").path }

  /// Whether the app was built with the agent
  static let isIncluded = library != nil

  private typealias Open = @convention(c) (
    UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32
  ) -> Int32
  private typealias Close = @convention(c) () -> Void
  private typealias Protect = @convention(c) (Int32) -> Void
  private typealias Log = @convention(c) (UnsafePointer<CChar>?) -> Void
  private typealias DNS = @convention(c) (UnsafeMutablePointer<CChar>?, Int32) -> Void
  private typealias Start = @convention(c) (
    UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<UInt8>, Open, Close, Protect, DNS, Log
  ) -> Void

  /// Not loaded until the first call: the Go runtime takes memory of its own
  nonisolated(unsafe) private static let handle = dlopen("libhubnet.so", RTLD_NOW)
  private static let library: String? = {
    // Beside this app's library, without loading it
    var info = Dl_info()
    guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
    let path = URL(fileURLWithPath: String(cString: name)).deletingLastPathComponent().appendingPathComponent("libhubnet.so").path
    return FileManager.default.fileExists(atPath: path) ? path : nil
  }()

  private static var hasMemberships: Bool {
    let memberships = folder.appendingPathComponent("memberships").path
    return (try? FileManager.default.contentsOfDirectory(atPath: memberships))?.isEmpty == false
  }

  @MainActor private static var starting: Task<Void, Error>?

  /// Before a command. `false`: there's nothing to ask, as the agent has no networks and `command` makes none.
  static func prepare(for command: String) async throws -> Bool {
    let needsTunnel = ["join", "local", "resume"].contains(command)
    guard await starting != nil || needsTunnel || hasMemberships else { return false }
    if needsTunnel, !VPNTunnel.isAllowed {
      guard await VPNTunnel.requestAccess() else { throw HubNetError.vpnNotAllowed }
    }
    try await start()
    return true
  }

  /// Once, for whoever asks meanwhile too
  @MainActor private static func start() async throws {
    let task = starting ?? Task { try await run() }
    starting = task
    do { try await task.value } catch {
      starting = nil
      throw error
    }
  }

  @MainActor private static func run() async throws {
    guard let device = DeviceIdentity.app, let handle, let symbol = dlsym(handle, "HubNetStart") else {
      throw HubNetDaemon.Failure.notRunning("no agent")
    }
    let seed = try HubKey(keyFile: device.key.keyChain.keyFile).seed
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? FileManager.default.removeItem(atPath: commandSocket)
    setenv("HUB_NET_AGENT_SOCKET", agentSocket, 1)
    VPNTunnel.onRevoke {
      // The user turned the VPN off in Settings, or another app's took its place: as if turned off here
      Task {
        let agent = HubNetDaemon()
        for membership in (try? await agent.list()) ?? [] where membership.status != .paused {
          try? await agent.setPaused(true, alias: membership.alias)
        }
        await HubNets.main.refresh()
      }
    }
    let start = unsafeBitCast(symbol, to: Start.self)
    let arguments = ["-state-dir", folder.path, "-socket", commandSocket].joined(separator: "\n")
    [UInt8](seed).withUnsafeBufferPointer { seed in
      start(
        arguments, device.name ?? AppDevice.name, seed.baseAddress!,
        { addresses, routes, dns, mtu in
          guard let addresses, let routes, let dns else { return -1 }
          return VPNTunnel.open(
            name: "Hub Network", addresses: String(cString: addresses).split(separator: " ").map(String.init),
            routes: String(cString: routes).split(separator: " ").map(String.init),
            dns: String(cString: dns).split(separator: " ").map(String.init), mtu: Int(mtu)) ?? -1
        },
        { VPNTunnel.close() },
        { socket in VPNTunnel.protect(socket) },
        { text, size in
          guard let text else { return }
          _ = strlcpy(text, VPNTunnel.systemDNS.joined(separator: " "), Int(size))
        },
        { line in
#if DEBUG
          if let line { print("[HubNet] \(String(cString: line))") }
#endif
        })
    }
    // Its socket is there once it has read its networks
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: commandSocket) {
      try await Task.sleep(for: .milliseconds(50))
    }
  }
}
#endif

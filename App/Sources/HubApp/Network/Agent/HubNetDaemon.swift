//
//  HubNetDaemon.swift
//  Hub
//
//  The hub-net agent (Network/hub-net, Go) is this device's Hub Network where there's no NetworkExtension: on Linux
//  it runs as a privileged service with kernel WireGuard, on Windows as a LocalSystem service with WireGuardNT, on
//  Android inside the app (`HubNetLibrary`). The app talks to its command socket, the same requests its CLI sends
//  (`hub-net join|local|leave|list|vpn`): JSON in an
//  HTTP POST to /v1/command over a Unix socket, or on Windows over the named pipe `\\.\pipe\hub-net-command`.
//
//  On Linux the service's socket is `/var/lib/hub-net/command.sock`, for root only, unless it was started to share it
//  with a group (`hub-net -socket /run/hub-net/command.sock -socket-group hub-net`); a member of that group runs the
//  app. On Windows the pipe admits SYSTEM and elevated Administrators, and the group the service was installed with
//  (`hub-net -socket-group hub-net service install`). `HUB_NET_COMMAND_SOCKET` names another socket or pipe.
//

import Foundation
import HubService
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(Darwin)
import Darwin
#elseif os(Windows)
import WinSDK
#endif

/// The hub-net agent's command socket
struct HubNetDaemon: Sendable {
  /// One hub this device is on through the agent, as `hub-net list` shows it
  struct Membership: Decodable, Equatable, Sendable {
    enum Status: String, Decodable, Sendable {
      case starting, connected, disconnected, error, stopping
      /// Kept with its keys and address, without a tunnel (`hub-net pause`)
      case paused
    }
    /// The membership's id: the invitation's token id, `local-…` for the hub on this machine
    let id: String
    /// The name `hub-net leave` takes, from the hub's name
    let alias: String
    /// The hub's name
    let header: String
    let status: Status
    let error: String?
    let nodeUrl: String?
    let gatewayAllowed: Bool
    let overlayIpv4: String?
    let overlayIpv6: String?
    /// Where the membership reaches the hub (a `ws://` URL), as the agent recorded it at the join
    let hubAddress: String?
    /// The device whose internet this one uses, as the agent keeps it
    let internet: Internet?

    struct Internet: Decodable, Equatable, Sendable {
      let gatewayKey: String
      let fallBack: Bool?
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      id = try container.decode(String.self, forKey: .id)
      alias = try container.decode(String.self, forKey: .alias)
      header = try container.decodeIfPresent(String.self, forKey: .header) ?? alias
      // A status this app doesn't know yet reads as starting
      status = (try? container.decode(Status.self, forKey: .status)) ?? .starting
      error = try container.decodeIfPresent(String.self, forKey: .error)
      nodeUrl = try container.decodeIfPresent(String.self, forKey: .nodeUrl)
      gatewayAllowed = try container.decodeIfPresent(Bool.self, forKey: .gatewayAllowed) ?? false
      overlayIpv4 = try container.decodeIfPresent(String.self, forKey: .overlayIpv4)
      overlayIpv6 = try container.decodeIfPresent(String.self, forKey: .overlayIpv6)
      hubAddress = try container.decodeIfPresent(String.self, forKey: .hubAddress)
      internet = try container.decodeIfPresent(Internet.self, forKey: .internet)
    }

    private enum CodingKeys: String, CodingKey {
      case id, alias, header, status, error, nodeUrl, gatewayAllowed, overlayIpv4, overlayIpv6, hubAddress, internet
    }
  }

  /// What `join` and `local` made
  struct Joined: Decodable, Sendable {
    struct Record: Decodable, Sendable {
      let id: String
      let alias: String
      let header: String
      /// The hub's address: `ws://<its overlay address>:1997` for a joined hub
      let hubAddress: String?
      let canonicalIpv4: String?
      let canonicalIpv6: String?
      let local: Bool?

      init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        alias = try container.decode(String.self, forKey: .alias)
        header = try container.decodeIfPresent(String.self, forKey: .header) ?? alias
        // Any JSON value in the agent; the CLI and the app always give a string
        hubAddress = try? container.decodeIfPresent(String.self, forKey: .hubAddress)
        canonicalIpv4 = try container.decodeIfPresent(String.self, forKey: .canonicalIpv4)
        canonicalIpv6 = try container.decodeIfPresent(String.self, forKey: .canonicalIpv6)
        local = try container.decodeIfPresent(Bool.self, forKey: .local)
      }

      private enum CodingKeys: String, CodingKey {
        case id, alias, header, hubAddress, canonicalIpv4, canonicalIpv6, local
      }
    }
    let record: Record
    /// The hub's machine on the overlay, for a joined hub
    let virtualHost: String?
    let virtualIp: String?
  }

  enum Failure: LocalizedError, Equatable {
    /// No socket, or nothing listening on it
    case notRunning(String)
    /// The socket is there but this user may not use it
    case notPermitted(String)
    /// The agent answered with an error
    case refused(String)
    case malformed

    var errorDescription: String? {
      switch self {
      case .notRunning:
        "Hub Network runs through the hub-net service here, and it isn’t running. Start it, then try again."
      case .notPermitted:
        "This user may not use the hub-net service. Add it to the service’s group (hub-net), then sign in again."
      case .refused(let message):
        message
      case .malformed:
        "The hub-net service gave an answer Hub doesn’t understand. Update hub-net and Hub."
      }
    }
  }

  let socketPath: String

  /// The socket `HUB_NET_COMMAND_SOCKET` names, else the shared one under /run, else the service's own (on Windows
  /// the service's pipe)
  static var defaultSocketPath: String {
    if let path = ProcessInfo.processInfo.environment["HUB_NET_COMMAND_SOCKET"], !path.isEmpty { return path }
#if os(Windows)
    return #"\\.\pipe\hub-net-command"#
#elseif os(Android)
    return HubNetLibrary.commandSocket
#else
    let shared = "/run/hub-net/command.sock"
    return FileManager.default.fileExists(atPath: shared) ? shared : "/var/lib/hub-net/command.sock"
#endif
  }

  init(socketPath: String = Self.defaultSocketPath) {
    self.socketPath = socketPath
  }

  // MARK: Commands

  func list() async throws -> [Membership] {
    try await command(Request(command: "list"), timeout: 10).items ?? []
  }

  /// Joins a hub's network with an invitation (`hub://join/…` or its code). The agent meets the inviting device
  /// directly, which can take a while, and when the hub holds the device for an owner's approval it waits for that
  /// too, until the invitation's admission ends (10 minutes at most): `joinStatus` gives the code to compare meanwhile.
  func join(invitation: String, deviceScope: String?) async throws -> Joined {
    try await alone {
      guard let joined = try await command(Request(command: "join", code: invitation, deviceScope: deviceScope), timeout: 13 * 60).joined else {
        throw Failure.malformed
      }
      return joined
    }
  }

  /// The safety code of the join of `invitation` while the hub holds the device for an owner's approval, else nil
  func joinStatus(invitation: String) async throws -> String? {
    try await command(Request(command: "joinStatus", code: invitation), timeout: 10).approvalCode
  }

  /// Makes the agent the network agent of the hub that runs on this machine, at `address`
  func local(address: String) async throws -> Joined {
    try await alone {
      guard let joined = try await command(Request(command: "local", address: address), timeout: 30).joined else {
        throw Failure.malformed
      }
      return joined
    }
  }

  /// Leaves a hub's network; leaving one this device isn't on does nothing
  func leave(alias: String) async throws {
    _ = try await command(Request(command: "leave", alias: alias), timeout: 30)
  }

  /// Takes the tunnel down and keeps the membership (`hub-net pause`), or brings it back (`resume`)
  func setPaused(_ paused: Bool, alias: String) async throws {
    let request = Request(command: paused ? "pause" : "resume", alias: alias)
    if paused {
      _ = try await command(request, timeout: 30)
    } else {
      _ = try await alone(except: alias) { try await command(request, timeout: 30) }
    }
  }

  /// Lets the hub's devices use this device's internet, or stops
  func setGateway(alias: String, allowed: Bool) async throws {
    _ = try await command(Request(command: allowed ? "vpnAllow" : "vpnRemove", alias: alias), timeout: 30)
  }

  /// Sends this device's internet through a device of the hub, or with `nil` through its own again. Returns once it
  /// goes there. `fallsBack`: its own meanwhile when that device doesn't answer. An agent that can't (Linux and Windows
  /// for now) refuses.
  func setInternet(through gatewayKey: String?, fallsBack: Bool, alias: String) async throws {
    var request = Request(command: gatewayKey == nil ? "internetStop" : "internetUse", alias: alias)
    request.gatewayKey = gatewayKey
    request.fallBack = gatewayKey == nil ? nil : fallsBack
    _ = try await command(request, timeout: 40)
  }

  /// Shares a port of this device with the hub's devices (TCP and UDP), or stops
  func setPort(_ port: UInt16, open: Bool, alias: String) async throws {
    _ = try await command(Request(command: open ? "open" : "close", alias: alias, port: port), timeout: 30)
  }

  /// The agent's signature for a server of this app that a hub's devices may reach: `sign` proves the app's key on
  /// that hub, as a service does on the agent's own socket (`hub-service`'s `LocalNetworkAgent`)
  func attestation(
    for share: NetworkShare, serviceKey: String, alias: String, sign: (String) async throws -> String
  ) async throws -> AgentAttestation {
    var proof = ShareProof(serviceKey: serviceKey, shareName: share.name, protocol: share.protocol, target: share.target)
    var request = Request(command: "challenge", alias: alias)
    request.challenge = proof
    guard let nonce = try await command(request, timeout: 10).nonce else { throw Failure.malformed }
    proof.signature = try await sign(nonce)
    request = Request(command: "attest", alias: alias)
    request.attest = proof
    guard let attestation = try await command(request, timeout: 10).attestation else { throw Failure.malformed }
    return attestation
  }

  // MARK: Transport

  private struct ShareProof: Encodable {
    let serviceKey: String
    let shareName: String
    let `protocol`: NetworkProtocol
    let target: LocalTarget
    var signature: String?
  }

  private struct Request: Encodable {
    var version = 1
    let command: String
    var code: String?
    /// What this app's device key on that hub is derived from: the agent takes the same, so both are one device there
    var deviceScope: String?
    var address: String?
    var alias: String?
    var port: UInt16?
    var gatewayKey: String?
    var fallBack: Bool?
    var challenge: ShareProof?
    var attest: ShareProof?
  }

  private struct Response: Decodable {
    let joined: Joined?
    let items: [Membership]?
    let approvalCode: String?
    let nonce: String?
    let attestation: AgentAttestation?
    let error: String?
  }

  /// The network another one took the device's one tunnel from (Android), which comes back when the user leaves that
  /// one (`HubNet.leaveNetwork`)
  static var displaced: String? {
    get { UserDefaults.standard.string(forKey: "HubNet.agent.displaced") }
    set { UserDefaults.standard.set(newValue, forKey: "HubNet.agent.displaced") }
  }

  /// Runs `body` with the device's other networks off: Android gives the app one tunnel. They come back when it fails.
  private func alone<Value>(except alias: String? = nil, _ body: () async throws -> Value) async throws -> Value {
#if os(Android)
    let others = try await list().filter { $0.status != .paused && $0.alias != alias }
    for other in others { _ = try await command(Request(command: "pause", alias: other.alias), timeout: 30) }
    do {
      let value = try await body()
      if let other = others.first { Self.displaced = other.alias }
      return value
    } catch {
      for other in others { _ = try? await command(Request(command: "resume", alias: other.alias), timeout: 30) }
      throw error
    }
#else
    return try await body()
#endif
  }

  private func command(_ request: Request, timeout: Int) async throws -> Response {
#if os(Android)
    guard try await HubNetLibrary.prepare(for: request.command) else {
      return Response(joined: nil, items: [], approvalCode: nil, nonce: nil, attestation: nil, error: nil)
    }
#endif
    let body = try JSONEncoder().encode(request)
    let path = socketPath
    let data = try await Task.detached {
      try HubNetDaemon.post(body, path: "/v1/command", socket: path, timeout: timeout)
    }.value
    let response: Response
    do {
      response = try JSONDecoder().decode(Response.self, from: data)
    } catch {
      throw Failure.malformed
    }
    if let error = response.error, !error.isEmpty { throw Failure.refused(error) }
    return response
  }

  private static func request(_ body: Data, path: String) -> Data {
    var message = Data(
      "POST \(path) HTTP/1.1\r\nHost: hub-net\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        .utf8)
    message.append(body)
    return message
  }

#if os(Windows)
  /// One HTTP/1.1 request over the service's named pipe, blocking: the response's body. The pipe is opened at the
  /// Identification level, so the service can tell who asks but can't act as this user.
  private static func post(_ body: Data, path: String, socket pipePath: String, timeout: Int) throws -> Data {
    let handle = try openPipe(pipePath, timeout: timeout)
    defer { CloseHandle(handle) }
    let message = request(body, path: path)
    try message.withUnsafeBytes { raw in
      var sent = 0
      while sent < raw.count {
        var written: DWORD = 0
        guard WriteFile(handle, raw.baseAddress! + sent, DWORD(raw.count - sent), &written, nil), written > 0 else {
          throw Failure.notRunning(windowsError(GetLastError()))
        }
        sent += Int(written)
      }
    }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
      var count: DWORD = 0
      if !ReadFile(handle, &buffer, DWORD(buffer.count), &count, nil) {
        let code = GetLastError()
        // The service closes its end after the response (Connection: close)
        if code == DWORD(ERROR_BROKEN_PIPE) || code == DWORD(ERROR_PIPE_NOT_CONNECTED) { break }
        if code == DWORD(ERROR_MORE_DATA) { response.append(contentsOf: buffer[0..<Int(count)]); continue }
        throw Failure.notRunning(windowsError(code))
      }
      if count == 0 { break }
      response.append(contentsOf: buffer[0..<Int(count)])
      guard response.count < 4 * 1024 * 1024 else { throw Failure.malformed }
    }
    return try httpBody(response)
  }

  private static func openPipe(_ pipePath: String, timeout: Int) throws -> HANDLE {
    let deadline = ContinuousClock.now.advanced(by: .seconds(min(timeout, 10)))
    while true {
      let handle = pipePath.withCString(encodedAs: UTF16.self) {
        CreateFileW(
          $0, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE), 0, nil, DWORD(OPEN_EXISTING),
          // SECURITY_IDENTIFICATION, a macro Swift doesn't import: SecurityIdentification << 16
          DWORD(SECURITY_SQOS_PRESENT) | (DWORD(SecurityIdentification.rawValue) << 16), nil)
      }
      if let handle, handle != INVALID_HANDLE_VALUE { return handle }
      let code = GetLastError()
      // Every instance is serving another request: wait for one
      if code == DWORD(ERROR_PIPE_BUSY), ContinuousClock.now < deadline {
        _ = pipePath.withCString(encodedAs: UTF16.self) { WaitNamedPipeW($0, 1000) }
        continue
      }
      throw code == DWORD(ERROR_ACCESS_DENIED) ? Failure.notPermitted(windowsError(code)) : Failure.notRunning(windowsError(code))
    }
  }

  private static func windowsError(_ code: DWORD) -> String {
    "Windows error \(code)"
  }
#else
  /// One HTTP/1.1 request over the Unix socket, blocking: the response's body
  private static func post(_ body: Data, path: String, socket socketPath: String, timeout: Int) throws -> Data {
    let fd = try openSocket(socketPath, timeout: timeout)
    defer { close(fd) }
    let message = request(body, path: path)
    try message.withUnsafeBytes { raw in
      var sent = 0
      while sent < raw.count {
        let count = sendBytes(fd, raw.baseAddress! + sent, raw.count - sent)
        guard count > 0 else { throw Failure.notRunning(String(cString: strerror(errno))) }
        sent += count
      }
    }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
      let count = read(fd, &buffer, buffer.count)
      if count == 0 { break }
      guard count > 0 else {
        if errno == EINTR { continue }
        throw Failure.notRunning(String(cString: strerror(errno)))
      }
      response.append(contentsOf: buffer[0..<count])
      guard response.count < 4 * 1024 * 1024 else { throw Failure.malformed }
    }
    return try httpBody(response)
  }

  private static func openSocket(_ socketPath: String, timeout: Int) throws -> Int32 {
#if os(Linux)
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
#else
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
#endif
    guard fd >= 0 else { throw Failure.notRunning(String(cString: strerror(errno))) }
    var interval = timeval(tv_sec: timeout, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
#if canImport(Darwin)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
#endif
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      close(fd)
      throw Failure.notRunning("socket path too long")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
#if canImport(Darwin)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
#endif
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else {
      let code = errno
      close(fd)
      let reason = String(cString: strerror(code))
      throw code == EACCES || code == EPERM ? Failure.notPermitted(reason) : Failure.notRunning(reason)
    }
    return fd
  }

  private static func sendBytes(_ fd: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
#if os(Linux)
    send(fd, pointer, count, Int32(MSG_NOSIGNAL))
#else
    send(fd, pointer, count, 0)
#endif
  }
#endif

  /// The body of an HTTP/1.1 response, de-chunked; any status (the agent answers errors as JSON with 400)
  static func httpBody(_ response: Data) throws -> Data {
    let separator = Data("\r\n\r\n".utf8)
    guard let end = response.range(of: separator),
          let head = String(data: response[..<end.lowerBound], encoding: .utf8) else { throw Failure.malformed }
    let lines = head.components(separatedBy: "\r\n")
    guard lines.first?.hasPrefix("HTTP/1.") == true else { throw Failure.malformed }
    let chunked = lines.dropFirst().contains {
      let parts = $0.split(separator: ":", maxSplits: 1)
      return parts.count == 2 && parts[0].lowercased() == "transfer-encoding"
        && parts[1].lowercased().contains("chunked")
    }
    let body = Data(response[end.upperBound...])
    guard chunked else { return body }
    var result = Data()
    var index = body.startIndex
    let lineEnd = Data("\r\n".utf8)
    while let sizeEnd = body.range(of: lineEnd, in: index..<body.endIndex) {
      let sizeText = String(decoding: body[index..<sizeEnd.lowerBound], as: UTF8.self)
        .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
      guard let size = Int(sizeText, radix: 16) else { throw Failure.malformed }
      if size == 0 { break }
      let start = sizeEnd.upperBound
      guard body.distance(from: start, to: body.endIndex) >= size else { throw Failure.malformed }
      let stop = body.index(start, offsetBy: size)
      result.append(body[start..<stop])
      index = body.index(stop, offsetBy: 2, limitedBy: body.endIndex) ?? body.endIndex
    }
    return result
  }
}

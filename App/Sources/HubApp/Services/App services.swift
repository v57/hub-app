//
//  Video encoder service.swift
//  Hub
//
//  Created by Linux on 19.07.25.
//

import Channel
import Foundation
import Observation
#if canImport(AVFoundation)
import AVFoundation
#endif
import HubService
import HubUI
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// RFC 3986 unreserved characters, matching Go's `url.QueryEscape` so the
/// signed `?e=` query round-trips through hub-net-node's canonical check.
private enum HubNetworkInvitationQuery {
  static let allowed: CharacterSet = {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return allowed
  }()
}

extension HubService.Group {
  /// Thread-safe box for the current hub-server `hub/net/node` value. The invite
  /// service handler is `@Sendable`, so it reads the endpoint from here
  /// instead of capturing MainActor hub state.
  final class HubNetworkNodeEndpointStore: @unchecked Sendable {
    static let shared = HubNetworkNodeEndpointStore()
    private let lock = NSLock()
    private var value = ""
    func set(_ endpoint: String) {
      lock.lock()
      defer { lock.unlock() }
      value = endpoint
    }
    func current() -> String {
      lock.lock()
      defer { lock.unlock() }
      return value
    }
  }

  enum HubNetworkInviteError: LocalizedError {
    case inviterOffline
    case nodeNotSet
    case notHeld(String)
    var errorDescription: String? {
      switch self {
      case .inviterOffline: "This device is not registered with the Hub Network node yet."
      case .nodeNotSet: "This Hub has no Hub Network node. An owner has to set one before invitations work."
      case .notHeld(let reason): "The hub couldn’t keep this invitation waiting for an owner’s approval, so it wasn’t made (\(reason)). The hub may need an update."
      }
    }
  }

  /// `hub/net/invitations/hold`: whoever joins with the invitation of `replayId` waits for an owner
  struct HubNetworkInvitationHold: Encodable, Sendable {
    struct By: Encodable, Sendable {
      let key: String?
      let device: String?
      let name: String?
    }
    let replayId: String
    let expiresAt: String
    let by: By
  }

  /// What `net/invite` holds for an invitation it made for `caller`: nothing for an owner, the invitation's replay id,
  /// expiry and who asked for anyone else. An older hub sends no caller: that's held too, it's who the hub can't vouch for.
  nonisolated static func invitationHold(code: String, caller: Caller?) throws -> HubNetworkInvitationHold? {
    guard caller?.owner != true else { return nil }
    let invitation = try NetworkInvitationParser.decode(code)
    return HubNetworkInvitationHold(
      replayId: invitation.replayId,
      expiresAt: ISO8601DateFormatter.js.string(from: invitation.expiresAt),
      by: .init(key: caller?.key, device: caller?.device?.id, name: caller?.device?.name)
    )
  }

  /// `net/invite` on the hub's machine: an invitation signed with this machine's key, an owner's. One asked for by
  /// someone who isn't an owner (a member's Add a Device) is held first (`hold`), so the device that joins with it still
  /// waits for an owner's approval (security decisions 1.0, Hub 4; Hub app H-034). Without the hold it isn't handed out.
  func hubNetworkAgentService(
    identity: KeyChain = .main,
    hold: @escaping @Sendable (HubNetworkInvitationHold) async throws -> Void,
    nodeEndpoint: @escaping @Sendable () -> String
      = { HubNetworkNodeEndpointStore.shared.current() },
    inviterOnline: @escaping @Sendable () async -> Bool = {
      await Task { @MainActor in
        (try? await PacketTunnelController().inviterStatus().registered) == true
      }.value
    }
  ) -> Self {
    post("net/invite", options: .init(permissions: .init(
      group: "Hub Network", name: "Invite to Hub Net"
    ))) { () -> String in
      // The node rejects joins while the extension's inviter is not
      // registered with it, so do not hand out a code that cannot work.
      let deadline = ContinuousClock.now + .seconds(10)
      while !(await inviterOnline()) {
        guard ContinuousClock.now < deadline else {
          throw HubNetworkInviteError.inviterOffline
        }
        try await Task.sleep(for: .milliseconds(250))
      }
      var nonce = UInt32.random(in: .min ... .max).bigEndian
      var expires = UInt32(Date().addingTimeInterval(7 * 24 * 60 * 60).timeIntervalSince1970).bigEndian
      let noncePart = withUnsafeBytes(of: &nonce) { Data($0).base64URLEncodedString() }
      let expiresPart = withUnsafeBytes(of: &expires) { Data($0).base64URLEncodedString() }
      let spki = Data(base64Encoded: identity.publicKey())!
      let publicKey = Data(spki.suffix(32)).base64URLEncodedString()
      var payload = "\(publicKey).\(expiresPart).\(noncePart)"
      // Invitations carry their node: there is no default one
      let endpoint = nodeEndpoint()
      guard !endpoint.isEmpty else { throw HubNetworkInviteError.nodeNotSet }
      let escaped = endpoint.addingPercentEncoding(
        withAllowedCharacters: HubNetworkInvitationQuery.allowed
      ) ?? endpoint
      payload += "?e=" + escaped
      let signature = try identity.signature(for: Data(payload.utf8)).base64URLEncodedString()
      let code = "\(payload)/\(signature)"
      if let invitationHold = try Self.invitationHold(code: code, caller: HubRequest.caller) {
        do {
          try await hold(invitationHold)
        } catch {
          throw HubNetworkInviteError.notHeld(error.localizedDescription)
        }
      }
      return code
    }
  }
#if canImport(AVFoundation)
  func videoService() -> Self {
    app(App(header: .init(type: .app, name: "Video Encoder", path: "video/encode/ui"), body: [
      .text(.init(value: "This service will convert your videos to h265 (hevc) format", secondary: true)),
      .text(.init(value: "60% quality is a good for transfering over the internet", secondary: true)),
      .text(.init(value: "Select desired quality and drop some files. Processing will start automatically", secondary: true)),
      .vstack(.init(content: [
        .hstack(.init(content: [
          .text(.init(value: "Quality", secondary: true)),
          .spacer(.init()),
          .slider(.init(value: "quality", min: 0.1, max: 1.0, step: 0.1)),
          .progress(.init(value: "quality")),
        ])),
      ])),
      .fileOperation(.init(title: nil, format: "mov", action: .init(path: "video/encode/hevc", body: .void))),
    ], data: ["quality": .double(0.6)]))
    .post("video/encode/hevc", options: .init(limit: 6)) { (request: EncodeVideoRequest) in
      try await Statistics.updating(.videoEncoder) {
        try await Self.encodeVideo(request: request)
      }
    }
  }
#endif
#if canImport(ImageIO)
  func imageService() -> Self {
    app(App(header: .init(type: .app, name: "Image Encoder", path: "image/encode/ui"), body: [
      .fileOperation(.init(title: nil, format: "$type", action: .init(path: "image/encode", body: .multiple(["type": "type", "quality": "quality"])))),
      .vstack(.init(content: [
        .hstack(.init(content: [
          .text(.init(value: "Quality", secondary: true)),
          .spacer(.init()),
          .slider(.init(value: "quality", min: 0.1, max: 1.0, step: 0.1)),
          .progress(.init(value: "quality")),
        ])),
        .hstack(.init(content: [
          .text(.init(value: "Result Format", secondary: true)),
          .spacer(.init()),
          .picker(.init(options: ["heic", "avif", "jpeg", "png"], selected: "type")),
        ])),
      ]))
    ], data: ["quality": .double(0.8), "type": .string("heic")]))
    .post("image/encode", options: .init(limit: 20)) { (request: EncodeImageRequest) in
      try await Statistics.updating(.imageEncoder) {
        try await Self.encodeImage(request: request)
      }
    }
  }
#endif
#if os(macOS) || os(iOS) || os(visionOS)
  func sensitiveContentService() -> Self {
    post("image/sensitive", options: .init(limit: 20)) { (url: URL) -> Bool in
      try await Statistics.updating(.sensitiveContent) {
        let file = try await Self.download(from: url)
        defer { file.delete() }
        return await file.isSensitive()
      }
    }
  }
#endif
#if canImport(ImageIO)
  struct EncodeImageRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    let type: ImageType
    let quality: Double
  }
  static func encodeImage(request: EncodeImageRequest) async throws {
    try await Task.detached(name: "Image Encoding", priority: .userInitiated) {
      let data = try await data(from: request.from)
        .image(format: request.type.rawValue, quality: request.quality, metadata: false)
      try await upload(data: data, to: request.to)
    }.value
  }
#endif
#if canImport(AVFoundation)
  struct EncodeVideoRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    let quality: Float
  }
  static func encodeVideo(request: EncodeVideoRequest) async throws {
    let url = try await download(from: request.from)
    defer { url.delete() }
    let asset = AVURLAsset(url: url)
    let target = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov", directoryHint: .notDirectory)
    defer { target.delete() }
    try await VideoEncoder().encode(from: asset, to: target, settings: .hevc(quality: request.quality, size: nil, frameReordering: true)) { _, _ in }
    try await upload(file: target, to: request.to)
  }
#endif
  static func download(from: URL) async throws -> URL {
    let (tempDownload, _) = try await URLSession.shared.download(from: from)
    defer { tempDownload.delete() }
    let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).\(from.lastPathComponent.components(separatedBy: ".").last!)", directoryHint: .notDirectory)
    try FileManager.default.moveItem(at: tempDownload, to: url)
    return url
  }
  static func data(from: URL) async throws -> Data {
    try await URLSession.shared.data(from: from).0
  }
  static func upload(file: URL, to: URL) async throws {
    var request = URLRequest(url: to)
    request.httpMethod = "PUT"
    defer { try? FileManager.default.removeItem(at: file) }
    _ = try await URLSession.shared.upload(for: request, fromFile: file)
  }
  static func upload(data: Data, to: URL) async throws {
    var request = URLRequest(url: to)
    request.httpMethod = "PUT"
    _ = try await URLSession.shared.upload(for: request, from: data)
  }
}

private extension Data {
  func base64URLEncodedString() -> String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

@MainActor
@Observable
class AppServices {
  let hub: Hub
  var chat: Status<HubService.Group>?
  var video: Status<HubService.Group>?
  var image: Status<HubService.Group>?
  var sensitiveContent: Status<HubService.Group>?
  var translation: Status<TranslationGroups>?
  var javascript: Status<JSServices>?
  /// The services only `Device services.swift` has
  var device: [Service: Status<HubService.Group>] = [:]
  private var enabled: Set<Service> = [] {
    didSet {
      guard enabled != oldValue else { return }
      let list = enabled
      saveTask = Task {
        try await Task.sleep(for: .seconds(1))
        UserDefaults.standard.set(list.map(\.id).sorted(), forKey: "services/\(hub.id)")
      }
    }
  }
  private var saveTask: Task<Void, Error>? {
    didSet { oldValue?.cancel() }
  }
  init(hub: Hub) {
    self.hub = hub
    enabled = Set((UserDefaults.standard.array(forKey: "services/\(hub.id)") as? [String] ?? []).compactMap { Service(id: $0) })
#if os(macOS) || os(iOS) || os(visionOS)
    if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
      chat = Status(services: self, service: .chat) {
        hub.service.group(enabled: $0).chat()
      } update: { $0.isEnabled = $1 }
    }
#endif
#if canImport(AVFoundation)
    video = Status(services: self, service: .videoEncoder) {
      hub.service.group(enabled: $0).videoService()
    } update: { $0.isEnabled = $1 }
#endif
#if canImport(ImageIO)
    image = Status(services: self, service: .imageEncoder) {
      hub.service.group(enabled: $0).imageService()
    } update: { $0.isEnabled = $1 }
#endif
#if canImport(PlatformSpeech) && !canImport(AVFoundation)
    let list: [(Service, (HubService.Group) -> HubService.Group)] = [
      (.audioEncoder, { $0.audioService() }), (.thumbnails, { $0.thumbnailService() }), (.documents, { $0.documentService() }),
      (.speech, { $0.speechService() }), (.language, { $0.languageService() }),
    ]
    video = Status(services: self, service: .videoEncoder) {
      hub.service.group(enabled: $0).videoService()
    } update: { $0.isEnabled = $1 }
    image = Status(services: self, service: .imageEncoder) {
      hub.service.group(enabled: $0).imageService()
    } update: { $0.isEnabled = $1 }
    for (service, create) in list {
      device[service] = Status(services: self, service: service) { create(hub.service.group(enabled: $0)) } update: { $0.isEnabled = $1 }
    }
#endif
#if os(macOS) || os(iOS)
    javascript = Status(services: self, service: .javascript) {
      JSServices(hub: hub, isEnabled: $0)
    } update: { $0.isEnabled = $1 }
#endif
#if os(iOS) || os(visionOS)
    sensitiveContent = Status(services: self, service: .sensitiveContent) {
      hub.service.group(enabled: $0).sensitiveContentService()
    } update: { $0.isEnabled = $1 }
#endif
#if os(macOS) || os(iOS)
    if #available(macOS 15.0, iOS 18.0, *) {
      translation = Status(services: self, service: .translate) { _ in
        TranslationGroups()
      } update: { groups, isEnabled in
        groups.groups.values.forEach { $0.isEnabled = isEnabled }
      }
      translationGroups()
    }
#endif
  }
  @MainActor
  @Observable
  class Status<Item> {
    unowned var services: AppServices
    let service: Service
    var isEnabled: Bool {
      didSet {
        guard isEnabled != oldValue else { return }
        if isEnabled {
          services.enabled.insert(service)
        } else {
          services.enabled.remove(service)
        }
        update(item, isEnabled)
      }
    }
    let item: Item
    let update: (Item, Bool) -> Void
    init(services: AppServices, service: Service, create: (Bool) -> Item, update: @escaping (Item, Bool) -> Void) {
      let isEnabled = services.enabled.contains(service)
      self.services = services
      self.service = service
      self.isEnabled = isEnabled
      self.update = update
      self.item = create(isEnabled)
    }
  }
}

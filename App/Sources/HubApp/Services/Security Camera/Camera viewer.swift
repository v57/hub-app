//
//  Camera viewer.swift
//  Hub
//
//  Watches one camera of a hub: finds the device that provides its Hub Network share, asks for the camera's password
//  once (kept in the keychain), shows the live stream, motion and the list of events, and downloads clips. The camera
//  is reached at its provider's overlay address through this device's Hub Network tunnel; a camera on this device
//  itself is reached on loopback.
//

#if canImport(PlatformCamera)
import Foundation
import HubService
import PlatformCamera
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A camera on a hub: its Hub Network share
struct HubCamera: Identifiable, Hashable, Sendable {
  static let sharePrefix = "Camera: "
  let resource: HubNetworkResource
  var id: String { resource.resourceId }
  /// The camera device's name
  var name: String { String(resource.shareName.dropFirst(Self.sharePrefix.count)) }

  init?(_ resource: HubNetworkResource) {
    guard resource.shareName.hasPrefix(Self.sharePrefix) else { return nil }
    self.resource = resource
  }
}

@MainActor @Observable
final class CameraViewer {
  enum State: Equatable {
    case finding
    /// The camera's device isn't on Hub Network now
    case offline
    case needsPassword
    case wrongPassword
    case connecting
    case live
    case failed(String)
  }

  let camera: HubCamera
  let renderer = CameraVideoRenderer()
  private(set) var state = State.finding
  private(set) var motion: CameraMotion?
  private(set) var info: CameraInfo?
  private(set) var events: [CameraEvent] = []
  private(set) var thumbnails: [String: Data] = [:]
  @ObservationIgnored private var shownEvents = CameraMoreEventsRow.step
  private(set) var lastFrame: Date?
  /// Frames received since the viewer started
  private(set) var frameCount = 0
  /// How far the latest frames arrived behind the fastest one on the connection, in seconds: the live view's lag beyond
  /// the best trip it had (which a slow link raises), and how often the stream was requested again for being behind
  private(set) var behind: Double = 0
  private(set) var restarts = 0

  private let hub: Hub
  private var base: URL?
  private var password: String?
  private var connection: LiveConnection?
  private var refresh: Task<Void, Never>?
  private var retry: Task<Void, Never>?

  init(camera: HubCamera, hub: Hub) {
    self.camera = camera
    self.hub = hub
    password = Self.savedPassword(camera) ?? SecurityCamera.main.password(for: camera)
  }

  /// Whether the camera is one of this device's own
  var isOwn: Bool { SecurityCamera.main.password(for: camera) != nil }

  /// The providers of the camera's share as the hub streams them (`network/providers/list`)
  func providers(_ providers: [HubNetworkProvider]) {
    guard let provider = providers.first else {
      base = nil
      stop()
      state = .offline
      return
    }
    let host = provider.key == hub.key ? "127.0.0.1" : provider.overlayAddress
    var components = URLComponents()
    components.scheme = "http"
    components.host = host
    components.port = Int(provider.port)
    let url = components.url
    guard url != base || connection == nil else { return }
    base = url
    connect()
  }

  func setPassword(_ password: String) {
    self.password = password
    Self.save(password, for: camera)
    connect()
  }

  func connect() {
    stop()
    guard base != nil else {
      state = .offline
      return
    }
    if password?.isEmpty != false { password = SecurityCamera.main.password(for: camera) }
    guard password?.isEmpty == false else {
      state = .needsPassword
      return
    }
    state = .connecting
    Task { await load() }
  }

  func stop() {
    connection?.cancel()
    connection = nil
    refresh?.cancel()
    refresh = nil
    retry?.cancel()
    retry = nil
  }

  /// Info and events, then the live stream; events again every 10 seconds
  private func load() async {
    do {
      info = try await get("", as: CameraInfo.self)
    } catch CameraViewerError.unauthorized {
      wrongPassword()
      return
    } catch {
      fail(error)
      return
    }
    startLive()
    // Events, and the info for a pause, a new format or viewer count
    refresh = Task { [weak self] in
      while !Task.isCancelled {
        await self?.loadEvents()
        try? await Task.sleep(for: .seconds(5))
        if let info = try? await self?.get("", as: CameraInfo.self) { self?.info = info }
      }
    }
  }

  func loadEvents() async {
    guard let events = try? await get("events", as: [CameraEvent].self) else { return }
    self.events = events
    await loadThumbnails()
  }

  /// The pictures of the events a list shows
  private func loadThumbnails() async {
    for event in events.prefix(shownEvents) where thumbnails[event.id] == nil {
      if let data = try? await data("events/\(event.id)/thumbnail.jpg") { thumbnails[event.id] = data }
    }
  }

  /// Shows this many of the newest events: their pictures load too
  func show(events count: Int) {
    let isMore = count > shownEvents
    shownEvents = count
    if isMore { Task { await loadThumbnails() } }
  }

  private func startLive() {
    guard let request = request("live") else { return }
    let connection = LiveConnection(request: request, renderer: renderer) { [weak self] message in
      Task { @MainActor in self?.received(message) }
    } ended: { [weak self] error in
      Task { @MainActor in self?.ended(error) }
    }
    self.connection = connection
    connection.start()
  }

  private func received(_ message: LiveConnection.Event) {
    switch message {
    case .frames(let count, let behind, let restarts):
      lastFrame = Date()
      frameCount += count
      self.behind = behind
      self.restarts = restarts
      if state != .live { state = .live }
    case .motion(let motion):
      self.motion = motion
    }
  }

  private func ended(_ error: Error?) {
    guard connection != nil else { return }
    connection = nil
    if case CameraViewerError.unauthorized? = error {
      wrongPassword()
      return
    }
    fail(error ?? CameraViewerError.closed)
    // Tries again in a few seconds: the camera restarting, the tunnel relinking
    retry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(3))
      guard !Task.isCancelled else { return }
      self?.connect()
    }
  }

  private func fail(_ error: Error) {
    state = .failed(error.localizedDescription)
  }

  /// A camera of this device knows its password: one changed there is taken here without asking
  private func wrongPassword() {
    if let own = SecurityCamera.main.password(for: camera), own != password {
      password = own
      connect()
    } else {
      state = .wrongPassword
    }
  }

  /// The event's clip in a temporary file, for the player; the caller deletes it
  func downloadClip(_ event: CameraEvent) async throws -> URL {
    guard let request = request("events/\(event.id)/clip.mp4") else { throw CameraViewerError.closed }
    let (download, response) = try await URLSession.shared.download(for: request)
    try Self.check(response)
    let file = URL.temporaryDirectory.appending(path: "\(camera.name) \(event.id).mp4")
    try? FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: download, to: file)
    return file
  }

  /// Deletes the event and its clip on the camera, wherever the clip is kept
  func delete(_ event: CameraEvent) async throws {
    guard var request = request("events/\(event.id)") else { throw CameraViewerError.closed }
    request.httpMethod = "DELETE"
    let (_, response) = try await URLSession.shared.data(for: request)
    try Self.check(response)
    events.removeAll { $0.id == event.id }
    thumbnails[event.id] = nil
  }

  // MARK: Requests

  private func request(_ path: String) -> URLRequest? {
    guard let base, let password else { return nil }
    var request = URLRequest(url: base.appending(path: path))
    request.setValue("Bearer \(password)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 15
    return request
  }

  private func data(_ path: String) async throws -> Data {
    guard let request = request(path) else { throw CameraViewerError.closed }
    let (data, response) = try await URLSession.shared.data(for: request)
    try Self.check(response)
    return data
  }

  private func get<Value: Decodable>(_ path: String, as type: Value.Type) async throws -> Value {
    try JSONDecoder.camera.decode(type, from: try await data(path))
  }

  nonisolated private static func check(_ response: URLResponse) throws {
    guard let status = (response as? HTTPURLResponse)?.statusCode else { return }
    if status == 401 { throw CameraViewerError.unauthorized }
    guard (200..<300).contains(status) else { throw CameraViewerError.status(status) }
  }

  // MARK: Passwords

  private static func keychain(_ camera: HubCamera) -> KeyChain.KeychainConfiguration {
    KeyChain.KeychainConfiguration(service: "dev.v57.Hub.camera.v1", account: camera.id, useDataProtectionKeychain: true)
  }

  static func savedPassword(_ camera: HubCamera) -> String? {
    savedPassword(id: camera.id)
  }

  static func savedPassword(id: String) -> String? {
    let item = KeyChain.KeychainConfiguration(service: "dev.v57.Hub.camera.v1", account: id, useDataProtectionKeychain: true)
    return (try? KeyChain.loadData(keychain: item)).flatMap { String(data: $0, encoding: .utf8) }
  }

  static func save(_ password: String, for camera: HubCamera) {
    try? KeyChain.replaceData(Data(password.utf8), keychain: keychain(camera))
  }
}

/// The viewers of a hub's cameras the pages show, shared by the grid and a camera's own page so opening one doesn't
/// connect again: a viewer runs while a view uses it (`use` and `release`), with its share's providers followed from
/// the hub, and stops a moment after the last one goes
@MainActor @Observable
final class CameraViewers {
  private let hub: Hub
  private var viewers: [String: CameraViewer] = [:]
  private var uses: [String: Int] = [:]
  private var providers: [String: Task<Void, Never>] = [:]
  private var stops: [String: Task<Void, Never>] = [:]

  init(hub: Hub) {
    self.hub = hub
  }

  func viewer(_ camera: HubCamera) -> CameraViewer {
    if let viewer = viewers[camera.id] { return viewer }
    let viewer = CameraViewer(camera: camera, hub: hub)
    viewers[camera.id] = viewer
    return viewer
  }

  /// The viewers made so far, for the events across cameras
  var all: [CameraViewer] { Array(viewers.values) }

  func use(_ camera: HubCamera) {
    uses[camera.id, default: 0] += 1
    stops[camera.id]?.cancel()
    stops[camera.id] = nil
    guard providers[camera.id] == nil else { return }
    let viewer = viewer(camera)
    let hub = hub
    providers[camera.id] = Task {
      do {
        for try await list: [HubNetworkProvider] in hub.client.values("network/providers/list", CameraProviderRequest(resourceId: camera.id)) {
          viewer.providers(list)
        }
      } catch {}
    }
  }

  func release(_ camera: HubCamera) {
    uses[camera.id, default: 1] -= 1
    guard uses[camera.id] ?? 0 <= 0 else { return }
    // A view going as another comes (the grid pushing a camera's page) keeps it running
    stops[camera.id] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled, let self, self.uses[camera.id] ?? 0 <= 0 else { return }
      self.providers[camera.id]?.cancel()
      self.providers[camera.id] = nil
      self.viewers[camera.id]?.stop()
    }
  }

  func stopAll() {
    for task in providers.values { task.cancel() }
    providers = [:]
    for viewer in viewers.values { viewer.stop() }
  }
}

struct CameraProviderRequest: Encodable, Hashable, Sendable {
  let resourceId: String
}

enum CameraViewerError: LocalizedError {
  case unauthorized
  case closed
  case status(Int)

  var errorDescription: String? {
    switch self {
    case .unauthorized: "Wrong password."
    case .closed: "The camera ended the stream."
    case .status(503): "The camera isn’t shared on Hub Network right now."
    case .status(429): "Too many wrong passwords. Wait a minute."
    case .status(let status): "The camera answered \(status)."
    }
  }
}

/// The live stream's HTTP response, parsed as it arrives on URLSession's delegate queue: frames go straight to the
/// renderer, the rest to `received`. A stream that falls more than `maximumLag` behind is dropped and requested again,
/// which throws away whatever is queued on the way (the camera skips frames for a slow viewer, but can't see the
/// socket buffers or the tunnel)
final class LiveConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  enum Event: Sendable {
    /// Frames shown since the last of these, the most one of them was behind the fastest, and the restarts so far
    case frames(Int, behind: Double, restarts: Int)
    case motion(CameraMotion)
  }

  private let request: URLRequest
  private let renderer: CameraVideoRenderer
  private let received: @Sendable (Event) -> Void
  private let ended: @Sendable (Error?) -> Void
  private var parser = CameraWire.Parser()
  private var session: URLSession?
  private var lastFrameEvent = Date.distantPast
  private var framesSinceEvent = 0
  private var behindSinceEvent: Double = 0
  private var task: URLSessionDataTask?
  /// The shortest time from capture to arrival on this request, clock offset included: a frame later than this is behind
  private var fastest: Double?
  static let maximumLag = 3.0
  /// Requests started again for being behind
  private(set) var restarts = 0
#if DEBUG
  /// Holds the delegate queue this long after the next frame, for the self-test
  var stall: Double = 0
#endif

  init(
    request: URLRequest, renderer: CameraVideoRenderer, received: @escaping @Sendable (Event) -> Void,
    ended: @escaping @Sendable (Error?) -> Void
  ) {
    self.request = request
    self.renderer = renderer
    self.received = received
    self.ended = ended
  }

  func start() {
    let configuration = URLSessionConfiguration.ephemeral
    // Frames come many times a second: a quiet stream is a broken one
    configuration.timeoutIntervalForRequest = 10
    configuration.timeoutIntervalForResource = .infinity
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    self.session = session
    request(on: session)
  }

  private func request(on session: URLSession) {
    parser = CameraWire.Parser()
    fastest = nil
    task = session.dataTask(with: request)
    task?.resume()
  }

  func cancel() {
    session?.invalidateAndCancel()
    session = nil
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 200
    if status == 401 {
      ended(CameraViewerError.unauthorized)
    } else if status != 200 {
      ended(CameraViewerError.status(status))
    }
    completionHandler(status == 200 ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard dataTask === task else { return }
    for message in parser.append(data) {
      switch message {
      case .video(let frame):
        let trip = ProcessInfo.processInfo.systemUptime - frame.time
        fastest = min(fastest ?? trip, trip)
        if let fastest, trip - fastest > Self.maximumLag {
          restarts += 1
          dataTask.cancel()
          request(on: session)
          return
        }
        renderer.enqueue(frame)
        behindSinceEvent = max(behindSinceEvent, trip - (fastest ?? trip))
#if DEBUG
        if stall > 0 {
          Thread.sleep(forTimeInterval: stall)
          stall = 0
        }
#endif
        framesSinceEvent += 1
        // The viewer's clock of the last frame, a few times a second at most
        let now = Date()
        if now.timeIntervalSince(lastFrameEvent) > 0.5 {
          lastFrameEvent = now
          received(.frames(framesSinceEvent, behind: behindSinceEvent, restarts: restarts))
          framesSinceEvent = 0
          behindSinceEvent = 0
        }
      case .motion(let motion):
        received(.motion(motion))
      }
    }
    if parser.isBroken {
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    // One dropped for being behind
    guard task === self.task else { return }
    session.finishTasksAndInvalidate()
    if (error as? URLError)?.code == .cancelled, self.session == nil { return }
    ended(error)
  }
}
#endif

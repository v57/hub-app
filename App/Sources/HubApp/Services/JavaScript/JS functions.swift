//
//  JS functions.swift
//  Hub
//
//  What JavaScript services can use: every `hub.…` of `JS bootstrap.swift` ends in `JSCall.run`. A call has a folder that
//  goes with it, reaches only the addresses `JSAccess` allows, and everything it started stops when it ends.
//

#if os(macOS) || os(iOS)
import AVFoundation
import Channel
import CryptoKit
import FoundationModels
import HubService
import OSLog
@preconcurrency import Translation
import WebKit

@MainActor
final class JSCall {
  let folder: JSFolder
  private let access: JSAccess
  private let service: JSService
  private let yield: ((AnyCodable) -> Void)?
  private var tasks: [Int: Task<Void, Never>] = [:]
  private var pages: [Int: WebPage] = [:]
  private var recordings: [Int: Recording] = [:]
  private var next = 0
  private var isEnded = false

  init(service: JSService, input: AnyCodable?, yield: ((AnyCodable) -> Void)?) throws {
    self.service = service
    self.yield = yield
    access = JSAccess(hosts: service.manifest.hosts ?? [], input: input)
    folder = try JSFunctions.folder()
  }
  func end() {
    guard !isEnded else { return }
    isEnded = true
    for task in tasks.values { task.cancel() }
    for recording in recordings.values { recording.stop() }
    for page in pages.values { page.close() }
    pages = [:]
    recordings = [:]
    let root = folder.root
    Task.detached { try? FileManager.default.removeItem(at: root) }
  }

  func run(_ op: String, _ values: JSValues) async throws -> Any? {
    guard !isEnded else { throw CancellationError() }
    next += 1
    let id = next
    var result: Result<Any?, Error> = .failure(CancellationError())
    let task = Task {
      do { result = .success(try await perform(op, values)) } catch { result = .failure(error) }
    }
    tasks[id] = task
    await task.value
    tasks[id] = nil
    if isEnded { throw CancellationError() }
    return try result.get()
  }

  private func perform(_ op: String, _ values: JSValues) async throws -> Any? {
    switch op {
    case "yield":
      yield?(try JSONDecoder().decode(AnyCodable.self, from: Data(try values.needed("value").utf8)))
      return nil
    case "device.status": return JSFunctions.status

    case "files.fetch":
      let items = try (values.values["files"] as? [[String: Any]] ?? []).map { item in
        let values = JSValues(item)
        return JSDownloads.Item(path: try values.needed("path"), url: try values.url("url"), sha256: values.text("sha256")?.lowercased())
      }
      return try await JSDownloads(scope: service.scope, access: access).fetch(items, into: folder)
    case "files.write":
      let target = try folder.target(try values.needed("path"))
      let data = try Self.content(values.values) ?? Data()
      try await JSFunctions.write(data, to: target)
      return nil
    case "files.list": return try await JSFunctions.list(folder.root)
    case "files.remove":
      try FileManager.default.removeItem(at: folder.existing(try values.needed("path")))
      return nil

    case "fetch":
      var request = try request(values)
      request.httpBody = try (values.values["body"] as? [String: Any]).flatMap(Self.content)
      let (file, response) = try await JSFunctions.session.download(for: request, delegate: JSRedirects(access: access))
      defer { file.delete() }
      guard let response = response as? HTTPURLResponse else { throw HubError("no answer from \(request.url?.host() ?? "")") }
      guard try file.fileSize <= 32 << 20 else { throw HubError("the answer is over 32 MB: use hub.files.fetch", code: "too_large") }
      let data = try Data(contentsOf: file)
      let headers = response.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
      return ["status": response.statusCode, "headers": headers, "base64": data.base64EncodedString()] as [String: Any]
    case "upload":
      let file = try folder.existing(try values.needed("path"))
      var request = try request(values)
      request.httpMethod = values.text("method") ?? "PUT"
      let (_, response) = try await JSFunctions.session.upload(for: request, fromFile: file, delegate: JSRedirects(access: access))
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else { throw HubError("\(request.url?.host() ?? "The server") answered \(status) to the upload") }
      return ["status": status, "size": try file.fileSize] as [String: Any]

    case "image.encode":
      let source = try folder.existing(try values.needed("from")), to = try values.needed("to")
      let format = try JSFunctions.imageType(to)
      let data = try await source.image(format: format.rawValue, quality: values.number("quality") ?? 0.8, metadata: false)
      try await JSFunctions.write(data, to: folder.target(to))
      return ["size": data.count]
    case "image.sensitive":
#if os(iOS)
      return await (try folder.existing(try values.needed("path"))).isSensitive()
#else
      throw HubError.unavailable("Only iPhone and iPad find sensitive content")
#endif
    case "video.encode":
      let source = try folder.existing(try values.needed("from")), target = try folder.target(try values.needed("to"))
      let size = values.number("width").flatMap { width in values.number("height").map { CGSize(width: width, height: $0) } }
      let quality = Float(values.number("quality") ?? 0.6)
      try? FileManager.default.removeItem(at: target)
      try await VideoEncoder().encode(from: AVURLAsset(url: source), to: target, settings: .hevc(quality: quality, size: size, frameReordering: true)) { _, _ in }
      return ["size": try target.fileSize]
    case "text.translate":
      guard #available(macOS 15.0, iOS 18.0, *) else { throw HubError.unavailable("Translation needs a newer system") }
      return try await JSFunctions.translate(try values.needed("text"), from: try values.needed("from"), to: try values.needed("to"))
    case "llm.chat":
      guard #available(macOS 26.0, iOS 26.0, *), JSFunctions.hasModel else { throw HubError.unavailable("Apple Intelligence isn’t available on this device") }
      let data = try JSONSerialization.data(withJSONObject: ["messages": values.values["messages"] ?? []])
      let request: ChatRequest
      do { request = try JSONDecoder().decode(ChatRequest.self, from: data) } catch { throw HubError.invalidInput("messages are { role, content }") }
      return try await request.response()

    case "web.open":
      try JSFunctions.checkLoad()
      guard pages.count < 4 else { throw HubError.unavailable("a call has at most 4 pages open: close one") }
      let size = CGSize(width: values.number("width") ?? 1920, height: values.number("height") ?? 1080)
      let page = try await WebPage(size: size, scale: values.number("scale") ?? 1, folder: folder)
      do {
        try await page.open(try values.needed("path"), ready: values.text("ready"), timeout: min(values.number("timeout") ?? 30, 600))
        try Task.checkCancellation()
      } catch {
        page.close()
        throw error
      }
      next += 1
      pages[next] = page
      return next
    case "web.run": return try await page(values).run(try values.needed("source"), args: values.text("args") ?? "[]")
    case "web.resize":
      let page = try page(values)
      let size = CGSize(width: values.number("width") ?? page.size.width, height: values.number("height") ?? page.size.height)
      try await page.resize(size, scale: values.number("scale") ?? page.scale)
      return nil
    case "web.snapshot":
      let to = try values.needed("to")
      try await page(values).snapshot(to: folder.target(to), format: JSFunctions.imageType(to), quality: values.number("quality") ?? 0.95)
      return nil
    case "web.errors": return try page(values).errors
    case "web.close":
      if let id = values.number("page") { pages.removeValue(forKey: Int(id))?.close() }
      return nil
    case "web.record":
      try JSFunctions.checkLoad()
      let page = try page(values)
      guard let list = try JSONSerialization.jsonObject(with: Data(try values.needed("frames").utf8)) as? [Any], !list.isEmpty else { throw HubError.invalidInput("frames is a list") }
      let codecName = values.text("codec") ?? "hevc", fps = Int(values.number("fps") ?? 60)
      guard let codec = WebRecorder.Codec(rawValue: codecName) else { throw HubError.invalidInput("codec is hevc or prores") }
      guard (1...240).contains(fps) else { throw HubError.invalidInput("fps is 1 to 240") }
      // A frame is one value, or several for its average
      let frames = list.map { $0 as? [Any] ?? [$0] }
      guard frames.allSatisfy({ !$0.isEmpty }) else { throw HubError.invalidInput("a frame needs a value") }
      let target = try folder.target(try values.needed("to")), draw = try values.needed("draw"), quality = values.number("quality") ?? 0.97
      let recorder = try WebRecorder(page)
      next += 1
      recordings[next] = Recording(count: frames.count) { progress in
        try await recorder.write(frames, draw: draw, fps: fps, codec: codec, quality: quality, to: target, progress: progress)
      }
      return next
    case "web.progress":
      guard let recording = values.number("recording").flatMap({ recordings[Int($0)] }) else { return nil }
      return try await recording.next()
    case "web.stop":
      if let id = values.number("recording"), let recording = recordings.removeValue(forKey: Int(id)) { await recording.finish() }
      return nil
    default: throw HubError.notFound("this Hub has no hub.\(op)")
    }
  }
  private func page(_ values: JSValues) throws -> WebPage {
    guard let page = values.number("page").flatMap({ pages[Int($0)] }) else { throw HubError("the page is closed") }
    return page
  }
  private func request(_ values: JSValues) throws -> URLRequest {
    let url = try values.url("url")
    guard access.allows(url) else { throw HubError.forbidden("\(url.host() ?? url.absoluteString) isn’t in the input or in service.json’s hosts") }
    var request = URLRequest(url: url)
    if let method = values.text("method") { request.httpMethod = method }
    for (name, value) in values.values["headers"] as? [String: String] ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
    return request
  }
  private static func content(_ values: [String: Any]) throws -> Data? {
    if let text = values["text"] as? String { return Data(text.utf8) }
    return (values["base64"] as? String).flatMap { Data(base64Encoded: $0) }
  }
}

/// A video being made: JavaScript asks for its progress, and gets the newest
@MainActor
private final class Recording {
  private let count: Int
  private var done = 0, told = 0
  private var result: Result<Void, Error>?
  private var waiting: CheckedContinuation<Void, Never>?
  private var task: Task<Void, Never>?
  init(count: Int, _ work: @escaping @MainActor (@escaping (Int) -> Void) async throws -> Void) {
    self.count = count
    task = Task { [weak self] in
      do {
        try await work { self?.report($0) }
        self?.result = .success(())
      } catch { self?.result = .failure(error) }
      self?.wake()
    }
  }
  private func report(_ frame: Int) {
    done = frame
    wake()
  }
  private func wake() {
    waiting?.resume()
    waiting = nil
  }
  /// Nil at the end
  func next() async throws -> [String: Int]? {
    if done == told, result == nil {
      guard waiting == nil else { throw HubError("one progress at a time") }
      await withCheckedContinuation { waiting = $0 }
    }
    if done > told {
      told = done
      return ["frame": done, "frames": count]
    }
    try result?.get()
    return nil
  }
  func stop() { task?.cancel() }
  /// The file is closed before the service goes on
  func finish() async {
    stop()
    await task?.value
  }
}

/// Redirects stay within what the call may reach; anything else is answered with the redirect itself, which fails
private final class JSRedirects: NSObject, URLSessionTaskDelegate {
  let access: JSAccess
  init(access: JSAccess) { self.access = access }
  // Not the async form: Swift 6.4 crashes on it (NonisolatedNonsendingByDefault)
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    guard let from = response.url, let to = request.url, access.allowsRedirect(from: from, to: to) else { return completionHandler(nil) }
    completionHandler(request)
  }
}

/// `hub.files.fetch`: files by their SHA-256 are kept for the package's next calls
struct JSDownloads: Sendable {
  struct Item: Sendable { var path: String, url: URL, sha256: String? }
  let scope: String
  let access: JSAccess
  static let limit: Int64 = {
#if os(macOS)
    4 << 30
#else
    2 << 30
#endif
  }()
  private var kept: URL { JSFunctions.kept.appending(path: scope, directoryHint: .isDirectory) }

  @concurrent func fetch(_ items: [Item], into folder: JSFolder) async throws -> [String: Int] {
    guard items.count <= 10_000 else { throw HubError.invalidInput("at most 10000 files") }
    for item in items {
      guard access.allows(item.url) else { throw HubError.forbidden("\(item.url.host() ?? item.url.absoluteString) isn’t in the input or in service.json’s hosts") }
      if let sha256 = item.sha256, sha256.wholeMatch(of: /[0-9a-f]{64}/) == nil { throw HubError.invalidInput("invalid sha256 of \(item.path)") }
    }
    try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
    var downloaded = 0, bytes = 0
    try await withThrowingTaskGroup(of: Int?.self) { group in
      var rest = items.makeIterator()
      func add() { if let item = rest.next() { group.addTask { try await fetch(item, into: folder) } } }
      for _ in 0..<8 { add() }
      while let size = try await group.next() {
        if let size {
          downloaded += 1
          bytes += size
        }
        add()
      }
    }
    if downloaded > 0 { trim() }
    return ["files": items.count, "downloaded": downloaded, "bytes": bytes]
  }
  /// The bytes downloaded, nil when it was kept from before
  private func fetch(_ item: Item, into folder: JSFolder) async throws -> Int? {
    let manager = FileManager.default
    let target = try folder.target(item.path)
    try? manager.removeItem(at: target)
    let store = item.sha256.map { kept.appending(path: $0, directoryHint: .notDirectory) }
    if let store, (try? manager.linkItem(at: store, to: target)) != nil {
      try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: store.path)
      return nil
    }
    let (file, response) = try await JSFunctions.session.download(from: item.url, delegate: JSRedirects(access: access))
    defer { file.delete() }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else { throw HubError("\(item.url.host() ?? "The server") answered \(status) for \(item.path)") }
    let size = Int(try file.fileSize)
    guard let store, let sha256 = item.sha256 else {
      try manager.moveItem(at: file, to: target)
      return size
    }
    guard try Self.sha256(of: file) == sha256 else { throw HubError("\(item.path) isn’t the file its sha256 names", code: "conflict") }
    // Another call may have kept it meanwhile
    try? manager.moveItem(at: file, to: store)
    try manager.linkItem(at: store, to: target)
    return size
  }
  static func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
  /// Files not used for longest go first. A call that uses one has a link of its own.
  private func trim() {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    guard let walker = FileManager.default.enumerator(at: JSFunctions.kept, includingPropertiesForKeys: Array(keys)) else { return }
    var files: [(url: URL, size: Int64, date: Date)] = []
    for case let url as URL in walker {
      guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else { continue }
      files.append((url, Int64(size), values.contentModificationDate ?? .distantPast))
    }
    var total = files.reduce(0) { $0 + $1.size }
    for file in files.sorted(by: { $0.date < $1.date }) where total > Self.limit {
      try? FileManager.default.removeItem(at: file.url)
      total -= file.size
    }
  }
}

@MainActor
enum JSFunctions {
  nonisolated static let temporary = URL.temporaryDirectory.appending(path: "JavaScript", directoryHint: .isDirectory)
  nonisolated static let kept = URL.cachesDirectory.appending(path: "JavaScript", directoryHint: .isDirectory)
  nonisolated static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 6 * 3600
    configuration.httpMaximumConnectionsPerHost = 8
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
  }()
  private static let logger = Logger(subsystem: "dev.v57.Hub", category: "JavaScript")
  static func log(_ id: String, _ text: String) {
    logger.log("\(id, privacy: .public): \(text, privacy: .public)")
#if DEBUG
    print("[JS] \(id): \(text)")
#endif
  }
  /// Calls that were running when Hub was closed left their folders: gone before the first call of this run makes its own
  private static let cleaned: Void = {
    let old = URL.temporaryDirectory.appending(path: "JavaScript-\(UUID().uuidString)", directoryHint: .isDirectory)
    guard (try? FileManager.default.moveItem(at: temporary, to: old)) != nil else { return }
    Task.detached { try? FileManager.default.removeItem(at: old) }
  }()
  static func folder() throws -> JSFolder {
    cleaned
    let folder = JSFolder(root: temporary.appending(path: UUID().uuidString, directoryHint: .isDirectory))
    try FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true)
    return folder
  }
  /// The files a package that is gone had downloaded
  static func forget(scope: String) {
    let folder = kept.appending(path: scope, directoryHint: .isDirectory)
    Task.detached { try? FileManager.default.removeItem(at: folder) }
  }

  static var device: [String: Any] {
    [
      "name": AppDevice.name, "platform": AppDevice.platform, "model": AppDevice.model, "os": AppDevice.os,
      "cores": ProcessInfo.processInfo.activeProcessorCount, "memory": Int(ProcessInfo.processInfo.physicalMemory),
      "supports": ["translate": canTranslate, "llm": hasModel, "sensitiveContent": findsSensitiveContent, "video": true, "web": true],
    ]
  }
  static var hasModel: Bool {
    if #available(macOS 26.0, iOS 26.0, *) { SystemLanguageModel.default.isAvailable } else { false }
  }
  private static var canTranslate: Bool { if #available(macOS 15.0, iOS 18.0, *) { true } else { false } }
  private static var findsSensitiveContent: Bool {
#if os(iOS)
    true
#else
    false
#endif
  }
  private static var heat: String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: "nominal"
    case .fair: "fair"
    case .serious: "serious"
    case .critical: "critical"
    @unknown default: "critical"
    }
  }
  static var status: [String: Any] {
    var status: [String: Any] = ["heat": heat, "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled]
#if os(iOS)
    let free = os_proc_available_memory()
    if free > 0 { status["freeMemory"] = Int(free) }
#endif
    return status
  }
  /// Drawing waits for no one, so a device that would slow down or run out turns it down and another takes it
  static func checkLoad() throws {
    guard ProcessInfo.processInfo.thermalState != .critical else { throw HubError.unavailable("This device is too hot") }
#if os(iOS)
    // 0: no limit is known, as in the simulator
    let free = os_proc_available_memory()
    guard free == 0 || free > 400 << 20 else { throw HubError.unavailable("This device is low on memory") }
#endif
  }

  /// Only between installed languages: nobody may be there to allow a download
  @available(macOS 15.0, iOS 18.0, *)
  static func translate(_ text: String, from: String, to: String) async throws -> String {
    let source = Locale.Language(identifier: from), target = Locale.Language(identifier: to)
    switch await LanguageAvailability().status(from: source, to: target) {
    case .installed: break
    case .supported: throw HubError.unavailable("Download \(from) and \(to) in this device’s translation settings first")
    default: throw HubError.unavailable("This device doesn’t translate \(from) to \(to)")
    }
    // Hub's own needs its window
    guard #available(macOS 26.0, iOS 26.0, *) else { return try await Translation.main.translate(text: text, source: from, target: to) }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
    return try await TranslationSession(installedSource: source, target: target).translate(text).targetText
  }
  static func imageType(_ path: String) throws -> ImageType {
    let ending = (path as NSString).pathExtension.lowercased()
    guard let type = ImageType(rawValue: ending == "jpg" ? "jpeg" : ending) else { throw HubError.invalidInput("\(path): pictures are .png, .jpg, .heic or .avif") }
    return type
  }
  /// Never into the file itself, which may be one of the kept ones
  @concurrent nonisolated static func write(_ data: Data, to file: URL) async throws { try data.write(to: file, options: .atomic) }
  @concurrent nonisolated static func list(_ root: URL) async throws -> [[String: Any]] {
    let base = root.resolvingSymlinksInPath().path + "/"
    guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return [] }
    var files: [[String: Any]] = []
    while let url = walker.nextObject() as? URL {
      let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard values.isRegularFile == true else { continue }
      files.append(["path": String(url.resolvingSymlinksInPath().path.dropFirst(base.count)), "size": values.fileSize ?? 0])
    }
    return files.sorted { ($0["path"] as? String ?? "") < ($1["path"] as? String ?? "") }
  }
}

private extension URL {
  var fileSize: Int64 {
    get throws { Int64(try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64 ?? 0) }
  }
}
#endif

//
//  JS runtime.swift
//  Hub
//
//  Runs JavaScript services. Each call has a web page of its own while it runs, with a folder of its own, and WebKit
//  gives the page a process of its own: an endless loop or a crash ends that call and nothing else. A page that finished
//  stays a minute for the next call, so a service that is called often starts once.
//

#if os(macOS) || os(iOS)
import Channel
import HubService
import OSLog
import WebKit

/// One package at one revision
@MainActor
final class JSService {
  let id: String
  let revision: Int
  let manifest: JSManifest
  /// Which hub's package it is: two hubs may have different ones under one id
  let scope: String
  private let load: @MainActor () async throws -> JSFiles
  private var files: Task<JSFiles, Error>?
  private var idle: [JSInstance] = []
  private var isRetired = false
  /// What a page may live for the next call
  static var idleTime = Duration.seconds(60)
  static var loadTime = Duration.seconds(30)

  init(id: String, revision: Int, manifest: JSManifest, scope: String, load: @escaping @MainActor () async throws -> JSFiles) {
    self.id = id
    self.revision = revision
    self.manifest = manifest
    self.scope = scope
    self.load = load
  }
  /// Another revision took over, or the package is gone. Running calls end on their own.
  func retire() {
    isRetired = true
    for instance in idle { instance.close() }
    idle = []
  }

  func call(_ name: String, input: AnyCodable?, yield: (@MainActor (AnyCodable) -> Void)? = nil) async throws -> AnyCodable {
    guard let function = manifest.functions[name] else { throw HubError.notFound("api not found") }
    let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "JavaScript service \(id)")
    defer { ProcessInfo.processInfo.endActivity(activity) }
    let call = try JSCall(service: self, input: input, yield: yield)
    defer { call.end() }
    let instance = try await take()
    do {
      let result = try await instance.run(name, input: input, stream: function.isStream, call: call, timeout: .seconds(function.seconds))
      put(instance)
      return result
    } catch {
      // The service's own errors leave its page as it was
      put(instance)
      throw error
    }
  }
  private func take() async throws -> JSInstance {
    while let instance = idle.popLast() { if instance.isUsable { return instance } }
    let files = files ?? Task { try await load() }
    self.files = files
    let loaded: JSFiles
    do { loaded = try await files.value } catch {
      // Asked again by the next call
      if self.files == files { self.files = nil }
      throw error
    }
    let instance = try await JSInstance(service: self, files: loaded)
    do { try await instance.start() } catch {
      instance.close()
      throw error
    }
    return instance
  }
  private func put(_ instance: JSInstance) {
    guard instance.isUsable, !isRetired else { return instance.close() }
    idle.append(instance)
    Task {
      let calls = instance.calls
      try? await Task.sleep(for: Self.idleTime)
      guard instance.calls == calls, let index = idle.firstIndex(where: { $0 === instance }) else { return }
      idle.remove(at: index)
      instance.close()
    }
  }
}

/// A page with the package loaded, running one call at a time
@MainActor
final class JSInstance: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
  private let service: JSService
  private var web: WKWebView?
  private var call: JSCall?
  private var finish: ((Result<String?, Error>) -> Void)?
  private(set) var calls = 0
  private var isBroken = false
  var isUsable: Bool { !isBroken && web != nil && call == nil }

  init(service: JSService, files: JSFiles) async throws {
    self.service = service
    super.init()
    let package = files.files
    let handler = WebFiles { [weak self] path in
      if path == "/" { return .data(Data(JSBootstrap.page.utf8)) }
      let name = String(path.dropFirst())
      if name.hasPrefix(".files/") { return (try? self?.call?.folder.existing(String(name.dropFirst(7)))).map { .file($0) } }
      return package[name].map { .data($0.data) }
    }
    let configuration = try await WebHost.configuration(files: handler)
    let info = try JSONSerialization.data(withJSONObject: ["id": service.id, "revision": service.revision, "device": JSFunctions.device] as [String: Any])
    let source = JSBootstrap.source.replacingOccurrences(of: "%INFO%", with: String(decoding: info, as: UTF8.self))
    configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    configuration.userContentController.addScriptMessageHandler(WeakReply(self), contentWorld: .page, name: "hub")
    let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
    web.navigationDelegate = self
#if DEBUG
    web.isInspectable = true
#endif
    self.web = web
    try WebHost.add(web)
#if DEBUG
    Self.latest = self
#endif
  }

  /// Loads the package's code
  func start() async throws {
    let main = "/" + service.manifest.main
    let failure = try await wait(JSService.loadTime, late: "\(service.id) didn’t load in time") { [self] in
      web?.load(URLRequest(url: URL(string: "\(WebFiles.scheme)://\(service.id)/")!))
      loaded = { [self] in evaluate("return await __hub.load(main)", ["main": main]) }
    }
    if let failure { throw Self.error(failure, in: service.id) }
  }
  private var loaded: (() -> Void)?

  func run(_ name: String, input: AnyCodable?, stream: Bool, call: JSCall, timeout: Duration) async throws -> AnyCodable {
    self.call = call
    calls += 1
    defer { self.call = nil }
    let json: Any = try input.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } ?? NSNull()
    let answer = try await wait(timeout, late: "\(service.id)/\(name) took longer than \(timeout.components.seconds) seconds") { [self] in
      evaluate("return JSON.stringify(await __hub.run(name, input, stream))", ["name": name, "input": json, "stream": stream])
    }
    struct Answer: Decodable { var value: String?, failure: String? }
    let result = try JSONDecoder().decode(Answer.self, from: Data((answer ?? "{}").utf8))
    if let failure = result.failure { throw Self.error(failure, in: service.id) }
    return try result.value.map { try JSONDecoder().decode(AnyCodable.self, from: Data($0.utf8)) } ?? .void
  }
#if DEBUG
  /// The page started last, for `--js-check` to crash
  private(set) static weak var latest: JSInstance?
  /// The page's process, 0 where WebKit doesn't say
  var process: Int { web.flatMap { $0.responds(to: NSSelectorFromString("_webProcessIdentifier")) ? $0.value(forKey: "_webProcessIdentifier") as? Int : nil } ?? 0 }
#endif
  func close() {
    isBroken = true
    finish?(.failure(HubError.unavailable("the service was stopped")))
    guard let web else { return }
    self.web = nil
    web.navigationDelegate = nil
    web.stopLoading()
    web.configuration.userContentController.removeAllScriptMessageHandlers()
    WebHost.remove(web)
    WebKitPrivate.kill(web)
  }

  /// Starts something in the page and waits for its answer, the time limit, a cancelled call or the end of its process
  private func wait(_ limit: Duration, late: String, _ start: () -> Void) async throws -> String? {
    let timer = Task { [weak self] in
      try await Task.sleep(for: limit)
      self?.isBroken = true
      self?.finish?(.failure(HubError(late, code: "timeout")))
    }
    defer { timer.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        finish = { [weak self] result in
          self?.finish = nil
          continuation.resume(with: result)
        }
        if Task.isCancelled { cancel() }
        start()
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancel() }
    }
  }
  /// The service hears of it first (`signal`), and has two seconds to end by itself
  private func cancel() {
    guard finish != nil else { return }
    isBroken = true
    call?.end()
    web?.evaluateJavaScript("__hub.abort()") { _, _ in }
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      self?.finish?(.failure(CancellationError()))
    }
  }
  private func evaluate(_ source: String, _ arguments: [String: Any]) {
    let calls = calls
    web?.callAsyncJavaScript(source, arguments: arguments, in: nil, in: .page) { [weak self] result in
      guard let self, calls == self.calls else { return }
      switch result {
      case .success(let value): finish?(.success(value as? String))
      case .failure:
        // What the service throws is an answer: this is its process gone, told here or below first
        crashed()
      }
    }
  }
  private static func error(_ text: String, in id: String) -> Error {
    struct Failure: Decodable { var message: String, code: String?, stack: String? }
    guard let failure = try? JSONDecoder().decode(Failure.self, from: Data(text.utf8)) else { return HubError(text) }
    // Where it happened: `render@hub-js://film/service.js:12:9` reads service.js:12
    let place = failure.stack.flatMap { $0.firstMatch(of: /hub-js:\/\/[^\/]+\/([^\s:]+:\d+)/) }.map { " (\($0.1))" }
    return HubError(failure.message + (failure.code == nil ? place ?? "" : ""), code: failure.code.map { .string($0) })
  }

  // MARK: WebKit

  func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
    loaded?()
    loaded = nil
  }
  func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    finish?(.failure(HubError.unavailable(error.localizedDescription)))
  }
  func webViewWebContentProcessDidTerminate(_ web: WKWebView) {
    crashed()
  }
  private func crashed() {
    isBroken = true
    call?.end()
    finish?(.failure(HubError.unavailable("\(service.id) crashed, or ran out of memory")))
  }
  func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    // The service's page stays where it is; frames it makes have its scheme or none
    guard action.targetFrame?.isMainFrame == false else { return action.request.url?.absoluteString == "\(WebFiles.scheme)://\(service.id)/" ? .allow : .cancel }
    return [WebFiles.scheme, "about", "blob", "data"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel
  }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
    struct Failure: Encodable { var message: String, code: String? }
    do {
      guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let op = body["op"] as? String else { throw HubError.invalidInput() }
      let values = JSValues(body["args"] as? [String: Any] ?? [:])
      if op == "log" {
        JSFunctions.log(service.id, values.text("text") ?? "")
        return (nil, nil)
      }
      guard let call else { throw HubError("hub.\(op) needs a call that is running", code: "unavailable") }
      return (try await call.run(op, values), nil)
    } catch {
      let failure: Failure
      switch error {
      case is CancellationError: failure = Failure(message: "cancelled", code: "cancelled")
      case let error as HubError: failure = Failure(message: error.message, code: error.channelError.codeText)
      case let error as URLError where error.code == .cancelled: failure = Failure(message: "cancelled", code: "cancelled")
      default: failure = Failure(message: (error as? LocalizedError)?.errorDescription ?? (error as NSError).localizedDescription, code: nil)
      }
      return (nil, String(decoding: (try? JSONEncoder().encode(failure)) ?? Data(), as: UTF8.self))
    }
  }
}

/// WebKit keeps its handlers, which would keep the page
private final class WeakReply: NSObject, WKScriptMessageHandlerWithReply {
  weak var target: JSInstance?
  init(_ target: JSInstance) { self.target = target }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
    await target?.userContentController(controller, didReceive: message) ?? (nil, "stopped")
  }
}

/// The values JavaScript sent along
struct JSValues {
  let values: [String: Any]
  init(_ values: [String: Any]) { self.values = values }
  func text(_ name: String) -> String? { values[name] as? String }
  func number(_ name: String) -> Double? { (values[name] as? NSNumber)?.doubleValue }
  func needed(_ name: String) throws -> String {
    guard let text = text(name) else { throw HubError.invalidInput("\(name) is missing") }
    return text
  }
  func url(_ name: String) throws -> URL {
    guard let url = URL(string: try needed(name)) else { throw HubError.invalidInput("\(name) isn’t an address") }
    return url
  }
}
#endif

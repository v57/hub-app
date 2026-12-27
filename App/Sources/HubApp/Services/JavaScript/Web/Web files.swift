//
//  Web files.swift
//  Hub
//
//  `hub-js://`: the only addresses a JavaScript service's pages have. A service's own page gets its package and, under
//  `/.files/`, the folder of the call it runs; a page it opens (`hub.web.open`) gets that folder alone.
//

#if os(macOS) || os(iOS)
import UniformTypeIdentifiers
import HubService
import WebKit

@MainActor
final class WebFiles: NSObject, WKURLSchemeHandler {
  static let scheme = "hub-js"
  enum Answer {
    case data(Data)
    case file(URL)
  }
  /// What a path stands for, nil for nothing
  let answer: (String) -> Answer?
  private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
  init(answer: @escaping (String) -> Answer?) { self.answer = answer }

  nonisolated static func type(of path: String) -> String {
    let ending = (path as NSString).pathExtension.lowercased()
    switch ending {
    case "js", "mjs": return "text/javascript; charset=utf-8"
    case "", "html", "htm": return "text/html; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "json": return "application/json"
    case "svg": return "image/svg+xml"
    default: return UTType(filenameExtension: ending)?.preferredMIMEType ?? "application/octet-stream"
    }
  }

  func webView(_ web: WKWebView, start task: any WKURLSchemeTask) {
    guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
    let path = url.path(percentEncoded: false)
    var headers = ["Content-Type": Self.type(of: path), "Content-Security-Policy": JSBootstrap.policy, "Cache-Control": "no-store"]
    func respond(_ status: Int, _ headers: [String: String]) {
      task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
    switch answer(path) {
    case nil:
      respond(404, headers)
      task.didFinish()
    case .data(let data)?:
      headers["Content-Length"] = "\(data.count)"
      respond(200, headers)
      task.didReceive(data)
      task.didFinish()
    case .file(let file)?:
      guard let handle = try? FileHandle(forReadingFrom: file), let size = try? handle.seekToEnd() else {
        respond(404, headers)
        return task.didFinish()
      }
      // Videos and sounds are read in pieces
      headers["Accept-Ranges"] = "bytes"
      let range = task.request.value(forHTTPHeaderField: "Range").flatMap { Self.range($0, size: size) }
      if let range { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)" }
      let part = range ?? 0..<size
      headers["Content-Length"] = "\(part.count)"
      respond(range == nil ? 200 : 206, headers)
      let id = ObjectIdentifier(task)
      // Nothing may reach a task after WebKit stopped it: `stop` cancels, and both run here
      running[id] = Task {
        do {
          try handle.seek(toOffset: part.lowerBound)
          var left = part.count
          while left > 0 {
            let count = min(left, 1 << 20)
            let data = try await Self.read(handle, count)
            try Task.checkCancellation()
            guard let data, !data.isEmpty else { throw URLError(.networkConnectionLost) }
            task.didReceive(data)
            left -= data.count
          }
          task.didFinish()
        } catch {
          if !Task.isCancelled { task.didFailWithError(error) }
        }
        running[id] = nil
        try? handle.close()
      }
    }
  }
  func webView(_ web: WKWebView, stop task: any WKURLSchemeTask) {
    running.removeValue(forKey: ObjectIdentifier(task))?.cancel()
  }
  @concurrent private nonisolated static func read(_ handle: FileHandle, _ count: Int) async throws -> Data? { try handle.read(upToCount: count) }
  /// `bytes=0-99`, `bytes=100-`, `bytes=-100`; nil for anything else
  nonisolated static func range(_ header: String, size: UInt64) -> Range<UInt64>? {
    guard let match = header.wholeMatch(of: /bytes=(\d*)-(\d*)/), size > 0 else { return nil }
    let first = UInt64(match.1), last = UInt64(match.2)
    switch (first, last) {
    case (nil, let count?): return count == 0 ? nil : size - min(count, size)..<size
    case (let first?, let last): 
      let end = min(last ?? size - 1, size - 1)
      return first <= end ? first..<end + 1 : nil
    default: return nil
    }
  }
}

/// Where the pages of JavaScript services are: in a window nobody sees, since a web view outside of one is put to sleep.
@MainActor
enum WebHost {
#if os(macOS)
  private static var windows: [ObjectIdentifier: NSPanel] = [:]
  static func add(_ web: WKWebView) throws {
    // A panel, and never closed: Hub quits when its last window closes, and this must neither be that window nor keep Hub
    // open after it
    let window = NSPanel(contentRect: CGRect(origin: CGPoint(x: -20000, y: 0), size: web.frame.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.hidesOnDeactivate = false
    window.isExcludedFromWindowsMenu = true
    window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
    // In the screen's own space WebKit mixes half-clear colours redder than they should be
    window.colorSpace = .sRGB
    window.ignoresMouseEvents = true
    window.contentView = web
    WebKitPrivate.keepAwake(web)
    window.orderBack(nil)
    windows[ObjectIdentifier(web)] = window
  }
  static func resize(_ web: WKWebView, _ size: CGSize) {
    windows[ObjectIdentifier(web)]?.setContentSize(size)
    web.frame = CGRect(origin: .zero, size: size)
  }
  static func remove(_ web: WKWebView) {
    let window = windows.removeValue(forKey: ObjectIdentifier(web))
    window?.contentView = nil
    window?.orderOut(nil)
  }
#else
  private static var window: UIWindow?
  static func add(_ web: WKWebView) throws {
    // Behind Hub's own window: covered there, but drawn
    if window?.windowScene?.activationState == nil || window?.windowScene?.activationState == .unattached { window = nil }
    if window == nil {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first(where: { $0.activationState == .foregroundInactive }) else {
        throw HubError.unavailable("Hub isn’t open on this device")
      }
      let window = UIWindow(windowScene: scene)
      window.windowLevel = .normal - 1
      window.isUserInteractionEnabled = false
      window.accessibilityElementsHidden = true
      window.rootViewController = UIViewController()
      window.isHidden = false
      self.window = window
    }
    web.scrollView.contentInsetAdjustmentBehavior = .never
    web.scrollView.isScrollEnabled = false
    window?.rootViewController?.view.addSubview(web)
  }
  static func resize(_ web: WKWebView, _ size: CGSize) { web.frame = CGRect(origin: .zero, size: size) }
  static func remove(_ web: WKWebView) {
    web.removeFromSuperview()
    guard let view = window?.rootViewController?.view, view.subviews.isEmpty else { return }
    window?.isHidden = true
    window = nil
  }
#endif

  private static var blocking: WKContentRuleList?
  /// A web view that reaches `hub-js://` and nothing else
  static func configuration(files: WebFiles) async throws -> WKWebViewConfiguration {
    if blocking == nil {
      let allowed = [WebFiles.scheme, "blob", "data", "about"].map { #",{"trigger":{"url-filter":"^\#($0):"},"action":{"type":"ignore-previous-rules"}}"# }.joined()
      let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}\#(allowed)]"#
      blocking = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "JavaScript services", encodedContentRuleList: rules)
    }
    guard let blocking else { throw HubError("the network rules are missing") }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.setURLSchemeHandler(files, forURLScheme: WebFiles.scheme)
    configuration.suppressesIncrementalRendering = false
    configuration.mediaTypesRequiringUserActionForPlayback = .all // never a sound out loud
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.userContentController.add(blocking)
    configuration.userContentController.addUserScript(WKUserScript(source: JSBootstrap.withoutPeers, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    return configuration
  }
}
#endif

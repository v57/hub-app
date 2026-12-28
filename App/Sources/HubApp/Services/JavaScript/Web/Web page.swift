//
//  Web page.swift
//  Hub
//
//  A page a JavaScript service opens (`hub.web.open`) and draws one moment at a time into a Metal texture, at any size.
//  From the trailers' tools (Videos/Animatic/webkit), whose README explains why it draws like this: WebKit's own snapshot
//  flattens tilted layers and leaves out pictures still being decoded, so the page's layers are taken out of the web view
//  and a CARenderer draws them: Core Animation's own picture, on the GPU, whatever the screen's size.
//

#if os(macOS) || os(iOS)
import HubService
import ImageIO
import Metal
import QuartzCore
import WebKit

@MainActor
final class WebPage: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
  private(set) var size: CGSize
  /// Pixels per point of the picture
  private(set) var scale: CGFloat
  let device: MTLDevice
  let queue: MTLCommandQueue
  private(set) var errors: [String] = []
  private(set) var isGone = false
  private let web: WKWebView
  private let root = CALayer()
#if os(iOS)
  private let holder = UIView()
#endif
  private var renderer: CARenderer?, target: MTLTexture?
  private static let maxPixels: CGFloat = 8192

  init(size: CGSize, scale: CGFloat, folder: JSFolder) async throws {
    try Self.check(size, scale)
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw HubError.unavailable("This device can’t draw pages") }
    self.device = device
    self.queue = queue
    self.size = size
    self.scale = scale
    // A picture that isn't there would only be missing in the result
    var missing: (String) -> Void = { _ in }
    let files = WebFiles { path in
      let name = path.hasSuffix("/") ? String(path.dropFirst()) + "index.html" : String(path.dropFirst())
      guard let file = try? folder.existing(name) else {
        missing(name)
        return nil
      }
      return .file(file)
    }
    let configuration = try await WebHost.configuration(files: files)
    web = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
    super.init()
    web.navigationDelegate = self
    missing = { [weak self] in
      self?.failed("no file \($0)")
      self?.missed.insert($0)
    }
    configuration.userContentController.add(WeakMessages(self), name: "failed")
    configuration.userContentController.addUserScript(WKUserScript(source: """
      addEventListener('error', e => webkit.messageHandlers.failed.postMessage(e.error?.stack ? e.message + '\\n' + e.error.stack : e.message + ' ' + e.filename + ':' + e.lineno));
      addEventListener('unhandledrejection', e => webkit.messageHandlers.failed.postMessage('unhandled: ' + (e.reason?.message ?? e.reason)));
      """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    // An iPhone sizes text to its screen a few seconds after a page opened (14 px became 10 in the middle of a film)
    configuration.userContentController.addUserScript(WKUserScript(source: "document.documentElement?.style.setProperty('-webkit-text-size-adjust', '100%')", injectionTime: .atDocumentStart, forMainFrameOnly: false))
    try WebHost.add(web)
    root.frame = CGRect(origin: .zero, size: size)
    root.backgroundColor = CGColor(gray: 0, alpha: 1)
    root.isGeometryFlipped = true // as in the web view: a layer's picture starts at its top
#if os(iOS)
    root.addSublayer(holder.layer)
#endif
  }
  private static func check(_ size: CGSize, _ scale: CGFloat) throws {
    guard (16...maxPixels).contains(size.width), (16...maxPixels).contains(size.height), (0.1...8).contains(scale),
      size.width * scale <= maxPixels, size.height * scale <= maxPixels
    else { throw HubError.invalidInput("a page is 16 to \(Int(maxPixels)) pixels wide and high") }
  }

  func close() {
    guard !isGone else { return }
    gone()
    web.navigationDelegate = nil
    web.stopLoading()
    web.configuration.userContentController.removeAllScriptMessageHandlers()
    renderer?.layer = nil
    renderer = nil
    target = nil
    root.removeFromSuperlayer()
    WebHost.remove(web)
    WebKitPrivate.kill(web)
  }
  private func gone() {
    isGone = true
    WebKitPrivate.gone(web)
  }
  private var missed = Set<String>()
  private func failed(_ text: String) { if errors.count < 100 { errors.append(String(text.prefix(4000))) } }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { failed("\(message.body)") }
  func webViewWebContentProcessDidTerminate(_ web: WKWebView) { gone() }
  func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    [WebFiles.scheme, "about", "blob", "data"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel
  }

  /// Runs JavaScript (`await` works); its last word is `return`
  @discardableResult
  func call(_ source: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
    guard !isGone else { throw HubError.unavailable("The page crashed, or ran out of memory") }
    try Task.checkCancellation()
    do { return try await web.callAsyncJavaScript(source, arguments: arguments, contentWorld: .page) } catch {
      let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
      // Its process is gone, told here or in `webViewWebContentProcessDidTerminate` first
      if isGone || message == nil || message?.contains("no longer reachable") == true { throw HubError.unavailable("The page crashed, or ran out of memory") }
      throw HubError(message ?? "")
    }
  }
  /// Runs a function of the service in the page. Arguments and result are JSON.
  func run(_ function: String, args: String) async throws -> String? {
    try await call("const value = await (\(function)\n)(...JSON.parse(args)); return value === undefined ? null : JSON.stringify(value)", ["args": args]) as? String
  }

  /// Opens a page and waits until `ready` (a function) answers something true
  func open(_ path: String, ready: String?, timeout: Double) async throws {
    guard let url = URL(string: "\(WebFiles.scheme)://page/" + path) else { throw HubError.invalidInput("invalid page \(path)") }
    web.load(URLRequest(url: url))
    let test = ready.map { "return document.readyState === 'complete' && !!(await (\($0)\n)())" } ?? "return document.readyState === 'complete' && location.protocol === 'hub-js:'"
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
      guard !isGone else { throw HubError.unavailable("The page crashed, or ran out of memory") }
      let name = String(url.path.dropFirst())
      if missed.contains(name) || missed.contains(name + "/index.html") || missed.contains(name + "index.html") { throw HubError("no file \(name)") }
      if (try? await call(test)) as? Bool == true {
        try await call("await document.fonts.ready")
        try await zoom(scale)
        await presented()
        return try adopt()
      }
    }
    throw HubError("\(path) wasn’t ready in \(Int(timeout)) seconds" + (errors.first.map { ": \($0)" } ?? ""), code: "timeout")
  }

  /// Sets how many pixels a point has, in the page's layers too: a layer is as sharp as its page was drawn
  private func zoom(_ value: CGFloat) async throws {
    scale = value
    if WebKitPrivate.setScale(value, web) {
      for _ in 0..<50 {
        if let ratio = try await call("return devicePixelRatio") as? Double, abs(ratio - value) < 0.001 { break }
        try await Task.sleep(for: .milliseconds(20))
      }
    }
    renderer = nil
  }
  func resize(_ size: CGSize, scale: CGFloat) async throws {
    try Self.check(size, scale)
    self.size = size
    WebHost.resize(web, size)
    root.bounds = CGRect(origin: .zero, size: size)
    for _ in 0..<50 {
      if let width = try await call("return innerWidth") as? Double, abs(width - size.width) < 1 { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    try await zoom(scale)
  }

  /// Takes the page's layers out of the web view; WebKit goes on changing them where they are
  private func adopt() throws {
    func find(_ layer: CALayer) -> CALayer? {
      if NSStringFromClass(type(of: layer)).hasPrefix("WKCompositing") { return layer }
      for child in layer.sublayers ?? [] { if let found = find(child) { return found } }
      return nil
    }
    let top: CALayer? = web.layer
    guard let page = top.flatMap(find) else { throw HubError("The page has nothing to draw") }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
#if os(iOS)
    // There every layer is a view's, and WebKit removes the view: with only its layer moved, that crashes Hub
    guard let view = page.delegate as? UIView else {
      CATransaction.commit()
      throw HubError("The page has nothing to draw")
    }
    holder.addSubview(view)
#else
    page.removeFromSuperlayer()
    root.addSublayer(page)
#endif
    CATransaction.commit()
  }

  /// Waits until what the page's script last changed is in its layers
  func presented() async {
    guard !isGone else { return }
    if await !WebKitPrivate.presented(web) { _ = try? await call("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))") }
  }

  /// The picture as it is now. The same texture every time: use it before the next call.
  func draw() throws -> MTLTexture {
    let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
    if target?.width != width || target?.height != height || renderer == nil {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
      descriptor.usage = [.renderTarget, .shaderRead]
      descriptor.storageMode = .shared
      guard let texture = device.makeTexture(descriptor: descriptor) else { throw HubError.unavailable("Not enough memory for the picture") }
      let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, kCARendererMetalCommandQueue: queue])
      let outer = CALayer() // points to pixels
      outer.frame = CGRect(x: 0, y: 0, width: width, height: height)
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      root.removeFromSuperlayer()
      root.anchorPoint = .zero
      root.position = CGPoint(x: 0, y: height) // the texture's first row is Core Animation's lowest one
      root.transform = CATransform3DMakeScale(CGFloat(width) / size.width, -CGFloat(height) / size.height, 1)
      outer.addSublayer(root)
      CATransaction.commit()
      renderer.layer = outer
      renderer.bounds = outer.frame
      target = texture
      self.renderer = renderer
    }
    guard let renderer, let target else { throw HubError("The page has nothing to draw") }
    CATransaction.flush()
    renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
    renderer.addUpdate(renderer.bounds)
    renderer.render()
    renderer.endFrame()
    return target
  }

  func snapshot(to file: URL, format: ImageType, quality: Double) async throws {
    await presented()
    let texture = try draw()
    if let buffer = queue.makeCommandBuffer() {
      buffer.commit()
      await buffer.completed()
    }
    let width = texture.width, height = texture.height
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), let data = context.data
    else { throw HubError.unavailable("Not enough memory for the picture") }
    texture.getBytes(data, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    guard let image = context.makeImage() else { throw HubError("The picture couldn’t be made") }
    try await Self.write(image, to: file, format: format, quality: quality)
  }
  @concurrent private nonisolated static func write(_ image: CGImage, to file: URL, format: ImageType, quality: Double) async throws {
    guard let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.\(format.rawValue)" as CFString, 1, nil) else { throw HubError("This device doesn’t write \(format.rawValue)") }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw HubError("The picture couldn’t be written") }
  }
}

private final class WeakMessages: NSObject, WKScriptMessageHandler {
  weak var target: WebPage?
  init(_ target: WebPage) { self.target = target }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { target?.userContentController(controller, didReceive: message) }
}
#endif

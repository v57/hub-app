//
//  JS driver.swift
//  Hub
//
//  Debug, in place of the app's window, printing `[JSCHECK]` lines. Neither mode opens the hubs of this device's user.
//  `--js-check`: runs the runtime and every `hub.…` function against a server of its own, with no hub, then ends the app
//  with `[JSCHECK] result pass|fail`.
//  `--js-share <ws address>`: this device joins that (sandbox) hub and shares JavaScript services with it, until stopped.
//  `--js-stop <ws address>` takes the switch back in its settings.
//

#if DEBUG && (os(macOS) || os(iOS))
import AVFoundation
import Channel
import HubService
import Network
import SwiftUI

@MainActor
enum JSDriver {
  static var isRequested: Bool { ["--js-check", "--js-share", "--js-stop"].contains { CommandLine.arguments.contains($0) } }
  private static var kept: Hub?
  private static func log(_ line: String) { print("[JSCHECK] \(line)") }
  private static func argument(_ name: String) -> URL? {
    let arguments = CommandLine.arguments
    return arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? URL(string: arguments[$0 + 1]) : nil }
  }

  private static var running: Task<Void, Never>?
  /// From the app's window, or the Mac's app delegate: started in the background, the Mac may show no window
  static func start() { if running == nil { running = Task { await run() } } }
  private static func run() async {
#if os(iOS)
    UIApplication.shared.isIdleTimerDisabled = true
#endif
    if let address = argument("--js-share") { return await share(address) }
    if let address = argument("--js-stop") {
      UserDefaults.standard.removeObject(forKey: "services/\(address)")
      exit(0)
    }
    var failed = 0
    let server: TestServer
    do { server = try await TestServer() } catch { log("result fail: \(error)"); exit(1) }
    for (name, check) in checks {
      let start = Date()
      do {
        try await check(server)
        log("pass \(name) (\(Int(Date().timeIntervalSince(start) * 1000)) ms)")
      } catch {
        failed += 1
        log("FAIL \(name): \(error)")
      }
    }
    log("result \(failed == 0 ? "pass" : "fail"), \(checks.count - failed)/\(checks.count)")
    exit(failed == 0 ? 0 : 1)
  }

  private static func share(_ address: URL) async {
    let hub = Hub(settings: .init(name: "Sandbox", address: address))
    kept = hub
    hub.appServices.javascript?.isEnabled = true
    log("key \(hub.key)")
    var last = ""
    while !Task.isCancelled {
      let services = hub.appServices.javascript?.item
      let packages = services?.packages.map { "\($0.id)@\($0.revision)\(services?.problems[$0.id] == nil ? "" : "!")" }.joined(separator: " ") ?? ""
      let running = Statistics.main.list.first { $0.service == .javascript }
      let line = "connected \(hub.isConnected) supported \(services?.isSupported == true) packages [\(packages)] running \(running?.running ?? 0) done \(running?.completed ?? 0) failed \(running?.failed ?? 0)"
      if line != last { log(line) }
      last = line
      try? await Task.sleep(for: .milliseconds(500))
    }
  }

  // MARK: Checks

  struct Failure: Error, CustomStringConvertible { let description: String }
  private static func equal<T: Equatable>(_ value: T, _ expected: T) throws {
    guard value == expected else { throw Failure(description: "\(value) instead of \(expected)") }
  }
  private static func equal(_ value: AnyCodable, _ expected: Literal) throws { try equal(value, expected.value) }
  private static func service(_ code: String, stream: Bool = false, timeout: Int? = nil, hosts: [String]? = nil, files: [String: JSFiles.File] = [:]) -> JSService {
    let function = JSManifest.Function(stream: stream, timeout: timeout)
    let manifest = JSManifest(schema: 1, name: "Check", main: "service.js", hosts: hosts, functions: ["run": function])
    var files = files
    files["service.js"] = .text(code)
    let package = JSFiles(files: files)
    return JSService(id: "check", revision: 1, manifest: manifest, scope: "check") { package }
  }
  private static func post(_ code: String, _ input: Literal? = nil, timeout: Int? = nil, hosts: [String]? = nil) async throws -> AnyCodable {
    let service = service(code, timeout: timeout, hosts: hosts)
    defer { service.retire() }
    return try await service.call("run", input: input?.value)
  }
  /// `message|code` of a call that fails
  private static func failure(_ work: () async throws -> some Any) async -> String {
    do { return "no failure: \(try await work())" } catch let error as HubError {
      return "\(error.message)|\(error.channelError.codeText ?? "")"
    } catch is CancellationError { return "cancelled" } catch { return "\(error)" }
  }
  private static func body(_ code: String) -> String { "export async function run(input, { signal }) {\n\(code)\n}" }

  private static let checks: [(String, @MainActor (TestServer) async throws -> Void)] = [
    ("a post with modules and data", { _ in
      let service = service("import { double } from './lib/math.js';\nexport async function run(input) { return { n: double(input.n), ok: true, none: null, list: [1.5, 'ü'], id: hub.id } }",
        files: ["lib/math.js": .text("export const double = x => x * 2")])
      defer { service.retire() }
      let answer = try await service.call("run", input: (["n": 21] as Literal).value)
      try equal(answer, ["n": 42, "ok": true, "none": .void, "list": [1.5, "ü"], "id": "check"])
      try equal(try await post("export const run = () => {}"), .void)
    }),
    ("a stream, in order", { _ in
      let service = service("export async function* run(input) { for (let i = 0; i < input; i++) yield i }", stream: true)
      defer { service.retire() }
      var values: [AnyCodable] = []
      _ = try await service.call("run", input: .int(200)) { values.append($0) }
      try equal(values, (0..<200).map { AnyCodable.int($0) })
    }),
    ("errors with their place and code", { _ in
      try equal(await failure { try await post(body("throw new Error('wrong')")) }, "wrong (service.js:2)|")
      try equal(await failure { try await post(body("throw Object.assign(new Error('gone'), { code: 'not_found' })")) }, "gone|not_found")
      let syntax = await failure { try await post("export async function run( {") }
      guard syntax.contains("SyntaxError") || syntax.contains("Unexpected") else { throw Failure(description: syntax) }
      guard await failure({ try await post("export async function* run() { yield 1 }") }).contains("needs \"stream\": true") else { throw Failure(description: "a stream as a post") }
    }),
    ("a page stays for the next call, with a folder of its own each", { _ in
      let service = service("let calls = 0; export async function run() { const before = await hub.files.list(); await hub.files.write('a.txt', 'x'); return [++calls, before.length] }")
      defer { service.retire() }
      try equal(try await service.call("run", input: nil), [1, 0])
      try equal(try await service.call("run", input: nil), [2, 0])
      // Two at once don't share one
      async let first = service.call("run", input: nil)
      async let second = service.call("run", input: nil)
      try equal(Set([try await first, try await second]), Set([[3, 0], [1, 0]].map { (counts: [Int]) in AnyCodable.array(counts.map { .int($0) }) }))
    }),
    ("an endless loop ends at its time limit", { _ in
      let start = Date()
      try equal(await failure { try await post(body("for (;;) {}"), timeout: 1) }, "check/run took longer than 1 seconds|timeout")
      guard Date().timeIntervalSince(start) < 5 else { throw Failure(description: "took \(Date().timeIntervalSince(start)) s") }
      try equal(try await post(body("return 1")), 1)
    }),
    ("a cancelled call hears of it, and an endless loop can’t hold it", { server in
      for (code, heard) in [("return await new Promise((ok, no) => signal.addEventListener('abort', async () => { no(signal.reason) }))", true), ("for (;;) {}", false)] {
        let service = service(body(code))
        let call = Task { try await service.call("run", input: nil) }
        try await Task.sleep(for: .milliseconds(700))
        let start = Date()
        call.cancel()
        let text = await failure { try await call.value }
        guard text.hasPrefix("cancelled") else { throw Failure(description: text) }
        guard Date().timeIntervalSince(start) < (heard ? 1 : 4) else { throw Failure(description: "took \(Date().timeIntervalSince(start)) s") }
        service.retire()
      }
    }),
    ("files stay in the call’s folder", { _ in
      let answer = try await post(body("""
        await hub.files.write('a/b.txt', 'text ü'); await hub.files.write('c.bin', new Uint8Array([0, 255, 7]));
        const back = await hub.files.read('c.bin', 'data');
        const bad = [];
        for (const path of ['../x', '/etc/hosts', 'a/../../x', '', 'a//b', '.']) try { await hub.files.write(path, 'x'); bad.push(path) } catch (e) { if (e.code !== 'invalid_input') bad.push(e.message) }
        for (const path of ['../service.js', '%2e%2e/x', 'none']) try { await hub.files.read(path); bad.push(path) } catch (e) { if (e.code !== 'not_found') bad.push(e.message) }
        await hub.files.remove('a/b.txt');
        return [await hub.files.list(), [...back], bad]
        """))
      try equal(answer, [[["path": "c.bin", "size": 3]], [0, 255, 7], []])
    }),
    ("downloads: checked, kept by sha256, refused elsewhere", { server in
      let data = Data("hello file".utf8)
      server.files["/a.txt"] = data
      let sha = "b20b16cfa8b4d6ac0b2d5c1c6b5fcd2f1e1d0a6f0d9a7a1c9c1c8a4b5a2b3c4d"
      try? FileManager.default.removeItem(at: JSFunctions.kept.appending(path: "check"))
      let url = Literal.string(server.url("/a.txt").absoluteString)
      let fetch = body("const r = await hub.files.fetch(input); return [r.downloaded, await hub.files.read(input.path)]")
      guard await failure({ try await post(fetch, ["path": "x/a.txt", "url": url, "sha256": .string(sha)]) }).contains("isn’t the file its sha256 names|conflict") else { throw Failure(description: "a wrong hash went through") }
      let file = URL.temporaryDirectory.appending(path: "check-a.txt")
      try data.write(to: file)
      let real = Literal.string(try JSDownloads.sha256(of: file))
      try equal(try await post(fetch, ["path": "x/a.txt", "url": url, "sha256": real]), [1, "hello file"])
      let write = body("await hub.files.fetch(input); await hub.files.write(input.path, 'changed'); return await hub.files.read(input.path)")
      try equal(try await post(write, ["path": "x/a.txt", "url": url, "sha256": real]), "changed")
      try equal(try await post(fetch, ["path": "x/a.txt", "url": url, "sha256": real]), [0, "hello file"])
      try equal(try await post(fetch, ["path": "x/a.txt", "url": url]), [1, "hello file"])
      guard await failure({ try await post(body("return await hub.files.fetch({ path: 'a', url: '\(server.url("/a.txt"))' })")) }).hasSuffix("isn’t in the input or in service.json’s hosts|forbidden") else { throw Failure(description: "an address of nobody") }
      guard await failure({ try await post(fetch, ["path": "a", "url": .string(server.url("/none").absoluteString)]) }).contains("answered 404") else { throw Failure(description: "a missing file") }
    }),
    ("hub.fetch and redirects", { server in
      server.files["/json"] = Data("{\"a\":[1,2]}".utf8)
      let fetch = body("const r = await hub.fetch(input); return [r.status, r.ok ? await r.json() : null]")
      try equal(try await post(fetch, .string(server.url("/json").absoluteString)), [200, ["a": [1, 2]]])
      // On within the same server, but not to another name for it
      try equal(try await post(fetch, .string(server.url("/within/json").absoluteString)), [200, ["a": [1, 2]]])
      try equal(try await post(fetch, .string(server.url("/away/json").absoluteString)), [302, .void])
      try equal(try await post(fetch, .string(server.url("/away/json").absoluteString), hosts: ["localhost:\(server.port)"]), [200, ["a": [1, 2]]])
      try equal(try await post(body("const r = await hub.fetch('http://localhost:\(server.port)/json'); return r.status"), hosts: ["localhost:\(server.port)"]), 200)
    }),
    ("an upload", { server in
      let answer = try await post(body("await hub.files.write('a.bin', new Uint8Array(300000).fill(7)); return await hub.upload('a.bin', input.to)"), ["to": .string(server.url("/put/a").absoluteString)])
      try equal(answer, ["status": 200, "size": 300000])
      try equal(server.files["/put/a"], Data(repeating: 7, count: 300_000))
      guard await failure({ try await post(body("await hub.files.write('a', 'x'); await hub.upload('a', input.to)"), ["to": .string(server.url("/refuse").absoluteString)]) }).contains("answered 403") else { throw Failure(description: "a refused upload") }
    }),
    ("pages have no network", { server in
      server.files["/a.txt"] = Data("secret".utf8)
      server.hits = 0
      let probe = """
        const tries = [];
        const attempt = async (name, f) => { try { await f(); tries.push(name) } catch {} };
        await attempt('fetch', () => fetch(url));
        await attempt('no-cors', () => fetch(url, { mode: 'no-cors' }));
        await attempt('image', () => new Promise((ok, no) => { const i = new Image(); i.onload = ok; i.onerror = no; i.src = url }));
        await attempt('script', () => import(url));
        await attempt('socket', () => new Promise((ok, no) => { const s = new WebSocket(url.replace('http', 'ws')); s.onopen = ok; s.onerror = no; s.onclose = no }));
        await attempt('beacon', () => { if (!navigator.sendBeacon(url, 'x')) throw 1 });
        await attempt('frame', () => new Promise((ok, no) => { const f = document.createElement('iframe'); f.onload = () => setTimeout(no, 200); f.src = url; document.documentElement.append(f); setTimeout(no, 1000) }));
        if (typeof RTCPeerConnection !== 'undefined') tries.push('rtc');
        return tries.filter(t => t !== 'beacon');
        """
      try equal(try await post(body("const url = input;\n" + probe), .string(server.url("/a.txt").absoluteString)), [])
      let page = body("await hub.files.write('index.html', '<p>x'); const page = await hub.web.open('index.html', { width: 320, height: 240 }); return await page.run(async url => {\n\(probe)\n}, input)")
      try equal(try await post(page, .string(server.url("/a.txt").absoluteString)), [])
      try equal(server.hits, 0)
    }),
    ("a crashed process ends only its call", { _ in
#if os(macOS) // where another program can end it
      let service = service("export async function run(input) { if (input) await new Promise(() => {}); return 1 }", timeout: 10)
      defer { service.retire() }
      async let crashed = failure { try await service.call("run", input: .bool(true)) }
      try await Task.sleep(for: .seconds(1))
      async let other = service.call("run", input: .bool(false))
      // Ended from outside, as the system does it: WebKit doesn't call it a crash when Hub asks for it
      log("kill \(JSInstance.latest?.process ?? 0)")
      try equal(await crashed, "check crashed, or ran out of memory|unavailable")
      try equal(try await other, 1)
#endif
    }),
    ("pictures and a video from a page", { server in
      let html = "<!doctype html><style>body{margin:0;background:#fff}div{position:absolute;top:0;width:160px;height:240px;background:rgb(255,0,0)}</style><div></div><script>window.ready = true; window.at = x => { document.querySelector('div').style.left = x + 'px' }</script>"
      let code = """
        await hub.files.write('page/index.html', input.html);
        const page = await hub.web.open('page/index.html?a=1', { width: 320, height: 240, scale: 2, ready: () => window.ready });
        const search = await page.run(() => location.search);
        const missing = await hub.web.open('page/other.html').then(() => 'opened', e => e.message);
        // As in a film's zoomed phone: an iPhone made such text smaller after a while
        const size = await page.run(async () => {
          const zoomed = document.createElement('p'); zoomed.style.cssText = 'zoom:2.4;font-size:14px;width:380px;position:absolute;top:300px'; zoomed.textContent = 'Text that stays as large as its page says. '.repeat(4); document.body.append(zoomed);
          await new Promise(r => setTimeout(r, 1500)); const { fontSize } = getComputedStyle(zoomed); zoomed.remove(); return fontSize;
        });
        await page.run(x => window.at(x), 160);
        await page.snapshot('shot.png');
        const seen = [];
        for await (const p of page.record({ to: 'v.mov', fps: 30, draw: x => window.at(x), frames: [0, [0, 160], 160, 80, 0, 0, 0, 0, 0, 0] })) seen.push(p.frame);
        await page.resize({ width: 200, height: 100, scale: 1 });
        await page.snapshot('small.jpg', { quality: 0.8 });
        await page.run(() => setTimeout(() => { throw new Error('late') }, 0)); await page.run(() => new Promise(r => setTimeout(r, 50)));
        const errors = (await page.errors()).length;
        await page.close();
        for (const f of ['shot.png', 'v.mov', 'small.jpg']) await hub.upload(f, input.to + '/' + f, {});
        return [search, seen.at(-1), errors, missing, size];
        """
      let base = server.url("/put/web").absoluteString
      let answer = try await post(body(code), ["html": .string(html), "to": .string(base)], hosts: ["127.0.0.1:\(server.port)"])
      try equal(answer, ["?a=1", 10, 1, "no file page/other.html", "14px"])
      let shot = try Picture(server.files["/put/web/shot.png"])
      try equal([shot.width, shot.height], [640, 480])
      for (x, colour) in [(100, [255, 255, 255]), (500, [255, 0, 0])] {
        let pixel = shot.pixel(x, 100)
        // An iPhone's GPU rounds white to 254
        guard zip(pixel, colour).allSatisfy({ abs($0 - $1) <= 2 }) else { throw Failure(description: "\(pixel) instead of \(colour)") }
      }
      let small = try Picture(server.files["/put/web/small.jpg"])
      try equal([small.width, small.height], [200, 100])
      let file = URL.temporaryDirectory.appending(path: "js-check.mov")
      try server.files["/put/web/v.mov"]?.write(to: file)
      let asset = AVURLAsset(url: file)
      guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(description: "no video") }
      try equal(try await track.load(.naturalSize), CGSize(width: 640, height: 480))
      try equal(try await track.load(.nominalFrameRate), 30)
      let generator = AVAssetImageGenerator(asset: asset)
      generator.requestedTimeToleranceBefore = .zero
      generator.requestedTimeToleranceAfter = .zero
      // The second frame is the average of left and right: both halves pink
      let blurred = Picture(try await generator.image(at: CMTime(value: 1, timescale: 30)).image)
      for x in [100, 500] {
        let pixel = blurred.pixel(x, 100)
        guard pixel[0] > 235, (105...150).contains(pixel[1]) else { throw Failure(description: "blurred \(pixel)") }
      }
    }),
    ("a page that crashes, and one nobody closed", { _ in
      let answer = await failure { try await post(body("""
        await hub.files.write('index.html', '<p>x');
        await hub.web.open('index.html'); const page = await hub.web.open('index.html');
        await page.run(() => { for (;;) {} });
        """), timeout: 2) }
      guard answer.hasSuffix("|timeout") else { throw Failure(description: answer) }
      try equal(try await post(body("await hub.files.write('index.html', '<p>x'); const page = await hub.web.open('index.html'); return await page.run(() => document.body.innerText)")), "x")
    }),
    ("encoders", { server in
      let code = """
        await hub.files.write('index.html', '<body style="background:linear-gradient(red,blue)">');
        const page = await hub.web.open('index.html', { width: 640, height: 360 });
        await page.snapshot('a.png'); const heic = await hub.image.encode('a.png', 'a.heic', { quality: 0.5 });
        for await (const _ of page.record({ to: 'a.mov', fps: 30, draw: () => {}, frames: Array(30).fill(0) }));
        const video = await hub.video.encode('a.mov', 'b.mov', { quality: 0.5 });
        return [heic.size > 100, video.size > 100, (await hub.files.list()).map(f => f.path)];
        """
      try equal(try await post(body(code)), [true, true, ["a.heic", "a.mov", "a.png", "b.mov", "index.html"]])
    }),
    ("device, translation and Apple Intelligence answer or say why not", { _ in
      let answer = try await post(body("""
        const why = async f => { try { return typeof await f() } catch (e) { return e.message.length > 5 ? 'refused' : 'unclear' } };
        const status = await hub.device.status();
        return [hub.device.cores > 0, typeof hub.device.supports.llm, ['nominal', 'fair', 'serious', 'critical'].includes(status.heat),
          await why(() => hub.text.translate('Hello', { from: 'xx', to: 'yy' })), await why(() => hub.text.translate('Hello', { from: 'en', to: 'de' })), hub.device.supports.llm ? 'string' : await why(() => hub.llm.chat('Hi'))]
        """), timeout: 60)
      log("device \(answer)")
      try equal(AnyCodable.array(Array((answer.array ?? []).prefix(3))), [true, "boolean", true])
    }),
  ]
}

/// JSON written as Swift literals
private struct Literal: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
  let value: AnyCodable
  init(value: AnyCodable) { self.value = value }
  init(stringLiteral value: String) { self.value = .string(value) }
  init(integerLiteral value: Int) { self.value = .int(value) }
  init(floatLiteral value: Double) { self.value = .double(value) }
  init(booleanLiteral value: Bool) { self.value = .bool(value) }
  init(arrayLiteral elements: Literal...) { value = .array(elements.map(\.value)) }
  init(dictionaryLiteral elements: (String, Literal)...) { value = .dictionary(Dictionary(elements.map { ($0.0, $0.1.value) }) { $1 }) }
  static func string(_ text: String) -> Literal { Literal(value: .string(text)) }
  static let void = Literal(value: .void)
}

private struct Picture {
  let width: Int, height: Int
  private let bytes: [UInt8]
  init(_ data: Data?) throws {
    guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw JSDriver.Failure(description: "no picture") }
    self.init(image)
  }
  init(_ image: CGImage) {
    width = image.width
    height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { buffer in
      let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    self.bytes = bytes
  }
  func pixel(_ x: Int, _ y: Int) -> [Int] { (0..<3).map { Int(bytes[(y * width + x) * 4 + $0]) } }
}

/// The smallest HTTP server the checks need: `files` by path, `/put/…` stores, `/within/…` and `/away/…` redirect
@MainActor
final class TestServer {
  var files: [String: Data] = [:]
  var hits = 0
  let port: Int
  private let listener: NWListener
  init() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    let listener = try NWListener(using: parameters)
    self.listener = listener
    let connections = AsyncStream<NWConnection>.makeStream()
    listener.newConnectionHandler = { connections.continuation.yield($0) }
    port = await withCheckedContinuation { continuation in
      listener.stateUpdateHandler = { [weak listener] state in
        guard case .ready = state else { return }
        listener?.stateUpdateHandler = nil
        continuation.resume(returning: Int(listener?.port?.rawValue ?? 0))
      }
      listener.start(queue: .main)
    }
    Task { [weak self] in
      for await connection in connections.stream {
        connection.start(queue: .main)
        Task { await self?.serve(connection) }
      }
    }
  }
  func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

  private func serve(_ connection: NWConnection) async {
    var data = Data()
    func more() async -> Bool {
      await withCheckedContinuation { continuation in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { content, _, isDone, error in
          let content = content
          MainActor.assumeIsolated {
            if let content { data.append(content) }
            continuation.resume(returning: content != nil && error == nil)
          }
        }
      }
    }
    while data.range(of: Data("\r\n\r\n".utf8)) == nil { guard await more() else { return connection.cancel() } }
    let end = data.range(of: Data("\r\n\r\n".utf8))!
    let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
    let words = lines[0].split(separator: " ").map(String.init), path = words.count > 1 ? words[1] : "/"
    let length = lines.first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
    while data.count - end.upperBound < length { guard await more() else { break } }
    hits += 1
    var status = "200 OK", headers = "", answer = Data()
    if path.hasPrefix("/put/"), words[0] == "PUT" {
      files[path] = Data(data[end.upperBound...])
    } else if path.hasPrefix("/within/") {
      (status, headers) = ("302 Found", "Location: http://127.0.0.1:\(port)/\(path.dropFirst(8))\r\n")
    } else if path.hasPrefix("/away/") {
      (status, headers) = ("302 Found", "Location: http://localhost:\(port)/\(path.dropFirst(6))\r\n")
    } else if path == "/refuse" {
      status = "403 Forbidden"
    } else if let file = files[path] { answer = file } else { status = "404 Not Found" }
    let head = "HTTP/1.1 \(status)\r\n\(headers)Content-Length: \(answer.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
    connection.send(content: Data(head.utf8) + answer, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
  }
}
#endif

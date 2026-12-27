//
//  WebKit private.swift
//  Hub
//
//  Every call WebKit doesn't document, for JavaScript services that draw (docs/JavaScript-Services.md). Each is asked for
//  by name and skipped where WebKit doesn't have it: what happens then is written beside it, and everything still works.
//  They are here and nowhere else, so a build without them is one file away.
//

#if os(macOS) || os(iOS)
import WebKit

@MainActor
enum WebKitPrivate {
  /// A page in a window nobody sees keeps its layers and its clock. Without it (iOS has none and needs none: its window is
  /// behind Hub's, not covered) macOS may slow the page's timers down; pages that are told each moment don't need them.
  static func keepAwake(_ web: WKWebView) {
    call(web, "_setWindowOcclusionDetectionEnabled:", false)
  }
  /// How many pixels a point has in the page's layers. Without it they have the screen's own: a film in 4K gets softer
  /// where the screen has fewer.
  static func setScale(_ scale: CGFloat, _ web: WKWebView) -> Bool {
    let selector = NSSelectorFromString("_setOverrideDeviceScaleFactor:")
    guard web.responds(to: selector) else { return false }
    typealias Function = @convention(c) (AnyObject, Selector, CGFloat) -> Void
    unsafeBitCast(web.method(for: selector), to: Function.self)(web, selector, scale)
    return true
  }
  /// Waits until what the page's script last changed is in its layers. Without it two animation frames are waited for,
  /// about a quarter slower.
  static func presented(_ web: WKWebView) async -> Bool {
    let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
    guard web.responds(to: selector) else { return false }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let once = Once(continuation), id = ObjectIdentifier(web)
      waiting[id] = once
      let done: @convention(block) () -> Void = {
        once.resume()
        MainActor.assumeIsolated { if waiting[id] === once { waiting[id] = nil } }
      }
      typealias Function = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
      unsafeBitCast(web.method(for: selector), to: Function.self)(web, selector, done)
    }
    return true
  }
  private static var waiting: [ObjectIdentifier: Once] = [:]
  /// The page's process is gone: nothing it was asked for is presented anymore
  static func gone(_ web: WKWebView) { waiting.removeValue(forKey: ObjectIdentifier(web))?.resume() }
  /// Ends the page's process, which an endless loop keeps busy. Without it WebKit ends it some time after the page is let go.
  static func kill(_ web: WKWebView) {
    let selector = NSSelectorFromString("_killWebContentProcess")
    guard web.responds(to: selector) else { return }
    typealias Function = @convention(c) (AnyObject, Selector) -> Void
    unsafeBitCast(web.method(for: selector), to: Function.self)(web, selector)
  }

  private static func call(_ web: WKWebView, _ name: String, _ value: Bool) {
    let selector = NSSelectorFromString(name)
    guard web.responds(to: selector) else { return }
    typealias Function = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(web.method(for: selector), to: Function.self)(web, selector, value)
  }
  /// WebKit calls back when the page goes away too, and has called twice then
  private final class Once: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func resume() {
      continuation?.resume()
      continuation = nil
    }
  }
}
#endif

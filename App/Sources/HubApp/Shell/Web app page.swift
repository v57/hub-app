//
//  Web app page.swift
//  Hub
//
//  A service app that is a web page (Docs/Apps/ui.md, "Web apps") on Android, through PlatformWeb: what HubUI's
//  HubWebAppView is with WebKit. The page stays on its declared origins: leaving them asks and opens the browser. Pages
//  on the app's own origin get `window.hub`: `hub.token()` and `hub.send(path, body)`, only for paths under the app's.
//

#if os(Android)
import ComponentKit
import Foundation
import HubService
import PlatformWeb
import SwiftUI

struct WebAppPage: View {
  let header: AppHeader
  @Environment(Hub.self) private var hub
  @Environment(\.openURL) private var openURL
  @State private var page: PlatformWebPage?
  @State private var leaving: URL?
  @State private var invalid = false

  var body: some View {
    Group {
      if let page {
        VStack(spacing: 0) {
          address(page)
          if let error = page.errorMessage {
            EmptyState(systemImage: "globe", title: "Couldn’t Open the Page", message: "\(error)")
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          } else {
            PlatformWebView(page)
          }
        }
      } else if invalid {
        EmptyState(systemImage: "globe", title: "No Page", message: "\(header.name) doesn’t give a valid page address.")
      } else {
        Color.clear
      }
    }
    .task(id: header.path) { open() }
    .alert("Leave \(header.name)?", isPresented: Binding { leaving != nil } set: { if !$0 { leaving = nil } }) {
      Button("Open in Browser") {
        if let leaving { openURL(leaving) }
        leaving = nil
      }
      Button("Stay", role: .cancel) { leaving = nil }
    } message: {
      Text("The page wants to open \(leaving?.host() ?? leaving?.absoluteString ?? ""), which isn’t part of this app.")
    }
  }

  private func address(_ page: PlatformWebPage) -> some View {
    let isSecure = page.url?.scheme == "https"
    return HStack(spacing: 6) {
      Image(systemName: isSecure ? "lock.fill" : "lock.open").foregroundStyle(isSecure ? AnyShapeStyle(.secondary) : AnyShapeStyle(Hue.orange.text))
      Text(page.url?.host() ?? "").lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 0)
      if page.isLoading { ProgressView().controlSize(.small) }
      Button("Reload", systemImage: "arrow.clockwise") { page.reload() }.labelStyle(.iconOnly).buttonStyle(.kitIcon)
    }
    .kitFont(.caption)
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
  }

  private func open() {
    guard let web = header.web, let url = web.url(hub: hub.client.currentURL), let own = Origin(url) else { return invalid = true }
    let origins = [own] + (web.origins ?? []).compactMap { URL(string: $0).flatMap(Origin.init) }
    let page = PlatformWebPage()
    page.decidePolicy = { navigation in
      guard let target = navigation.url else { return .cancel }
      // Frames inside the page load freely; they never get the bridge
      if !navigation.isMainFrame || target.scheme == "about" || target.scheme == "blob" { return .allow }
      if let origin = Origin(target), origins.contains(origin) { return .allow }
      leaving = target
      return .cancel
    }
    page.bridge = PlatformWebPage.Bridge(
      origin: url, script: Self.script(header), answer: WebAppCalls(header: header, hub: hub.client).answer)
    page.load(url)
    self.page = page
  }

  private static func script(_ header: AppHeader) -> String {
    func json(_ value: String) -> String { (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\"" }
    return """
      window.hub = Object.freeze({
        app: \(json(header.path)),
        name: \(json(header.name)),
        token: () => post({ type: 'token' }),
        send: (path, body) => post({ type: 'send', path, body: body === undefined ? null : body }),
      })
      window.dispatchEvent(new Event('hubready'))
      """
  }

  struct Origin: Hashable {
    let scheme: String, host: String, port: Int

    init?(_ url: URL) {
      guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
      self.scheme = scheme
      self.host = host
      port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : 0)
    }
  }
}

/// What a web app's page asks of its hub, as the user
@MainActor final class WebAppCalls {
  private struct Call: Decodable {
    var type: String
    var path: String?
    var body: AnyCodable?
  }

  struct Refusal: Error, CustomStringConvertible {
    let description: String
  }

  private let header: AppHeader
  private let hub: HubClient
  private var token: (value: String, expires: Date)?

  init(header: AppHeader, hub: HubClient) {
    self.header = header
    self.hub = hub
  }

  func answer(_ json: String) async throws -> String {
    guard let call = try? JSONDecoder().decode(Call.self, from: Data(json.utf8)) else { throw Refusal(description: "Unknown request") }
    switch call.type {
    case "token":
      guard header.web?.token == true else { throw Refusal(description: "This app has no page tokens") }
      return String(decoding: try JSONEncoder().encode(try await pageToken()), as: UTF8.self)
    case "send":
      guard let path = call.path, path.hasPrefix(header.path + "/") else {
        throw Refusal(description: "Pages can only call paths under \(header.path)/")
      }
      let output: AnyCodable = try await hub.send(path, call.body)
      return String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
    default:
      throw Refusal(description: "Unknown request \(call.type)")
    }
  }

  /// A cached token while it has 30 seconds left
  private func pageToken() async throws -> String {
    if let token, token.expires.timeIntervalSinceNow > 30 { return token.value }
    let value: String = try await hub.send(header.path + "/token")
    token = (value, Self.expiry(of: value) ?? Date().addingTimeInterval(60))
    return value
  }

  private static func expiry(of token: String) -> Date? {
    struct Payload: Decodable { var exp: Double }
    guard var payload = token.split(separator: ".").first.map(String.init) else { return nil }
    payload = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload), let value = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
    return Date(timeIntervalSince1970: value.exp)
  }
}
#endif

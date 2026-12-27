//
//  JS package.swift
//  Hub
//
//  What a JavaScript service is made of, and the rules its code is held to. A package is a record of the hub's shared
//  store (collection `js`): `service.json` as its info, its files as its value. `hub js` in Core/hub writes them and checks
//  the same things; docs/JavaScript-Services.md is for people who write one.
//

import Foundation
import HubService

struct JSManifest: Codable, Hashable, Sendable {
  struct Function: Codable, Hashable, Sendable {
    var description: String?
    /// An `async function*`: each `yield` is a value of a stream
    var stream: Bool?
    /// Calls at once on this device
    var limit: Int?
    /// Seconds a call may take
    var timeout: Int?
    var input: AnyCodable?
    var output: AnyCodable?
    var isStream: Bool { stream == true }
    var callLimit: Int { min(max(limit ?? 1, 1), 16) }
    var seconds: Int { min(max(timeout ?? 3600, 1), 86400) }
  }
  var schema: Int
  var name: String
  var description: String?
  var version: String?
  var symbol: String?
  var main: String
  var hosts: [String]?
  var functions: [String: Function]

  /// Why this device won't run it: made for a newer Hub, or not made by `hub js`
  func problem(id: String) -> String? {
    guard schema == 1 else { return String(localized: "It needs a newer Hub.") }
    guard Self.isId(id), !functions.isEmpty, functions.keys.allSatisfy(Self.isFunction) else {
      return String(localized: "Its service.json isn’t valid.")
    }
    return nil
  }
  static func isId(_ text: String) -> Bool { text.wholeMatch(of: /[a-z0-9][a-z0-9\-]{0,63}/) != nil }
  static func isFunction(_ text: String) -> Bool { text.wholeMatch(of: /[A-Za-z][A-Za-z0-9]{0,63}/) != nil }
}

/// The value of the record
struct JSFiles: Codable, Sendable {
  enum File: Codable, Sendable {
    case text(String)
    case data(Data)
    private struct Binary: Codable { var base64: Data }
    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let text = try? container.decode(String.self) { self = .text(text) } else { self = .data(try container.decode(Binary.self).base64) }
    }
    func encode(to encoder: Encoder) throws {
      var container = encoder.singleValueContainer()
      switch self {
      case .text(let text): try container.encode(text)
      case .data(let data): try container.encode(Binary(base64: data))
      }
    }
    var data: Data {
      switch self {
      case .text(let text): Data(text.utf8)
      case .data(let data): data
      }
    }
  }
  var files: [String: File]
}

/// Which addresses a call may reach: those its caller put into the input, and the hosts `service.json` lists
struct JSAccess: Sendable {
  let hosts: [String]
  let urls: Set<URL>
  init(hosts: [String], input: AnyCodable?) {
    self.hosts = hosts.map { $0.lowercased() }
    var urls = Set<URL>()
    func collect(_ value: AnyCodable) {
      switch value {
      case .string(let text): if let url = URL(string: text), url.isWeb { urls.insert(url) }
      case .array(let list): list.forEach(collect)
      case .dictionary(let values): values.values.forEach(collect)
      default: break
      }
    }
    if let input { collect(input) }
    self.urls = urls
  }
  func allows(_ url: URL) -> Bool { url.isWeb && (urls.contains(url) || allowsHost(of: url)) }
  /// A server may send a request on within itself or to a listed host, not to the network this device is on
  func allowsRedirect(from: URL, to: URL) -> Bool {
    guard to.isWeb, from.scheme != "https" || to.scheme == "https" else { return false }
    return allows(to) || (from.host()?.lowercased() == to.host()?.lowercased() && from.webPort == to.webPort)
  }
  private func allowsHost(of url: URL) -> Bool {
    guard let host = url.host()?.lowercased() else { return false }
    let port = url.webPort, isDefault = port == (url.scheme?.lowercased() == "https" ? 443 : 80)
    return hosts.contains { pattern in
      let parts = pattern.split(separator: ":", maxSplits: 1)
      guard let name = parts.first, parts.count == 2 ? Int(parts[1]) == port : isDefault else { return false }
      return name.hasPrefix("*.") ? host.hasSuffix(name.dropFirst()) : host == name
    }
  }
}
private extension URL {
  var isWeb: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") && host()?.isEmpty == false }
  var webPort: Int { port ?? (scheme?.lowercased() == "https" ? 443 : 80) }
}

/// A folder of a call or a package: names go below it, never out of it
struct JSFolder: Sendable {
  let root: URL
  func url(_ path: String) throws -> URL {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard !path.isEmpty, path.utf8.count <= 1024, !path.contains("\0"),
      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { throw HubError.invalidInput("invalid file name: \(path)") }
    return parts.reduce(root) { $0.appending(path: $1, directoryHint: .notDirectory) }
  }
  /// The same, with its folder made
  func target(_ path: String) throws -> URL {
    let url = try url(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return url
  }
  func existing(_ path: String) throws -> URL {
    let url = try url(path)
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { throw HubError.notFound("no file \(path)") }
    return url
  }
}

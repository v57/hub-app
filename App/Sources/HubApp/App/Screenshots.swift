//
//  Screenshots.swift
//  Hub
//
//  `screenshot=<page>` (Debug, the App Store screenshot tests in Tests/Screenshots.swift): the window with the `--demo`
//  hubs, open at that page as `--open` would open it.
//

#if DEBUG
import Foundation

enum ScreenshotPage: String, CaseIterable {
  case home, connections, requests, lockdown, translate, chat, image, video

  static let current: ScreenshotPage? = ProcessInfo.processInfo.environment["screenshot"].flatMap(ScreenshotPage.init)

  /// The page, as `--open` names it
  var open: String {
    switch self {
    case .home: "Home"
    case .connections, .requests, .lockdown: "Home/\(rawValue)"
    case .translate, .chat, .image, .video: "sharedServices"
    }
  }
  /// The service Shared Services shows tried
  var service: AppServices.Service? {
    switch self {
    case .translate: .translate
    case .chat: .chat
    case .image: .imageEncoder
    case .video: .videoEncoder
    case .home, .connections, .requests, .lockdown: nil
    }
  }
}

/// `--demo-keys <folder>` (Debug, the showcase video): the app's service key, its device key and the hub keys it pins
/// are files in that folder instead of Keychain items, and this device is named `--demo-device <name>` ("Studio Mac"),
/// so an ad-hoc signed copy without entitlements runs in a fake home: it never reads or writes the user's Keychain
/// (the data protection keychain refuses a build without entitlements, which crashed at `KeyChain.main`) and never
/// shows this Mac's own name.
enum DemoKeys {
  static let folder: URL? = {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: "--demo-keys"), index + 1 < arguments.count else { return nil }
    let folder = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return folder
  }()
  static let deviceName: String = {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: "--demo-device"), index + 1 < arguments.count else { return "Studio Mac" }
    return arguments[index + 1]
  }()
}
#endif

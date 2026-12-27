//
//  JS services.swift
//  Hub
//
//  The JavaScript services of one hub: follows the packages published on it (`js` in its shared store) and, while this
//  device shares JavaScript services with it, offers their functions as `js/<package>/<function>`. Publishing needs a
//  permission on the hub and nothing on this device: a new package or version is here a moment later.
//

import Channel
import CryptoKit
import Foundation
import HubService
import Observation

@MainActor
@Observable
final class JSServices {
  static let collection = "js"
  static let hosts = ["js/*"]
  typealias Package = StoreRecord<JSManifest, AnyCodable>
  unowned let hub: Hub
  /// By name
  private(set) var packages: [Package] = []
  /// Why this device doesn't offer a package
  private(set) var problems: [String: String] = [:]
  /// The hub has a list, even an empty one
  private(set) var isLoaded = false
  var isEnabled: Bool { didSet { if isEnabled != oldValue { update() } } }
  @ObservationIgnored private var viewers = 0
  @ObservationIgnored private var watching: Task<Void, Never>?
  @ObservationIgnored private var records: [String: Package] = [:]
#if os(macOS) || os(iOS)
  @ObservationIgnored private var offered: [String: (service: JSService, group: HubService.Group)] = [:]
#endif

  init(hub: Hub, isEnabled: Bool) {
    self.hub = hub
    self.isEnabled = isEnabled
    observe()
  }
  /// Whether the hub keeps services (its server is new enough)
  var isSupported: Bool { hub.api.contains(HubStore.path) }
  /// This device is an owner's
  var canRemove: Bool { hub.api.contains("hub/store/collection") }

  /// An owner's hub gets its list when they first share, so others can publish to it
  func turnedOn() {
    guard isSupported else { return }
    Task { try? await Self.createList(hub.client.store) }
  }
  static func createList(_ store: HubStore) async throws {
    try await store.configure(collection, title: "JavaScript services", read: .devices, readName: "JavaScript: See services", writeName: "JavaScript: Publish services")
  }
  func remove(_ package: Package) async throws { try await hub.client.store.delete(package.id, in: Self.collection, if: package.revision) }
  /// Follows the list while a page shows it, also when this device doesn't share
  func follow() async {
    viewers += 1
    update()
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    viewers -= 1
    update()
  }

  private func observe() {
    withObservationTracking { _ = isSupported } onChange: { [weak self] in Task { @MainActor in self?.observe() } }
    update()
  }
  private func update() {
#if os(macOS) || os(iOS)
    let hosts = isEnabled && isSupported ? Self.hosts : []
    if hub.service.hosts != hosts { hub.service.hosts = hosts }
#endif
    let wanted = isSupported && (isEnabled || viewers > 0)
    if wanted, watching == nil {
      watching = Task { [weak self] in
        while !Task.isCancelled {
          guard let store = self?.hub.client.store else { return }
          do {
            for try await update: StoreUpdate<JSManifest, AnyCodable> in store.watch(Self.collection) { self?.apply(update) }
          } catch {}
          // Refused: the permission, or the list itself, may come later
          try? await Task.sleep(for: .seconds(10))
        }
      }
    } else if !wanted, let watching {
      watching.cancel()
      self.watching = nil
      records = [:]
      isLoaded = false
    }
    offer()
  }
  private func apply(_ update: StoreUpdate<JSManifest, AnyCodable>) {
    update.apply(to: &records)
    isLoaded = true
    offer()
  }

  private func offer() {
    packages = records.values.sorted { ($0.info?.name ?? $0.id).localizedStandardCompare($1.info?.name ?? $1.id) == .orderedAscending }
    var problems: [String: String] = [:]
    for package in packages {
      problems[package.id] = package.info.map { $0.problem(id: package.id) } ?? String(localized: "It needs a newer Hub.")
    }
    self.problems = problems
#if os(macOS) || os(iOS)
    let wanted = isEnabled ? packages.filter { problems[$0.id] == nil } : []
    let ids = Set(wanted.map(\.id))
    var changed = false
    for (id, old) in offered where !ids.contains(id) {
      changed = true
      offered[id] = nil
      old.group.remove()
      old.service.retire()
      if isLoaded, records[id] == nil { JSFunctions.forget(scope: old.service.scope) }
    }
    for package in wanted where offered[package.id]?.service.revision != package.revision {
      guard let manifest = package.info else { continue }
      changed = true
      // The hub hears of both at once (updates wait 100 ms), so what both have never goes away
      let old = offered[package.id]
      old?.group.remove()
      old?.service.retire()
      let service = service(package, manifest)
      offered[package.id] = (service, register(service))
    }
    if changed { hub.service.sendServiceUpdates() }
#endif
  }

#if os(macOS) || os(iOS)
  private func service(_ package: Package, _ manifest: JSManifest) -> JSService {
    let store = hub.client.store, id = package.id, revision = package.revision
    let scope = SHA256.hash(data: Data("\(hub.id.absoluteString)\n\(id)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    return JSService(id: id, revision: revision, manifest: manifest, scope: scope) {
      let record: StoreRecord<JSManifest, JSFiles> = try await store.get(id, in: Self.collection)
      // Published again since: the new one is about to be offered
      guard record.revision == revision else { throw HubError.unavailable("\(id) was just updated: call it again") }
      guard let files = record.value else { throw HubError("The files of \(id) can’t be read") }
      return files
    }
  }
  private func register(_ service: JSService) -> HubService.Group {
    var group = hub.service.group(enabled: true)
    for (name, function) in service.manifest.functions.sorted(by: { $0.key < $1.key }) {
      let path = "js/\(service.id)/\(name)"
      let options = HubService.Options(
        limit: function.callLimit, permissions: .init(group: "JavaScript", name: "\(service.manifest.name): \(name)"),
        shutdown: .end, title: "\(service.manifest.name): \(name)", description: function.about, deriveSchemas: false)
      if function.isStream {
        group = group.stream(path, options: options) { (input: AnyCodable?, continuation) in
          try await Statistics.updating(.javascript) {
            _ = try await service.call(name, input: input) { continuation.yield($0) }
          }
        }
      } else {
        group = group.post(path, options: options) { (input: AnyCodable?) -> AnyCodable in
          try await Statistics.updating(.javascript) { try await service.call(name, input: input) }
        }
      }
    }
    return group
  }
#endif
}

private extension JSManifest.Function {
  /// For `hub/api/list`: what it does, with the examples it came with
  var about: String? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let example = { (name: String, value: AnyCodable?) in value.flatMap { try? encoder.encode($0) }.map { "\(name): \(String(decoding: $0, as: UTF8.self))" } }
    let parts = [description, example("Input", input), example("Output", output)].compactMap(\.self)
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
  }
}

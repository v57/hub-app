//
//  JS services view.swift
//  Hub
//
//  The packages published on a hub: what this device does with each (Shared Services ▸ JavaScript services), and, on the
//  hub's Services page, who published it and Remove….
//

#if canImport(ComponentKit)
import ComponentKit
import HubService
import SwiftUI

/// Shared Services ▸ JavaScript services: every hub's packages, and whether this device runs them
struct JSServicesPage: View {
  @State private var hubs = Hubs.main
  var body: some View {
    let services = hubs.list.filter(\.isConnected).compactMap { hub in hub.appServices.javascript?.item }.filter(\.isSupported)
    ScrollView {
      VStack(spacing: KitMetrics.gutter) {
        ForEach(services, id: \.hub.id) { JSPackages(services: $0, isPage: true) }
        if services.isEmpty {
          Text("None of your connected hubs stores JavaScript services. Update the hub’s server first.").kitFont(.caption).padding(KitMetrics.gutter)
        }
      }
      .padding(KitMetrics.gutter)
    }
  }
}

/// The packages of one hub. On the hub's Services page it's there only when there are some.
struct JSPackages: View {
  let services: JSServices
  var isPage = false
  @Environment(\.kitIdiom) private var idiom

  var body: some View {
    let hub = services.hub
    ZStack {
      if isPage || !services.packages.isEmpty {
        KitSection(isPage ? "\(hub.settings.name)" : "JavaScript services", meta: [String(localized: "\(services.packages.count) published")], systemImage: AppServices.Service.javascript.image, hue: .purple) {
          ForEach(services.packages) { JSPackageRow(services: services, package: $0) }
          if services.packages.isEmpty {
            Text(services.isLoaded ? "Nothing is published yet. Publish a folder with `hub js publish`." : "This device can’t see this hub’s JavaScript services. An owner approves it under Devices.")
              .kitFont(.caption).padding(8)
          }
        }
      }
    }
    // Only while it's on screen: a device that shares follows them anyway
    .task(id: ObjectIdentifier(services)) { await services.follow() }
  }
}

private struct JSPackageRow: View {
  let services: JSServices
  let package: JSServices.Package
  @State private var confirms = false
  @State private var error: String?
  @HubState(\.devices) private var devices

  var body: some View {
    let name = package.info?.name ?? package.id
    SidebarRow("\(name)", subtitle: "\(error ?? services.problems[package.id] ?? details)") {
      Image(systemName: package.info?.symbol ?? "curlybraces").foregroundStyle(.kitSecondary).frame(width: 20)
    } trailing: {
      HStack(spacing: 8) {
        if services.isEnabled, services.problems[package.id] == nil {
          Chip(String(localized: "Runs here"), hue: .green).controlSize(.small)
        } else if services.problems[package.id] != nil {
          Chip(String(localized: "Can’t run"), hue: .orange).controlSize(.small)
        }
        // The hub decides who may. It doesn't tell others with the permission to publish: they have `hub js remove`
        if services.canRemove {
          Button("Remove \(name)…", systemImage: "trash") { confirms = true }
            .buttonStyle(.kitIcon)
        }
      }
    }
    .kitConfirmation(
      "Remove \(name)?", isPresented: $confirms,
      message: "Every device stops offering it, and calls to it fail. Publishing it again brings it back.", systemImage: "trash", confirm: "Remove"
    ) {
      Task {
        error = nil
        do { try await services.remove(package) } catch {
          self.error = (error as? HubError)?.message ?? error.localizedDescription
        }
      }
    }
  }
  private var details: String {
    var parts = ["js/\(package.id)"]
    if let version = package.info?.version { parts.append(version) }
    parts.append(String(localized: "revision \(package.revision)"))
    if let by = package.by, let publisher = by.device.flatMap({ id in devices.first { $0.id == id }?.name }) ?? by.key.map({ String(localized: "key \(String($0.suffix(9)))") }) {
      parts.append(String(localized: "published by \(publisher)"))
    }
    return parts.joined(separator: " · ")
  }
}
#endif

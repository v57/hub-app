//
//  RootView.swift
//  Hub
//
//  The window: the sidebar, and the page its selection opens. On iPhone the sidebar is the root list and pages push.
//

#if canImport(ComponentKit)
import SwiftUI
import ComponentKit
import HubService
import HubUI

/// Sheets and confirmations any page can ask the window for
@MainActor @Observable
final class ShellModel {
  var sheet: Sheet?
  /// The hub whose removal waits for a confirmation
  var removing: Hub?
  enum Sheet: Identifiable, Hashable {
    case connect
    /// Browse Through My Own Internet
    case browseOwnInternet
    /// Use This Mac's Internet Anywhere
    case internetSetup
    var id: Self { self }
  }
}

struct RootView: View {
  @State private var navigator = Navigator.main
  @State private var shell = ShellModel()
  @State private var pairingRouter = PairingRouter.main
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  @State private var compactColumn = NavigationSplitViewColumn.sidebar
  @Environment(\.kitIdiom) private var idiom

  var body: some View {
    NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
      HubSidebar(columnVisibility: $columnVisibility)
        .toolbar(removing: .sidebarToggle)
        // iPad: the kit's width (300), where the bottom bar's status keeps its count beside the search, Copy My Key,
        // Connect and the sidebar toggle; at 264 it was only "• …"
        .navigationSplitViewColumnWidth(
          min: idiom == .pad ? KitMetrics.sidebarMinWidth(idiom) : 240, ideal: idiom == .pad ? KitMetrics.sidebarWidth : 264,
          max: 360)
    } detail: {
      Group {
        if idiom == .phone {
          NavigationStack { DetailView() }
        } else {
          DetailView()
        }
      }
      .kitSidebarToggle(columnVisibility: $columnVisibility)
    }
    .kitPageHue(navigator.route?.hue)
    .environment(shell)
    .kitSheet(item: $shell.sheet) { sheet in
      switch sheet {
      case .connect: ConnectSheet()
      case .browseOwnInternet: BrowseOwnInternetSheet()
      case .internetSetup:
#if os(macOS) && canImport(HubServer)
        InternetSetupSheet()
#else
        EmptyView()
#endif
      }
    }
    // A hub://pair link opened from outside: pair with that hub
    .kitSheet(item: Binding { pairingRouter.pending.map(PendingPairing.init) } set: { if $0 == nil { pairingRouter.dismiss() } }) { pending in
      PairingSheet(link: pending.link)
    }
    .kitDialog(
      "Remove \(shell.removing?.settings.name ?? "Hub")?",
      isPresented: Binding { shell.removing != nil } set: { if !$0 { shell.removing = nil } },
      message: "This app forgets the hub and its address. The hub keeps your key until an owner removes it.",
      systemImage: "trash", hue: .red, confirm: "Remove", role: .destructive
    ) {
      guard let hub = shell.removing else { return }
      let isOpen = Navigator.main.route?.hubID == hub.id
      // iPhone: the hub's pushed page goes back first, while the list that pushed it is still there to pop it
      if isOpen && idiom == .phone { Navigator.main.popHubPages += 1 }
      Task {
        if isOpen && idiom == .phone { await Task.yield() }
        if isOpen { Navigator.main.route = .allHubs }
        if let agent = HubNetworkBackend.current?.agent { await hub.net.leaveNetwork(through: agent) }
        Hubs.main.remove(with: hub.settings)
      }
    }
    .modifier(RouteFollower(compactColumn: $compactColumn))
    .onChange(of: NetworkInvitationRouter.main.pendingInput) { _, input in
      // A browse link goes to Browse Through My Own Internet, which joins and switches to that device's internet.
      // Connect or Browse already up takes the link itself.
      guard !input.isEmpty, shell.sheet != .connect, shell.sheet != .browseOwnInternet else { return }
      shell.sheet = NetworkInvitationRouter.main.pendingIsBrowse ? .browseOwnInternet : .connect
    }
    .onAppear {
      // iPhone: until a hub is set up, the welcome is the first screen
      if Hubs.main.list.isEmpty { compactColumn = .detail }
#if DEBUG
      // `--open` on iPhone: the page, not the root list; `--sheet connect|browse|internet-setup`: that sheet at launch
      if Navigator.openAtLaunch != nil && navigator.route != .allHubs { compactColumn = .detail }
      if let index = CommandLine.arguments.firstIndex(of: "--sheet") {
        let name = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : "connect"
        shell.sheet = name == "browse" ? .browseOwnInternet : name == "internet-setup" ? .internetSetup : .connect
      }
#endif
    }
#if DEBUG
    // `--net-test`: drives this device's Hub Network and prints each step (NetTest)
    .task {
#if !os(tvOS) && canImport(Network) && canImport(Darwin)
      if NetTest.isRequested { await NetTest.run() }
#endif
    }
    // `--camera-on`, `--camera-watch`: drives the security camera across devices (CameraDriver)
    .task {
      if CameraDriver.isRequested { await CameraDriver.run() }
    }
#if canImport(S3ServerSwift)
    // `--storage-on`: shares this device's storage with a hub (StorageDriver)
    .task {
      if StorageDriver.isRequested { await StorageDriver.run() }
    }
#endif
    // `--connect ws://127.0.0.1:2097 --code ABC-123`: pairs with a hub at launch, for checks against a real hub
    .task {
      let arguments = CommandLine.arguments
      // `--forget ws://127.0.0.1:2097`: removes a hub a check added
      if let index = arguments.firstIndex(of: "--forget"), index + 1 < arguments.count,
         let hub = Hubs.main.list.first(where: { $0.settings.address.absoluteString == arguments[index + 1] }) {
        Hubs.main.remove(with: hub.settings)
      }
      guard let index = arguments.firstIndex(of: "--connect"), index + 1 < arguments.count,
            let url = URL(hubAddress: arguments[index + 1]) else { return }
      let code = arguments.firstIndex(of: "--code").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } ?? ""
      if let hub = await Hubs.main.connect(.init(name: url.name ?? url.absoluteString, address: url), code: code, named: false, pairing: HubPairing()) {
        navigator.open(hub)
      }
    }
#endif
  }
}

/// A new page shows the detail column (iPhone). A modifier of its own, so a page change updates it, not the window's
/// body with the split view, the sidebar and the page.
private struct RouteFollower: ViewModifier {
  @Binding var compactColumn: NavigationSplitViewColumn
  @State private var navigator = Navigator.main

  func body(content: Content) -> some View {
    content.onChange(of: navigator.route) { old, new in
      // Back from a hub's page leaves the route on the hub's list, which is already on screen: showing the detail
      // column again would push a second list when the column isn't known to be showing (a route restored at launch)
      if case .hub(let id, _) = old, new == .hubHome(id) { return }
      compactColumn = .detail
    }
  }
}

/// The page the sidebar's selection opens
struct DetailView: View {
  @State private var navigator = Navigator.main
  @State private var hubs = Hubs.main
  @Environment(\.kitIdiom) private var idiom

  var body: some View {
    let route = navigator.route ?? .allHubs
    if idiom == .phone, let target = Self.phoneHub(route), let hub = hubs.list.first(where: { $0.id == target.hub }) {
      // iPhone: a hub's pages are its list, which pushes the routed page (a page opening another swaps it)
      HubPagesList(opening: target.page).hub(hub).id(hub.id)
    } else {
      pages(route)
        .kitPageChange(route)
    }
  }

  /// The hub and page of a route that iPhone shows as the hub's list, with the page pushed
  private static func phoneHub(_ route: Route) -> (hub: Hub.ID, page: HubPage?)? {
    switch route {
    case .hub(let id, let page): (id, page)
    case .hubHome(let id): (id, nil)
    default: nil
    }
  }

  @ViewBuilder private func pages(_ route: Route) -> some View {
    switch route {
    case .allHubs:
      AllHubsView()
    case .hub(let id, let page):
      if let hub = hubs.list.first(where: { $0.id == id }) {
        HubPageView(page: page).hub(hub).id(hub.id)
      } else {
        AllHubsView()
      }
    case .app(let id, let path):
      if let hub = hubs.list.first(where: { $0.id == id }) {
        ServiceAppPage(path: path).hub(hub).id("\(id)/\(path)")
      } else {
        AllHubsView()
      }
    case .hubHome(let id):
      if let hub = hubs.list.first(where: { $0.id == id }) {
        HubPagesList().hub(hub).id(hub.id)
      } else {
        AllHubsView()
      }
    case .device(let page):
      DevicePageView(page: page)
    }
  }
}

extension Color {
  /// Hub's accent: the red of its icon
  static let hubAccent = Color(.sRGB, red: 1, green: 0.22, blue: 0.235)
}
#endif

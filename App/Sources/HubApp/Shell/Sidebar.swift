//
//  Sidebar.swift
//  Hub
//
//  The fast way to every feature: hubs on top (sorted, the unreachable ones behind Show More), the open hub's pages in
//  three cards that wait at the bottom however long the list gets, then what this device offers.
//

#if canImport(ComponentKit)
import SwiftUI
import ComponentKit
import HubService

struct HubSidebar: View {
  @Binding var columnVisibility: NavigationSplitViewVisibility
  @State private var navigator = Navigator.main
  @State private var hubs = Hubs.main
  @State private var search = ""
  @State private var copied = false
  @Environment(\.kitIdiom) private var idiom
  @Environment(ShellModel.self) private var shell

  var body: some View {
    KitSidebar(
      selection: $navigator.route, searchText: $search, searchPrompt: "Search Hubs",
      columnVisibility: idiom.isTouch ? $columnVisibility : nil
    ) {
      if idiom != .pad || navigator.openHub == nil || !search.isEmpty {
        HubsSection(search: search)
          .kitSticky()
      }
      if let hub = navigator.openHub, search.isEmpty, idiom != .phone {
        OpenHubSections(hub: hub).hub(hub)
      }
      if search.isEmpty {
        // This device's network, whichever hub is open: at the bottom on the Mac and iPad, under the hubs on iPhone
        if !HubNets.isAvailable {
        } else if idiom == .phone {
          HubNetworkCard()
        } else {
          StickyNetworkCard()
        }
        ThisDeviceSection()
      }
    } bottomBar: {
      Button(copied ? "Copied" : "Copy My Key", systemImage: copied ? "checkmark" : "key") { copyKey() }
      Button("Connect to a Hub", systemImage: "plus") { shell.sheet = .connect }
    }
    .status {
      let online = hubs.list.filter(\.isConnected).count
      let total = hubs.list.count
      // The iPad's bar holds the search, this, Copy My Key, Connect and the sidebar toggle: the longest that fits
      // ("0 of 0…" and then "• …" before)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 6) {
          StatusDot(hue: online > 0 ? .green : .gray)
          Text("\(online.formatted()) of \(total) online")
        }
        HStack(spacing: 6) {
          StatusDot(hue: online > 0 ? .green : .gray)
          Text("\(online.formatted())/\(total) online")
        }
        HStack(spacing: 4) {
          StatusDot(hue: online > 0 ? .green : .gray)
          Text("\(online)/\(total)")
        }
        .accessibilityLabel(Text("\(online.formatted()) of \(total) online"))
      }
    }
    .navigationTitle("Hub")
  }

  private func copyKey() {
    // Each hub knows this device by its own key; away from any hub, the shared one
    KitPasteboard.copy(navigator.openHub?.key ?? KeyChain.main.publicKey())
    withAnimation(.kit) { copied = true }
    Task {
      try? await Task.sleep(for: .seconds(2))
      withAnimation(.kit) { copied = false }
    }
  }
}

/// The Hub Network card at the bottom on the Mac and iPad: whole there while its page (or no hub) is open, else its
/// title. A view of its own so the sidebar's body doesn't read the route (every page change rebuilt the sidebar).
private struct StickyNetworkCard: View {
  @State private var navigator = Navigator.main

  var body: some View {
    HubNetworkCard()
      .kitSticky(top: .none, bottom: navigator.route?.hubPage == .network || navigator.openHub == nil ? .content : .title)
  }
}

// MARK: - Hubs

/// Every hub this app knows, with All Hubs on top: the reachable ones in the chosen order, the rest behind Show More.
private struct HubsSection: View {
  let search: String
  @State private var navigator = Navigator.main
  @State private var hubs = Hubs.main
  @State private var showsAll = false
  @State private var showsSort = false
  @Environment(ShellModel.self) private var shell

  var body: some View {
    let sorted = navigator.sorted(hubs.list).filter {
      search.isEmpty || $0.settings.name.localizedCaseInsensitiveContains(search)
    }
    let shown = sorted.filter { !$0.reach.isHidden || showsAll || !search.isEmpty }
    let hidden = sorted.count - sorted.filter { !$0.reach.isHidden }.count
    KitSection(
      "Hubs", meta: hubs.list.isEmpty ? [String(localized: "None yet")] : [String(localized: "\(shown.count) of \(hubs.list.count)"), navigator.sort.title], systemImage: "hexagon"
    ) {
      SidebarRow(value: Route.allHubs, "All Hubs") {
        Tile(systemImage: "square.grid.2x2.fill", hue: .accent, style: .solid)
      } trailing: {
        AllHubsCount()
      }
      ForEach(shown) { hub in
        HubRow(hub: hub).hub(hub)
      }
      if hidden > 0 && search.isEmpty {
        SidebarRow(showsAll ? "Show Less" : "Show \(hidden) More") {
          Image(systemName: showsAll ? "chevron.up" : "chevron.down")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Hue.accent.text)
            .frame(width: 24)
        } trailing: {
          Text("offline or off").kitFont(.caption)
        }
        .title(Text(showsAll ? "Show Less" : "Show \(hidden) More").foregroundStyle(Hue.accent.text))
        .action { withAnimation(.kit) { showsAll.toggle() } }
      }
    } accessory: {
      Button("Sort Hubs", systemImage: "arrow.up.arrow.down") { showsSort = true }
        .kitMenu(isPresented: $showsSort) {
          KitMenuOptions(selection: $navigator.sort, options: HubSort.allCases.map { ($0.title, $0) })
          Divider()
          Button(showsAll ? "Hide Offline Hubs" : "Show Offline Hubs") {
            withAnimation(.kit) { showsAll.toggle() }
          }
        }
      Button("Connect to a Hub", systemImage: "plus") { shell.sheet = .connect }
    }
  }
}

/// What all hubs need from you
private struct AllHubsCount: View {
  @State private var hubs = Hubs.main
  var body: some View {
    // Each hub's count is read in its own row; this sums the badges the rows already subscribe to
    let total = hubs.list.reduce(0) { total, hub in
      total + (hub.state.statusBadges.value.security ?? 0) + hub.state.pendingDevices.value.count
    }
    if total > 0 {
      Count(total, .attention)
    }
  }
}

private struct HubRow: View {
  let hub: Hub
  var facts = HubFacts()
  @Environment(\.kitIdiom) private var idiom

  var body: some View {
    // On iPhone a hub pushes the list of its pages
    SidebarRow(value: Route.hubHome(hub.id), hub.settings.name, subtitle: facts.summary) {
      HubTile(hub: hub)
    } trailing: {
      if facts.requests > 0 {
        Count(facts.requests, .attention)
      } else {
        StatusDot(hue: hub.reach.hue, isHollow: hub.reach == .offline)
      }
    }
    .isCurrent(Navigator.main.route?.hubID == hub.id)
    .kitContextMenu { HubMenu(hub: hub) }
  }
}

/// A hub's own actions: the sidebar card's "…", a row's context menu and an All Hubs card's menu
struct HubMenu: View {
  let hub: Hub
  @Environment(ShellModel.self) private var shell

  var body: some View {
    Button("Open", systemImage: "arrow.right.circle") { Navigator.main.open(hub) }
    Button("Copy Address", systemImage: "doc.on.doc") { KitPasteboard.copy(hub.settings.address.absoluteString) }
    if case .hubKeyChanged = hub.refusal, !hub.isBehindItsNetwork {
      // Only when the hub was really reinstalled: otherwise another server answers at this address
      Button("Trust New Hub Key", systemImage: "checkmark.shield") {
        Hubs.main.trustNewKey(of: hub)
      }
      .kitMenuPreview(trustSentence)
    }
    Divider()
    Button("Remove…", systemImage: "trash", role: .destructive) { shell.removing = hub }
  }

  /// What Trust New Hub Key does (Hubs.trustNewKey): a hub on the shared keys moves to keys of its own, so it sees
  /// this device as a new one
  private var trustSentence: String {
    let name = hub.settings.name
    let movesKeys = hub.settings.keys == Hub.Settings.sharedKeys && hub.settings.identityTag == nil
    let approval = movesKeys ? String(localized: " \(name) then sees this \(KitDevice.nameInSentence) as a new device, and an owner approves it again.") : ""
    return String(localized: "Accepts the key \(name) now shows.\(approval) Do this only if you know why it changed.")
  }
}

/// iPad's hub switcher: All Hubs, the reachable hubs in the sidebar's order, the rest in a submenu
private struct HubSwitcherMenu: View {
  @State private var navigator = Navigator.main
  @State private var hubs = Hubs.main

  var body: some View {
    let sorted = navigator.sorted(hubs.list)
    let hidden = sorted.filter(\.reach.isHidden)
    Button("All Hubs", systemImage: "square.grid.2x2") { navigator.route = .allHubs }
    Divider()
    ForEach(sorted.filter { !$0.reach.isHidden }) { hub in
      Toggle(isOn: Binding { navigator.route?.hubID == hub.id } set: { _ in navigator.open(hub) }) {
        Label { Text(hub.settings.name) } icon: { HubTile(hub: hub, size: 22) }
      }
    }
    if !hidden.isEmpty {
      KitSubmenu("Show \(hidden.count) More", systemImage: "ellipsis") {
        ForEach(hidden) { hub in
          Button(hub.settings.name) { navigator.open(hub) }
        }
      }
    }
  }
}

// MARK: - The open hub

/// The open hub's pages in three cards. The card with the open page waits at the bottom whole while it's below the
/// visible area, the others by their titles.
///
/// It reads the open page itself (for which card stays whole at the bottom), so a new page updates these cards, not the
/// whole sidebar.
struct OpenHubSections: View {
  let hub: Hub
  var facts = HubFacts()
  @State private var navigator = Navigator.main
  private var page: HubPage? { navigator.route?.hubPage }
  @State private var showsMenu = false
  @Environment(\.kitIdiom) private var idiom
  @HubState(\.whitelist) private var whitelist

  var body: some View {
    let pages = HubPage.allCases.filter { hub.canOpen($0) }
    KitSection(Text(hub.settings.name)) {
      // `.hub(hub)` on the row itself: the sticky copy of a section at the bottom edge sits outside this view's environment
      ForEach(pages.filter { $0.group == .hub }, id: \.self) { page in
        HubPageRow(hub: hub, page: page).hub(hub)
      }
    } icon: {
      HubTile(hub: hub, size: idiom == .mac ? 24 : 28)
    } meta: {
      MetaLine(facts.summary)
    } accessory: {
      if idiom == .pad {
        // iPad: the open hub's header switches hubs
        if facts.requests > 0 { Count(facts.requests, .attention) }
        Button("Switch Hub", systemImage: "chevron.up.chevron.down") { showsMenu = true }
          .kitMenu(isPresented: $showsMenu) { HubSwitcherMenu() }
      } else {
        Button("More", systemImage: "ellipsis") { showsMenu = true }
          .kitMenu(isPresented: $showsMenu) { HubMenu(hub: hub) }
      }
    }
    .kitSticky(top: .none, bottom: sticky(.hub))
    let access = pages.filter { $0.group == .access }
    if !access.isEmpty {
      KitSection("Access", meta: AccessMeta.parts(facts: facts, hub: hub, lockdown: whitelist.enabled), systemImage: "shield", hue: .orange) {
        ForEach(access, id: \.self) { page in
          HubPageRow(hub: hub, page: page).hub(hub)
        }
      }
      .kitSticky(top: .none, bottom: sticky(.access))
    }
    // The Hub Network card shows the network this device is on; another hub's network is a page of its own
    if hub.canViewNetwork, HubNetworkCard.hub(profile: nil)?.id != hub.id {
      NetworkSection(hub: hub).hub(hub)
        .kitSticky(top: .none, bottom: sticky(.network))
    }
  }

  private func sticky(_ group: HubPage.Group) -> KitStickyBottom {
    page?.group == group ? .content : .title
  }
}

/// iPhone: a hub's pages in the sidebar's cards, pushed instead of selected; the toolbar names the hub, so the first
/// card has no header
struct HubPagesCards: View {
  let hub: Hub
  let open: (HubPage) -> Void
  var facts = HubFacts()
  @HubState(\.whitelist) private var whitelist

  var body: some View {
    let pages = HubPage.allCases.filter { hub.canOpen($0) }
    VStack(spacing: 2) {
      ForEach(pages.filter { $0.group == .hub }, id: \.self) { page in
        HubPageRow(hub: hub, page: page, open: open)
      }
    }
    .padding(KitMetrics.cardPadding)
    .kitSurface(.card)
    let access = pages.filter { $0.group == .access }
    if !access.isEmpty {
      KitSection("Access", meta: AccessMeta.parts(facts: facts, hub: hub, lockdown: whitelist.enabled), systemImage: "shield", hue: .orange) {
        ForEach(access, id: \.self) { page in
          HubPageRow(hub: hub, page: page, open: open)
        }
      }
    }
    if hub.canViewNetwork {
      NetworkSection(hub: hub, open: open)
    }
  }
}

/// The Access card's line: who waits, requests, Lockdown
@MainActor
enum AccessMeta {
  static func parts(facts: HubFacts, hub: Hub, lockdown: Bool) -> [String] {
    var parts = [String]()
    let waiting = facts.pendingDevices.count
    if waiting > 0 { parts.append(String(localized: "\(waiting) waiting")) }
    let requests = facts.badges.security ?? 0
    if requests > 0 { parts.append(String(localized: "\(requests) requests")) }
    if hub.canLockdown { parts.append(lockdown ? String(localized: "Lockdown on") : String(localized: "Lockdown off")) }
    return parts
  }
}

/// A hub page's row, with what it counts at the end; it selects the page, or pushes it with `open`
struct HubPageRow: View {
  let hub: Hub
  let page: HubPage
  var open: ((HubPage) -> Void)?
  var facts = HubFacts()
  @HubState(\.status) private var status
  @HubState(\.launcherInfo) private var launcher
  @HubState(\.whitelist) private var whitelist
  @HubState(\.groups) private var groups
  @HubState(\.hostPending) private var hostPending

  var body: some View {
    if let open {
      SidebarRow(page.title) {
        RowTile(systemImage: page.systemImage)
      } trailing: {
        trailing
      }
      .action { open(page) }
    } else {
      SidebarRow(value: Route.hub(hub.id, page), page.title) {
        RowTile(systemImage: page.systemImage)
      } trailing: {
        trailing
      }
    }
  }

  @ViewBuilder
  private var trailing: some View {
    switch page {
    case .services:
      if facts.services > 0 { Count(status.services.count) }
    case .apps:
      if !facts.apps.isEmpty { Count(facts.apps.count) }
    case .launcher:
      let updates = launcher.apps.filter(\.updateAvailable).count
      if updates > 0 { Count(updates, .attention) }
    case .devices:
      if facts.pendingDevices.isEmpty {
        if !facts.devices.isEmpty { Count(facts.devices.filter(\.approved).count) }
      } else {
        Count(facts.pendingDevices.count, .attention)
      }
    case .requests:
      if !hostPending.list.isEmpty { Count(hostPending.list.count, .attention) }
    case .connections:
      if !facts.users.isEmpty { Count(facts.users.count) }
    case .permissions:
      if !groups.groups.isEmpty { Text("\(groups.groups.count) groups").kitFont(.caption) }
    case .lockdown:
      Text(whitelist.enabled ? "On" : "Off").kitFont(.caption)
    case .cameras:
      CamerasRowTrailing()
    case .overview, .files, .network:
      EmptyView()
    }
  }
}

/// The hub's private network: whether this device joined, and the network's page
private struct NetworkSection: View {
  let hub: Hub
  var open: ((HubPage) -> Void)?
  @HubState(\.networkAgentStatus) private var agents
  @State private var nets = HubNets.main

  var body: some View {
    KitSection("Hub Network", systemImage: "globe", hue: .teal) {
      if let open {
        SidebarRow("Devices & Apps") {
          RowTile(systemImage: "network")
        } trailing: {
          EmptyView()
        }
        .action { open(.network) }
      } else {
        SidebarRow(value: Route.hub(hub.id, .network), "Devices & Apps") {
          RowTile(systemImage: "network")
        } trailing: {
          EmptyView()
        }
      }
    } meta: {
      HStack(spacing: 4) {
        StatusDot(hue: hub.net.isJoined ? .green : .gray, isHollow: !hub.net.isJoined, size: 6)
        Text(hub.net.isJoined ? "On" : "Off")
        if !agents.isEmpty {
          Text("· \(agents.count) devices")
        }
      }
    }
  }
}

// MARK: - This device

/// What this device does on its own: run a hub, share its services, its key, Farm
private struct ThisDeviceSection: View {
#if !os(tvOS) && !os(visionOS)
  @State private var farm = Farm.main
  private var meta: [String] { [farm.isRunning ? String(localized: "Farming") : String(localized: "Farm off")] }
#else
  private var meta: [String] { [] }
#endif

  var body: some View {
    KitSection("This \(KitDevice.name)", meta: meta, systemImage: KitDevice.systemImage, hue: .gray) {
#if canImport(HubServer)
      SidebarRow(value: Route.device(.localHub), "Run a Hub", systemImage: "server.rack") {
        LocalHubTrailing()
      }
#endif
      // None off Apple platforms
      if !AppServices.Service.available.isEmpty {
        SidebarRow(value: Route.device(.sharedServices), "Shared Services", systemImage: "square.and.arrow.up") {
          let shared = AppServices.Service.sharedCount
          if shared > 0 { Count(shared) }
        }
      }
#if canImport(S3ServerSwift)
      SidebarRow(value: Route.device(.storage), "Storage", systemImage: "externaldrive") {
        StorageTrailing()
      }
#endif
#if !os(tvOS) && !os(visionOS)
      SidebarRow(value: Route.device(.farm), "Farm", systemImage: "tree") {
        Text(farm.isRunning ? "On" : "Off").kitFont(.caption)
      }
#endif
      SidebarRow(value: Route.device(.settings), "Settings", systemImage: "gearshape")
    }
  }
}

#if canImport(S3ServerSwift)
private struct StorageTrailing: View {
  @State private var storage = DeviceStorage.main
  var body: some View {
    Text(storage.phase == .on ? "On" : storage.phase == .starting ? "Starting" : "Off").kitFont(.caption)
  }
}
#endif

#if canImport(HubServer)
private struct LocalHubTrailing: View {
  @State private var local = LocalHub.main
  var body: some View {
    Text(local.isRunning ? "On" : local.isEnabled && local.error == nil ? "Starting" : "Off").kitFont(.caption)
  }
}
#endif

extension KitDevice {
  /// This device's symbol: a laptop, an iPad or tablet, an iPhone or phone
  @MainActor static var systemImage: String {
    switch name {
    case "iPhone": "iphone"
    case "iPad": "ipad"
    case "Phone": "iphone"
    case "Tablet": "ipad"
    default: "laptopcomputer"
    }
  }
}

extension Hub {
  /// Whether this app's key may open the page on this hub
  func canOpen(_ page: HubPage) -> Bool {
    switch page {
    case .overview: true
    case .services: true
    case .apps: true
    case .files: hasStorage || canInstall
    case .cameras: CamerasPage.isAvailable && HubNets.isAvailable && canViewNetwork
    case .launcher: require(permissions: "launcher/status")
    case .devices: require(permissions: "hub/devices")
    case .requests: require(permissions: "hub/host/pending")
    case .connections: require(permissions: "hub/connections")
    case .permissions: require(permissions: "hub/group/list", "hub/group/names")
    case .lockdown: canLockdown
    case .network: HubNets.isAvailable && canViewNetwork
    }
  }
}
#endif

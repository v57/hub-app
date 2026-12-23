//
//  Local hub view.swift
//  Hub
//
//  Turns the hub this device runs on and off, shows where others reach it, who is connected, and pairing codes.
//

#if canImport(HubServer)
import SwiftUI
import HubServer
import HubUI
import ComponentKit

struct LocalHubView: View {
  @State private var hub = LocalHub.main
  @State private var portText = ""
  @State private var copied: String?

  var body: some View {
    ScrollView {
      VStack(spacing: KitMetrics.gutter) {
        header
        if hub.isRunning {
          addresses
          pairing
          if HubNets.isAvailable { network }
          connections
        }
        limits
      }
      .frame(maxWidth: 720)
      .frame(maxWidth: .infinity)
      .padding(KitMetrics.gutter)
      .padding(.bottom, 24)
    }
    .animation(.home, value: hub.status)
    .animation(.home, value: hub.pairing)
    .animation(.home, value: hub.error)
    .task { hub.refreshAddresses() }
  }

  /// The switch, what running a hub here means, and the port while it's off
  var header: some View {
    KitSection(
      "Run a Hub on This \(KitDevice.name)", meta: [state], systemImage: "server.rack",
      hue: hub.isRunning ? .green : .gray, status: hub.isStarting ? .working : hub.isRunning ? .done : .idle
    ) {
      VStack(alignment: .leading, spacing: 10) {
        caption("Other devices on your network connect to this one, and this app is the hub's owner. Services, devices and permissions work as on any hub.")
        if let error = hub.error {
          Text(error).kitFont(.caption).foregroundStyle(Hue.red.fill).transition(.blurReplace)
        }
        if !hub.isRunning, !hub.isStarting { port }
      }
      .padding(8)
    } accessory: {
      Toggle("Run a Hub on this device", isOn: Binding(get: { hub.isEnabled }, set: { enabled in Task { await hub.setEnabled(enabled) } }))
        .labelsHidden()
        .toggleStyle(.kitSwitch)
        .disabled(hub.isStarting)
    }
  }

  private var state: String {
    if hub.isRunning, let name = hub.status.name { return String(localized: "\(name) is running") }
    if hub.isStarting { return String(localized: "Starting…") }
    return String(localized: "Off")
  }

  var port: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Port").kitFont(.body)
        Spacer(minLength: 8)
        TextField("1997", text: $portText)
          .onAppear { portText = "\(hub.port)" }
          .onChange(of: portText) {
            if let port = UInt16(portText), port > 0 { hub.port = port }
          }
#if os(iOS) || os(Android)
          .keyboardType(.numberPad)
#endif
          .kitField(mono: true, content: .verbatim)
          .frame(width: 110)
      }
      caption("Other devices dial this device's address with this port.")
    }
  }

  var addresses: some View {
    let port = hub.status.port ?? hub.port
    return KitSection(
      "Address", meta: [String(localized: "port \(String(port))")], systemImage: "antenna.radiowaves.left.and.right", hue: .blue
    ) {
      VStack(alignment: .leading, spacing: 8) {
        if hub.addresses.isEmpty {
          caption("Connect to Wi-Fi or Ethernet so other devices can reach this hub.")
        }
        ForEach(hub.addresses, id: \.self) { address in
          copyRow("\(address):\(port)")
        }
        KeyValueLine(key: "On this device", value: "127.0.0.1:\(String(port))", mono: true)
        if let key = hub.status.hubKey {
          KeyValueLine(key: "Hub key", value: "\(key.dropFirst(16).prefix(12))…", mono: true)
        }
      }
      .padding(8)
    }
  }

  var pairing: some View {
    KitSection(
      "Pair Another Device",
      meta: [hub.pairing.map { String(localized: "until \($0.expires.formatted(date: .omitted, time: .shortened))") }
        ?? (hub.didPair ? String(localized: "paired") : String(localized: "with a pairing code"))],
      systemImage: "qrcode", hue: .orange
    ) {
      VStack(alignment: .leading, spacing: 12) {
        if let code = hub.pairing {
          Text(code.code)
            .font(.system(size: 34, weight: .semibold, design: .monospaced))
            .textSelection(.enabled)
          caption("Valid until \(code.expires.formatted(date: .omitted, time: .shortened)), once. In the Hub app on the other device, open **Connect to a Hub** and enter \(hub.networkAddress ?? "this device's address") and this code, or scan the code below.")
          if let link = hub.pairingLink {
            KitQRCode(link.absoluteString, size: 200)
              .frame(maxWidth: .infinity)
            HStack {
              copyButton(link.absoluteString, title: "Copy Link")
#if !os(tvOS)
              ShareLink(item: link) { Label("Share", systemImage: "square.and.arrow.up") }
#endif
            }
            .buttonStyle(.kit)
          }
          HStack {
            AsyncButton("New Code") { await hub.newPairingCode() }
            Button("Hide") { hub.hidePairingCode() }
          }
          .buttonStyle(.kit)
        } else {
          if hub.didPair {
            Label("Paired. The other device is an owner now.", systemImage: "checkmark.circle.fill")
              .kitFont(.caption).foregroundStyle(Hue.green.fill)
          }
          caption("A pairing code makes another device an owner of this hub, for example your iPad or Mac.")
          // In the section, not its header: at phone width the header cut it to "Show Pairing…".
          AsyncButton("Show Pairing Code") { await hub.newPairingCode() }
            .buttonStyle(.kitPrimary)
        }
      }
      .padding(8)
    }
  }

  /// The hub hosts a Hub Network like any hub: this device's agent is its owner and inviter
  var network: some View {
    let localHub = Hubs.main.list.first { $0.settings.address == hub.localURL }
    return KitSection("Hub Network", meta: [String(localized: "private network")], systemImage: "globe", hue: .teal) {
      VStack(alignment: .leading, spacing: 8) {
        caption("Devices you invite join a private network hosted by this hub. Set its node and create invitations here; this device's own network extension is the first member and the inviter.")
        if (hub.status.port ?? hub.port) != 1997 {
          Label("Members reach the hub on port 1997 over the network. Use port 1997 to host one.", systemImage: "exclamationmark.triangle")
            .kitFont(.caption).foregroundStyle(Hue.orange.fill)
        }
        if let localHub {
          Button("Open Hub Network", systemImage: "network") { Navigator.main.open(localHub, .network) }
            .buttonStyle(.kit)
        }
      }
      .padding(8)
    }
  }

  var connections: some View {
    KitSection(
      "Connected", meta: [String(localized: "\(hub.status.connections) connections")], systemImage: "wifi", hue: .green
    ) {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(hub.status.peers) { peer in
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: peer.services > 0 ? "server.rack" : "iphone").foregroundStyle(.kitSecondary)
            VStack(alignment: .leading, spacing: 2) {
              Text(peer.device ?? peer.name ?? peer.key.map { String(localized: "Key \(String($0.dropFirst(16).prefix(8)))…") } ?? String(localized: "Anonymous"))
                .kitFont(.body)
              Text(details(name: peer.name, device: peer.device, address: peer.address, services: peer.services))
                .kitFont(.caption)
            }
            Spacer(minLength: 0)
          }
        }
      }
      .padding(8)
    }
  }

  /// "iPhone · this device · 2 services": the connection's own name when it differs, where it comes from
  private func details(name: String?, device: String?, address: String?, services: Int) -> String {
    let name = device != nil && name != device ? name : nil
    let place = address == "127.0.0.1" ? String(localized: "this device") : address
    return [name, place, services > 0 ? String(localized: "\(services) services") : nil]
      .compactMap { $0 }.joined(separator: " · ")
  }

  var limits: some View {
#if os(iOS) || os(visionOS)
    KitSection("While Hub Is Open", systemImage: "sun.max", hue: .yellow) {
      caption("iOS pauses this hub shortly after Hub leaves the screen, and it starts again when you come back. To keep serving, leave Hub open: Farm keeps the screen awake. iOS asks to allow Hub on the local network the first time.")
        .padding(8)
    } accessory: {
#if os(iOS)
      Button("Open Farm", systemImage: "tree") { Navigator.main.route = .device(.farm) }
        .buttonStyle(.kit)
        .controlSize(.small)
#endif
    }
#elseif os(Android)
    KitSection("While Hub Runs", systemImage: "sun.max", hue: .yellow) {
      caption("The hub goes on while Hub isn’t on the screen, with a notification that says so. Closing Hub from the recent apps ends it.")
        .padding(8)
    }
#elseif os(tvOS)
    KitSection("While Hub Is Open", systemImage: "sun.max", hue: .yellow) {
      caption("The hub runs while Hub is open.").padding(8)
    }
#else
    KitSection("While Hub Is Open", systemImage: "sun.max", hue: .yellow) {
      caption("The hub runs while Hub is open. Farm keeps this \(KitDevice.nameInSentence) from sleeping.").padding(8)
    } accessory: {
      Button("Open Farm", systemImage: "tree") { Navigator.main.route = .device(.farm) }
        .buttonStyle(.kit)
        .controlSize(.small)
    }
#endif
  }

  private func caption(_ text: LocalizedStringKey) -> some View {
    Text(text)
      .kitFont(.caption)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  func copyRow(_ text: String) -> some View {
    HStack {
      Text(text).kitFont(.mono).foregroundStyle(.kitLabel).textSelection(.enabled)
      Spacer(minLength: 0)
      copyButton(text, title: "Copy").buttonStyle(.kit).controlSize(.small)
    }
  }

  func copyButton(_ text: String, title: String) -> some View {
    Button(copied == text ? "Copied" : title, systemImage: copied == text ? "checkmark" : "doc.on.doc") {
      KitPasteboard.copy(text)
      copied = text
      Task {
        try? await Task.sleep(for: .seconds(2))
        if copied == text { copied = nil }
      }
    }
  }
}

/// The Home card for the hub this device runs
struct LocalHubCard: View {
  @State private var hub = LocalHub.main
  var body: some View {
    ZStack {
      Text("This Device").note()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      Text(subtitle)
        .secondary()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }.blockBackground()
  }
  var subtitle: String {
    if hub.isRunning {
      let count = hub.status.connections
      return String(localized: "Hub on port \(hub.status.port ?? hub.port)") + " · " + String(localized: "\(count) connected")
    }
    if hub.isStarting { return String(localized: "Starting the hub…") }
    if hub.isEnabled, hub.error != nil { return String(localized: "The hub couldn't start") }
    return String(localized: "Run a Hub on this device")
  }
}
#endif

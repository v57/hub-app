//
//  Device services view.swift
//  Hub
//
//  Try It for the services of `Device services.swift`: files or a text in, the results to share or save.
//

#if canImport(PlatformSpeech) && !canImport(AVFoundation)
import ComponentKit
import Foundation
import HubService
import HubUI
import PlatformImage
import PlatformMedia
import PlatformScan
import PlatformSpeech
import SwiftUI

struct DeviceServicePage: View {
  let service: AppServices.Service

  struct Operation: Identifiable {
    enum State {
      case waiting
      case running(Double)
      case done(URL, Int)
      case failed(String)
    }
    let id = UUID()
    let file: URL
    let size: Int
    var state = State.waiting
  }

  @State private var operations: [Operation] = []
  @State private var isRunning = false
  @State private var isChoosing = false
  @State private var quality = 0.6
  @State private var format = ImageConversion.Format.heic
  @State private var text = ""
  @State private var guesses: [TextLanguage.Guess] = []

  /// What of the photo library the service takes.
  private var libraryKind: PhotoLibrary.Kind? {
    switch service {
    case .imageEncoder: .images
    case .videoEncoder, .thumbnails: .videos
    default: nil
    }
  }
  private var takesText: Bool { service == .speech || service == .language }

  var body: some View {
    ScrollView {
      VStack(spacing: KitMetrics.gutter) {
        if takesText { textCard } else { fileCard }
        if !operations.isEmpty {
          KitSection("Results", meta: [String(localized: "\(operations.count) files")], systemImage: "tray.full", hue: .purple) {
            ForEach(operations) { row($0) }
          }
        }
      }
      .padding(KitMetrics.gutter)
    }
    .fileImporter(isPresented: $isChoosing, allowedContentTypes: service == .documents ? [.pdf] : [.data], allowsMultipleSelection: true) { result in
      add((try? result.get()) ?? [])
    }
  }

  private var fileCard: some View {
    KitSection(Text(service.title)) {
      VStack(alignment: .leading, spacing: 10) {
        if service == .imageEncoder {
          Picker("Format", selection: $format) {
            ForEach(ImageConversion.formats, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
          }
        }
        if service == .videoEncoder || (service == .imageEncoder && format != .png) {
          HStack {
            Text("Quality \(Int((quality * 100).rounded()))%").monospacedDigit()
            Slider(value: $quality, in: 0.1...1, step: 0.1)
          }
        }
        HStack {
          Button("Choose Files…") { isChoosing = true }.buttonStyle(.kitPrimary)
          if PhotoLibrary.isAvailable, let kind = libraryKind {
            Button("Select From Library") {
              Task { add(await PhotoLibrary.pick(kind)) }
            }
            .buttonStyle(.kit)
          }
        }
      }
      .padding(8)
    } icon: {
      Tile(systemImage: service.image, hue: .purple, size: 28)
    } meta: {
      Text(service.description).lineLimit(2)
    } accessory: {
      EmptyView()
    }
  }

  private var textCard: some View {
    KitSection(Text(service.title)) {
      VStack(alignment: .leading, spacing: 10) {
        TextField("Text", text: $text, axis: .vertical).lineLimit(3...8).kitField()
        Button(service == .speech ? "Read Aloud into a File" : "Find the Language") {
          Task { await runText() }
        }
        .buttonStyle(.kitPrimary).disabled(isRunning || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        ForEach(guesses, id: \.self) { guess in
          HStack {
            Text(Locale.current.localizedString(forIdentifier: guess.language) ?? guess.language)
            Spacer(minLength: 8)
            Text("\(Int((guess.confidence * 100).rounded()))%").monospacedDigit()
          }
          .kitFont(.callout)
        }
      }
      .padding(8)
    } icon: {
      Tile(systemImage: service.image, hue: .purple, size: 28)
    } meta: {
      Text(service.description).lineLimit(2)
    } accessory: {
      EmptyView()
    }
  }

  private func row(_ operation: Operation) -> some View {
    SidebarRow(operation.file.lastPathComponent, subtitle: line(operation), systemImage: icon(operation), hue: hue(operation)) {
      switch operation.state {
      case .running(let done): ProgressView(value: done).frame(width: 80)
      case .done(let url, _): ShareLink(item: url) { Label("Export", systemImage: "square.and.arrow.up").labelStyle(.iconOnly) }.buttonStyle(.kitIcon)
      default: EmptyView()
      }
    }
  }

  private func line(_ operation: Operation) -> String {
    switch operation.state {
    case .waiting: operation.size.bytesString
    case .running: String(localized: "Working…")
    case .done(_, let size): operation.size > 0 ? "\(operation.size.bytesString) → \(size.bytesString)" : size.bytesString
    case .failed(let reason): reason
    }
  }

  private func icon(_ operation: Operation) -> String {
    switch operation.state {
    case .waiting, .running: "clock"
    case .done: "checkmark.circle"
    case .failed: "exclamationmark.octagon"
    }
  }

  private func hue(_ operation: Operation) -> Hue {
    switch operation.state {
    case .waiting, .running: .gray
    case .done: .green
    case .failed: .red
    }
  }

  private func add(_ files: [URL]) {
    operations += files.map { Operation(file: $0, size: Int($0.fileSize)) }
    guard !isRunning else { return }
    isRunning = true
    Task {
      while let next = operations.first(where: { if case .waiting = $0.state { true } else { false } }) { await run(next) }
      isRunning = false
    }
  }

  private func set(_ id: UUID, _ state: Operation.State) {
    if let index = operations.firstIndex(where: { $0.id == id }) { operations[index].state = state }
  }

  private func run(_ operation: Operation) async {
    set(operation.id, .running(0))
    do {
      let result = try await convert(operation)
      set(operation.id, .done(result, Int(result.fileSize)))
    } catch {
      set(operation.id, .failed(error.localizedDescription))
    }
  }

  private func convert(_ operation: Operation) async throws -> URL {
    typealias Group = HubService.Group
    let source = operation.file, id = operation.id
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func target(_ type: String) -> URL { folder.appending(path: source.deletingPathExtension().lastPathComponent + "." + type) }
    let progress: @Sendable (Double) -> Void = { done in Task { @MainActor in if done < 1 { set(id, .running(done)) } } }
    switch service {
    case .videoEncoder:
      try await MediaConversion.convert(source, to: target("mp4"), pictures: .hevc(quality: quality), progress: progress)
      return target("mp4")
    case .audioEncoder:
      try await MediaConversion.convert(source, to: target("m4a"), pictures: .none, progress: progress)
      return target("m4a")
    case .imageEncoder:
      let (format, quality, result) = (format, quality, target(format.rawValue))
      try await Group.inBackground { try ImageConversion.convert(Data(contentsOf: source), to: format, quality: quality).write(to: result) }
      return result
    case .thumbnails:
      let result = target("jpeg")
      try await Group.inBackground {
        let time = min(1, (MediaFile.info(at: source)?.duration ?? 0) / 10)
        try Group.found(MediaFile.picture(of: source, at: time, maxPixel: 1024), "This isn’t a video this device can read.").write(to: result)
      }
      return result
    default:
      let result = target("jpeg")
      try await Group.inBackground {
        try Group.found(PDFPages.render(Data(contentsOf: source), page: 0, maxPixel: 2048), "This isn’t a PDF.").data.write(to: result)
      }
      return result
    }
  }

  private func runText() async {
    isRunning = true
    defer { isRunning = false }
    let text = text
    if service == .language {
      guesses = ((try? await HubService.Group.inBackground { TextLanguage.detect(text) }) ?? []).filter { $0.confidence >= 0.01 }
      return
    }
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "Speech.wav"), result = folder.appending(path: "Speech.m4a")
    let operation = Operation(file: result, size: 0, state: .running(0))
    operations.append(operation)
    do {
      try await SpeechFile.write(text, to: file)
      try await MediaConversion.convert(file, to: result, pictures: .none, audioBitrate: 64_000)
      file.delete()
      set(operation.id, .done(result, Int(result.fileSize)))
    } catch {
      set(operation.id, .failed(error.localizedDescription))
    }
  }
}
#endif

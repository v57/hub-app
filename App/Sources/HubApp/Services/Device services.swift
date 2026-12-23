//
//  Device services.swift
//  Hub
//
//  What a device without Apple's frameworks runs for its hubs, through the v57 Platform libraries (Android now): videos
//  and pictures made smaller, sound taken out of a video, a video's picture, a PDF's page as a picture, text read aloud,
//  and the language of a text. All of it on the device.
//

#if canImport(PlatformSpeech) && !canImport(AVFoundation)
import Foundation
import HubService
import HubUI
import PlatformImage
import PlatformMedia
import PlatformScan
import PlatformSpeech

extension HubService.Group {
  private static func quality(_ value: Double) -> [Element] {
    [
      .hstack(.init(content: [
        .text(.init(value: "Quality", secondary: true)), .spacer(.init()),
        .slider(.init(value: "quality", min: 0.1, max: 1.0, step: 0.1)), .progress(.init(value: "quality")),
      ]))
    ]
  }

  // MARK: Pictures

  func imageService() -> Self {
    app(App(header: .init(type: .app, name: "Image Encoder", path: "image/encode/ui"), body: [
      .fileOperation(.init(title: nil, format: "$type", action: .init(path: "image/encode", body: .multiple(["type": "type", "quality": "quality"])))),
      .vstack(.init(content: Self.quality(0.8) + [
        .hstack(.init(content: [
          .text(.init(value: "Result Format", secondary: true)), .spacer(.init()),
          .picker(.init(options: ImageConversion.formats.map(\.rawValue), selected: "type")),
        ])),
      ]))
    ], data: ["quality": .double(0.8), "type": .string("heic")]))
    .post("image/encode", options: .init(limit: 4)) { (request: EncodeImageRequest) in
      try await Statistics.updating(.imageEncoder) {
        let picture = try await Self.data(from: request.from)
        let result = try await Self.inBackground { try ImageConversion.convert(picture, to: request.type, quality: request.quality) }
        try await Self.upload(data: result, to: request.to)
      }
    }
  }

  struct EncodeImageRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    let type: ImageConversion.Format
    let quality: Double
  }

  // MARK: Videos and sounds

  func videoService() -> Self {
    app(App(header: .init(type: .app, name: "Video Encoder", path: "video/encode/ui"), body: [
      .text(.init(value: "This service will convert your videos to h265 (hevc) format", secondary: true)),
      .text(.init(value: "Select desired quality and drop some files. Processing will start automatically", secondary: true)),
      .vstack(.init(content: Self.quality(0.6))),
      .fileOperation(.init(title: nil, format: "mp4", action: .init(path: "video/encode/hevc", body: .void))),
    ], data: ["quality": .double(0.6)]))
    // The device has one video encoder to share.
    .post("video/encode/hevc", options: .init(limit: 1)) { (request: EncodeVideoRequest) in
      try await Statistics.updating(.videoEncoder) {
        try await Self.convert(request.from, to: request.to, type: "mp4", pictures: .hevc(quality: request.quality ?? 0.6))
      }
    }
    .post("video/encode/h264", options: .init(limit: 1)) { (request: EncodeVideoRequest) in
      try await Statistics.updating(.videoEncoder) {
        try await Self.convert(request.from, to: request.to, type: "mp4", pictures: .h264(quality: request.quality ?? 0.6))
      }
    }
  }

  struct EncodeVideoRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    let quality: Double?
  }

  func audioService() -> Self {
    app(App(header: .init(type: .app, name: "Audio Encoder", path: "audio/encode/ui"), body: [
      .text(.init(value: "Makes sounds AAC, and takes the sound out of videos", secondary: true)),
      .fileOperation(.init(title: nil, format: "m4a", action: .init(path: "audio/encode/aac", body: .void))),
    ], data: [:]))
    .post("audio/encode/aac", options: .init(limit: 2)) { (request: EncodeAudioRequest) in
      try await Statistics.updating(.audioEncoder) {
        try await Self.convert(request.from, to: request.to, type: "m4a", pictures: .none, audioBitrate: request.bitrate)
      }
    }
  }

  struct EncodeAudioRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    /// Bits a second; nil keeps AAC as it is
    let bitrate: Int?
  }

  private static func convert(_ source: URL, to target: URL, type: String, pictures: MediaConversion.Pictures, audioBitrate: Int? = nil) async throws {
    let file = try await download(from: source)
    defer { file.delete() }
    let result = temporaryFile(type)
    defer { result.delete() }
    try await MediaConversion.convert(file, to: result, pictures: pictures, audioBitrate: audioBitrate)
    try await upload(file: result, to: target)
  }

  func thumbnailService() -> Self {
    app(App(header: .init(type: .app, name: "Video Thumbnails", path: "video/thumbnail/ui"), body: [
      .text(.init(value: "Takes a picture out of a video", secondary: true)),
      .fileOperation(.init(title: nil, format: "jpeg", action: .init(path: "video/thumbnail", body: .void))),
    ], data: [:]))
    .post("video/thumbnail", options: .init(limit: 2)) { (request: ThumbnailRequest) in
      try await Statistics.updating(.thumbnails) {
        let file = try await Self.download(from: request.from)
        defer { file.delete() }
        let picture = try await Self.inBackground {
          // Not the first picture when nobody says which: that one is often black.
          let time = request.time ?? min(1, (MediaFile.info(at: file)?.duration ?? 0) / 10)
          return try Self.found(MediaFile.picture(of: file, at: time, maxPixel: request.size ?? 1024), "This isn’t a video this device can read.")
        }
        try await Self.upload(data: picture, to: request.to)
      }
    }
    .post("video/info", options: .init(limit: 4)) { (url: URL) -> MediaFile.Info in
      try await Statistics.updating(.thumbnails) {
        let file = try await Self.download(from: url)
        defer { file.delete() }
        return try await Self.inBackground { try Self.found(MediaFile.info(at: file), "This isn’t a video or a sound this device can read.") }
      }
    }
  }

  struct ThumbnailRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    /// Seconds into the video
    let time: Double?
    /// The longer side at most, in pixels
    let size: Int?
  }

  // MARK: Documents

  func documentService() -> Self {
    app(App(header: .init(type: .app, name: "PDF Pages", path: "pdf/render/ui"), body: [
      .text(.init(value: "Makes a picture of a PDF’s first page", secondary: true)),
      .fileOperation(.init(title: nil, format: "jpeg", action: .init(path: "pdf/render", body: .void))),
    ], data: [:]))
    .post("pdf/render", options: .init(limit: 2)) { (request: PageRequest) in
      try await Statistics.updating(.documents) {
        let document = try await Self.data(from: request.from)
        let page = try await Self.inBackground {
          try Self.found(PDFPages.render(document, page: (request.page ?? 1) - 1, maxPixel: request.size ?? 2048), "This PDF has no such page.")
        }
        try await Self.upload(data: page.data, to: request.to)
      }
    }
    .post("pdf/info", options: .init(limit: 2)) { (url: URL) -> DocumentInfo in
      try await Statistics.updating(.documents) {
        let document = try await Self.data(from: url)
        return try await Self.inBackground {
          DocumentInfo(pages: try Self.found(PDFPages.pageCount(document), "This isn’t a PDF."), text: PDFPages.text(document))
        }
      }
    }
  }

  struct PageRequest: Decodable, Sendable {
    let from: URL
    let to: URL
    /// From 1
    let page: Int?
    let size: Int?
  }

  struct DocumentInfo: Encodable, Sendable {
    let pages: Int
    /// Each page's text; empty where the device can't read it (before Android 15)
    let text: [String]
  }

  // MARK: Text

  func speechService() -> Self {
    post("text/speech", options: .init(limit: 1)) { (request: SpeechRequest) in
      try await Statistics.updating(.speech) {
        let spoken = Self.temporaryFile("wav"), result = Self.temporaryFile("m4a")
        defer {
          spoken.delete()
          result.delete()
        }
        try await SpeechFile.write(request.text, language: request.language, rate: request.rate ?? 1, to: spoken)
        try await MediaConversion.convert(spoken, to: result, pictures: .none, audioBitrate: 64_000)
        try await Self.upload(file: result, to: request.to)
      }
    }
    .post("text/speech/languages") { () -> [String] in await SpeechFile.languages() }
  }

  struct SpeechRequest: Decodable, Sendable {
    let text: String
    let to: URL
    /// "en-US"; the device's own when nil
    let language: String?
    let rate: Double?
  }

  func languageService() -> Self {
    post("text/language", options: .init(limit: 4)) { (text: String) -> [TextLanguage.Guess] in
      try await Statistics.updating(.language) {
        try await Self.inBackground { TextLanguage.detect(text) }
      }
    }
  }

  // MARK: -

  nonisolated static func temporaryFile(_ type: String) -> URL {
    URL.temporaryDirectory.appending(path: "\(UUID().uuidString).\(type)", directoryHint: .notDirectory)
  }

  nonisolated struct ServiceError: LocalizedError {
    let errorDescription: String?
  }

  nonisolated static func found<Value>(_ value: Value?, _ problem: String) throws -> Value {
    guard let value else { throw ServiceError(errorDescription: problem) }
    return value
  }

  /// The system's decoders block: not on the threads async code shares with the app's connections.
  nonisolated static func inBackground<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
    }
  }
}
#endif

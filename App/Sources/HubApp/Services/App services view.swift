//
//  App services view.swift
//  Hub
//
//  Created by Linux on 17.10.25.
//

import SwiftUI

extension AppServices {
  struct Page: View {
    let service: Service
    var body: some View {
      switch service {
      case .chat:
#if os(macOS) || os(iOS)
        if #available(macOS 26.0, iOS 26.0, *) {
          ChatView()
        } else {
          ContentUnavailableView("Service not available", systemImage: "translate", description: Text("Translation feature was introduced in \(Text("iOS 26").bold()) and \(Text("macOS 26").bold()) for devices with \(Text("Apple Intelligence").bold()) so it's not possible to run it on other devices or lower versions"))
        }
#else
        ContentUnavailableView("Service not available", systemImage: "translate", description: Text("Translation feature was introduced in \(Text("iOS 26").bold()) and \(Text("macOS 26").bold()) for devices with \(Text("Apple Intelligence").bold()) so it's not possible to run it on other devices or lower versions"))
#endif
      case .imageEncoder:
#if os(macOS) || os(iOS) || os(visionOS)
        ImageEncoderView()
#elseif canImport(PlatformSpeech) && !canImport(AVFoundation)
        DeviceServicePage(service: service)
#else
        ContentUnavailableView("Service not available", systemImage: "photo.fill", description: Text("Image encoder interface is not available on Apple Watch and Apple TV but you can still use it as a service"))
#endif
      case .videoEncoder:
#if os(macOS) || os(iOS) || os(visionOS)
        VideoEncoderView()
#elseif canImport(PlatformSpeech) && !canImport(AVFoundation)
        DeviceServicePage(service: service)
#else
        ContentUnavailableView("Service not available", systemImage: "photo.fill", description: Text("Video encoder interface is not available yet but you can still use it as a service"))
#endif
      case .translate:
#if os(macOS) || os(iOS)
        if #available(macOS 15.0, iOS 18.0, *) {
          TranslateView()
        } else {
          ContentUnavailableView("Service not available", systemImage: "translate", description: Text("Translation feature was introduced in \(Text("iOS 18").bold()) and \(Text("macOS 15").bold()) so it's not possible to run it on other devices or lower versions"))
        }
#else
        ContentUnavailableView("Service not available", systemImage: "translate", description: Text("Translation feature was introduced in \(Text("iOS 18").bold()) and \(Text("macOS 15").bold()) so it's not possible to run it on other devices or lower versions"))
#endif
      case .sensitiveContent:
#if os(macOS) || os(iOS) || os(visionOS)
        SensitiveContentView()
#endif
      case .audioEncoder, .thumbnails, .documents, .speech, .language:
#if canImport(PlatformSpeech) && !canImport(AVFoundation)
        DeviceServicePage(service: service)
#endif
      case .javascript:
        JSServicesPage()
      }
    }
  }
  struct HubButton: View {
    let hub: Hub
    let service: Service
    @State var isEnabled: Bool = false
    var body: some View {
      Button {
        withAnimation {
          isEnabled.toggle()
        }
        service.set(enabled: isEnabled, hub: hub)
      } label: {
        ServiceContent(item: service, isSharing: isEnabled)
      }.buttonStyle(.plain)
    }
  }
  struct ServiceContent: View {
    let item: Service
    let isSharing: Bool?
    var body: some View {
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.gray.opacity(0.2))
        .overlay {
          Image(systemName: item.image)
            .font(.system(size: 17.6)).fontWeight(.medium)
        }.frame(width: 44, height: 44).overlay(alignment: .topTrailing) {
          if let isSharing {
            Image(systemName: "square.and.arrow.up.circle.fill")
              .foregroundStyle(isSharing ? .white : .primary, isSharing ? .blue : .tertiaryBackground)
              .font(.title).labelStyle(.iconOnly)
              .offset(x: 6, y: -4)
          }
        }
      VStack(alignment: .leading) {
        HStack {
          Text(item.title).lineLimit(2)
        }
        Text(item.description).secondary().lineLimit(3)
      }
    }
  }
  enum Service: Int, CaseIterable {
    case imageEncoder, videoEncoder, translate, chat, sensitiveContent
    /// Android's (`Device services.swift`)
    case audioEncoder, thumbnails, documents, speech, language
    /// Written by the user, published on the hub (`JavaScript/JS services.swift`)
    case javascript
    /// The services this device offers. The Mac has no sensitive content detection: Sensitive Content Analysis needs an
    /// entitlement Developer ID can't carry, and without it every file would come back as not sensitive.
    static var available: [Service] {
#if os(macOS)
      [.imageEncoder, .videoEncoder, .translate, .chat, .javascript]
#elseif canImport(PlatformSpeech) && !canImport(AVFoundation)
      [.imageEncoder, .videoEncoder, .audioEncoder, .thumbnails, .documents, .speech, .language]
#elseif !canImport(Darwin)
      // Each runs on an Apple framework (ImageIO, AVFoundation, Translation, Foundation Models)
      []
#elseif os(iOS)
      [.imageEncoder, .videoEncoder, .translate, .chat, .sensitiveContent, .javascript]
#else
      [.imageEncoder, .videoEncoder, .translate, .chat, .sensitiveContent]
#endif
    }
    var id: String {
      switch self {
      case .imageEncoder: return "image/encode"
      case .videoEncoder: return "video/encode"
      case .translate: return "text/translate"
      case .chat: return "text/llm"
      case .sensitiveContent: return "image/sensitive"
      case .audioEncoder: return "audio/encode"
      case .thumbnails: return "video/thumbnail"
      case .documents: return "pdf/render"
      case .speech: return "text/speech"
      case .language: return "text/language"
      case .javascript: return "js"
      }
    }
    init?(id: String) {
      switch id {
      case "image/encode": self = .imageEncoder
      case "video/encode": self = .videoEncoder
      case "text/translate": self = .translate
      case "text/llm": self = .chat
      case "image/sensitive": self = .sensitiveContent
      case "audio/encode": self = .audioEncoder
      case "video/thumbnail": self = .thumbnails
      case "pdf/render": self = .documents
      case "text/speech": self = .speech
      case "text/language": self = .language
      case "js": self = .javascript
      default: return nil
      }
    }
    var title: LocalizedStringKey {
      switch self {
      case .imageEncoder: return "Image encoder"
      case .videoEncoder: return "Video encoder"
      case .sensitiveContent: return "Detect sensitive content"
      case .translate: return "Apple Intelligence Translate"
      case .chat: return "Apple Intelligence Chat"
      case .audioEncoder: return "Audio encoder"
      case .thumbnails: return "Video thumbnails"
      case .documents: return "PDF pages"
      case .speech: return "Text to speech"
      case .language: return "Detect language"
      case .javascript: return "JavaScript services"
      }
    }
    var image: String {
      switch self {
      case .imageEncoder: return "photo"
      case .videoEncoder: return "video"
      case .sensitiveContent: return "photo.badge.magnifyingglass"
      case .translate: return "translate"
      case .chat: return "apple.intelligence"
      case .audioEncoder: return "waveform"
      case .thumbnails: return "photo.stack"
      case .documents: return "doc.text.image"
      case .speech: return "speaker.wave.2"
      case .language: return "character.bubble"
      case .javascript: return "curlybraces"
      }
    }
    var description: String {
      switch self {
      case .imageEncoder: return "Compress images by converting them to HEIC"
      case .videoEncoder: return "Compress videos by converting them to HEVC"
      case .sensitiveContent: return "Detect if image or video contains sensitive content"
      case .translate: return "Translate text using on device translation"
      case .chat: return "Chat with apple intelligence on device model"
      case .audioEncoder: return "Convert sounds to AAC, or take the sound out of videos"
      case .thumbnails: return "Pictures out of videos, their length and size"
      case .documents: return "PDF pages as pictures, their number and text"
      case .speech: return "Read text aloud into a sound file"
      case .language: return "Find the language a text is written in"
      case .javascript: return "Run services written in JavaScript that are published on the hub"
      }
    }
    @MainActor
    func isEnabled(hub: Hub) -> Bool? {
      switch self {
      case .imageEncoder: hub.appServices.image?.isEnabled
      case .videoEncoder: hub.appServices.video?.isEnabled
      case .translate: hub.appServices.translation?.isEnabled
      case .chat: hub.appServices.chat?.isEnabled
      case .sensitiveContent: hub.appServices.sensitiveContent?.isEnabled
      case .audioEncoder, .thumbnails, .documents, .speech, .language: hub.appServices.device[self]?.isEnabled
      case .javascript: hub.appServices.javascript.flatMap { $0.item.isSupported ? $0.isEnabled : nil }
      }
    }
    @MainActor
    func set(enabled: Bool, hub: Hub) {
      switch self {
      case .imageEncoder: hub.appServices.image?.isEnabled = enabled
      case .videoEncoder: hub.appServices.video?.isEnabled = enabled
      case .translate: hub.appServices.translation?.isEnabled = enabled
      case .chat: hub.appServices.chat?.isEnabled = enabled
      case .sensitiveContent: hub.appServices.sensitiveContent?.isEnabled = enabled
      case .audioEncoder, .thumbnails, .documents, .speech, .language: hub.appServices.device[self]?.isEnabled = enabled
      case .javascript:
        hub.appServices.javascript?.isEnabled = enabled
        if enabled { hub.appServices.javascript?.item.turnedOn() }
      }
    }
    @MainActor
    func toggle(hub: Hub) {
      switch self {
      case .imageEncoder: hub.appServices.image?.isEnabled.toggle()
      case .videoEncoder: hub.appServices.video?.isEnabled.toggle()
      case .translate: hub.appServices.translation?.isEnabled.toggle()
      case .chat: hub.appServices.chat?.isEnabled.toggle()
      case .sensitiveContent: hub.appServices.sensitiveContent?.isEnabled.toggle()
      case .audioEncoder, .thumbnails, .documents, .speech, .language: hub.appServices.device[self]?.isEnabled.toggle()
      case .javascript: set(enabled: !(hub.appServices.javascript?.isEnabled ?? true), hub: hub)
      }
    }
  }
  enum Availability {
    case available, iOS(Int), macOS(Int), unsupportedDevice
  }
}

//
//  JavaScriptTests.swift
//  Hub
//
//  The rules of JavaScript services: what a package may be called and contain, which addresses a call reaches, and that
//  paths stay in the call's folder. `--js-check` (JS driver.swift) runs services.
//

#if os(macOS) || os(iOS)
import Foundation
import HubService
import Testing
@testable import HubApp

struct JavaScriptTests {
  private func manifest(_ json: String) throws -> JSManifest { try JSONDecoder().decode(JSManifest.self, from: Data(json.utf8)) }

  @Test func manifests() throws {
    let good = try manifest(#"{"schema":1,"name":"Film","main":"service.js","functions":{"render":{"stream":true,"limit":2},"info":{}}}"#)
    #expect(good.problem(id: "film") == nil)
    #expect(good.functions["render"]?.isStream == true && good.functions["render"]?.callLimit == 2)
    #expect(good.functions["info"]?.isStream == false && good.functions["info"]?.callLimit == 1)
    // A later kind of package
    #expect(try manifest(#"{"schema":2,"name":"Film","main":"service.js","functions":{"a":{}}}"#).problem(id: "film") != nil)
    #expect(try manifest(#"{"schema":1,"name":"Film","main":"service.js","functions":{}}"#).problem(id: "film") != nil)
    for id in ["", "Film", "../s3", "a/b", "-a", "js*", "ü"] { #expect(good.problem(id: id) != nil, "\(id)") }
    for name in ["a/b", "", "*", "../x"] {
      #expect(try manifest(#"{"schema":1,"name":"F","main":"service.js","functions":{"\#(name)":{}}}"#).problem(id: "film") != nil, "\(name)")
    }
  }

  @Test func files() throws {
    let files = try JSONDecoder().decode(JSFiles.self, from: Data(#"{"files":{"a.js":"ü","b.bin":{"base64":"AP8="}}}"#.utf8)).files
    #expect(files["a.js"]?.data == Data("ü".utf8))
    #expect(files["b.bin"]?.data == Data([0, 255]))
  }

  private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
  @Test func addresses() throws {
    let input = AnyCodable.dictionary(["files": .array([.dictionary(["url": .string("http://10.0.0.2:8080/a?x=1")])]), "note": .string("see https://note.example/")])
    let access = JSAccess(hosts: ["api.example.com", "dev.example.com:8443"], input: input)
    for good in ["http://10.0.0.2:8080/a?x=1", "https://api.example.com/v1", "https://API.example.com/", "https://dev.example.com:8443/x"] {
      #expect(access.allows(try url(good)), "\(good)")
    }
    for bad in ["http://10.0.0.2:8080/b", "http://10.0.0.2/a?x=1", "https://api.example.com:444/", "https://evil.example/api.example.com", "https://api.example.com.evil.example/", "https://dev.example.com/", "https://note.example/", "file:///etc/hosts", "ftp://api.example.com/"] {
      #expect(!access.allows(try url(bad)), "\(bad)")
    }
    #expect(access.allowsRedirect(from: try url("http://10.0.0.2:8080/a?x=1"), to: try url("http://10.0.0.2:8080/other")))
    #expect(access.allowsRedirect(from: try url("http://10.0.0.2:8080/a?x=1"), to: try url("https://api.example.com/x")))
    #expect(!access.allowsRedirect(from: try url("http://10.0.0.2:8080/a?x=1"), to: try url("http://10.0.0.3:8080/a")))
    #expect(!access.allowsRedirect(from: try url("https://api.example.com/"), to: try url("http://127.0.0.1/")))
  }

  @Test func folders() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = JSFolder(root: root)
    for bad in ["", "/", "/etc/hosts", "..", "../x", "a/../b", "a//b", ".", "a/", "./a", "a\0b"] {
      #expect(throws: (any Error).self, "\(bad)") { try folder.target(bad) }
    }
    let file = try folder.target("a/b.txt")
    try Data("x".utf8).write(to: file)
    #expect(try folder.existing("a/b.txt") == file)
    #expect(throws: (any Error).self) { try folder.existing("a") }
    #expect(throws: (any Error).self) { try folder.existing("c") }
  }
}
#endif

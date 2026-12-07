import Foundation
import Testing
@testable import Fast

struct SafariWebExtensionTests {
    private func appex(_ app: URL, _ name: String, point: String, blockers: [String]? = nil, manifest: Bool = true) throws {
        let contents = app.appendingPathComponent("Contents/PlugIns/\(name).appex/Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        var ext: [String: Any] = ["NSExtensionPointIdentifier": point]
        if let blockers { ext["SFSafariAssociatedContentBlockers"] = blockers }
        try (["NSExtension": ext] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        if manifest {
            try Data(#"{"manifest_version":3,"name":"\#(name)","version":"1.0"}"#.utf8)
                .write(to: resources.appendingPathComponent("manifest.json"))
        }
    }

    @Test func keepsWebExtensionsAndLeavesOutContentBlockers() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("safari-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        try appex(app, "Plain", point: "com.apple.Safari.web-extension")
        try appex(app, "Blocker", point: "com.apple.Safari.content-blocker")
        try appex(app, "Scripts", point: "com.apple.Safari.web-extension", blockers: ["x.Blocker"])
        try appex(app, "Empty", point: "com.apple.Safari.web-extension", manifest: false)
        let found = Extensions.safariWebExtensions(in: app)
        #expect(found.map { $0.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent } == ["Plain.appex"])
        #expect(Extensions.safariWebExtensions(in: app.appendingPathComponent("Contents/PlugIns/Plain.appex")).count == 1)
        #expect(Extensions.safariWebExtensions(in: app.appendingPathComponent("Contents/PlugIns/Scripts.appex")).isEmpty)
    }

    /// Settings › Extensions › Add reads an app through prepare(folder:).
    @MainActor @Test func settingsReviewsTheAppsWebExtension() async throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("safari-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        try appex(app, "Blocker", point: "com.apple.Safari.content-blocker")
        try appex(app, "Plain", point: "com.apple.Safari.web-extension")
        let owner = Extensions(signIn: UUID())
        defer { owner.shutDown() }
        let candidate = try await owner.prepare(folder: app)
        defer { owner.discard(candidate) }
        #expect(candidate.name == "Plain")
        #expect(candidate.source?.resolvingSymlinksInPath().path
                == app.appendingPathComponent("Contents/PlugIns/Plain.appex/Contents/Resources").resolvingSymlinksInPath().path)
    }
}

import Testing
import Foundation
@testable import Control

@Suite struct AppDiscoveryTests {
    private func lister(_ fs: [String: [String]]) -> AppDiscovery.Lister { { fs[$0] } }

    @Test func caseInsensitiveExact() {
        let fs = ["/Applications": ["Blender.app", "Safari.app"]]
        #expect(AppDiscovery.findApp(named: "blender", searchDirs: ["/Applications"], list: lister(fs)) == "/Applications/Blender.app")
        #expect(AppDiscovery.findApp(named: "Blender.app", searchDirs: ["/Applications"], list: lister(fs)) == "/Applications/Blender.app")
    }
    @Test func nestedFolder() {
        let fs = ["/Applications": ["Blender", "Notes.txt"], "/Applications/Blender": ["Blender.app"]]
        #expect(AppDiscovery.findApp(named: "Blender", searchDirs: ["/Applications"], list: lister(fs)) == "/Applications/Blender/Blender.app")
    }
    @Test func versionedFolderAndVersionedApp() {
        let fs = ["/Applications": ["Blender 4.2"], "/Applications/Blender 4.2": ["Blender.app"]]
        #expect(AppDiscovery.findApp(named: "blender", searchDirs: ["/Applications"], list: lister(fs)) == "/Applications/Blender 4.2/Blender.app")
        let fs2 = ["/Applications": ["Blender 4.2.app", "Blender 4.10.app", "Blender 4.3.app"]]
        #expect(AppDiscovery.findApp(named: "Blender", searchDirs: ["/Applications"], list: lister(fs2)) == "/Applications/Blender 4.10.app")
    }
    @Test func exactBeatsPrefix() {
        let fs = ["/Applications": ["Blender 4.3.app", "Blender.app"]]
        #expect(AppDiscovery.findApp(named: "Blender", searchDirs: ["/Applications"], list: lister(fs)) == "/Applications/Blender.app")
    }
    @Test func missingOrUnreadable() {
        #expect(AppDiscovery.findApp(named: "Nope", searchDirs: ["/x", "/Applications"], list: lister(["/Applications": ["A.app"]])) == nil)
        #expect(AppDiscovery.findApp(named: "", searchDirs: ["/Applications"], list: lister(["/Applications": ["A.app"]])) == nil)
    }
}

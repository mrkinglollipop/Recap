import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class MirrorAudioRenderTests: XCTestCase {
    @MainActor func testAudioSettingsNativeFormAtBothWidthsAndTypeSizes() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MCP6P-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = try MirrorUploaderTests.Fixture(); defer { fixture.uploader.stop() }
        _ = try fixture.seed(); await fixture.uploader.bind(fixture.session); fixture.uploader.setEnabled(true)
        for _ in 0..<200 { if fixture.uploader.completed == 1 && !fixture.uploader.busy { break }; try await Task.sleep(for: .milliseconds(10)) }
        for (pose, size, sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (typeName, type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                for (state, include) in [("on",true),("off",false)] {
                    fixture.uploader.setIncludeAudio(include)
                    for (theme, scheme, appearance) in [("dark",ColorScheme.dark,UIUserInterfaceStyle.dark),("light",.light,.light)] {
                        try await MirrorRenderTests().capture(NavigationStack { Form { MirrorSettingsSection(uploader: fixture.uploader, feed: nil) }.navigationTitle("Settings") }
                            .environment(\.dynamicTypeSize, type).environment(\.colorScheme,scheme).preferredColorScheme(scheme),
                            root: root, name: "audio-\(state)-\(pose)-\(typeName)-\(theme)", size: size, sizeClass: sizeClass,
                            headline: "Recap in Claude", action: "", appearance: appearance)
                    }
                }
            }
        }
    }
}

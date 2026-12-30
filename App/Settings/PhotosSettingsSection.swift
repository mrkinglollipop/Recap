import SwiftUI
import UIKit
import Photos

/// CTXI2 (Settings › Sources): "Show Photos in Recaps" and, under it, "Let AI See Photos" (whichever AI provider is chosen), beside "Use my contacts" and built the
/// same way. Both are off until the owner turns them on; turning the first on asks for photo access once (iOS shows
/// its prompt only while access is undecided). Limited access counts as granted, and the footer offers
/// "Choose photos" instead of Recap asking again. Denied, the switch stays off and a note under it links to iOS Settings.
struct PhotosSettingsSection: View {
    @ObservedObject private var settings: AccountSettings
    @State private var state: CalendarAccessState
    @State private var limited: Bool
    @State private var asking = false
    private let access: PhotosAccess

    init(access: PhotosAccess? = nil, settings: AccountSettings = .standard) {
        let access = access ?? PhotosSource.shared
        self.access = access
        self.settings = settings
        _state = State(initialValue: access.state)
        _limited = State(initialValue: access.isLimited)
    }

    private var show: Bool {
        get { settings.bool(forKey: PhotoPreferences.showKey) }
        nonmutating set { settings.set(newValue, forKey: PhotoPreferences.showKey) }
    }
    private var claude: Bool {
        get { settings.bool(forKey: PhotoPreferences.claudeKey) }
        nonmutating set { settings.set(newValue, forKey: PhotoPreferences.claudeKey) }
    }
    private var showOn: Bool { show && state == .granted }

    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { showOn }, set: { value in
                guard value else { show = false; return }
                if state == .granted { show = true; return }
                guard state == .notDetermined else { return }
                asking = true
                Task { @MainActor in
                    let granted = await access.request()
                    state = granted ? .granted : access.state == .granted ? .granted : .denied
                    limited = access.isLimited
                    show = granted
                    asking = false
                }
            })) { SourceSwitchLabel("Show Photos in Recaps", systemImage: "photo.on.rectangle", blocked: state == .denied) }
            .disabled(asking || state == .denied)
            .accessibilityLabel("Show Photos in Recaps")
            .accessibilityHint(Text(state == .denied ? "Not Allowed" : ""))
            .accessibilityIdentifier("photos.showInRecaps")
            // Only new recaps and Redo send photos; turning this on rewrites nothing.
            Toggle(isOn: Binding(get: { showOn && claude }, set: { claude = $0 })) {
                SourceSwitchLabel("Let AI See Photos", systemImage: "photo", blocked: false)
            }
                .disabled(!showOn)
                .accessibilityIdentifier("photos.letClaudeSee")
            if state == .denied {
                // One inline link, so it wraps left-aligned with the sentence at large type.
                Text("Recap can’t read your photos. [Allow Access in Settings](app-settings:)").font(.footnote).foregroundStyle(.secondary)
            } else if limited && showOn {
                Text("Recap sees only the photos you share. [Choose Photos](recap-photos:choose)").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "recap-photos" else { return .systemAction }
            chooseLimitedPhotos()
            return .handled
        })
        .onAppear { refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshAccess()
        }
    }

    private func refreshAccess() {
        if state != access.state { state = access.state }
        if limited != access.isLimited { limited = access.isLimited }
    }

    /// The system picker for limited access; Recap never shows it on its own.
    private func chooseLimitedPhotos() {
        guard let controller = Self.topController() else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller)
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

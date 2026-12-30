import SwiftUI
import UIKit
import AuthenticationServices

// Approved mocks R144: a06/a07 (setup code), a11 (Make a new one), a12 (Test), b03 (locked page), b04 (code entry and
// the own-Apple-Account question), b05 (Start fresh). One centred column folded and unfolded; actions sit at the bottom
// and scroll with the page at large text sizes.

/// A page: content top-aligned, actions pinned to the bottom of the column when there is room, scrolling otherwise.
struct RecoveryPage<Content: View, Actions: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: RecapSpacing.section) {
                    content
                    Spacer(minLength: 24)
                    VStack(spacing: RecapSpacing.medium) { actions }.controlSize(.large).buttonBorderShape(.capsule)
                }
                .frame(maxWidth: 480, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }
}

private struct PageTitle: View {
    let title: String
    var subtitle: String?
    var step: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let step { Text(step).font(.subheadline.weight(.semibold)).foregroundStyle(.recapQuiet) }
            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader).fixedSize(horizontal: false, vertical: true)
            if let subtitle { Text(subtitle).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

private struct PrimaryButton: View {
    let title: String
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large).disabled(disabled)
    }
}
private struct SecondaryButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
    }
}

private struct ResultPage: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let action: String
    let done: () -> Void
    var body: some View {
        RecoveryPage {
            Spacer(minLength: 40)
            VStack(spacing: 12) {
                Image(systemName: symbol).font(.title2.weight(.semibold)).foregroundStyle(tint)
                    .frame(width: 56, height: 56).background(Circle().fill(Color(uiColor: .secondarySystemFill)))
                    .accessibilityHidden(true)
                Text(title).font(.title2.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                Text(detail).foregroundStyle(.recapQuiet).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity)
        } actions: { PrimaryButton(title: action, action: done) }
    }
}

// MARK: - Hiding the code while recorded, mirrored or in the app switcher

/// True while the screen is captured (recording, AirPlay mirroring). The scene trait is the iOS 17+ source.
private struct CaptureObserver: UIViewRepresentable {
    @Binding var captured: Bool
    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView(); view.changed = { captured = $0 }; return view
    }
    func updateUIView(_ uiView: ObserverView, context: Context) { uiView.changed = { captured = $0 } }
    final class ObserverView: UIView {
        var changed: ((Bool) -> Void)?
        override init(frame: CGRect) {
            super.init(frame: frame)
            registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: ObserverView, _: UITraitCollection) in view.report() }
        }
        required init?(coder: NSCoder) { nil }
        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        func report() {
            let active = traitCollection.sceneCaptureState == .active
            DispatchQueue.main.async { self.changed?(active) }
        }
    }
}

struct RecoveryCodeGroups: View {
    let code: AccountRecoveryCode
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        let columns = type.isAccessibilitySize ? 2 : 4
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: columns), alignment: .leading, spacing: RecapSpacing.large) {
            ForEach(Array(code.groups.enumerated()), id: \.offset) { index, group in
                HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
                    Text("\(index + 1)").font(.caption).foregroundStyle(.recapQuiet)
                    Text(group).font(.title2.monospaced()).textSelection(.enabled)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Group \(index + 1): \(group.map(String.init).joined(separator: " "))")
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).fill(Color(uiColor: .recapSecondaryBackground)))
    }
}

// MARK: - Show, type back, saved (setup, Make a new one, Start fresh)

struct RecoveryCodeFlowView: View {
    @ObservedObject var model: RecoveryCodeModel
    var onDone: () -> Void
    var onLater: (() -> Void)?
    @State private var anchor: UIWindow?
    @State private var captured = false
    @State private var inactive = false

    var body: some View {
        Group {
            switch model.stage {
            case .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable(let reason):
                ResultPage(symbol: "wifi.slash", tint: .recapQuiet, title: "Not right now", detail: reason,
                           action: onLater == nil ? "Done" : "Set Up Later") { (onLater ?? onDone)() }
            case .show: showPage
            case .typeBack, .saving, .retrying: typeBackPage
            case .proof: proofPage
            case .works:
                ResultPage(symbol: "checkmark", tint: .green, title: model.purpose == .startFresh ? "Started fresh" : "Your code works",
                           detail: model.purpose == .startFresh
                           ? "New recordings save as usual. Your old code still opens your earlier recordings."
                           : "Recap saved it and checked that it opens your key.",
                           action: "Done", done: onDone)
            case .refused:
                ResultPage(symbol: "exclamationmark", tint: .recapQuiet, title: "Code not changed",
                           detail: "A new code was just made on another phone. Use that one.",
                           action: "Back to Recovery Code", done: onDone)
            }
        }
        .background(CaptureObserver(captured: $captured).frame(width: 0, height: 0))
        .background(RecoveryWindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
        .task { if model.stage == .loading { await model.start() } }
        .onDisappear { model.leave() }
        // Covered in the app switcher: the snapshot is taken after resign-active.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in inactive = true }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in inactive = false }
    }

    private var hidden: Bool { captured || inactive }

    private var title: String {
        model.purpose == .setUp ? "Your recovery code" : "Your new recovery code"
    }

    @ViewBuilder private var showPage: some View {
        RecoveryPage {
            PageTitle(title: title, subtitle: "Write it down. Keep it off this iPhone.")
            if let code = model.pending?.code {
                if hidden {
                    VStack(spacing: 8) {
                        Image(systemName: "lock").font(.title2).accessibilityHidden(true)
                        Text("Hidden while the screen is recorded or mirrored.").multilineTextAlignment(.center)
                    }.padding(20).frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).fill(Color(uiColor: .recapSecondaryBackground)))
                } else {
                    RecoveryCodeGroups(code: code)
                }
                Button { model.copy() } label: {
                    Label(model.copied ? "Copied" : "Copy", systemImage: model.copied ? "checkmark" : "doc.on.doc")
                }.buttonStyle(.bordered).disabled(hidden)
            }
            DisclosureGroup("Learn More") {
                Text(model.purpose == .startFresh
                     ? "Only this code opens your new recordings if you lose every iPhone. Your old code still opens earlier recordings."
                     : "Only this code opens your recaps if you lose every iPhone. Recap’s server can’t open them.")
                    .font(.subheadline).foregroundStyle(.recapQuiet)
            }
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { printButton; PrimaryButton(title: "I’ve Saved It") { model.savedIt() } }
                VStack(spacing: 12) { PrimaryButton(title: "I’ve Saved It") { model.savedIt() }; printButton }
            }
            if let onLater, model.purpose == .setUp {
                Button("Set Up Later", action: onLater).frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder private var printButton: some View {
        if let code = model.pending?.code, !hidden {
            ShareLink(item: "Recap recovery code\n\(code.text)") {
                Label("Print or Save", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
            }.buttonStyle(.bordered)
        }
    }

    @ViewBuilder private var typeBackPage: some View {
        RecoveryPage {
            PageTitle(title: model.purpose == .setUp ? "Type your code back" : "Type your new code back",
                      subtitle: "This checks your copy. Type or paste all 7 groups.")
            RecoveryCodeField(text: Binding(get: { model.typed }, set: { model.typed = $0 }), error: model.fieldError,
                              disabled: model.stage != .typeBack)
            if model.stage == .retrying {
                Label("Couldn’t save it. Recap keeps trying. If you leave this page, you’ll get a new code.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        } actions: {
            switch model.stage {
            case .saving: Button {} label: { ProgressView("Saving your code").frame(maxWidth: .infinity) }.buttonStyle(.bordered).disabled(true)
            case .retrying: Button {} label: { ProgressView("Trying again").frame(maxWidth: .infinity) }.buttonStyle(.bordered).disabled(true)
            default:
                PrimaryButton(title: model.purpose == .setUp ? "Check Code" : "Save New Code", disabled: !model.typedIsComplete) {
                    Task { await model.submit(anchor: anchor) }
                }
                SecondaryButton(title: "Show the Code Again") { model.backToCode() }
            }
        }
    }

    @ViewBuilder private var proofPage: some View {
        RecoveryPage {
            Spacer(minLength: 24)
            VStack(spacing: 12) {
                Image(systemName: "key").font(.title2).frame(width: 56, height: 56)
                    .background(Circle().fill(Color(uiColor: .secondarySystemFill))).accessibilityHidden(true)
                Text(model.purpose == .startFresh ? "Start Fresh" : "Make a new code").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(model.purpose == .startFresh
                     ? "Recap saves your new key once you confirm it’s you."
                     : "Your old code stops working once the new one is saved. First, confirm it’s you.")
                    .foregroundStyle(.recapQuiet).multilineTextAlignment(.center)
                if let error = model.fieldError { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
            }.frame(maxWidth: .infinity)
        } actions: {
            RecoveryAppleButton { Task { await model.prove(anchor: anchor) } }.frame(height: 50)
            if model.canProveWithPasskey {
                SecondaryButton(title: "Use Passkey") { Task { await model.proveWithPasskey(anchor: anchor) } }
            }
        }
    }
}

/// The code field: monospaced, no autocorrection, Paste through the system's PasteButton (no paste prompt).
struct RecoveryCodeField: View {
    @Binding var text: String
    let error: String?
    var disabled = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: RecapSpacing.small) {
                let header = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
                header {
                    Text("Recovery code").font(.footnote).foregroundStyle(.recapQuiet)
                    if !typeSize.isAccessibilitySize { Spacer() }
                    PasteButton(payloadType: String.self) { strings in if let first = strings.first { text = first } }
                        .labelStyle(.titleAndIcon).buttonBorderShape(.capsule).disabled(disabled)
                }
                TextField("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX", text: $text, axis: .vertical)
                    .font(.title2.monospaced()).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .keyboardType(.asciiCapable).disabled(disabled).accessibilityLabel("Recovery code")
            }
            .padding(RecapSpacing.large)
            .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).fill(Color(uiColor: .recapSecondaryBackground)))
            .overlay(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).stroke(error == nil ? Color.clear : Color.recapQuiet, lineWidth: 1.5))
            if let error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.recapQuiet)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
    }
}

// MARK: - Settings > Recovery code (S13) and Test (S14)

struct RecoveryCodeSettingsView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject var model: RecoveryCodeModel
    let makeModel: (RecoveryCodeModel.Purpose) -> RecoveryCodeModel
    @State private var flow: RecoveryCodeModel?
    @State private var tester: RecoveryCodeModel?
    @State private var entering: RecoveryCodeModel?

    var body: some View {
        Form { RecapRows {
            if askHandoff { Button("Load recovery status") { Task { await model.loadSettings() } } }
            if let status = model.status, status.isSetUp {
                Section {
                    LabeledContent("Set up", value: Self.day(status.setUpAt))
                    LabeledContent("Last tested", value: status.lastTestedAt.map { Self.day($0) } ?? "Not yet")
                }
                Section {
                    Button { flow = makeModel(.replace) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Make a new one")
                            Text("Your old code stops working.").font(.footnote).foregroundStyle(.recapQuiet)
                        }
                    }
                    Button { tester = makeModel(.test) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Test recovery code")
                            Text("Check that your copy still works.").font(.footnote).foregroundStyle(.recapQuiet)
                        }
                    }
                } footer: { Text("Recap keeps no copy of your code, so it can’t show it again. If you lost it, make a new one.") }
            } else {
                Section {
                    Button("Set up recovery code") { flow = makeModel(.setUp) }
                } footer: { Text("If you lose every iPhone on your Apple Account, only this code opens your recaps.") }
            }
            if !model.lockedOlder.isEmpty {
                Section {
                    let count = model.lockedOlder.reduce(0) { $0 + $1.objectCount }
                    Button { entering = makeModel(.enter) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(count) recordings are locked")
                            Text("Your old recovery code opens them.").font(.footnote).foregroundStyle(.recapQuiet)
                        }
                    }
                }
            }
        } }.recapGroupedList()
        .navigationTitle("Recovery code").navigationBarTitleDisplayMode(.inline)
        .task { if !askHandoff { await model.loadSettings() } }
        .navigationDestination(item: $flow) { flow in
            RecoveryCodeFlowView(model: flow, onDone: { self.flow = nil; Task { await model.loadSettings() } })
        }
        .navigationDestination(item: $tester) { tester in
            RecoveryCodeTestView(model: tester) { self.tester = nil; Task { await model.loadSettings() } }
        }
        .navigationDestination(item: $entering) { entering in
            RecoveryCodeEntryView(model: entering) { self.entering = nil; Task { await model.loadSettings() } }
        }
    }

    static func day(_ ms: Int64?) -> String {
        guard let ms else { return "—" }
        return Date(timeIntervalSince1970: TimeInterval(ms) / 1000).formatted(date: .abbreviated, time: .omitted)
    }
}

extension RecoveryCodeModel: Identifiable, Hashable {
    nonisolated static func == (a: RecoveryCodeModel, b: RecoveryCodeModel) -> Bool { a === b }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

struct RecoveryCodeTestView: View {
    @ObservedObject var model: RecoveryCodeModel
    let onDone: () -> Void
    var body: some View {
        if model.stage == .works {
            ResultPage(symbol: "checkmark", tint: .green, title: "Your code works",
                       detail: "It opens your key. Last tested: today.", action: "Done", done: onDone)
        } else {
            RecoveryPage {
                PageTitle(title: "Test your recovery code", subtitle: "Type or paste the code you saved. Nothing is changed.")
                RecoveryCodeField(text: Binding(get: { model.typed }, set: { model.typed = $0 }), error: model.fieldError,
                                  disabled: model.stage == .saving)
            } actions: {
                if model.stage == .saving {
                    Button {} label: { ProgressView("Checking").frame(maxWidth: .infinity) }.buttonStyle(.bordered).disabled(true)
                } else {
                    PrimaryButton(title: "Test Code", disabled: !model.typedIsComplete) { Task { await model.submit(anchor: nil) } }
                }
            }
        }
    }
}

// MARK: - The locked page (S15), code entry, the own-Apple-Account question, Start fresh

struct LockedArchiveView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: RecoveryCodeModel
    let makeModel: (RecoveryCodeModel.Purpose) -> RecoveryCodeModel
    /// Shown when the key is here (or setup has no key yet): the caller's own content continues.
    let unlocked: AnyView
    @State private var entering: RecoveryCodeModel?
    @State private var noCode = false
    @State private var fresh: RecoveryCodeModel?

    var body: some View {
        NavigationStack {
            content
                .navigationDestination(item: $entering) { entering in
                    RecoveryCodeEntryView(model: entering) { self.entering = nil; Task { await model.checkLock() } }
                }
                .navigationDestination(isPresented: $noCode) { startFreshIntro }
                .navigationDestination(item: $fresh) { fresh in
                    RecoveryCodeFlowView(model: fresh, onDone: { self.fresh = nil; noCode = false; Task { await model.checkLock() } })
                }
        }
        .task { await model.checkLock() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await model.checkLock() } } }
    }

    @ViewBuilder private var content: some View {
        switch model.lock {
        case nil: ProgressView("Checking for your key").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .offline?:
            RecoveryPage {
                Image(systemName: "icloud.slash").font(.title2).frame(width: 56, height: 56)
                    .background(Circle().fill(Color(uiColor: .secondarySystemFill))).accessibilityHidden(true)
                PageTitle(title: "You’re offline", subtitle: "Recap can’t check for your key until this iPhone is online.")
                Text("Nothing is lost. Connect to Wi-Fi or cellular, and Recap checks again.")
            } actions: { PrimaryButton(title: "Try Again") { Task { await model.checkLock() } } }
        case .signedOut?:
            RecoveryPage { PageTitle(title: "Signed out", subtitle: "Sign in to Recap to check for your key.") } actions: { EmptyView() }
        case .noKeyYet?, .unlocked?: unlocked
        case .locked?:
            RecoveryPage {
                Image(systemName: "lock").font(.title2).frame(width: 56, height: 56)
                    .background(Circle().fill(Color(uiColor: .secondarySystemFill))).accessibilityHidden(true)
                PageTitle(title: "Your Recap archive is locked", subtitle: "It’s encrypted, and the key isn’t on this iPhone yet.")
                Text("If you use iCloud Keychain, give it a minute. Or enter your recovery code.").fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { checkedLabel; Spacer(); checkAgain }
                    VStack(alignment: .leading, spacing: 10) { checkedLabel; checkAgain }
                }
                .padding(RecapSpacing.large).background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).fill(Color(uiColor: .recapSecondaryBackground)))
            } actions: {
                PrimaryButton(title: "Enter Recovery Code") { entering = makeModel(.enter) }
                SecondaryButton(title: "I Don’t Have It") { noCode = true }
            }
        }
    }
    private var checkedLabel: some View { Label("Checked just now", systemImage: "key") }
    private var checkAgain: some View {
        Button("Check Again") { Task { await model.checkLock() } }.buttonStyle(.bordered).buttonBorderShape(.capsule)
    }

    private var startFreshIntro: some View { StartFreshIntroView { fresh = makeModel(.startFresh) } }
}

struct StartFreshIntroView: View {
    let start: () -> Void
    var body: some View {
        RecoveryPage {
            PageTitle(title: "Recap can’t open it for you",
                      subtitle: "Nobody can open it, including the owner of the server. That’s what keeps it private.")
            Text("If you find your code or an old iPhone later, it opens again.")
            Text("Or start fresh. New recordings save as usual. Earlier ones stay locked.")
        } actions: {
            PrimaryButton(title: "Start Fresh", action: start)
        }
    }
}

struct RecoveryCodeEntryView: View {
    @ObservedObject var model: RecoveryCodeModel
    let onDone: () -> Void
    @State private var answered = false

    var body: some View {
        if model.stage == .works, let accepted = model.accepted {
            if answered {
                ResultPage(symbol: "checkmark", tint: .green,
                           title: accepted.isCurrent ? "Your archive is open" : "Your earlier archive is open",
                           detail: accepted.objectCount > 0
                           ? "Recap can bring back \(accepted.objectCount) recordings and their recaps."
                           : "Your key is on this iPhone.", action: "Done", done: onDone)
            } else {
                ownAccountQuestion
            }
        } else {
            RecoveryPage {
                PageTitle(title: "Enter Recovery Code", subtitle: "7 groups, from your paper or password manager.")
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Only do this on your own iPhone.")
                        Text("Your key is saved on the iPhone where you enter it.").font(.subheadline).foregroundStyle(.recapQuiet)
                    }
                }
                .padding(RecapSpacing.large).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).stroke(Color.orange.opacity(0.6)))
                .accessibilityElement(children: .combine)
                RecoveryCodeField(text: Binding(get: { model.typed }, set: { model.typed = $0 }), error: model.fieldError,
                                  disabled: model.stage == .saving)
            } actions: {
                if model.stage == .saving {
                    Button {} label: { ProgressView("Checking").frame(maxWidth: .infinity) }.buttonStyle(.bordered).disabled(true)
                } else {
                    PrimaryButton(title: "Check Code", disabled: !model.typedIsComplete) { Task { await model.submit(anchor: nil) } }
                }
            }
        }
    }

    private var ownAccountQuestion: some View {
        RecoveryPage {
            Image(systemName: "checkmark").font(.title2.weight(.semibold)).foregroundStyle(.green).frame(width: 56, height: 56)
                .background(Circle().fill(Color(uiColor: .secondarySystemFill))).accessibilityHidden(true)
            PageTitle(title: "Code accepted", subtitle: "Is this iPhone signed in to your own Apple Account?")
            DisclosureGroup("Learn More") {
                Text("Your own Apple Account shares the key with your iPhones through iCloud Keychain. Otherwise, the key stays on this iPhone only.")
                    .foregroundStyle(.recapQuiet)
            }
        } actions: {
            PrimaryButton(title: "This iPhone Uses My Own Apple Account") { _ = model.confirmOwnAccount(); answered = true }
            SecondaryButton(title: "Keep the Key on This iPhone Only") { answered = true }
        }
    }
}

// MARK: - Apple's button and the window anchor (Apple's own words; K1's equivalents are private to AccountViews)

struct RecoveryAppleButton: UIViewRepresentable {
    @Environment(\.colorScheme) private var scheme
    let action: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(action) }
    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(type: .continue, style: scheme == .dark ? .white : .black)
        button.addTarget(context.coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        return button
    }
    func updateUIView(_ uiView: ASAuthorizationAppleIDButton, context: Context) { context.coordinator.action = action }
    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func tap() { action() }
    }
}
struct RecoveryWindowAnchor: UIViewRepresentable {
    let found: (UIWindow?) -> Void
    func makeUIView(context: Context) -> AnchorView { let view = AnchorView(); view.found = found; return view }
    func updateUIView(_ uiView: AnchorView, context: Context) { uiView.found = found }
    final class AnchorView: UIView {
        var found: ((UIWindow?) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); DispatchQueue.main.async { self.found?(self.window) } }
    }
}

// MARK: - Mount points (one line each in AccountViews.swift)

/// Wraps the setup cover. For a signed-in phone on the restore path (8.6), the locked page decides first; any other
/// step shows the setup content unchanged.
struct RecoveryLockGate<Inner: View>: View {
    @ObservedObject var account: AccountCoordinator
    @ViewBuilder var inner: Inner
    @State private var model: RecoveryCodeModel?
    var body: some View {
        Group {
            if account.step == .restoreRequired, let model {
                LockedArchiveView(model: model, makeModel: { RecoveryCodeModel.live($0, account: account) ?? model },
                                  unlocked: AnyView(inner))
            } else { inner }
        }
        .onAppear { refresh() }
        .onChange(of: account.step) { _, _ in refresh() }
    }
    private func refresh() {
        model = account.step == .restoreRequired ? RecoveryCodeModel.live(.enter, account: account) : nil
    }
}

/// The adoption handoff uses K3's existing full-page flow, including the record-now escape.
struct RecoveryCodeSetupScreen: View {
    @ObservedObject var account: AccountCoordinator
    @Environment(\.dismiss) private var dismiss
    @State var model: RecoveryCodeModel?
    var body: some View {
        Group {
            if let model {
                RecoveryCodeFlowView(model: model, onDone: done, onLater: finish)
            } else {
                RecoveryPage {
                    Text("Recovery code setup is unavailable").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("Unlock this iPhone and try again. Nothing is backed up yet.")
                } actions: {
                    Button("Try Again") { model = RecoveryCodeModel.live(.setUp, account: account) }
                    Button("Set Up Later", action: finish)
                }
            }
        }.task { if model == nil { model = RecoveryCodeModel.live(.setUp, account: account) } }
    }
    private func finish() { account.recordNow(); dismiss() }
    /// The code is saved and confirmed: setup is complete, not postponed.
    private func done() {
        account.reloadStep()
        if account.step == .ready { account.resumeSetup(); dismiss() } else { finish() }
    }
}

/// Settings > Account > Recovery code (S11 row, S13 page).
struct RecoveryCodeSettingsRow: View {
    @ObservedObject var account: AccountCoordinator
    var body: some View {
        if account.session != nil, RecoveryKeyItemsProvider.make() != nil {
            SettingsPageLink(.recoveryCode) { RecoveryCodeSettingsScreen(account: account) } label: { Text("Recovery code") }
        }
    }
}
struct RecoveryCodeSettingsScreen: View {
    let account: AccountCoordinator
    @State private var model: RecoveryCodeModel?
    var body: some View {
        Group {
            if let model {
                RecoveryCodeSettingsView(model: model, makeModel: { RecoveryCodeModel.live($0, account: account) ?? model })
            } else { ProgressView() }
        }.onAppear { if model == nil { model = RecoveryCodeModel.live(.test, account: account) } }
    }
}

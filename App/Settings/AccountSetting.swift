import SwiftUI
import Combine

/// The database equivalent of the former AppStorage bindings in existing Settings sections.
@propertyWrapper struct AccountSetting: DynamicProperty {
    @ObservedObject private var settings = AccountSettings.standard
    private let key: String
    private let fallback: String
    init(wrappedValue: String, _ key: String) { self.key = key; fallback = wrappedValue }
    var wrappedValue: String {
        get { settings.string(forKey: key) ?? fallback }
        nonmutating set { settings.set(newValue, forKey: key) }
    }
}

/// A text account preference for a view that refreshes only when this key's value changes, like `AccountFlag`.
/// Use it on screens with hold menus or drags: `AccountSetting` re-renders on every account-settings write,
/// which can close an open context menu.
@propertyWrapper struct AccountText: DynamicProperty {
    @StateObject private var text: Box
    init(wrappedValue: String, _ key: String) { _text = StateObject(wrappedValue: Box(key: key, fallback: wrappedValue)) }
    var wrappedValue: String {
        get { text.value }
        nonmutating set { text.set(newValue) }
    }
    var projectedValue: Binding<String> { Binding(get: { text.value }, set: { text.set($0) }) }

    final class Box: ObservableObject {
        @Published private(set) var value: String
        private let settings: AccountSettings
        private let key: String
        private let fallback: String
        private var change: AnyCancellable?
        init(key: String, fallback: String, settings: AccountSettings = .standard) {
            self.key = key; self.fallback = fallback; self.settings = settings
            value = settings.string(forKey: key) ?? fallback
            change = settings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.reload() }
        }
        func set(_ newValue: String) {
            guard settings.set(newValue, forKey: key) else { return }
            if value != newValue { value = newValue }
        }
        private func reload() {
            let current = settings.string(forKey: key) ?? fallback
            if value != current { value = current }
        }
    }
}

/// A Boolean account preference for a view, in place of an AppStorage binding. The view is refreshed only when this key's value
/// changes, not on every account-settings write, so a large list (Recaps) does not re-render for unrelated settings.
@propertyWrapper struct AccountFlag: DynamicProperty {
    @StateObject private var flag: Flag
    init(wrappedValue: Bool, _ key: String) { _flag = StateObject(wrappedValue: Flag(key: key, fallback: wrappedValue)) }
    var wrappedValue: Bool {
        get { flag.value }
        nonmutating set { flag.set(newValue) }
    }
    var projectedValue: Binding<Bool> { Binding(get: { flag.value }, set: { flag.set($0) }) }

    final class Flag: ObservableObject {
        @Published private(set) var value: Bool
        private let settings: AccountSettings
        private let key: String
        private let fallback: Bool
        private var change: AnyCancellable?
        init(key: String, fallback: Bool, settings: AccountSettings = .standard) {
            self.key = key; self.fallback = fallback; self.settings = settings
            value = (settings.object(forKey: key) as? NSNumber)?.boolValue ?? fallback
            // Any account-settings write signals; re-read this key on the main queue and publish only when it moved.
            change = settings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.reload() }
        }
        func set(_ newValue: Bool) {
            guard settings.set(newValue, forKey: key) else { return }
            if value != newValue { value = newValue }
        }
        private func reload() {
            let current = (settings.object(forKey: key) as? NSNumber)?.boolValue ?? fallback
            if value != current { value = current }
        }
    }
}

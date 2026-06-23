import AppKit
import SwiftUI

extension InterfaceTheme {
    static func currentSystemColorScheme() -> ColorScheme {
        currentSystemColorScheme(fallback: .light)
    }

    func resolvedColorScheme(systemColorScheme: ColorScheme) -> ColorScheme {
        switch self {
        case .automatic:
            Self.currentSystemColorScheme(fallback: systemColorScheme)
        case .light:
            .light
        case .dark:
            .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .automatic:
            nil
        case .light:
            NSAppearance(named: .aqua)
        case .dark:
            NSAppearance(named: .darkAqua)
        }
    }

    private static func currentSystemColorScheme(fallback: ColorScheme) -> ColorScheme {
        let globalStyle = UserDefaults.standard
            .persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String
        if globalStyle?.caseInsensitiveCompare("Dark") == .orderedSame {
            return .dark
        }
        return globalStyle == nil ? .light : fallback
    }
}

@MainActor
private final class SystemAppearanceObserver: NSObject, ObservableObject {
    @Published private(set) var colorScheme: ColorScheme = InterfaceTheme.currentSystemColorScheme()

    override init() {
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(systemAppearanceDidChange(_:)),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc nonisolated private func systemAppearanceDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.colorScheme = InterfaceTheme.currentSystemColorScheme()
        }
    }
}

private struct InterfaceThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue: InterfaceTheme = .automatic
}

extension EnvironmentValues {
    var codexInterfaceTheme: InterfaceTheme {
        get { self[InterfaceThemeEnvironmentKey.self] }
        set { self[InterfaceThemeEnvironmentKey.self] = newValue }
    }
}

struct WindowAppearanceSync: NSViewRepresentable {
    let theme: InterfaceTheme

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        applyAppearance(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        applyAppearance(to: nsView)
    }

    private func applyAppearance(to view: NSView) {
        DispatchQueue.main.async {
            view.window?.appearance = theme.nsAppearance
        }
    }
}

private struct CodexInterfaceThemeModifier: ViewModifier {
    let theme: InterfaceTheme
    @StateObject private var systemAppearance = SystemAppearanceObserver()

    func body(content: Content) -> some View {
        let resolvedColorScheme = theme.resolvedColorScheme(systemColorScheme: systemAppearance.colorScheme)
        content
            .environment(\.codexInterfaceTheme, theme)
            .preferredColorScheme(resolvedColorScheme)
    }
}

extension View {
    func codexInterfaceTheme(_ theme: InterfaceTheme) -> some View {
        modifier(CodexInterfaceThemeModifier(theme: theme))
    }
}

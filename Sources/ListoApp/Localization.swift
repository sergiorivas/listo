import SwiftUI
import ListoEngine

/// Spec §07 ("Igual en cualquier idioma, de día o de noche") said no manual
/// switch was needed at launch — system language/appearance was enough.
/// This adds the manual overrides on top, live (no relaunch needed).
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case es
    case en
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return L("settings.language.system", "Sistema")
        case .es: return "Español"
        case .en: return "English"
        }
    }

    /// The language code actually in effect once "system" is resolved
    /// against the user's preferred languages (falls back to Spanish, the
    /// catalog's source language, if neither es nor en is preferred).
    var resolvedCode: String {
        guard self == .system else { return rawValue }
        for preferred in Locale.preferredLanguages {
            let code = String(preferred.prefix(2))
            if code == "en" || code == "es" { return code }
        }
        return "es"
    }
}

/// How a Kanban card's title is shown when it's wider than the column:
/// clip it to one line (the historical behavior), or let the card grow
/// taller and wrap it in full.
enum KanbanTitleOverflow: String, CaseIterable, Identifiable {
    case truncate
    case wrap
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .truncate: return L("settings.kanbanTitleOverflow.truncate", "Truncar")
        case .wrap: return L("settings.kanbanTitleOverflow.wrap", "Ajustar altura")
        }
    }
}

/// Which LLM backend interprets ambiguous Modo Libre diffs and reconciles
/// hand-off conflicts (spec §05/§09: "trae tu propio LLM"). Each provider
/// keeps its own API key in the Keychain (`KeychainStore.Provider`), so
/// switching here doesn't lose the other one's key.
enum LLMProvider: String, CaseIterable, Identifiable {
    case anthropic
    case openRouter
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anthropic: return L("settings.llmProvider.anthropic", "Anthropic")
        case .openRouter: return L("settings.llmProvider.openRouter", "OpenRouter")
        }
    }

    var keychainProvider: KeychainStore.Provider {
        switch self {
        case .anthropic: return .anthropic
        case .openRouter: return .openRouter
        }
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return L("settings.theme.system", "Sistema")
        case .light: return L("settings.theme.light", "Claro")
        case .dark: return L("settings.theme.dark", "Oscuro")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Font sizes throughout the app are relative to this one base size, which
/// the user can bump with ⌘+/⌘− (and reset with ⌘0) — everything else
/// (headings, captions, monospaced editor text) scales off of it via
/// `AppSettings.font(_:)`.
enum RelativeTextStyle {
    case largeTitle
    case title2
    case title3
    case headline
    case body
    case caption

    var multiplier: CGFloat {
        switch self {
        case .largeTitle: return 1.6
        case .title2: return 1.3
        case .title3: return 1.15
        case .headline: return 1.05
        case .body: return 1.0
        case .caption: return 0.85
        }
    }
}

/// Central, observable settings store. Views that read `L(...)` or
/// `AppSettings.shared.font(...)` don't automatically re-render when these
/// change (they're plain function calls, not SwiftUI-tracked reads), so the
/// app's root views key themselves off `reloadToken` to force a fresh
/// render whenever anything here changes.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    static let defaultFontSize: Double = 13
    static let minFontSize: Double = 10
    static let maxFontSize: Double = 24

    static let defaultDoneMoveDelaySeconds: Double = 5
    static let minDoneMoveDelaySeconds: Double = 0
    static let maxDoneMoveDelaySeconds: Double = 60

    /// A soft blue — the common meaning of "first column" in this kind of
    /// board (Today, Focus, …).
    static let defaultFirstSectionBackground = Color(hex: "4A90E2")!
    /// A soft green — the common meaning of "last column" (Done, …).
    static let defaultLastSectionBackground = Color(hex: "34C759")!

    @Published var language: AppLanguage {
        didSet {
            UserDefaults.listo.set(language.rawValue, forKey: Keys.language)
            reloadToken &+= 1
        }
    }
    @Published var theme: AppTheme {
        didSet {
            UserDefaults.listo.set(theme.rawValue, forKey: Keys.theme)
            reloadToken &+= 1
        }
    }
    @Published var baseFontSize: Double {
        didSet {
            UserDefaults.listo.set(baseFontSize, forKey: Keys.fontSize)
            reloadToken &+= 1
        }
    }
    @Published var kanbanTitleOverflow: KanbanTitleOverflow {
        didSet {
            UserDefaults.listo.set(kanbanTitleOverflow.rawValue, forKey: Keys.kanbanTitleOverflow)
            reloadToken &+= 1
        }
    }
    @Published var llmProvider: LLMProvider {
        didSet {
            UserDefaults.listo.set(llmProvider.rawValue, forKey: Keys.llmProvider)
            reloadToken &+= 1
        }
    }
    /// Delay before a task checked off is bumped to the end of the Done
    /// section (`doneSectionNames`) — see `DocumentController.toggle`. `0` disables the feature
    /// entirely: the task is left wherever it was checked.
    @Published var doneMoveDelaySeconds: Double {
        didSet {
            UserDefaults.listo.set(doneMoveDelaySeconds, forKey: Keys.doneMoveDelaySeconds)
            reloadToken &+= 1
        }
    }
    /// Which section the delayed Done move targets: a comma-separated list
    /// of names, matched as case- and accent-insensitive substrings of a
    /// section title. English and Spanish by default, since the app ships in
    /// both and a column called "Hecho" used to be ignored.
    @Published var doneSectionNames: String {
        didSet {
            UserDefaults.listo.set(doneSectionNames, forKey: Keys.doneSectionNames)
            reloadToken &+= 1
        }
    }
    static let defaultDoneSectionNames = "Done, Completed, Finished, Hecho, Terminado, Completado, Finalizado"

    /// `doneSectionNames` split into its non-empty, trimmed entries.
    var doneSectionKeywords: [String] {
        Self.keywords(from: doneSectionNames)
    }

    static func keywords(from list: String) -> [String] {
        list.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Plays a short system sound when checking a task off — see
    /// `DocumentController.toggle`. Off by default: a new sound shouldn't
    /// start playing unasked.
    @Published var completionSoundEnabled: Bool {
        didSet {
            UserDefaults.listo.set(completionSoundEnabled, forKey: Keys.completionSoundEnabled)
            reloadToken &+= 1
        }
    }
    /// Plays a short system sound when a task or subtask is deleted — see
    /// `DocumentController.delete`/`deleteEmpty`. On by default, unlike the
    /// completion sound, since it was asked for explicitly.
    @Published var deleteSoundEnabled: Bool {
        didSet {
            UserDefaults.listo.set(deleteSoundEnabled, forKey: Keys.deleteSoundEnabled)
            reloadToken &+= 1
        }
    }
    /// Outdenting a subtask keeps it in place and turns the siblings after
    /// it into its own subtasks (Workflowy-style), instead of moving it
    /// below its former parent — see `ListoEditor.outdentTask`. Off by
    /// default: it changes which task the later siblings belong to.
    @Published var outdentAbsorbsSiblings: Bool {
        didSet {
            UserDefaults.listo.set(outdentAbsorbsSiblings, forKey: Keys.outdentAbsorbsSiblings)
            reloadToken &+= 1
        }
    }
    /// Kanban's first/last column (by position, not by title — see
    /// `KanbanColumn`) can carry its own background tint, since those slots
    /// conventionally mean something specific (first: Today/Focus; last:
    /// Done) even though nothing here is tied to those exact names. Each
    /// has its own enable toggle plus a user-pickable color, seeded with a
    /// sensible default for that meaning.
    @Published var firstSectionBackgroundEnabled: Bool {
        didSet {
            UserDefaults.listo.set(firstSectionBackgroundEnabled, forKey: Keys.firstSectionBackgroundEnabled)
            reloadToken &+= 1
        }
    }
    @Published var firstSectionBackgroundColor: Color {
        didSet {
            UserDefaults.listo.set(firstSectionBackgroundColor.hexString, forKey: Keys.firstSectionBackgroundColor)
            reloadToken &+= 1
        }
    }
    @Published var lastSectionBackgroundEnabled: Bool {
        didSet {
            UserDefaults.listo.set(lastSectionBackgroundEnabled, forKey: Keys.lastSectionBackgroundEnabled)
            reloadToken &+= 1
        }
    }
    @Published var lastSectionBackgroundColor: Color {
        didSet {
            UserDefaults.listo.set(lastSectionBackgroundColor.hexString, forKey: Keys.lastSectionBackgroundColor)
            reloadToken &+= 1
        }
    }
    /// The system-wide key that opens the menu bar quick-add panel — see
    /// `QuickAddController`. ⌃⌥⌘T by default.
    @Published var quickAddShortcut: HotKeyShortcut {
        didSet {
            UserDefaults.listo.set(quickAddShortcut.keyCode, forKey: Keys.quickAddKeyCode)
            UserDefaults.listo.set(quickAddShortcut.modifiers, forKey: Keys.quickAddModifiers)
            reloadToken &+= 1
        }
    }
    /// Bumped on every change above; views apply `.id(settings.reloadToken)`
    /// to force a full re-render (including their `L(...)` calls) without
    /// having to thread `@ObservedObject` reads through every leaf view.
    @Published private(set) var reloadToken: Int = 0

    private enum Keys {
        static let language = "listo.settings.language"
        static let theme = "listo.settings.theme"
        static let fontSize = "listo.settings.fontSize"
        static let kanbanTitleOverflow = "listo.settings.kanbanTitleOverflow"
        static let llmProvider = "listo.settings.llmProvider"
        static let doneMoveDelaySeconds = "listo.settings.doneMoveDelaySeconds"
        static let doneSectionNames = "listo.settings.doneSectionNames"
        static let completionSoundEnabled = "listo.settings.completionSoundEnabled"
        static let deleteSoundEnabled = "listo.settings.deleteSoundEnabled"
        static let outdentAbsorbsSiblings = "listo.settings.outdentAbsorbsSiblings"
        static let firstSectionBackgroundEnabled = "listo.settings.firstSectionBackgroundEnabled"
        static let firstSectionBackgroundColor = "listo.settings.firstSectionBackgroundColor"
        static let lastSectionBackgroundEnabled = "listo.settings.lastSectionBackgroundEnabled"
        static let lastSectionBackgroundColor = "listo.settings.lastSectionBackgroundColor"
        static let quickAddKeyCode = "listo.settings.quickAddKeyCode"
        static let quickAddModifiers = "listo.settings.quickAddModifiers"
    }

    private init() {
        let defaults = UserDefaults.listo
        language = defaults.string(forKey: Keys.language).flatMap(AppLanguage.init(rawValue:)) ?? .system
        theme = defaults.string(forKey: Keys.theme).flatMap(AppTheme.init(rawValue:)) ?? .system
        let storedSize = defaults.double(forKey: Keys.fontSize)
        baseFontSize = storedSize > 0 ? storedSize : Self.defaultFontSize
        kanbanTitleOverflow = defaults.string(forKey: Keys.kanbanTitleOverflow)
            .flatMap(KanbanTitleOverflow.init(rawValue:)) ?? .truncate
        llmProvider = defaults.string(forKey: Keys.llmProvider)
            .flatMap(LLMProvider.init(rawValue:)) ?? .anthropic
        let storedDelay = defaults.object(forKey: Keys.doneMoveDelaySeconds) as? Double
        doneMoveDelaySeconds = storedDelay ?? Self.defaultDoneMoveDelaySeconds
        doneSectionNames = defaults.string(forKey: Keys.doneSectionNames) ?? Self.defaultDoneSectionNames
        completionSoundEnabled = defaults.object(forKey: Keys.completionSoundEnabled) as? Bool ?? false
        deleteSoundEnabled = defaults.object(forKey: Keys.deleteSoundEnabled) as? Bool ?? true
        outdentAbsorbsSiblings = defaults.object(forKey: Keys.outdentAbsorbsSiblings) as? Bool ?? false
        firstSectionBackgroundEnabled = defaults.object(forKey: Keys.firstSectionBackgroundEnabled) as? Bool ?? true
        firstSectionBackgroundColor = defaults.string(forKey: Keys.firstSectionBackgroundColor)
            .flatMap(Color.init(hex:)) ?? Self.defaultFirstSectionBackground
        lastSectionBackgroundEnabled = defaults.object(forKey: Keys.lastSectionBackgroundEnabled) as? Bool ?? true
        lastSectionBackgroundColor = defaults.string(forKey: Keys.lastSectionBackgroundColor)
            .flatMap(Color.init(hex:)) ?? Self.defaultLastSectionBackground
        quickAddShortcut = Self.storedQuickAddShortcut()
    }

    private static func storedQuickAddShortcut() -> HotKeyShortcut {
        let defaults = UserDefaults.listo
        guard let keyCode = defaults.object(forKey: Keys.quickAddKeyCode) as? Int,
              let modifiers = defaults.object(forKey: Keys.quickAddModifiers) as? Int
        else { return .defaultQuickAdd }
        let stored = HotKeyShortcut(keyCode: keyCode, modifiers: modifiers)
        return stored.isValid ? stored : .defaultQuickAdd
    }

    /// The menu bar helper: picks up what the main app's Settings changed,
    /// for the settings the panel uses.
    func reloadFromDefaults() {
        func update<T: Equatable>(_ path: ReferenceWritableKeyPath<AppSettings, T>, _ value: T) {
            if self[keyPath: path] != value { self[keyPath: path] = value }
        }
        let fresh = AppSettings()
        update(\.language, fresh.language)
        update(\.theme, fresh.theme)
        update(\.baseFontSize, fresh.baseFontSize)
        update(\.quickAddShortcut, fresh.quickAddShortcut)
        update(\.firstSectionBackgroundEnabled, fresh.firstSectionBackgroundEnabled)
        if fresh.firstSectionBackgroundColor.hexString != firstSectionBackgroundColor.hexString {
            firstSectionBackgroundColor = fresh.firstSectionBackgroundColor
        }
    }

    func resetSectionBackgrounds() {
        firstSectionBackgroundColor = Self.defaultFirstSectionBackground
        lastSectionBackgroundColor = Self.defaultLastSectionBackground
    }

    var locale: Locale {
        language == .system ? .autoupdatingCurrent : Locale(identifier: language.rawValue)
    }

    func increaseFontSize() { baseFontSize = min(Self.maxFontSize, baseFontSize + 1) }
    func decreaseFontSize() { baseFontSize = max(Self.minFontSize, baseFontSize - 1) }
    func resetFontSize() { baseFontSize = Self.defaultFontSize }

    func font(_ style: RelativeTextStyle, design: Font.Design = .default, weight: Font.Weight = .regular) -> Font {
        .system(size: baseFontSize * style.multiplier, weight: weight, design: design)
    }

    func nsFontSize(_ style: RelativeTextStyle = .body) -> CGFloat {
        baseFontSize * style.multiplier
    }
}

/// Looks up `key` in the in-code localization table (see
/// `LocalizationTable.swift`), honoring the user's language override.
/// Falls back to `value` (the Spanish source text) if the key or the
/// resolved language is missing — the same fallback `NSLocalizedString`
/// would give, so call sites read identically to before.
func L(_ key: String, _ value: String) -> String {
    LocalizationTable.strings[key]?[AppSettings.shared.language.resolvedCode] ?? value
}

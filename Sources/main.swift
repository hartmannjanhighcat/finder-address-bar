import Carbon.HIToolbox
import Cocoa
import ServiceManagement

// MARK: - Settings

enum Placement: String {
    case top     // in the upper area, with the native tabs kept clear
    case bottom  // at the bottom, over Finder's path bar
}

enum Prefs {
    private static var defaults: UserDefaults { .standard }

    static func registerDefaults() {
        defaults.register(defaults: [
            "placement": Placement.top.rawValue,
            "toolbarHeight": 52.0,
            "titlebarHeight": 28.0,
            "tabBarHeight": ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 36.0 : 28.0,
            "statusBarHeight": 28.0,
            "barHeight": 28.0,
            "pathBarHeight": 30.0,
            "sidebarGap": 8.0,
            "offset": 0.0,
        ])
    }

    static var placement: Placement {
        get { Placement(rawValue: defaults.string(forKey: "placement") ?? "") ?? .top }
        set { defaults.set(newValue.rawValue, forKey: "placement") }
    }

    static var offset: CGFloat {
        get { CGFloat(defaults.double(forKey: "offset")) }
        set { defaults.set(Double(newValue), forKey: "offset") }
    }

    static func metric(_ key: String) -> CGFloat { CGFloat(defaults.double(forKey: key)) }
}

/// English by default, Czech on Czech systems.
enum L10n {
    private static let czech = Locale.preferredLanguages.first?.hasPrefix("cs") ?? false
    static func text(_ english: String, _ czech: String) -> String { Self.czech ? czech : english }
}

@MainActor
func after(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
}

// MARK: - Talking to Finder

struct FinderWindow {
    let id: Int  // same as the window number in the window server
    var path: String  // empty for windows without a folder (Recents, AirDrop…)
    let sidebarWidth: CGFloat
    let toolbarVisible: Bool
    let statusBarVisible: Bool
    let collapsed: Bool
    let bounds: CGRect
}

enum FinderError: Error {
    case notAuthorized
    case windowsChanged
    case failed(Int, String)
}

final class FinderBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "FinderBridge", qos: .userInitiated)
    private var listScript: NSAppleScript?
    private var frontScript: NSAppleScript?
    private static let windowsChangedError = -27001

    // One Apple Event per property for all windows at once: about 50 ms instead of over half a second
    // when every window is asked separately.
    private static let listSource = """
        tell application "Finder"
        	set ids to id of every Finder window
        	if ids is {} then return ""
        	set urls to URL of target of every Finder window
        	set bs to bounds of every Finder window
        	set cs to collapsed of every Finder window
        	set tvs to toolbar visible of every Finder window
        	set sbs to statusbar visible of every Finder window
        	set sws to sidebar width of every Finder window
            set currentIDs to id of every Finder window
        end tell
        set n to count of ids
        if currentIDs is not equal to ids then error number \(windowsChangedError)
        if (count of urls) is not n or (count of bs) is not n or (count of cs) is not n then error number \(windowsChangedError)
        if (count of tvs) is not n or (count of sbs) is not n or (count of sws) is not n then error number \(windowsChangedError)
        set out to ""
        repeat with i from 1 to n
        	set b to item i of bs
            set out to out & (item i of ids) & tab & (item i of sws) & tab & (item i of tvs) & tab & (item i of sbs) & tab & (item i of cs) & tab & (item 1 of b) & tab & (item 2 of b) & tab & (item 3 of b) & tab & (item 4 of b) & tab & (item i of urls) & linefeed
        end repeat
        return out
        """

    /// Just the front window: about 20 ms, so it can run right after every key press or click.
    private static let frontSource = """
        tell application "Finder"
        	if (count of Finder windows) is 0 then return ""
            set windowID to id of Finder window 1
            return (windowID as text) & tab & (URL of target of Finder window id windowID)
        end tell
        """

    /// Finder windows, front to back.
    func listWindows(_ completion: @escaping @MainActor (Result<[FinderWindow], FinderError>) -> Void) {
        queue.async {
            if self.listScript == nil { self.listScript = NSAppleScript(source: Self.listSource) }
            let result = Self.run(self.listScript).map(Self.parse)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }

    /// The front window and the folder it shows.
    func frontWindow(_ completion: @escaping @MainActor (Result<(id: Int, path: String)?, FinderError>) -> Void) {
        queue.async {
            if self.frontScript == nil { self.frontScript = NSAppleScript(source: Self.frontSource) }
            let result = Self.run(self.frontScript).map { output -> (id: Int, path: String)? in
                let fields = output.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard let id = fields.first.flatMap({ Int($0) }) else { return nil }
                return (id, Self.path(fromURL: fields.count > 1 ? fields[1] : ""))
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }

    private static func path(fromURL text: String) -> String {
        URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.path ?? ""
    }

    /// Points the window at a folder.
    func show(folder path: String, inWindow id: Int, _ completion: @escaping @MainActor (Bool) -> Void) {
        execute("""
            set f to (POSIX file "\(Self.quoted(path))") as alias
            tell application "Finder" to set target of Finder window id \(id) to f
            """, completion)
    }

    /// A new Finder window showing the folder. (A new tab cannot be opened without the Accessibility permission.)
    func openWindow(folder path: String, _ completion: @escaping @MainActor (Bool) -> Void) {
        execute("""
            set f to (POSIX file "\(Self.quoted(path))") as alias
            tell application "Finder"
            	activate
            	make new Finder window to f
            end tell
            """, completion)
    }

    /// Moves or copies items into a folder through Finder, which shows the progress. A copy can take long, so it
    /// runs in an osascript process of its own and the windows keep being tracked meanwhile. (Without waiting for
    /// Finder's answer, Finder sometimes does not do the copy at all.)
    func transfer(_ paths: [String], to folder: String, copy: Bool, replacing: Bool,
                  _ completion: @escaping @MainActor (Bool) -> Void) {
        let items = paths.map { "set end of theItems to (POSIX file \"\(Self.quoted($0))\") as alias" }
        let source = """
            set theItems to {}
            \(items.joined(separator: "\n"))
            set dest to (POSIX file "\(Self.quoted(folder))") as alias
            with timeout of 86400 seconds
            	tell application "Finder" to \(copy ? "duplicate" : "move") theItems to dest\(replacing ? " with replacing" : "")
            end timeout
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        let input = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        process.terminationHandler = { process in
            let ok = process.terminationStatus == 0
            if !ok {
                let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                NSLog("FinderPathBar: moving or copying failed: \(message)")
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } }
        }
        do {
            try process.run()
            input.fileHandleForWriting.write(Data(source.utf8))
            try? input.fileHandleForWriting.close()
        } catch {
            NSLog("FinderPathBar: could not start osascript: \(error)")
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(false) } }
        }
    }

    func close(windowID id: Int, _ completion: @escaping @MainActor (Bool) -> Void) {
        execute("tell application \"Finder\" to close Finder window id \(id)", completion)
    }

    func raise(windowID id: Int, _ completion: @escaping @MainActor (Bool) -> Void) {
        execute("""
            tell application "Finder"
            	activate
            	set index of Finder window id \(id) to 1
            end tell
            """, completion)
    }

    private func execute(_ source: String, _ completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            let ok: Bool
            switch Self.run(NSAppleScript(source: source)) {
            case .success: ok = true
            case .failure(let error):
                NSLog("FinderPathBar: script failed: \(error)")
                ok = false
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } }
        }
    }

    private static func run(_ script: NSAppleScript?) -> Result<String, FinderError> {
        guard let script else { return .failure(.failed(0, "could not create script")) }
        var error: NSDictionary?
        let output = script.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == windowsChangedError { return .failure(.windowsChanged) }
            let message = error[NSAppleScript.errorMessage] as? String ?? ""
            return .failure(code == -1743 ? .notAuthorized : .failed(code, message))
        }
        return .success(output.stringValue ?? "")
    }

    private static func parse(_ output: String) -> [FinderWindow] {
        output.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 10, let id = Int(f[0]),
                  let left = Double(f[5]), let top = Double(f[6]), let right = Double(f[7]), let bottom = Double(f[8])
            else { return nil }
            let toolbarVisible = f[2] == "true"
            return FinderWindow(
                id: id, path: path(fromURL: f[9]), sidebarWidth: toolbarVisible ? CGFloat(Double(f[1]) ?? 0) : 0,
                toolbarVisible: toolbarVisible, statusBarVisible: f[3] == "true", collapsed: f[4] == "true",
                bounds: CGRect(x: left, y: top, width: right - left, height: bottom - top))
        }
    }

    private static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

enum FinderTabBar {
    private static let key = "NSWindowTabbingShoudShowTabBarKey-com.apple.finder.TBrowserWindow" as CFString  // AppKit's spelling
    private static let finder = "com.apple.finder" as CFString

    /// Finder scripts expose every tab as a window. Only the selected tab normally has an on-screen
    /// window with that frame. Inactive tabs can report stale bounds after a window moves or resizes.
    static func groups(for windows: [FinderWindow], visibleIDs: Set<Int>, preserving previous: [Set<Int>],
                       recentBounds: [Int: CGRect] = [:]) -> [Set<Int>] {
        let currentIDs = Set(windows.map(\.id))
        var groups: [Set<Int>] = previous.compactMap { group in
            let members = group.intersection(currentIDs)
            guard members.count > 1 else { return nil }
            let visible = windows.filter { members.contains($0.id) && visibleIDs.contains($0.id) }
            if let first = visible.first, visible.contains(where: { $0.bounds != first.bounds }) {
                return nil  // tabs have become separate visible windows
            }
            return members
        }
        func merge(_ ids: Set<Int>) {
            guard ids.count > 1, ids.intersection(visibleIDs).count == 1 else { return }
            let matching = groups.filter { !$0.isDisjoint(with: ids) }
            let combined = matching.reduce(ids) { $0.union($1) }
            guard combined.intersection(visibleIDs).count == 1 else { return }
            groups.removeAll { !$0.isDisjoint(with: ids) }
            groups.append(combined)
        }
        for window in windows where visibleIDs.contains(window.id) {
            merge(Set(windows.lazy.filter { $0.bounds == window.bounds }.map(\.id)))
            // A new tab inherits its window's position. Finder may grow the window to fit
            // that tab and keep reporting old bounds for all of the inactive tabs.
            if let frame = recentBounds[window.id] {
                merge(Set(windows.lazy.filter { recentBounds[$0.id]?.origin == frame.origin }.map(\.id)))
            }
        }
        return groups
    }

    /// When enabled, Finder reserves a row under the toolbar even in windows with a single tab.
    static var isShown: Bool {
        CFPreferencesAppSynchronize(finder)
        return CFPreferencesCopyAppValue(key, finder) as? Bool ?? false
    }

    /// Takes effect for Finder windows opened from now on.
    static func show() {
        CFPreferencesSetAppValue(key, kCFBooleanTrue, finder)
        CFPreferencesAppSynchronize(finder)
    }
}

// MARK: - Paths

extension String {
    /// Without case and diacritics, so `ucetni` matches `Účetnictví`.
    var folded: String { folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
}

enum PathResolver {
    static func expand(_ raw: String, relativeTo base: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, let first = text.first, first == text.last, first == "\"" || first == "'" {
            text = String(text.dropFirst().dropLast())
        }
        if text.hasPrefix("file://"), let url = URL(string: text) { text = url.path }
        if text.hasPrefix("~") { text = (text as NSString).expandingTildeInPath }
        if !text.hasPrefix("/") { text = (base.isEmpty ? NSHomeDirectory() : base) + "/" + text }
        return text
    }

    static func existingPath(from raw: String, relativeTo base: String) -> String? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let manager = FileManager.default
        var path = expand(raw, relativeTo: base)
        if !manager.fileExists(atPath: path) {
            // path copied from Terminal: "My\ Folder"
            let unescaped = path.replacingOccurrences(of: "\\", with: "")
            if manager.fileExists(atPath: unescaped) {
                path = unescaped
            } else if let loose = looselyResolved(path) {
                path = loose
            } else {
                return nil
            }
        }
        return (path as NSString).standardizingPath
    }

    /// Matches every missing part of the path to the one item in its folder whose name differs only in case
    /// or diacritics, so `~/documents/ucetnictvi` finds `~/Documents/Účetnictví`.
    private static func looselyResolved(_ path: String) -> String? {
        let manager = FileManager.default
        var current = "/"
        for part in (path as NSString).pathComponents.dropFirst() {
            let exact = (current as NSString).appendingPathComponent(part)
            if manager.fileExists(atPath: exact) {
                current = exact
                continue
            }
            let matches = (try? manager.contentsOfDirectory(atPath: current))?.filter { $0.folded == part.folded } ?? []
            guard matches.count == 1 else { return nil }
            current = (current as NSString).appendingPathComponent(matches[0])
        }
        return current
    }

    /// Folders whose names start with the last component of the typed text, as full paths.
    /// Case and diacritics do not matter: `ucet` finds `Účetnictví`.
    static func folders(matching raw: String, relativeTo base: String) -> [String] {
        let text = expand(raw, relativeTo: base)
        let directory = text.hasSuffix("/") ? text : (text as NSString).deletingLastPathComponent
        let prefix = text.hasSuffix("/") ? "" : (text as NSString).lastPathComponent
        let foldedPrefix = prefix.folded
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return items
            .filter { name in
                guard name.folded.hasPrefix(foldedPrefix), prefix.hasPrefix(".") || !name.hasPrefix(".") else { return false }
                let path = (directory as NSString).appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
                    && !NSWorkspace.shared.isFilePackage(atPath: path)
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { (directory as NSString).appendingPathComponent($0) }
    }

    /// Completes the last path component from existing folders.
    static func complete(_ raw: String, relativeTo base: String) -> String? {
        let folders = folders(matching: raw, relativeTo: base)
        guard let first = folders.first else { return nil }
        if folders.count == 1 { return first + "/" }
        let names = folders.map { ($0 as NSString).lastPathComponent }
        let common = names.dropFirst().reduce(names[0]) { $0.commonPrefix(with: $1, options: [.caseInsensitive, .diacriticInsensitive]) }
        let typed = expand(raw, relativeTo: base)
        let prefix = typed.hasSuffix("/") ? "" : (typed as NSString).lastPathComponent
        guard common.count > prefix.count else { return nil }
        return ((first as NSString).deletingLastPathComponent as NSString).appendingPathComponent(common)
    }

    /// The folders Finder shows inside a folder: no hidden ones and no packages such as apps.
    static func subfolders(of folder: String, limit: Int = 500) -> [String] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: folder, isDirectory: true), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        let folders = items.compactMap { url -> (path: String, name: String)? in
            guard var values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            if values.isSymbolicLink == true {
                guard let resolved = try? url.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys)) else { return nil }
                values = resolved
            }
            guard values.isDirectory == true, values.isPackage != true else { return nil }
            return (url.path, FileManager.default.displayName(atPath: url.path))
        }
        return folders
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .prefix(limit)
            .map(\.path)
    }
}

/// Paths typed into a bar, most recent first.
enum History {
    private static let key = "history"

    static var paths: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func add(_ path: String) {
        let list = [path] + paths.filter { $0 != path }
        UserDefaults.standard.set(Array(list.prefix(20)), forKey: key)
    }
}

enum Suggestions {
    /// Recent paths containing the typed text, then folders that complete it.
    /// With nothing typed yet, just the recent paths.
    static func list(for raw: String, current: String) -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = History.paths.filter { $0 != current && FileManager.default.fileExists(atPath: $0) }
        if text.isEmpty || text == current { return Array(recent.prefix(8)) }
        if WebAddress.explicitURL(from: text) != nil { return [] }
        let typed = PathResolver.expand(text, relativeTo: current)
        var seen: Set<String> = [typed]
        let candidates = recent.filter { $0.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.prefix(3)
            + PathResolver.folders(matching: text, relativeTo: current)
        return Array(candidates.filter { seen.insert($0).inserted }.prefix(8))
    }
}

// MARK: - Web addresses

/// Addresses that are not paths, opened in the browser (or whatever app handles them) like in Windows Explorer.
enum WebAddress {
    /// Bare domains count only with these endings, so a mistyped `notes.txt` is not sent to the web.
    private static let commonDomains = ["com", "org", "net", "eu", "cz", "sk", "de", "at", "io", "info"]

    /// `https://…`, `smb://…`, `mailto:…` and the like, plus Windows network paths (`\\server\share`).
    /// These always win over paths.
    static func explicitURL(from raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\\\\") {
            let parts = text.dropFirst(2).split(separator: "\\").map(String.init)
            guard let server = parts.first, !server.isEmpty else { return nil }
            return makeURL("smb://" + parts.joined(separator: "/"))
        }
        let schemeEnd = text.range(of: "://") ?? (text.lowercased().hasPrefix("mailto:") ? text.range(of: ":") : nil)
        guard let schemeEnd else { return nil }
        let scheme = text[..<schemeEnd.lowerBound]
        guard scheme.range(of: "^[A-Za-z][A-Za-z0-9+.-]*$", options: .regularExpression) != nil,
              scheme.lowercased() != "file"
        else { return nil }
        return makeURL(text)
    }

    /// `www.…` or a bare domain such as `seznam.cz`; used only when no such file or folder exists.
    static func looseURL(from raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let domains = commonDomains.joined(separator: "|")
        let isWeb = text.lowercased().hasPrefix("www.") && !text.contains(" ")
            || text.range(of: "^([a-z0-9-]+\\.)+(\(domains))(:[0-9]+)?(/\\S*)?$", options: [.regularExpression, .caseInsensitive]) != nil
        return isWeb ? makeURL("https://" + text) : nil
    }

    private static func makeURL(_ text: String) -> URL? {
        if let url = URL(string: text), url.scheme != nil { return url }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert("#")
        return text.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:))
    }
}

// MARK: - Folder actions

/// What the menus and the typed commands can do with a folder besides showing it.
enum FolderAction {
    case newWindow
    case terminal
    case editor
    case copyPath
}

/// Apps that open a folder: the terminal and VS Code. Typing `cmd` or `terminal` into the bar opens the
/// terminal there, like `cmd` typed into the address bar of Windows Explorer; `code` opens VS Code.
enum FolderApps {
    static func action(forCommand raw: String) -> FolderAction? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cmd", "terminal", "terminál": .terminal
        case "code": .editor
        default: nil
        }
    }

    /// `defaults write io.github.hartmannjanhighcat.finder-address-bar terminal com.googlecode.iterm2` picks another terminal.
    private static func bundleIDs(for action: FolderAction) -> [String] {
        switch action {
        case .terminal: [UserDefaults.standard.string(forKey: "terminal") ?? "", "com.apple.Terminal"]
        case .editor: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium"]
        case .newWindow, .copyPath: []
        }
    }

    static func app(for action: FolderAction) -> URL? {
        bundleIDs(for: action).lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    }

    /// False when the app is not installed.
    static func open(_ folder: String, with action: FolderAction) -> Bool {
        guard let app = app(for: action) else { return false }
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: folder, isDirectory: true)], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}

/// A menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, image: NSImage? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        self.image = image
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

@MainActor
enum FolderMenus {
    static func icon(_ path: String) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: path).copy() as? NSImage ?? NSImage()
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    /// Folders to go to, each with its icon; the one on the current path is ticked.
    static func list(_ paths: [String], current: String?, pick: @escaping (String) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for path in paths {
            let item = ActionMenuItem(FileManager.default.displayName(atPath: path), image: icon(path)) { pick(path) }
            if path == current { item.state = .on }
            menu.addItem(item)
        }
        if paths.isEmpty {
            let empty = menu.addItem(withTitle: L10n.text("No Subfolders", "Žádné podsložky"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
        }
        return menu
    }

    /// The right-click menu of a folder in the bar.
    static func actions(for path: String, perform: @escaping (FolderAction) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionMenuItem(L10n.text("Open in New Window", "Otevřít v novém okně")) { perform(.newWindow) })
        menu.addItem(ActionMenuItem(L10n.text("Open in Terminal", "Otevřít v terminálu")) { perform(.terminal) })
        if FolderApps.app(for: .editor) != nil {
            menu.addItem(ActionMenuItem(L10n.text("Open in VS Code", "Otevřít ve VS Code")) { perform(.editor) })
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L10n.text("Copy Path", "Kopírovat cestu")) { perform(.copyPath) })
        return menu
    }
}

// MARK: - The bar

private extension NSImage {
    static func roundedMask(radius: CGFloat) -> NSImage {
        let size = radius * 2 + 1
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

final class BarBackgroundView: NSView {
    private static let cornerRadius: CGFloat = 12
    var highlight: NSColor? { didSet { needsDisplay = true } }

    func materialView() -> NSView {
        autoresizingMask = [.width, .height]
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Self.cornerRadius
            glass.contentView = self
            return glass
        }
        #endif
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = .roundedMask(radius: Self.cornerRadius)
        effect.addSubview(self)
        return effect
    }

    override func draw(_ dirtyRect: NSRect) {
        // The panel floats over Finder and sometimes the desktop. Keep the path legible on either backdrop.
        let surface = bounds.insetBy(dx: 1, dy: 1)
        guard !surface.isEmpty else { return }
        let surfaceRadius = min(Self.cornerRadius - 1, surface.height / 2)
        NSColor.windowBackgroundColor.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: surface, xRadius: surfaceRadius, yRadius: surfaceRadius).fill()

        guard let highlight else { return }
        let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
        let radius = min(Self.cornerRadius - 1.5, inset.height / 2)
        let border = NSBezierPath(roundedRect: inset, xRadius: radius, yRadius: radius)
        border.lineWidth = 2
        highlight.setStroke()
        border.stroke()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            (window as? BarPanel)?.requestFocus()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { (window as? BarPanel)?.folderMenu() }
}

final class PathField: NSTextField {
    var onFocus: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if let panel = window as? BarPanel, panel.deferFocusIfNeeded() { return }
        (window as? BarPanel)?.prepareForEditing()
        super.mouseDown(with: event)
        // the first click selects the whole path, like Windows Explorer
        currentEditor()?.selectAll(nil)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }
}

/// One clickable folder name in the bar, or one of the › and … buttons that open a menu.
final class CrumbButton: NSView {
    /// Click: go to the folder.
    var onClick: (() -> Void)?
    /// ⌘-click or middle click.
    var onOpenInNewWindow: (() -> Void)?
    /// Mouse down, for the buttons that open a menu right away.
    var onPress: (() -> Void)?
    /// Right-click or ⌃-click.
    var contextMenu: (() -> NSMenu?)?
    /// Files dropped on the folder name go into this folder, like on Finder's own path bar.
    var dropFolder: String? {
        didSet {
            unregisterDraggedTypes()
            if dropFolder != nil { registerForDraggedTypes([.fileURL]) }
        }
    }
    /// The dropped files, and whether to copy them instead of moving.
    var onDrop: (([URL], Bool) -> Void)?

    private let label: NSTextField
    private let symbol = NSImageView()
    private let padding: CGFloat
    private var hovering = false { didSet { needsDisplay = true } }
    private var dropping = false { didSet { needsDisplay = true } }

    init(title: String, current: Bool = false, symbolName: String? = nil, accessibilityLabel: String? = nil) {
        label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: current ? .semibold : .regular)
        label.textColor = .labelColor
        label.lineBreakMode = current ? .byTruncatingMiddle : .byTruncatingTail
        label.usesSingleLineMode = true
        if let symbolName {
            symbol.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        }
        padding = symbol.image == nil ? 6 : 4
        super.init(frame: .zero)
        addSubview(label)
        label.isHidden = symbol.image != nil
        label.setAccessibilityElement(false)
        if symbol.image != nil {
            symbol.contentTintColor = .secondaryLabelColor
            symbol.imageScaling = .scaleNone
            symbol.setAccessibilityElement(false)
            addSubview(symbol)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel ?? title)
        toolTip = accessibilityLabel ?? title
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var fittingSize: NSSize {
        if let image = symbol.image {
            return NSSize(width: ceil(image.size.width) + 2 * padding, height: 22)
        }
        let size = label.fittingSize
        return NSSize(width: min(ceil(size.width), 220) + 2 * padding, height: 22)
    }

    override func layout() {
        super.layout()
        let labelHeight = min(label.fittingSize.height, bounds.height)
        label.frame = NSRect(
            x: padding, y: ((bounds.height - labelHeight) / 2).rounded(),
            width: max(bounds.width - 2 * padding, 0), height: labelHeight)
        symbol.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering || dropping else { return }
        (dropping ? NSColor.controlAccentColor.withAlphaComponent(0.24) : NSColor.labelColor.withAlphaComponent(0.08)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        guard let action = onPress ?? onClick else { return false }
        action()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            showContextMenu(for: event)
        } else if let onPress {
            // the menu runs until it closes; the button stays highlighted meanwhile
            hovering = true
            onPress()
            hovering = false
        }
    }

    override func mouseUp(with event: NSEvent) {
        hovering = false
        guard onPress == nil, !event.modifierFlags.contains(.control),
              bounds.contains(convert(event.locationInWindow, from: nil))
        else { return }
        if event.modifierFlags.contains(.command), let onOpenInNewWindow { onOpenInNewWindow() } else { onClick?() }
    }

    override func otherMouseDown(with event: NSEvent) {}

    override func otherMouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onOpenInNewWindow?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    private func showContextMenu(for event: NSEvent) {
        guard let menu = menu(for: event) ?? superview?.menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: Dropping files

    private var dragItems: [URL] = []
    private var dragStaysOnVolume = false

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragItems = droppableItems(sender)
        if let folder = dropFolder, let target = Self.volume(of: URL(fileURLWithPath: folder)) {
            dragStaysOnVolume = dragItems.allSatisfy { Self.volume(of: $0)?.isEqual(target) == true }
        } else {
            dragStaysOnVolume = false
        }
        let operation = operation(for: sender)
        dropping = operation != []
        return operation
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = operation(for: sender)
        dropping = operation != []
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropping = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropping = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropping = false
        let operation = operation(for: sender)
        guard operation != [], !dragItems.isEmpty else { return false }
        onDrop?(dragItems, operation == .copy)
        return true
    }

    /// Like Finder: ⌥ copies, ⌘ moves; otherwise items move within a disk and are copied to another one.
    private func operation(for info: NSDraggingInfo) -> NSDragOperation {
        guard !dragItems.isEmpty else { return [] }
        // AppKit narrows the mask to copy while ⌥ is held and to generic while ⌘ is held
        let mask = info.draggingSourceOperationMask
        let copy = mask == .copy || (mask != .generic && !dragStaysOnVolume)
        if copy { return mask.contains(.copy) ? .copy : [] }
        if mask.contains(.move) { return .move }
        return mask.contains(.generic) ? .generic : []
    }

    /// The dragged files that can go into the folder; none when the folder is one of them or inside one of them.
    private func droppableItems(_ info: NSDraggingInfo) -> [URL] {
        guard let folder = dropFolder, FileManager.default.isWritableFile(atPath: folder) else { return [] }
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let target = URL(fileURLWithPath: folder).standardizedFileURL.path
        let paths = urls.map(\.standardizedFileURL.path)
        if paths.contains(where: { target == $0 || target.hasPrefix($0 + "/") }) { return [] }
        // items already in the folder have nowhere to go
        return urls.filter { $0.standardizedFileURL.deletingLastPathComponent().path != target }
    }

    private static func volume(of url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }
}

/// The path as clickable folder names, like the address bar in Windows Explorer.
/// A click on empty space switches to typing; the › after a folder lists its subfolders.
final class BreadcrumbView: NSView {
    var onNavigate: ((String) -> Void)?
    var onEdit: (() -> Void)?
    var onAction: ((FolderAction, String) -> Void)?
    /// The right-click menu of a folder.
    var folderMenu: ((String) -> NSMenu?)?
    /// Files dropped on a folder name: the files, the folder, and whether to copy them.
    var onDrop: (([URL], String, Bool) -> Void)?

    private var segments: [(path: String, title: String)] = []
    private var buttons: [CrumbButton] = []
    /// The › after every folder, the current one included.
    private var separators: [CrumbButton] = []
    private let ellipsis = CrumbButton(
        title: "…", symbolName: "ellipsis",
        accessibilityLabel: L10n.text("Show parent folders", "Zobrazit nadřazené složky"))
    private var firstShown = 0

    var path = "" {
        didSet { if path != oldValue { rebuild() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        ellipsis.onPress = { [weak self] in self?.showHiddenFolders() }
        addSubview(ellipsis)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Folder by folder; an external disk starts at its own name, as in Finder's path bar.
    static func segments(of path: String) -> [(path: String, title: String)] {
        guard path.hasPrefix("/") else { return [] }
        let parts = (path as NSString).pathComponents
        var current = "/"
        var rest = parts.dropFirst()
        if parts.count >= 3, parts[1] == "Volumes" {
            current = "/Volumes/" + parts[2]
            rest = parts.dropFirst(3)
        }
        var result = [(path: current, title: FileManager.default.displayName(atPath: current))]
        for part in rest {
            current = (current as NSString).appendingPathComponent(part)
            result.append((path: current, title: FileManager.default.displayName(atPath: current)))
        }
        return result
    }

    private func rebuild() {
        buttons.forEach { $0.removeFromSuperview() }
        separators.forEach { $0.removeFromSuperview() }
        segments = Self.segments(of: path)
        buttons = segments.enumerated().map { index, segment in
            let button = CrumbButton(title: segment.title, current: index == segments.count - 1)
            button.onClick = { [weak self] in self?.onNavigate?(segment.path) }
            button.onOpenInNewWindow = { [weak self] in self?.onAction?(.newWindow, segment.path) }
            button.contextMenu = { [weak self] in self?.folderMenu?(segment.path) }
            button.dropFolder = segment.path
            button.onDrop = { [weak self] urls, copy in self?.onDrop?(urls, segment.path, copy) }
            addSubview(button)
            return button
        }
        separators = segments.indices.map { index in
            let folder = segments[index].path
            let next = index + 1 < segments.count ? segments[index + 1].path : nil
            let separator = CrumbButton(
                title: "›", symbolName: "chevron.right",
                accessibilityLabel: L10n.text("Subfolders of", "Podsložky složky") + " " + segments[index].title)
            separator.onPress = { [weak self, weak separator] in
                guard let self, let separator else { return }
                let menu = FolderMenus.list(PathResolver.subfolders(of: folder), current: next) { [weak self] in
                    self?.onNavigate?($0)
                }
                self.popUp(menu, under: separator)
            }
            addSubview(separator)
            return separator
        }
        needsLayout = true
    }

    /// The … stands for the leading folders that do not fit; its menu lists them, the nearest first.
    private func showHiddenFolders() {
        let hidden = segments[..<min(firstShown, segments.count)].reversed().map(\.path)
        let menu = FolderMenus.list(hidden, current: nil) { [weak self] in self?.onNavigate?($0) }
        popUp(menu, under: ellipsis)
    }

    private func popUp(_ menu: NSMenu, under view: NSView) {
        menu.popUp(positioning: nil, at: NSPoint(x: view.frame.minX, y: -2), in: self)
    }

    override func layout() {
        super.layout()
        ellipsis.isHidden = true
        buttons.forEach { $0.isHidden = true }
        separators.forEach { $0.isHidden = true }
        guard let last = buttons.indices.last else { return }

        let widths = buttons.map(\.fittingSize.width)
        let separatorWidth = separators[last].fittingSize.width
        let ellipsisWidth = ellipsis.fittingSize.width
        let currentMinimum = min(widths[last], 52)
        var requiredWidth = widths.reduce(0, +) + CGFloat(buttons.count) * separatorWidth
        var first = 0
        while first < last, requiredWidth > bounds.width {
            if first == 0 { requiredWidth += ellipsisWidth }
            requiredWidth -= widths[first] + separatorWidth
            first += 1
        }
        firstShown = first

        var x: CGFloat = 0
        func place(_ view: NSView, width: CGFloat) {
            guard width > 0 else { return }
            let height = min(view.fittingSize.height, bounds.height)
            view.frame = NSRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
            view.isHidden = false
            x += width
        }
        if first > 0, bounds.width >= ellipsisWidth + currentMinimum {
            place(ellipsis, width: ellipsisWidth)
        }
        for index in first..<last {
            place(buttons[index], width: widths[index])
            place(separators[index], width: separatorWidth)
        }
        let remaining = bounds.width - x
        let showSubfolders = remaining >= currentMinimum + separatorWidth
        place(buttons[last], width: min(widths[last], remaining - (showSubfolders ? separatorWidth : 0)))
        if showSubfolders {
            place(separators[last], width: separatorWidth)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is CrumbButton ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            onEdit?()
        }
    }

    /// Right-click on empty space: the menu of the folder the window shows.
    override func menu(for event: NSEvent) -> NSMenu? { path.isEmpty ? nil : folderMenu?(path) }
}

/// One line in the suggestion list.
final class SuggestionRow: NSView {
    var onPick: (() -> Void)?
    var isSelected = false {
        didSet {
            needsDisplay = true
            label.textColor = isSelected ? .selectedMenuItemTextColor : .labelColor
        }
    }
    private let label: NSTextField
    private let icon = NSImageView()
    private var hovering = false { didSet { needsDisplay = true } }

    init(path: String) {
        label = NSTextField(labelWithString: path)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingMiddle
        super.init(frame: .zero)
        icon.image = NSWorkspace.shared.icon(forFile: path)
        icon.imageScaling = .scaleProportionallyDown
        addSubview(icon)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 8, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
        let height = label.fittingSize.height
        label.frame = NSRect(x: 30, y: ((bounds.height - height) / 2).rounded(), width: bounds.width - 38, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected || hovering else { return }
        (isSelected ? NSColor.selectedContentBackgroundColor : NSColor.labelColor.withAlphaComponent(0.08)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
    }
}

/// The list under a bar while typing: recent paths and folders that complete the text.
final class SuggestionPanel: NSPanel {
    var onPick: ((String) -> Void)?
    private(set) var items: [String] = []
    private var rows: [SuggestionRow] = []
    private var selected: Int?
    private let effect = NSVisualEffectView()
    private static let rowHeight: CGFloat = 24

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        effect.material = .menu
        effect.state = .active
        effect.maskImage = .roundedMask(radius: 8)
        contentView = effect
    }

    override var canBecomeKey: Bool { false }

    var isShowing: Bool { isVisible && !items.isEmpty }

    func show(_ items: [String], under bar: NSRect) {
        self.items = items
        selected = nil
        guard !items.isEmpty else {
            orderOut(nil)
            return
        }
        let height = CGFloat(items.count) * Self.rowHeight + 8
        var frame = NSRect(x: bar.minX, y: bar.minY - height - 2, width: max(bar.width, 320), height: height)
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(bar) }), frame.minY < screen.visibleFrame.minY {
            frame.origin.y = bar.maxY + 2  // no room below the bar
        }
        rows.forEach { $0.removeFromSuperview() }
        rows = items.enumerated().map { index, path in
            let row = SuggestionRow(path: path)
            row.frame = NSRect(x: 4, y: height - 4 - CGFloat(index + 1) * Self.rowHeight, width: frame.width - 8, height: Self.rowHeight)
            row.onPick = { [weak self] in self?.onPick?(path) }
            effect.addSubview(row)
            return row
        }
        setFrame(frame, display: true)
        orderFront(nil)
        invalidateShadow()
    }

    func hide() {
        items = []
        selected = nil
        orderOut(nil)
    }

    /// Moves the highlight and returns the highlighted path.
    func moveSelection(by step: Int) -> String? {
        guard !items.isEmpty else { return nil }
        let next = selected.map { ($0 + step + items.count) % items.count } ?? (step > 0 ? 0 : items.count - 1)
        selected = next
        for (index, row) in rows.enumerated() { row.isSelected = index == next }
        return items[next]
    }

}

final class BarPanel: NSPanel, NSTextFieldDelegate, NSWindowDelegate {
    let finderWindowID: Int
    private(set) var path = ""
    var onSubmit: ((BarPanel, String) -> Void)?
    var onNavigate: ((BarPanel, String) -> Void)?
    /// Returns true when the Finder window has to come forward first and focus follows later.
    var onFocusRequest: ((BarPanel) -> Bool)?
    var onEditingEnded: (() -> Void)?
    var onAction: ((BarPanel, FolderAction, String) -> Void)?
    /// Files dropped on a folder name: the files, the folder, and whether to copy them.
    var onDrop: (([URL], String, Bool) -> Void)?

    private let background = BarBackgroundView()
    private let icon = NSImageView()
    private let field = PathField()
    private let crumbs = BreadcrumbView()
    private let suggestions = SuggestionPanel()

    init(finderWindowID: Int) {
        self.finderWindowID = finderWindowID
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 28),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .normal
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        delegate = self

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingMiddle
        field.usesSingleLineMode = true
        field.placeholderString = L10n.text("Type a path…", "Zadejte cestu…")
        field.setAccessibilityLabel(L10n.text("Folder path", "Cesta ke složce"))
        // otherwise AppKit focuses the field as soon as the panel shows and the path stops updating
        field.refusesFirstResponder = true
        field.delegate = self
        field.onFocus = { [weak self] in self?.background.highlight = .controlAccentColor }
        icon.imageScaling = .scaleProportionallyDown
        crumbs.onNavigate = { [weak self] path in
            guard let self else { return }
            self.onNavigate?(self, path)
        }
        crumbs.onEdit = { [weak self] in self?.requestFocus() }
        crumbs.onAction = { [weak self] action, path in
            guard let self else { return }
            self.onAction?(self, action, path)
        }
        crumbs.folderMenu = { [weak self] path in self?.folderMenu(for: path) }
        crumbs.onDrop = { [weak self] urls, folder, copy in self?.onDrop?(urls, folder, copy) }
        suggestions.onPick = { [weak self] path in
            guard let self else { return }
            self.suggestions.hide()
            self.onSubmit?(self, path)
        }

        contentView = background.materialView()
        background.frame = contentView?.bounds ?? .zero
        for view in [icon, field, crumbs] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            crumbs.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 2),
            crumbs.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -8),
            crumbs.topAnchor.constraint(equalTo: background.topAnchor),
            crumbs.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        showEditor(false)
    }

    /// Folder names to click while idle, the editable path while typing (or when there is no path).
    private func showEditor(_ editing: Bool) {
        let useField = editing || path.isEmpty
        field.isHidden = !useField
        crumbs.isHidden = useField
    }

    // The panel takes the keyboard only while typing; otherwise AppKit would hand it to another bar instead of Finder.
    private var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }

    override var canBecomeMain: Bool { false }

    func prepareForEditing() {
        showEditor(true)
        acceptsKey = true
        field.refusesFirstResponder = false
        makeKey()
    }

    var isEditing: Bool { field.currentEditor() != nil }

    func update(path newPath: String) {
        if newPath != path {
            path = newPath
            icon.image = newPath.isEmpty
                ? NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                : NSWorkspace.shared.icon(forFile: newPath)
        }
        if !isEditing, field.stringValue != path { field.stringValue = path }
        crumbs.path = newPath
        showEditor(isEditing)
    }

    func requestFocus() {
        if !deferFocusIfNeeded() { beginEditing() }
    }

    /// The right-click menu of a folder on the path, by default the one the window shows.
    func folderMenu(for folder: String? = nil) -> NSMenu? {
        let folder = folder ?? path
        guard !folder.isEmpty, !isEditing else { return nil }
        return FolderMenus.actions(for: folder) { [weak self] action in
            guard let self else { return }
            self.onAction?(self, action, folder)
        }
    }

    func deferFocusIfNeeded() -> Bool { onFocusRequest?(self) ?? false }

    func beginEditing() {
        prepareForEditing()
        makeFirstResponder(field)
    }

    func endEditing(revert: Bool) {
        suggestions.hide()
        if revert { field.stringValue = path }
        makeFirstResponder(nil)
        background.highlight = nil
        acceptsKey = false
        if isKeyWindow {
            // ordering out gives the keyboard back to Finder; the controller shows the bar again right away
            orderOut(nil)
            onEditingEnded?()
        }
    }

    func rejectInput() {
        NSSound.beep()
        background.highlight = .systemRed
        after(0.6) { [weak self] in
            guard let self, self.background.highlight == .systemRed else { return }
            self.background.highlight = self.isEditing ? .controlAccentColor : nil
        }
    }

    // There is no Edit menu, so clipboard shortcuts have to be forwarded by hand.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers {
            let action: Selector? = switch key {
            case "x": #selector(NSText.cut(_:))
            case "c": #selector(NSText.copy(_:))
            case "v": #selector(NSText.paste(_:))
            case "a": #selector(NSText.selectAll(_:))
            case "z": Selector(("undo:"))
            default: nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            suggestions.hide()
            onSubmit?(self, textView.string)
        case #selector(NSResponder.cancelOperation(_:)):
            // the first Esc closes the list, the next one gives up typing
            if suggestions.isShowing { suggestions.hide() } else { endEditing(revert: true) }
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            if !suggestions.isShowing { showSuggestions(for: textView.string) }
            if let picked = suggestions.moveSelection(by: selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1) {
                replaceText(of: textView, with: picked)
            }
        case #selector(NSResponder.insertTab(_:)):
            if let completed = PathResolver.complete(textView.string, relativeTo: path) {
                replaceText(of: textView, with: completed)
                showSuggestions(for: completed)
            } else {
                NSSound.beep()
            }
        case #selector(NSResponder.insertBacktab(_:)):
            break
        default:
            return false
        }
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        showSuggestions(for: field.currentEditor()?.string ?? field.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        field.refusesFirstResponder = true
        background.highlight = nil
        suggestions.hide()
        showEditor(false)
    }

    private func showSuggestions(for text: String) {
        suggestions.show(Suggestions.list(for: text, current: path), under: frame)
    }

    private func replaceText(of textView: NSTextView, with text: String) {
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
    }

    func windowDidResignKey(_ notification: Notification) {
        acceptsKey = false
        suggestions.hide()
        guard isEditing else { return }
        field.stringValue = path
        makeFirstResponder(nil)
    }
}

// MARK: - Keyboard shortcut

/// ⌘L and ⌃L jump into the bar of the front Finder window, like ⌘L in a browser or Ctrl+L in Windows Explorer.
/// They are registered only while Finder is the active app, so other apps keep their own shortcuts.
@MainActor
final class Shortcuts {
    var onPress: (() -> Void)?
    var onClose: (() -> Void)?
    private var hotKeys: [EventHotKeyRef] = []
    private var closeHotKey: EventHotKeyRef?
    private static weak var current: Shortcuts?
    private static let closeID: UInt32 = 3

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKey = EventHotKeyID()
            if let event {
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            }
            MainActor.assumeIsolated {
                if hotKey.id == Shortcuts.closeID { Shortcuts.current?.onClose?() } else { Shortcuts.current?.onPress?() }
            }
            return noErr
        }, 1, &spec, nil, nil)
        Shortcuts.current = self
    }

    /// ⌘W, taken over only for a front single-tab Finder window with a bar, so it leaves before Finder's animation.
    /// Finder handles ⌘W in tab groups, Quick Look, dialogs and Info windows.
    var closeEnabled = false {
        didSet {
            guard closeEnabled != oldValue else { return }
            if closeEnabled {
                let id = EventHotKeyID(signature: OSType(0x4650_4231), id: Self.closeID)
                RegisterEventHotKey(UInt32(kVK_ANSI_W), UInt32(cmdKey), id, GetApplicationEventTarget(), 0, &closeHotKey)
            } else if let closeHotKey {
                UnregisterEventHotKey(closeHotKey)
                self.closeHotKey = nil
            }
        }
    }

    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled {
                for (index, modifiers) in [cmdKey, controlKey].enumerated() {
                    var hotKey: EventHotKeyRef?
                    let id = EventHotKeyID(signature: OSType(0x4650_4231), id: UInt32(index + 1))  // "FPB1"
                    if RegisterEventHotKey(UInt32(kVK_ANSI_L), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &hotKey) == noErr,
                       let hotKey {
                        hotKeys.append(hotKey)
                    }
                }
            } else {
                hotKeys.forEach { UnregisterEventHotKey($0) }
                hotKeys.removeAll()
            }
        }
    }
}

// MARK: - Tracking Finder windows

@MainActor
final class Controller: NSObject {
    private let bridge = FinderBridge()
    private let shortcuts = Shortcuts()
    private var windows: [Int: FinderWindow] = [:]
    private var visibleFinderIDs = Set<Int>()
    private var recentFinderBounds: [Int: CGRect] = [:]
    private var tabGroups: [Set<Int>] = []
    private var bars: [Int: BarPanel] = [:]
    private var finderPID: pid_t?
    private var polling = false
    private var lastPoll = Date.distantPast
    private var frontQueryRunning = false
    /// Window transparency seen last time, to tell a closing window (fading out) from an opening one.
    private var lastAlpha: [Int: Double] = [:]
    private var closing = Set<Int>()
    /// Windows whose close or minimize the user has just asked for; their bars stay away meanwhile.
    private var leaving: [Int: Date] = [:]
    /// Finder windows on screen that Finder has not been asked about yet (new, or back from the Dock), and
    /// helper windows such as Info windows, which are never in the list; each one is asked about once.
    private var unknownSeen = Set<Int>()
    private var pollAgain = false
    /// Finder answers in the order it was asked. Every request gets a number, and a window remembers the number
    /// of the last navigation the bar started, so an answer asked for before that navigation cannot bring back
    /// the old folder for a moment.
    private var requestNumber = 0
    private var navigationNumber: [Int: Int] = [:]
    private var frontQueryPending = false
    private var lastInputCheck = Date()
    private var lastMove = Date.distantPast
    private var tickGeneration = 0

    private(set) var notAuthorized = false

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeApplicationChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            if event.type == .leftMouseDown { self?.noticeWindowButton(at: NSEvent.mouseLocation) }
            // a click changes window order, a mouse-up often changes the folder shown
            self?.kick()
        }
        shortcuts.onPress = { [weak self] in self?.focusFrontBar() }
        shortcuts.onClose = { [weak self] in self?.closeFrontWindow() }
        // a cheap check of its own, 30 times a second, so a new folder shows up right after the key press or click
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.finderIsFrontmost, self.userJustActed() else { return }
                self.refreshFrontSoon()
            }
        }
        tick()
        shortcuts.isEnabled = finderIsFrontmost
    }

    func refresh() { kick() }

    /// `defaults write io.github.hartmannjanhighcat.finder-address-bar debug -bool true` logs what the tracking does.
    private func debug(_ message: @autoclosure () -> String) {
        if UserDefaults.standard.bool(forKey: "debug") { NSLog("%@", "FinderPathBar: \(message())") }
    }

    @objc private func activeApplicationChanged() {
        poll()
        kick()
        shortcuts.isEnabled = finderIsFrontmost
    }

    /// Once Finder animates a window closing or minimizing, the window server holds back every change to our
    /// windows until the animation is over, so a bar left there would outlive its window by about half a second.
    /// The bar therefore goes as soon as the user asks for the window to go.
    private func hideBeforeClosing(_ id: Int) {
        leaving[id] = Date()
        bars[id]?.orderOut(nil)
    }

    /// A press on a Finder window's close or minimize button; the window goes when the button is released.
    private func noticeWindowButton(at location: NSPoint) {
        guard let finderPID else { return }
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let point = CGPoint(x: location.x, y: screenHeight - location.y)
        guard let window = onScreenWindows().first(where: { $0.layer == 0 && $0.bounds.contains(point) }),
              window.pid == finderPID, windows[window.id] != nil
        else { return }
        // the first two of the three buttons at the top left
        let x = point.x - window.bounds.minX, y = point.y - window.bounds.minY
        if (10...58).contains(x), (8...40).contains(y) { hideBeforeClosing(window.id) }
    }

    /// ⌘W: the bar goes first, then Finder closes the single-tab window as it would have.
    private func closeFrontWindow() {
        guard let front = frontFinderWindow(), windows[front.id] != nil else { return }
        hideBeforeClosing(front.id)
        bridge.close(windowID: front.id) { [weak self] _ in self?.kick() }
    }

    /// ⌘L / ⌃L: start typing in the bar of the front Finder window.
    private func focusFrontBar() {
        guard let front = frontFinderWindow() else {
            NSSound.beep()
            return
        }
        if let bar = bars[front.id], bar.isVisible {
            bar.beginEditing()
        } else if windows[front.id] == nil {
            // ⌘L can follow ⌘T before Finder has returned the new tab's properties.
            if unknownSeen.insert(front.id).inserted { poll() }
            after(0.15) { [weak self] in
                guard let self, self.finderIsFrontmost, self.frontFinderWindow()?.id == front.id else { return }
                if let bar = self.bars[front.id], bar.isVisible { bar.beginEditing() } else { NSSound.beep() }
            }
        } else {
            NSSound.beep()
        }
    }

    private var finderIsFrontmost: Bool {
        finderPID != nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == finderPID
    }

    private func kick() {
        lastMove = Date()
        tick()
    }

    private func tick() {
        let front = finderIsFrontmost
        if Date().timeIntervalSince(lastPoll) >= (front ? 1.5 : 3) { poll() }
        layout()
        let busy = (front && NSEvent.pressedMouseButtons != 0) || Date().timeIntervalSince(lastMove) < 0.6
        tickGeneration += 1
        let generation = tickGeneration
        after(busy ? 1.0 / 60 : (front ? 1.0 / 15 : 0.25)) { [weak self] in
            guard let self, self.tickGeneration == generation else { return }
            self.tick()
        }
    }

    /// A key press, click or scroll since the last check. Only the time of the last input is read,
    /// which needs no permission; nothing about what was typed.
    private func userJustActed() -> Bool {
        let types: [CGEventType] = [.keyDown, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel]
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        let sinceCheck = Date().timeIntervalSince(lastInputCheck)
        lastInputCheck = Date()
        return idle <= sinceCheck + 0.01
    }

    /// Navigation (⌘[, double-click, sidebar…) shows up in the front window; ask right away and twice more,
    /// in case the folder takes a moment to open.
    private func refreshFrontSoon() {
        refreshFront()
        after(0.15) { [weak self] in self?.refreshFront() }
        after(0.5) { [weak self] in self?.refreshFront() }
    }

    private func refreshFront() {
        guard !frontQueryRunning else {
            frontQueryPending = true
            return
        }
        frontQueryRunning = true
        let asked = nextRequestNumber()
        bridge.frontWindow { [weak self] result in
            guard let self else { return }
            self.frontQueryRunning = false
            if case .success(let front?) = result {
                if var window = self.windows[front.id] {
                    if window.path != front.path, self.navigationNumber[front.id, default: 0] < asked {
                        self.debug("front \(front.id): '\(window.path)' -> '\(front.path)'")
                        window.path = front.path
                        self.windows[front.id] = window
                        self.bars[front.id]?.update(path: front.path)
                    }
                } else if self.frontFinderWindow()?.id == front.id, self.unknownSeen.insert(front.id).inserted {
                    self.poll()
                }
            }
            if self.frontQueryPending {
                self.frontQueryPending = false
                self.refreshFront()
            }
        }
    }

    private func poll() {
        guard !polling else {
            pollAgain = true
            return
        }
        polling = true
        let started = Date()
        lastPoll = started
        finderPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
        let asked = nextRequestNumber()
        bridge.listWindows { [weak self] result in
            guard let self else { return }
            self.polling = false
            switch result {
            case .success(let list):
                self.notAuthorized = false
                self.apply(list, asked: asked)
            case .failure(.notAuthorized):
                if !self.notAuthorized { NSLog("FinderPathBar: not allowed to control Finder") }
                self.notAuthorized = true
                self.windows = [:]
            case .failure(.windowsChanged):
                after(0.1) { [weak self] in
                    guard let self, self.lastPoll == started else { return }
                    self.poll()
                }
            case .failure(let error):
                NSLog("%@", "FinderPathBar: listing windows failed: \(error)")
            }
            self.layout(refreshTabGroups: true)
            if self.pollAgain {
                self.pollAgain = false
                self.poll()
            }
        }
    }

    private func nextRequestNumber() -> Int {
        requestNumber += 1
        return requestNumber
    }

    private func apply(_ list: [FinderWindow], asked: Int) {
        var updated: [Int: FinderWindow] = [:]
        for var window in list where !window.collapsed {
            // asked before the bar's own navigation reached Finder: keep the folder the bar went to
            if navigationNumber[window.id, default: 0] > asked, let known = windows[window.id] {
                window.path = known.path
            }
            updated[window.id] = window
            if let old = windows[window.id], old.path != window.path { debug("path \(window.id): '\(old.path)' -> '\(window.path)'") }
        }
        for id in windows.keys where updated[id] == nil { debug("window \(id) missing from poll") }
        windows = updated
        navigationNumber = navigationNumber.filter { updated[$0.key] != nil }
    }

    private struct ScreenWindow {
        let id: Int
        let pid: pid_t
        let layer: Int
        let alpha: Double
        let bounds: CGRect
    }

    private static let raisedLevel = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1)
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// On-screen windows, front to back.
    private func onScreenWindows() -> [ScreenWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let alpha = info[kCGWindowAlpha as String] as? Double,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo)
            else { return nil }
            return ScreenWindow(id: id, pid: pid, layer: layer, alpha: alpha, bounds: bounds)
        }
    }

    private func frontFinderWindow() -> ScreenWindow? {
        guard let finderPID else { return nil }
        return onScreenWindows().first { $0.pid == finderPID && $0.layer == 0 && $0.alpha > 0.02 }
    }

    private func layout(refreshTabGroups: Bool = false) {
        let entries = finderPID == nil ? [] : onScreenWindows()
        let finderEntries = entries.enumerated().filter { $0.element.pid == finderPID && $0.element.layer == 0 }
        let visibleEntries = finderEntries.filter { $0.element.alpha > 0.02 }
        let visibleIDs = Set(visibleEntries.map { $0.element.id })
        let framesChanged = visibleEntries.contains { recentFinderBounds[$0.element.id] != $0.element.bounds }
        if refreshTabGroups || framesChanged || visibleIDs != visibleFinderIDs {
            visibleFinderIDs = visibleIDs
            recentFinderBounds = recentFinderBounds.filter { windows[$0.key] != nil }
            for (_, entry) in visibleEntries { recentFinderBounds[entry.id] = entry.bounds }
            tabGroups = FinderTabBar.groups(for: Array(windows.values), visibleIDs: visibleIDs, preserving: tabGroups,
                                           recentBounds: recentFinderBounds)
        }

        var shown = Set<Int>()
        var present = Set<Int>()
        var representedGroups = Set<Int>()
        var unrecognizedForegroundFrames: [CGRect] = []
        var positions: [(index: Int, window: FinderWindow, position: CGRect)] = []
        for (index, entry) in finderEntries {
            present.insert(entry.id)
            if windows[entry.id] == nil {
                if unknownSeen.insert(entry.id).inserted { poll() }
                // A new tab can be in front of the old one before Finder has returned its properties.
                if visibleIDs.contains(entry.id) { unrecognizedForegroundFrames.append(entry.bounds) }
            }
            // Fading from fully shown means the window is closing some other way (⌘⌥W, a script…).
            if entry.alpha >= 1 {
                closing.remove(entry.id)
            } else if let previous = lastAlpha[entry.id], entry.alpha < previous {
                closing.insert(entry.id)
            }
            lastAlpha[entry.id] = entry.alpha
            if let asked = leaving[entry.id], Date().timeIntervalSince(asked) > 1, NSEvent.pressedMouseButtons == 0 {
                leaving[entry.id] = nil  // still here: the press was dragged off the button
            }
            guard !closing.contains(entry.id), leaving[entry.id] == nil, visibleIDs.contains(entry.id),
                  let window = windows[entry.id], !unrecognizedForegroundFrames.contains(entry.bounds) else { continue }
            let group = tabGroups.firstIndex { $0.contains(entry.id) }
            if let group, !representedGroups.insert(group).inserted { continue }
            guard let position = barPosition(for: window, bounds: entry.bounds, hasSeveralTabs: group != nil,
                                             canPlaceOutside: { rect in
                !positions.contains { $0.position.intersects(rect) } && canPlaceOutside(rect, in: entries)
            }) else { continue }
            shown.insert(entry.id)
            positions.append((index, window, position))
        }
        lastAlpha = lastAlpha.filter { present.contains($0.key) }
        closing.formIntersection(present)
        leaving = leaving.filter { present.contains($0.key) }
        unknownSeen.formIntersection(present)
        // Retire outgoing tabs before ordering their replacements in.
        for (id, bar) in bars where !shown.contains(id) {
            if bar.isVisible { debug("hide bar of \(id), known=\(windows[id] != nil)") }
            bar.orderOut(nil)
            if windows[id] == nil { bars[id] = nil }
        }
        for (index, window, position) in positions {
            let entry = entries[index]
            let bar = bar(for: entry.id)
            let frame = appKitFrame(position)
            if !bar.isVisible || bar.frame != frame || bar.path != window.path {
                debug("layout bar \(entry.id) at y=\(position.minY - entry.bounds.minY) relative to window top")
            }
            bar.update(path: window.path)
            if bar.frame != frame {
                bar.setFrame(frame, display: true)
                lastMove = Date()
            }
            // an opening window fades in, and its bar with it
            let alpha = CGFloat(entry.alpha)
            if bar.alphaValue != alpha { bar.alphaValue = alpha }
            if entry.alpha < 1 { lastMove = Date() }  // follow the fade frame by frame

            // A click raises Finder above windows on the same level. Keep the bar one level up until
            // another window covers its spot, then keep it ordered relative to its own window.
            let covered = entries[..<index].contains {
                $0.layer == 0 && $0.pid != ownPID && $0.alpha > 0 && $0.bounds.intersects(position)
            }
            let level = covered ? NSWindow.Level.normal : Self.raisedLevel
            let levelChanged = bar.level != level
            if levelChanged { bar.level = level }
            if covered {
                if levelChanged || !bar.isVisible || !isAttached(bar, toEntryAt: index, in: entries) {
                    debug("reorder bar of \(entry.id), visible=\(bar.isVisible)")
                    bar.order(.above, relativeTo: entry.id)
                }
            } else if !bar.isVisible {
                bar.orderFront(nil)
            }
        }
        // Leave native tab closing to Finder. Intercept ⌘W only for a front single-tab window.
        shortcuts.closeEnabled = finderIsFrontmost && finderEntries.first.map { top in
            shown.contains(top.element.id) && !tabGroups.contains(where: { $0.contains(top.element.id) })
        } == true
    }

    /// The bar belongs right above its window; only Finder's helper windows (dialogs etc.) may sit in between.
    private func isAttached(_ bar: BarPanel, toEntryAt index: Int, in entries: [ScreenWindow]) -> Bool {
        for entry in entries[..<index].reversed() {
            if entry.id == bar.windowNumber { return true }
            if entry.pid != finderPID || windows[entry.id] != nil { return false }
        }
        return false
    }

    private func contentInset(for window: FinderWindow) -> CGFloat {
        window.toolbarVisible && window.sidebarWidth > 0 ? window.sidebarWidth + Prefs.metric("sidebarGap") : 0
    }

    private func canPlaceOutside(_ rect: CGRect, in entries: [ScreenWindow]) -> Bool {
        let frame = appKitFrame(rect)
        return NSScreen.screens.contains { $0.visibleFrame.contains(frame) } && !entries.contains {
            $0.layer == 0 && $0.pid != ownPID && $0.alpha > 0.02 && $0.bounds.intersects(rect)
        }
    }

    /// Where the bar goes, in window server coordinates (origin at the top left of the main screen).
    private func barPosition(for window: FinderWindow, bounds: CGRect, hasSeveralTabs: Bool,
                             canPlaceOutside: (CGRect) -> Bool) -> CGRect? {
        let left = contentInset(for: window)
        let width = bounds.width - left
        guard width >= 160, bounds.height >= 160 else { return nil }

        func rect(at y: CGFloat, height: CGFloat) -> CGRect {
            CGRect(x: bounds.minX + left, y: y, width: width, height: height).insetBy(dx: 5, dy: 2)
        }

        let offset = Prefs.offset
        let height = Prefs.metric("barHeight")
        if Prefs.placement == .top {
            let toolbarBottom = bounds.minY + Prefs.metric(window.toolbarVisible ? "toolbarHeight" : "titlebarHeight")
            if !hasSeveralTabs {
                return rect(at: toolbarBottom + offset, height: height)
            }

            // Use an unobstructed slot above the window first so no file content is covered.
            let above = rect(at: bounds.minY - height + min(0, offset), height: height)
            if canPlaceOutside(above) { return above }
            // At the display edge, keep the bar below Finder's native tabs and their add button.
            let tabsBottom = toolbarBottom + Prefs.metric("tabBarHeight")
            return rect(at: tabsBottom + max(0, offset), height: height)
        }

        let bottomHeight = Prefs.metric("pathBarHeight")
        let statusHeight = window.statusBarVisible ? Prefs.metric("statusBarHeight") : 0
        return rect(at: bounds.maxY - statusHeight - bottomHeight + offset, height: bottomHeight)
    }

    /// AppKit counts from the bottom of the main screen.
    private func appKitFrame(_ rect: CGRect) -> NSRect {
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: rect.minX, y: screenHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private func bar(for id: Int) -> BarPanel {
        if let bar = bars[id] { return bar }
        let bar = BarPanel(finderWindowID: id)
        bar.onSubmit = { [weak self] bar, text in self?.submit(text, from: bar) }
        bar.onNavigate = { [weak self] bar, path in self?.show(folder: path, in: bar) }
        bar.onEditingEnded = { [weak self] in self?.layout() }
        bar.onAction = { [weak self] _, action, path in self?.perform(action, on: path) }
        // after the drag has finished, so a question about replacing does not hold up Finder's drag
        bar.onDrop = { [weak self] urls, folder, copy in after(0) { self?.transfer(urls, to: folder, copy: copy) } }
        bar.onFocusRequest = { [weak self] bar in
            guard let self, !(self.finderIsFrontmost && self.frontFinderWindow()?.id == bar.finderWindowID) else { return false }
            self.bridge.raise(windowID: bar.finderWindowID) { [weak self, weak bar] ok in
                guard let self, ok else { return }
                self.kick()
                // Finder activates with a delay and would take the keyboard back from the bar
                after(0.15) { [weak self, weak bar] in
                    guard let self, let bar, self.finderIsFrontmost, bar.isVisible,
                          self.frontFinderWindow()?.id == bar.finderWindowID else { return }
                    bar.beginEditing()
                }
            }
            return true
        }
        bars[id] = bar
        return bar
    }

    private func submit(_ text: String, from bar: BarPanel) {
        if let url = WebAddress.explicitURL(from: text) {
            open(url, from: bar)
            return
        }
        guard let path = PathResolver.existingPath(from: text, relativeTo: bar.path) else {
            // `cmd`, `terminal`, `code`: only when nothing of that name is in the folder
            if let action = FolderApps.action(forCommand: text) {
                let folder = bar.path.isEmpty ? NSHomeDirectory() : bar.path
                if FolderApps.open(folder, with: action) { bar.endEditing(revert: true) } else { bar.rejectInput() }
            } else if let url = WebAddress.looseURL(from: text) {
                open(url, from: bar)
            } else {
                bar.rejectInput()
            }
            return
        }
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        History.add(path)
        // files, apps and document packages open in their app, like in Windows Explorer
        guard isDirectory.boolValue, !NSWorkspace.shared.isFilePackage(atPath: path) else {
            open(URL(fileURLWithPath: path), from: bar)
            return
        }
        show(folder: path, in: bar)
    }

    private func show(folder path: String, in bar: BarPanel) {
        bar.endEditing(revert: false)
        bar.update(path: path)
        // the bar redraws from this every frame, so it has to know the new folder too
        windows[bar.finderWindowID]?.path = path
        navigationNumber[bar.finderWindowID] = nextRequestNumber()
        bridge.show(folder: path, inWindow: bar.finderWindowID) { [weak self] ok in
            if !ok { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            self?.poll()
        }
    }

    private func open(_ url: URL, from bar: BarPanel) {
        bar.endEditing(revert: true)
        if !NSWorkspace.shared.open(url) { NSSound.beep() }
    }

    private func perform(_ action: FolderAction, on folder: String) {
        switch action {
        case .newWindow:
            bridge.openWindow(folder: folder) { [weak self] _ in self?.poll() }
        case .terminal, .editor:
            if !FolderApps.open(folder, with: action) { NSSound.beep() }
        case .copyPath:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(folder, forType: .string)
        }
    }

    /// Files dropped on a folder name. Finder does the work; items with a name already taken in the folder
    /// are replaced or skipped as the user chooses.
    private func transfer(_ urls: [URL], to folder: String, copy: Bool) {
        let manager = FileManager.default
        let paths = urls.map(\.path)
        let clashes = paths.filter { manager.fileExists(atPath: (folder as NSString).appendingPathComponent(($0 as NSString).lastPathComponent)) }
        var replacing = false
        var chosen = paths
        if !clashes.isEmpty {
            let folderName = manager.displayName(atPath: folder)
            let alert = NSAlert()
            if clashes.count == 1 {
                let name = manager.displayName(atPath: clashes[0])
                alert.messageText = L10n.text("“\(name)” already exists in “\(folderName)”", "„\(name)“ už ve složce „\(folderName)“ je")
                alert.informativeText = L10n.text("Do you want to replace it?", "Chcete ji nahradit?")
            } else {
                alert.messageText = L10n.text(
                    "“\(folderName)” already has items with the same names (\(clashes.count))",
                    "Ve složce „\(folderName)“ už jsou položky se stejnými názvy (\(clashes.count))")
                alert.informativeText = L10n.text("Do you want to replace them?", "Chcete je nahradit?")
            }
            alert.addButton(withTitle: L10n.text("Replace", "Nahradit"))
            let canSkip = clashes.count < paths.count
            if canSkip { alert.addButton(withTitle: L10n.text("Skip These", "Tyto přeskočit")) }
            alert.addButton(withTitle: L10n.text("Cancel", "Zrušit"))
            NSApp.activate(ignoringOtherApps: true)
            let answer = alert.runModal()
            giveFocusBackToFinder()
            switch answer {
            case .alertFirstButtonReturn: replacing = true
            case .alertSecondButtonReturn where canSkip: chosen = paths.filter { !clashes.contains($0) }
            default: return
            }
        }
        // a drop on the bar makes this app active, and Finder would lose the keyboard
        after(0.2) { [weak self] in self?.giveFocusBackToFinder() }
        guard !chosen.isEmpty else { return }
        bridge.transfer(chosen, to: folder, copy: copy, replacing: replacing) { [weak self] ok in
            if !ok { NSSound.beep() }
            self?.giveFocusBackToFinder()
            self?.poll()
        }
    }

    private func giveFocusBackToFinder() {
        guard NSApp.isActive, let finderPID else { return }
        NSRunningApplication(processIdentifier: finderPID)?.activate(options: [])
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = Controller()
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // a second copy (say, one in Applications and one in Downloads) would draw every bar twice
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        if copies.contains(where: { $0 != .current }) {
            NSApp.terminate(nil)
            return
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "local.finderpathbar").isEmpty {
            let alert = NSAlert()
            alert.messageText = L10n.text(
                "Quit the original Finder Address Bar first",
                "Nejprve ukončete původní Adresní řádek Finderu")
            alert.informativeText = L10n.text(
                "Both apps draw a bar in the same Finder windows and use the same keyboard shortcuts.",
                "Obě aplikace zobrazují řádek ve stejných oknech Finderu a používají stejné klávesové zkratky.")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        Prefs.registerDefaults()
        offerSetupIfNeeded()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "folder", accessibilityDescription: L10n.text("Finder Address Bar", "Adresní řádek Finderu"))
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        controller.start()
    }

    /// Asked once, on first launch, before macOS shows its own prompt about controlling Finder.
    private func offerSetupIfNeeded() {
        let defaults = UserDefaults.standard
        let askRow = !defaults.bool(forKey: "didOfferRowSetup") && !FinderTabBar.isShown
        let askLogin = !defaults.bool(forKey: "didOfferLoginItem") && SMAppService.mainApp.status != .enabled
        defaults.set(true, forKey: "didOfferRowSetup")
        defaults.set(true, forKey: "didOfferLoginItem")
        guard askRow || askLogin else { return }

        var explanation: [String] = []
        if askRow {
            explanation.append(L10n.text(
                "Finder can keep an empty row under its toolbar (its tab bar). The address bar then sits on that row and covers nothing.",
                "Finder umí pod panelem nástrojů držet prázdný řádek (řádek panelů). Adresní řádek pak leží na něm a nic nezakrývá."))
        }
        if askLogin {
            explanation.append(L10n.text(
                "Without starting at login, the bar disappears after a restart until you open the app again.",
                "Bez spouštění po přihlášení řádek po restartu zmizí, dokud aplikaci znovu neotevřete."))
        }

        let rowBox = NSButton(checkboxWithTitle: L10n.text("Reserve a row in Finder", "Vyhradit ve Finderu řádek"), target: nil, action: nil)
        let loginBox = NSButton(checkboxWithTitle: L10n.text("Start at login", "Spouštět po přihlášení"), target: nil, action: nil)
        rowBox.state = .on
        loginBox.state = .off
        let boxes = NSStackView(views: (askRow ? [rowBox] : []) + (askLogin ? [loginBox] : []))
        boxes.orientation = .vertical
        boxes.alignment = .leading
        boxes.setFrameSize(boxes.fittingSize)

        let alert = NSAlert()
        alert.messageText = L10n.text("Set up Finder Address Bar", "Nastavení adresního řádku Finderu")
        alert.informativeText = explanation.joined(separator: "\n\n")
        alert.accessoryView = boxes
        alert.addButton(withTitle: L10n.text("Continue", "Pokračovat"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()

        if askLogin, loginBox.state == .on {
            do { try SMAppService.mainApp.register() } catch { NSLog("FinderPathBar: could not add the login item: \(error)") }
        }
        if askRow, rowBox.state == .on {
            FinderTabBar.show()
            let done = NSAlert()
            done.messageText = L10n.text("New Finder windows now have the row", "Nová okna Finderu už řádek mají")
            done.informativeText = L10n.text(
                "In windows that are already open, choose View → Show Tab Bar.",
                "V oknech, která už jsou otevřená, zvolte Zobrazení → Zobrazit řádek panelů.")
            done.runModal()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if controller.notAuthorized {
            add(L10n.text("Not allowed to control Finder – open Settings…", "Chybí oprávnění ovládat Finder – otevřít Nastavení…"), #selector(openAutomationSettings), to: menu)
            menu.addItem(.separator())
        }
        let hint = menu.addItem(withTitle: L10n.text("Jump to the Address: ⌘L or ⌃L", "Skok do adresy: ⌘L nebo ⌃L"), action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(.separator())
        add(L10n.text("Below the Toolbar", "Pod panelem nástrojů"), #selector(placeTop), to: menu).state = Prefs.placement == .top ? .on : .off
        add(L10n.text("At the Bottom, over the Path Bar", "Dole místo řádku cesty"), #selector(placeBottom), to: menu).state = Prefs.placement == .bottom ? .on : .off
        menu.addItem(.separator())
        add(L10n.text("Move Up 1 pt", "Posunout o bod výš"), #selector(moveUp), to: menu)
        add(L10n.text("Move Down 1 pt", "Posunout o bod níž"), #selector(moveDown), to: menu)
        if Prefs.offset != 0 {
            add(L10n.text("Reset Offset", "Zrušit posun") + " (\(Int(Prefs.offset)))", #selector(resetOffset), to: menu)
        }
        menu.addItem(.separator())
        add(L10n.text("Launch at Login", "Spouštět po přihlášení"), #selector(toggleLoginItem), to: menu).state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        add(L10n.text("Quit", "Ukončit"), #selector(quit), to: menu)
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func placeTop() { Prefs.placement = .top; controller.refresh() }
    @objc private func placeBottom() { Prefs.placement = .bottom; controller.refresh() }
    @objc private func moveUp() { Prefs.offset -= 1; controller.refresh() }
    @objc private func moveDown() { Prefs.offset += 1; controller.refresh() }
    @objc private func resetOffset() { Prefs.offset = 0; controller.refresh() }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("FinderPathBar: could not change the login item: \(error)")
            NSSound.beep()
        }
    }

    @objc private func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

// The MultiCodex menu-bar item. Built by `multicodex menu`.
//
// macOS hands every codex:// link to one application. This app takes that
// role and passes each link to the account chosen in its menu. Profile
// commands and limit queries use the multicodex command it was built from.

import AppKit
import ServiceManagement

let codexBundleID = "com.openai.codex"
let scheme = "codex"

struct Profile {
    let name: String
    let running: Bool
    let ready: Bool
    var title: String { name == "default" ? "Default" : name }
}

func setLinkHandler(_ app: URL, then done: @escaping () -> Void = {}) {
    NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: scheme) { _ in done() }
}

// Codex takes codex: for itself each time it starts, and takes it back here
// when the menu is removed.
func releaseLinks(then done: @escaping () -> Void) {
    guard let codex = NSWorkspace.shared.urlForApplication(withBundleIdentifier: codexBundleID) else {
        return done()
    }
    setLinkHandler(codex, then: done)
}

// A native submenu takes over the item's click. Keep the existing action on
// the label and reserve only the trailing part of the row for the inspector.
final class ProfileRow: NSView {
    let profile: Profile
    let label: NSTextField
    let status: NSTextField
    let arrow = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Usage limits")!)
    var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }

    init(_ profile: Profile) {
        self.profile = profile
        label = NSTextField(labelWithString: profile.title)
        label.font = .menuFont(ofSize: 0)
        label.sizeToFit()
        status = NSTextField(labelWithString: profile.running ? "running" : profile.ready ? "" : "needs setup")
        status.font = .menuFont(ofSize: NSFont.smallSystemFontSize)
        status.sizeToFit()
        let width = 28 + label.frame.width + 5 + status.frame.width + 36
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: max(24, label.frame.height + 5)))
        autoresizingMask = [.width]
        label.setFrameOrigin(NSPoint(x: 26, y: floor((bounds.height - label.frame.height) / 2)))
        status.setFrameOrigin(NSPoint(x: label.frame.maxX + 5, y: label.frame.minY))
        arrow.frame = NSRect(x: width - 27, y: 0, width: 15, height: bounds.height)
        arrow.autoresizingMask = [.minXMargin]
        addSubview(label)
        addSubview(status)
        addSubview(arrow)
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(profile.title + " " + status.stringValue)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let selected = enclosingMenuItem?.isHighlighted == true || isHovered
        if selected {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        label.textColor = selected ? .selectedMenuItemTextColor : .labelColor
        status.textColor = selected ? .selectedMenuItemTextColor : .secondaryLabelColor
        arrow.contentTintColor = selected ? .selectedMenuItemTextColor : .secondaryLabelColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    func isArrow(_ point: NSPoint) -> Bool { point.x >= bounds.maxX - 32 }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // AppKit sends mouseUp after the user releases the menu-bar button,
        // including when they drag directly from the status icon.
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), !isArrow(point), let item = enclosingMenuItem,
              let menu = item.menu else { return }
        let index = menu.index(of: item)
        menu.cancelTracking()
        if index >= 0 { menu.performActionForItem(at: index) }
    }
}

// Read-only, so moving over the panel never steals focus from the tracking menu.
final class LimitsPanel: NSPanel {
    let text = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        contentView = background
        text.font = .menuFont(ofSize: NSFont.smallSystemFontSize)
        background.addSubview(text)
    }

    func show(_ message: String, beside row: ProfileRow) {
        guard let window = row.window, let visible = window.screen?.visibleFrame else { return }
        let title = NSAttributedString(string: row.profile.title + " · Limits\n\n",
                                       attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        let content = NSMutableAttributedString(attributedString: title)
        content.append(NSAttributedString(string: message, attributes: [.font: NSFont.menuFont(ofSize: 12)]))
        text.attributedStringValue = content
        let width: CGFloat = 306
        let height = min(visible.height, ceil(text.cell!.cellSize(forBounds:
            NSRect(x: 0, y: 0, width: width - 30, height: .greatestFiniteMagnitude)).height) + 24)
        let anchor = window.convertToScreen(row.convert(row.bounds, to: nil))
        let right = anchor.maxX + 8
        let x = right + width <= visible.maxX ? right : anchor.minX - width - 8
        let y = min(visible.maxY - height, max(visible.minY, anchor.maxY - height))
        setFrame(NSRect(x: max(x, visible.minX), y: y, width: width, height: height), display: true)
        text.frame = NSRect(x: 15, y: 12, width: width - 30, height: height - 24)
        if !isVisible { orderFrontRegardless() }
    }
}

final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let cli = Bundle.main.object(forInfoDictionaryKey: "MultiCodexCLI") as? String ?? ""
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var target = "default"
    var profiles: [Profile] = []
    var busy = 0 { didSet { showIcon() } }

    // MARK: multicodex

    func multicodex(_ arguments: [String]) -> (ok: Bool, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [cli] + arguments
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (false, "Could not run \(cli): \(error.localizedDescription)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus == 0, text)
    }

    // Runs commands in turn off the main thread and reports the first failure.
    func perform(_ commands: [[String]], failure: String, pause: TimeInterval = 0) {
        busy += 1
        DispatchQueue.global(qos: .userInitiated).async {
            var problem: String?
            for command in commands {
                let result = self.multicodex(command)
                if !result.ok { problem = result.output; break }
                Thread.sleep(forTimeInterval: pause)
            }
            DispatchQueue.main.async {
                self.busy -= 1
                if let problem { self.alert(failure, problem) }
            }
        }
    }

    func refresh() {
        var found: [Profile] = []
        for line in multicodex(["list", "--porcelain"]).output.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if fields.count == 2, fields[0] == "target" { target = fields[1] }
            if fields.count == 6, fields[0] == "profile" {
                found.append(Profile(name: fields[1], running: fields[4] == "running", ready: fields[5] == "ready"))
            }
        }
        profiles = found
    }

    // MARK: links

    var handlesLinks: Bool {
        guard let probe = URL(string: "\(scheme)://probe"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    func claimLinks() {
        if !handlesLinks { setLinkHandler(Bundle.main.bundleURL) }
    }

    @objc func received(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let link = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        refresh()
        var destination = target
        if destination == "ask" {
            guard let chosen = ask(link) else { return }
            destination = chosen
        }
        perform([["open", destination, link]], failure: "Could not open the link")
    }

    func ask(_ link: String) -> String? {
        let choices = profiles.filter(\.ready)
        let prompt = NSAlert()
        prompt.messageText = "Open this Codex link in…"
        prompt.informativeText = link.count > 120 ? link.prefix(120) + "…" : link
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        picker.addItems(withTitles: choices.map(\.title))
        if let running = choices.firstIndex(where: \.running) { picker.selectItem(at: running) }
        prompt.accessoryView = picker
        prompt.addButton(withTitle: "Open")
        prompt.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard prompt.runModal() == .alertFirstButtonReturn, picker.indexOfSelectedItem >= 0 else { return nil }
        return choices[picker.indexOfSelectedItem].name
    }

    // MARK: menu

    func showIcon() {
        let name = busy > 0 ? "ellipsis.circle" : "square.on.square"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "MultiCodex")
    }

    func header(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return .sectionHeader(title: title) }
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        return header
    }

    func entry(_ title: String, _ action: Selector, _ value: String? = nil) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = value
        return entry
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        claimLinks()
        menu.removeAllItems()

        menu.addItem(header("Links open in"))
        for profile in profiles {
            let choice = entry(profile.title, #selector(chooseTarget(_:)), profile.name)
            choice.state = target == profile.name ? .on : .off
            choice.isEnabled = profile.ready
            menu.addItem(choice)
        }
        let asking = entry("Ask each time", #selector(chooseTarget(_:)), "ask")
        asking.state = target == "ask" ? .on : .off
        menu.addItem(asking)

        menu.addItem(.separator())
        menu.addItem(header("Open"))
        for profile in profiles {
            let open = entry(profile.title, #selector(openProfile(_:)), profile.name)
            open.view = ProfileRow(profile)
            menu.addItem(open)
        }
        menu.addItem(entry("Open All", #selector(openAll), nil))
        menu.addItem(entry("New Account…", #selector(newProfile), nil))

        menu.addItem(.separator())
        let login = entry("Open at Login", #selector(toggleLogin), nil)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(entry("Quit MultiCodex Menu", #selector(quit), nil))
    }

    // NSMenu runs a nested tracking loop. Sample the pointer there too so
    // hovering works while dragging and across the gap to the panel.
    private let panel = LimitsPanel()
    private var tracking: Timer?
    private var activeRow: ProfileRow?
    private var cache: [String: (until: Date, message: Result<Limits, LimitsError>)] = [:]
    private var loading = Set<String>()
    private var nextUpdate = Date.distantPast

    func menuWillOpen(_ menu: NSMenu) {
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self, weak menu] _ in
            guard let menu else { return }
            self?.trackLimits(menu)
        }
        tracking = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    func menuDidClose(_ menu: NSMenu) {
        tracking?.invalidate()
        tracking = nil
        activeRow?.isHovered = false
        activeRow = nil
        panel.orderOut(nil)
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for entry in menu.items { entry.view?.needsDisplay = true }
    }

    private func trackLimits(_ menu: NSMenu) {
        let mouse = NSEvent.mouseLocation
        let now = Date()
        var hovered: ProfileRow?
        for entry in menu.items {
            guard let row = entry.view as? ProfileRow, let window = row.window else { continue }
            let point = row.convert(window.convertPoint(fromScreen: mouse), from: nil)
            if row.bounds.contains(point) { hovered = row; break }
        }
        // Check the rows first: the panel's gap can overlap the menu edge.
        if hovered == nil, panel.isVisible, panel.frame.insetBy(dx: -10, dy: 0).contains(mouse) {
            hovered = activeRow
        }
        if hovered !== activeRow {
            activeRow?.isHovered = false
            activeRow = hovered
            hovered?.isHovered = true
            panel.orderOut(nil)
            // Avoid starting Codex for every profile the pointer passes.
            nextUpdate = now.addingTimeInterval(0.3)
        } else if let row = hovered, now >= nextUpdate {
            showLimits(row)
        }
    }

    private func showLimits(_ row: ProfileRow) {
        let now = Date(), name = row.profile.name
        nextUpdate = now.addingTimeInterval(1)
        if let cached = cache[name], cached.until > now {
            switch cached.message {
            case .success(let limits): panel.show(limits.summary(at: now), beside: row)
            case .failure(let problem): panel.show(problem.rawValue, beside: row)
            }
            return
        }
        panel.show("Loading limits…", beside: row)
        guard loading.insert(name).inserted else { return }
        let client = LimitsClient(cli: cli)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try client.read(profile: name) }
                .mapError { $0 as? LimitsError ?? .unavailable }
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                self.loading.remove(name)
                let now = Date()
                var until = now.addingTimeInterval(10)
                if case .success(let limits) = result { until = limits.validUntil(from: now) }
                self.cache[name] = (until, result)
                // An earlier request can finish during a new hover delay.
                if self.panel.isVisible, self.activeRow?.profile.name == name {
                    self.nextUpdate = .distantPast
                }
            }
        }
    }

    @objc func chooseTarget(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let result = multicodex(["links", name])
        if !result.ok { alert("Could not change where links open", result.output) }
    }

    @objc func openProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let profile = profiles.first(where: { $0.name == name }) else { return }
        // An account whose app is missing is rebuilt first; its data is kept.
        let commands = profile.ready ? [["launch", name]] : [["sync", name], ["launch", name]]
        perform(commands, failure: "Could not open \(profile.title)")
    }

    @objc func openAll() {
        let stopped = profiles.filter { $0.ready && !$0.running }.map { ["launch", $0.name] }
        // Codex instances that start together race and most of them exit.
        perform(stopped, failure: "Could not open every account", pause: 5)
    }

    @objc func newProfile() {
        let prompt = NSAlert()
        prompt.messageText = "New Codex account"
        prompt.informativeText = "Name it with letters, digits, dots, dashes or underscores. It gets its own app, sign-in and chats."
        let name = NSTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        name.placeholderString = "personal"
        let official = NSButton(checkboxWithTitle: "Run on the official app (needed for Skydive)", target: nil, action: nil)
        official.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        fields.addSubview(name)
        fields.addSubview(official)
        prompt.accessoryView = fields
        prompt.addButton(withTitle: "Create")
        prompt.addButton(withTitle: "Cancel")
        prompt.window.initialFirstResponder = name
        NSApp.activate(ignoringOtherApps: true)
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let chosen = name.stringValue.trimmingCharacters(in: .whitespaces)
        guard !chosen.isEmpty else { return }
        let runtime = official.state == .on ? "official" : "own"
        perform([["create", chosen, "--runtime", runtime], ["launch", chosen]],
                failure: "Could not create \(chosen)")
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            alert("Could not change Open at Login", error.localizedDescription)
        }
    }

    @objc func quit() {
        releaseLinks { DispatchQueue.main.async { NSApp.terminate(nil) } }
    }

    func alert(_ title: String, _ detail: String) {
        let message = NSAlert()
        message.alertStyle = .warning
        message.messageText = title
        message.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        message.runModal()
    }

    // MARK: lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(received(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Without an Edit menu, Paste does nothing in the new-account field.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(editItem)

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        showIcon()

        claimLinks()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in self.claimLinks() }
    }

    @objc func appLaunched(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard let id = app?.bundleIdentifier, id != Bundle.main.bundleIdentifier,
              id == codexBundleID || id.hasPrefix("local.multicodex.") else { return }
        for delay in [3.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.claimLinks() }
        }
    }
}

@main
struct MenuApp {
    static func main() {
        if CommandLine.arguments.contains("--release") {
            let done = DispatchSemaphore(value: 0)
            releaseLinks { done.signal() }
            _ = done.wait(timeout: .now() + 5)
            exit(0)
        }

        let app = NSApplication.shared
        let controller = Controller()
        if CommandLine.arguments.contains("--print-menu") {
            // What the menu would show, for checking an install without clicking it.
            let menu = NSMenu()
            controller.menuNeedsUpdate(menu)
            for entry in menu.items { print(entry.isSeparatorItem ? "---" : (entry.state == .on ? "✓ " : "  ") + entry.title) }
            exit(0)
        }
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(controller) { app.run() }
    }
}

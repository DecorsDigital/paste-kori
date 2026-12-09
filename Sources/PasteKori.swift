import AppKit
import ApplicationServices
import Carbon

import ImageIO
import UniformTypeIdentifiers

final class ClipTableView: NSTableView {
    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter),
           selectedRow >= 0, let doubleAction {
            sendAction(doubleAction, to: target)
        } else {
            super.keyDown(with: event)
        }
    }
}

@MainActor
final class PasteKori: NSObject, NSApplicationDelegate, NSSearchFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private let pasteboard = NSPasteboard.general
    private var lastChange = 0
    private var library: Library?
    private var visible: [LibraryItem] = []
    private let pageSize = 150
    private var offset = 0
    private let previous = NSButton(title: "Previous", target: nil, action: nil)
    private let next = NSButton(title: "Next", target: nil, action: nil)
    private let imagePreview = NSImageView()
    private let imageTextButton = NSButton(title: "Image Text…", target: nil, action: nil)
    private let imageTextStatus = NSTextField(labelWithString: "")
    private let interactiveOCR = DispatchQueue(label: "PasteKori.InteractiveOCR", qos: .userInitiated)
    private var readingImageText = false
    private let previewArea = NSView()
    private let panel = NSView()
    private let divider = NSBox()
    private let footer = NSView()
    private let settings = NSPopUpButton(frame: .zero, pullsDown: true)
    private let header = NSStackView()
    private let headerRule = NSBox()
    private let footerRule = NSBox()
    private let listScroll = NSScrollView()
    private var showsPreview = false
    private let navigation = NSStackView()
    private let buttons = NSStackView()
    private let compactSize = NSSize(width: 315, height: 108)
    private let fullSize = NSSize(width: 680, height: 405)
    private let openButton = NSMenuItem(title: "Open", action: nil, keyEquivalent: "")
    private let exportButton = NSMenuItem(title: "Export…", action: nil, keyEquivalent: "")
    private let summary = NSTextField(labelWithString: "")
    private let worker = DispatchQueue(label: "PasteKori.Import", qos: .utility)
    private var isImporting = false
    private var searchWork: DispatchWorkItem?
    private var timer: Timer?
    private var screenshotTimer: Timer?
    private var screenshotEvents: DispatchSourceFileSystemObject?
    private var watchedFolder: URL?
    private var screenshotScanPending = false
    private let screenshots = DispatchQueue(label: "PasteKori.Screenshots", qos: .utility)
    private var screenshotMonitor = ScreenshotMonitor()
    private var scanningScreenshots = false
    private var screenshotError: String?
    private let screenshotPasteSettings = ScreenshotPasteSettings()
    private let previousScreenshotSettings = "PreviousScreenshotPasteSettings"
    private var changingScreenshotSettings = false
    private var screenshotFolder = UserDefaults.standard.url(forKey: "ScreenshotFolder")
        ?? ScreenshotMonitor.systemFolder()
    private var pasteTarget: NSRunningApplication?
    private var hotKey: EventHotKeyRef?
    private var hotKeyID: UInt32 = 0
    private var activeShortcut: HistoryShortcut?
    private var shortcutMonitor: Any?
    private let openMenu = NSMenuItem(title: "Open Paste Kori", action: nil, keyEquivalent: "")
    private let tagsMenu = NSMenuItem(title: "Edit Tags…", action: nil, keyEquivalent: "")
    private let plainTextMenu = NSMenuItem(title: "Paste as Plain Text", action: nil, keyEquivalent: "")
    private let imageTextMenu = NSMenuItem(title: "Copy Text from Image", action: nil, keyEquivalent: "")
    private let ocrQueue = DispatchQueue(label: "PasteKori.OCR", qos: .utility)
    private var indexingImages = false
    private var imageIndexRequested = false
    private var eventHandler: EventHandlerRef?
    private var status: NSStatusItem!
    private var window: NSWindow!
    private let search = NSSearchField()
    private let copyTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter
    }()
    private let listDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
    private let copyDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()
    private let table = ClipTableView()
    private let details = NSTextView()
    private let hint = NSTextField(labelWithString: "")
    private let copy = NSButton(title: "Copy", target: nil, action: nil)
    private let paste = NSButton(title: "Paste", target: nil, action: nil)
    private let pin = NSButton(title: "Pin", target: nil, action: nil)
    private let remove = NSButton(title: "Delete", target: nil, action: nil)
    private let storage = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Paste Kori", isDirectory: true)

    private func migratePreviousInstallation() throws {
        let files = FileManager.default
        let previousStorage = storage.deletingLastPathComponent()
            .appendingPathComponent("ClipShelf", isDirectory: true)
        if !files.fileExists(atPath: storage.path), files.fileExists(atPath: previousStorage.path) {
            try files.moveItem(at: previousStorage, to: storage)
        }

        let defaults = UserDefaults.standard
        let migrationKey = "RenamedPreferences"
        guard !defaults.bool(forKey: migrationKey) else { return }
        let previous = defaults.persistentDomain(forName: "local.clipshelf.app") ?? [:]
        for (old, new) in [
            ("ScreenshotFolder", "ScreenshotFolder"),
            ("PopupWindowLayout", "PopupWindowLayout"),
            ("NSWindow Frame ClipShelf.CompactWindow", "NSWindow Frame PasteKori.CompactWindow")
        ] where defaults.object(forKey: new) == nil {
            if let setting = previous[old] { defaults.set(setting, forKey: new) }
        }
        defaults.set(true, forKey: migrationKey)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try migratePreviousInstallation()
            screenshotFolder = UserDefaults.standard.url(forKey: "ScreenshotFolder")
                ?? ScreenshotMonitor.systemFolder()
            library = try Library(root: storage)
        } catch {
            hint.stringValue = "Library unavailable: " + error.localizedDescription
        }
        lastChange = pasteboard.changeCount
        buildWindow()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "clipboard", accessibilityDescription: "Paste Kori")
        let menu = NSMenu()
        openMenu.action = #selector(showHistory)
        openMenu.target = self
        menu.addItem(openMenu)
        menu.addItem(withTitle: "Keyboard Shortcut…", action: #selector(showShortcutEditor),
            keyEquivalent: "").target = self
        menu.addItem(withTitle: "Compact Window", action: #selector(showCompactWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Full Window", action: #selector(showFullWindow), keyEquivalent: "").target = self
        let folderMenu = menu.addItem(withTitle: "Choose Screenshot Folder…",
            action: #selector(chooseScreenshotFolder), keyEquivalent: "")
        folderMenu.target = self
        menu.addItem(withTitle: "Instant Screenshot Paste…", action: #selector(showScreenshotPasteSetup),
            keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Paste Kori", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        status.menu = menu

        let event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let install = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async {
                (NSApp.delegate as? PasteKori)?.showHistory()
            }
            return noErr
        }, 1, [event], nil, &eventHandler)
        if install == noErr {
            let saved = UserDefaults.standard.data(forKey: "HistoryShortcut")
                .flatMap { try? JSONDecoder().decode(HistoryShortcut.self, from: $0) }
            if !bindShortcut(saved ?? .standard) {
                if saved != nil { _ = bindShortcut(.standard) }
                hint.stringValue = "Saved shortcut is unavailable. Choose a new one in Keyboard Shortcut."
            }
        }
        scheduleImageIndex()
        if library != nil && hint.stringValue.isEmpty {
            let screenshotTarget = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "target")
            hint.stringValue = screenshotTarget == "clipboard"
                ? "Screenshots copy directly to the clipboard."
                : "Watching screenshots in " + screenshotFolder.lastPathComponent
        }
        let clipboardTimer = Timer(timeInterval: 0.075, target: self,
            selector: #selector(checkClipboard), userInfo: nil, repeats: true)
        RunLoop.main.add(clipboardTimer, forMode: .common)
        timer = clipboardTimer
        let screenshotTimer = Timer(timeInterval: 1, target: self,
            selector: #selector(checkScreenshots), userInfo: nil, repeats: true)
        RunLoop.main.add(screenshotTimer, forMode: .common)
        self.screenshotTimer = screenshotTimer
        DispatchQueue.main.async {
            if CommandLine.arguments.contains("--show-full") { self.showFullWindow() }
            else { self.showHistory() }
            let defaults = UserDefaults.standard
            if !self.screenshotPasteSettings.enabled && !defaults.bool(forKey: "OfferedInstantScreenshotPaste") {
                defaults.set(true, forKey: "OfferedInstantScreenshotPaste")
                self.showScreenshotPasteSetup()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showHistory()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        screenshotTimer?.invalidate()
        screenshotEvents?.cancel()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: compactSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Paste Kori"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(white: 0.125, alpha: 1)
        window.contentMinSize = NSSize(width: 250, height: 76)
        window.isMovable = true
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("PasteKori.CompactWindow")
        let layoutKey = "PopupWindowLayout"
        if !UserDefaults.standard.bool(forKey: layoutKey) {
            resizeWindow(to: compactSize)
            UserDefaults.standard.set(true, forKey: layoutKey)
        }

        search.placeholderString = "Search text or time (5:10 PM)"
        search.toolTip = "Find text, image text, tags, and dates. Example: yesterday 5:10 PM tag:work."
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.font = .systemFont(ofSize: 14)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clip"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = 21
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(copySelected)
        table.registerForDraggedTypes([.fileURL])
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false
        table.backgroundColor = .clear
        table.intercellSpacing = .zero

        let preview = NSScrollView()
        preview.documentView = details
        preview.hasVerticalScroller = true
        preview.drawsBackground = false
        details.drawsBackground = false
        details.isEditable = false
        details.isVerticallyResizable = true
        details.autoresizingMask = [.width]
        details.textContainer?.widthTracksTextView = true
        details.textContainerInset = NSSize(width: 12, height: 12)
        details.font = .systemFont(ofSize: 14)

        copy.target = self
        copy.action = #selector(copySelected)
        copy.keyEquivalent = "\r"
        paste.target = self
        paste.action = #selector(pasteSelected)
        pin.target = self
        pin.action = #selector(togglePin)
        remove.target = self
        remove.action = #selector(deleteSelected)
        openButton.target = self
        openButton.action = #selector(openSelected)
        exportButton.target = self
        exportButton.action = #selector(exportSelected)
        previous.target = self
        previous.action = #selector(previousPage)
        next.target = self
        next.action = #selector(nextPage)

        imagePreview.imageScaling = .scaleProportionallyUpOrDown
        imageTextButton.target = self
        imageTextButton.action = #selector(showImageText)
        imageTextButton.bezelStyle = .rounded
        imageTextStatus.font = .systemFont(ofSize: 11)
        imageTextStatus.textColor = .secondaryLabelColor
        imageTextStatus.lineBreakMode = .byTruncatingTail
        for view in [preview, imagePreview] {
            view.autoresizingMask = [.width, .height]
            previewArea.addSubview(view)
        }
        previewTextScroll = preview
        settings.bezelStyle = .rounded
        settings.addItem(withTitle: "")
        settings.item(at: 0)?.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Options")
        settings.setAccessibilityLabel("Paste Kori options")
        settings.menu?.autoenablesItems = false
        for (title, action) in [
            ("Import…", #selector(chooseImport)), ("Compact Window", #selector(showCompactWindow)),
            ("Full Window", #selector(showFullWindow)), ("Keyboard Shortcut…", #selector(showShortcutEditor)),
            ("Favorites", #selector(showFavorites)), ("Search Help…", #selector(showSearchHelp)),
            ("Instant Screenshot Paste…", #selector(showScreenshotPasteSetup)),
            ("Choose Screenshot Folder…", #selector(chooseScreenshotFolder))
        ] {
            settings.menu?.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        settings.menu?.addItem(.separator())
        for (item, action) in [
            (tagsMenu, #selector(editTags)), (plainTextMenu, #selector(pastePlainText)),
            (imageTextMenu, #selector(copyImageText))
        ] {
            item.target = self
            item.action = action
            settings.menu?.addItem(item)
        }
        settings.menu?.addItem(openButton)
        settings.menu?.addItem(exportButton)
        [search, settings].forEach { header.addArrangedSubview($0) }
        header.spacing = 10
        header.edgeInsets = NSEdgeInsets(top: 8, left: 9, bottom: 8, right: 9)
        settings.setContentHuggingPriority(.required, for: .horizontal)

        [copy, paste, pin, remove].forEach {
            $0.bezelStyle = .rounded
            buttons.addArrangedSubview($0)
        }
        buttons.spacing = 8
        [previous, next].forEach {
            $0.bezelStyle = .inline
            navigation.addArrangedSubview($0)
        }
        navigation.spacing = 4
        summary.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        hint.font = .systemFont(ofSize: 11)
        for label in [summary, hint] {
            label.lineBreakMode = .byTruncatingTail
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        hint.alignment = .right
        hint.setContentHuggingPriority(.defaultLow, for: .horizontal)
        [summary, navigation, hint].forEach { footer.addSubview($0) }

        for rule in [headerRule, divider, footerRule] { rule.boxType = .separator }
        let content = NSView()
        window.contentView = content
        for view in [header, headerRule, listScroll, divider, panel, footerRule, footer] {
            content.addSubview(view)
        }
        [previewArea, buttons, imageTextStatus, imageTextButton].forEach { panel.addSubview($0) }
        window.delegate = self
        updateWindowLayout()
        updateSelection()
    }

    func windowDidResize(_ notification: Notification) { updateWindowLayout() }

    private func updateWindowLayout() {
        guard let content = window.contentView else { return }
        let size = content.bounds.size
        let split = size.width >= 515 && size.height >= 240
        let expanded = showsPreview != split
        showsPreview = split

        let headerHeight: CGFloat = 40
        let footerHeight: CGFloat = split ? 29 : 0
        let body = NSRect(x: 0, y: footerHeight, width: size.width,
            height: max(0, size.height - headerHeight - footerHeight - 1))
        let listWidth = split ? floor(body.width * 0.47) : body.width
        header.frame = NSRect(x: 0, y: size.height - headerHeight, width: size.width, height: headerHeight)
        headerRule.frame = NSRect(x: 0, y: body.maxY, width: size.width, height: 1)
        listScroll.frame = NSRect(x: 0, y: body.minY, width: listWidth, height: body.height)
        panel.isHidden = !split
        divider.isHidden = !split
        footer.isHidden = !split
        footerRule.isHidden = !split
        if split {
            divider.frame = NSRect(x: listWidth, y: body.minY, width: 1, height: body.height)
            panel.frame = NSRect(x: listWidth + 1, y: body.minY, width: body.width - listWidth - 1, height: body.height)
            let buttonSize = buttons.fittingSize
            buttons.frame = NSRect(x: 14, y: 12, width: min(buttonSize.width, panel.bounds.width - 24),
                height: buttonSize.height)
            layoutPreviewArea()
            footer.frame = NSRect(x: 0, y: 0, width: size.width, height: footerHeight - 1)
            footerRule.frame = NSRect(x: 0, y: footerHeight - 1, width: size.width, height: 1)
            layoutFooter()
        }
        if expanded {
            let selection = selectedItem?.id
            table.rowHeight = split ? 52 : 22
            table.gridStyleMask = split ? [.solidHorizontalGridLineMask] : []
            table.gridColor = NSColor(white: 0.25, alpha: 1)
            refresh(selecting: selection)
        }
    }

    private func layoutPreviewArea() {
        guard showsPreview else { return }
        let isImage = selectedItem?.kind == "image"
        imageTextButton.isHidden = !isImage
        imageTextStatus.isHidden = !isImage
        let previewY = buttons.frame.maxY + 6
        let toolbarHeight: CGFloat = isImage ? 34 : 0
        previewArea.frame = NSRect(x: 10, y: previewY, width: panel.bounds.width - 20,
            height: max(0, panel.bounds.height - previewY - toolbarHeight))
        previewTextScroll.frame = previewArea.bounds
        imagePreview.frame = previewArea.bounds
        if isImage {
            let size = imageTextButton.fittingSize
            imageTextButton.frame = NSRect(x: panel.bounds.width - size.width - 10,
                y: panel.bounds.height - size.height - 6, width: size.width, height: size.height)
            imageTextStatus.frame = NSRect(x: 14, y: imageTextButton.frame.midY - 8,
                width: max(0, imageTextButton.frame.minX - 20), height: 16)
        }
    }

    private func layoutFooter() {
        let height = footer.bounds.height
        let summarySize = summary.intrinsicContentSize
        summary.frame = NSRect(x: 10, y: (height - summarySize.height) / 2,
            width: footer.bounds.width * 0.30, height: summarySize.height)
        let navigationSize = navigation.isHidden ? .zero : navigation.fittingSize
        navigation.frame = NSRect(x: summary.frame.maxX + 8, y: (height - navigationSize.height) / 2,
            width: navigationSize.width, height: navigationSize.height)
        let hintX = navigation.frame.maxX + 8
        let hintHeight = hint.intrinsicContentSize.height
        hint.frame = NSRect(x: hintX, y: (height - hintHeight) / 2,
            width: max(0, footer.bounds.width - hintX - 10), height: hintHeight)
    }

    private func resizeWindow(to size: NSSize) {
        let target = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var frame = NSRect(x: window.frame.minX, y: window.frame.maxY - target.height,
            width: target.width, height: target.height)
        if let screen = window.screen?.visibleFrame {
            frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
            frame.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        }
        window.setFrame(frame, display: true)
        if window.delegate != nil { updateWindowLayout() }
    }

    @objc private func showCompactWindow() {
        showHistory()
        resizeWindow(to: compactSize)
    }

    @objc private func showFullWindow() {
        showHistory()
        resizeWindow(to: fullSize)
    }

    @objc private func showHistory() {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            pasteTarget = frontmost
        }
        checkClipboard()
        checkScreenshots()
        search.stringValue = ""
        offset = 0
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        window.makeKey()
        window.makeFirstResponder(search)
    }

    @objc private func checkClipboard() { captureClipboard(refreshHistory: true) }

    private func captureClipboard(refreshHistory: Bool) {
        let change = pasteboard.changeCount
        guard change != lastChange else { return }
        lastChange = change
        let copiedAt = Date.now

        let ignoredTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"]
        guard !ignoredTypes.contains(where: { pasteboard.types?.contains(.init($0)) == true }),
              let library else { return }

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            importURLs(urls, copiedAt: copiedAt)
            return
        }
        let images: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "png"), (.tiff, "tiff"), (.init("public.jpeg"), "jpg"),
            (.init("public.heic"), "heic"), (.init("public.heif"), "heif"),
            (.init("org.webmproject.webp"), "webp"), (.init("public.avif"), "avif"),
            (.init("com.compuserve.gif"), "gif"), (.init("com.microsoft.bmp"), "bmp")
        ]
        do {
            for (type, suffix) in images {
                if let data = pasteboard.data(forType: type), !data.isEmpty {
                    guard pasteboard.changeCount == change else { return }
                    let root = storage
                    worker.async { [self] in
                        do {
                            try Library(root: root).addImage(data, extension: suffix, added: copiedAt)
                            DispatchQueue.main.async {
                                self.refresh(selecting: self.selectedItem?.id)
                                self.scheduleImageIndex()
                            }
                        } catch {
                            DispatchQueue.main.async { self.report(error) }
                        }
                    }
                    return
                }
            }
            guard let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL), !text.isEmpty,
                  pasteboard.changeCount == change else { return }
            try library.addText(text, added: copiedAt)
            if refreshHistory && !isImporting { refresh(selecting: selectedItem?.id) }
        } catch { report(error) }
    }

    @objc private func showScreenshotPasteSetup() {
        guard !changingScreenshotSettings, window.attachedSheet == nil else { return }
        if !window.isVisible || window.isMiniaturized { showHistory() }
        let alert = NSAlert()
        alert.messageText = "Instant Screenshot Paste"
        let enabled = screenshotPasteSettings.enabled
        let previous = UserDefaults.standard.dictionary(forKey: previousScreenshotSettings)
        if enabled {
            alert.informativeText = "Screenshots go directly to the clipboard. Take one with ⇧⌘4 and paste with ⌘V. Paste Kori saves a copy in its history."
            alert.addButton(withTitle: "Done")
            if previous != nil { alert.addButton(withTitle: "Restore Previous Settings") }
        } else {
            alert.informativeText = "Make macOS send screenshots straight to the clipboard and turn off the floating thumbnail. Use ⇧⌘4, then ⌘V. Paste Kori will keep the screenshots in its history."
            alert.addButton(withTitle: "Enable Instant Paste")
            alert.addButton(withTitle: "Later")
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if !enabled && response == .alertFirstButtonReturn {
                self.changeScreenshotPasteSettings(restoring: nil)
            } else if enabled && response == .alertSecondButtonReturn, let previous {
                self.changeScreenshotPasteSettings(restoring: previous)
            }
        }
    }

    private func changeScreenshotPasteSettings(restoring previous: [String: Any]?) {
        changingScreenshotSettings = true
        let settings = screenshotPasteSettings
        screenshots.async { [self] in
            do {
                let saved: [String: Any]?
                if let previous {
                    try settings.restore(previous)
                    saved = nil
                } else {
                    saved = try settings.enable()
                }
                DispatchQueue.main.async {
                    self.changingScreenshotSettings = false
                    UserDefaults.standard.set(saved, forKey: self.previousScreenshotSettings)
                    let result = NSAlert()
                    result.messageText = saved == nil ? "Screenshot settings restored" : "Instant Screenshot Paste is on"
                    result.informativeText = saved == nil
                        ? "macOS is using your previous screenshot preferences."
                        : "Press ⇧⌘4 to take a screenshot, then ⌘V to paste it."
                    self.hint.stringValue = result.messageText
                    result.beginSheetModal(for: self.window)
                }
            } catch {
                DispatchQueue.main.async {
                    self.changingScreenshotSettings = false
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t change screenshot settings"
                    alert.informativeText = "You can still capture directly to the clipboard with Control–Shift–Command–4. For the regular shortcut, open Shift–Command–5 → Options, select Clipboard, and turn off Show Floating Thumbnail."
                    alert.beginSheetModal(for: self.window)
                }
            }
        }
    }

    private func bindShortcut(_ shortcut: HistoryShortcut) -> Bool {
        guard eventHandler != nil else { return false }
        if activeShortcut == shortcut { return true }
        hotKeyID &+= 1
        var candidate: EventHotKeyRef?
        let result = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers,
            EventHotKeyID(signature: 0x43534C46, id: hotKeyID), GetApplicationEventTarget(), 0, &candidate)
        guard result == noErr, let candidate else { return false }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = candidate
        activeShortcut = shortcut
        openMenu.keyEquivalent = shortcut.key
        openMenu.keyEquivalentModifierMask = shortcut.eventModifiers
        return true
    }

    @objc private func showShortcutEditor() {
        if !window.isVisible || window.isMiniaturized { showHistory() }
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Open Paste Kori"
        alert.informativeText = "Press a letter or number with Command, Control, or Option. You can also hold Shift."
        let field = NSTextField(labelWithString: activeShortcut?.label ?? "No shortcut")
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        field.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        alert.accessoryView = field
        let save = alert.addButton(withTitle: "Save Shortcut")
        save.isEnabled = false
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use Default")
        var recorded: HistoryShortcut?
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak alert] event in
            guard let alert, event.window === alert.window,
                  let shortcut = HistoryShortcut(event: event) else { return event }
            recorded = shortcut
            field.stringValue = shortcut.label
            save.isEnabled = true
            return nil
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if let monitor = self.shortcutMonitor { NSEvent.removeMonitor(monitor) }
            self.shortcutMonitor = nil
            let desired = response == .alertThirdButtonReturn ? HistoryShortcut.standard : recorded
            guard response != .alertSecondButtonReturn, let desired else { return }
            if self.bindShortcut(desired) {
                UserDefaults.standard.set(try? JSONEncoder().encode(desired), forKey: "HistoryShortcut")
                self.hint.stringValue = "Open Paste Kori with " + desired.label
            } else {
                let failure = NSAlert()
                failure.messageText = "Shortcut unavailable"
                failure.informativeText = "That combination could not be registered. Your previous shortcut is still active if one was set."
                failure.beginSheetModal(for: self.window)
            }
        }
    }

    @objc private func showSearchHelp() {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Search Clipboard History"
        alert.informativeText = """
            Search copied text, filenames, or words in indexed images.

            today, yesterday, or 2026-12-08
            today 6 PM (the whole hour), 6:10 PM (a minute), or 5 PM–6 PM
            tag:work, tag:"Project Notes", or is:favorite

            Combine filters, for example yesterday tag:work invoice.
            """
        alert.beginSheetModal(for: window)
    }

    @objc private func showFavorites() {
        let filter = "is:favorite"
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if ClipSearch(query).favorites {
            search.stringValue = query.replacingOccurrences(of: #"(?i)(?:^|\s)is:(?:favorite|pinned)(?=\s|$)"#,
                with: "", options: .regularExpression)
        } else {
            search.stringValue = query.isEmpty ? filter : query + " " + filter
        }
        refreshSearch()
    }

    @objc private func editTags() {
        guard let selected = selectedItem, let library, window.attachedSheet == nil else { return }
        do {
            let alert = NSAlert()
            alert.messageText = "Edit Tags"
            alert.informativeText = "Separate multiple tags with commas. Clear the field to remove all tags."
            let field = NSTextField(string: try library.tags(for: selected).joined(separator: ", "))
            field.frame = NSRect(x: 0, y: 0, width: 275, height: 23)
            field.placeholderString = "Work, Project Notes"
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "Save Tags")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                do {
                    try library.setTags(field.stringValue.components(separatedBy: ","), for: selected)
                    self.refresh(selecting: selected.id)
                } catch { self.report(error) }
            }
        } catch { report(error) }
    }

    @objc private func copyImageText() {
        guard let item = selectedItem, item.kind == "image", let library else { return }
        do {
            if let text = try library.recognizedText(for: item), !text.isEmpty {
                copyRecognizedText(text)
            } else {
                showImageText()
            }
        } catch { report(error) }
    }

    @objc private func showImageText() {
        guard !readingImageText, window.attachedSheet == nil,
              let item = selectedItem, item.kind == "image", let library else { return }
        do {
            if let text = try library.recognizedText(for: item) {
                presentImageText(text, item: item)
            } else {
                recognizeImageText(item)
            }
        } catch { report(error) }
    }

    private func presentImageText(_ text: String, item: LibraryItem) {
        guard window.isVisible, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        if text.isEmpty {
            alert.messageText = "No text recognized"
            alert.informativeText = "Try a sharper screenshot with Bengali or English text."
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Close")
        } else {
            alert.messageText = "Text Recognized in Image"
            let view = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
            view.hasVerticalScroller = true
            view.borderType = .bezelBorder
            let textView = NSTextView(frame: view.contentView.bounds)
            textView.isEditable = false
            textView.autoresizingMask = [.width]
            textView.isVerticallyResizable = true
            textView.textContainer?.widthTracksTextView = true
            textView.textContainerInset = NSSize(width: 8, height: 7)
            textView.font = .systemFont(ofSize: 13)
            textView.string = text
            view.documentView = textView
            alert.accessoryView = view
            alert.addButton(withTitle: "Copy Text")
            alert.addButton(withTitle: "Close")
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            if text.isEmpty { self.recognizeImageText(item) }
            else { self.copyRecognizedText(text) }
        }
    }

    private func recognizeImageText(_ item: LibraryItem) {
        guard !readingImageText, let library else { return }
        readingImageText = true
        imageTextButton.isEnabled = false
        imageTextStatus.stringValue = "Reading text…"
        let url = library.location(item)
        let root = storage
        interactiveOCR.async { [weak self] in
            let result = Result {
                let text = try ImageText.recognize(at: url)
                try Library(root: root).updateRecognizedText(text, asset: item.asset)
                return text
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingImageText = false
                self.updateSelection()
                guard self.selectedItem?.id == item.id else { return }
                switch result {
                case .success(let text):
                    self.refresh(selecting: item.id)
                    self.presentImageText(text, item: item)
                case .failure(let error):
                    let alert = NSAlert(error: error)
                    if self.window.isVisible, self.window.attachedSheet == nil {
                        alert.beginSheetModal(for: self.window)
                    }
                }
            }
        }
    }

    private func copyRecognizedText(_ text: String) {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            report(CocoaError(.fileWriteUnknown))
            return
        }
        lastChange = pasteboard.changeCount
        hint.stringValue = "Image text copied. Press ⌘V to paste."
        dismissToPasteTarget()
    }

    private func scheduleImageIndex() {
        guard library != nil else { return }
        if indexingImages {
            imageIndexRequested = true
            return
        }
        indexingImages = true
        let root = storage
        let batchSize = 8
        ocrQueue.async { [weak self] in
            let result = Result {
                let database = try Library(root: root)
                let images = try database.imagesNeedingText(limit: batchSize)
                for image in images {
                    let text = try ImageText.recognize(at: image.url)
                    try database.saveRecognizedText(text, asset: image.asset)
                }
                return images.count
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.indexingImages = false
                let pending = self.imageIndexRequested
                self.imageIndexRequested = false
                switch result {
                case .success(let count):
                    if count > 0 && self.window.isVisible {
                        self.refresh(selecting: self.selectedItem?.id)
                    }
                    if count == batchSize || pending { self.scheduleImageIndex() }
                case .failure(let error):
                    if self.window.isVisible { self.report(error) }
                }
            }
        }
    }

    @objc private func chooseScreenshotFolder() {
        showHistory()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = screenshotFolder
        panel.prompt = "Watch Folder"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.screenshotFolder = url
            UserDefaults.standard.set(url, forKey: "ScreenshotFolder")
            self.screenshotError = nil
            self.hint.stringValue = "Watching screenshots in " + url.lastPathComponent
            self.checkScreenshots()
        }
    }

    @objc private func checkScreenshots() {
        guard library != nil else { return }
        if UserDefaults.standard.url(forKey: "ScreenshotFolder") == nil {
            screenshotFolder = ScreenshotMonitor.systemFolder()
        }
        updateScreenshotWatcher()
        guard !scanningScreenshots else {
            screenshotScanPending = true
            return
        }
        scanningScreenshots = true
        let folder = screenshotFolder
        let monitor = screenshotMonitor
        screenshots.async { [self] in
            var monitor = monitor
            var captures: [URL] = []
            var failure: String?
            do {
                try monitor.scan(folder: folder) { captures.append($0) }
            } catch {
                failure = "Screenshot capture: " + error.localizedDescription
            }
            let result = (monitor, captures, failure)
            DispatchQueue.main.async { [self] in
                screenshotMonitor = result.0
                scanningScreenshots = false
                defer {
                    if screenshotScanPending {
                        screenshotScanPending = false
                        checkScreenshots()
                    }
                }
                guard screenshotFolder == folder else { return }
                if let failure = result.2, screenshotError != failure {
                    screenshotError = failure
                    hint.stringValue = failure
                } else if result.2 == nil, screenshotError != nil {
                    screenshotError = nil
                    hint.stringValue = "Watching screenshots in " + folder.lastPathComponent
                }
                guard let latest = result.1.last else { return }
                captureClipboard(refreshHistory: false)
                if writeImage(latest) {
                    lastChange = pasteboard.changeCount
                    hint.stringValue = "Screenshot copied automatically. Press ⌘V to paste."
                } else {
                    hint.stringValue = "macOS could not copy the screenshot."
                }
                archiveScreenshots(result.1)
            }
        }
    }

    private func updateScreenshotWatcher() {
        guard watchedFolder != screenshotFolder || screenshotEvents == nil else { return }
        screenshotEvents?.cancel()
        screenshotEvents = nil
        let descriptor = Darwin.open(screenshotFolder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        watchedFolder = screenshotFolder
        let events = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        events.setEventHandler { [weak self] in
            guard let self, let source = self.screenshotEvents else { return }
            if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                self.screenshotEvents?.cancel()
                self.screenshotEvents = nil
            }
            self.checkScreenshots()
        }
        events.setCancelHandler { Darwin.close(descriptor) }
        screenshotEvents = events
        events.resume()
    }

    private func archiveScreenshots(_ urls: [URL]) {
        let detectedAt = Date.now
        let root = storage
        worker.async { [self] in
            do {
                let store = try Library(root: root)
                for url in urls { try store.importFile(url, copiedAt: detectedAt) }
                DispatchQueue.main.async {
                    self.refresh(selecting: self.selectedItem?.id)
                    self.scheduleImageIndex()
                }
            } catch {
                DispatchQueue.main.async { self.report(error) }
            }
        }
    }

    private func writeImage(_ url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url), image.isValid else { return false }
        let item = NSPasteboardItem()
        let types: [(String, NSPasteboard.PasteboardType)] = [
            ("png", .png), ("jpg", .init("public.jpeg")), ("jpeg", .init("public.jpeg")),
            ("tiff", .tiff), ("tif", .tiff), ("heic", .init("public.heic")), ("gif", .init("com.compuserve.gif"))
        ]
        if let type = types.first(where: { $0.0 == url.pathExtension.lowercased() })?.1,
           let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            item.setData(data, forType: type)
        }
        if !item.types.contains(.tiff), let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        guard !item.types.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    private var previewTextScroll: NSScrollView!
    private var selectedItem: LibraryItem? {
        visible.indices.contains(table.selectedRow) ? visible[table.selectedRow] : nil
    }

    private func refresh(selecting selected: String? = nil) {
        guard let library else { return }
        let query = search.stringValue
        do {
            var results = try library.page(query: query, offset: offset, limit: pageSize + 1)
            if results.isEmpty && offset > 0 {
                offset -= pageSize
                results = try library.page(query: query, offset: offset, limit: pageSize + 1)
            }
            visible = Array(results.prefix(pageSize))
            previous.isEnabled = offset > 0
            next.isEnabled = results.count > pageSize
            let (count, size) = try library.totals
            let capacity = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            let range = visible.isEmpty ? "0" : "\(offset + 1)–\(offset + visible.count)"
            summary.stringValue = "\(range) of \(count.formatted())  ·  \(capacity)"
            navigation.isHidden = offset == 0 && !next.isEnabled
            if showsPreview { layoutFooter() }
            table.reloadData()
            if !visible.isEmpty {
                let row = visible.firstIndex { $0.id == selected } ?? 0
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                table.scrollRowToVisible(row)
            }
            updateSelection()
        } catch { report(error) }
    }

    private func updateSelection() {
        let item = selectedItem
        copy.isEnabled = item != nil
        paste.isEnabled = item != nil
        pin.isEnabled = item != nil
        remove.isEnabled = item != nil
        tagsMenu.isEnabled = item != nil
        plainTextMenu.isEnabled = item?.kind == "text"
        imageTextMenu.isEnabled = item?.kind == "image"
        imageTextButton.isEnabled = !readingImageText
        layoutPreviewArea()
        openButton.isEnabled = item.map { $0.kind != "text" } ?? false
        exportButton.isEnabled = openButton.isEnabled
        pin.title = item?.pinned == true ? "Unpin" : "Pin"
        imagePreview.image = nil
        imagePreview.isHidden = true
        previewTextScroll.isHidden = false
        guard let item, let library else {
            details.string = search.stringValue.isEmpty
                ? "Copy something or use Import to add files and folders."
                : "No matching items."
            return
        }
        if item.kind == "text" {
            do {
                let body = try library.body(item)
                let keywords = Library.keywords(in: search.stringValue)
                let match = keywords.compactMap { body.range(of: $0, options: .caseInsensitive)?.lowerBound }.min()
                let start = match.map {
                    body.index($0, offsetBy: -180, limitedBy: body.startIndex) ?? body.startIndex
                } ?? body.startIndex
                let excerpt = body[start...].prefix(24_000)
                details.string = (start == body.startIndex ? "" : "…\n") + excerpt +
                    (excerpt.endIndex == body.endIndex ? "" : "\n…")
            }
            catch { report(error) }
            return
        }
        if item.kind == "image" {
            let text = try? library.recognizedText(for: item)
            if readingImageText || text == nil { imageTextStatus.stringValue = "Reading text…" }
            else { imageTextStatus.stringValue = text?.isEmpty == true ? "No text recognized" : "Text recognized" }
        }
        details.string = item.title + "\n" + ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
        if showsPreview, item.kind == "image",
           let source = CGImageSourceCreateWithURL(library.location(item) as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 1000
           ] as [CFString: Any] as CFDictionary) {
            imagePreview.image = NSImage(cgImage: image, size: .zero)
            imagePreview.isHidden = false
            previewTextScroll.isHidden = true
        }
    }

    private func refreshSearch() { offset = 0; refresh() }
    @objc private func previousPage() { offset = max(0, offset - pageSize); refresh() }
    @objc private func nextPage() { offset += pageSize; refresh() }

    func controlTextDidChange(_ notification: Notification) {
        searchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshSearch() }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !visible.isEmpty else { return true }
            let step = commandSelector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = min(max(table.selectedRow + step, 0), visible.count - 1)
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            copySelected()
            return true
        default:
            return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = visible[row]
        let hasTime = item.added.timeIntervalSince1970 > 0
        let label = NSTextField(labelWithString: (item.pinned ? "★  " : "") + item.title)
        label.font = .systemFont(ofSize: showsPreview ? 14 : 12, weight: showsPreview ? .medium : .regular)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let timestamp = NSTextField(labelWithString: hasTime
            ? (showsPreview ? listDate.string(from: item.added) : copyTime.string(from: item.added)) : "—")
        timestamp.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timestamp.textColor = .secondaryLabelColor
        timestamp.setContentCompressionResistancePriority(.required, for: .horizontal)
        let symbol = item.kind == "image" ? "photo" : (item.kind == "file" ? "doc" : "doc.plaintext")
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.kind.capitalized)
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: showsPreview ? 15 : 11, weight: .regular)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row: NSStackView
        if showsPreview {
            let text = NSStackView(views: [label, timestamp])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 3
            row = NSStackView(views: [icon, text])
        } else {
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row = NSStackView(views: [icon, label, timestamp])
        }
        row.alignment = .centerY
        row.spacing = showsPreview ? 11 : 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: showsPreview ? 13 : 8, bottom: 0, right: 10)
        let time = hasTime ? copyDate.string(from: item.added) : "Copy time unavailable"
        let tags = (try? library?.tags(for: item)) ?? []
        row.toolTip = tags.isEmpty ? time : time + "\nTags: " + tags.joined(separator: ", ")
        return row
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                   proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        guard library != nil, info.draggingPasteboard.types?.contains(.fileURL) == true else { return [] }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                   row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        importURLs(urls)
        return true
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }

    @objc private func pasteSelected() { pasteSelection(asPlainText: false) }

    @objc private func pastePlainText() { pasteSelection(asPlainText: true) }

    private func pasteSelection(asPlainText: Bool) {
        guard !asPlainText || selectedItem?.kind == "text" else { return }
        guard let target = pasteTarget, !target.isTerminated else {
            if asPlainText { _ = copySelectionToClipboard() }
            else { hint.stringValue = "Open Paste Kori from the app where you want to paste." }
            return
        }
        guard AXIsProcessTrusted() else {
            if asPlainText, copySelectionToClipboard() {
                dismissToPasteTarget()
                return
            }
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            hint.stringValue = "Allow Accessibility for Paste, or use Copy and ⌘V."
            return
        }
        guard copySelectionToClipboard() else { return }
        let version = pasteboard.changeCount
        dismissToPasteTarget()
        sendPaste(to: target, clipboardVersion: version, attempts: 15)
    }

    private func sendPaste(to target: NSRunningApplication, clipboardVersion: Int, attempts: Int) {
        guard attempts > 0, !target.isTerminated, pasteboard.changeCount == clipboardVersion else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [self] in
            guard !target.isTerminated, pasteboard.changeCount == clipboardVersion else { return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                sendPaste(to: target, clipboardVersion: clipboardVersion, attempts: attempts - 1)
                return
            }
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.postToPid(target.processIdentifier)
                up.postToPid(target.processIdentifier)
            }
        }
    }

    @objc private func copySelected() {
        if copySelectionToClipboard() { dismissToPasteTarget() }
    }

    private func dismissToPasteTarget() {
        window.orderOut(nil)
        NSApp.hide(nil)
        pasteTarget?.activate(options: [.activateIgnoringOtherApps])
    }

    private func copySelectionToClipboard() -> Bool {
        guard let item = selectedItem, let library else { return false }
        do {
            let copied: Bool
            if item.kind == "image" {
                copied = writeImage(library.location(item))
            } else {
                let writer: NSPasteboardWriting
                if item.kind == "text" {
                    writer = try library.body(item) as NSString
                } else {
                    writer = library.location(item) as NSURL
                }
                pasteboard.clearContents()
                copied = pasteboard.writeObjects([writer])
            }
            guard copied else { throw CocoaError(.fileWriteUnknown) }
            lastChange = pasteboard.changeCount
            hint.stringValue = "Copied. Press ⌘V in the app where you want to paste."
            return true
        } catch {
            report(error)
            return false
        }
    }

    @objc private func togglePin() {
        guard let item = selectedItem else { return }
        do { try library?.togglePin(item); refresh(selecting: item.id) }
        catch { report(error) }
    }

    @objc private func deleteSelected() {
        guard let item = selectedItem else { return }
        do { try library?.delete(item); refresh() }
        catch { refresh(); report(error) }
    }

    @objc private func openSelected() {
        guard let item = selectedItem, item.kind != "text", let library else { return }
        if !NSWorkspace.shared.open(library.location(item)) {
            hint.stringValue = "No app could open this item."
        }
    }

    @objc private func exportSelected() {
        guard let item = selectedItem, item.kind != "text", let library else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.title
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let source = library.location(item)
            let staging = url.deletingLastPathComponent().appendingPathComponent(".paste-kori-" + UUID().uuidString)
            do {
                defer { try? FileManager.default.removeItem(at: staging) }
                try FileManager.default.copyItem(at: source, to: staging)
                if FileManager.default.fileExists(atPath: url.path) {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: url)
                }
                self?.hint.stringValue = "Exported " + item.title
            } catch { self?.report(error) }
        }
    }

    @objc private func chooseImport() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Import"
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK { self?.importURLs(panel.urls) }
        }
    }

    private var pendingImports = 0

    private func importURLs(_ urls: [URL], copiedAt: Date? = nil) {
        pendingImports += 1
        isImporting = true
        hint.stringValue = "Importing files…"
        let root = storage
        worker.async { [self] in
            var imported = 0
            var failures = 0
            var firstError: Error?
            let files = FileManager.default
            do {
                let store = try Library(root: root)
                let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
                func isLibraryFile(_ url: URL) -> Bool {
                    let path = url.resolvingSymlinksInPath().standardizedFileURL.path
                    return path == rootPath || path.hasPrefix(rootPath + "/")
                }
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
                func record(_ error: Error) {
                    failures += 1
                    if firstError == nil { firstError = error }
                }
                func add(_ url: URL) {
                    do {
                        let info = try url.resourceValues(forKeys: keys)
                        if info.isRegularFile == true && info.isSymbolicLink != true {
                            try store.importFile(url, copiedAt: copiedAt)
                            imported += 1
                            if imported.isMultiple(of: 100) {
                                let count = imported
                                DispatchQueue.main.async { self.hint.stringValue = "Processed \(count.formatted()) files…" }
                            }
                        }
                    } catch { record(error) }
                }
                for url in urls where !isLibraryFile(url) {
                    do {
                        let info = try url.resourceValues(forKeys: keys)
                        if info.isDirectory == true && info.isSymbolicLink != true {
                            let entries = files.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                options: [.skipsHiddenFiles, .skipsPackageDescendants]) { _, error in
                                    record(error)
                                    return true
                                }
                            if let entries {
                                for case let entry as URL in entries {
                                    if isLibraryFile(entry) { entries.skipDescendants() }
                                    else { add(entry) }
                                }
                            } else { record(CocoaError(.fileReadUnknown)) }
                        } else { add(url) }
                    } catch { record(error) }
                }
            } catch {
                failures += 1
                firstError = error
            }
            let message = failures == 0
                ? "Processed \(imported.formatted()) files."
                : "Processed \(imported.formatted()) files. \(failures) failed. " + (firstError?.localizedDescription ?? "")
            DispatchQueue.main.async {
                self.pendingImports -= 1
                self.isImporting = self.pendingImports > 0
                self.hint.stringValue = message
                self.refresh(selecting: self.selectedItem?.id)
                self.scheduleImageIndex()
            }
        }
    }

    private func report(_ error: Error) { hint.stringValue = error.localizedDescription }
}

@main
enum PasteKoriMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = PasteKori()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

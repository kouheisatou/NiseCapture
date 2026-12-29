import AppKit
import Foundation
import Security

enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "jp.ikameshi.NiseCapture"
    private static let account = "product-key"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data,
            let secret = String(data: data, encoding: .utf8),
            !secret.isEmpty
        else { return nil }
        return secret
    }

    static func save(_ secret: String) {
        let data = Data(secret.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

extension DisplayMode {
    var label: String {
        switch self {
        case .both: return "上下画面"
        case .top: return "上画面"
        case .bottom: return "下画面"
        case .parallel: return "3D　平行法"
        case .cross: return "3D　交差法"
        case .anaglyph: return "3D　赤・シアン"
        case .bothParallel: return "3D　平行法 ＋ 下画面"
        case .bothAnaglyph: return "3D　赤・シアン ＋ 下画面"
        }
    }
    var needsEyes: Bool { ![.both, .top, .bottom].contains(self) }
    var needsLower: Bool { [.both, .bottom, .bothParallel, .bothAnaglyph].contains(self) }
}
final class VideoPane: NSView {
    let picture = CALayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        picture.contentsGravity = .resizeAspect
        picture.magnificationFilter = .nearest
        picture.minificationFilter = .linear
        layer?.addSublayer(picture)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = bounds
        CATransaction.commit()
    }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { window?.toggleFullScreen(self) } }
    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        CATransaction.commit()
    }
}
func label(_ str: String, _ size: CGFloat, _ bold: NSFont.Weight = .regular, _ color: NSColor = .labelColor)
    -> NSTextField
{
    let f = NSTextField(labelWithString: str)
    f.font = NSFont.systemFont(ofSize: size, weight: bold)
    f.textColor = color
    f.lineBreakMode = .byTruncatingTail
    return f
}

final class Viewer: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var win: NSWindow!
    let stage = VideoPane(frame: .zero), bar = NSView(), panel = NSView()
    let key = NSSecureTextField(), info = label("", 12, .regular, .secondaryLabelColor)
    let login = NSButton(), cancel = NSButton(), action = NSButton(), shot = NSButton(), folder = NSButton()
    let layouts = NSPopUpButton(frame: .zero, pullsDown: false)
    let status = label("", 12, .medium, .secondaryLabelColor), elapsed = label("", 13, .semibold)
    let pixels = label("", 12, .regular, .secondaryLabelColor)
    let connectItem = NSMenuItem(), formatItem = NSMenuItem(), recordItem = NSMenuItem(),
        photoItem = NSMenuItem(), clearKeyItem = NSMenuItem()
    var saveTo: URL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
        .appendingPathComponent("NiseCapture", isDirectory: true)
    var stereo = true, running = false, live = false, demo = false, recording = false, finalizing = false,
        exiting = false
    var selected: DisplayMode = .both
    var last: FrameView?
    var lastSaved: URL?
    var lastTick = 0.0
    var noteUntil = 0.0
    var keyCache = ""
    lazy var camera = Camera { [weak self] event in self?.receive(event) }
    func menuItem(
        _ menu: NSMenu, _ title: String, _ sel: Selector, _ key: String, _ item: NSMenuItem = NSMenuItem()
    ) {
        item.title = title
        item.action = sel
        item.target = self
        item.keyEquivalent = key
        menu.addItem(item)
    }
    func menus() {
        let main = NSMenu()
        func sub(_ name: String) -> NSMenu {
            let i = NSMenuItem()
            main.addItem(i)
            i.submenu = NSMenu(title: name)
            return i.submenu!
        }
        let file = sub("NiseCapture")
        file.addItem(
            withTitle: "NiseCapture について",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        file.addItem(.separator())
        file.addItem(withTitle: "非表示", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        file.addItem(withTitle: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let source = sub("キャプチャ")
        source.autoenablesItems = false
        menuItem(source, "接続を解除", #selector(disconnect), "d", connectItem)
        menuItem(source, "保存したキーを削除", #selector(clearSavedKey), "", clearKeyItem)
        menuItem(source, "3D入力を使用", #selector(toggleFormat), "", formatItem)
        formatItem.state = .on
        menuItem(source, "テスト映像", #selector(startDemo), "t")
        source.addItem(.separator())
        menuItem(source, "録画を開始", #selector(toggleRecord), "r", recordItem)
        menuItem(source, "スクリーンショットを保存", #selector(photo), "s", photoItem)
        menuItem(source, "保存先を選択…", #selector(chooseFolder), "")
        menuItem(source, "保存先を開く", #selector(openFolder), "o")
        let edit = sub("編集")
        edit.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "すべて選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = sub("ウインドウ")
        window.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(
            withTitle: "しまう", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let screen = window.addItem(
            withTitle: "フルスクリーン", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        screen.keyEquivalentModifierMask = [.command, .control]
        NSApp.mainMenu = main
    }
    func applicationDidFinishLaunching(_ note: Notification) {
        if let path = UserDefaults.standard.string(forKey: "recordFolder"), !path.isEmpty {
            saveTo = URL(fileURLWithPath: path, isDirectory: true)
        }
        signal(SIGPIPE, SIG_IGN)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        menus()
        let rect = NSRect(x: 0, y: 0, width: 640, height: 400)
        win = NSWindow(
            contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        win.isRestorable = false
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.title = "NiseCapture"
        win.titlebarAppearsTransparent = true
        win.minSize = NSSize(width: 554, height: 355)
        win.backgroundColor = NSColor(srgbRed: 0.106, green: 0.112, blue: 0.126, alpha: 1)
        win.collectionBehavior = [.fullScreenPrimary]
        let host = win.contentView!
        host.wantsLayer = true
        host.layer?.backgroundColor = win.backgroundColor!.cgColor
        func add(_ v: NSView, to p: NSView) {
            v.translatesAutoresizingMaskIntoConstraints = false
            p.addSubview(v)
        }
        for item in [stage, bar, panel] { add(item, to: host) }
        let logo = NSImageView()
        let symbol = NSImage(
            systemSymbolName: "rectangle.on.rectangle.angled", accessibilityDescription: "USB映像")
        logo.image = symbol?.withSymbolConfiguration(.init(pointSize: 27, weight: .medium))
        logo.contentTintColor = .systemTeal
        let title = label("旧3DS に接続", 24, .semibold)
        let guide = label("偽トロキャプチャのプロダクトキー", 13, .medium)
        let hint = label("キーはキーチェーンに保存されます。", 12, .regular, .secondaryLabelColor)
        key.placeholderString = "20文字・ハイフン可"
        key.controlSize = .large
        key.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        key.bezelStyle = .roundedBezel
        key.target = self
        key.action = #selector(connect)
        login.title = "接続"
        login.bezelStyle = .rounded
        login.controlSize = .large
        login.keyEquivalent = "\r"
        login.target = self
        login.action = #selector(connect)
        cancel.title = "中止"
        cancel.bezelStyle = .rounded
        cancel.controlSize = .large
        cancel.target = self
        cancel.action = #selector(disconnect)
        info.maximumNumberOfLines = 3
        info.cell?.wraps = true
        info.lineBreakMode = .byWordWrapping
        let row = NSStackView(views: [key, login, cancel])
        row.spacing = 8
        row.orientation = .horizontal
        row.alignment = .centerY
        let heading = NSStackView(views: [logo, title])
        heading.spacing = 12
        for item in [heading, guide, row, hint, info] as [NSView] { add(item, to: panel) }
        for (i, mode) in DisplayMode.allCases.enumerated() {
            layouts.addItem(withTitle: mode.label)
            layouts.item(at: i)?.tag = i
        }
        layouts.autoenablesItems = false
        layouts.target = self
        layouts.action = #selector(switchMode)
        layouts.controlSize = .large
        layouts.toolTip = "表示中のレイアウトで録画します"
        func tool(_ button: NSButton, _ name: String, _ tip: String, _ selector: Selector) {
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: tip)
            button.toolTip = tip
            button.bezelStyle = .accessoryBarAction
            button.target = self
            button.action = selector
            button.isBordered = false
            button.imageScaling = .scaleProportionallyUpOrDown
        }
        tool(shot, "camera", "画像を保存（⌘S）", #selector(photo))
        tool(folder, "folder", "保存先を開く（⌘O）", #selector(openFolder))
        action.bezelStyle = .rounded
        action.controlSize = .large
        action.action = #selector(toggleRecord)
        action.target = self
        action.imagePosition = .imageLeading
        action.toolTip = "録画を開始・停止（⌘R）"
        elapsed.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        for item in [layouts, action, shot, folder, status, elapsed, pixels] as [NSView] {
            add(item, to: bar)
        }
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: host.topAnchor),
            panel.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            heading.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            heading.bottomAnchor.constraint(equalTo: guide.topAnchor, constant: -27),
            row.widthAnchor.constraint(equalToConstant: 406),
            row.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: panel.centerYAnchor, constant: 6),
            guide.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 2),
            guide.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -9),
            key.widthAnchor.constraint(greaterThanOrEqualToConstant: 284),
            login.widthAnchor.constraint(equalToConstant: 90),
            hint.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 8),
            hint.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            info.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 16),
            info.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            info.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            stage.topAnchor.constraint(equalTo: host.topAnchor, constant: 6),
            stage.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            bar.topAnchor.constraint(equalTo: stage.bottomAnchor),
            bar.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 78),
            bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            layouts.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 15),
            layouts.topAnchor.constraint(equalTo: bar.topAnchor, constant: 10),
            layouts.widthAnchor.constraint(equalToConstant: 206),
            action.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -15),
            action.centerYAnchor.constraint(equalTo: layouts.centerYAnchor),
            action.widthAnchor.constraint(equalToConstant: 103),
            elapsed.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -16),
            elapsed.centerYAnchor.constraint(equalTo: layouts.centerYAnchor),
            folder.leadingAnchor.constraint(equalTo: shot.trailingAnchor, constant: 12),
            folder.centerYAnchor.constraint(equalTo: layouts.centerYAnchor),
            shot.leadingAnchor.constraint(equalTo: layouts.trailingAnchor, constant: 15),
            shot.centerYAnchor.constraint(equalTo: layouts.centerYAnchor),
            folder.widthAnchor.constraint(equalToConstant: 23),
            folder.heightAnchor.constraint(equalToConstant: 21),
            shot.widthAnchor.constraint(equalToConstant: 23),
            shot.heightAnchor.constraint(equalToConstant: 21),
            status.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 19),
            status.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -11),
            status.trailingAnchor.constraint(lessThanOrEqualTo: pixels.leadingAnchor, constant: -5),
            pixels.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -21),
            pixels.centerYAnchor.constraint(equalTo: status.centerYAnchor),
        ])
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        configure()
        if let saved = Keychain.load() {
            key.stringValue = saved
        }
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.makeFirstResponder(key)
    }
    func configure() {
        panel.isHidden = live
        stage.isHidden = !live
        bar.isHidden = !live
        key.isEnabled = !running
        login.isHidden = running
        login.isEnabled = !running && !finalizing
        cancel.isHidden = !running
        formatItem.isEnabled = !running
        clearKeyItem.isEnabled = !running
        connectItem.isEnabled = running
        let canRecord = live && !finalizing && last?.mode == selected
        layouts.isEnabled = live && !recording && !finalizing
        shot.isEnabled = live && last != nil
        photoItem.isEnabled = shot.isEnabled
        recordItem.isEnabled = canRecord || recording
        action.isEnabled = recordItem.isEnabled
        recordItem.title = recording ? "録画を停止" : "録画を開始"
        action.title = finalizing ? "保存中" : (recording ? " 停止" : " 録画")
        action.image =
            finalizing
            ? nil
            : NSImage(
                systemSymbolName: recording ? "stop.fill" : "circle.fill",
                accessibilityDescription: action.title)
        action.contentTintColor = recording ? .white : .systemRed
        action.bezelColor = recording ? .systemRed : nil
        elapsed.textColor = recording ? .systemRed : .secondaryLabelColor
        if !recording { elapsed.stringValue = "00:00" }
        for (i, m) in DisplayMode.allCases.enumerated() {
            layouts.item(at: i)?.isEnabled =
                (!m.needsLower || last?.lower == true) && (!m.needsEyes || (stereo || demo))
        }
        layouts.selectItem(at: DisplayMode.allCases.firstIndex(of: selected)!)
    }
    @objc func toggleFormat() {
        guard !running else { return }
        stereo.toggle()
        formatItem.state = stereo ? .on : .off
        if !stereo && selected.needsEyes { selected = .both }
        configure()
    }
    @objc func connect() {
        guard !running && !finalizing else { return }
        let raw = key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = raw.filter { !$0.isWhitespace && $0 != "-" }
        guard plain.utf8.count == 20,
            plain.utf8.allSatisfy({
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
            })
        else {
            info.stringValue = "キーは半角英数字20文字で入力してください。"
            return
        }
        let file = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/NiseUSB")
        guard FileManager.default.isExecutableFile(atPath: file.path) else {
            info.stringValue = "USBモジュールがありません。アプリ一式を開いてください。"
            return
        }
        keyCache = String(plain)
        key.stringValue = ""
        running = true
        demo = false
        live = false
        last = nil
        noteUntil = 0
        info.stringValue = "旧3DSの映像を待っています…"
        configure()
        camera.select(selected)
        camera.start(usb: file, secret: keyCache, stereo: stereo)
    }
    @objc func disconnect() {
        if running {
            info.stringValue = "切断しています…"
            camera.stop()
        }
    }
    @objc func clearSavedKey() {
        guard !running else { return }
        keyCache = ""
        key.stringValue = ""
        Keychain.delete()
        info.stringValue = "保存したキーを削除しました。"
    }
    @objc func startDemo() {
        guard !running && !finalizing else { return }
        demo = true
        running = true
        live = false
        last = nil
        noteUntil = 0
        info.stringValue = "テスト映像を準備しています…"
        configure()
        camera.select(selected)
        camera.demo()
    }
    func fitWindow() {
        guard !win.styleMask.contains(.fullScreen) else { return }
        let frame = win.frame
        let area = (win.screen ?? NSScreen.main)?.visibleFrame ?? frame
        let size: NSSize
        if !live {
            size = NSSize(width: 640, height: 400)
        } else {
            switch selected {
            case .both, .bothAnaglyph: size = NSSize(width: 610, height: 700)
            case .parallel, .cross: size = NSSize(width: 910, height: 357)
            case .bothParallel: size = NSSize(width: 900, height: 624)
            case .bottom: size = NSSize(width: 650, height: 564)
            default: size = NSSize(width: 800, height: 564)
            }
        }
        var dst = win.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        dst.size.width = min(dst.width, area.width)
        dst.size.height = min(dst.height, area.height)
        dst.origin.x = min(area.maxX - dst.width, max(area.minX, frame.midX - dst.width / 2))
        dst.origin.y = min(area.maxY - dst.height, max(area.minY, frame.midY - dst.height / 2))
        win.setFrame(dst.integral, display: true)
    }
    @objc func switchMode() {
        guard live, !recording, !finalizing, layouts.indexOfSelectedItem >= 0 else { return }
        selected = DisplayMode.allCases[layouts.indexOfSelectedItem]
        camera.select(selected)
        noteUntil = 0
        configure()
        fitWindow()
    }
    func message(_ s: String) {
        if live {
            status.stringValue = s
            noteUntil = clockNow() + 5
        } else {
            info.stringValue = s
        }
    }
    func folderURL() throws -> URL {
        let dir = saveTo
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }
    func fileURL(_ ext: String) throws -> URL {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stem = (demo ? "Test-" : "3DS-") + fmt.string(from: Date()) + "-" + selected.rawValue
        return try folderURL().appendingPathComponent(stem).appendingPathExtension(ext)
    }
    @objc func openFolder() {
        if let lastSaved {
            NSWorkspace.shared.activateFileViewerSelecting([lastSaved])
            return
        }
        do { NSWorkspace.shared.open(try folderURL()) } catch { message(error.localizedDescription) }
    }
    @objc func chooseFolder() {
        guard !recording && !finalizing else { return }
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "保存先にする"
        p.allowsMultipleSelection = false
        p.directoryURL = saveTo
        p.beginSheetModal(for: win) { [weak self] result in
            if result == .OK, let url = p.url {
                self?.saveTo = url
                self?.lastSaved = nil
                UserDefaults.standard.set(url.path, forKey: "recordFolder")
                self?.message("保存先　" + url.lastPathComponent)
            }
        }
    }
    @objc func toggleRecord() {
        guard live, !finalizing else { return }
        if recording {
            recording = false
            finalizing = true
            configure()
            camera.finish()
            return
        }
        guard last?.mode == selected else {
            message("このレイアウトに必要な映像を待っています。")
            return
        }
        do {
            let url = try fileURL("mp4")
            if let bytes = try? url.deletingLastPathComponent().resourceValues(forKeys: [
                .volumeAvailableCapacityKey
            ]).volumeAvailableCapacity, bytes < 128 * 1024 * 1024 {
                message("空き容量が不足しています。保存先を変更してください。")
                return
            }
            recording = true
            configure()
            camera.record(to: url)
        } catch { message(error.localizedDescription) }
    }
    func writePNG(_ image: CGImage, to url: URL) throws {
        guard let repr = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw Packet.Failure.io }
        try repr.write(to: url, options: .withoutOverwriting)
    }
    @objc func photo() {
        guard let image = last?.image else { return }
        do {
            let url = try fileURL("png")
            try writePNG(image, to: url)
            lastSaved = url
            message("保存　" + url.lastPathComponent)
        } catch { message(error.localizedDescription) }
    }
    func receive(_ event: CaptureEvent) {
        switch event {
        case .waiting(_):
            pixels.stringValue = ""
            noteUntil = 0
            status.stringValue = "電源オフまたはUSB切断を検知　再接続を待っています…"
        case .closed(let code):
            let didShow = live
            running = false
            live = false
            demo = false
            last = nil
            stage.show(nil)
            pixels.stringValue = ""
            status.stringValue = ""
            win.title = "NiseCapture"
            if !exiting {
                if code == 5 {
                    keyCache = ""
                    Keychain.delete()
                }
                key.stringValue = keyCache.isEmpty ? (Keychain.load() ?? "") : keyCache
                let messages = [
                    0: "", 2: "USBモジュールの起動に失敗しました。", 3: "旧3DSのUSBを1台だけ接続してください。",
                    4: "USBを開けません。ほかのキャプチャソフトを終了して、再接続してください。", 5: "キーを確認し、もう一度入力してください。",
                    6: "映像が届きません。本体の電源とUSBケーブルを確認してください。", 7: "USBの受信が途切れました。接続を確認してください。",
                    8: "USBモジュールを起動できません。",
                ]
                info.stringValue = messages[code] ?? "USBの応答が止まりました。再接続してください。"
                configure()
                if didShow { fitWindow() }
                win.makeFirstResponder(key)
            }
        case .saving:
            recording = false
            finalizing = true
            configure()
        case .writing(let b):
            recording = b
            finalizing = false
            configure()
        case .saved(let url):
            lastSaved = url
            recording = false
            finalizing = false
            configure()
            message("保存　" + url.lastPathComponent)
        case .failed(let text):
            recording = false
            finalizing = false
            configure()
            message(text)
            if text.count > 40 && !exiting {
                let alert = NSAlert()
                alert.messageText = "録画の保存を確認してください"
                alert.informativeText = text
                alert.beginSheetModal(for: win)
            }
        case .frame(let frame):
            let prev = last
            last = frame
            if !live {
                live = true
                if !demo && !keyCache.isEmpty { Keychain.save(keyCache) }
                win.title = demo ? "NiseCapture　·　テスト映像" : "NiseCapture　·　旧3DS"
                configure()
                fitWindow()
                win.makeFirstResponder(nil)
            }
            stage.show(frame.image)
            if prev?.mode != frame.mode || prev?.lower != frame.lower { configure() }
            if frame.count == 1 || clockNow() - lastTick > 0.25 {
                lastTick = clockNow()
                let eyes = frame.eyes ? (frame.different ? "左右入力" : "左右同像") : "2D入力"
                let sound = frame.hz > 0 ? (frame.signal ? "音声あり" : "音声無音") : "音声なし"
                if lastTick >= noteUntil {
                    status.stringValue =
                        frame.mode == selected
                        ? ((demo ? "テスト映像" : "USB") + "　·　" + eyes + "　·　" + sound)
                        : "右目の入力待ち　3Dスライダーとソフトを確認"
                }
                let size = String(frame.image.width) + " × " + String(frame.image.height)
                pixels.stringValue = size + (frame.fps > 0 ? String(format: "　%.1f fps", frame.fps) : "")
                if recording {
                    let t = Int(frame.seconds)
                    elapsed.stringValue = String(format: "%02d:%02d", t / 60, t % 60)
                }
            }
        }
    }
    var quitReady = false
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if quitReady { return true }
        NSApp.terminate(nil)
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitReady { return .terminateNow }
        if exiting { return .terminateCancel }
        exiting = true
        keyCache = ""
        key.stringValue = ""
        camera.stop { [weak self] in
            self?.quitReady = true
            NSApp.terminate(nil)
        }
        return .terminateCancel
    }
}
let application = NSApplication.shared
let viewer = Viewer()
application.setActivationPolicy(.regular)
application.delegate = viewer
application.run()

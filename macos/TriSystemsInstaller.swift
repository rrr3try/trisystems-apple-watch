import AppKit

private struct InstallerFiles: Sendable {
    let resources: URL
    let contents: URL
    let home: URL

    var script: URL { resources.appending(path: "scripts/install_trisystems_icloud.sh") }
    var support: URL { home.appending(path: "Library/Application Support/TriSystemsWorkoutRelay") }
    var page: URL { support.appending(path: "docs/trisystems_apple_watch.html") }
    var agent: URL { home.appending(path: "Library/LaunchAgents/local.trisystems.workout-relay.plist") }
    var worker: URL { support.appending(path: "TriSystemsWorkoutRelay") }

    var iCloudAvailable: Bool {
        var isDirectory: ObjCBool = false
        let drive = home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.fileExists(atPath: drive.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    var bundledWorker: URL { contents.appending(path: "Helpers/TriSystemsWorkoutRelay") }
    var bundledPage: URL { resources.appending(path: "docs/trisystems_apple_watch.html") }
    var bundledUserscript: URL { resources.appending(path: "scripts/trisystems_apple_watch.user.js") }

    var installedFilesMatch: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: worker.path)
            && fm.fileExists(atPath: agent.path)
            && fm.contentsEqual(atPath: bundledWorker.path, andPath: worker.path)
            && fm.contentsEqual(atPath: bundledPage.path, andPath: page.path)
            && fm.contentsEqual(
                atPath: bundledUserscript.path,
                andPath: support.appending(path: "scripts/trisystems_apple_watch.user.js").path
            )
    }

    var hasInstalledFiles: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: agent.path) || fm.fileExists(atPath: worker.path)
    }

    var bundleReady: Bool {
        let fm = FileManager.default
        return fm.isReadableFile(atPath: script.path)
            && fm.isExecutableFile(atPath: bundledWorker.path)
            && fm.isReadableFile(atPath: bundledPage.path)
            && fm.isReadableFile(atPath: bundledUserscript.path)
    }
}

private struct BackendResult: Sendable {
    let status: Int32
    let output: String
}

private func runBackend(_ action: String, files: InstallerFiles) -> BackendResult {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = [files.script.path, action]
    process.currentDirectoryURL = files.resources
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        return BackendResult(status: -1, output: error.localizedDescription)
    }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return BackendResult(
        status: process.terminationStatus,
        output: String(decoding: output.suffix(4096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

private struct RelayState: Equatable, Sendable {
    let loaded: Bool
    let hasFiles: Bool
    let matches: Bool
    let iCloudAvailable: Bool

    var current: Bool { loaded && matches }
    var canRemove: Bool { loaded || hasFiles }
}

private func checkRelay(_ files: InstallerFiles) -> RelayState {
    RelayState(
        loaded: runBackend("--status", files: files).status == 0,
        hasFiles: files.hasInstalledFiles,
        matches: files.installedFilesMatch,
        iCloudAvailable: files.iCloudAvailable
    )
}

private struct Browser {
    static let supported = [
        Browser(name: "Google Chrome", id: "com.google.Chrome"),
        Browser(name: "Firefox", id: "org.mozilla.firefox"),
    ]

    let name: String
    let id: String
}

@MainActor
private final class Installer: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let files = InstallerFiles(
        resources: Bundle.main.resourceURL ?? Bundle.main.bundleURL,
        contents: Bundle.main.bundleURL.appending(path: "Contents"),
        home: FileManager.default.homeDirectoryForCurrentUser
    )

    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 510, height: 302),
        styleMask: [.titled, .closable, .miniaturizable],
        backing: .buffered,
        defer: false
    )
    private let browserPicker = NSPopUpButton()
    private let primary = NSButton()
    private let remove = NSButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var state: RelayState?
    private var busy = false
    private var notice: String?
    private var checked = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menuBar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "TriSystems")
        appMenu.addItem(withTitle: "Завершить TriSystems", action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        menuBar.addItem(appItem)
        menuBar.setSubmenu(appMenu, for: appItem)
        NSApp.mainMenu = menuBar

        configureWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        refresh()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if checked && !busy { refresh() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !busy }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        busy ? .terminateCancel : .terminateNow
    }

    private func configureWindow() {
        window.title = "TriSystems для Apple Watch"
        window.delegate = self

        let title = NSTextField(labelWithString: "TriSystems для Apple Watch")
        title.font = .systemFont(ofSize: 23, weight: .semibold)
        let intro = NSTextField(wrappingLabelWithString:
            "Служба переносит тренировки из «Загрузок» в папку TriSystems на iCloud Drive."
        )
        intro.font = .systemFont(ofSize: 13)
        intro.textColor = .secondaryLabelColor

        let browserLabel = NSTextField(labelWithString: "Браузер")
        browserPicker.setAccessibilityLabel("Браузер для страницы закладки")
        browserPicker.target = self
        browserPicker.action = #selector(browserChanged)
        browserLabel.setAccessibilityServesAsTitleForUIElements([browserPicker])
        let browserRow = NSStackView(views: [browserLabel, browserPicker])
        browserRow.orientation = .horizontal
        browserRow.spacing = 10

        status.font = .systemFont(ofSize: 13, weight: .medium)
        hint.font = .systemFont(ofSize: 13)
        hint.textColor = .secondaryLabelColor

        primary.bezelStyle = .rounded
        primary.target = self
        primary.action = #selector(primaryClicked)
        primary.keyEquivalent = "\r"
        remove.title = "Удалить службу…"
        remove.bezelStyle = .rounded
        remove.target = self
        remove.action = #selector(removeClicked)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.widthAnchor.constraint(equalToConstant: 16).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let buttons = NSStackView(views: [remove, spinner, primary])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 9
        let buttonRow = NSView()
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.addSubview(buttons)

        let rows = NSStackView(views: [title, intro, browserRow, status, hint, buttonRow])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 8
        rows.setCustomSpacing(20, after: intro)
        rows.setCustomSpacing(16, after: browserRow)
        rows.setCustomSpacing(20, after: hint)
        rows.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { return }
        content.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            rows.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            rows.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            rows.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -22),
            intro.widthAnchor.constraint(equalTo: rows.widthAnchor),
            status.widthAnchor.constraint(equalTo: rows.widthAnchor),
            hint.widthAnchor.constraint(equalTo: rows.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: rows.widthAnchor),
            buttons.leadingAnchor.constraint(greaterThanOrEqualTo: buttonRow.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: buttonRow.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: buttonRow.topAnchor),
            buttons.bottomAnchor.constraint(equalTo: buttonRow.bottomAnchor),
        ])

        reloadBrowsers()
        updateControls()
        window.initialFirstResponder = browserPicker
    }

    private var selectedBrowserID: String? {
        browserPicker.selectedItem?.representedObject as? String
    }

    private var selectedBrowserURL: URL? {
        selectedBrowserID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    private func reloadBrowsers() {
        let previous = selectedBrowserID
        let workspace = NSWorkspace.shared
        let defaultURL = URL(string: "https://example.com").flatMap { workspace.urlForApplication(toOpen: $0) }
        let defaultID = defaultURL.flatMap { Bundle(url: $0)?.bundleIdentifier }
        let installed = Browser.supported.filter {
            workspace.urlForApplication(withBundleIdentifier: $0.id) != nil
        }

        browserPicker.removeAllItems()
        if installed.isEmpty {
            browserPicker.addItem(withTitle: "Chrome и Firefox не найдены")
            return
        }
        for browser in installed {
            browserPicker.addItem(withTitle: browser.name)
            browserPicker.lastItem?.representedObject = browser.id
        }
        if let choice = [previous, defaultID].compactMap({ $0 }).first(where: { id in
            installed.contains { $0.id == id }
        }), let index = installed.firstIndex(where: { $0.id == choice }) {
            browserPicker.selectItem(at: index)
        }
    }

    private func updateControls() {
        let current = state?.current == true
        let hasBrowser = selectedBrowserID != nil
        primary.title = current ? "Открыть страницу закладки" : "Установить и открыть закладку"
        primary.isEnabled = !busy && state != nil && files.bundleReady && hasBrowser
            && (current || state?.iCloudAvailable == true)
        remove.isEnabled = !busy && state?.canRemove == true
            && FileManager.default.isReadableFile(atPath: files.script.path)
        browserPicker.isEnabled = !busy && hasBrowser
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        if let notice {
            status.stringValue = notice
        } else if let state {
            if state.current {
                status.stringValue = "Служба установлена."
            } else if state.canRemove {
                status.stringValue = "Службу нужно обновить или запустить."
            } else {
                status.stringValue = "Служба ещё не установлена."
            }
        } else {
            status.stringValue = "Проверяем службу…"
        }

        if !files.bundleReady {
            hint.stringValue = "В приложении отсутствуют файлы установки."
        } else if !hasBrowser && state?.iCloudAvailable == false {
            hint.stringValue = "Установите Chrome или Firefox и включите iCloud Drive."
        } else if !hasBrowser {
            hint.stringValue = "Установите Google Chrome или Firefox."
        } else if state?.iCloudAvailable == false {
            hint.stringValue = "Включите iCloud Drive в Системных настройках → Аккаунт Apple → iCloud."
        } else {
            hint.stringValue = "На открывшейся странице перетащите ссылку на панель закладок."
        }
    }

    @objc private func browserChanged() {
        updateControls()
    }

    private func refresh() {
        reloadBrowsers()
        busy = true
        updateControls()
        let paths = files
        Task {
            let latest = await Task.detached { checkRelay(paths) }.value
            if state != latest { notice = nil }
            state = latest
            busy = false
            checked = true
            updateControls()
        }
    }

    @objc private func primaryClicked() {
        guard !busy, let browser = selectedBrowserURL else {
            reloadBrowsers()
            updateControls()
            return
        }

        let paths = files
        let wasCurrent = state?.current == true
        busy = true
        notice = wasCurrent ? "Открываем страницу закладки…" : "Устанавливаем службу…"
        updateControls()

        Task {
            let latest = await Task.detached { checkRelay(paths) }.value
            state = latest
            if !latest.current {
                guard latest.iCloudAvailable else {
                    finish("Для установки нужен iCloud Drive.")
                    return
                }
                notice = "Устанавливаем службу…"
                updateControls()
                let (result, verified) = await Task.detached {
                    let result = runBackend("--install", files: paths)
                    return (result, checkRelay(paths))
                }.value
                state = verified
                guard result.status == 0 && verified.current else {
                    let message = "Не удалось установить службу."
                    finish(message)
                    showError(message, detail: result.status == 0
                        ? "Не удалось подтвердить загрузку службы и проверить установленные файлы."
                        : result.output)
                    return
                }
            }

            notice = "Открываем страницу закладки…"
            updateControls()
            let configuration = NSWorkspace.OpenConfiguration()
            do {
                _ = try await NSWorkspace.shared.open([paths.page], withApplicationAt: browser,
                                                       configuration: configuration)
                finish("Страница закладки открыта.")
            } catch {
                let message = "Не удалось открыть страницу закладки."
                finish(message)
                showError(message, detail: error.localizedDescription)
            }
        }
    }

    @objc private func removeClicked() {
        guard !busy else { return }
        let alert = NSAlert()
        alert.messageText = "Удалить службу TriSystems?"
        alert.informativeText = "Новые тренировки перестанут автоматически переноситься в iCloud Drive. Скачанные и перенесённые тренировки сохранятся."
        alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
        let confirm = alert.addButton(withTitle: "Удалить службу")
        confirm.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.uninstall() }
        }
    }

    private func uninstall() {
        busy = true
        notice = "Удаляем службу…"
        updateControls()
        let paths = files
        Task {
            let (result, verified) = await Task.detached {
                let result = runBackend("--uninstall", files: paths)
                return (result, checkRelay(paths))
            }.value
            state = verified
            if result.status == 0 && !verified.canRemove {
                finish("Служба удалена. Тренировки сохранены.")
            } else {
                let message = "Не удалось удалить службу."
                finish(message)
                showError(message, detail: result.status == 0
                    ? "Служба или её файлы всё ещё присутствуют."
                    : result.output)
            }
        }
    }

    private func finish(_ message: String) {
        busy = false
        notice = message
        updateControls()
    }

    private func showError(_ message: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if !detail.isEmpty { alert.informativeText = String(detail.suffix(1200)) }
        alert.addButton(withTitle: "Закрыть")
        alert.beginSheetModal(for: window)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let installer = Installer()
    app.delegate = installer
    app.setActivationPolicy(.regular)
    withExtendedLifetime(installer) { app.run() }
}

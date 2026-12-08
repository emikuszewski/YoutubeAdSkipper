import Cocoa
import Quartz
import ApplicationServices
import ServiceManagement

class AppDelegate: NSObject, NSApplicationDelegate {
    private static let chromeBundleID = "com.google.Chrome"

    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var isEnabled = true
    private var skipCount = 0
    private var lastSkipTime: Date = .distantPast
    private var lastStatus = ""

    // All AppleScript runs on this one serial queue, and only one check is in flight at a time.
    private let scriptQueue = DispatchQueue(label: "YouTubeAdSkipper.applescript")
    private var checkInFlight = false

    // Finds a *visible, clickable* skip button and returns its center in CSS pixels plus
    // the info needed to convert to screen coordinates. Covers the class names YouTube
    // has used for the skip button over time.
    private static let findButtonJS = """
    (function(){
      if (!/(^|\\.)youtube\\.com$/.test(location.hostname)) return 'not_youtube';
      function target(b) {
        var r = b.getBoundingClientRect();
        if (r.width < 2 || r.height < 2) return null;
        var cs = getComputedStyle(b);
        if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) < 0.5) return null;
        var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
        if (cx < 0 || cy < 0 || cx > innerWidth || cy > innerHeight) return null;
        var top = document.elementFromPoint(cx, cy);
        if (!top || !(b === top || b.contains(top))) return null;
        return JSON.stringify({x: cx, y: cy, ih: innerHeight, dpr: devicePixelRatio});
      }
      var sels = ['.ytp-skip-ad-button', '.ytp-ad-skip-button-modern', '.ytp-ad-skip-button', 'button[id^=skip-button]', '.ytp-ad-survey-skip-button'];
      for (var i = 0; i < sels.length; i++) {
        var list = document.querySelectorAll('#movie_player ' + sels[i]);
        for (var j = 0; j < list.length; j++) { var t = target(list[j]); if (t) return t; }
      }
      var btns = document.querySelectorAll('#movie_player button, #movie_player [role=button]');
      for (var k = 0; k < btns.length; k++) {
        var label = (btns[k].getAttribute('aria-label') || '') + ' ' + btns[k].textContent;
        if (/skip\\s+survey/i.test(label)) { var s = target(btns[k]); if (s) return s; }
      }
      return 'none';
    })();
    """

    private static let checkScript: NSAppleScript? = {
        let js = findButtonJS
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        let source = """
        tell application id "\(chromeBundleID)"
            if (count of windows) = 0 then return "no_window"
            set w to front window
            set r to execute (active tab of w) javascript "\(js)"
            set b to bounds of w
            return r & "|" & ((item 1 of b) as text) & "," & ((item 2 of b) as text) & "," & ((item 3 of b) as text) & "," & ((item 4 of b) as text)
        end tell
        """
        let script = NSAppleScript(source: source)
        var err: NSDictionary?
        script?.compileAndReturnError(&err)
        return script
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon()
        setupMenu()
        checkAccessibilityPermission()
        startMonitoring()
    }

    // MARK: - Menu

    private func setupMenu() {
        let menu = NSMenu()

        let statusMenuItem = NSMenuItem(title: "Status: Active", action: nil, keyEquivalent: "")
        statusMenuItem.tag = 100
        menu.addItem(statusMenuItem)

        let countMenuItem = NSMenuItem(title: "Ads Skipped: 0", action: nil, keyEquivalent: "")
        countMenuItem.tag = 101
        menu.addItem(countMenuItem)

        menu.addItem(NSMenuItem.separator())

        let toggleItem = NSMenuItem(title: "Disable", action: #selector(toggleEnabled), keyEquivalent: "t")
        toggleItem.tag = 102
        menu.addItem(toggleItem)

        menu.addItem(NSMenuItem(title: "Test Skip Now", action: #selector(testSkip), keyEquivalent: "s"))

        menu.addItem(NSMenuItem.separator())

        let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.tag = 103
        menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())

        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items where item.action != nil { item.target = self }
        statusItem.menu = menu
        updateLaunchAtLoginItem()
    }

    // MARK: - Start at Login

    private func updateLaunchAtLoginItem() {
        statusItem.menu?.item(withTag: 103)?.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Start at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nYou can also add it manually in System Settings → General → Login Items."
            alert.runModal()
        }
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        updateLaunchAtLoginItem()
    }

    private func setStatus(_ text: String) {
        guard text != lastStatus else { return }
        lastStatus = text
        statusItem.menu?.item(withTag: 100)?.title = "Status: \(text)"
    }

    private func setIcon(_ symbol: String? = nil) {
        guard let button = statusItem.button else { return }
        button.image = NSImage(
            systemSymbolName: symbol ?? (isEnabled ? "forward.fill" : "forward"),
            accessibilityDescription: "YouTube Ad Skipper"
        )
        button.image?.isTemplate = true
    }

    @objc private func toggleEnabled() {
        isEnabled.toggle()
        setStatus(isEnabled ? "Active" : "Paused")
        statusItem.menu?.item(withTag: 102)?.title = isEnabled ? "Disable" : "Enable"
        setIcon()
    }

    @objc private func testSkip() {
        trySkipAd(isManual: true)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Permissions

    private func checkAccessibilityPermission() {
        // Needed to post the real mouse click.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        guard !AXIsProcessTrustedWithOptions(options as CFDictionary) else { return }

        let alert = NSAlert()
        alert.messageText = "Accessibility Permission Required"
        alert.informativeText = "YouTube Ad Skipper needs accessibility permission to click the skip button.\n\nEnable it in System Settings → Privacy & Security → Accessibility."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    // MARK: - Skipping

    private func startMonitoring() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            self?.trySkipAd(isManual: false)
        }
    }

    private var chromeIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.chromeBundleID).isEmpty
    }

    private var chromeIsFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.chromeBundleID
    }

    /// Always called on the main thread.
    private func trySkipAd(isManual: Bool) {
        guard isEnabled || isManual else { return }
        guard !checkInFlight else { return }
        guard Date().timeIntervalSince(lastSkipTime) > 1.0 else { return }

        // Talking to Chrome via AppleScript would launch it, so never do that unless it's already open.
        guard chromeIsRunning else {
            if isEnabled { setStatus("Active (Chrome not open)") }
            if isManual { showManualTestResult("Chrome is not running.") }
            return
        }
        // A real click on a Chrome window that isn't in front would land on whatever covers it.
        guard isManual || chromeIsFrontmost else { return }

        checkInFlight = true
        scriptQueue.async { [weak self] in
            var error: NSDictionary?
            let result = Self.checkScript?.executeAndReturnError(&error)
            let output = result?.stringValue
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.checkInFlight = false
                self.handleCheckResult(output, error: error, isManual: isManual)
            }
        }
    }

    private func handleCheckResult(_ output: String?, error: NSDictionary?, isManual: Bool) {
        if let error = error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            let message = error[NSAppleScript.errorMessage] as? String ?? "Unknown error"
            let status: String
            if code == -1743 {
                status = "Needs Chrome automation permission"
            } else if message.localizedCaseInsensitiveContains("JavaScript") {
                status = "Enable Chrome → View → Developer → Allow JavaScript from Apple Events"
            } else {
                status = "Error talking to Chrome"
            }
            setStatus(status)
            if isManual { showManualTestResult("\(status)\n\n(\(code): \(message))") }
            return
        }

        // Without Accessibility permission, posted clicks are silently dropped.
        if !AXIsProcessTrusted() {
            setStatus("Needs Accessibility permission")
            if isManual { showManualTestResult("Accessibility permission is missing, so clicks are blocked.\n\nSystem Settings → Privacy & Security → Accessibility: remove YouTube Ad Skipper (–), then add it again (+).") }
            return
        }

        if isEnabled { setStatus("Active") }

        guard let output = output else { return }
        let parts = output.components(separatedBy: "|")
        let jsResult = parts[0]

        guard jsResult.hasPrefix("{"), parts.count == 2 else {
            if isManual { showManualTestResult(jsResult) }
            return
        }

        let bounds = parts[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard bounds.count == 4,
              let data = jsResult.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
              let x = json["x"], let y = json["y"],
              let innerHeight = json["ih"], let dpr = json["dpr"] else {
            if isManual { showManualTestResult("Couldn't read the skip button position.") }
            return
        }

        // Window bounds are in screen points (top-left origin). Page coordinates are CSS pixels,
        // which differ from points by the page zoom: devicePixelRatio = display scale × zoom.
        let windowLeft = bounds[0], windowTop = bounds[1], windowBottom = bounds[3]
        let backingScale = screenScale(at: CGPoint(x: windowLeft + 1, y: windowTop + 1))
        let zoom = dpr / backingScale
        let contentTop = windowBottom - innerHeight * zoom

        let point = CGPoint(x: windowLeft + x * zoom, y: contentTop + y * zoom)
        performClick(at: point, isManual: isManual)
    }

    /// Backing scale (1× or 2×) of the display containing a point in top-left-origin screen coordinates.
    private func screenScale(at point: CGPoint) -> Double {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return 2 }
        let flipped = NSPoint(x: point.x, y: primaryHeight - point.y)
        let screen = NSScreen.screens.first { $0.frame.contains(flipped) } ?? NSScreen.main
        return Double(screen?.backingScaleFactor ?? 2)
    }

    private func performClick(at point: CGPoint, isManual: Bool) {
        let originalPosition = CGEvent(source: nil)?.location

        let mouseDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        let mouseUp = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        mouseDown?.post(tap: .cghidEventTap)
        usleep(50_000)
        mouseUp?.post(tap: .cghidEventTap)

        // Put the cursor back where the user had it.
        if let original = originalPosition {
            CGWarpMouseCursorPosition(original)
            CGAssociateMouseAndMouseCursorPosition(1)
        }

        lastSkipTime = Date()
        skipCount += 1
        statusItem.menu?.item(withTag: 101)?.title = "Ads Skipped: \(skipCount)"
        flashIcon()

        if isManual {
            showManualTestResult("Clicked skip button at (\(Int(point.x)), \(Int(point.y))).")
        }
    }

    private func showManualTestResult(_ result: String) {
        let alert = NSAlert()
        alert.messageText = "Skip Test Result"
        switch result {
        case "no_window":
            alert.informativeText = "No Chrome window open."
        case "not_youtube":
            alert.informativeText = "The active Chrome tab is not YouTube."
        case "none":
            alert.informativeText = "No visible skip button found.\n\nMake sure:\n• An ad is currently playing\n• The skip button has appeared (countdown finished)"
        default:
            alert.informativeText = result
        }
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func flashIcon() {
        setIcon("checkmark.circle.fill")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.setIcon()
        }
    }
}

// Uyku: a menu bar eye that shows whether your Mac is allowed to sleep.
//
//   open eye   = sleep is disabled (`pmset -a disablesleep 1`); the Mac stays
//                awake, even with the lid closed
//   closed eye = normal sleep
//
// Click the eye to switch. Right-click for options.

import Cocoa
import CoreLocation
import CoreWLAN
import Network
import ServiceManagement

// MARK: - Text

let isTurkish = (Locale.preferredLanguages.first ?? "en").hasPrefix("tr")
func L(_ tr: String, _ en: String) -> String { isTurkish ? tr : en }

// MARK: - System

let sudoersPath = "/etc/sudoers.d/uyku"

/// On battery at or below this charge, Uyku lets the Mac sleep again. 0 turns the check off.
let batteryLimitKey = "pilSiniri"
let batteryLimitChoices = [10, 5, 0]
var batteryLimit: Int {
    get { (UserDefaults.standard.object(forKey: batteryLimitKey) as? Int) ?? 10 }
    set { UserDefaults.standard.set(newValue, forKey: batteryLimitKey) }
}

/// The Wi-Fi network (for example a phone's hotspot) to join when the Mac loses its connection.
let backupNetworkKey = "yedekAg"
var backupNetwork: String {
    get { UserDefaults.standard.string(forKey: backupNetworkKey) ?? "" }
    set { UserDefaults.standard.set(newValue, forKey: backupNetworkKey) }
}

@discardableResult
func run(_ path: String, _ args: [String], stderr: Bool = false) -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = stderr ? pipe : FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func sleepDisabled() -> Bool {
    for line in run("/usr/bin/pmset", ["-g"]).out.split(separator: "\n") where line.contains("SleepDisabled") {
        return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last == "1"
    }
    return false
}

/// Runs a shell command as root after the standard macOS password prompt.
func adminShell(_ command: String, prompt: String) -> Bool {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    let source = "do shell script \"\(esc(command))\" with prompt \"\(esc(prompt))\" with administrator privileges"
    var error: NSDictionary?
    NSAppleScript(source: source)?.executeAndReturnError(&error)
    return error == nil
}

/// Tries the passwordless path only (works when the sudoers rule is installed).
func setSleepDisabledSilently(_ disabled: Bool) -> Bool {
    run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]).status == 0
}

/// Set when the person turned "Don't ask for my password" off in the menu; then Uyku keeps asking.
let keepAskingKey = "keepAskingForPassword"

func setSleepDisabled(_ disabled: Bool) -> Bool {
    if setSleepDisabledSilently(disabled) { return true }
    let toggle = "/usr/bin/pmset -a disablesleep \(disabled ? 1 : 0)"
    // First switch: one password prompt does the switch and installs the passwordless rule,
    // so later switches are silent (same as the menu's "Don't ask for my password").
    if !UserDefaults.standard.bool(forKey: keepAskingKey), let rule = passwordlessRuleCommand() {
        return adminShell("\(toggle) && { (\(rule)) || true; }",
                          prompt: L("Parolanı bir kez gir; Uyku bir daha sormayacak.",
                                    "Enter your password once; Uyku won't ask again."))
    }
    let prompt = disabled
        ? L("Mac'in uyumasını kapatmak için parolanı gir.", "Enter your password to keep this Mac awake.")
        : L("Normal uykuya dönmek için parolanı gir.", "Enter your password to let this Mac sleep normally.")
    return adminShell(toggle, prompt: prompt)
}

var passwordlessInstalled: Bool { FileManager.default.fileExists(atPath: sudoersPath) }

/// Installs a sudoers rule that allows exactly two commands without a password:
/// `pmset -a disablesleep 0` and `pmset -a disablesleep 1`, for the current user.
/// The root shell command that writes the sudoers rule (checked with visudo first).
func passwordlessRuleCommand() -> String? {
    let user = NSUserName()
    guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return nil }
    let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
    return "f=$(/usr/bin/mktemp) && /usr/bin/printf '%s\\n' '\(rule)' > \"$f\""
        + " && /usr/sbin/visudo -cf \"$f\" >/dev/null"
        + " && /usr/bin/install -m 440 -o root -g wheel \"$f\" \(sudoersPath); r=$?; /bin/rm -f \"$f\"; exit $r"
}

func installPasswordless() -> Bool {
    guard let command = passwordlessRuleCommand() else { return false }
    UserDefaults.standard.set(false, forKey: keepAskingKey)
    return adminShell(command, prompt: L("Bir daha parola sorulmaması için parolanı bir kez gir.",
                                         "Enter your password once so Uyku never has to ask again."))
}

func removePasswordless() -> Bool {
    UserDefaults.standard.set(true, forKey: keepAskingKey)
    return adminShell("/bin/rm -f \(sudoersPath)", prompt: L("Parolasız kuralı kaldırmak için parolanı gir.",
                                                       "Enter your password to remove the passwordless rule."))
}

/// True when the Mac runs on battery and the charge is at or below the chosen limit.
func batteryIsLow() -> Bool {
    let limit = batteryLimit
    guard limit > 0 else { return false }
    let out = run("/usr/bin/pmset", ["-g", "batt"]).out
    guard out.contains("Battery Power"),
          let r = out.range(of: "[0-9]+%", options: .regularExpression),
          let percent = Int(out[r].dropLast()) else { return false }
    return percent <= limit
}

/// True when macOS reports the Mac as too hot (thermal state serious or critical).
func tooHot() -> Bool {
    ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
}

let lidCheck = "/usr/sbin/ioreg -r -k AppleClamshellState -d 4 | /usr/bin/grep -q '\"AppleClamshellState\" = Yes'"

func lidClosed() -> Bool {
    run("/bin/sh", ["-c", lidCheck]).status == 0
}

/// With the lid closed, turning `disablesleep` off is not always enough: the Mac can stay
/// awake in the bag. `pmset sleepnow` needs no administrator rights.
func sleepNowIfLidClosed() {
    if lidClosed() { run("/usr/bin/pmset", ["sleepnow"]) }
}

/// Starts a small background shell that waits for Uyku to exit. If Uyku quits or crashes while
/// the Mac is kept awake, the shell turns normal sleep back on (and sleeps a closed Mac), so a
/// Mac is never left awake with no app watching its battery and temperature.
func startWatchdog() {
    let pid = ProcessInfo.processInfo.processIdentifier
    let script = "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 5; done; "
        + "/usr/bin/pmset -g | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+1' || exit 0; "
        + "/usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0 || exit 0; "
        + "\(lidCheck) && /usr/bin/pmset sleepnow"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

// MARK: - Backup network

/// Joins `backupNetwork` only while the Mac has no connection. It tries every 30 seconds for the
/// first 10 minutes offline, then every 2 minutes. While the Mac is online it does nothing.
final class Reconnector {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "uyku.reconnect")
    private var online = true
    private var offlineSince: Date?
    private var pending: DispatchWorkItem?
    var onJoined: ((String) -> Void)?

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(online: path.status == .satisfied) }
        monitor.start(queue: queue)
    }

    /// Called when the person picks another network in the menu.
    func settingsChanged() { queue.async { self.update(online: self.online) } }

    private func update(online: Bool) {
        if online != self.online { log(online ? "online" : "offline") }
        self.online = online
        if online || backupNetwork.isEmpty {
            offlineSince = nil
            pending?.cancel(); pending = nil
        } else if offlineSince == nil {
            offlineSince = Date()
            schedule()   // first try after 30 s: a short drop at home usually fixes itself
        }
    }

    private func schedule() {
        guard let since = offlineSince else { return }
        let delay: TimeInterval = Date().timeIntervalSince(since) < 600 ? 30 : 120
        let work = DispatchWorkItem { [weak self] in self?.attempt() }
        pending = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attempt() {
        guard !online, offlineSince != nil else { return }
        let name = backupNetwork
        if !name.isEmpty, join(name) { onJoined?(name) }
        if !online { schedule() }
    }

    /// Joins the network with the password macOS saved when you joined it once.
    func join(_ name: String) -> Bool {
        guard let wifi = CWWiFiClient.shared().interface(), let device = wifi.interfaceName else {
            log("no Wi-Fi interface"); return false
        }
        if !wifi.powerOn() { log("Wi-Fi was off, turning on"); try? wifi.setPower(true) }
        // Without Location access macOS hides network names from the scan, so the scan is only a
        // shortcut; networksetup below joins by name and needs no Location access.
        let target = normalized(name)
        do {
            let found = try wifi.scanForNetworks(withName: name)
            log("scan: \(found.count) network(s), names visible: \(found.contains { $0.ssid != nil })")
            let password = backupPassword(for: name)
            log("password in keychain: \(password != nil)")
            // A phone hotspot can show up more than once (2.4 and 5 GHz); try the strongest first.
            let matches = found.filter { $0.ssid.map(normalized) == target }.sorted { $0.rssiValue > $1.rssiValue }
            for network in matches {
                do {
                    try wifi.associate(to: network, password: password)
                    log("joined \(name) (CoreWLAN)"); return true
                } catch {
                    let e = error as NSError
                    log("CoreWLAN join failed: \(e.domain) \(e.code), channel \(network.wlanChannel?.channelNumber ?? 0), rssi \(network.rssiValue)")
                }
            }
        } catch { log("scan failed: \(error.localizedDescription)") }
        let result = run("/usr/sbin/networksetup", ["-setairportnetwork", device, name], stderr: true)
        let out = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = result.status != 0 || ["could not", "failed", "error"].contains { out.lowercased().contains($0) }
        log("networksetup: status \(result.status), \(out.isEmpty ? "no output" : out)")
        return !failed
    }

    private func normalized(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "tr"))
    }
}

// The backup network's password lives in the login keychain, never in a file. macOS does not
// hand apps the Wi-Fi passwords it saved itself, so Uyku keeps its own copy.

private func keychainQuery(_ network: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "Uyku backup network",
     kSecAttrAccount as String: network]
}

func backupPassword(for network: String) -> String? {
    var query = keychainQuery(network)
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}

func saveBackupPassword(_ password: String, for network: String) {
    SecItemDelete(keychainQuery(network) as CFDictionary)
    guard !password.isEmpty else { return }
    var query = keychainQuery(network)
    query[kSecValueData as String] = Data(password.utf8)
    let status = SecItemAdd(query as CFDictionary, nil)
    log("password saved to keychain: \(status == errSecSuccess)")
}

/// Appends a line to ~/Library/Logs/Uyku.log, so a failed reconnect can be traced afterwards.
func log(_ text: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Uyku.log")
    let stamp = ISO8601DateFormatter().string(from: Date())
    guard let data = "\(stamp) \(text)\n".data(using: .utf8) else { return }
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile(); handle.write(data); try? handle.close()
    } else {
        try? data.write(to: url)
    }
}

func notify(_ text: String) {
    let safe = text.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "'")
    run("/usr/bin/osascript", ["-e", "display notification \"\(safe)\" with title \"Uyku\""])
}

// MARK: - Icons

enum IconStyle: Int, CaseIterable {
    case eye = 11, faces = 8, sunMoon = 10, toggle = 0

    var title: String {
        switch self {
        case .eye: return L("Göz", "Eye")
        case .faces: return L("Gözler ve uyuyan yüz", "Eyes and sleeping face")
        case .sunMoon: return L("Güneş ve ay", "Sun and moon")
        case .toggle: return L("Anahtar", "Switch")
        }
    }

    static var current: IconStyle {
        get { (UserDefaults.standard.object(forKey: "stil") as? Int).flatMap(IconStyle.init(rawValue:)) ?? .eye }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "stil") }
    }
}

/// Draws the eye in a 22 x 16 design space scaled to `rect`.
func drawEye(open: Bool, in rect: NSRect, color: NSColor) {
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform()
    t.translateX(by: rect.minX, yBy: rect.minY)
    t.scaleX(by: rect.width / 22, yBy: rect.height / 16)
    t.concat()
    color.setStroke(); color.setFill()
    let p = NSBezierPath()
    p.lineWidth = 1.7; p.lineCapStyle = .round; p.lineJoinStyle = .round
    if open {
        p.move(to: NSPoint(x: 1.5, y: 8))
        p.curve(to: NSPoint(x: 20.5, y: 8), controlPoint1: NSPoint(x: 6, y: 15.5), controlPoint2: NSPoint(x: 16, y: 15.5))
        p.curve(to: NSPoint(x: 1.5, y: 8), controlPoint1: NSPoint(x: 16, y: 0.5), controlPoint2: NSPoint(x: 6, y: 0.5))
        p.stroke()
        NSBezierPath(ovalIn: NSRect(x: 7.7, y: 4.7, width: 6.6, height: 6.6)).fill()
    } else {
        p.move(to: NSPoint(x: 1.5, y: 10.5))
        p.curve(to: NSPoint(x: 20.5, y: 10.5), controlPoint1: NSPoint(x: 6, y: 3.5), controlPoint2: NSPoint(x: 16, y: 3.5))
        let lashes = [(NSPoint(x: 5.2, y: 6.6), NSPoint(x: 3.6, y: 3.6)),
                      (NSPoint(x: 11, y: 5.3), NSPoint(x: 11, y: 2.0)),
                      (NSPoint(x: 16.8, y: 6.6), NSPoint(x: 18.4, y: 3.6))]
        for (from, to) in lashes { p.move(to: from); p.line(to: to) }
        p.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
}

func eyeImage(open: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { rect in
        drawEye(open: open, in: rect, color: .black)
        return true
    }
    image.isTemplate = true
    return image
}

func emojiImage(_ emoji: String) -> NSImage {
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16)]
    let size = (emoji as NSString).size(withAttributes: attributes)
    return NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { _ in
        (emoji as NSString).draw(at: .zero, withAttributes: attributes)
        return true
    }
}

func toggleImage(on: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 28, height: 16), flipped: false) { rect in
        (on ? NSColor.systemGreen : NSColor.black.withAlphaComponent(0.35)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        let d = rect.height - 4
        (on ? NSColor.white : NSColor.black).setFill()
        NSBezierPath(ovalIn: NSRect(x: on ? rect.maxX - d - 2 : 2, y: 2, width: d, height: d)).fill()
        return true
    }
    image.isTemplate = !on
    return image
}

/// `awake` is true when sleep is disabled.
func statusImage(awake: Bool, style: IconStyle) -> NSImage {
    switch style {
    case .eye: return eyeImage(open: awake)
    case .faces: return emojiImage(awake ? "👀" : "😴")
    case .sunMoon: return emojiImage(awake ? "☀️" : "🌙")
    case .toggle: return toggleImage(on: awake)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private var busy = false
    private var ticks = 0
    private var warnedSafety = false
    private let reconnector = Reconnector()
    /// macOS shows Wi-Fi network names only to apps with Location access.
    private let location = CLLocationManager()

    func applicationDidFinishLaunching(_ note: Notification) {
        reconnector.onJoined = { name in
            DispatchQueue.main.async {
                notify(L("Bağlantı gitti, \(name) ağına bağlandım.", "Connection lost. Joined \(name)."))
            }
        }
        startWatchdog()
        reconnector.start()
        if !backupNetwork.isEmpty { askForLocation() }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        show(sleepDisabled())
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        guard !busy else { return }
        ticks += 1
        let checkBattery = ticks % 20 == 0          // once a minute; temperature every tick
        DispatchQueue.global(qos: .utility).async {
            var awake = sleepDisabled()
            let hot = tooHot()
            let low = checkBattery && batteryIsLow()
            var message: String?
            var sleepAfter = false
            if awake && (hot || low) {
                let reason = hot ? L("Mac ısındı", "This Mac is too hot") : L("Pil azaldı", "Battery is low")
                if setSleepDisabledSilently(false) {
                    awake = false
                    sleepAfter = true
                    message = reason + L(", Mac yeniden normal uyuyacak.", ". It can sleep again.")
                    log("safety stop: \(hot ? "thermal" : "battery")")
                } else if !self.warnedSafety {
                    self.warnedSafety = true
                    message = reason + L(" ve Mac hâlâ uyumuyor.", " and it still cannot sleep.")
                }
            } else if !hot && checkBattery && !low {
                self.warnedSafety = false
            }
            DispatchQueue.main.async {
                self.show(awake)
                if let message = message { notify(message) }
            }
            // Give the notification a moment before a closed Mac goes to sleep.
            if sleepAfter {
                Thread.sleep(forTimeInterval: 3)
                sleepNowIfLidClosed()
            }
        }
    }

    private func stateText(_ awake: Bool) -> String {
        awake ? L("Açık: kapak kapansa da Mac uyumaz", "On: this Mac stays awake, even with the lid closed")
              : L("Kapalı: Mac normal uyur", "Off: this Mac sleeps normally")
    }

    private func show(_ awake: Bool) {
        guard let button = item.button else { return }
        button.image = statusImage(awake: awake, style: .current)
        button.toolTip = stateText(awake)
        button.setAccessibilityLabel("Uyku. " + stateText(awake))
    }

    @objc private func clicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            toggle()
        }
    }

    private func toggle() {
        guard !busy else { return }
        busy = true
        item.button?.appearsDisabled = true
        _ = setSleepDisabled(!sleepDisabled())
        item.button?.appearsDisabled = false
        busy = false
        show(sleepDisabled())
    }

    private func showMenu() {
        let menu = NSMenu()
        let info = NSMenuItem(title: stateText(sleepDisabled()), action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())

        let icons = NSMenuItem(title: L("Simge", "Icon"), action: nil, keyEquivalent: "")
        let iconMenu = NSMenu()
        for style in IconStyle.allCases {
            let entry = NSMenuItem(title: style.title, action: #selector(pickIcon(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = style.rawValue
            entry.state = style == .current ? .on : .off
            iconMenu.addItem(entry)
        }
        icons.submenu = iconMenu
        menu.addItem(icons)

        let passwordless = NSMenuItem(title: L("Parola sorma", "Don't ask for my password"),
                                      action: #selector(togglePasswordless), keyEquivalent: "")
        passwordless.target = self
        passwordless.state = passwordlessInstalled ? .on : .off
        menu.addItem(passwordless)

        let battery = NSMenuItem(title: L("Pil sınırı", "Battery limit"), action: nil, keyEquivalent: "")
        let batteryMenu = NSMenu()
        for limit in batteryLimitChoices {
            let title = limit == 0 ? L("Kapalı", "Off")
                                   : L("%\(limit) altında uyumaya izin ver", "Let it sleep at \(limit)% or less")
            let entry = NSMenuItem(title: title, action: #selector(pickBatteryLimit(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = limit
            entry.state = limit == batteryLimit ? .on : .off
            batteryMenu.addItem(entry)
        }
        battery.submenu = batteryMenu
        menu.addItem(battery)

        let backupTitle = backupNetwork.isEmpty
            ? L("Bağlantı giderse ağa katıl…", "Join a network when offline…")
            : L("Bağlantı giderse: \(backupNetwork)", "When offline, join: \(backupNetwork)")
        let backup = NSMenuItem(title: backupTitle, action: #selector(pickBackupNetwork), keyEquivalent: "")
        backup.target = self
        backup.state = backupNetwork.isEmpty ? .off : .on
        menu.addItem(backup)

        let login = NSMenuItem(title: L("Açılışta başlat", "Start at login"), action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("Çıkış", "Quit"), action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func pickIcon(_ sender: NSMenuItem) {
        if let style = IconStyle(rawValue: sender.tag) { IconStyle.current = style }
        show(sleepDisabled())
    }

    @objc private func pickBatteryLimit(_ sender: NSMenuItem) {
        batteryLimit = sender.tag
    }

    @objc private func pickBackupNetwork() {
        let alert = NSAlert()
        alert.messageText = L("Bağlantı giderse hangi ağa katılsın?", "Which network should Uyku join when offline?")
        alert.informativeText = L(
            "Örneğin telefonunun hotspot adı. Uyku yalnız internet yokken bu ağı arar: ilk 10 dakika 30 saniyede bir, sonra 2 dakikada bir. Şifre Anahtar Zinciri’nde saklanır, dosyaya yazılmaz. Boş bırakırsan kapanır.",
            "For example your phone's hotspot. Uyku looks for it only while there is no connection: every 30 seconds for the first 10 minutes, then every 2 minutes. The password is kept in your keychain, never in a file. Leave it empty to turn this off.")
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        field.stringValue = backupNetwork
        field.placeholderString = L("Ağ adı", "Network name")
        let secret = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        secret.placeholderString = backupNetwork.isEmpty || backupPassword(for: backupNetwork) == nil
            ? L("Şifre", "Password") : L("Şifre kayıtlı (değiştirmek için yaz)", "Password saved (type to change)")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        box.addSubview(field); box.addSubview(secret)
        field.nextKeyView = secret
        alert.accessoryView = box
        alert.addButton(withTitle: L("Kaydet", "Save"))
        alert.addButton(withTitle: L("Vazgeç", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        backupNetwork = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !backupNetwork.isEmpty, !secret.stringValue.isEmpty { saveBackupPassword(secret.stringValue, for: backupNetwork) }
        if !backupNetwork.isEmpty { askForLocation() }
        reconnector.settingsChanged()
    }

    /// A menu bar app has to come forward and ask for "always" access, or macOS never shows the
    /// prompt and never lists the app under Location Services.
    private func askForLocation() {
        log("location status: \(location.authorizationStatus.rawValue)")
        guard location.authorizationStatus == .notDetermined else { return }
        NSApp.activate(ignoringOtherApps: true)
        location.requestAlwaysAuthorization()
        location.startUpdatingLocation()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.location.stopUpdatingLocation() }
    }

    @objc private func togglePasswordless() {
        if !(passwordlessInstalled ? removePasswordless() : installPasswordless()) { NSSound.beep() }
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch { NSSound.beep() }
    }

    @objc private func quitApp() { NSApp.terminate(nil) }
}

// MARK: - Asset rendering (only used to produce the files in Resources/ and docs/)

func writePNG(width: CGFloat, height: CGFloat, scale: CGFloat, to path: String, draw: () -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}

func renderAppIcon(to path: String) {
    writePNG(width: 1024, height: 1024, scale: 1, to: path) {
        let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
        NSGradient(starting: NSColor(red: 0.20, green: 0.24, blue: 0.36, alpha: 1),
                   ending: NSColor(red: 0.08, green: 0.10, blue: 0.17, alpha: 1))?.draw(in: tile, angle: -90)
        drawEye(open: true, in: NSRect(x: 237, y: 312, width: 550, height: 400), color: .white)
    }
}

func renderPreview(to path: String) {
    let barW: CGFloat = 170, barH: CGFloat = 28, gap: CGFloat = 16, pad: CGFloat = 16, label: CGFloat = 22
    writePNG(width: pad * 2 + barW * 2 + gap, height: pad * 2 + barH + label, scale: 4, to: path) {
        let text: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                                                   .foregroundColor: NSColor(white: 0.45, alpha: 1)]
        let clock: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                    .foregroundColor: NSColor.white]
        for (index, awake) in [true, false].enumerated() {
            let x0 = pad + CGFloat(index) * (barW + gap)
            let caption = (awake ? "stays awake" : "sleeps normally") as NSString
            caption.draw(at: NSPoint(x: x0 + (barW - caption.size(withAttributes: text).width) / 2, y: pad + barH + 6), withAttributes: text)
            NSColor(red: 0.16, green: 0.17, blue: 0.20, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: x0, y: pad, width: barW, height: barH), xRadius: 7, yRadius: 7).fill()
            var x = x0 + barW - 10
            let time = "9:41" as NSString
            let timeSize = time.size(withAttributes: clock)
            x -= timeSize.width
            time.draw(at: NSPoint(x: x, y: pad + (barH - timeSize.height) / 2), withAttributes: clock)
            x -= 22 + 16
            drawEye(open: awake, in: NSRect(x: x, y: pad + (barH - 16) / 2, width: 22, height: 16), color: .white)
        }
    }
}

// MARK: - Start

let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--render-icon"), i + 1 < arguments.count { renderAppIcon(to: arguments[i + 1]); exit(0) }
if let i = arguments.firstIndex(of: "--render-preview"), i + 1 < arguments.count { renderPreview(to: arguments[i + 1]); exit(0) }
if arguments.contains("--try-backup") {   // one join attempt now, for testing
    print(backupNetwork.isEmpty ? "no backup network set" : (Reconnector().join(backupNetwork) ? "joined" : "not joined"))
    exit(0)
}
if arguments.contains("--login-off") { try? SMAppService.mainApp.unregister(); exit(0) }
if arguments.contains("--login-status") { print(SMAppService.mainApp.status == .enabled ? "enabled" : "disabled"); exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

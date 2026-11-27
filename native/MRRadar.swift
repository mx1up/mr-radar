// MR Radar without SwiftBar: a menu bar app that runs mr-radar.2m.py and shows its output.
// It understands the part of the SwiftBar plugin format that the script prints.
import AppKit
import ServiceManagement
import UserNotifications

let notifyPrefix = "mr-radar-notify:"  // NOTIFY_PREFIX in mr-radar.2m.py

// MARK: - SwiftBar format

struct Item: Equatable {
    var text = ""
    var params: [String: String] = [:]
    var children: [Item] = []
    var isSeparator = false
}

/// `key=value key="quoted value"` → dictionary.
func parseParams(_ s: String) -> [String: String] {
    var out: [String: String] = [:]
    let c = Array(s)
    var i = 0
    while i < c.count {
        while i < c.count, c[i] == " " { i += 1 }
        var key = ""
        while i < c.count, c[i] != "=", c[i] != " " { key.append(c[i]); i += 1 }
        var value = ""
        if i < c.count, c[i] == "=" {
            i += 1
            if i < c.count, c[i] == "\"" || c[i] == "'" {
                let quote = c[i]
                i += 1
                while i < c.count, c[i] != quote { value.append(c[i]); i += 1 }
                i += 1
            } else {
                while i < c.count, c[i] != " " { value.append(c[i]); i += 1 }
            }
        }
        if !key.isEmpty { out[key] = value }
    }
    return out
}

/// `text | params` → item. The script replaces a `|` in a title with `¦`.
func parseLine(_ line: String) -> Item {
    guard let bar = line.firstIndex(of: "|") else {
        return Item(text: line.trimmingCharacters(in: .whitespaces))
    }
    return Item(text: line[..<bar].trimmingCharacters(in: .whitespaces),
                params: parseParams(String(line[line.index(after: bar)...])))
}

/// Plugin output → (menu bar title, menu items).
/// Each `--` prefix is one submenu level deeper; `---`, `-----`, … are separators at level 0, 1, …
/// (the same rules as parse_menu in mr-radar.2m.py).
func parseOutput(_ output: String) -> (title: String, items: [Item]) {
    let lines = output.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    let body = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) ?? lines.count
    let title = lines.first.map { parseLine($0).text } ?? ""
    var flat: [(depth: Int, item: Item)] = []
    var deepest = 0  // a line can be at most one level below the item before it
    for line in lines.dropFirst(min(body + 1, lines.count)) {
        if line.count >= 3, line.count % 2 == 1, line.allSatisfy({ $0 == "-" }) {
            let depth = min((line.count - 3) / 2, deepest)
            flat.append((depth, Item(isSeparator: true)))
            deepest = depth
            continue
        }
        var dashes = 0
        while line.dropFirst(dashes * 2).hasPrefix("--") { dashes += 1 }
        let depth = min(dashes, deepest)
        flat.append((depth, parseLine(String(line.dropFirst(dashes * 2)))))
        deepest = depth + 1
    }
    return (title, tree(flat[...], depth: 0))
}

/// (depth, item) lines → items with their submenus.
func tree(_ flat: ArraySlice<(depth: Int, item: Item)>, depth: Int) -> [Item] {
    var items: [Item] = []
    var i = flat.startIndex
    while i < flat.endIndex {
        var item = flat[i].item
        var end = i + 1
        while end < flat.endIndex, flat[end].depth > depth { end += 1 }
        item.children = tree(flat[(i + 1)..<end], depth: depth + 1)
        items.append(item)
        i = end
    }
    return items
}

/// `param1`, `param2`, … in order, up to the first gap.
func arguments(_ params: [String: String]) -> [String] {
    var args: [String] = []
    while let arg = params["param\(args.count + 1)"] { args.append(arg) }
    return args
}

/// The script's stderr → (notifications, other lines).
func splitStderr(_ stderr: String) -> (notifications: [[String: String]], errors: [String]) {
    var notifications: [[String: String]] = [], errors: [String] = []
    for line in stderr.components(separatedBy: "\n") where !line.isEmpty {
        if line.hasPrefix(notifyPrefix),
           let data = line.dropFirst(notifyPrefix.count).data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            notifications.append(json)
        } else {
            errors.append(line)
        }
    }
    return (notifications, errors)
}

/// `name.2m.py` → 120 seconds; SwiftBar's interval convention.
func refreshInterval(_ filename: String) -> TimeInterval {
    let parts = filename.split(separator: ".")
    guard parts.count >= 3, let unit = parts[1].last, let n = Double(parts[1].dropLast()) else { return 120 }
    switch unit {
    case "s": return max(n, 10)
    case "m": return n * 60
    case "h": return n * 3600
    case "d": return n * 86400
    default: return 120
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// MARK: - Running

struct Result {
    var status: Int32
    var stdout: String
    var stderr: String
}

let environment: [String: String] = {
    var env = ProcessInfo.processInfo.environment
    // Apps start without Homebrew on the PATH: Apple Silicon, then Intel.
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
    env["MR_RADAR_NATIVE"] = "1"
    return env
}()

/// Runs a program and waits for it; call it off the main thread.
func run(_ executable: String, _ args: [String] = [], timeout: TimeInterval = 90) -> Result {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.environment = environment
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return Result(status: -1, stdout: "", stderr: error.localizedDescription) }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
    var errData = Data()
    let group = DispatchGroup()
    DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    return Result(status: process.terminationStatus,
                  stdout: String(decoding: outData, as: UTF8.self),
                  stderr: String(decoding: errData, as: UTF8.self))
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let script = Bundle.main.urls(forResourcesWithExtension: "py", subdirectory: nil)?.first
    var running = false
    var again = false
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        show(title: "MR", items: [Item(text: "Loading…")])
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        guard let script else {
            show(title: "⚠️ MR", items: [Item(text: "mr-radar.2m.py is missing from the app")])
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval(script.lastPathComponent), repeats: true) { [weak self] _ in
            self?.refresh()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    func refresh() {
        guard let script else { return }
        if running { again = true; return }  // one rerun after the current one
        running = true
        DispatchQueue.global().async {
            let result = run(script.path)
            DispatchQueue.main.async {
                self.running = false
                self.handle(result)
                if self.again { self.again = false; self.refresh() }
            }
        }
    }

    func handle(_ result: Result) {
        let (notifications, errors) = splitStderr(result.stderr)
        notifications.forEach(post)
        let (title, items) = parseOutput(result.stdout)
        if result.status != 0 || title.isEmpty {
            let reason = errors.last ?? "mr-radar.2m.py exited with status \(result.status)"
            show(title: "⚠️ MR", items: [Item(text: String(reason.prefix(80))),
                                         Item(text: "Refresh", params: ["refresh": "true"])])
        } else {
            show(title: title, items: items)
        }
    }

    func show(title: String, items: [Item]) {
        statusItem.button?.title = title
        let menu = build(items)
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let quit = NSMenuItem(title: "Quit MR Radar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
    }

    func build(_ items: [Item]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.isSeparator { menu.addItem(.separator()); continue }
            let menuItem = NSMenuItem(title: item.text, action: nil, keyEquivalent: "")
            menuItem.toolTip = item.params["tooltip"]
            menuItem.state = item.params["checked"] == "true" ? .on : .off
            if !item.children.isEmpty { menuItem.submenu = build(item.children) }
            let clickable = ["href", "bash", "refresh"].contains { item.params[$0] != nil }
            if clickable {
                menuItem.target = self
                menuItem.action = #selector(clicked(_:))
                menuItem.representedObject = item.params
            }
            menuItem.isEnabled = clickable || menuItem.submenu != nil
            menu.addItem(menuItem)
        }
        return menu
    }

    @objc func clicked(_ sender: NSMenuItem) {
        guard let params = sender.representedObject as? [String: String] else { return }
        let refresh = params["refresh"] == "true"
        if let href = params["href"], let url = URL(string: href) {
            NSWorkspace.shared.open(url)
        }
        if let bash = params["bash"] {
            let args = arguments(params)
            if params["terminal"] == "true" {
                openInTerminal(bash, args)
            } else {
                DispatchQueue.global().async {
                    _ = run(bash, args)
                    if refresh { DispatchQueue.main.async { self.refresh() } }
                }
                return
            }
        }
        if refresh { self.refresh() }
    }

    func openInTerminal(_ executable: String, _ args: [String]) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mr-radar.command")
        let command = ([executable] + args).map(shellQuote).joined(separator: " ")
        do {
            try "#!/bin/sh\n\(command)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            NSWorkspace.shared.open(file)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
        sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // MARK: Notifications

    func post(_ notification: [String: String]) {
        let content = UNMutableNotificationContent()
        content.title = notification["title"] ?? "MR Radar"
        content.body = notification["body"] ?? ""
        if let href = notification["href"] { content.userInfo = ["href": href] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let href = response.notification.request.content.userInfo["href"] as? String, let url = URL(string: href) {
            NSWorkspace.shared.open(url)
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

// MARK: - Selftest

func selftest() {
    func check(_ ok: Bool, _ message: String) {
        if !ok { FileHandle.standardError.write("selftest failed: \(message)\n".data(using: .utf8)!); exit(1) }
    }
    let output = """
    🔴 1 🟠 1 💬 2
    ---
    🔴 a¦b | href=https://gitlab.com/g/p/-/merge_requests/1 tooltip="g/p!1 · A 'B'"
    Nothing to review
    ---
    Open GitLab dashboard | href=https://gitlab.com/dashboard/merge_requests?reviewer_username=me
    Edit people… | bash=/usr/bin/open param1=-t param2=/Users/me/.config/mr-radar/people terminal=false
    Red after: 1h
    --15m | bash=/x/mr-radar.2m.py param1=--red-after param2=15 terminal=false refresh=true checked=false
    --1h | bash=/x/mr-radar.2m.py param1=--red-after param2=60 terminal=false refresh=true checked=true
    Refresh | refresh=true

    """
    let (title, items) = parseOutput(output)
    check(title == "🔴 1 🟠 1 💬 2", "title: \(title)")
    check(items.map(\.isSeparator) == [false, false, true, false, false, false, false], "layout: \(items.map(\.text))")
    check(items[0].text == "🔴 a¦b", "text: \(items[0].text)")
    check(items[0].params == ["href": "https://gitlab.com/g/p/-/merge_requests/1", "tooltip": "g/p!1 · A 'B'"],
          "a quoted tooltip keeps its spaces and quotes: \(items[0].params)")
    check(items[1].params.isEmpty, "a plain line has no params")
    check(items[3].params["href"] == "https://gitlab.com/dashboard/merge_requests?reviewer_username=me",
          "an = in an unquoted value stays: \(items[3].params)")
    check(arguments(items[4].params) == ["-t", "/Users/me/.config/mr-radar/people"], "params: \(items[4].params)")
    check(items[5].text == "Red after: 1h" && items[5].children.map(\.text) == ["15m", "1h"],
          "-- lines are a submenu: \(items[5])")
    check(items[5].children.map { $0.params["checked"] } == ["false", "true"], "checked")
    check(arguments(items[5].children[1].params) == ["--red-after", "60"], "submenu params")
    check(arguments(["param1": "a", "param3": "c"]) == ["a"], "params stop at the first gap")

    let nested = parseOutput("""
    x
    ---
    Help
    --Reviews
    --🔴 Not approved
    -----
    --More
    ----Deep | href=https://d
    ----Deeper
    --Open the README | href=https://r
    ---
    ----Orphan
    Refresh | refresh=true
    """).items
    check(nested.map(\.text) == ["Help", "", "Orphan", "Refresh"], "top level: \(nested.map(\.text))")
    let help = nested[0].children
    check(help.map(\.text) == ["Reviews", "🔴 Not approved", "", "More", "Open the README"] && help[2].isSeparator,
          "----- is a separator inside the submenu: \(help.map(\.text))")
    check(help[3].children.map(\.text) == ["Deep", "Deeper"] && help[3].children[0].params["href"] == "https://d",
          "---- is two levels deep: \(help[3])")
    check(help[4].params["href"] == "https://r" && help[4].children.isEmpty, "back up one level: \(help[4])")
    check(nested[1].isSeparator, "--- after a submenu is a top-level separator")
    check(nested[2].children.isEmpty, "a line cannot be deeper than one below the line before it: \(nested[2])")

    let locked = parseOutput("🔒 MR\n---\nNot logged in to GitLab\nLog in… | bash=/opt/homebrew/bin/glab param1=auth param2=login terminal=true refresh=true\n")
    check(locked.title == "🔒 MR" && locked.items.count == 2 && locked.items[1].params["terminal"] == "true", "\(locked)")
    let quiet = parseOutput("🟢\n")
    check(quiet.title == "🟢" && quiet.items.isEmpty, "a header without a body: \(quiet)")
    check(parseOutput("").title.isEmpty, "no output, no title")

    let stderr = notifyPrefix + #"{"plugin": "mr-radar", "title": "MR Radar", "body": "Review: x", "href": "https://u"}"#
        + "\nTraceback (most recent call last):\n" + notifyPrefix + "{broken\n"
    let (notifications, errors) = splitStderr(stderr)
    check(notifications == [["plugin": "mr-radar", "title": "MR Radar", "body": "Review: x", "href": "https://u"]],
          "notifications: \(notifications)")
    check(errors == ["Traceback (most recent call last):", notifyPrefix + "{broken"], "errors: \(errors)")

    check(refreshInterval("mr-radar.2m.py") == 120, "2m")
    check(refreshInterval("x.1h.sh") == 3600 && refreshInterval("x.py") == 120, "interval")
    check(shellQuote("it's") == #"'it'\''s'"#, "quote")
    check(run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"]).status == 3, "exit status")
    let r = run("/bin/sh", ["-c", "echo out; echo err >&2; echo $MR_RADAR_NATIVE"])
    check(r.stdout == "out\n1\n" && r.stderr == "err\n", "stdout, stderr and env: \(r)")
    print("selftest ok")
}

// MARK: - Main

if CommandLine.arguments.contains("--selftest") {
    selftest()
    exit(0)
}
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

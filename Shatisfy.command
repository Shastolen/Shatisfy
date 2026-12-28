#!/bin/bash
# ════════════════════════════════════════════════════════════════
#  SHATISFY — Spotify lyrics as a living constellation. Word-synced, colours from the album art.
#  Screen stays awake while it runs; every control hides until you move the mouse.
#  First launch compiles a tiny app (~20 sec). After that it opens instantly.
#  Opens Spotify in the background for you. Exit: fn.
# ════════════════════════════════════════════════════════════════
VH="$HOME/.shatisfy"; APP="$VH/Shatisfy.app"; SRC="$VH/src"
mkdir -p "$VH" "$SRC"
SELF="$0"
HASH=$(shasum -a 256 "$SELF" | cut -c1-16)

say_() { printf "\033[1;34m● Shatisfy\033[0m  %s\n" "$1"; }

build() {
  FINAL="$APP"; APP="$VH/Shatisfy.building.app"
  say_ "Building Shatisfy (one time)…"
  if ! xcrun --find swiftc >/dev/null 2>&1; then
    say_ "I need Apple's Command Line Tools once. A window will pop up — install, then run me again."
    xcode-select --install 2>/dev/null
    read -n 1 -s -r -p "Press any key to close…"; exit 1
  fi
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'SH_PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Shatisfy</string>
<key>CFBundleDisplayName</key><string>Shatisfy</string>
<key>CFBundleIdentifier</key><string>com.shatisfy.app</string>
<key>CFBundleExecutable</key><string>Shatisfy</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Shatisfy reads what is playing in Spotify and can play, pause and skip.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict></plist>
SH_PLIST_EOF

cat > "$SRC/main.swift" <<'SH_SWIFT_EOF'
import Cocoa
import WebKit

let HOME = NSHomeDirectory()
let DATA = HOME + "/.shatisfy"

func jsonString(_ obj: Any) -> String {
    if JSONSerialization.isValidJSONObject(obj),
       let d = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let s = String(data: d, encoding: .utf8) { return s }
    return "null"
}

@discardableResult
func runProc(_ path: String, _ args: [String], timeout: Double = 30) -> (out: String, err: String, code: Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
    p.environment = env
    let o = Pipe(), e = Pipe()
    p.standardOutput = o
    p.standardError = e
    p.standardInput = FileHandle.nullDevice
    let sem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in sem.signal() }
    do { try p.run() } catch { return ("", "could not start: \(error.localizedDescription)", -1) }
    var od = Data(), ed = Data()
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { od = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    g.enter(); DispatchQueue.global().async { ed = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    var timedOut = false
    if sem.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        p.terminate()
        _ = sem.wait(timeout: .now() + 2)
    }
    _ = g.wait(timeout: .now() + 3)
    var err = String(data: ed, encoding: .utf8) ?? ""
    if timedOut { err += "\n(timed out after \(Int(timeout))s)" }
    return (String(data: od, encoding: .utf8) ?? "", err, p.terminationStatus)
}

func osa(_ lines: [String], timeout: Double = 30) -> (String, String, Int32) {
    var argv: [String] = []
    for l in lines { argv += ["-e", l] }
    let r = runProc("/usr/bin/osascript", argv, timeout: timeout)
    return (r.out.trimmingCharacters(in: .whitespacesAndNewlines), r.err.trimmingCharacters(in: .whitespacesAndNewlines), r.code)
}

func httpReq(_ urlStr: String, method: String, headers: [String: String], body: String?, timeout: Double) -> (Int, String) {
    guard let url = URL(string: urlStr) else { return (0, "bad url") }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    if let b = body { req.httpBody = b.data(using: .utf8) }
    var out = ""
    var code = 0
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let d = data { out = String(data: d.prefix(2_000_000), encoding: .utf8) ?? "" }
        else if let e = err { out = e.localizedDescription }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 2)
    return (code, out)
}

final class SpotWin: NSWindow {
    override var canBecomeKey: Bool { return true }
    override var canBecomeMain: Bool { return true }
}
final class SpotBlack: NSView {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { return true }
}
final class WV: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { return true }
}

final class Shatisfy: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var wins: [NSWindow] = []
    var wv: WKWebView?
    var on = false
    var obs: NSObjectProtocol?
    var lastWake = Date.distantPast
    var activity: NSObjectProtocol?
    var caff: Process?

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(atPath: DATA, withIntermediateDirectories: true)
        NSApp.applicationIconImage = makeIcon()
        buildMenu()
        show()
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .scrollWheel]) { [weak self] e in
            guard let s = self, s.on, let v = s.wv else { return e }
            let now = Date()
            let mag: Double = e.type == .mouseMoved ? Double(abs(e.deltaX) + abs(e.deltaY)) : 99
            if mag >= 99 || now.timeIntervalSince(s.lastWake) > 0.03 {
                s.lastWake = now
                v.evaluateJavaScript("window.wake&&wake(\(mag))", completionHandler: nil)
            }
            return e
        }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            if e.keyCode == 63 && e.modifierFlags.contains(.function) { self?.hide() }
            return e
        }
    }

    func buildMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let sub = NSMenu()
        sub.addItem(withTitle: "Quit Shatisfy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub
        NSApp.mainMenu = main
    }

    func makeIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 512, height: 512))
        img.lockFocus()
        let path = NSBezierPath(roundedRect: NSRect(x: 40, y: 40, width: 432, height: 432), xRadius: 96, yRadius: 96)
        NSGradient(starting: NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.21, alpha: 1), ending: NSColor.black)?.draw(in: path, angle: -90)
        let pts: [(CGFloat, CGFloat)] = [(150, 160), (230, 270), (310, 220), (370, 340), (200, 370)]
        let line = NSBezierPath()
        for (i, p) in pts.enumerated() { if i == 0 { line.move(to: NSPoint(x: p.0, y: p.1)) } else { line.line(to: NSPoint(x: p.0, y: p.1)) } }
        NSColor(calibratedWhite: 1, alpha: 0.35).setStroke()
        line.lineWidth = 3
        line.stroke()
        NSColor(calibratedRed: 0.84, green: 0.89, blue: 1, alpha: 1).setFill()
        for p in pts { NSBezierPath(ovalIn: NSRect(x: p.0 - 9, y: p.1 - 9, width: 18, height: 18)).fill() }
        img.unlockFocus()
        return img
    }

    func keepAwake() {
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Shatisfy is on screen")
        }
        if caff == nil {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            p.arguments = ["-d", "-i", "-w", String(ProcessInfo.processInfo.processIdentifier)]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil { caff = p }
        }
    }

    func show() {
        if on { return }
        on = true
        keepAwake()
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        NSApp.activate(ignoringOtherApps: true)
        let screens = NSScreen.screens
        if screens.isEmpty { NSApp.terminate(nil); return }
        let primary = NSScreen.main ?? screens[0]
        let lvl = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        for sc in screens {
            let w: NSWindow
            if sc == primary {
                let sw = SpotWin(contentRect: sc.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                let conf = WKWebViewConfiguration()
                conf.userContentController.add(self, name: "native")
                let v = WV(frame: NSRect(origin: .zero, size: sc.frame.size), configuration: conf)
                v.setValue(false, forKey: "drawsBackground")
                v.autoresizingMask = [.width, .height]
                v.navigationDelegate = self
                sw.acceptsMouseMovedEvents = true
                sw.contentView = v
                wv = v
                loadPage(v)
                w = sw
            } else {
                let bw = NSWindow(contentRect: sc.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                let b = SpotBlack(frame: NSRect(origin: .zero, size: sc.frame.size))
                bw.contentView = b
                w = bw
            }
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.isOpaque = true
            w.hasShadow = false
            w.level = lvl
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            w.setFrame(sc.frame, display: true)
            w.alphaValue = 0
            w.orderFrontRegardless()
            wins.append(w)
        }
        wins.first?.makeKey()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            for w in self.wins { w.animator().alphaValue = 1 }
        }, completionHandler: nil)
        obs = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.raise() }
    }

    func loadPage(_ v: WKWebView) {
        if let path = Bundle.main.path(forResource: "spot", ofType: "html"),
           let html = try? String(contentsOfFile: path, encoding: .utf8) {
            v.loadHTMLString(html, baseURL: URL(string: "http://localhost")!)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loadPage(webView) }

    func raise() {
        guard on else { return }
        let lvl = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        for w in wins { w.level = lvl; w.orderFrontRegardless() }
        wins.first?.makeKey()
    }

    func hide() {
        guard on else { return }
        on = false
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        caff?.terminate()
        if let o = obs { NotificationCenter.default.removeObserver(o); obs = nil }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            for w in self.wins { w.animator().alphaValue = 0 }
        }, completionHandler: { NSApp.terminate(nil) })
    }

    func reply(_ id: Int, _ v: String) {
        guard let v0 = wv else { return }
        let s = jsonString(["id": id, "v": v] as [String: Any])
        DispatchQueue.main.async { v0.evaluateJavaScript("Spot.reply(\(s))", completionHandler: nil) }
    }

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let b = message.body as? [String: Any] else { return }
        let cmd = (b["cmd"] as? String) ?? ""
        let id = (b["id"] as? Int) ?? 0
        switch cmd {
        case "exit":
            hide()
        case "load":
            let s = (try? String(contentsOfFile: DATA + "/spot.json", encoding: .utf8)) ?? "{}"
            reply(id, s)
        case "save":
            if let s = b["data"] as? String {
                let p = DATA + "/spot.json"
                try? s.write(toFile: p, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
            }
        case "np":
            DispatchQueue.global(qos: .userInitiated).async {
                let pg = runProc("/usr/bin/pgrep", ["-x", "Spotify"], timeout: 2)
                if pg.code != 0 { self.reply(id, "OFF"); return }
                let lines = [
                    "tell application \"Spotify\"",
                    "if player state is stopped then return \"IDLE\"",
                    "set t to current track",
                    "set aw to \"\"",
                    "try",
                    "set aw to artwork url of t",
                    "end try",
                    "set su to \"\"",
                    "try",
                    "set su to spotify url of t",
                    "end try",
                    "return (name of t) & tab & (artist of t) & tab & (album of t) & tab & (duration of t) & tab & (player position) & tab & (player state as text) & tab & su & tab & aw & tab & (sound volume) & tab & (shuffling as text) & tab & (repeating as text)",
                    "end tell"
                ]
                let r = osa(lines, timeout: 5)
                self.reply(id, r.2 == 0 ? r.0 : "ERR:" + r.1)
            }
        case "launch":
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                let cands = ["/Applications/Spotify.app", HOME + "/Applications/Spotify.app"]
                guard let p = cands.first(where: { fm.fileExists(atPath: $0) }) else { self.reply(id, "MISSING"); return }
                if runProc("/usr/bin/pgrep", ["-x", "Spotify"], timeout: 2).code != 0 {
                    _ = runProc("/usr/bin/open", ["-g", "-j", "-a", p], timeout: 10)
                }
                self.reply(id, "OK")
            }
        case "http":
            let url = (b["url"] as? String) ?? ""
            let method = (b["method"] as? String) ?? "GET"
            let headers = (b["headers"] as? [String: String]) ?? [:]
            let body = b["body"] as? String
            DispatchQueue.global(qos: .userInitiated).async {
                let r = httpReq(url, method: method, headers: headers, body: body, timeout: 14)
                self.reply(id, jsonString(["status": r.0, "body": r.1] as [String: Any]))
            }
        case "sh":
            let command = (b["command"] as? String) ?? ""
            let secs = (b["timeout"] as? NSNumber)?.doubleValue ?? 30
            DispatchQueue.global(qos: .userInitiated).async {
                let r = runProc("/bin/zsh", ["-c", command], timeout: secs)
                self.reply(id, r.out.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        case "open":
            if let u = b["url"] as? String, let url = URL(string: u) {
                for w in wins { w.level = .normal }
                NSWorkspace.shared.open(url)
            }
            reply(id, "ok")
        case "idle":
            NSCursor.setHiddenUntilMouseMoves(true)
            reply(id, "ok")
        case "img":
            let u = (b["url"] as? String) ?? ""
            DispatchQueue.global(qos: .userInitiated).async {
                guard u.hasPrefix("https://"), let url = URL(string: u) else { self.reply(id, ""); return }
                let req = URLRequest(url: url, timeoutInterval: 10)
                var out = ""
                let sem = DispatchSemaphore(value: 0)
                URLSession.shared.dataTask(with: req) { data, resp, _ in
                    if let d = data, d.count < 3_000_000, (resp as? HTTPURLResponse)?.statusCode == 200 {
                        out = "data:" + (resp?.mimeType ?? "image/jpeg") + ";base64," + d.base64EncodedString()
                    }
                    sem.signal()
                }.resume()
                _ = sem.wait(timeout: .now() + 12)
                self.reply(id, out)
            }
        case "front":
            NSApp.activate(ignoringOtherApps: true)
            raise()
            reply(id, "ok")
        default:
            break
        }
    }
}

let shatisfyApp = NSApplication.shared
let shatisfyDelegate = Shatisfy()
shatisfyApp.delegate = shatisfyDelegate
shatisfyApp.setActivationPolicy(.regular)
shatisfyApp.run()
SH_SWIFT_EOF

cat > "$APP/Contents/Resources/spot.html" <<'SH_SPOT_EOF'
<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<style>
*{box-sizing:border-box;margin:0;padding:0}
:root{--ac:#9db4ff}
html,body{width:100%;height:100%;background:#000;overflow:hidden;font-family:-apple-system,"SF Pro Display","SF Pro Text",Helvetica,Arial,sans-serif;color:#fff;user-select:none;-webkit-user-select:none}
body.idle,body.idle *{cursor:none!important}
canvas{position:fixed;inset:0;width:100%;height:100%;display:block}
.glass{background:rgba(12,12,18,.55);border:1px solid rgba(255,255,255,.1);backdrop-filter:blur(28px) saturate(1.7);-webkit-backdrop-filter:blur(28px) saturate(1.7);box-shadow:0 14px 50px rgba(0,0,0,.5),inset 0 1px 0 rgba(255,255,255,.07)}
.ui{transition:opacity .8s ease}
body.idle .ui{opacity:0;pointer-events:none}
#hint{position:fixed;left:50%;bottom:34px;transform:translateX(-50%);font-size:12px;letter-spacing:.16em;text-transform:uppercase;color:rgba(255,255,255,.5);transition:opacity 1.6s;pointer-events:none;text-align:center;line-height:1.9;z-index:5}
#toast{position:fixed;left:50%;top:44px;transform:translateX(-50%) translateY(-8px);padding:10px 20px;border-radius:999px;background:rgba(16,16,22,.78);border:1px solid rgba(255,255,255,.14);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);font-size:14px;opacity:0;transition:opacity .3s,transform .3s;pointer-events:none;z-index:30;white-space:nowrap}
#toast.on{opacity:1;transform:translateX(-50%) translateY(0)}
#top{position:fixed;top:22px;left:50%;transform:translateX(-50%);display:flex;align-items:center;gap:12px;padding:9px 16px;border-radius:999px;z-index:10;white-space:nowrap}
button{font:inherit;color:#fff;background:rgba(255,255,255,.08);border:1px solid rgba(255,255,255,.12);border-radius:999px;padding:6px 13px;font-size:13px;cursor:pointer;transition:background .2s,transform .1s,color .2s}
button:hover{background:rgba(255,255,255,.18)}button:active{transform:scale(.95)}
.sw{width:18px;height:18px;border-radius:50%;border:2px solid transparent;padding:0;cursor:pointer;flex:none}
.sw:hover{transform:scale(1.15)}
.sw.on{border-color:#fff;transform:scale(1.18);box-shadow:0 0 14px -2px var(--ac)}
#sws{display:flex;gap:9px;align-items:center}
.sep{width:1px;height:20px;background:rgba(255,255,255,.14)}
.ib{width:34px;height:34px;border-radius:50%;padding:0;display:grid;place-items:center;background:transparent;border:none;color:rgba(255,255,255,.78)}
.ib:hover{background:rgba(255,255,255,.12);color:#fff}
.ib svg{width:20px;height:20px;fill:currentColor}
.ib.on{color:var(--ac)}
#player{position:fixed;left:50%;bottom:26px;transform:translateX(-50%);width:min(1060px,95vw);display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.55fr) minmax(0,1fr);align-items:center;gap:18px;padding:12px 20px;border-radius:22px;z-index:10}
#pl-left{display:flex;align-items:center;gap:12px;min-width:0}
#art{width:54px;height:54px;border-radius:8px;object-fit:cover;background:rgba(255,255,255,.08);flex:none;visibility:hidden;box-shadow:0 6px 20px rgba(0,0,0,.5)}
#ptw{min-width:0}
#pt{font-weight:600;font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
#pa{font-size:12px;color:rgba(255,255,255,.62);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
#lchip{font-size:10px;letter-spacing:.12em;text-transform:uppercase;margin-top:3px;color:rgba(255,255,255,.4)}
#lchip.ok{color:#7dffb0}#lchip.est{color:#ffd166}
#pl-mid{display:flex;flex-direction:column;gap:6px;min-width:0}
#tr{display:flex;justify-content:center;align-items:center;gap:12px}
#bPlay{width:44px;height:44px;background:#fff;color:#000}
#bPlay:hover{background:#fff;transform:scale(1.07)}
#bPlay svg{width:26px;height:26px}
#sk{display:flex;align-items:center;gap:10px;font-size:11px;color:rgba(255,255,255,.6);font-variant-numeric:tabular-nums}
#tc,#td{min-width:34px}#tc{text-align:right}
#pl-right{display:flex;align-items:center;justify-content:flex-end;gap:6px}
#rose{background:rgba(255,70,110,.22);border-color:rgba(255,90,125,.5);padding:6px 11px}
#rose:hover{background:rgba(255,70,110,.42)}
#rose.ok{background:rgba(60,200,120,.3);border-color:rgba(80,220,140,.6)}
.rng{-webkit-appearance:none;appearance:none;height:4px;border-radius:2px;background:linear-gradient(to right,var(--ac) var(--p,0%),rgba(255,255,255,.2) var(--p,0%));outline:none;cursor:pointer;flex:1;min-width:0}
.rng::-webkit-slider-thumb{-webkit-appearance:none;width:12px;height:12px;border-radius:50%;background:#fff;opacity:0;transition:opacity .15s}
.rng:hover::-webkit-slider-thumb,.rng:active::-webkit-slider-thumb{opacity:1}
#vol{flex:none;width:92px}
#panel,#lib{position:fixed;right:22px;top:80px;border-radius:18px;z-index:12;display:none}
#panel{flex-direction:column;gap:10px;padding:14px 18px;min-width:310px}
#panel.on,#lib.on{display:flex}
#panel label{display:flex;align-items:center;gap:12px;font-size:12px;color:rgba(255,255,255,.7);justify-content:space-between}
#panel input[type=range]{width:160px;accent-color:var(--ac)}
#sync{display:flex;align-items:center;gap:8px}
#sync span{min-width:54px;text-align:center;font-variant-numeric:tabular-nums}
#lib{bottom:150px;width:min(440px,42vw);flex-direction:column;overflow:hidden}
#libtabs{display:flex;gap:6px;padding:12px 12px 6px}
#libtabs button{flex:1;border:none;background:transparent}
#libtabs button.on{background:rgba(255,255,255,.18)}
#qwrap{padding:4px 12px 8px;display:flex}
#q{width:100%;padding:10px 14px;border-radius:12px;border:1px solid rgba(255,255,255,.2);background:rgba(0,0,0,.4);color:#fff;font-size:14px;outline:none;user-select:text;-webkit-user-select:text}
#rows{flex:1;overflow-y:auto;padding:4px 8px 12px}
#rows::-webkit-scrollbar{width:8px}#rows::-webkit-scrollbar-thumb{background:rgba(255,255,255,.18);border-radius:4px}
.rh{font-size:11px;letter-spacing:.14em;text-transform:uppercase;color:rgba(255,255,255,.45);padding:12px 8px 4px}
.row{display:grid;grid-template-columns:44px minmax(0,1fr) auto;gap:12px;align-items:center;padding:6px 8px;border-radius:10px;cursor:pointer}
.row:hover{background:rgba(255,255,255,.1)}
.row img{width:44px;height:44px;border-radius:6px;object-fit:cover;background:rgba(255,255,255,.08)}
.row img.rd{border-radius:50%}
.row .a{font-size:13.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.row .b{font-size:12px;color:rgba(255,255,255,.55);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.row .qb{padding:4px 10px;opacity:0}.row:hover .qb{opacity:1}
.empty{padding:28px 16px;text-align:center;color:rgba(255,255,255,.55);font-size:13px;line-height:1.7}
#modal{position:fixed;inset:0;display:none;align-items:center;justify-content:center;background:rgba(0,0,0,.72);z-index:40}
#modal.on{display:flex}
#card{width:min(520px,90vw);background:rgba(22,22,30,.94);border:1px solid rgba(255,255,255,.14);border-radius:20px;padding:26px 28px;line-height:1.55;font-size:14px;box-shadow:0 20px 80px #000}
#card h2{font-size:19px;margin-bottom:10px;font-weight:600}
#card ol{padding-left:20px;margin:10px 0 14px;color:rgba(255,255,255,.82)}
#card code{background:rgba(255,255,255,.1);padding:2px 7px;border-radius:6px;font-size:12.5px;user-select:text;-webkit-user-select:text}
#card input{width:100%;padding:10px 14px;border-radius:12px;border:1px solid rgba(255,255,255,.2);background:rgba(0,0,0,.4);color:#fff;font-size:14px;margin:6px 0 14px;outline:none;user-select:text;-webkit-user-select:text}
#card .row2{display:flex;gap:10px;flex-wrap:wrap}
#cmsg{margin-top:12px;font-size:13px;color:rgba(255,255,255,.65);min-height:18px}

#handle{position:fixed;top:26px;left:30px;z-index:10;font-size:14px;font-weight:500;letter-spacing:.14em;color:rgba(255,255,255,.82);text-shadow:0 2px 14px rgba(0,0,0,.7);pointer-events:none}
</style></head><body class="idle">
<canvas id="cv"></canvas>
<div id="handle" class="ui">@shastolen</div>
<div id="hint"></div><div id="toast"></div>

<div id="top" class="glass ui">
 <span id="sws"></span>
 <span class="sep"></span>
 <button class="ib" id="bLib" title="Search &amp; library (S)"></button>
 <button class="ib" id="gear" title="Settings"><svg viewBox="0 0 24 24"><path d="M19.4 13a7.7 7.7 0 000-2l2.1-1.6a.5.5 0 00.1-.6l-2-3.5a.5.5 0 00-.6-.2l-2.5 1a7.3 7.3 0 00-1.7-1L14.4 2.5a.5.5 0 00-.5-.4h-4a.5.5 0 00-.5.4L9 5.1a7.3 7.3 0 00-1.7 1l-2.5-1a.5.5 0 00-.6.2l-2 3.5a.5.5 0 00.1.6L4.6 11a7.7 7.7 0 000 2l-2.1 1.6a.5.5 0 00-.1.6l2 3.5c.1.2.4.3.6.2l2.5-1c.5.4 1.1.7 1.7 1l.4 2.6c0 .2.3.4.5.4h4c.3 0 .5-.2.5-.4l.4-2.6c.6-.3 1.2-.6 1.7-1l2.5 1c.2.1.5 0 .6-.2l2-3.5a.5.5 0 00-.1-.6L19.4 13zM12 15.5a3.5 3.5 0 110-7 3.5 3.5 0 010 7z"/></svg></button>
</div>

<div id="panel" class="glass ui">
 <label>Star density <input type="range" id="rDen" min="0.3" max="2" step="0.05"></label>
 <label>Glow <input type="range" id="rGlow" min="0.3" max="2" step="0.05"></label>
 <label>Text size <input type="range" id="rTxt" min="0.8" max="1.3" step="0.05"></label>
 <label>Shooting stars <input type="checkbox" id="cShoot"></label>
 <label>Song title card <input type="checkbox" id="cCard"></label>
 <label>Lyrics timing (this song) <span id="sync"><button id="oMinus" class="ib">−</button><span id="oVal">0.0s</span><button id="oPlus" class="ib">+</button></span></label>
</div>

<div id="lib" class="glass ui">
 <div id="libtabs"><button data-t="search" class="on">Search</button><button data-t="pl">Playlists</button><button data-t="liked">Liked</button></div>
 <div id="qwrap"><input id="q" placeholder="Songs, artists, albums, playlists" spellcheck="false" autocomplete="off"></div>
 <div id="rows"></div>
</div>

<div id="player" class="glass ui">
 <div id="pl-left"><img id="art" alt=""><div id="ptw"><div id="pt"></div><div id="pa"></div><div id="lchip"></div></div></div>
 <div id="pl-mid">
  <div id="tr">
   <button class="ib" id="bShuf" title="Shuffle"></button>
   <button class="ib" id="bPrev" title="Previous ( [ )"></button>
   <button class="ib" id="bPlay" title="Play / pause (space)"></button>
   <button class="ib" id="bNext" title="Next ( ] )"></button>
   <button class="ib" id="bRep" title="Repeat"></button>
  </div>
  <div id="sk"><span id="tc">0:00</span><input type="range" class="rng" id="seek" min="0" max="1000" value="0"><span id="td">0:00</span></div>
 </div>
 <div id="pl-right">
  <button class="ib" id="bLike" title="Liked Songs (F)"></button>
  <button id="rose" title="Add the playing song to your 🌹 playlist (P)">🌹</button>
  <button class="ib" id="bMute" title="Mute (M)"></button>
  <input type="range" class="rng" id="vol" min="0" max="100" value="50">
 </div>
</div>

<div id="modal"><div id="card">
 <h2>Connect Spotify <span style="opacity:.5;font-weight:400">· one time</span></h2>
 <span id="cwhy">Search, playlists, liked songs and the 🌹 button use Spotify’s Web API, which needs a free developer app:</span>
 <ol>
  <li>Open the dashboard and create an app (any name). Tick <b>Web API</b>.</li>
  <li>Add this Redirect URI: <code>http://127.0.0.1:8888/callback</code></li>
  <li>Paste the app’s <b>Client ID</b> here:</li>
 </ol>
 <input id="cid" placeholder="Client ID" spellcheck="false" autocomplete="off">
 <div class="row2"><button id="mDash">Open dashboard</button><button id="mCopy">Copy redirect URI</button><button id="mGo" style="background:rgba(255,70,110,.3)">Connect</button><button id="mX">Cancel</button></div>
 <div id="cmsg"></div>
</div></div>
<script>
'use strict';
/* ═══════════════ native bridge ═══════════════ */
let seq=1;const pend={};
const Spot={reply(o){const f=pend[o.id];if(f){delete pend[o.id];f(o.v)}}};
window.Spot=Spot;
function bridge(msg,tmo){return new Promise(res=>{const id=seq++;pend[id]=res;msg.id=id;
 try{webkit.messageHandlers.native.postMessage(msg)}catch(e){delete pend[id];res(null);return}
 setTimeout(()=>{if(pend[id]){delete pend[id];res(null)}},tmo||20000)})}
async function http(url,method,headers,body){
 const r=await bridge({cmd:'http',url,method:method||'GET',headers:headers||{},body:body==null?null:body},25000);
 if(!r)return{status:0,body:''};try{return JSON.parse(r)}catch(e){return{status:0,body:String(r)}}}
const sh=(command,secs)=>bridge({cmd:'sh',command,timeout:secs||30},(secs||30)*1000+8000);
const enc=encodeURIComponent;
const $=id=>document.getElementById(id);

/* ═══════════════ settings ═══════════════ */
let S={pl:0,den:1,glow:1,txt:1,shoot:true,card:true,offset:0,toff:{},clientId:'',refresh:'',scopeV:0,playlistId:'',added:{},lastVol:60};
let saveT=null;
function save(){clearTimeout(saveT);saveT=setTimeout(()=>{try{webkit.messageHandlers.native.postMessage({cmd:'save',data:JSON.stringify(S)})}catch(e){}},400)}

/* ═══════════════ math + colour ═══════════════ */
const clamp=(x,a,b)=>Math.max(a,Math.min(b,x));
const lerp=(a,b,t)=>a+(b-a)*t;
const smooth=(a,b,x)=>{const t=clamp((x-a)/(b-a),0,1);return t*t*(3-2*t)};
const ease=t=>t<.5?2*t*t:1-Math.pow(-2*t+2,2)/2;
function rnd(seed){let a=(seed>>>0)||1;return()=>{a|=0;a=a+0x6D2B79F5|0;let t=Math.imul(a^a>>>15,1|a);t=t+Math.imul(t^t>>>7,61|t)^t;return((t^t>>>14)>>>0)/4294967296}}
function hashStr(s){let h=2166136261;s=String(s);for(let i=0;i<s.length;i++){h^=s.charCodeAt(i);h=Math.imul(h,16777619)}return h>>>0}
function hex2rgb(c){c=c.replace('#','');if(c.length===3)c=c.split('').map(x=>x+x).join('');return[parseInt(c.slice(0,2),16),parseInt(c.slice(2,4),16),parseInt(c.slice(4,6),16)]}
function rgb2hsl(r,g,b){r/=255;g/=255;b/=255;const mx=Math.max(r,g,b),mn=Math.min(r,g,b),l=(mx+mn)/2;let h=0,s=0;
 if(mx!==mn){const d=mx-mn;s=l>.5?d/(2-mx-mn):d/(mx+mn);h=mx===r?(g-b)/d+(g<b?6:0):mx===g?(b-r)/d+2:(r-g)/d+4;h*=60}return[h,s,l]}
function hsl2rgb(h,s,l){h=(((h%360)+360)%360)/360;if(s===0){const v=Math.round(l*255);return[v,v,v]}
 const q=l<.5?l*(1+s):l+s-l*s,p=2*l-q;
 const f=t=>{if(t<0)t+=1;if(t>1)t-=1;if(t<1/6)return p+(q-p)*6*t;if(t<.5)return q;if(t<2/3)return p+(q-p)*(2/3-t)*6;return p};
 return[Math.round(f(h+1/3)*255),Math.round(f(h)*255),Math.round(f(h-1/3)*255)]}
const rgba=(c,a)=>'rgba('+(c[0]|0)+','+(c[1]|0)+','+(c[2]|0)+','+clamp(a,0,1).toFixed(3)+')';
const mixc=(a,b,t)=>[Math.round(lerp(a[0],b[0],t)),Math.round(lerp(a[1],b[1],t)),Math.round(lerp(a[2],b[2],t))];
const WHITE=[255,255,255];

/* ═══════════════ palettes ═══════════════ */
function buildPal(name,c1,c2){
 const h=rgb2hsl(c1[0],c1[1],c1[2])[0];
 const p={n:name,c1,c2,bgA:hsl2rgb(h,.55,.014),bgB:hsl2rgb(h,.5,.055),ramp:[]};
 for(let i=0;i<8;i++)p.ramp.push(mixc(c1,c2,i/7));
 return p}
const PRESETS=[['Midnight','#6f8cff','#b48bff'],['Rose','#ff4d79','#ffa2b8'],['Gold','#ffb627','#ff7a45'],['Aurora','#2dffb2','#4cb8ff'],
 ['Ice','#4cd8ff','#a9b8ff'],['Ember','#ff6a2b','#ffc15e'],['Vapor','#c04bff','#ff6ad5'],['Mono','#d7dcea','#8d96ad']];
const PALS=[null].concat(PRESETS.map(p=>buildPal(p[0],hex2rgb(p[1]),hex2rgb(p[2]))));
PALS.push(Object.assign(buildPal('Prism',[110,140,255],[200,120,255]),{prism:true}));
const PRISM_IDX=PALS.length-1;
const PR={};
function prismRamp(step){step=((step%24)+24)%24;if(PR[step])return PR[step];const h=step*15,a=hsl2rgb(h,.85,.62),b=hsl2rgb(h+70,.85,.66),r=[];for(let i=0;i<8;i++)r.push(mixc(a,b,i/7));return PR[step]=r}
const rampNow=t=>pal().prism?prismRamp(Math.round((t*7%360)/15)):pal().ramp;
const rampFor=l=>pal().prism?prismRamp(Math.round((((l.t!==undefined?l.t:performance.now()/1000)*7)%360)/15)):pal().ramp;
let AUTO=null;
function pal(){return S.pl>0&&PALS[S.pl]?PALS[S.pl]:(AUTO||PALS[1])}
function paletteFromImage(im){
 try{
  const c=mk(32,32),g=c.getContext('2d');g.drawImage(im,0,0,32,32);const d=g.getImageData(0,0,32,32).data;
  const bins=[];for(let i=0;i<24;i++)bins.push({w:0,r:0,g:0,b:0,i});let tot=0;
  for(let i=0;i<d.length;i+=4){const hs=rgb2hsl(d[i],d[i+1],d[i+2]);const w=hs[1]*hs[1]*(1-Math.abs(hs[2]-.5)*1.7);if(w<=0.02)continue;
   const B=bins[Math.floor(hs[0]/15)%24];B.w+=w;B.r+=d[i]*w;B.g+=d[i+1]*w;B.b+=d[i+2]*w;tot+=w}
  if(tot<2.5)return buildPal('Art',[196,210,240],[128,150,210]);
  const sorted=bins.filter(B=>B.w>0).sort((a,b)=>b.w-a.w);
  const col=B=>{const hs=rgb2hsl(B.r/B.w,B.g/B.w,B.b/B.w);return hsl2rgb(hs[0],clamp(hs[1]*1.1+.12,.55,.95),clamp(hs[2],.58,.72))};
  const A=sorted[0],c1=col(A);
  const B2=sorted.find(B=>{const dh=Math.min(Math.abs(B.i-A.i),24-Math.abs(B.i-A.i));return dh>=3&&B.w>A.w*.18});
  const c2=B2?col(B2):hsl2rgb(rgb2hsl(c1[0],c1[1],c1[2])[0]+38,.75,.7);
  return buildPal('Art',c1,c2)
 }catch(e){return null}}

/* ═══════════════ canvas + sprite helpers ═══════════════ */
function mk(w,h){const c=document.createElement('canvas');c.width=w;c.height=h;return c}
const SPR={};
function glow(c){const k=c[0]+','+c[1]+','+c[2];let s=SPR[k];if(s)return s;
 const n=128,cv2=mk(n,n),g=cv2.getContext('2d');const gr=g.createRadialGradient(n/2,n/2,0,n/2,n/2,n/2);const w=mixc(c,WHITE,.78);
 gr.addColorStop(0,rgba(w,1));gr.addColorStop(.07,rgba(w,.92));gr.addColorStop(.17,rgba(c,.5));gr.addColorStop(.38,rgba(c,.15));gr.addColorStop(.7,rgba(c,.04));gr.addColorStop(1,rgba(c,0));
 g.fillStyle=gr;g.fillRect(0,0,n,n);return SPR[k]=cv2}
function soft(c){const k='f'+c[0]+','+c[1]+','+c[2];let s=SPR[k];if(s)return s;
 const n=96,cv2=mk(n,n),g=cv2.getContext('2d');const gr=g.createRadialGradient(n/2,n/2,0,n/2,n/2,n/2);
 gr.addColorStop(0,rgba(c,.55));gr.addColorStop(.55,rgba(c,.28));gr.addColorStop(.85,rgba(c,.1));gr.addColorStop(1,rgba(c,0));
 g.fillStyle=gr;g.fillRect(0,0,n,n);return SPR[k]=cv2}
function spike(c,vert){const k='s'+(vert?'v':'h')+c[0]+','+c[1]+','+c[2];let s=SPR[k];if(s)return s;
 const W_=256,H_=32,cv2=mk(vert?H_:W_,vert?W_:H_),g=cv2.getContext('2d');
 const h=mk(W_,H_),hg=h.getContext('2d');const lg=hg.createLinearGradient(0,0,W_,0);const w=mixc(c,WHITE,.7);
 lg.addColorStop(0,rgba(c,0));lg.addColorStop(.38,rgba(c,.4));lg.addColorStop(.5,rgba(w,1));lg.addColorStop(.62,rgba(c,.4));lg.addColorStop(1,rgba(c,0));
 hg.fillStyle=lg;hg.fillRect(0,0,W_,H_);hg.globalCompositeOperation='destination-in';
 const vg=hg.createLinearGradient(0,0,0,H_);vg.addColorStop(0,'rgba(0,0,0,0)');vg.addColorStop(.4,'rgba(0,0,0,0)');vg.addColorStop(.5,'rgba(0,0,0,1)');vg.addColorStop(.6,'rgba(0,0,0,0)');vg.addColorStop(1,'rgba(0,0,0,0)');
 hg.fillStyle=vg;hg.fillRect(0,0,W_,H_);
 if(vert){g.translate(H_/2,W_/2);g.rotate(Math.PI/2);g.drawImage(h,-W_/2,-H_/2)}else g.drawImage(h,0,0);
 return SPR[k]=cv2}
function clearSprites(){for(const k in SPR)delete SPR[k]}

/* value noise + fbm (nebula) */
function vnoise(x,y,sd){const xi=Math.floor(x),yi=Math.floor(y),xf=x-xi,yf=y-yi,u=xf*xf*(3-2*xf),v=yf*yf*(3-2*yf);
 const h=(i,j)=>{let n=Math.imul(i,374761393)+Math.imul(j,668265263)+Math.imul(sd,1442695041)|0;n=Math.imul(n^(n>>>13),1274126177);return((n^(n>>>16))>>>0)/4294967295};
 return lerp(lerp(h(xi,yi),h(xi+1,yi),u),lerp(h(xi,yi+1),h(xi+1,yi+1),u),v)}
function fbm(x,y,sd){let a=.5,f=1,s=0;for(let o=0;o<5;o++){s+=a*vnoise(x*f,y*f,sd+o*17);f*=2.03;a*=.5}return s}
function genNebula(p,seed){
 const w=320,h=180,c=mk(w,h),g=c.getContext('2d'),img=g.createImageData(w,h),d=img.data,sd=(seed%9973)|0;
 for(let y=0;y<h;y++)for(let x=0;x<w;x++){
  const nx=x/w*3.1,ny=y/h*1.9;
  const wx=fbm(nx+3.1,ny+1.7,sd+5)*1.7,wy=fbm(nx+8.3,ny+2.9,sd+9)*1.7;
  const a1=smooth(.40,.88,fbm(nx+wx*.55,ny+wy*.35,sd));
  const a2=smooth(.44,.9,fbm(nx*1.15+5.2+wy*.4,ny*1.15+1.3+wx*.3,sd+40));
  const dust=1-.55*smooth(.5,.85,fbm(nx*1.8+wx,ny*1.8,sd+77));
  const ty=y/h,vg=Math.sin(Math.PI*clamp(x/w,0,1))*.55+.45;
  const i=(y*w+x)*4;
  for(let ch=0;ch<3;ch++){
   const base=lerp(p.bgB[ch],p.bgA[ch],ty);
   d[i+ch]=clamp(base+(p.c1[ch]*a1*.36+p.c2[ch]*a2*.3)*dust*vg,0,255)}
  d[i+3]=255}
 g.putImageData(img,0,0);return c}

/* ═══════════════ now playing ═══════════════ */
let NP={state:'off',title:'',artist:'',album:'',dur:0,url:'',art:'',vol:50,shuf:false,rep:false,key:'',err:''};
let posBase=0,posAt=0,artImg=null,artUrl='',polling=false,pollT=null,launchState='',launchTries=0,launchAt=0,volHold=0;
let LY={real:[],synced:false,ws:false,approx:false,status:'none',key:''};
let trackAt=0;
const LCACHE={};
function offs(){return(S.offset||0)+((S.toff&&S.toff[NP.key])||0)}
function rawPos(){const e=NP.state==='playing'?(performance.now()-posAt)/1000:0;let p=posBase+e;if(NP.dur)p=Math.min(p,NP.dur);return Math.max(0,p)}
function curPos(){return Math.max(0,rawPos()+offs())}
function parseNP(s){
 if(!s||s==='OFF')return{state:'off'};
 if(s==='IDLE')return{state:'idle'};
 if(s.indexOf('ERR:')===0)return{state:'err',err:s.slice(4)};
 const p=s.split('\t');if(p.length<7)return{state:'off'};
 const num=x=>parseFloat(String(x).replace(',','.'))||0;let d=num(p[3]);if(d>5000)d/=1000;
 return{title:p[0],artist:p[1],album:p[2],dur:d,pos:num(p[4]),state:/play/i.test(p[5])?'playing':'paused',url:p[6],art:(p[7]||'').trim(),vol:p[8]!==undefined?num(p[8]):NP.vol,shuf:/true/i.test(p[9]||''),rep:/true/i.test(p[10]||'')}}
async function launchSpotify(){launchAt=Date.now();const r=await bridge({cmd:'launch'},15000);launchState=r||'';return launchState}
function maybeLaunch(){if(launchState==='MISSING')return;if(Date.now()-launchAt>12000&&launchTries<6){launchTries++;launchSpotify()}}
const EMPTY_LY=()=>({real:[],synced:false,ws:false,approx:false,status:'none',key:''});
async function poll(){
 if(polling)return;polling=true;
 let r=null;try{r=await bridge({cmd:'np'},8000)}catch(e){}
 const t1=performance.now();polling=false;
 const n=parseNP(r);
 if(n.state==='off'||n.state==='idle'||n.state==='err'){
  NP.state=n.state;NP.err=n.err||'';
  if(n.state!=='err'&&NP.title){NP.title='';NP.artist='';NP.album='';NP.dur=0;NP.url='';NP.art='';NP.key='';LY=EMPTY_LY();artUrl='';artImg=null;trackAt=performance.now();buildTitleCard()}
  if(n.state==='off')maybeLaunch();
  schedulePoll();return}
 const key=n.url||n.title+'|'+n.artist;const changed=key!==NP.key;
 const mine=n.pos+0.04,est=rawPos();
 if(changed||NP.state!=='playing'||n.state!=='playing'||Math.abs(est-mine)>0.3){posBase=mine;posAt=t1}
 const vol=Date.now()<volHold?NP.vol:n.vol;
 NP={state:n.state,title:n.title,artist:n.artist,album:n.album,dur:n.dur,url:n.url,art:n.art,key,vol,shuf:n.shuf,rep:n.rep,err:''};
 if(changed){trackAt=performance.now();buildTitleCard();loadLyrics();checkLiked();
  if(NP.art!==artUrl){artUrl=NP.art;artImg=null;loadArt(artUrl,key)}}
 schedulePoll()}
function schedulePoll(){clearTimeout(pollT);pollT=setTimeout(poll,NP.state==='playing'?700:1200)}
function pollNow(d){clearTimeout(pollT);pollT=setTimeout(poll,d||0)}
async function loadArt(url,key){
 if(!url)return;
 const src=await bridge({cmd:'img',url},15000);
 if(key!==NP.key||!src||String(src).indexOf('data:')!==0)return;
 const im=new Image();
 im.onload=()=>{if(key!==NP.key)return;artImg=im;const p=paletteFromImage(im);if(p){AUTO=p;if(S.pl===0)palChanged()}};
 im.src=src}

/* ═══════════════ text helpers ═══════════════ */
function cleanTitle(t){return String(t).replace(/\s*[-–]\s*(\d{4}\s*)?(remaster(ed)?|live|mono|stereo|version|radio edit|single|deluxe|bonus|from ).*$/i,'').replace(/\s*[\(\[][^\)\]]*(feat|ft\.|remaster|live|version|edit|mix|deluxe)[^\)\]]*[\)\]]/ig,'').trim()}
const normS=s=>String(s||'').toLowerCase().replace(/[^\p{L}\p{N}]/gu,'');
const strip=s=>String(s).replace(/[\s\u200b]/g,'');
const CJK=/[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af\u0e00-\u0e7f]/g;
function splitWords(text){
 const out=[];
 text.split(/\s+/).filter(Boolean).forEach(p=>{
  if(p.length>=5&&(p.match(CJK)||[]).length>=p.length*.6){
   let segs=null;
   try{if(window.Intl&&Intl.Segmenter)segs=Array.from(new Intl.Segmenter(undefined,{granularity:'word'}).segment(p)).filter(s=>s.isWordLike!==false).map(s=>s.segment)}catch(e){}
   if(!segs||segs.length<2){segs=[];for(let i=0;i<p.length;i+=2)segs.push(p.slice(i,i+2))}
   segs.forEach(s=>out.push(s))
  }else out.push(p)});
 let res=[];out.forEach(w=>{if(res.length&&/^[\p{P}\p{S}]+$/u.test(w))res[res.length-1]+=w;else res.push(w)});
 while(res.length>15){const m=[];for(let i=0;i<res.length;i+=2)m.push(res[i+1]!==undefined?res[i]+' '+res[i+1]:res[i]);res=m}
 return res.length?res:[text]}

/* ═══════════════ LRC + provider parsing ═══════════════ */
function parseLRC(txt){
 const out=[];
 String(txt||'').split(/\r?\n/).forEach(raw=>{
  const re=/\[(\d+):(\d+(?:[.,]\d+)?)\]/g;let m,ts=[];
  while((m=re.exec(raw)))ts.push(+m[1]*60+parseFloat(m[2].replace(',','.')));
  if(!ts.length)return;
  let body=raw.replace(/\[[^\]]*\]/g,''),tk=null;
  if(/<\d+:\d+(?:[.,]\d+)?>/.test(body)){
   tk=[];const r2=/<(\d+):(\d+(?:[.,]\d+)?)>([^<]*)/g;let mm;
   while((mm=r2.exec(body)))tk.push({t:+mm[1]*60+parseFloat(mm[2].replace(',','.')),s:mm[3]});
   body=body.replace(/<[^>]*>/g,'');
   if(!tk.length)tk=null}
  const text=body.replace(/\s+/g,' ').trim();
  ts.forEach(t=>out.push({t,text,tk}))});
 out.sort((a,b)=>a.t-b.t);return out}
const CREDIT=/^(作词|作曲|编曲|制作人?|混音|录音|词|曲|lyrics?|composer|producer|arranged|mixed|written)\s*[:：]/i;
/* NetEase "klyric": [startMs,durMs](offMs,durMs,0)word... */
function parseKLyric(txt){
 const out=[];
 String(txt||'').split(/\r?\n/).forEach(raw=>{
  const m=raw.match(/^\[(\d+),(\d+)\](.*)$/);if(!m)return;
  const start=+m[1],tks=[];const re=/\((\d+),(\d+)(?:,\d+)?\)([^()]*)/g;let x;
  while((x=re.exec(m[3])))tks.push({a:+x[1],d:+x[2],s:x[3]});
  if(!tks.length)return;
  const abs=tks[0].a>0&&Math.abs(tks[0].a-start)<=80;
  const tk=tks.map(k=>({t:(abs?k.a:start+k.a)/1000,d:k.d/1000,s:k.s}));
  const text=tk.map(k=>k.s).join('').replace(/\s+/g,' ').trim();
  if(!text||CREDIT.test(text))return;
  out.push({t:start/1000,text,tk})});
 out.sort((a,b)=>a.t-b.t);return out}
function parsePlainLRC(txt){return parseLRC(txt).filter(e=>!CREDIT.test(e.text))}

/* word tokens -> our word start times (absolute secs). tk: [{t,d?,s}] */
function alignTokens(words,tk){
 const tt=tk.map(x=>strip(x.s)),total=tt.reduce((a,s)=>a+s.length,0);
 const wl=words.map(w=>strip(w).length),wtot=wl.reduce((a,b)=>a+b,0);
 if(!total||!wtot||Math.abs(total-wtot)>Math.max(3,wtot*.35))return null;
 const starts=[];let c=0;tt.forEach(s=>{starts.push(c);c+=s.length});
 const out=[];let cur=0;
 words.forEach((w,k)=>{
  const pos=cur*(total/wtot);let ti=tt.length-1;
  for(let j=0;j<tt.length;j++){if(starts[j]+tt[j].length>pos+.001){ti=j;break}}
  const tok=tk[ti],nx=tk[ti+1],frac=tt[ti].length?clamp((pos-starts[ti])/tt[ti].length,0,1):0;
  const tEnd=nx?nx.t:tok.t+(tok.d||.5);
  out.push(tok.t+(Math.max(tEnd,tok.t)-tok.t)*frac);cur+=wl[k]});
 for(let k=1;k<out.length;k++)if(out[k]<out[k-1]+.03)out[k]=out[k-1]+.03;
 return out}

/* ═══════════════ finalize: words, timing, layout ═══════════════ */
function setWordTimes(l,gap){
 const n=l.words.length;
 if(l.tk&&l.tk.length){
  const wt=alignTokens(l.words,l.tk);
  if(wt){const last=l.tk[l.tk.length-1];l.wt=wt;l.we=clamp(Math.max(wt[n-1]+.3,last.t+(last.d||.5)),wt[n-1]+.2,Math.max(wt[n-1]+.2,l.endT));l.ws=true;return}}
 const chars=l.text.length,dur=Math.max(.8,Math.min(gap*.93,chars*.1+.9));
 const w=l.words.map(x=>.9+.5*Math.min(x.length,10)+(/[,;:]$/.test(x)?1.4:/[.!?…]$/.test(x)?2.2:0)),tot=w.reduce((a,b)=>a+b,0)||1;
 let c=0;l.wt=w.map(x=>{const t=l.t+dur*(c/tot);c+=x;return t});l.we=l.t+dur;l.ws=false}
function finalize(entries,estimated){
 const all=entries.slice().sort((a,b)=>a.t-b.t),real=[];
 all.forEach((e,i)=>{
  const nx=all[i+1];e.endT=nx?nx.t:Math.max(e.t+3,(NP.dur||e.t+5));
  if(!e.text)return;
  e.words=splitWords(e.text);setWordTimes(e,e.endT-e.t);real.push(e)});
 layoutAll(real);return real}

/* ═══════════════ layout (world coordinates) ═══════════════ */
const FONT='-apple-system,"SF Pro Display","Helvetica Neue",Helvetica,Arial,sans-serif';
const FW=44,CELLGAP=300;
const mctx=mk(8,8).getContext('2d');
const wordW=w=>{mctx.font='600 '+FW+'px '+FONT;return mctx.measureText(w).width};
function layoutLine(l,seed){
 const R=rnd(seed),n=l.words.length,gap=FW*.95,ws=l.words.map(wordW);
 const tot=ws.reduce((a,b)=>a+b,0)+gap*(n-1);
 let rows=[Array.from({length:n},(_,i)=>i)];
 if(tot>1750&&n>3){let acc=0,best=1,bd=1e9;for(let i=0;i<n-1;i++){acc+=ws[i]+gap;const d=Math.abs((acc-gap)-(tot-acc));if(d<bd){bd=d;best=i+1}}rows=[rows[0].slice(0,best),rows[0].slice(best)]}
 const pts=new Array(n);let minX=1e9,maxX=-1e9,minY=1e9,maxY=-1e9;
 rows.forEach((idx,ri)=>{
  let x=0,y=0;const xs=[],ys=[];
  idx.forEach((k,j)=>{if(j>0)x+=(ws[idx[j-1]]+ws[k])/2+gap*(.9+R()*.35);y=y*.72+(R()-.5)*FW*2.4;y=clamp(y,-FW*1.6,FW*1.6);xs.push(x);ys.push(y)});
  const cxr=(xs[0]-ws[idx[0]]/2+xs[xs.length-1]+ws[idx[idx.length-1]]/2)/2,rowDX=ri?(R()-.5)*FW*3:0,rowDY=ri*FW*4.4;
  idx.forEach((k,j)=>{
   const pv=j>0?ys[j-1]:null,nx_=j<idx.length-1?ys[j+1]:null;
   const avg=(pv!==null&&nx_!==null)?(pv+nx_)/2:(pv!==null?pv:nx_!==null?nx_:ys[j]+1),up=ys[j]<avg;
   const px=xs[j]-cxr+rowDX,py=ys[j]+rowDY,len=l.words[k].length;
   pts[k]={x:px,y:py,w:ws[k],up,lx:px,ly:py+(up?-1:1)*FW*.98,e:clamp((len-3)/7,0,1)*.6+R()*.4,ci:n>1?Math.round(7*k/(n-1)):0};
   minX=Math.min(minX,px-ws[k]/2);maxX=Math.max(maxX,px+ws[k]/2);
   minY=Math.min(minY,py-FW*1.5,pts[k].ly-FW*.6);maxY=Math.max(maxY,py+FW*1.5,pts[k].ly+FW*.6)})});
 const decos=[],nd=clamp(Math.round(n*.5),2,7),bw=maxX-minX;
 for(let d=0;d<nd;d++){const top=R()<.5;decos.push({x:minX+bw*(.04+R()*.92),y:top?minY-FW*(.7+R()*1.3):maxY+FW*(.7+R()*1.3),s:.35+R()*.55,par:0})}
 decos.forEach(D=>{let bi=0,bd=1e9;pts.forEach((P,k)=>{const dd=Math.hypot(P.x-D.x,(P.y-D.y)*.6);if(dd<bd){bd=dd;bi=k}});D.par=bi;minY=Math.min(minY,D.y-10);maxY=Math.max(maxY,D.y+10)});
 const ox=(minX+maxX)/2,oy=(minY+maxY)/2;
 pts.forEach(P=>{P.x-=ox;P.y-=oy;P.lx-=ox;P.ly-=oy});decos.forEach(D=>{D.x-=ox;D.y-=oy});
 l.pts=pts;l.decos=decos;l.w=maxX-minX+FW;l.h=maxY-minY;l.fired=0}
function placeLine(l,cx,cy){
 l.cx=cx;l.cy=cy;
 l.pts.forEach(P=>{P.X=cx+P.x;P.Y=cy+P.y;P.LX=cx+P.lx;P.LY=cy+P.ly});
 l.decos.forEach(D=>{D.X=cx+D.x;D.Y=cy+D.y})}
function layoutAll(real){
 let x=0,prev=null;
 real.forEach((l,i)=>{
  layoutLine(l,hashStr(l.text)+i*131);
  if(prev)x+=prev.w/2+l.w/2+CELLGAP;
  placeLine(l,x,Math.sin(i*.62)*240+Math.sin(i*1.9+1)*100);prev=l;l.i=i})}

/* ═══════════════ lyric providers ═══════════════ */
async function fetchJSON(u,hd){const r=await http(u,'GET',hd||{'User-Agent':'Shatisfy/1.0 (macOS)'});if(r.status!==200)return null;try{return JSON.parse(r.body)}catch(e){return null}}
function trackNames(){
 const artists=NP.artist.split(/,|&|;| feat\.?| x /i).map(s=>s.trim()).filter(Boolean),a0=artists[0]||NP.artist;
 const t1=cleanTitle(NP.title),t2=t1.replace(/\s*[\(\[].*?[\)\]]/g,'').replace(/\s+-\s.*$/,'').trim()||t1;
 return{a0,t1,t2}}
async function lrclibFind(key){
 const{a0,t1,t2}=trackNames();
 const cands=[];const push=x=>{if(x&&(x.syncedLyrics||x.plainLyrics||x.instrumental))cands.push(x)};
 const dd=c=>Math.abs((c.duration||NP.dur)-NP.dur);
 const good=()=>cands.some(c=>c.syncedLyrics&&dd(c)<=2.5);
 push(await fetchJSON('https://lrclib.net/api/get?artist_name='+enc(a0)+'&track_name='+enc(t1)+'&album_name='+enc(NP.album)+'&duration='+Math.round(NP.dur)));
 if(key!==NP.key)return null;
 const qs=['track_name='+enc(t1)+'&artist_name='+enc(a0),'q='+enc(a0+' '+t1),'track_name='+enc(t2)+'&artist_name='+enc(a0),'q='+enc(t2+' '+NP.artist),'q='+enc(t2)];
 for(const q of qs){if(good())break;const a=await fetchJSON('https://lrclib.net/api/search?'+q);if(key!==NP.key)return null;if(Array.isArray(a))a.forEach(push)}
 const mism=c=>{const x=normS(c.artistName),y=normS(a0);return(!x||!y||x.includes(y)||y.includes(x))?0:1};
 const score=c=>(c.syncedLyrics?0:100)+dd(c)*(c.syncedLyrics?3:1)+mism(c)*60+(c.instrumental?400:0);
 cands.sort((x,y)=>score(x)-score(y));
 const rec=cands[0];
 if(!rec||(rec.syncedLyrics?dd(rec)>10:dd(rec)>20&&!rec.instrumental))return null;
 rec._dd=dd(rec);return rec}
function lrclibResult(rec,key){
 if(rec.instrumental&&!rec.syncedLyrics&&!rec.plainLyrics)return{real:[],synced:false,ws:false,approx:false,status:'instrumental',key};
 let entries=[],synced=false;
 if(rec.syncedLyrics){entries=parsePlainLRC(rec.syncedLyrics);synced=entries.length>0}
 if(!entries.length&&rec.plainLyrics){
  const pl=rec.plainLyrics.split(/\r?\n/).map(s=>s.trim()).filter(Boolean),d=NP.dur||pl.length*4,w=pl.map(s=>s.length+8),tot=w.reduce((a,b)=>a+b,0);let c=0;
  entries=pl.map((text,i)=>{const t=d*.07+d*.84*(c/tot);c+=w[i];return{t,text,tk:null}})}
 const real=finalize(entries);
 return{real,synced,ws:false,approx:synced&&rec._dd>2.5,status:real.length?'ok':'none',key,src:'lrclib',_rec:rec}}

/* word-level upgrades --------------------------------------------------- */
let yamlP=null;
function ensureYaml(){if(window.jsyaml)return Promise.resolve(window.jsyaml);
 if(!yamlP)yamlP=(async()=>{const r=await http('https://cdn.jsdelivr.net/npm/js-yaml@4.1.1/dist/js-yaml.min.js','GET',{});if(r.status!==200||!r.body)throw new Error('yaml');(0,eval)(r.body);if(!window.jsyaml)throw new Error('yaml');return window.jsyaml})().catch(e=>{yamlP=null;throw e});
 return yamlP}
async function lyricsfileEntries(rec){
 try{
  let lf=rec.lyricsfile;
  if(!lf&&rec.id){const full=await fetchJSON('https://lrclib.net/api/get/'+rec.id);lf=full&&full.lyricsfile}
  if(typeof lf!=='string'||lf.length>1048576)return null;
  const y=await ensureYaml(),data=y.load(lf,{schema:y.JSON_SCHEMA});
  if(!data||!Array.isArray(data.lines))return null;
  const out=[];
  data.lines.forEach(L=>{
   if(!L||typeof L.text!=='string'||!Number.isFinite(L.start_ms))return;
   let tk=null;
   if(Array.isArray(L.words)&&L.words.length&&L.words.map(w=>w.text).join('')===L.text)tk=L.words.filter(w=>Number.isFinite(w.start_ms)).map(w=>({t:w.start_ms/1000,d:Number.isFinite(w.end_ms)?(w.end_ms-w.start_ms)/1000:0,s:w.text}));
   out.push({t:L.start_ms/1000,text:L.text.replace(/\s+/g,' ').trim(),tk:tk&&tk.length?tk:null})});
  return out.some(e=>e.tk)?out:null
 }catch(e){return null}}
async function neteaseFetch(key){
 const{a0,t1}=trackNames(),hd={'User-Agent':'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15','Referer':'https://music.163.com/','Content-Type':'application/x-www-form-urlencoded'};
 const r=await http('https://music.163.com/api/search/get','POST',hd,'s='+enc(t1+' '+a0)+'&type=1&offset=0&limit=8');
 if(key!==NP.key||r.status!==200)return null;
 let j;try{j=JSON.parse(r.body)}catch(e){return null}
 const songs=(j&&j.result&&j.result.songs)||[];
 const na=normS(a0),nt=normS(t1);
 const ok=songs.filter(s=>{
  const dur=(s.duration||s.dt||0)/1000;if(!dur||Math.abs(dur-NP.dur)>3)return false;
  const sn=normS(s.name),artistHit=(s.artists||s.ar||[]).some(a=>{const x=normS(a.name);return x&&na&&(x.includes(na)||na.includes(x))});
  return(sn&&nt&&(sn.includes(nt)||nt.includes(sn)))||artistHit});
 ok.sort((a,b)=>Math.abs((a.duration||a.dt)/1000-NP.dur)-Math.abs((b.duration||b.dt)/1000-NP.dur));
 if(!ok.length)return null;
 const ly=await http('https://music.163.com/api/song/lyric?id='+ok[0].id+'&lv=1&kv=1&tv=-1','GET',hd);
 if(key!==NP.key||ly.status!==200)return null;
 let L;try{L=JSON.parse(ly.body)}catch(e){return null}
 const k=parseKLyric(L&&L.klyric&&L.klyric.lyric),lrc=parsePlainLRC(L&&L.lrc&&L.lrc.lyric);
 if(L&&L.lrc&&/纯音乐/.test(L.lrc.lyric||''))return{inst:true};
 return{k,lrc}}
const simil=(a,b)=>{a=normS(a);b=normS(b);if(!a||!b)return 0;if(a===b)return 1;const sa=new Set(a),sb=new Set(b);let i=0;sa.forEach(c=>{if(sb.has(c))i++});return i/(sa.size+sb.size-i)};
/* graft word timings from a word-level source onto line-synced lyrics (anchored on our line starts) */
function graftWords(entries,src){
 let hit=0;
 entries.forEach(e=>{
  if(!e.text||e.tk)return;
  let best=null,bd=2.2;
  for(const s of src){const d=Math.abs(s.t-e.t);if(d<bd&&simil(s.text,e.text)>=.55){bd=d;best=s}}
  if(best&&best.tk){e.tk=best.tk.map(k=>({t:e.t+(k.t-best.t),d:k.d,s:k.s}));hit++}});
 return hit}

/* ═══════════════ orchestrate ═══════════════ */
function setLY(v){LY=v;lastCi=-2;snapCam=true}
async function loadLyrics(){
 const key=NP.key;if(!NP.title)return;
 if(LCACHE[key]){setLY(LCACHE[key]);return}
 setLY({real:[],synced:false,ws:false,approx:false,status:'loading',key});
 let res=null,rec=null;
 try{rec=await lrclibFind(key);if(key!==NP.key)return;if(rec)res=lrclibResult(rec,key)}catch(e){}
 if(key!==NP.key)return;
 const fin=v=>{if(key!==NP.key)return;LCACHE[key]=v;setLY(v)};
 if(res&&res.status==='ok'){
  fin(res);
  if(res.synced)upgradeWords(res,rec,key);
  else neteaseFallback(res,key,true);
  return}
 if(res&&res.status==='instrumental'){fin(res);return}
 await neteaseFallback(res,key,false)}
async function neteaseFallback(prev,key,silent){
 try{
  const ne=await neteaseFetch(key);if(key!==NP.key)return;
  if(ne&&ne.inst){if(!silent){const v={real:[],synced:false,ws:false,approx:false,status:'instrumental',key};LCACHE[key]=v;setLY(v)}return}
  const src=ne&&(ne.k&&ne.k.length>3?ne.k:(ne.lrc&&ne.lrc.length>3?ne.lrc:null));
  if(src){
   const real=finalize(src);if(!real.length)return;
   const v={real,synced:true,ws:real.filter(l=>l.ws).length>real.length*.5,approx:false,status:'ok',key,src:'netease'};
   LCACHE[key]=v;setLY(v);return}
 }catch(e){}
 if(!silent&&key===NP.key){const v=prev&&prev.status==='none'?prev:{real:[],synced:false,ws:false,approx:false,status:'none',key};LCACHE[key]=v;setLY(v)}}
async function upgradeWords(res,rec,key){
 let entries=null;
 try{entries=await lyricsfileEntries(rec)}catch(e){}
 if(key!==NP.key)return;
 if(!entries){
  try{
   const ne=await neteaseFetch(key);if(key!==NP.key)return;
   const src=ne&&ne.k;if(src&&src.length>3){
    const base=parsePlainLRC(rec.syncedLyrics);
    if(graftWords(base,src)>=Math.max(3,base.filter(e=>e.text).length*.5))entries=base}
  }catch(e){}}
 if(!entries||key!==NP.key)return;
 const real=finalize(entries);
 if(!real.length||real.filter(l=>l.ws).length<real.length*.4)return;
 const v={real,synced:true,ws:true,approx:res.approx,status:'ok',key,src:'word'};
 LCACHE[key]=v;if(LY.key===key)setLY(v)}

/* ═══════════════ canvas ═══════════════ */
const cv=$('cv'),mainCtx=cv.getContext('2d');let ctx=mainCtx;
let W=1280,H=800,DPR=1,z0=.85,VIG=null;
function buildVignette(){
 VIG=mk(Math.max(2,Math.round(W/2)),Math.max(2,Math.round(H/2)));const g=VIG.getContext('2d'),w=VIG.width,h=VIG.height;
 const gr=g.createRadialGradient(w/2,h/2,Math.min(w,h)*.28,w/2,h/2,Math.hypot(w,h)*.56);
 gr.addColorStop(0,'rgba(0,0,0,0)');gr.addColorStop(.6,'rgba(0,0,0,.28)');gr.addColorStop(1,'rgba(0,0,0,.78)');g.fillStyle=gr;g.fillRect(0,0,w,h)}
function resize(){
 W=window.innerWidth||1280;H=window.innerHeight||800;
 DPR=Math.max(1,Math.min(2,window.devicePixelRatio||1,Math.sqrt(5.4e6/(W*H))));
 cv.width=Math.round(W*DPR);cv.height=Math.round(H*DPR);mainCtx.setTransform(DPR,0,0,DPR,0,0);
 z0=Math.min(W/1500,H/850);buildVignette()}
window.addEventListener('resize',()=>{resize();rebuildCards()});

/* ═══════════════ sky ═══════════════ */
let NEBS=null,SKY=null,BOK=null,NEB=null,NEBprev=null,nebF=1,pulse=0;
const TINT=[[255,255,255],[205,218,255],[255,238,212],[255,216,198],[188,208,255]];
function buildSky(){
 const R=rnd(7),den=S.den;
 SKY={layers:[.015,.04,.09].map((par,li)=>{const n=Math.round([210,120,56][li]*den),stars=[];
  for(let i=0;i<n;i++){let x=R(),y=R();if(li===0&&R()<.5){x=R();y=(.15+.7*x)+((R()+R()+R()-1.5)*.14);y=((y%1)+1)%1}
   const c=TINT[Math.floor(R()*TINT.length)];stars.push({x,y,r:.35+R()*(li+1)*.55,tw:R()*6.28,sp:.6+R()*2.2,c,fs:rgba(c,1),b:.35+R()*.65})}
  return{par,stars}}),shoot:[]};
 BOK=Array.from({length:12},()=>({x:R(),y:R(),r:46+R()*120,a:.02+R()*.04,ci:Math.floor(R()*8),par:.07+R()*.08,ph:R()*6.28}))}
function palChanged(){
 clearSprites();
 try{
  if(pal().prism){if(!NEBS)NEBS=[0,90,180,270].map(h=>genNebula(buildPal('x',hsl2rgb(h,.8,.62),hsl2rgb(h+60,.8,.66)),hashStr(NP.key||'night')+h));NEBprev=null;NEB=NEBS[0];nebF=1;return}
  NEBS=null;NEBprev=NEB;NEB=genNebula(pal(),hashStr(NP.key||'night'));nebF=NEBprev?0:1}catch(e){NEB=null}}
function drawNeb(c,t,a){
 if(!c||a<=0)return;const s=1.28+.04*Math.sin(t*.05),w=W*s,h=H*s;
 ctx.globalAlpha=a;ctx.imageSmoothingEnabled=true;try{ctx.imageSmoothingQuality='high'}catch(e){}
 ctx.drawImage(c,(W-w)/2+Math.sin(t*.021)*W*.03,(H-h)/2+Math.cos(t*.017)*H*.03,w,h);ctx.globalAlpha=1}
const cam={x:0,y:0,z:.85};let snapCam=false;
let lastT=0,lastCi=-2,lastTs=0,shootAcc=0;
function drawSky(t,dt,quiet){
 const p=pal();
 ctx.globalCompositeOperation='source-over';ctx.globalAlpha=1;ctx.fillStyle=rgba(p.bgA,1);ctx.fillRect(0,0,W,H);
 if(!SKY)buildSky();if(!NEB)palChanged();
 nebF=Math.min(1,nebF+dt/1.4);
 if(p.prism&&NEBS){const q=(t*.035)%4,i=Math.floor(q),f=smooth(0,1,q-i);drawNeb(NEBS[i],t,1);drawNeb(NEBS[(i+1)%4],t,f);NEB=NEBS[i]}
 else if(NEBprev&&nebF<1){drawNeb(NEBprev,t,1-nebF);drawNeb(NEB,t,nebF)}else{NEBprev=null;drawNeb(NEB,t,1)}
 if(pulse>.02){ctx.globalCompositeOperation='lighter';drawNeb(NEB,t,Math.min(.16,.12*pulse));ctx.globalCompositeOperation='source-over'}
 pulse*=Math.exp(-dt*2.2);
 const z=cam.z;
 SKY.layers.forEach((L,li)=>{L.stars.forEach(s=>{
  const x=((s.x*W-cam.x*z*L.par)%W+W)%W,y=((s.y*H-cam.y*z*L.par*.6)%H+H)%H,tw=.62+.38*Math.sin(t*s.sp+s.tw),a=s.b*tw*(.5+li*.25);
  if(s.r>1.4){ctx.globalCompositeOperation='lighter';ctx.globalAlpha=a*.9;const r=s.r*7;ctx.drawImage(glow(s.c),x-r,y-r,r*2,r*2);ctx.globalCompositeOperation='source-over'}
  else{ctx.globalAlpha=a;ctx.fillStyle=s.fs;ctx.fillRect(x-s.r,y-s.r,s.r*2,s.r*2)}})});
 ctx.globalAlpha=1;ctx.globalCompositeOperation='lighter';
 BOK.forEach(b=>{const x=((b.x*W-cam.x*z*b.par)%(W*1.2)+W*1.2)%(W*1.2)-W*.1,y=b.y*H+Math.sin(t*.1+b.ph)*18;
  ctx.globalAlpha=b.a*(.7+.3*Math.sin(t*.3+b.ph));ctx.drawImage(soft(rampNow(t)[b.ci]),x-b.r,y-b.r,b.r*2,b.r*2)});
 ctx.globalAlpha=1;
 /* shooting stars */
 if(S.shoot){shootAcc+=dt*(quiet?.34:.1);if(shootAcc>1&&SKY.shoot.length<2){shootAcc=0;const dir=Math.random()<.5?1:-1;
   SKY.shoot.push({x:W*(dir>0?Math.random()*.5:.5+Math.random()*.5),y:Math.random()*H*.45,vx:dir*(700+Math.random()*500),vy:260+Math.random()*260,life:1,len:140+Math.random()*120})}}
 SKY.shoot=SKY.shoot.filter(s=>{s.x+=s.vx*dt;s.y+=s.vy*dt;s.life-=dt*1.1;
  const a=clamp(s.life,0,1),ang=Math.atan2(s.vy,s.vx);ctx.save();ctx.translate(s.x,s.y);ctx.rotate(ang);
  const g=ctx.createLinearGradient(-s.len,0,0,0);g.addColorStop(0,'rgba(255,255,255,0)');g.addColorStop(1,rgba(mixc(rampNow(t)[0],WHITE,.65),a*.9));
  ctx.strokeStyle=g;ctx.lineWidth=1.7;ctx.lineCap='round';ctx.beginPath();ctx.moveTo(-s.len,0);ctx.lineTo(0,0);ctx.stroke();ctx.restore();
  ctx.globalAlpha=a;ctx.drawImage(glow(mixc(rampNow(t)[0],WHITE,.4)),s.x-9,s.y-9,18,18);ctx.globalAlpha=1;return s.life>0&&s.x>-300&&s.x<W+300});
 ctx.globalCompositeOperation='source-over'}

/* ═══════════════ sparks ═══════════════ */
const SP=[];
function spawnSparks(l,k){
 const P=l.pts[k],R=Math.random,n=7+Math.round(10*P.e);
 for(let i=0;i<n&&SP.length<420;i++){const a=R()*6.283,v=50+R()*190;SP.push({x:P.X,y:P.Y,vx:Math.cos(a)*v,vy:Math.sin(a)*v,life:.55+R()*.95,max:1.5,s:1+R()*1.8,c:rampFor(l)[P.ci]})}
 pulse=Math.min(1.4,pulse+.38)}
function drawSparks(dt,cm){
 const p=pal(),z=cm.z,ox=W/2-cm.x*z,oy=H/2-cm.y*z;
 for(let i=SP.length-1;i>=0;i--){const s=SP[i];s.life-=dt;if(s.life<=0){SP.splice(i,1);continue}
  s.x+=s.vx*dt;s.y+=s.vy*dt;const d=Math.exp(-dt*2.4);s.vx*=d;s.vy*=d;s.vy+=12*dt;
  const a=clamp(s.life/.7,0,1),r=s.s*5*Math.max(z,z0*.6);ctx.globalAlpha=a*.9;ctx.drawImage(glow(s.c),ox+s.x*z-r,oy+s.y*z-r,r*2,r*2)}
 ctx.globalAlpha=1}

/* ═══════════════ constellation drawing ═══════════════ */
/* mode: 0 future · 1 current · 2 past · 3 title card */
function drawLineGlow(l,t,cm,mode,am){
 const z=cm.z,zs=Math.max(z,z0*.6),ox=W/2-cm.x*z,oy=H/2-cm.y*z,P=l.pts,n=P.length,p=pal(),gl=S.glow,RP=rampFor(l);
 const past=mode===2,cur=mode===1||mode===3,fade=past?.55:1;
 ctx.globalCompositeOperation='lighter';
 /* branch links + companion stars */
 l.decos.forEach((D,di)=>{
  const par=P[D.par],ig=cur?t-l.wt[D.par]:past?9:-1,lit=ig>=0?clamp(ig/.5,0,1):0,col=RP[par.ci];
  const x=ox+D.X*z,y=oy+D.Y*z,px=ox+par.X*z,py=oy+par.Y*z;
  ctx.strokeStyle=rgba(col,(lit?.2*fade:.045)*am);ctx.lineWidth=1*zs;ctx.beginPath();ctx.moveTo(px,py);ctx.lineTo(x,y);ctx.stroke();
  const tw=.75+.25*Math.sin(t*1.7+di*2.1),r=(4+5*D.s)*zs*(1+.5*lit);
  ctx.globalAlpha=clamp((lit?.7*fade:.28)*am*tw,0,1);ctx.drawImage(glow(col),x-r,y-r,r*2,r*2)});
 ctx.globalAlpha=1;
 /* main links with travelling comet */
 for(let k=0;k<n-1;k++){
  const A=P[k],B=P[k+1],x1=ox+A.X*z,y1=oy+A.Y*z,x2=ox+B.X*z,y2=oy+B.Y*z,col=RP[A.ci];
  const pr=past?1:cur?clamp((t-l.wt[k])/Math.max(.14,l.wt[k+1]-l.wt[k]),0,1):0;
  const hx=x1+(x2-x1)*pr,hy=y1+(y2-y1)*pr;
  if(pr<1){ctx.setLineDash([2*zs,7*zs]);ctx.strokeStyle=rgba(col,(mode===0?.11:.16)*am);ctx.lineWidth=1.1*zs;ctx.beginPath();ctx.moveTo(hx,hy);ctx.lineTo(x2,y2);ctx.stroke();ctx.setLineDash([])}
  if(pr>0){
   ctx.strokeStyle=rgba(col,.11*gl*fade*am);ctx.lineWidth=6*zs*gl;ctx.lineCap='round';ctx.beginPath();ctx.moveTo(x1,y1);ctx.lineTo(hx,hy);ctx.stroke();
   ctx.strokeStyle=rgba(mixc(col,WHITE,.55),.8*fade*am);ctx.lineWidth=1.3*zs;ctx.beginPath();ctx.moveTo(x1,y1);ctx.lineTo(hx,hy);ctx.stroke();
   if(pr<1&&!past){const r=13*zs*gl;ctx.globalAlpha=am;ctx.drawImage(glow(col),hx-r,hy-r,r*2,r*2);ctx.globalAlpha=1}}}
 /* stars */
 for(let k=0;k<n;k++){
  const S_=P[k],x=ox+S_.X*z,y=oy+S_.Y*z,col=RP[S_.ci],ig=past?99:cur?t-l.wt[k]:-1,tw=.88+.12*Math.sin(t*2.3+k*1.7+(l.i||0));
  if(ig<0){const r=5*zs;ctx.globalAlpha=.24*am*tw;ctx.drawImage(glow(col),x-r,y-r,r*2,r*2);const c2=2.6*zs;ctx.globalAlpha=.6*am;ctx.drawImage(glow(WHITE),x-c2,y-c2,c2*2,c2*2);continue}
  const fl=past?0:Math.exp(-ig*2.4),act=cur&&(k<n-1?t<l.wt[k+1]:t<l.we),br=act?1+.16*Math.sin(ig*7)*(.4+S_.e):1;
  const r=(3.5+3.6*S_.e)*zs*br*(1+.9*fl),a=fade*am*tw,hr=r*(8+10*fl)*gl;
  ctx.globalAlpha=clamp((.55+.45*fl)*a,0,1);ctx.drawImage(glow(col),x-hr,y-hr,hr*2,hr*2);
  const cr=r*2.8;ctx.globalAlpha=clamp(a,0,1);ctx.drawImage(glow(WHITE),x-cr,y-cr,cr*2,cr*2);
  if(fl>.03||(!past&&S_.e>.55)){const len=r*(9+22*fl+6*S_.e)*(.6+.4*gl);ctx.globalAlpha=clamp((.25+.75*fl)*a*.9,0,1);
   ctx.drawImage(spike(col,0),x-len,y-len*.125,len*2,len*.25);ctx.drawImage(spike(col,1),x-len*.125,y-len,len*.25,len*2)}
  if(ig<1&&!past){const rp=ig,rad=(26+54*S_.e)*zs*(1-Math.pow(1-rp,3));ctx.globalAlpha=1;ctx.strokeStyle=rgba(col,(1-rp)*(1-rp)*.5*am);ctx.lineWidth=1.4*zs;ctx.beginPath();ctx.arc(x,y,rad,0,6.2832);ctx.stroke()}
  /* light bar under the active word */
  if(cur&&ig>=0){const hot=Math.exp(-ig*1.1);if(hot>.05){ctx.globalAlpha=clamp(.2*hot*am,0,1);const bw=S_.w*1.5*z,bh=FW*2.6*z;ctx.drawImage(soft(col),ox+S_.LX*z-bw/2,oy+S_.LY*z-bh/2,bw,bh)}}}
 ctx.globalAlpha=1}
function bez(B,u){const a=(1-u)*(1-u),b=2*(1-u)*u,c=u*u;return[a*B.x0+b*B.cx+c*B.x2,a*B.y0+b*B.cy+c*B.y2]}
function bridgeOf(l,nx,sign){
 const A=l.pts[l.pts.length-1],B=nx.pts[0],dx=B.X-A.X,dy=B.Y-A.Y,d=Math.hypot(dx,dy)||1;
 return{x0:A.X,y0:A.Y,x2:B.X,y2:B.Y,cx:(A.X+B.X)/2-dy*.16*sign,cy:(A.Y+B.Y)/2+dx*.16*sign}}
function drawBridge(l,nx,t,cm,state,am){
 const z=cm.z,zs=Math.max(z,z0*.6),ox=W/2-cm.x*z,oy=H/2-cm.y*z,p=pal(),RP=rampFor(l),B=bridgeOf(l,nx,l.i%2?1:-1),col=RP[7],col0=RP[l.pts[l.pts.length-1].ci];
 const pr=state===2?1:state===1?clamp((t-l.we)/Math.max(.3,nx.t-l.we),0,1):0,N=28;
 const pt=u=>{const q=bez(B,u);return[ox+q[0]*z,oy+q[1]*z]};
 ctx.globalCompositeOperation='lighter';
 ctx.setLineDash([2*zs,8*zs]);ctx.strokeStyle=rgba(col,.1*am);ctx.lineWidth=1.1*zs;ctx.beginPath();
 for(let i=Math.floor(pr*N);i<=N;i++){const q=pt(i/N);i===Math.floor(pr*N)?ctx.moveTo(q[0],q[1]):ctx.lineTo(q[0],q[1])}ctx.stroke();ctx.setLineDash([]);
 if(pr>0){ctx.lineCap='round';
  ctx.strokeStyle=rgba(col0,(state===2?.1:.16)*am);ctx.lineWidth=5*zs;ctx.beginPath();for(let i=0;i<=N*pr;i++){const q=pt(Math.min(pr,i/N));i?ctx.lineTo(q[0],q[1]):ctx.moveTo(q[0],q[1])}ctx.stroke();
  ctx.strokeStyle=rgba(mixc(col0,WHITE,.5),(state===2?.22:.6)*am);ctx.lineWidth=1.2*zs;ctx.beginPath();for(let i=0;i<=N*pr;i++){const q=pt(Math.min(pr,i/N));i?ctx.lineTo(q[0],q[1]):ctx.moveTo(q[0],q[1])}ctx.stroke();
  if(state===1&&pr<1){const q=pt(pr),r=18*zs*S.glow;ctx.globalAlpha=am;ctx.drawImage(glow(col0),q[0]-r,q[1]-r,r*2,r*2);ctx.globalAlpha=1}}
 ctx.globalCompositeOperation='source-over'}
function drawLineText(l,t,cm,mode,am){
 const z=cm.z,ox=W/2-cm.x*z,oy=H/2-cm.y*z,P=l.pts,n=P.length,p=pal(),RP=rampFor(l),zs=Math.max(z,z0*.6),cur=mode===1||mode===3;
 ctx.globalCompositeOperation='source-over';ctx.textAlign='center';ctx.textBaseline='middle';
 for(let k=0;k<n;k++){
  const X=ox+P[k].LX*z,Y=oy+P[k].LY*z;if(X<-320||X>W+320)continue;
  let a,hot=0,sc=1,ig=-1;
  if(cur){ig=t-l.wt[k];a=(.42+.58*clamp(ig/.2,0,1))*am;if(ig>=0){hot=Math.exp(-ig*1.5);if(k<n-1?t<l.wt[k+1]:t<l.we)sc=1+.07*Math.min(1,ig/.15)}}
  else if(mode===2)a=am*.5;else a=am*.22;
  if(a<.01)continue;
  const col=RP[P[k].ci],tc=mixc(col,WHITE,cur?(ig>=0?.88:.4):.6);
  ctx.font='600 '+(FW*z*S.txt*sc).toFixed(1)+'px '+FONT;
  if(hot>.04){ctx.shadowColor=rgba(col,.95);ctx.shadowBlur=(10+30*hot)*zs*S.glow}else{ctx.shadowColor='rgba(0,0,0,.7)';ctx.shadowBlur=9*zs}
  ctx.fillStyle=rgba(tc,a);ctx.fillText(l.words[k],X,Y)}
 ctx.shadowBlur=0;ctx.shadowColor='transparent'}

/* ═══════════════ title card ═══════════════ */
let TC=null,cardA=0;
function buildTitleCard(){
 const title=NP.title?cleanTitle(NP.title)||NP.title:'Shatisfy',l={text:title,words:splitWords(title),tk:null};
 l.wt=l.words.map((_,k)=>.5+k*.34);l.we=.5+l.words.length*.34+.5;l.ws=false;
 layoutLine(l,hashStr(title));placeLine(l,0,0);l.i=0;TC={l,artist:NP.artist||'',at:performance.now()};cardA=0}
function rebuildCards(){buildTitleCard()}
function statusMsg(){
 if(NP.state==='off')return launchState==='MISSING'?'Spotify isn’t installed — get it at spotify.com/download':'Starting Spotify…';
 if(NP.state==='idle')return'Move the mouse, press S to search, or hit play';
 if(NP.state==='err')return/1743|authoriz|not allowed/i.test(NP.err||'')?'Allow Shatisfy to control Spotify: System Settings › Privacy & Security › Automation':'Can’t read Spotify: '+String(NP.err||'').slice(0,90);
 if(LY.status==='loading')return'finding the lyrics…';
 if(LY.status==='instrumental')return'instrumental';
 if(LY.status==='none')return'no lyrics for this one';
 return''}
function drawCard(dt,time,a){
 if(!TC||a<.01)return;const l=TC.l,ct=(performance.now()-TC.at)/1000,zc=clamp(W*.66/l.w,z0*.9,z0*1.7);
 const cm={x:0,y:H*.035/zc,z:zc};
 drawLineGlow(l,ct,cm,3,a);drawLineText(l,ct,cm,3,a);
 const by=H/2+(l.h/2+FW*1.4)*zc+H*.035;
 ctx.globalCompositeOperation='source-over';ctx.textAlign='center';ctx.textBaseline='middle';ctx.shadowBlur=0;
 if(TC.artist){ctx.font='500 '+(FW*.5*zc).toFixed(1)+'px '+FONT;ctx.fillStyle=rgba(WHITE,.55*a*smooth(1.2,2.2,ct));ctx.fillText(TC.artist.toUpperCase().split('').join('\u200a'),W/2,by)}
 const m=statusMsg();if(m){ctx.font='400 '+Math.max(13,FW*.38*zc).toFixed(1)+'px '+FONT;ctx.fillStyle=rgba(WHITE,(.32+.18*Math.sin(time*1.6))*a);ctx.fillText(m,W/2,by+FW*1.2*zc)}}

/* ═══════════════ camera ═══════════════ */
function fitZoom(l){return clamp(Math.min(W*.8/l.w,H*.56/l.h),z0*.55,z0*1.5)}
function camTarget(R,ci,t){
 const l=R[Math.max(0,ci)],nx=R[ci+1];
 if(ci<0||!nx)return{x:l.cx,y:l.cy,z:fitZoom(l)};
 let p=0;if(t+.35>l.we)p=clamp((t+.35-l.we)/Math.max(.35,nx.t-l.we),0,1);
 const e=p*p*(3-2*p);return{x:lerp(l.cx,nx.cx,e),y:lerp(l.cy,nx.cy,e),z:lerp(fitZoom(l),fitZoom(nx),e)}}

/* ═══════════════ frame ═══════════════ */
function render(dt,time){
 const t=curPos(),R=LY.status==='ok'?LY.real:[],seeked=Math.abs(t-lastT)>.7||t<lastT-.05;lastT=t;
 let ci=-1;
 if(R.length){let lo=0,hi=R.length-1;while(lo<=hi){const m=(lo+hi)>>1;if(R[m].t<=t){ci=m;lo=m+1}else hi=m-1}}
 if(ci!==lastCi||seeked){lastCi=ci;for(let i=Math.max(0,ci-1);i<=Math.min(R.length-1,ci+1);i++){const l=R[i];let c=0;while(c<l.wt.length&&l.wt[c]<=t)c++;l.fired=c}if(seeked)SP.length=0}
 /* camera */
 if(R.length){const tg=camTarget(R,ci,t),dist=Math.hypot(tg.x-cam.x,tg.y-cam.y),k=1-Math.exp(-dt*(3.2+Math.min(9,dist/1400)));
  if(snapCam){cam.x=tg.x;cam.y=tg.y;cam.z=tg.z;snapCam=false}cam.x+=(tg.x-cam.x)*k;cam.y+=(tg.y-cam.y)*k;cam.z*=Math.exp(Math.log(tg.z*(1+.012*Math.sin(time*.4))/cam.z)*(1-Math.exp(-dt*2.2)))}
 else{cam.x+=dt*16;cam.z+=(z0-cam.z)*.05}
 /* where are we in the gap? */
 const quiet=!R.length||ci<0||(ci>=0&&R[ci+1]&&t>R[ci].we+1.6);
 drawSky(time,dt,quiet);
 /* intro / status card */
 let ct=0;
 if(S.card){if(LY.status==='ok'){if(ci<0)ct=clamp((R[0].t-t-.25)/1,0,1)}else ct=1}
 if(!NP.title&&NP.state!=='playing'&&NP.state!=='paused')ct=1;
 cardA+=(ct-cardA)*(1-Math.exp(-dt*3));
 /* lines */
 const vis=[];
 for(let li=Math.max(0,ci-4);li<=Math.min(R.length-1,ci+4);li++){
  const l=R[li];if(!l.pts)continue;
  const mode=li<ci?2:li===ci?1:0;let am=1;
  if(mode===2)am=clamp(1-(ci-li-1)/4,0,1)*.85;
  else if(mode===0)am=[1,1,.6,.35,.2][clamp(ci<0?li+1:li-ci,0,4)]*(ci<0?1-cardA:1)
  const sx=W/2+(l.cx-cam.x)*cam.z,hw=l.w*cam.z/2;if(sx+hw<-250||sx-hw>W+250)continue;
  vis.push({l,mode,am,li})}
 vis.forEach(v=>{
  const nx=R[v.li+1];if(nx&&nx.pts){const state=v.mode===2?2:v.mode===1?1:0;drawBridge(v.l,nx,t,cam,state,v.am*(v.mode===0?.6:1))}
  drawLineGlow(v.l,t,cam,v.mode,v.am);
  if(v.mode===1){const l=v.l;while(l.fired<l.wt.length&&t>=l.wt[l.fired]){if(t-l.wt[l.fired]<.6&&NP.state==='playing')spawnSparks(l,l.fired);l.fired++}}});
 ctx.globalCompositeOperation='lighter';drawSparks(dt,cam);ctx.globalCompositeOperation='source-over';
 vis.forEach(v=>{if(v.mode===1||v.mode===2||(v.mode===0&&v.li===ci+1))drawLineText(v.l,t,cam,v.mode,v.mode===0?v.am*(ci<0?1-cardA:1):v.am)});
 drawCard(dt,time,cardA);
 ctx.globalCompositeOperation='source-over';ctx.globalAlpha=1;ctx.drawImage(VIG,0,0,W,H)}
let uiFrame=null;
function frame(ts){
 const dt=Math.min(.05,Math.max(.001,(ts-lastTs)/1000||.016));lastTs=ts;
 try{ctx=mainCtx;ctx.globalAlpha=1;ctx.globalCompositeOperation='source-over';ctx.shadowBlur=0;render(dt,ts/1000)}catch(e){window.__err=String(e&&e.stack||e);ctx=mainCtx}
 if(uiFrame)uiFrame(ts);
 requestAnimationFrame(frame)}

/* ───────────── icons ───────────── */
const svg=p=>'<svg viewBox="0 0 24 24"><path d="'+p+'"/></svg>';
const IC={
 play:svg('M8 5v14l11-7z'),pause:svg('M6 5h4v14H6zM14 5h4v14h-4z'),next:svg('M6 18l8.5-6L6 6v12zM16 6v12h2V6h-2z'),prev:svg('M6 6h2v12H6zM9.5 12l8.5 6V6z'),
 shuf:svg('M10.59 9.17L5.41 4 4 5.41l5.17 5.17 1.42-1.41zM14.5 4l2.04 2.04L4 18.59 5.41 20 17.96 7.46 20 9.5V4h-5.5zm.33 9.41l-1.41 1.41 3.13 3.13L14.5 20H20v-5.5l-2.04 2.04-3.13-3.13z'),
 rep:svg('M7 7h10v3l4-4-4-4v3H5v6h2V7zm10 10H7v-3l-4 4 4 4v-3h12v-6h-2v4z'),
 heart:svg('M16.5 3c-1.74 0-3.41.81-4.5 2.09C10.91 3.81 9.24 3 7.5 3 4.42 3 2 5.42 2 8.5c0 3.78 3.4 6.86 8.55 11.54L12 21.35l1.45-1.32C18.6 15.36 22 12.28 22 8.5 22 5.42 19.58 3 16.5 3zm-4.4 15.55l-.1.1-.1-.1C7.14 14.24 4 11.39 4 8.5 4 6.5 5.5 5 7.5 5c1.54 0 3.04.99 3.57 2.36h1.87C13.46 5.99 14.96 5 16.5 5c2 0 3.5 1.5 3.5 3.5 0 2.89-3.14 5.74-7.9 10.05z'),
 heartOn:svg('M12 21.35l-1.45-1.32C5.4 15.36 2 12.28 2 8.5 2 5.42 4.42 3 7.5 3c1.74 0 3.41.81 4.5 2.09C13.09 3.81 14.76 3 16.5 3 19.58 3 22 5.42 22 8.5c0 3.78-3.4 6.86-8.55 11.54L12 21.35z'),
 vol:svg('M3 9v6h4l5 5V4L7 9H3zm13.5 3c0-1.77-1.02-3.29-2.5-4.03v8.05c1.48-.73 2.5-2.25 2.5-4.02zM14 3.23v2.06c2.89.86 5 3.54 5 6.71s-2.11 5.85-5 6.71v2.06c4.01-.91 7-4.49 7-8.77s-2.99-7.86-7-8.77z'),
 mute:svg('M16.5 12c0-1.77-1.02-3.29-2.5-4.03v2.21l2.45 2.45c.03-.2.05-.41.05-.63zm2.5 0c0 .94-.2 1.82-.54 2.64l1.51 1.51C20.63 14.91 21 13.5 21 12c0-4.28-2.99-7.86-7-8.77v2.06c2.89.86 5 3.54 5 6.71zM4.27 3L3 4.27 7.73 9H3v6h4l5 5v-6.73l4.25 4.25c-.67.52-1.42.93-2.25 1.18v2.06c1.38-.31 2.63-.95 3.69-1.81L19.73 21 21 19.73l-9-9L4.27 3zM12 4L9.91 6.09 12 8.18V4z'),
 search:svg('M15.5 14h-.79l-.28-.27C15.41 12.59 16 11.11 16 9.5 16 5.91 13.09 3 9.5 3S3 5.91 3 9.5 5.91 16 9.5 16c1.61 0 3.09-.59 4.23-1.57l.27.28v.79l5 4.99L20.49 19l-4.99-5zm-6 0C7.01 14 5 11.99 5 9.5S7.01 5 9.5 5 14 7.01 14 9.5 11.99 14 9.5 14z')};
$('bShuf').innerHTML=IC.shuf;$('bPrev').innerHTML=IC.prev;$('bNext').innerHTML=IC.next;$('bRep').innerHTML=IC.rep;$('bLib').innerHTML=IC.search;


/* ═══════════════ UI helpers ═══════════════ */
let toastT=null,lastWake=-1e6,libOpen=false,seeking=false,volDrag=false,liked=null,wasIdle=true,moveAcc=0,moveAt=0;
function toast(msg,ms){const el=$('toast');el.textContent=msg;el.classList.add('on');clearTimeout(toastT);toastT=setTimeout(()=>el.classList.remove('on'),ms||2200)}
/* mag = how far the pointer moved; tiny jitter never wakes the UI */
function wake(mag){const now=performance.now();if(now-moveAt>350)moveAcc=0;moveAt=now;moveAcc+=(mag==null?99:mag);if(moveAcc>6)lastWake=now}
function showUI(){lastWake=performance.now()}
function tickUI(ts){
 const ae=document.activeElement,typing=ae&&ae.tagName==='INPUT'&&(ae.type==='text'||ae.type==='');
 const hold=$('modal').classList.contains('on')||seeking||volDrag||typing;
 const idle=!hold&&performance.now()-lastWake>2600;
 if(idle!==wasIdle){wasIdle=idle;document.body.classList.toggle('idle',idle);if(idle)bridge({cmd:'idle'},1500)}
 if(!idle&&(!tickUI.l||ts-tickUI.l>100)){tickUI.l=ts;renderPlayer()}}
uiFrame=tickUI;
const fmt=s=>{s=Math.max(0,Math.floor(s||0));return Math.floor(s/60)+':'+String(s%60).padStart(2,'0')};
function setP(el){el.style.setProperty('--p',(100*(el.value-el.min)/(el.max-el.min))+'%')}
function renderPlayer(){
 $('pt').textContent=NP.title||(NP.state==='off'?'Starting Spotify…':'Nothing playing');
 $('pa').textContent=NP.artist||(NP.state==='idle'?'Press S to search, or hit play':'');
 const im=$('art');if(artUrl&&im.dataset.u!==artUrl){im.src=artUrl;im.dataset.u=artUrl}im.style.visibility=artUrl?'visible':'hidden';
 const c=$('lchip');let txt='',cls='';
 if(NP.title){if(LY.status==='loading')txt='finding lyrics…';else if(LY.status==='ok'){if(LY.ws){txt='word-synced ✦';cls='ok'}else if(LY.synced){txt=LY.approx?'line-synced · approx':'line-synced';cls=LY.approx?'est':'ok'}else{txt='lyrics · estimated timing';cls='est'}}else if(LY.status==='instrumental')txt='instrumental';else txt='no lyrics found'}
 if(c.textContent!==txt)c.textContent=txt;c.className=cls;
 const pb=NP.state==='playing'?IC.pause:IC.play;if($('bPlay').dataset.s!==pb.length+''){$('bPlay').innerHTML=pb;$('bPlay').dataset.s=pb.length+''}
 $('bShuf').classList.toggle('on',!!NP.shuf);$('bRep').classList.toggle('on',!!NP.rep);
 if(!seeking){const p=rawPos(),d=NP.dur||1;$('seek').value=Math.round(clamp(p/d,0,1)*1000);setP($('seek'));$('tc').textContent=fmt(p)}
 $('td').textContent=fmt(NP.dur);
 if(!volDrag&&Date.now()>volHold){$('vol').value=NP.vol;setP($('vol'))}
 const mh=NP.vol<=0?IC.mute:IC.vol;if($('bMute').dataset.s!==mh.length+''){$('bMute').innerHTML=mh;$('bMute').dataset.s=mh.length+''}
 const lh=liked?IC.heartOn:IC.heart;if($('bLike').dataset.s!==lh.length+''){$('bLike').innerHTML=lh;$('bLike').dataset.s=lh.length+''}
 $('bLike').classList.toggle('on',!!liked);
 const o=((S.offset||0)+((S.toff&&S.toff[NP.key])||0));$('oVal').textContent=(o>=0?'+':'')+o.toFixed(1)+'s';
 document.documentElement.style.setProperty('--ac','rgb('+rampNow(performance.now()/1000)[0].join(',')+')')}
function buildSws(){
 const el=$('sws');el.innerHTML='';
 const mkb=(i,bg,t)=>{const b=document.createElement('button');b.className='sw';b.title=t;b.style.background=bg;b.onclick=()=>setPal(i);el.appendChild(b)};
 mkb(0,'conic-gradient(#ff5f6d,#ffc371,#6df7c1,#5b8cff,#c04bff,#ff5f6d)','Auto — colours from the album art');
 PRESETS.forEach((p,i)=>mkb(i+1,'linear-gradient(135deg,'+p[1]+','+p[2]+')',p[0]));
 mkb(PRISM_IDX,'linear-gradient(90deg,#ff3b3b,#ffb627,#3bff8a,#3bb8ff,#b43bff)','Prism — cycles through colours')}
function applyUI(){
 document.querySelectorAll('.sw').forEach((b,i)=>b.classList.toggle('on',i===S.pl));
 $('rDen').value=S.den;$('rGlow').value=S.glow;$('rTxt').value=S.txt;$('cShoot').checked=!!S.shoot;$('cCard').checked=!!S.card;
 document.querySelectorAll('.rng').forEach(setP)}
function setPal(n){const k=PALS.length;S.pl=((n%k)+k)%k;applyUI();palChanged();save();toast(S.pl===0?'Auto colours':PALS[S.pl].n,1200)}

/* ═══════════════ Spotify controls (AppleScript) — unchanged ═══════════════ */

/* ───────────── Spotify controls (AppleScript) ───────────── */
const shq=s=>"'"+String(s).replace(/'/g,"'\\''")+"'";
function ctl(lines){const a=['tell application "Spotify"'].concat(lines,['end tell']);return sh('osascript '+a.map(l=>'-e '+shq(l)).join(' '),8)}
function seekTo(x){x=clamp(x,0,NP.dur||0);posBase=x;posAt=performance.now();ctl(['set player position to '+x.toFixed(2)]);pollNow(700)}
function setVol(v){v=Math.round(clamp(v,0,100));NP.vol=v;volHold=Date.now()+1500;clearTimeout(setVol.t);setVol.t=setTimeout(()=>ctl(['set sound volume to '+v]),120)}
const act={
 toggle(){const p=rawPos(),pl=NP.state==='playing';NP.state=pl?'paused':'playing';posBase=p;posAt=performance.now();ctl(['playpause']);pollNow(450)},
 next(){ctl(['next track']);pollNow(600)},
 prev(){if(rawPos()>3.5)seekTo(0);else{ctl(['previous track']);pollNow(600)}},
 shuf(){NP.shuf=!NP.shuf;ctl(['set shuffling to '+NP.shuf]);pollNow(600)},
 rep(){NP.rep=!NP.rep;ctl(['set repeating to '+NP.rep]);pollNow(600)},
 mute(){if(NP.vol>0){S.lastVol=NP.vol;save();setVol(0)}else setVol(S.lastVol||60)}};
function playURI(u){if(!/^spotify:[a-z]+:[A-Za-z0-9]+$/.test(u))return;ctl(['play track "'+u+'"']);pollNow(1000);toast('Playing…',1200)}
function nudge(d){if(!NP.key){toast('Play something first');return}S.toff[NP.key]=Math.round(((S.toff[NP.key]||0)+d)*10)/10;save();toast('Lyrics '+(S.toff[NP.key]>=0?'+':'')+S.toff[NP.key].toFixed(1)+'s for this song',1400)}

/* ───────────── Spotify Web API (search, library, likes, queue, 🌹) ───────────── */
let tok=null,tokExp=0;
const authed=()=>!!(S.clientId&&S.refresh&&S.scopeV>=2);
function modal(on,msg){$('modal').classList.toggle('on',on);$('cmsg').textContent=msg||'';if(on){$('cid').value=S.clientId||'';setTimeout(()=>$('cid').focus(),50)}}
function needConnect(){modal(true,S.refresh&&S.scopeV<2?'One more sign-in adds search, playlists, liked songs and queue.':'')}
async function getToken(){
 if(tok&&Date.now()<tokExp-30000)return tok;if(!S.refresh||!S.clientId)return null;
 const r=await http('https://accounts.spotify.com/api/token','POST',{'Content-Type':'application/x-www-form-urlencoded'},'grant_type=refresh_token&refresh_token='+enc(S.refresh)+'&client_id='+enc(S.clientId));
 if(r.status!==200){if(r.status===400){S.refresh='';save()}return null}
 try{const j=JSON.parse(r.body);tok=j.access_token;tokExp=Date.now()+(j.expires_in||3600)*1000;if(j.refresh_token){S.refresh=j.refresh_token;save()}return tok}catch(e){return null}}
async function api(method,path,body,retry){
 const t=await getToken();if(!t)return{status:401,body:''};
 const hd={Authorization:'Bearer '+t};if(body!=null)hd['Content-Type']='application/json';
 const r=await http('https://api.spotify.com/v1'+path,method,hd,body==null?null:JSON.stringify(body));
 if(r.status===401&&!retry){tok=null;return api(method,path,body,true)}
 return r}
const jparse=r=>{try{return JSON.parse(r.body)}catch(e){return null}};
function rndStr(n){const a='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';let s='';const b=new Uint8Array(n);(window.crypto||{}).getRandomValues?crypto.getRandomValues(b):b.forEach((_,i)=>b[i]=Math.random()*256);for(let i=0;i<n;i++)s+=a[b[i]%a.length];return s}
async function connect(){
 const cid=$('cid').value.trim();if(!/^[0-9a-f]{20,40}$/i.test(cid)){$('cmsg').textContent='That doesn’t look like a Client ID (32 letters and numbers).';return}
 S.clientId=cid;save();const ver=rndStr(64),state=rndStr(12);
 $('cmsg').textContent='Preparing…';
 const chal=String(await sh("printf %s '"+ver+"' | shasum -a 256 | cut -d' ' -f1 | xxd -r -p | base64 | tr '+/' '-_' | tr -d '='",10)||'').trim();
 if(!chal){$('cmsg').textContent='Couldn’t prepare the sign-in. Try again.';return}
 const py="python3 - <<'PYEOF'\nimport http.server,socketserver,urllib.parse,threading\nclass H(http.server.BaseHTTPRequestHandler):\n  def do_GET(s):\n    q=urllib.parse.urlparse(s.path)\n    if q.path!='/callback':\n      s.send_response(404);s.end_headers();return\n    s.send_response(200);s.send_header('Content-Type','text/html; charset=utf-8');s.end_headers()\n    s.wfile.write(b'<body style=\"background:#000;color:#fff;font:22px -apple-system;display:grid;place-items:center;height:100vh\">Connected. You can close this tab.</body>')\n    print(q.query,flush=True)\n    threading.Thread(target=s.server.shutdown).start()\n  def log_message(*a):pass\nsocketserver.TCPServer.allow_reuse_address=True\nwith socketserver.TCPServer(('127.0.0.1',8888),H) as srv:\n  srv.serve_forever()\nPYEOF";
 $('cmsg').textContent='Approve it in the browser tab that just opened…';
 const wait=sh(py,170);
 setTimeout(()=>bridge({cmd:'open',url:'https://accounts.spotify.com/authorize?client_id='+enc(cid)+'&response_type=code&redirect_uri='+enc('http://127.0.0.1:8888/callback')+'&code_challenge_method=S256&code_challenge='+enc(chal)+'&state='+enc(state)+'&scope='+enc('playlist-modify-public playlist-modify-private playlist-read-private playlist-read-collaborative user-library-read user-library-modify user-modify-playback-state user-read-playback-state')},3000),600);
 const q=String(await wait||'').trim();
 await bridge({cmd:'front'},4000);
 const code=(q.match(/(?:^|&)code=([^&]+)/)||[])[1],st=(q.match(/(?:^|&)state=([^&]+)/)||[])[1];
 if(!code||st!==state){$('cmsg').textContent=/error=/.test(q)?'Spotify said no. Try again.':'Timed out or port 8888 is busy. Try again.';return}
 const r=await http('https://accounts.spotify.com/api/token','POST',{'Content-Type':'application/x-www-form-urlencoded'},'client_id='+enc(cid)+'&grant_type=authorization_code&code='+enc(code)+'&redirect_uri='+enc('http://127.0.0.1:8888/callback')+'&code_verifier='+enc(ver));
 if(r.status!==200){$('cmsg').textContent='Spotify rejected the sign-in ('+r.status+'). Check the Client ID and the redirect URI.';return}
 try{const j=JSON.parse(r.body);tok=j.access_token;tokExp=Date.now()+(j.expires_in||3600)*1000;S.refresh=j.refresh_token||'';S.scopeV=2;save()}catch(e){$('cmsg').textContent='Unexpected reply from Spotify.';return}
 modal(false);toast('Spotify connected ✓');if(libOpen)libShow(libTab);checkLiked()}

/* like / unlike */
async function checkLiked(){
 liked=null;if(!authed()||!/^spotify:track:/.test(NP.url))return;const key=NP.key,u=NP.url;
 let r=await api('GET','/me/library/contains?uris='+enc(u));
 if(r.status===404||r.status===405||r.status===400)r=await api('GET','/me/tracks/contains?ids='+enc(u.split(':')[2]));
 if(key!==NP.key)return;if(r.status===200){const j=jparse(r);if(Array.isArray(j))liked=!!j[0]}}
async function toggleLike(){
 if(!/^spotify:track:/.test(NP.url)){toast('Only Spotify tracks can be liked');return}
 if(!authed()){needConnect();return}
 const want=!liked,u=NP.url;liked=want;
 let r=await api(want?'PUT':'DELETE','/me/library?uris='+enc(u));
 if(r.status===404||r.status===405||r.status===400)r=await api(want?'PUT':'DELETE','/me/tracks?ids='+enc(u.split(':')[2]));
 if(r.status>=200&&r.status<300)toast(want?'Added to Liked Songs':'Removed from Liked Songs',1500);
 else{liked=!want;if(r.status===403){S.scopeV=0;save();needConnect()}else toast('Spotify error '+r.status)}}

/* library drawer */
let libTab='search',lastRes=null,plCache=null,likedItems=[],likedOff=0,qSeq=0,qT=null;
const imgOf=o=>{const a=o&&o.images;if(!a||!a.length)return'';return(a[a.length>1?a.length-2:0]||a[0]).url||''};
function libToggle(on){libOpen=on===undefined?!libOpen:on;$('lib').classList.toggle('on',libOpen);if(libOpen){$('panel').classList.remove('on');libShow(libTab)}else $('q').blur()}
function mkRow(o){
 const d=document.createElement('div');d.className='row';
 const im=document.createElement('img');if(o.round)im.className='rd';if(o.img)im.src=o.img;d.appendChild(im);
 const t=document.createElement('div');const a=document.createElement('div');a.className='a';a.textContent=o.title||'';const b=document.createElement('div');b.className='b';b.textContent=o.sub||'';t.appendChild(a);t.appendChild(b);d.appendChild(t);
 const q=document.createElement('button');q.className='qb';q.textContent='+ Queue';q.title='Add to queue';if(!/^spotify:track:/.test(o.uri||''))q.style.visibility='hidden';
 q.onclick=async e=>{e.stopPropagation();const r=await api('POST','/me/player/queue?uri='+enc(o.uri));toast(r.status>=200&&r.status<300?'Added to queue':(r.status===403?'Queue needs Premium':'Couldn’t queue ('+r.status+')'),1600)};
 d.appendChild(q);d.onclick=()=>playURI(o.uri);return d}
const hd=n=>{const h=document.createElement('div');h.className='rh';h.textContent=n;return h};
function msgBox(html){$('rows').innerHTML='<div class="empty">'+html+'</div>'}
function libShow(tab){
 libTab=tab;document.querySelectorAll('#libtabs button').forEach(b=>b.classList.toggle('on',b.dataset.t===tab));$('qwrap').style.display=tab==='search'?'flex':'none';
 if(!authed()){msgBox('Connect Spotify once to search, browse your playlists and liked songs.<br><br><button id="lc">Connect</button>');$('lc').onclick=needConnect;return}
 if(tab==='search'){renderRes();setTimeout(()=>$('q').focus(),30)}else if(tab==='pl')loadPlaylists();else loadLiked(true)}
function renderRes(){
 const box=$('rows');box.innerHTML='';if(!lastRes){msgBox('Search songs, artists, albums and playlists.');return}
 const sec=(name,arr,map)=>{arr=(arr||[]).filter(Boolean);if(!arr.length)return;box.appendChild(hd(name));arr.forEach(x=>box.appendChild(mkRow(map(x))))};
 const art=x=>(x.artists||[]).map(a=>a.name).join(', ');
 sec('Songs',lastRes.tracks&&lastRes.tracks.items,x=>({img:imgOf(x.album),title:x.name,sub:art(x),uri:x.uri}));
 sec('Artists',lastRes.artists&&lastRes.artists.items,x=>({img:imgOf(x),title:x.name,sub:'Artist',uri:x.uri,round:true}));
 sec('Albums',lastRes.albums&&lastRes.albums.items,x=>({img:imgOf(x),title:x.name,sub:art(x),uri:x.uri}));
 sec('Playlists',lastRes.playlists&&lastRes.playlists.items,x=>({img:imgOf(x),title:x.name,sub:'by '+((x.owner&&x.owner.display_name)||'Spotify'),uri:x.uri}));
 if(!box.children.length)msgBox('No results.')}
async function doSearch(q){
 q=q.trim();const my=++qSeq;if(!q){lastRes=null;renderRes();return}
 msgBox('Searching…');
 const r=await api('GET','/search?q='+enc(q)+'&type=track,album,artist,playlist&limit=6');
 if(my!==qSeq)return;
 if(r.status===401||r.status===403){S.scopeV=0;save();libShow('search');return}
 if(r.status!==200){msgBox('Spotify error '+r.status);return}
 lastRes=jparse(r);renderRes()}
async function loadPlaylists(){
 if(plCache)renderPl();else msgBox('Loading your playlists…');
 const out=[];
 for(let off=0;off<200;off+=50){const r=await api('GET','/me/playlists?limit=50&offset='+off);if(r.status!==200){if(!out.length)msgBox('Spotify error '+r.status);return}const j=jparse(r)||{};out.push(...(j.items||[]).filter(Boolean));if(!j.next)break}
 plCache=out;if(libTab==='pl')renderPl()}
function renderPl(){const box=$('rows');box.innerHTML='';if(!plCache||!plCache.length){msgBox('No playlists found.');return}
 plCache.forEach(x=>box.appendChild(mkRow({img:imgOf(x),title:x.name,sub:'by '+((x.owner&&x.owner.display_name)||'you'),uri:x.uri})))}
async function loadLiked(reset){
 if(reset){likedItems=[];likedOff=0}
 if(!likedItems.length)msgBox('Loading liked songs…');
 const r=await api('GET','/me/tracks?limit=50&offset='+likedOff);
 if(r.status!==200){msgBox('Spotify error '+r.status);return}
 const j=jparse(r)||{};likedItems=likedItems.concat((j.items||[]).map(x=>x&&x.track).filter(Boolean));likedOff+=50;
 if(libTab!=='liked')return;
 const box=$('rows');box.innerHTML='';if(!likedItems.length){msgBox('No liked songs yet.');return}
 likedItems.forEach(x=>box.appendChild(mkRow({img:imgOf(x.album),title:x.name,sub:(x.artists||[]).map(a=>a.name).join(', '),uri:x.uri})));
 if(j.next){const m=document.createElement('div');m.className='empty';m.innerHTML='<button>Load more</button>';m.firstChild.onclick=()=>loadLiked(false);box.appendChild(m)}}

/* add to 🌹 playlist */
async function findRose(t){
 const strip=s=>String(s||'').replace(/\uFE0F/g,'').trim();
 for(let off=0;off<400;off+=50){const r=await http('https://api.spotify.com/v1/me/playlists?limit=50&offset='+off,'GET',{Authorization:'Bearer '+t});
  if(r.status!==200)return{err:r.status};let j;try{j=JSON.parse(r.body)}catch(e){return{err:0}}
  const hit=(j.items||[]).find(p=>p&&strip(p.name)==='🌹');if(hit)return{id:hit.id};if(!j.next)break}
 return{none:true}}
let roseBusy=false;
async function addToRose(){
 if(roseBusy)return;const uri=NP.url||'';
 if(!NP.title){toast('Nothing playing');return}
 if(!/^spotify:track:/.test(uri)){toast('Only Spotify tracks can be added (this one is '+(uri.split(':')[1]||'unknown')+')');return}
 if(S.added[uri]){toast('Already in 🌹');return}
 if(!S.clientId||!S.refresh){modal(true);return}
 roseBusy=true;const b=$('rose');b.textContent='…';
 try{
  let t=await getToken();if(!t){modal(true,'Sign in again to continue.');return}
  if(!S.playlistId){const f=await findRose(t);if(f.id){S.playlistId=f.id;save()}else{toast(f.none?'No playlist named 🌹 found on your account':'Spotify error '+f.err);return}}
  const body=JSON.stringify({uris:[uri]}),h={Authorization:'Bearer '+t,'Content-Type':'application/json'};
  let r=await http('https://api.spotify.com/v1/playlists/'+S.playlistId+'/items','POST',h,body);
  if(r.status===404||r.status===405)r=await http('https://api.spotify.com/v1/playlists/'+S.playlistId+'/tracks','POST',h,body);
  if(r.status===404&&S.playlistId){S.playlistId='';save();toast('Playlist moved, press again');return}
  if(r.status===401){tok=null;toast('Session expired, press again');return}
  if(r.status===403){toast('Spotify refused (403). Dev apps need the owner on Premium and the playlist must be yours.',5200);return}
  if(r.status===200||r.status===201){S.added[uri]=true;save();b.classList.add('ok');b.textContent='✓';setTimeout(()=>{b.classList.remove('ok');b.textContent='🌹'},2200);toast('Added to 🌹  ·  '+NP.title);return}
  toast('Spotify error '+r.status)
 }finally{roseBusy=false;if(!$('rose').classList.contains('ok'))$('rose').textContent='🌹'}}


/* ═══════════════ events ═══════════════ */
document.addEventListener('mousemove',e=>wake(Math.abs(e.movementX||0)+Math.abs(e.movementY||0)||2));
document.addEventListener('mousedown',()=>wake());
document.addEventListener('wheel',()=>wake(),{passive:true});
document.addEventListener('keydown',e=>{
 const k=e.key,typing=e.target&&e.target.tagName==='INPUT'&&e.target.type!=='range'&&e.target.type!=='checkbox';
 if(typing){if(k==='Enter'&&e.target.id==='cid')connect();if(k==='Escape'){if($('modal').classList.contains('on'))modal(false);else{e.target.blur();libToggle(false)}}return}
 if($('modal').classList.contains('on')){if(k==='Escape')modal(false);return}
 if(e.metaKey||e.ctrlKey)return;
 const big=e.shiftKey;
 if(k==='Escape'){libToggle(false);$('panel').classList.remove('on')}
 else if(k==='ArrowRight'){const d=big?15:5;seekTo(rawPos()+d);toast('+'+d+'s',700)}
 else if(k==='ArrowLeft'){const d=big?15:5;seekTo(rawPos()-d);toast('−'+d+'s',700)}
 else if(k==='ArrowUp'){setVol(NP.vol+5);toast('Volume '+Math.min(100,Math.round(NP.vol)),800)}
 else if(k==='ArrowDown'){setVol(NP.vol-5);toast('Volume '+Math.max(0,Math.round(NP.vol)),800)}
 else if(k==='c'||k==='C')setPal(S.pl+1);
 else if(k==='s'||k==='S'||k==='/'){e.preventDefault();showUI();libToggle(true);libShow('search')}
 else if(k==='p'||k==='P'||k==='r'||k==='R')addToRose();
 else if(k==='f'||k==='F')toggleLike();
 else if(k==='m'||k==='M')act.mute();
 else if(k===' '){e.preventDefault();act.toggle()}
 else if(k===']')act.next();else if(k==='[')act.prev();
 else if(k==='.')nudge(0.2);else if(k===',')nudge(-0.2)});
$('gear').onclick=()=>{$('panel').classList.toggle('on');if($('panel').classList.contains('on'))libToggle(false)};
$('bLib').onclick=()=>libToggle();
$('rose').onclick=addToRose;$('bLike').onclick=toggleLike;
$('bPlay').onclick=act.toggle;$('bNext').onclick=act.next;$('bPrev').onclick=act.prev;$('bShuf').onclick=act.shuf;$('bRep').onclick=act.rep;$('bMute').onclick=act.mute;
$('seek').oninput=e=>{seeking=true;setP(e.target);$('tc').textContent=fmt(e.target.value/1000*(NP.dur||0))};
$('seek').onchange=e=>{seeking=false;seekTo(e.target.value/1000*(NP.dur||0))};
$('vol').oninput=e=>{volDrag=true;setP(e.target);setVol(+e.target.value)};$('vol').onchange=()=>{volDrag=false};
$('rDen').oninput=e=>{S.den=+e.target.value;SKY=null;save()};$('rGlow').oninput=e=>{S.glow=+e.target.value;save()};$('rTxt').oninput=e=>{S.txt=+e.target.value;save()};
$('cShoot').onchange=e=>{S.shoot=e.target.checked;save()};$('cCard').onchange=e=>{S.card=e.target.checked;save()};
$('oMinus').onclick=()=>nudge(-0.2);$('oPlus').onclick=()=>nudge(0.2);
document.querySelectorAll('#libtabs button').forEach(b=>b.onclick=()=>libShow(b.dataset.t));
$('q').oninput=e=>{clearTimeout(qT);qT=setTimeout(()=>doSearch(e.target.value),380)};
$('q').onkeydown=e=>{if(e.key==='Enter'){clearTimeout(qT);doSearch(e.target.value)}};
$('mX').onclick=()=>modal(false);$('mGo').onclick=connect;
$('mDash').onclick=()=>bridge({cmd:'open',url:'https://developer.spotify.com/dashboard'},3000);
$('mCopy').onclick=()=>{sh("printf %s 'http://127.0.0.1:8888/callback' | pbcopy",5);$('cmsg').textContent='Copied.'};

/* ═══════════════ boot ═══════════════ */
async function boot(){
 resize();
 const raw=await bridge({cmd:'load'},4000);
 try{if(raw){const j=JSON.parse(raw);S=Object.assign(S,j);S.added=S.added||{};S.toff=S.toff||{};if(typeof S.pl!=='number'||S.pl<0||S.pl>=PALS.length)S.pl=0}}catch(e){}
 buildSws();applyUI();buildSky();palChanged();buildTitleCard();renderPlayer();
 const h=$('hint');h.innerHTML='fn to leave · move the mouse for controls';setTimeout(()=>{h.style.opacity=0},5200);
 launchTries=1;launchSpotify();
 poll();requestAnimationFrame(frame)}
boot();

</script></body></html>
SH_SPOT_EOF

  say_ "Compiling… (only happens once)"
  if ! swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/Shatisfy" "$SRC/main.swift" 2> "$VH/build.log"; then
    rm -rf "$APP"; APP="$FINAL"
    tail -n 25 "$VH/build.log"
    say_ "Build failed. Details in $VH/build.log — send me that file and I'll fix it."
    read -n 1 -s -r -p "Press any key to close…"; exit 1
  fi
  xattr -cr "$APP" 2>/dev/null
  rm -rf "$FINAL"; mv "$APP" "$FINAL"; APP="$FINAL"
  codesign --force --deep --sign - -r='designated => identifier "com.shatisfy.app"' "$APP" >/dev/null 2>&1
  echo "$HASH" > "$VH/.hash"
  say_ "Built."
}

if [ ! -x "$APP/Contents/MacOS/Shatisfy" ] || [ "$(cat "$VH/.hash" 2>/dev/null)" != "$HASH" ]; then
  build
fi

open "$APP"
sleep 1
osascript -e 'tell application "Terminal" to close (every window whose name contains "Shatisfy")' >/dev/null 2>&1 &
exit 0

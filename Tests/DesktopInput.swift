// Run from a logged-in macOS desktop. Events go exclusively to the
// private text view. Do not post global keyboard events or use the clipboard.
import Cocoa
import Carbon

let store = CommandLine.arguments.contains("--store")
let traceSwitch = CommandLine.arguments.contains("--imk-switch")
let traceIMK = traceSwitch || CommandLine.arguments.contains("--imk")
func storeInputID() -> String {
    if let host = ProcessInfo.processInfo.environment["ZIZAI_BUNDLE_ID"] {
        return host + ".inputmethod.ZiZai"
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    for name in ["Store.local.xcconfig", "Store.xcconfig"] {
        guard let config = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) else { continue }
        for line in config.split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2 && pair[0] == "ZIZAI_BUNDLE_ID" { return pair[1] + ".inputmethod.ZiZai" }
        }
    }
    fatalError("Set ZIZAI_BUNDLE_ID or run from the project root")
}
let bundleID = store ? storeInputID() : "local.inputmethod.QingPin"
func sourceID(_ item: TISInputSource) -> String {
    guard let value = TISGetInputSourceProperty(item, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
}

// The default mode may report enabled while its parent is absent from the enabled list.
// Run this probe in a separate process from registration so its cache cannot mask failure.
func sourceStatus() -> Int32 {
    let mode = bundleID + ".pinyin"
    // Enumerating disabled sources also changes what a fresh NSTextView sees in this process.
    // Snapshot AppKit and the enabled list before the first includeAllInstalled query.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let editor = NSTextView(frame: .zero)
    let available = editor.inputContext?.keyboardInputSources?.contains(mode) == true
    print("Checking", bundleID)
    print("AppKit editor offers mode", available)
    var enabled = false
    for all in [false, true] {
        guard let sources = TISCreateInputSourceList(nil, all)?.takeRetainedValue() as? [TISInputSource]
        else { print("Input source query failed"); return 1 }
        let ids = Set(sources.compactMap { item -> String? in
            guard let raw = TISGetInputSourceProperty(item, kTISPropertyBundleID),
                  Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String == bundleID
            else { return nil }
            let id = sourceID(item)
            if id == mode {
                guard let value = TISGetInputSourceProperty(item, kTISPropertyInputSourceIsSelectCapable),
                      CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(value).takeUnretainedValue())
                else { return nil }
            }
            return id
        })
        print(all ? "Listed" : "Enabled", "parent", ids.contains(bundleID), "mode", ids.contains(mode))
        let present = ids.contains(bundleID) && ids.contains(mode)
        if all && !present { return 2 }
        if !all { enabled = present }
    }
    if !enabled { return 3 }
    if !available { return 4 }
    print("The editor offers the enabled mode. Selection and text delivery still require the window test.")
    return 0
}

func waitForInput(_ interval: TimeInterval) {
    let stop = Date().addingTimeInterval(interval)
    while Date() < stop {
        if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
            NSApp.sendEvent(e)
        }
    }
}

// A hidden launch can leave IMK composition working while every strip is hidden.
// Check window metadata only. Ignore the smaller Shift mode indicator.
func waitForCandidatePanel(visible: Bool) -> Bool {
    let pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
    guard !pids.isEmpty else { return false }
    for _ in 0..<12 {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[String: Any]] else { return false }
        let found = windows.contains { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid),
                  let frame = row[kCGWindowBounds as String] as? [String: Double] else { return false }
            return (frame["Width"] ?? 0) > 60 && (frame["Height"] ?? 0) > 30
                && (row[kCGWindowAlpha as String] as? Double ?? 1) > 0
        }
        if found == visible { return true }
        waitForInput(0.05)
    }
    return false
}

// Fresh process per run. Only the test view receives events. No registration,
// explicit context activation, committed text or logging of editor contents.
func traceWakeup(_ text: NSTextView, _ window: NSWindow, _ original: TISInputSource,
                 _ sources: [TISInputSource]) -> Int32 {
    func ready(_ expected: TISInputSource) -> Bool {
        guard NSApp.isActive, window.isKeyWindow, window.firstResponder === text,
              !IsSecureEventInputEnabled(),
              let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
        return sourceID(source) == sourceID(expected)
    }
    guard sourceID(original) == bundleID + ".pinyin", ready(original) else {
        print("Select ZiZai in Chinese mode before running the IMK probe")
        return 77
    }
    if traceSwitch {
        guard let abc = sources.first(where: { sourceID($0) == "com.apple.keylayout.ABC" }) else { return 77 }
        NSLog("IMK probe: selecting ABC")
        guard TISSelectInputSource(abc) == noErr else { return 21 }
        waitForInput(0.22)
        guard ready(abc) else { NSLog("IMK probe: interrupted, check input source"); return 22 }
        NSLog("IMK probe: restoring original source")
        let status = TISSelectInputSource(original)
        NSLog("IMK probe: restore returned %d", status)
        guard status == noErr else { return 23 }
        waitForInput(0.35)
    }
    for round in 1...3 {
        for (code, mark) in [(UInt16(45), true), (UInt16(53), false)] {
            guard ready(original),
                  let cg = CGEvent(keyboardEventSource:nil, virtualKey:code, keyDown:true) else { return 24 }
            cg.flags = []
            guard let event = NSEvent(cgEvent:cg), let context = text.inputContext else { return 25 }
            NSLog("IMK probe: round %d begin %@", round, mark ? "composition" : "cancel")
            let start = ProcessInfo.processInfo.systemUptime
            let handled = context.handleEvent(event)
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            NSLog("IMK probe: returned in %.2f ms, handled %d", ms, handled ? 1 : 0)
            waitForInput(0.09)
            guard handled, text.hasMarkedText() == mark, text.string == (mark ? "n" : "") else {
                NSLog("IMK probe: unexpected editor state")
                return 26
            }
        }
    }
    guard ready(original) else { return 27 }
    NSLog("IMK probe: PASS, original source verified")
    return 0
}

func test() -> Int32 {
    let app = NSApplication.shared
    guard let screen = NSScreen.main else { print("No visible screen"); return 77 }
    guard !IsSecureEventInputEnabled() else { print("Secure input active. No keyboard changes made."); return 77 }
    if !store && !traceIMK {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/QingPin.app")
        let status = TISRegisterInputSource(url as CFURL)
        if status != noErr { print("Registration returned", status) }
    }
    let sources = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    if store && !sources.contains(where: {sourceID($0) == bundleID}) {
        print("The store input method has not been enabled in Keyboard settings")
        return 2
    }
    guard let pinyin = sources.first(where: {sourceID($0) == bundleID + ".pinyin"}),
          let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    else { print("No enabled mode or current keyboard source for", bundleID); return 2 }

    let previous = NSWorkspace.shared.frontmostApplication
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let frame = NSRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY, width: 320, height: 62)
    let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "字在 · 输入检查"
    window.isReleasedWhenClosed = false
    let text = NSTextView(frame: NSRect(origin: .zero, size: frame.size))
    text.font = NSFont.systemFont(ofSize: 18)
    text.isAutomaticSpellingCorrectionEnabled = false
    window.contentView = text
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(text)
    app.activate(ignoringOtherApps: true)
    for _ in 0..<20 {
        waitForInput(0.1)
        if app.isActive && window.isKeyWindow { break }
    }
    defer {
        if !traceIMK, let now = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), sourceID(now) == sourceID(pinyin) {
            print("Restored input source", TISSelectInputSource(original))
        }
        window.orderOut(nil)
        if app.isActive { previous?.activate(options: []) }
    }
    guard app.isActive, window.isKeyWindow else { print("Test window inactive"); return 3 }
    if traceIMK { return traceWakeup(text, window, original, sources) }
    let result = TISSelectInputSource(pinyin)
    guard result == noErr else { print("Unable to select IME", result); return 4 }
    waitForInput(0.6)
    guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), sourceID(current) == sourceID(pinyin)
    else { print("Selection did not persist"); return 5 }
    print("Selected", sourceID(current))
    let codes: [Character:UInt16] = ["f":3,"u":32,"c":8,"g":5,"\u{1b}":53,"n":45,"i":34,"h":4,"a":0,"o":31," ":49,"s":1,"j":38,"1":18,";":41,"=":24,"2":19]
    let panelOnly = CommandLine.arguments.contains("--panel")
    let cases = panelOnly ? [("nihao\u{1b}", ""), ("fuchuang\u{1b}", "")]
                          : [("nihao ", "你好"), ("nhsj1", "你好你好世界")]
    for (keys, expected) in cases {
        var panelShown = false
        for key in keys {
            guard app.isActive, window.isKeyWindow, let code = codes[key] else {return 6}
            // A string-only NSEvent can bypass IMK. Give the input context a
            // hardware-key representation without posting a global event.
            guard let cg = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true) else {return 7}
            cg.flags = []
            guard let event = NSEvent(cgEvent:cg) else { return 7 }
            if panelOnly && code == 53 { // Check before Esc cancels without learning.
                panelShown = text.hasMarkedText() && waitForCandidatePanel(visible:true)
            }
            _ = text.inputContext?.handleEvent(event)
            waitForInput(0.09)
        }
        waitForInput(0.25)
        let success = text.string == expected && !text.hasMarkedText()
        if panelOnly {
            let dismissed = success && waitForCandidatePanel(visible:false)
            print(keys.dropLast(), "panel shown", panelShown, "dismissed", dismissed)
            if !panelShown || !dismissed { return 21 }
            continue
        }
        print(keys, success ? "PASS " + expected : "FAIL", "length", text.string.utf16.count, "marked", text.hasMarkedText())
        if !success {return 8}
    }
    if panelOnly { return 0 }
    // With the default settings, Shift toggles direct input and Chinese composition.
    func tapShift() -> Bool {
        for down in [true, false] {
            guard app.isActive, window.isKeyWindow,
                  let cg = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: down) else { return false }
            cg.type = .flagsChanged
            cg.flags = down ? .maskShift : []
            guard let event = NSEvent(cgEvent: cg) else { return false }
            _ = text.inputContext?.handleEvent(event)
            waitForInput(0.09)
        }
        return true
    }
    text.string = ""
    guard tapShift() else { return 11 }
    var literal = ""
    for (code, key) in [(4,"h"), (14,"e"), (37,"l"), (18,"1"), (19,"2"), (20,"3"), (47,"."), (49," ")] {
        guard app.isActive, window.isKeyWindow,
              let cg = CGEvent(keyboardEventSource: nil, virtualKey: UInt16(code), keyDown: true)
        else { return 12 }
        cg.flags = []
        guard let event = NSEvent(cgEvent: cg) else { return 12 }
        text.keyDown(with: event)
        waitForInput(0.08)
        literal += key
        guard text.string == literal, !text.hasMarkedText() else {
            print("English direct input failed at", key, "length", text.string.count, "marked", text.hasMarkedText())
            return 13
        }
    }
    print("Shift to English, direct letters, digits, punctuation and space PASS")
    guard tapShift() else { return 14 }
    // Enter "github" followed by space to select the first candidate.
    for code: UInt16 in [5, 34, 17, 4, 32, 11, 49] {
        guard app.isActive, window.isKeyWindow,
              let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        else { return 15 }
        cg.flags = []
        guard let event = NSEvent(cgEvent: cg) else { return 15 }
        text.keyDown(with: event)
        waitForInput(0.08)
    }
    guard text.string == literal + "GitHub", !text.hasMarkedText() else { return 16 }
    print("Shift back to Chinese, English candidate GitHub PASS")
    if CommandLine.arguments.contains("--smart") {
        text.string = ""
        // Type qingbangwo and jcyx as two adjacent compositions.
        for code: UInt16 in [12,34,45,5,11,0,45,5,13,31,49,38,8,16,7,49] {
            guard app.isActive, window.isKeyWindow,
                  let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
            else { return 17 }
            cg.flags = []
            guard let event = NSEvent(cgEvent: cg) else { return 17 }
            text.keyDown(with: event)
            waitForInput(0.08)
        }
        guard text.string == "请帮我检查一下", !text.hasMarkedText() else {
            print("Smart ranking failed", text.string)
            return 18
        }
        print("Smart ranking qingbangwo + jcyx PASS")
        // No intermediate commits. A single space must accept the entire sentence.
        let letters = codes.merging(["b":11,"d":2,"e":14,
                                     "l":37,"y":16,"m":46,"x":7]) { a, _ in a }
        for (keys, expected) in [("bingdufashenglebianyi ", "病毒发生了变异"),
                                 ("chachadaimayounaxiexuyaoyouhua ", "查查代码有哪些需要优化")] {
            text.string = ""
            for key in keys {
                guard app.isActive, window.isKeyWindow, let code = letters[key],
                      let cg = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true) else { return 19 }
                cg.flags = []
                guard let event = NSEvent(cgEvent:cg) else { return 19 }
                text.keyDown(with:event)
                waitForInput(0.08)
            }
            print("Smart ranking", keys, text.string)
            guard text.string == expected, !text.hasMarkedText() else { return 20 }
        }
    }
    return 0
}
if CommandLine.arguments.contains("--status") {
    exit(sourceStatus())
}
exit(test())

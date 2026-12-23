// Run from a logged-in macOS desktop. Events go exclusively to the
// private text view. Do not post global keyboard events or use the clipboard.
import Cocoa
import Carbon

let bundleID = "local.inputmethod.QingPin"
func sourceID(_ item: TISInputSource) -> String {
    guard let value = TISGetInputSourceProperty(item, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
}

func waitForInput(_ interval: TimeInterval) {
    let stop = Date().addingTimeInterval(interval)
    while Date() < stop {
        if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
            NSApp.sendEvent(e)
        }
    }
}

func test() -> Int32 {
    let app = NSApplication.shared
    guard let screen = NSScreen.main else { print("No visible screen"); return 77 }
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/QingPin.app")
    let registered = TISRegisterInputSource(url as CFURL)
    let sources = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    guard let pinyin = sources.first(where: {sourceID($0) == bundleID + ".pinyin"}),
          let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    else { print("No enabled QingPin mode", registered); return 2 }

    let previous = NSWorkspace.shared.frontmostApplication
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let frame = NSRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY, width: 320, height: 62)
    let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "轻拼 · 输入检查"
    window.isReleasedWhenClosed = false
    let text = NSTextView(frame: NSRect(origin: .zero, size: frame.size))
    text.font = NSFont.systemFont(ofSize: 18)
    text.isAutomaticSpellingCorrectionEnabled = false
    window.contentView = text
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(text)
    app.activate(ignoringOtherApps: true)
    waitForInput(0.25)
    defer {
        if let now = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), sourceID(now) == sourceID(pinyin) {
            print("Restored input source", TISSelectInputSource(original))
        }
        window.orderOut(nil)
        if app.isActive { previous?.activate(options: []) }
    }
    guard app.isActive, window.isKeyWindow else { print("Test window inactive"); return 3 }
    text.inputContext?.activate()
    guard TISSelectInputSource(pinyin) == noErr else { print("Unable to select IME"); return 4 }
    waitForInput(0.6)
    guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), sourceID(current) == sourceID(pinyin)
    else { print("Selection did not persist"); return 5 }
    print("Selected", sourceID(current))
    let codes: [Character:UInt16] = ["n":45,"i":34,"h":4,"a":0,"o":31," ":49,"s":1,"j":38,"1":18,";":41,"=":24,"2":19]
    for (keys, expected) in [("nihao ", "你好"), ("nhsj1", "你好你好世界")] {
        for key in keys {
            guard app.isActive, window.isKeyWindow, let code = codes[key] else {return 6}
            // A string-only NSEvent can bypass IMK. Give the input context a
            // hardware-key representation without posting a global event.
            guard let cg = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true) else {return 7}
            cg.flags = []
            guard let event = NSEvent(cgEvent:cg) else { return 7 }
            _ = text.inputContext?.handleEvent(event)
            waitForInput(0.09)
        }
        waitForInput(0.25)
        let success = text.string == expected && !text.hasMarkedText()
        print(keys, success ? "PASS " + expected : "FAIL", "length", text.string.utf16.count, "marked", text.hasMarkedText())
        if !success {return 8}
    }
    for key in ";=2" {
        guard app.isActive, window.isKeyWindow, let code = codes[key],
              let cg = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true) else { return 9 }
        cg.flags = key == ";" ? .maskControl : []
        guard let event = NSEvent(cgEvent:cg) else {return 9}
        _ = text.inputContext?.handleEvent(event)
        waitForInput(0.12)
    }
    guard text.string.hasPrefix("你好你好世界请审查当前未提交的改动") else { return 10 }
    print("AI panel paging and local template PASS")
    return 0
}
exit(test())

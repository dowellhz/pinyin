// Retail IMEs require a logged-in, dedicated macOS desktop. This tool never
// installs an IME or posts keys globally. The text view is private to this process.
import Cocoa
import Carbon

struct Task: Decodable { let id, keys: String; let delay: Int }
struct Result: Encodable { let id, commit, remaining: String; let handled: Bool }
struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
let identifiers = [
    "sogou": "com.sogou.inputmethod.sogou.pinyin",
    "baidu": "com.baidu.inputmethod.BaiduIM",
    "qingpin": "local.inputmethod.QingPin.pinyin"
]
func sourceID(_ item: TISInputSource) -> String {
    guard let p = TISGetInputSourceProperty(item,kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}
func current() -> TISInputSource? { TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() }
func pump(_ seconds: Double) throws {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            // Physical input never belongs in the report.
            if event.type == .keyDown || event.type == .leftMouseDown { throw Failure("检测到桌面操作，终止评测") }
            NSApp.sendEvent(event)
        }
    }
}
func replay(_ source: TISInputSource, _ tasks: [Task]) throws {
    let app = NSApplication.shared
    guard let screen = NSScreen.main, let original = current() else { throw Failure("需要独立的 macOS 图形登录会话") }
    let previous = NSWorkspace.shared.frontmostApplication
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let box = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 360, height: 60)
    let window = NSWindow(contentRect: box, styleMask: .titled, backing: .buffered, defer: false)
    let view = NSTextView(frame: NSRect(origin: .zero, size: box.size))
    view.isAutomaticSpellingCorrectionEnabled = false
    view.isAutomaticTextReplacementEnabled = false
    window.alphaValue = 0
    window.contentView = view
    window.makeFirstResponder(view)
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    defer {
        view.inputContext?.discardMarkedText()
        if let now = current(), sourceID(now) == sourceID(source), sourceID(now) != sourceID(original) {
            if TISSelectInputSource(original) != noErr { fputs("原输入源未恢复\n", stderr) }
        }
        window.orderOut(nil)
        if app.isActive { previous?.activate(options: []) }
    }
    for _ in 0..<20 where !app.isActive || !window.isKeyWindow { try pump(0.1) }
    guard app.isActive, window.isKeyWindow, let context = view.inputContext else { throw Failure("无法取得测试焦点") }
    context.activate()
    guard TISSelectInputSource(source) == noErr else { throw Failure("切换输入源失败") }
    try pump(0.8)
    let codes = Dictionary(uniqueKeysWithValues: zip(Array("abcdefghijklmnopqrstuvwxyz "),
        [UInt16](arrayLiteral:0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,49)))
    func guardFocus() throws {
        guard app.isActive, window.isKeyWindow, window.firstResponder === view,
              let now = current(), sourceID(now)==sourceID(source) else {
            throw Failure("输入源或测试焦点改变，放弃本轮")
        }
    }
    func press(_ code: UInt16, _ ms: Int) throws -> Bool {
        try guardFocus()
        guard let cg = CGEvent(keyboardEventSource:nil, virtualKey:code, keyDown:true) else { throw Failure("无法生成按键") }
        cg.flags = []
        guard let e = NSEvent(cgEvent:cg) else { throw Failure("按键转换失败") }
        let handled = context.handleEvent(e)
        try pump(Double(ms)/1000)
        try guardFocus()
        return handled
    }
    func reset() throws {
        if view.hasMarkedText() { _ = try press(53,60) }
        guard !view.hasMarkedText() else { throw Failure("未能清空组字状态") }
        view.string = ""
        view.setSelectedRange(NSRange(location:0,length:0))
    }
    // A disabled or unfocused IME can echo raw keys while reporting success.
    for key in "ni" { _ = try press(codes[key]!, 90) }
    guard view.hasMarkedText() else { throw Failure("未进入中文组字，拒绝将原样按键当作候选结果") }
    try reset()
    for t in tasks {
        for key in t.keys {
            guard let code = codes[key], try press(code,t.delay) else { throw Failure("按键未被输入法接收 "+t.id) }
        }
        guard view.hasMarkedText() else { throw Failure("输入法未报告组字状态 "+t.id) }
        let handled = try press(49,80)
        let text = view.string as NSString, range = view.markedRange()
        let pending = view.hasMarkedText()
        if pending && (range.location == NSNotFound || NSMaxRange(range)>text.length) { throw Failure("组字范围无效") }
        let result = Result(id:t.id,commit:pending ? text.replacingCharacters(in:range,with:"") : text as String,
                            remaining:pending ? text.substring(with:range) : "",handled:handled)
        try reset()
        FileHandle.standardOutput.write(try JSONEncoder().encode(result))
        FileHandle.standardOutput.write(Data([10]))
    }
}

func main() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    let check = args.first == "--check"
    let names = Array(args.dropFirst())
    guard !names.isEmpty, check || (args.first == "--isolated-desktop" && names.count==1)
    else { throw Failure("使用 --check sogou baidu 或在独立测试桌面使用 --isolated-desktop sogou") }
    let filter = [kTISPropertyInputSourceIsSelectCapable as String:true] as CFDictionary
    let enabled = TISCreateInputSourceList(filter,false).takeRetainedValue() as? [TISInputSource] ?? []
    var sources = [TISInputSource]()
    for name in names {
        guard let id = identifiers[name] else { throw Failure("未知输入法 "+name) }
        if let source = enabled.first(where:{sourceID($0)==id}) { sources.append(source) }
        else { fputs("未启用或当前会话不可见 "+id+"\n",stderr) }
    }
    guard sources.count==names.count else { throw Failure("缺少输入源，未切换或计分") }
    if check { return }
    var tasks = [Task]()
    while let line = readLine() {
        let t = try JSONDecoder().decode(Task.self,from:Data(line.utf8))
        guard (0...9999).contains(t.delay), (1...63).contains(t.keys.count),
              t.keys.utf8.allSatisfy({ (97...122).contains($0) }) else { throw Failure("输入任务无效") }
        tasks.append(t)
    }
    guard !tasks.isEmpty else { throw Failure("没有题目") }
    try replay(sources[0],tasks)
}
do { try main() } catch { fputs("\(error)\n",stderr); exit(1) }

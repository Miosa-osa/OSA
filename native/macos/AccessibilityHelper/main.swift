import ApplicationServices
import AppKit
import Carbon
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import Vision

// osa-accessibility-darwin
//
// A deliberately small JSON-speaking bridge around AXUIElement, CoreGraphics
// input, Apple Vision OCR and ScreenCaptureKit. OSA keeps the provider-facing
// contract in Elixir; this process only crosses the macOS API boundary. Each
// invocation is bounded by OSA, so a wedged application cannot stall an agent
// turn forever.
//
// Commands:
//   snapshot  — batched AX scan (AXUIElementCopyMultipleAttributeValues, 8 attrs
//               per node, 50 ms per-node messaging timeout, 60 ms budget, node
//               cap 200, depth 10). Returns window metadata + elements.
//   perform   — run an AX action on an element re-resolved by path/identity.
//   pointer   — legacy CGEvent pointer bridge (click/move/drag/down/up/scroll).
//   input     — paired preallocated CGEventPostToPid click, Unicode typing via
//               CGEventKeyboardSetUnicodeString, private-source hotkeys, hands
//               busy check, AXPress at point.
//   screen    — NSScreen logical bounds + backingScaleFactor.
//   state     — focused app / window / control snapshot for OS outcome checks.
//   ocr       — Apple Vision text recognition (fast level, no language
//               correction, max 150 items) on the focused window.
//   crop      — crop (and optionally scale) an image file on disk.
//   permissions — Accessibility trust probe.

struct Options {
    var command = "snapshot"
    var maxDepth = 10
    var maxNodes = 200
    var budgetMs = 60.0
    var interactiveOnly = false
    var includeDock = true
    var includeMenuBar = true
    var pid: pid_t?
    var path: [Int] = []
    var role = ""
    var name = ""
    var identifier = ""
    var action = kAXPressAction as String
    var value: String?
    var x: Int?
    var y: Int?
    var targetX: Int?
    var targetY: Int?
    var button = "left"
    var event = "click"
    var clicks = 1
    var direction = "down"
    var amount = 3
    var text = ""
    var keys = ""
    var maxItems = 150
    var maxEdge = 1568
    var fitEdge: Int?
    var quality = 0.85
    var inputPath = ""
    var outputPath = ""
    var region: [Int]?
    var displayIndex = 0
    var delivery = "auto"
}

func argument(_ name: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func parseOptions() -> Options {
    let args = Array(CommandLine.arguments.dropFirst())
    var options = Options()
    if let first = args.first, !first.hasPrefix("--") { options.command = first }
    if let raw = argument("--max-depth", in: args), let n = Int(raw) { options.maxDepth = max(1, min(n, 16)) }
    if let raw = argument("--max-elements", in: args), let n = Int(raw) { options.maxNodes = max(10, min(n, 400)) }
    if let raw = argument("--budget-ms", in: args), let n = Double(raw) { options.budgetMs = max(5, min(n, 1_000)) }
    options.interactiveOnly = args.contains("--interactive-only")
    options.includeDock = !args.contains("--no-dock")
    options.includeMenuBar = !args.contains("--no-menubar")
    if let raw = argument("--pid", in: args), let n = Int32(raw) { options.pid = n }
    if let raw = argument("--path", in: args), !raw.isEmpty {
        options.path = raw.split(separator: ".").compactMap { Int($0) }
    }
    options.role = argument("--role", in: args) ?? ""
    options.name = argument("--name", in: args) ?? ""
    options.identifier = argument("--identifier", in: args) ?? ""
    options.action = argument("--action", in: args) ?? (kAXPressAction as String)
    options.value = argument("--value", in: args)
    options.x = argument("--x", in: args).flatMap(Int.init)
    options.y = argument("--y", in: args).flatMap(Int.init)
    options.targetX = argument("--target-x", in: args).flatMap(Int.init)
    options.targetY = argument("--target-y", in: args).flatMap(Int.init)
    options.button = argument("--button", in: args) ?? "left"
    options.event = argument("--event", in: args) ?? "click"
    options.clicks = max(1, min(argument("--clicks", in: args).flatMap(Int.init) ?? 1, 3))
    options.direction = argument("--direction", in: args) ?? "down"
    options.amount = max(1, min(argument("--amount", in: args).flatMap(Int.init) ?? 3, 100))
    options.text = argument("--text", in: args) ?? ""
    options.keys = argument("--keys", in: args) ?? ""
    options.maxItems = max(1, min(argument("--max-items", in: args).flatMap(Int.init) ?? 150, 300))
    options.maxEdge = max(16, min(argument("--max-edge", in: args).flatMap(Int.init) ?? 1568, 4096))
    options.fitEdge = argument("--fit-edge", in: args).flatMap(Int.init).map { max(16, min($0, 4096)) }
    options.quality = max(0.1, min(argument("--quality", in: args).flatMap(Double.init) ?? 0.85, 1.0))
    options.inputPath = argument("--input", in: args) ?? ""
    options.outputPath = argument("--output", in: args) ?? ""
    if let raw = argument("--region", in: args) {
        options.region = raw.split(separator: ",").compactMap { Int($0) }
    }
    options.displayIndex = argument("--display", in: args).flatMap(Int.init) ?? 0
    options.delivery = argument("--delivery", in: args) ?? "auto"
    return options
}

func json(_ object: Any, exitCode: Int32 = 0) -> Never {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0A]))
    exit(exitCode)
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    json(["ok": false, "error": message], exitCode: code)
}

func trusted(prompt: Bool) -> Bool {
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
}

func monotonicMs() -> Double {
    return ProcessInfo.processInfo.systemUptime * 1000.0
}

// ── AX primitives ──────────────────────────────────────────────────────────

func copyAttribute(_ element: AXUIElement, _ attribute: CFString) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
    return value
}

func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String {
    guard let value = copyAttribute(element, attribute) else { return "" }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}

func boolAttribute(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
    guard let value = copyAttribute(element, attribute) else { return nil }
    if let b = value as? Bool { return b }
    if let number = value as? NSNumber { return number.boolValue }
    return nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    guard let raw = copyAttribute(element, kAXChildrenAttribute as CFString),
          CFGetTypeID(raw) == CFArrayGetTypeID() else { return [] }
    let array = raw as! CFArray
    var result: [AXUIElement] = []
    let count = min(CFArrayGetCount(array), 256)
    for i in 0..<count {
        if let pointer = CFArrayGetValueAtIndex(array, i) {
            let value = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
            if CFGetTypeID(value) == AXUIElementGetTypeID() {
                result.append(unsafeBitCast(value, to: AXUIElement.self))
            }
        }
    }
    return result
}

func pointAttribute(_ element: AXUIElement, _ attribute: CFString) -> CGPoint? {
    guard let raw = copyAttribute(element, attribute),
          CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    let value = unsafeBitCast(raw, to: AXValue.self)
    guard AXValueGetType(value) == .cgPoint else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(value, .cgPoint, &point) ? point : nil
}

func sizeAttribute(_ element: AXUIElement, _ attribute: CFString) -> CGSize? {
    guard let raw = copyAttribute(element, attribute),
          CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    let value = unsafeBitCast(raw, to: AXValue.self)
    guard AXValueGetType(value) == .cgSize else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(value, .cgSize, &size) ? size : nil
}

func actions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return names as? [String] ?? []
}

func normalizedRole(_ raw: String) -> String {
    let role = raw.hasPrefix("AX") ? String(raw.dropFirst(2)) : raw
    return role.replacingOccurrences(of: " ", with: "").lowercased()
}

func cleanText(_ raw: String, maxLen: Int = 160) -> String {
    if raw.isEmpty { return "" }
    var out = raw
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
    while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
    out = out.trimmingCharacters(in: .whitespacesAndNewlines)
    if out.count > maxLen { out = String(out.prefix(maxLen)) }
    return out
}

func displayName(_ element: AXUIElement) -> String {
    for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
        let value = stringAttribute(element, attribute as CFString)
        if !value.isEmpty { return cleanText(value) }
    }
    let value = stringAttribute(element, kAXValueAttribute as CFString)
    return value.count <= 160 ? cleanText(value) : ""
}

func frontmostPID() -> pid_t? {
    let system = AXUIElementCreateSystemWide()
    if let raw = copyAttribute(system, kAXFocusedApplicationAttribute as CFString),
       CFGetTypeID(raw) == AXUIElementGetTypeID() {
        let app = unsafeBitCast(raw, to: AXUIElement.self)
        var pid: pid_t = 0
        if AXUIElementGetPid(app, &pid) == .success { return pid }
    }
    return NSWorkspace.shared.frontmostApplication?.processIdentifier
}

func screenLocked() -> Bool {
    if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let locked = session["CGSSessionScreenIsLocked"] as? NSNumber { return locked.boolValue }
    }
    return false
}

typealias AXUIElementGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

func axWindowID(_ element: AXUIElement) -> Int? {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
    let fn = unsafeBitCast(sym, to: AXUIElementGetWindowFunc.self)
    var wid: CGWindowID = 0
    if fn(element, &wid) == .success && wid != 0 { return Int(wid) }
    return nil
}

// ── Batched AX scan (Sky macHelpNative axElements port) ────────────────────

let kAxMessagingTimeoutSec: Float = 0.05
let kAxScanDeadlineMs: Double = 1000.0

let axInteractiveRoles: Set<String> = [
    "AXButton", "AXLink", "AXMenuItem", "AXTab", "AXRadioButton", "AXCheckBox",
    "AXCheckBox", "AXTextField", "AXSearchField", "AXPopUpButton", "AXMenuBarItem",
    "AXDockItem", "AXMenuButton", "AXComboBox", "AXDisclosureTriangle", "AXSwitch",
    "AXSegmentedControl"
]

let axClickableContainerRoles: Set<String> = [
    "AXButton", "AXLink", "AXMenuItem", "AXTab", "AXRadioButton", "AXCheckBox",
    "AXPopUpButton", "AXMenuBarItem", "AXDockItem", "AXMenuButton", "AXCell", "AXRow",
    "AXTabGroup", "AXToolbar", "AXList", "AXOutlineRow"
]

let axCoreBatchAttrs: [String] = [
    kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute,
    kAXSizeAttribute, kAXChildrenAttribute, kAXSubroleAttribute, "AXProtected"
]

let axAppRootAttrs: [String] = [
    kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXMenuBarAttribute, kAXWindowsAttribute
]

func axIsOverlayRoleOrSubrole(_ role: String, _ subrole: String) -> Bool {
    if role == "AXMenu" || role == "AXPopover" || role == "AXSheet" || role == "AXDrawer" { return true }
    return subrole == "AXDialog" || subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow" ||
        subrole == "AXSheet" || subrole == "AXPopover"
}

func axIsSecureControl(_ role: String, _ subrole: String) -> Bool {
    if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
    if subrole.contains("Secure") || subrole.contains("Password") { return true }
    if role.contains("SecureTextField") { return true }
    return false
}

func axIsProtectedAttrTrue(_ ref: CFTypeRef?) -> Bool {
    guard let ref = ref else { return false }
    if CFGetTypeID(ref) == CFBooleanGetTypeID() {
        return CFBooleanGetValue(unsafeBitCast(ref, to: CFBoolean.self))
    }
    if CFGetTypeID(ref) == CFNumberGetTypeID() {
        var v = 0
        if CFNumberGetValue(unsafeBitCast(ref, to: CFNumber.self), .intType, &v) { return v != 0 }
    }
    return false
}

func axString(_ ref: CFTypeRef?, maxLen: Int = 160) -> String {
    guard let ref = ref, CFGetTypeID(ref) == CFStringGetTypeID() else { return "" }
    let s = unsafeBitCast(ref, to: CFString.self) as String
    return cleanText(s, maxLen: maxLen)
}

func axPointValue(_ ref: CFTypeRef?) -> CGPoint? {
    guard let ref = ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    let value = unsafeBitCast(ref, to: AXValue.self)
    guard AXValueGetType(value) == .cgPoint else { return nil }
    var pt = CGPoint.zero
    return AXValueGetValue(value, .cgPoint, &pt) ? pt : nil
}

func axSizeValue(_ ref: CFTypeRef?) -> CGSize? {
    guard let ref = ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    let value = unsafeBitCast(ref, to: AXValue.self)
    guard AXValueGetType(value) == .cgSize else { return nil }
    var sz = CGSize.zero
    return AXValueGetValue(value, .cgSize, &sz) ? sz : nil
}

struct AXElementItem {
    var role = ""
    var subrole = ""
    var title = ""
    var description = ""
    var value = ""
    var source = "app"
    var appName = ""
    var pid: pid_t = 0
    var x = 0.0
    var y = 0.0
    var w = 0.0
    var h = 0.0
    var cx = 0.0
    var cy = 0.0
    var depth = 0
    var path: [Int] = []
    var identifier = ""
    var actions: [String] = []
    var enabled: Bool?
    var focused: Bool?
    var selected: Bool?
}

struct AXQueueNode {
    var element: AXUIElement
    var depth: Int
    var inClickable: Bool
    var source: String
    var path: [Int]
}

struct AXScanOutcome {
    var elements: [AXElementItem] = []
    var nodesVisited = 0
    var hitNodeLimit = false
    var hitBudget = false
    var truncatedByDeadline = false
    var elapsedMs = 0.0
    var trusted = false
    var blocked = false
    var app = ""
    var bundleId = ""
    var pid: pid_t = 0
    var windowId = 0
    var windowTitle = ""
    var windowFrame: [String: Any] = ["x": 0, "y": 0, "width": 0, "height": 0]
    var complete = true
}

func axCopyMultiple(_ element: AXUIElement, _ attrs: [String]) -> CFArray? {
    var values: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(element, attrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
    guard err == .success, let result = values else { return nil }
    return result
}

func axArrayValue(_ array: CFArray, _ index: Int) -> CFTypeRef? {
    guard index >= 0, index < CFArrayGetCount(array),
          let pointer = CFArrayGetValueAtIndex(array, index) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
}

func axArrayElementAt(_ array: CFArray, _ index: Int) -> AXUIElement? {
    return axArrayElement(axArrayValue(array, index))
}

func axArrayElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let ref = ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(ref, to: AXUIElement.self)
}

func axTraverse(
    queue: inout [AXQueueNode],
    head: inout Int,
    maxDepth: Int,
    maxNodes: Int,
    effectiveDeadlineMs: Double,
    appName: String,
    pid: pid_t,
    interactiveOnly: Bool,
    outcome: inout AXScanOutcome
) {
    while head < queue.count {
        if (outcome.nodesVisited & 63) == 63 && IsSecureEventInputEnabled() {
            outcome.blocked = true
            break
        }
        if outcome.nodesVisited >= maxNodes {
            outcome.hitNodeLimit = true
            break
        }
        let nowMs = monotonicMs()
        if nowMs >= effectiveDeadlineMs {
            outcome.hitBudget = true
            outcome.truncatedByDeadline = true
            break
        }

        let cur = queue[head]
        head += 1
        outcome.nodesVisited += 1

        let remSec = max(0.008, min(Double(kAxMessagingTimeoutSec), (effectiveDeadlineMs - nowMs) / 1000.0))
        AXUIElementSetMessagingTimeout(cur.element, Float(remSec))

        guard let values = axCopyMultiple(cur.element, axCoreBatchAttrs), CFArrayGetCount(values) >= 7 else {
            if monotonicMs() >= effectiveDeadlineMs {
                outcome.hitBudget = true
                outcome.truncatedByDeadline = true
                break
            }
            continue
        }

        let role = axString(axArrayValue(values, 0), maxLen: 64)
        let title = axString(axArrayValue(values, 1), maxLen: 160)
        var desc = axString(axArrayValue(values, 2), maxLen: 160)
        let pt = axPointValue(axArrayValue(values, 3)) ?? .zero
        let sz = axSizeValue(axArrayValue(values, 4)) ?? .zero
        let childrenRef = axArrayValue(values, 5)
        let subrole = axString(axArrayValue(values, 6), maxLen: 64)
        let isProtected = CFArrayGetCount(values) > 7 && axIsProtectedAttrTrue(axArrayValue(values, 7))

        // Strictly skip password/secure/AXProtected elements, redact value/title, never descend.
        if axIsSecureControl(role, subrole) || isProtected {
            continue
        }

        var nodeSource = cur.source
        if nodeSource != "dock" && axIsOverlayRoleOrSubrole(role, subrole) {
            nodeSource = "overlay"
        }

        let validRect = pt.x.isFinite && pt.y.isFinite && sz.width.isFinite && sz.height.isFinite &&
            sz.width >= 2.0 && sz.height >= 2.0 && sz.width <= 10000.0 && sz.height <= 10000.0

        var isInteractive = axInteractiveRoles.contains(role)
        if !isInteractive && subrole.contains("DockItem") { isInteractive = true }
        let isClickableStaticText = (role == "AXStaticText" && cur.inClickable)

        if (isInteractive || isClickableStaticText) && validRect {
            var valStr = ""
            // Privacy invariant: NEVER read kAXValueAttribute on text/password/editable controls.
            // Only non-editable AXStaticText inside clickable containers may read static text.
            if isClickableStaticText && title.isEmpty && desc.isEmpty && monotonicMs() < effectiveDeadlineMs {
                let vObj = copyAttribute(cur.element, kAXValueAttribute as CFString)
                valStr = axString(vObj, maxLen: 120)
            }
            if (role == "AXTextField" || role == "AXSearchField") && title.isEmpty && desc.isEmpty &&
                monotonicMs() < effectiveDeadlineMs {
                let pObj = copyAttribute(cur.element, "AXPlaceholderValue" as CFString)
                desc = axString(pObj, maxLen: 120)
            }

            if !isClickableStaticText || !title.isEmpty || !desc.isEmpty || !valStr.isEmpty {
                var item = AXElementItem()
                item.role = role
                item.subrole = subrole
                item.title = title
                item.description = desc
                item.value = valStr
                item.source = nodeSource
                item.appName = appName
                item.pid = pid
                item.x = (pt.x * 10.0).rounded() / 10.0
                item.y = (pt.y * 10.0).rounded() / 10.0
                item.w = (sz.width * 10.0).rounded() / 10.0
                item.h = (sz.height * 10.0).rounded() / 10.0
                item.cx = ((pt.x + sz.width * 0.5) * 10.0).rounded() / 10.0
                item.cy = ((pt.y + sz.height * 0.5) * 10.0).rounded() / 10.0
                item.depth = cur.depth
                item.path = cur.path
                // Hot path stays within the single batched IPC per node: no extra
                // per-node attribute round trips (Sky axElements keeps only the
                // 8 batched attrs plus the rare static-text/placeholder reads).
                if !interactiveOnly || isInteractive {
                    outcome.elements.append(item)
                }
            }
        }

        // Skip closed dropdown menus, leaf controls, duplicate columns, scrollbars, giant text areas.
        let isClosedMenu = (role == "AXMenu" && !validRect)
        let shouldDescend = cur.depth < maxDepth && !isClosedMenu && role != "AXMenuBarItem" &&
            role != "AXTextArea" && role != "AXDockItem" && role != "AXStaticText" &&
            role != "AXColumn" && role != "AXScrollBar"

        if shouldDescend, let childrenRef = childrenRef, CFGetTypeID(childrenRef) == CFArrayGetTypeID() {
            let childArray = unsafeBitCast(childrenRef, to: CFArray.self)
            let count = CFArrayGetCount(childArray)
            let childInClickable = cur.inClickable || axClickableContainerRoles.contains(role)
            let perNodeCap = (role == "AXTable" || role == "AXOutline") ? 24 : 64
            let cap = min(count, perNodeCap)
            for i in 0..<cap {
                if queue.count - head + outcome.nodesVisited >= maxNodes * 2 { break }
                if let child = axArrayElementAt(childArray, i) {
                    queue.append(AXQueueNode(element: child, depth: cur.depth + 1,
                                             inClickable: childInClickable, source: nodeSource,
                                             path: cur.path + [i]))
                }
            }
        }
    }
}

func enqueueAppRoots(
    app: AXUIElement,
    queue: inout [AXQueueNode],
    includeMenuBar: Bool,
    isDock: Bool,
    effectiveDeadlineMs: Double
) {
    let remMs = effectiveDeadlineMs - monotonicMs()
    if remMs <= 0 { return }
    let remSec = max(0.01, min(Double(kAxMessagingTimeoutSec), remMs / 1000.0))
    AXUIElementSetMessagingTimeout(app, Float(remSec))

    if isDock {
        for (index, child) in children(app).enumerated() {
            queue.append(AXQueueNode(element: child, depth: 1, inClickable: true,
                                     source: "dock", path: [index]))
        }
        return
    }

    guard let vals = axCopyMultiple(app, axAppRootAttrs), CFArrayGetCount(vals) >= 4 else { return }
    let focusedWin = axArrayElement(axArrayValue(vals, 0))
    let mainWin = axArrayElement(axArrayValue(vals, 1))
    let menuBar = axArrayElement(axArrayValue(vals, 2))
    let winsRef = axArrayValue(vals, 3)

    if let win = focusedWin ?? mainWin {
        queue.append(AXQueueNode(element: win, depth: 1, inClickable: false, source: "app", path: [0]))
    } else if let winsRef = winsRef, CFGetTypeID(winsRef) == CFArrayGetTypeID() {
        let arr = unsafeBitCast(winsRef, to: CFArray.self)
        let cap = min(CFArrayGetCount(arr), 2)
        for i in 0..<cap {
            if let w = axArrayElementAt(arr, i) {
                queue.append(AXQueueNode(element: w, depth: 1, inClickable: false, source: "app", path: [i]))
            }
        }
    }

    if includeMenuBar, let bar = menuBar {
        queue.append(AXQueueNode(element: bar, depth: 1, inClickable: true, source: "menubar", path: [1]))
    }
}

func axElementDictionary(_ item: AXElementItem) -> [String: Any] {
    var dict: [String: Any] = [
        "pid": Int(item.pid),
        "path": item.path,
        "depth": item.depth,
        "role": normalizedRole(item.role),
        "ax_role": item.role,
        "subrole": item.subrole,
        "title": item.title,
        "description": item.description,
        "name": cleanText(item.title.isEmpty ? (item.description.isEmpty ? item.value : item.description) : item.title),
        "identifier": item.identifier,
        "source": item.source,
        "x": Int(item.x.rounded()),
        "y": Int(item.y.rounded()),
        "width": Int(item.w.rounded()),
        "height": Int(item.h.rounded()),
        "cx": item.cx,
        "cy": item.cy,
        "actions": item.actions
    ]
    if !item.value.isEmpty { dict["value"] = item.value }
    if let enabled = item.enabled { dict["enabled"] = enabled }
    if let focused = item.focused { dict["focused"] = focused }
    if let selected = item.selected { dict["selected"] = selected }
    return dict
}

func runAXScan(options: Options) -> AXScanOutcome {
    var outcome = AXScanOutcome()
    outcome.trusted = trusted(prompt: false)
    guard outcome.trusted else { return outcome }

    let targetPID = options.pid ?? frontmostPID() ?? 0
    outcome.pid = targetPID
    if targetPID > 0 {
        if let running = NSRunningApplication(processIdentifier: targetPID) {
            outcome.app = running.localizedName ?? ""
            outcome.bundleId = running.bundleIdentifier ?? ""
        }
    }

    if IsSecureEventInputEnabled() || screenLocked() {
        outcome.blocked = true
        outcome.complete = false
        return outcome
    }

    // The 60 ms budget covers the AX walk itself, not the one-time permission
    // probe (AXIsProcessTrustedWithOptions can take ~60 ms on first call).
    let startMs = monotonicMs()
    let hardDeadlineMs = startMs + kAxScanDeadlineMs
    let effectiveDeadlineMs = min(startMs + options.budgetMs, hardDeadlineMs)
    var queue: [AXQueueNode] = []
    var head = 0
    var appElement: AXUIElement?

    if targetPID > 0 {
        let app = AXUIElementCreateApplication(targetPID)
        appElement = app
        enqueueAppRoots(app: app, queue: &queue, includeMenuBar: options.includeMenuBar,
                        isDock: false, effectiveDeadlineMs: effectiveDeadlineMs)
    }

    axTraverse(queue: &queue, head: &head, maxDepth: options.maxDepth, maxNodes: options.maxNodes,
               effectiveDeadlineMs: effectiveDeadlineMs, appName: outcome.app, pid: targetPID,
               interactiveOnly: options.interactiveOnly, outcome: &outcome)

    // Window metadata from the focused window (outside the scan budget).
    if let app = appElement,
       let raw = copyAttribute(app, kAXFocusedWindowAttribute as CFString),
       CFGetTypeID(raw) == AXUIElementGetTypeID() {
        let win = unsafeBitCast(raw, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(win, kAxMessagingTimeoutSec)
        outcome.windowId = axWindowID(win) ?? 0
        outcome.windowTitle = cleanText(stringAttribute(win, kAXTitleAttribute as CFString))
        if let pt = pointAttribute(win, kAXPositionAttribute as CFString),
           let sz = sizeAttribute(win, kAXSizeAttribute as CFString) {
            outcome.windowFrame = ["x": pt.x, "y": pt.y, "width": sz.width, "height": sz.height]
        }
    }

    // Dock is always scanned separately (depth 4, cap 60) so Dock targets ground fast.
    if options.includeDock && !outcome.blocked && outcome.nodesVisited < options.maxNodes {
        if let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let dockPID = dock.processIdentifier
            var dockQueue: [AXQueueNode] = []
            var dockHead = 0
            let dockApp = AXUIElementCreateApplication(dockPID)
            enqueueAppRoots(app: dockApp, queue: &dockQueue, includeMenuBar: false,
                            isDock: true, effectiveDeadlineMs: effectiveDeadlineMs)
            var dockOutcome = AXScanOutcome()
            dockOutcome.trusted = true
            axTraverse(queue: &dockQueue, head: &dockHead, maxDepth: min(4, options.maxDepth),
                       maxNodes: min(options.maxNodes, 60), effectiveDeadlineMs: effectiveDeadlineMs,
                       appName: "Dock", pid: dockPID, interactiveOnly: options.interactiveOnly,
                       outcome: &dockOutcome)
            outcome.elements.append(contentsOf: dockOutcome.elements)
            outcome.nodesVisited += dockOutcome.nodesVisited
            if dockOutcome.hitNodeLimit { outcome.hitNodeLimit = true }
        }
    }

    outcome.complete = !outcome.hitNodeLimit && !outcome.hitBudget && !outcome.truncatedByDeadline && !outcome.blocked
    outcome.elapsedMs = ((monotonicMs() - startMs) * 100.0).rounded() / 100.0
    return outcome
}

func snapshot(_ options: Options) -> Never {
    let outcome = runAXScan(options: options)
    guard outcome.trusted else {
        fail("Accessibility permission is required. Enable OSA or your terminal in System Settings > Privacy & Security > Accessibility.", code: 2)
    }
    let payload: [String: Any] = [
        "ok": true,
        "trusted": true,
        "blocked": outcome.blocked,
        "app": outcome.app,
        "bundleId": outcome.bundleId,
        "pid": Int(outcome.pid),
        "window_id": outcome.windowId,
        "title": outcome.windowTitle,
        "frame": outcome.windowFrame,
        "node_count": outcome.elements.count,
        "nodes_visited": outcome.nodesVisited,
        "complete": outcome.complete,
        "hit_node_limit": outcome.hitNodeLimit,
        "hit_budget": outcome.hitBudget,
        "truncated_by_deadline": outcome.truncatedByDeadline,
        "elapsed_ms": outcome.elapsedMs,
        "elements": outcome.elements.map { axElementDictionary($0) }
    ]
    json(payload)
}

// ── perform (AX action on resolved element) ────────────────────────────────

func elementAtPath(app: AXUIElement, path: [Int]) -> AXUIElement? {
    var current = app
    for index in path {
        let list = children(current)
        guard index >= 0, index < list.count else { return nil }
        current = list[index]
    }
    return current
}

func candidateMatches(_ element: AXUIElement, options: Options) -> Bool {
    if !options.identifier.isEmpty && stringAttribute(element, kAXIdentifierAttribute as CFString) != options.identifier { return false }
    if !options.role.isEmpty && normalizedRole(stringAttribute(element, kAXRoleAttribute as CFString)) != options.role { return false }
    if !options.name.isEmpty && displayName(element) != options.name { return false }
    return true
}

func findMatching(app: AXUIElement, options: Options) -> AXUIElement? {
    if let direct = elementAtPath(app: app, path: options.path), candidateMatches(direct, options: options) { return direct }
    if options.identifier.isEmpty && options.name.isEmpty { return nil }
    var queue: [(AXUIElement, Int)] = [(app, 0)]
    var cursor = 0
    var visited = Set<CFHashCode>()
    while cursor < queue.count && cursor < 5_000 {
        let (element, depth) = queue[cursor]
        cursor += 1
        let identity = CFHash(element)
        if visited.contains(identity) { continue }
        visited.insert(identity)
        if candidateMatches(element, options: options) { return element }
        if depth < 30 { queue.append(contentsOf: children(element).map { ($0, depth + 1) }) }
    }
    return nil
}

func perform(_ options: Options) -> Never {
    guard trusted(prompt: false) else { fail("Accessibility permission is required", code: 2) }
    guard let pid = options.pid else { fail("perform requires --pid") }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, kAxMessagingTimeoutSec)
    guard let element = findMatching(app: app, options: options) else {
        fail("The accessibility reference is stale or the element no longer exists", code: 3)
    }
    AXUIElementSetMessagingTimeout(element, kAxMessagingTimeoutSec)
    let error: AXError
    if options.action == "AXSetValue" {
        guard let value = options.value else { fail("AXSetValue requires --value") }
        error = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, value as CFTypeRef)
    } else {
        error = AXUIElementPerformAction(element, options.action as CFString)
    }
    guard error == .success else { fail("Accessibility action \(options.action) failed with AXError \(error.rawValue)", code: 4) }
    json(["ok": true, "action": options.action])
}

// ── screen ─────────────────────────────────────────────────────────────────

func screenCommand() -> Never {
    let screens = NSScreen.screens
    let primaryHeight = screens.first?.frame.height ?? 0
    var list: [[String: Any]] = []
    for (index, screen) in screens.enumerated() {
        let f = screen.frame
        let cgX = f.origin.x
        let cgY = primaryHeight - f.origin.y - f.height
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? UInt32(index)
        list.append([
            "index": index,
            "display_id": Int(displayID),
            "x": cgX,
            "y": cgY,
            "width": f.width,
            "height": f.height,
            "scale": screen.backingScaleFactor,
            "is_main": screen == NSScreen.main
        ])
    }
    let mainScreen = NSScreen.main ?? screens.first
    var payload: [String: Any] = ["ok": true, "screens": list]
    if let main = mainScreen {
        let f = main.frame
        let cgY = primaryHeight - f.origin.y - f.height
        payload["x"] = f.origin.x
        payload["y"] = cgY
        payload["width"] = f.width
        payload["height"] = f.height
        payload["scale"] = main.backingScaleFactor
    }
    json(payload)
}

// ── state (focused app/window/control for OS outcome verification) ─────────

func stateCommand() -> Never {
    let trustedNow = trusted(prompt: false)
    let front = NSWorkspace.shared.frontmostApplication
    var payload: [String: Any] = [
        "ok": true,
        "trusted": trustedNow,
        "focused_app": front?.localizedName ?? "",
        "bundle_id": front?.bundleIdentifier ?? "",
        "pid": Int(front?.processIdentifier ?? 0),
        "screen_locked": screenLocked(),
        "secure_input": IsSecureEventInputEnabled()
    ]
    if trustedNow, let pid = front?.processIdentifier {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, kAxMessagingTimeoutSec)
        if let rawWin = copyAttribute(app, kAXFocusedWindowAttribute as CFString),
           CFGetTypeID(rawWin) == AXUIElementGetTypeID() {
            let win = unsafeBitCast(rawWin, to: AXUIElement.self)
            payload["window_id"] = axWindowID(win) ?? 0
            payload["window_title"] = cleanText(stringAttribute(win, kAXTitleAttribute as CFString))
            if let pt = pointAttribute(win, kAXPositionAttribute as CFString),
               let sz = sizeAttribute(win, kAXSizeAttribute as CFString) {
                payload["frame"] = ["x": pt.x, "y": pt.y, "width": sz.width, "height": sz.height]
            }
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, kAxMessagingTimeoutSec)
        if let rawFocus = copyAttribute(system, kAXFocusedUIElementAttribute as CFString),
           CFGetTypeID(rawFocus) == AXUIElementGetTypeID() {
            let focus = unsafeBitCast(rawFocus, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(focus, kAxMessagingTimeoutSec)
            let role = stringAttribute(focus, kAXRoleAttribute as CFString)
            let subrole = stringAttribute(focus, kAXSubroleAttribute as CFString)
            payload["focused_control_role"] = role
            if !axIsSecureControl(role, subrole) {
                let title = stringAttribute(focus, kAXTitleAttribute as CFString)
                let desc = stringAttribute(focus, kAXDescriptionAttribute as CFString)
                let placeholder = stringAttribute(focus, "AXPlaceholderValue" as CFString)
                let label = !title.isEmpty ? title : (!desc.isEmpty ? desc : placeholder)
                payload["focused_control_label"] = cleanText(label)
            } else {
                payload["focused_control_label"] = ""
            }
        }
    }
    json(payload)
}

// ── input (CGEventPostToPid paired click, Unicode typing, hotkeys, AXPress) ─

func mouseButton(_ name: String) -> CGMouseButton {
    switch name {
    case "right": return .right
    case "middle": return .center
    default: return .left
    }
}

func mouseTypes(_ button: CGMouseButton) -> (CGEventType, CGEventType, CGEventType) {
    switch button {
    case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
    case .center: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
    default: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
    }
}

func windowIDAt(point: CGPoint, pid: pid_t) -> CGWindowID {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return 0
    }
    for row in info {
        let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
        let alpha = (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
        let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
        guard layer == 0, alpha > 0, owner == pid else { continue }
        guard let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
        if rect.contains(point) {
            return (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
        }
    }
    return 0
}

func postMouse(_ type: CGEventType, point: CGPoint, button: CGMouseButton, clickState: Int64 = 1, pid: pid_t? = nil) {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
    event.setIntegerValueField(.mouseEventClickState, value: clickState)
    event.setIntegerValueField(.mouseEventNumber, value: clickState)
    event.flags = []
    if let pid = pid, pid > 0 {
        // CGEventPostToPid mouse events carry no window routing by default; AppKit
        // needs the window under the point or the event is delivered with win=0.
        let wid = windowIDAt(point: point, pid: pid)
        if wid != 0 {
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(wid))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(wid))
        }
        event.postToPid(pid)
    } else {
        event.post(tap: .cghidEventTap)
    }
}

// Synthetic events posted by this helper update the HID system state too. We
// record the last synthetic post in a per-user timestamp file so a rapid
// act-batch (hotkey -> click -> type) does not trip the hands-busy guard on its
// own input, while a human event AFTER ours still reads as busy.
func syntheticStampPath() -> String {
    return "/tmp/osa-ax-synthetic-\(getuid())"
}

func markSynthetic() {
    let path = syntheticStampPath()
    FileManager.default.createFile(atPath: path, contents: Data(), attributes: nil)
    let now = Date()
    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: path)
}

func lastSyntheticAge() -> Double? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: syntheticStampPath()),
          let mtime = attrs[.modificationDate] as? Date else { return nil }
    return Date().timeIntervalSince(mtime)
}

func isBusyIdle(_ idle: CFTimeInterval, _ threshold: Double, _ syntheticAge: Double?) -> Bool {
    if idle < 0 { return false }
    if let sa = syntheticAge {
        // Last event is our own synthetic post (or older than it): not human.
        if abs(idle - sa) < 0.20 || idle > sa { return false }
    }
    return idle < threshold
}

func handsBusy(thresholdSec: Double = 0.20, mouseMoveThresholdSec: Double = 0.20) -> Bool {
    let syntheticAge = lastSyntheticAge()
    let keyIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    let leftIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
    let rightIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown)
    if isBusyIdle(keyIdle, thresholdSec, syntheticAge) { return true }
    if isBusyIdle(leftIdle, thresholdSec, syntheticAge) { return true }
    if isBusyIdle(rightIdle, thresholdSec, syntheticAge) { return true }
    let moveIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
    return isBusyIdle(moveIdle, mouseMoveThresholdSec, syntheticAge)
}

let keyCodeMap: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
    "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
    "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
    "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
    "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51,
    "backspace": 51, "escape": 53, "esc": 53, "forwarddelete": 117,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98,
    "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "minus": 27, "equal": 24, "plus": 24
]

func modifierFlags(_ name: String) -> CGEventFlags? {
    switch name {
    case "cmd", "command", "meta", "super": return .maskCommand
    case "ctrl", "control": return .maskControl
    case "alt", "option", "opt": return .maskAlternate
    case "shift": return .maskShift
    default: return nil
    }
}

func sendHotkey(_ keys: String, pid: pid_t?) -> [String: Any] {
    let parts = keys.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
    guard !parts.isEmpty else { return ["ok": false, "reason": "empty-keys"] }
    var flags: CGEventFlags = []
    var keyName = ""
    for part in parts {
        if let flag = modifierFlags(part) {
            flags.insert(flag)
        } else if part == "space" && !parts.contains("shift") && parts.count > 1 && keyName.isEmpty {
            // "cmd+space" -> key is space
            keyName = part
        } else {
            keyName = part
        }
    }
    // If a trailing token was parsed as modifier (e.g. "cmd+shift"), invalid.
    if keyName.isEmpty { return ["ok": false, "reason": "missing-key"] }

    let source = CGEventSource(stateID: .privateState)
    if let code = keyCodeMap[keyName] {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            return ["ok": false, "reason": "event-alloc"]
        }
        down.flags = flags
        up.flags = flags
        if let pid = pid, pid > 0 {
            down.postToPid(pid)
            up.postToPid(pid)
        } else {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        markSynthetic()
        return ["ok": true, "event": "hotkey", "key": keyName, "keycode": Int(code)]
    }

    // Fallback: Unicode key event with flags (single composed character).
    let units = Array(keyName.utf16)
    if units.count > 0 && units.count <= 20 {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return ["ok": false, "reason": "event-alloc"]
        }
        down.flags = flags
        up.flags = flags
        units.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress {
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
            }
        }
        if let pid = pid, pid > 0 {
            down.postToPid(pid)
            up.postToPid(pid)
        } else {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        markSynthetic()
        return ["ok": true, "event": "hotkey", "key": keyName]
    }
    return ["ok": false, "reason": "unknown-key"]
}

func sendUnicodeText(_ text: String, pid: pid_t?) -> [String: Any] {
    if text.isEmpty { return ["ok": false, "reason": "empty-text"] }
    if text.count > 4096 { return ["ok": false, "reason": "text-too-long"] }
    if text.rangeOfCharacter(from: CharacterSet.controlCharacters) != nil {
        return ["ok": false, "reason": "control-character"]
    }
    if IsSecureEventInputEnabled() || screenLocked() {
        return ["ok": false, "reason": "screen-locked"]
    }
    // Validate every composed sequence before posting the first character.
    let sequences = text.map { String($0) }
    for seq in sequences {
        if seq.utf16.count > 20 { return ["ok": false, "reason": "sequence-too-long"] }
    }
    let targetPID = pid ?? frontmostPID()
    for seq in sequences {
        if IsSecureEventInputEnabled() || !AXIsProcessTrusted() {
            return ["ok": false, "reason": "type-failed"]
        }
        if let pid = targetPID, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != pid {
            return ["ok": false, "reason": "type-failed"]
        }
        let units = Array(seq.utf16)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isDown) else {
                return ["ok": false, "reason": "event-alloc"]
            }
            event.flags = []
            units.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
                }
            }
            if let pid = targetPID, pid > 0 {
                event.postToPid(pid)
            } else {
                event.post(tap: .cghidEventTap)
            }
        }
        // Tiny pacing so AppKit/Electron text inputs don't drop rapid synthetic
        // Unicode key events; still ~2 ms/char with no clipboard or keycodes.
        usleep(2_000)
    }
    markSynthetic()
    // Let the final queued key event land before the helper process exits.
    usleep(8_000)
    return ["ok": true, "event": "type", "chars": sequences.count]
}

func axPressAtPoint(x: Double, y: Double) -> [String: Any] {
    if !AXIsProcessTrusted() { return ["ok": false, "reason": "accessibility"] }
    if IsSecureEventInputEnabled() || screenLocked() { return ["ok": false, "reason": "screen-locked"] }
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, kAxMessagingTimeoutSec)
    var raw: AXUIElement?
    let err = AXUIElementCopyElementAtPosition(system, Float(x), Float(y), &raw)
    guard err == .success, let start = raw else { return ["ok": false, "reason": "no-element"] }

    // Search the element at the point, then up to 3 ancestors, for the
    // deepest control that supports AXPress (preferred) or AXConfirm.
    var candidate: AXUIElement? = start
    var chosen = ""
    var chosenEl: AXUIElement?
    var level = 0
    while let el = candidate, level <= 3 {
        AXUIElementSetMessagingTimeout(el, kAxMessagingTimeoutSec)
        let role = stringAttribute(el, kAXRoleAttribute as CFString)
        let subrole = stringAttribute(el, kAXSubroleAttribute as CFString)
        let protectedAttr = copyAttribute(el, "AXProtected" as CFString)
        if axIsSecureControl(role, subrole) || axIsProtectedAttrTrue(protectedAttr) {
            return ["ok": false, "reason": "protected"]
        }
        let names = actions(el)
        if names.contains(kAXPressAction as String) {
            chosen = kAXPressAction as String
            chosenEl = el
            break
        }
        if names.contains("AXConfirm") {
            chosen = "AXConfirm"
            chosenEl = el
            break
        }
        guard let parent = copyAttribute(el, kAXParentAttribute as CFString),
              CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
        candidate = unsafeBitCast(parent, to: AXUIElement.self)
        level += 1
    }
    guard let element = chosenEl, !chosen.isEmpty else { return ["ok": false, "reason": "not-pressable"] }
    let role = stringAttribute(element, kAXRoleAttribute as CFString)
    var pid: pid_t = 0
    if AXUIElementGetPid(element, &pid) == .success && pid == getpid() {
        return ["ok": false, "reason": "self"]
    }
    AXUIElementSetMessagingTimeout(element, 0.2)
    let pressErr = AXUIElementPerformAction(element, chosen as CFString)
    if pressErr != .success { return ["ok": false, "reason": "press-failed-\(pressErr.rawValue)"] }
    let name = cleanText(stringAttribute(element, kAXTitleAttribute as CFString))
    return ["ok": true, "event": "axpress", "action": chosen, "role": role, "name": name, "pid": Int(pid)]
}

func inputCommand(_ options: Options) -> Never {
    if options.event == "hands-busy" {
        let keyIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let leftIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
        let moveIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
        json(["ok": true, "busy": handsBusy(thresholdSec: Double(options.amount) / 1000.0),
              "key_idle": keyIdle, "left_idle": leftIdle, "move_idle": moveIdle])
    }
    guard trusted(prompt: false) else { fail("Accessibility permission is required", code: 2) }
    if screenLocked() || IsSecureEventInputEnabled() { fail("screen-locked") }

    switch options.event {
    case "type":
        json(sendUnicodeText(options.text, pid: options.pid))
    case "hotkey", "key":
        let keys = options.keys.isEmpty ? options.text : options.keys
        json(sendHotkey(keys, pid: options.pid))
    case "axpress":
        guard let x = options.x, let y = options.y else { fail("axpress requires --x and --y") }
        json(axPressAtPoint(x: Double(x), y: Double(y)))
    case "click", "double_click", "right_click", "triple_click":
        guard let x = options.x, let y = options.y else { fail("input requires --x and --y") }
        let point = CGPoint(x: x, y: y)
        // A recent synthetic move that already landed on the target is ours, not
        // the human's: only treat mouse-move as busy when the cursor is elsewhere.
        let cursorNow = CGEvent(source: nil)?.location ?? .zero
        let atTarget = hypot(cursorNow.x - point.x, cursorNow.y - point.y) < 5.0
        if handsBusy(thresholdSec: 0.20, mouseMoveThresholdSec: atTarget ? 0.0 : 0.06) { fail("hands-busy") }
        let button = mouseButton(options.button)
        let (downType, upType, _) = mouseTypes(button)
        let count = options.event == "double_click" ? 2 : (options.event == "triple_click" ? 3 : options.clicks)
        let pid = options.pid ?? frontmostPID()
        // Preallocate the release before any input so there is no gap between down and up.
        for clickIndex in 1...max(1, count) {
            guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
                fail("event-alloc")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down.flags = []
            up.flags = []
            // Paired preallocated down+up: both events exist before the first is
            // posted, so there is no timer or allocation gap between them.
            // Mouse events posted with CGEventPostToPid arrive at AppKit with
            // windowNumber 0 on macOS 26 and never reach the window under the
            // point, so the default delivery is the HID tap (still paired);
            // `--delivery pid` keeps the directed path for callers that want it.
            if options.delivery == "pid", let pid = pid, pid > 0 {
                let wid = windowIDAt(point: point, pid: pid)
                if wid != 0 {
                    for ev in [down, up] {
                        ev.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(wid))
                        ev.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(wid))
                    }
                }
                down.postToPid(pid)
                up.postToPid(pid)
            } else {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            if clickIndex < count { usleep(70_000) }
        }
        markSynthetic()
        json(["ok": true, "event": options.event, "pid": Int(pid ?? 0)])
    case "move":
        guard let x = options.x, let y = options.y else { fail("move requires --x and --y") }
        postMouse(.mouseMoved, point: CGPoint(x: x, y: y), button: .left)
        markSynthetic()
        json(["ok": true, "event": "move"])
    case "down", "up", "drag":
        guard let x = options.x, let y = options.y else { fail("input requires --x and --y") }
        let point = CGPoint(x: x, y: y)
        let button = mouseButton(options.button)
        let (downType, upType, dragType) = mouseTypes(button)
        let pid = options.delivery == "pid" ? (options.pid ?? frontmostPID()) : nil
        if options.event == "down" {
            postMouse(downType, point: point, button: button, pid: pid)
        } else if options.event == "up" {
            postMouse(upType, point: point, button: button, pid: pid)
        } else {
            guard let tx = options.targetX, let ty = options.targetY else { fail("drag requires --target-x/--target-y") }
            let target = CGPoint(x: tx, y: ty)
            postMouse(downType, point: point, button: button, pid: pid)
            for step in 1...10 {
                let t = (1.0 - cos(Double.pi * Double(step) / 10.0)) / 2.0
                let p = CGPoint(x: point.x + (target.x - point.x) * t, y: point.y + (target.y - point.y) * t)
                postMouse(dragType, point: p, button: button, pid: pid)
                usleep(8_000)
            }
            postMouse(upType, point: target, button: button, pid: pid)
        }
        markSynthetic()
        json(["ok": true, "event": options.event])
    case "scroll":
        guard let x = options.x, let y = options.y else { fail("scroll requires --x and --y") }
        let signed = Int32(options.amount) * (options.direction == "up" || options.direction == "left" ? 1 : -1)
        let vertical: Int32 = options.direction == "left" || options.direction == "right" ? 0 : signed
        let horizontal: Int32 = options.direction == "left" || options.direction == "right" ? signed : 0
        let source = CGEventSource(stateID: .privateState)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                  wheel1: vertical, wheel2: horizontal, wheel3: 0) else {
            fail("event-alloc")
        }
        event.location = CGPoint(x: x, y: y)
        event.post(tap: .cghidEventTap)
        markSynthetic()
        json(["ok": true, "event": "scroll"])
    default:
        fail("Unknown input event: \(options.event)")
    }
}

func pointer(_ options: Options) -> Never {
    guard trusted(prompt: false) else { fail("Accessibility permission is required", code: 2) }

    if options.event == "cursor" {
        let point = CGEvent(source: nil)?.location ?? .zero
        json(["x": Int(point.x.rounded()), "y": Int(point.y.rounded())])
    }

    if options.event == "scroll" {
        let signed = Int32(options.amount) * (options.direction == "up" || options.direction == "left" ? 1 : -1)
        let vertical: Int32 = options.direction == "left" || options.direction == "right" ? 0 : signed
        let horizontal: Int32 = options.direction == "left" || options.direction == "right" ? signed : 0
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0) else {
            fail("Could not create scroll event")
        }
        event.post(tap: .cghidEventTap)
        json(["ok": true, "event": "scroll"])
    }

    guard let x = options.x, let y = options.y else { fail("pointer requires --x and --y") }
    let point = CGPoint(x: x, y: y)
    let button = mouseButton(options.button)
    let (down, up, dragged) = mouseTypes(button)

    switch options.event {
    case "move": postMouse(.mouseMoved, point: point, button: button)
    case "down": postMouse(down, point: point, button: button)
    case "up": postMouse(up, point: point, button: button)
    case "drag":
        guard let targetX = options.targetX, let targetY = options.targetY else { fail("drag requires target coordinates") }
        postMouse(down, point: point, button: button)
        usleep(30_000)
        postMouse(dragged, point: CGPoint(x: targetX, y: targetY), button: button)
        usleep(30_000)
        postMouse(up, point: CGPoint(x: targetX, y: targetY), button: button)
    default:
        for count in 1...options.clicks {
            postMouse(down, point: point, button: button, clickState: Int64(count))
            usleep(12_000)
            postMouse(up, point: point, button: button, clickState: Int64(count))
            if count < options.clicks { usleep(70_000) }
        }
    }
    json(["ok": true, "event": options.event])
}

// ── ocr (Apple Vision fast level) ──────────────────────────────────────────

func findNormalWindow(pid: pid_t) -> (CGWindowID, CGRect)? {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    for row in info {
        let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        let alpha = (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
        let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
        guard layer == 0 && alpha > 0 && owner == pid else { continue }
        guard let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
        if rect.width >= 60 && rect.height >= 40 {
            let wid = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            if wid != 0 { return (wid, rect) }
        }
    }
    return nil
}

func collectSecureRects(pid: pid_t, winRect: CGRect) -> [CGRect] {
    var rects: [CGRect] = []
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.02)
    var queue: [AXUIElement] = children(app)
    var head = 0
    var visited = 0
    while head < queue.count && visited < 200 {
        let el = queue[head]
        head += 1
        visited += 1
        AXUIElementSetMessagingTimeout(el, 0.02)
        let role = stringAttribute(el, kAXRoleAttribute as CFString)
        let subrole = stringAttribute(el, kAXSubroleAttribute as CFString)
        if axIsSecureControl(role, subrole) {
            if let pt = pointAttribute(el, kAXPositionAttribute as CFString),
               let sz = sizeAttribute(el, kAXSizeAttribute as CFString) {
                let rect = CGRect(x: pt.x, y: pt.y, width: sz.width, height: sz.height)
                if winRect.intersects(rect) { rects.append(rect) }
            }
            continue
        }
        if queue.count < 400 {
            let kids = children(el)
            if kids.count <= 64 { queue.append(contentsOf: kids) }
        }
    }
    return rects
}

func blackoutRects(_ image: CGImage, winRect: CGRect, rects: [CGRect]) -> CGImage {
    if rects.isEmpty { return image }
    let width = image.width
    let height = image.height
    guard width > 0, height > 0,
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
        return image
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let sx = CGFloat(width) / max(winRect.width, 1)
    let sy = CGFloat(height) / max(winRect.height, 1)
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    for rect in rects {
        let localX = (rect.origin.x - winRect.origin.x) * sx
        let localYTop = (rect.origin.y - winRect.origin.y) * sy
        // CGContext origin is bottom-left.
        let localY = CGFloat(height) - localYTop - rect.height * sy
        ctx.fill(CGRect(x: localX, y: localY, width: rect.width * sx, height: rect.height * sy))
    }
    return ctx.makeImage() ?? image
}

func captureWindowImage(windowID: CGWindowID, pid: pid_t, winRect: CGRect) -> CGImage? {
    guard #available(macOS 14.0, *) else { return nil }
    let lock = NSLock()
    var captured: CGImage?
    var finished = false
    SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
        guard error == nil, let content = content,
              let matched = content.windows.first(where: { $0.windowID == windowID && $0.owningApplication?.processID == pid }) else {
            lock.lock(); finished = true; lock.unlock()
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: matched)
        let config = SCStreamConfiguration()
        let scale = min(1.0, 1440.0 / max(winRect.width, winRect.height))
        config.width = Int((winRect.width * scale).rounded())
        config.height = Int((winRect.height * scale).rounded())
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, capErr in
            lock.lock()
            if let image = image, capErr == nil { captured = image }
            finished = true
            lock.unlock()
        }
    }
    // Pump the main run loop so ScreenCaptureKit's main-queue callbacks can run.
    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
        lock.lock(); let done = finished; lock.unlock()
        if done { break }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    lock.lock(); defer { lock.unlock() }
    return captured
}

func ocrCommand(_ options: Options) -> Never {
    let startMs = monotonicMs()
    if IsSecureEventInputEnabled() || screenLocked() {
        json(["ok": false, "blocked": true, "reason": "blocked", "items": [], "elapsedMs": 0])
    }
    if !CGPreflightScreenCaptureAccess() {
        json(["ok": false, "blocked": false, "reason": "screen-permission", "items": [], "elapsedMs": 0])
    }
    let targetPID = options.pid ?? frontmostPID() ?? 0
    guard targetPID > 0, let running = NSRunningApplication(processIdentifier: targetPID) else {
        json(["ok": false, "blocked": false, "reason": "no-app", "items": [], "elapsedMs": 0])
    }
    let appName = running.localizedName ?? ""
    let bundleId = running.bundleIdentifier ?? ""
    guard let (windowID, winRect) = findNormalWindow(pid: targetPID) else {
        json(["ok": false, "blocked": false, "reason": "no-window", "app": appName, "bundleId": bundleId,
              "pid": Int(targetPID), "items": [], "elapsedMs": 0])
    }
    guard var image = captureWindowImage(windowID: windowID, pid: targetPID, winRect: winRect) else {
        json(["ok": false, "blocked": false, "reason": "capture-failed", "app": appName, "bundleId": bundleId,
              "pid": Int(targetPID), "items": [], "elapsedMs": 0])
    }
    let secureRects = collectSecureRects(pid: targetPID, winRect: winRect)
    image = blackoutRects(image, winRect: winRect, rects: secureRects)

    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .fast
    request.usesLanguageCorrection = false
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do {
        try handler.perform([request])
    } catch {
        json(["ok": false, "blocked": false, "reason": "ocr-failed", "app": appName, "bundleId": bundleId,
              "pid": Int(targetPID), "items": [], "elapsedMs": 0])
    }

    var items: [[String: Any]] = []
    for observation in request.results ?? [] {
        if items.count >= options.maxItems { break }
        guard let candidate = observation.topCandidates(1).first else { continue }
        let text = cleanText(candidate.string, maxLen: 160)
        if text.isEmpty { continue }
        let nb = observation.boundingBox
        let x = winRect.origin.x + nb.origin.x * winRect.width
        let y = winRect.origin.y + (1.0 - nb.origin.y - nb.size.height) * winRect.height
        let w = nb.size.width * winRect.width
        let h = nb.size.height * winRect.height
        if !x.isFinite || !y.isFinite || w < 2.0 || h < 2.0 { continue }
        items.append([
            "text": text,
            "x": (x * 10.0).rounded() / 10.0,
            "y": (y * 10.0).rounded() / 10.0,
            "w": (w * 10.0).rounded() / 10.0,
            "h": (h * 10.0).rounded() / 10.0,
            "cx": ((x + w * 0.5) * 10.0).rounded() / 10.0,
            "cy": ((y + h * 0.5) * 10.0).rounded() / 10.0,
            "confidence": (Double(candidate.confidence) * 1000.0).rounded() / 1000.0
        ])
    }
    let elapsed = ((monotonicMs() - startMs) * 100.0).rounded() / 100.0
    json(["ok": true, "blocked": false, "app": appName, "bundleId": bundleId,
          "pid": Int(targetPID), "window_id": Int(windowID), "elapsedMs": elapsed, "items": items])
}

// ── crop (image crop + optional fit-scale for zoom / auto-zoom retry) ──────

func cropCommand(_ options: Options) -> Never {
    if options.inputPath.isEmpty { fail("crop requires --input") }
    let url = URL(fileURLWithPath: options.inputPath)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fail("could not read image: \(options.inputPath)")
    }
    var rect: CGRect
    if let region = options.region, region.count == 4 {
        rect = CGRect(x: region[0], y: region[1], width: region[2], height: region[3])
    } else if let x = options.x, let y = options.y, let w = argument("--width", in: CommandLine.arguments).flatMap(Int.init),
              let h = argument("--height", in: CommandLine.arguments).flatMap(Int.init) {
        rect = CGRect(x: x, y: y, width: w, height: h)
    } else {
        rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    }
    rect = rect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    if rect.width < 1 || rect.height < 1 { fail("crop rect is outside the image") }
    let cropped = image.cropping(to: rect) ?? image

    let targetW: Int
    let targetH: Int
    if let fit = options.fitEdge {
        let longest = max(cropped.width, cropped.height)
        let scale = Double(fit) / Double(max(longest, 1))
        targetW = max(1, Int((Double(cropped.width) * scale).rounded()))
        targetH = max(1, Int((Double(cropped.height) * scale).rounded()))
    } else {
        let longest = max(cropped.width, cropped.height)
        let scale = longest > options.maxEdge ? Double(options.maxEdge) / Double(longest) : 1.0
        targetW = max(1, Int((Double(cropped.width) * scale).rounded()))
        targetH = max(1, Int((Double(cropped.height) * scale).rounded()))
    }

    let outputImage: CGImage
    if targetW != cropped.width || targetH != cropped.height {
        guard let ctx = CGContext(data: nil, width: targetW, height: targetH, bitsPerComponent: 8,
                                  bytesPerRow: targetW * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            fail("could not allocate crop bitmap")
        }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        outputImage = ctx.makeImage() ?? cropped
    } else {
        outputImage = cropped
    }

    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
        fail("could not create image destination")
    }
    let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: options.quality]
    CGImageDestinationAddImage(dest, outputImage, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fail("could not encode crop") }

    var payload: [String: Any] = [
        "ok": true,
        "width": targetW,
        "height": targetH,
        "source_width": image.width,
        "source_height": image.height,
        "crop": ["x": rect.origin.x, "y": rect.origin.y, "width": rect.width, "height": rect.height],
        "media_type": "image/jpeg"
    ]
    if !options.outputPath.isEmpty {
        do {
            try (data as Data).write(to: URL(fileURLWithPath: options.outputPath))
            payload["path"] = options.outputPath
        } catch {
            fail("could not write output: \(error)")
        }
    } else {
        payload["data"] = (data as Data).base64EncodedString()
    }
    json(payload)
}

// ── Dispatch ───────────────────────────────────────────────────────────────

let options = parseOptions()
switch options.command {
case "snapshot": snapshot(options)
case "perform": perform(options)
case "pointer": pointer(options)
case "input": inputCommand(options)
case "screen": screenCommand()
case "state": stateCommand()
case "ocr": ocrCommand(options)
case "crop": cropCommand(options)
case "permissions": json(["trusted": trusted(prompt: CommandLine.arguments.contains("--prompt"))])
default: fail("Unknown command: \(options.command)")
}

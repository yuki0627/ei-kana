import Cocoa
import Carbon
import IOKit.hid
import os

// This local build observes keys without intercepting or recording typed input.
// Any physical keyboard may initiate a Command tap, regardless of model or connection.
struct CommandTapTracker {
    struct Key: Hashable {
        let device: UInt64
        let page: UInt32
        let usage: UInt32

        var isCommand: Bool { page == 0x07 && (usage == 0xe3 || usage == 0xe7) }
    }

    enum DropReason: String {
        // chord: another key pressed during the tap (a normal shortcut such as ⌘C).
        case heldNotEmpty, chord, otherModifier, mouseButton, notTargetDevice, disabled
    }

    struct Drop {
        let reason: DropReason
        var heldCount = 0
    }

    private var held: Set<Key> = []
    private var candidate: Key?
    private var pendingDrops: [Key: Drop] = [:]
    private(set) var completedDrop: Drop?

    var heldCount: Int { held.count }

    mutating func pruneHeld(keeping isStillHeld: (Key) -> Bool) -> Int {
        let previous = held
        held = previous.filter(isStillHeld)
        for key in previous.subtracting(held) {
            pendingDrops.removeValue(forKey: key)
            if candidate == key { candidate = nil }
        }
        return previous.count - held.count
    }

    mutating func update(_ key: Key, pressed: Bool, eligible: Bool) -> UInt32? {
        update(key, pressed: pressed, blockedBy: eligible ? nil : .disabled)
    }

    mutating func update(_ key: Key, pressed: Bool, blockedBy: DropReason?) -> UInt32? {
        completedDrop = nil
        if pressed {
            guard !held.contains(key) else { return nil } // Ignore duplicate / repeat reports.
            cancel(with: chordDrop(for: key))
            if key.isCommand {
                if let reason = blockedBy {
                    pendingDrops[key] = Drop(reason: reason)
                } else if held.isEmpty {
                    candidate = key
                } else {
                    pendingDrops[key] = Drop(reason: .heldNotEmpty, heldCount: held.count)
                }
            }
            held.insert(key)
        } else {
            guard held.remove(key) != nil else {
                cancel() // A release without an observed press cannot be a tap.
                return nil
            }
            completedDrop = pendingDrops.removeValue(forKey: key)
            if candidate == key {
                candidate = nil
                if let reason = blockedBy {
                    completedDrop = Drop(reason: reason)
                } else if held.isEmpty {
                    return key.usage
                }
            } else {
                cancel(with: chordDrop(for: key))
            }
        }
        return nil
    }

    private func chordDrop(for key: Key) -> Drop {
        if key.page == 0x07 && (0xe0...0xe7).contains(key.usage) && !key.isCommand {
            return Drop(reason: .otherModifier)
        }
        return Drop(reason: .chord)
    }

    mutating func seedHeld(_ key: Key) {
        held.insert(key)
        cancel(with: chordDrop(for: key))
    }

    mutating func cancel(with drop: Drop? = nil) {
        if let candidate, let drop { pendingDrops[candidate] = drop }
        candidate = nil
    }

    mutating func removeDevice(_ device: UInt64) {
        _ = pruneHeld { $0.device != device }
        cancel(with: Drop(reason: .notTargetDevice))
    }

    mutating func reset() {
        held.removeAll()
        pendingDrops.removeAll()
        completedDrop = nil
        candidate = nil
    }
}

// 入力ソース情報
struct InputSourceInfo: Identifiable, Hashable {
    let id: String
    let name: String
}

class KeyboardMonitor: ObservableObject {
    @Published var isEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "isEnabled")
            tapTracker.cancel(with: .init(reason: .disabled))
        }
    }

    @Published var englishInputSourceID: String {
        didSet {
            UserDefaults.standard.set(englishInputSourceID, forKey: "englishInputSourceID")
        }
    }

    @Published var japaneseInputSourceID: String {
        didSet {
            UserDefaults.standard.set(japaneseInputSourceID, forKey: "japaneseInputSourceID")
        }
    }

    @Published private(set) var hasInputMonitoringAccess = false
    @Published private(set) var monitoringStatus = "Starting keyboard monitor…"
    // Sending the JIS Eisu/Kana keys needs Accessibility (event posting).
    @Published private(set) var hasPostEventAccess = false

    private let logger = Logger(subsystem: "com.yuki.ei-kana", category: "monitor")
    private(set) var lastHIDEvent: Date?
    private(set) var lastDrop: CommandTapTracker.Drop?
    var heldCount: Int { tapTracker.heldCount }

    private var hidManager: IOHIDManager?
    private var permissionTimer: Timer?
    private var targetDevices: Set<UInt64> = []
    private var knownDevices: [IOHIDDevice: UInt64] = [:]
    private var devicesByID: [UInt64: IOHIDDevice] = [:]
    private var tapTracker = CommandTapTracker()
    private var wakeObserver: NSObjectProtocol?
    private var mouseMonitors: [Any] = []

    init() {
        // デフォルト値を先に設定（self参照前に必要）
        let defaultEnglish = "com.apple.keylayout.ABC"
        let defaultJapanese = "com.google.inputmethod.Japanese"

        self.englishInputSourceID = UserDefaults.standard.string(forKey: "englishInputSourceID") ?? defaultEnglish
        self.japaneseInputSourceID = UserDefaults.standard.string(forKey: "japaneseInputSourceID") ?? defaultJapanese
        self.isEnabled = UserDefaults.standard.object(forKey: "isEnabled") as? Bool ?? true
    }

    // 選択可能な入力ソース一覧を取得
    func getSelectableInputSources() -> [InputSourceInfo] {
        let conditions = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
        guard let sources = TISCreateInputSourceList(conditions, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []
        }

        var result: [InputSourceInfo] = []
        for source in sources {
            if let selectablePtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsSelectCapable) {
                let selectable = Unmanaged<CFBoolean>.fromOpaque(selectablePtr).takeUnretainedValue() == kCFBooleanTrue
                if !selectable { continue }
            }

            if let sourceID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
               let localizedName = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) {
                let id = Unmanaged<CFString>.fromOpaque(sourceID).takeUnretainedValue() as String
                let name = Unmanaged<CFString>.fromOpaque(localizedName).takeUnretainedValue() as String
                result.append(InputSourceInfo(id: id, name: name))
            }
        }
        return result
    }

    func start() {
        guard permissionTimer == nil else { return }
        // Listening needs Input Monitoring, not Accessibility or event-posting access.
        requestInputMonitoringPermission()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshInputMonitoring()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.logger.notice("Woke from sleep")
            // Do not carry a partial tap or held-key state across sleep.
            self?.stopHIDManager()
            self?.refreshInputMonitoring()
        }
    }

    func requestInputMonitoringPermission() {
        if !CGPreflightListenEventAccess() {
            _ = CGRequestListenEventAccess()
        }
        refreshInputMonitoring()
    }

    func requestPostEventPermission() {
        if !CGPreflightPostEventAccess() {
            _ = CGRequestPostEventAccess()
        }
        refreshInputMonitoring()
    }

    private func refreshInputMonitoring() {
        hasPostEventAccess = CGPreflightPostEventAccess()
        hasInputMonitoringAccess = CGPreflightListenEventAccess()
        guard hasInputMonitoringAccess else {
            stopHIDManager()
            monitoringStatus = "Input Monitoring permission required"
            return
        }
        if hidManager == nil { startHIDManager() }
    }

    private func startHIDManager() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Watch all keyboards: keys on any keyboard must cancel a Command chord.
        // Consumer controls are also observed so volume/media chords do not switch IME.
        let matches: [[String: Any]] = [
            [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x06],
            [kIOHIDDeviceUsagePageKey: 0x0c, kIOHIDDeviceUsageKey: 0x01]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard result == kIOReturnSuccess, let context = context else { return }
            Unmanaged<KeyboardMonitor>.fromOpaque(context).takeUnretainedValue().deviceAdded(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<KeyboardMonitor>.fromOpaque(context).takeUnretainedValue().deviceRemoved(device)
        }, context)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard let context = context else { return }
            let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.lastHIDEvent = Date()
            guard result == kIOReturnSuccess else {
                monitor.tapTracker.cancel()
                return
            }
            monitor.handleValue(value)
        }, context)
        hidManager = manager
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        // Never use kIOHIDOptionsTypeSeizeDevice: normal key delivery stays with macOS.
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            logger.error("HID monitor open failed")
            stopHIDManager()
            monitoringStatus = "Keyboard monitor unavailable (\(result)); retrying…"
            return
        }
        logger.notice("HID monitor started")
        let mouseDowns: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let observer = NSEvent.addGlobalMonitorForEvents(matching: mouseDowns, handler: { [weak self] _ in
            self?.tapTracker.cancel(with: .init(reason: .mouseButton))
        }) { mouseMonitors.append(observer) }
        if let observer = NSEvent.addLocalMonitorForEvents(matching: mouseDowns, handler: { [weak self] event in
            self?.tapTracker.cancel(with: .init(reason: .mouseButton))
            return event
        }) { mouseMonitors.append(observer) }
        if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
            for device in devices { deviceAdded(device) }
        }
        updateMonitoringStatus()
    }

    private func deviceID(_ device: IOHIDDevice) -> UInt64? {
        if let identifier = knownDevices[device] { return identifier }
        var identifier: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &identifier) == KERN_SUCCESS else {
            return nil // Unknown origin must never initiate a switch.
        }
        return identifier
    }

    private func isTargetDevice(_ device: IOHIDDevice) -> Bool {
        return IOHIDDeviceConformsTo(device, 0x01, 0x06)
    }

    private func deviceAdded(_ device: IOHIDDevice) {
        guard knownDevices[device] == nil else { return }
        guard let identifier = deviceID(device) else { return }
        knownDevices[device] = identifier
        devicesByID[identifier] = device
        logger.notice("HID device added, count \(self.knownDevices.count, privacy: .public)")
        tapTracker.cancel()
        if isTargetDevice(device) { targetDevices.insert(identifier) }
        // Seed cached physical state, including keys already down when the app starts.
        if let elements = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] {
            for element in elements {
                guard (1...4).contains(IOHIDElementGetType(element).rawValue) else { continue }
                let page = IOHIDElementGetUsagePage(element)
                let usage = IOHIDElementGetUsage(element)
                guard isTrackedKey(page: page, usage: usage) else { continue }
                withUnsafeTemporaryAllocation(of: Unmanaged<IOHIDValue>.self, capacity: 1) { buffer in
                    guard let pointer = buffer.baseAddress,
                          IOHIDDeviceGetValue(device, element, pointer) == kIOReturnSuccess else { return }
                    let value = pointer.pointee.takeUnretainedValue()
                    if IOHIDValueGetLength(value) <= MemoryLayout<CFIndex>.size,
                       IOHIDValueGetIntegerValue(value) != 0 {
                        tapTracker.seedHeld(.init(device: identifier, page: page, usage: usage))
                    }
                }
            }
        }
        updateMonitoringStatus()
    }

    private func deviceRemoved(_ device: IOHIDDevice) {
        if let identifier = deviceID(device) {
            targetDevices.remove(identifier)
            tapTracker.removeDevice(identifier)
            knownDevices.removeValue(forKey: device)
            devicesByID.removeValue(forKey: identifier)
            logger.notice("HID device removed, count \(self.knownDevices.count, privacy: .public)")
        } else {
            tapTracker.cancel()
        }
        updateMonitoringStatus()
    }

    private func updateMonitoringStatus() {
        monitoringStatus = targetDevices.isEmpty ? "Waiting for a keyboard" : "Ready"
    }

    private func isTrackedKey(page: UInt32, usage: UInt32) -> Bool {
        (page == 0x07 && (0x04...0xe7).contains(usage)) || (page == 0x0c && usage != 0)
    }

    private func handleValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let device = IOHIDElementGetDevice(element)
        guard let identifier = deviceID(device) else {
            tapTracker.cancel()
            return
        }
        guard IOHIDValueGetLength(value) <= MemoryLayout<CFIndex>.size else {
            tapTracker.cancel()
            return
        }
        let page = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let pressed = IOHIDValueGetIntegerValue(value) != 0
        guard isTrackedKey(page: page, usage: usage) else {
            // Vendor-defined Fn / other controls may not have a standard keyboard usage.
            if pressed { tapTracker.cancel(with: .init(reason: .otherModifier)) }
            return
        }
        let key = CommandTapTracker.Key(device: identifier, page: page, usage: usage)
        var blockedBy: CommandTapTracker.DropReason?
        if key.isCommand {
            if pressed && tapTracker.heldCount > 0 {
                // Preserve a duplicate Command press even if its current value cannot be read.
                var unreadable = 0
                let pruned = tapTracker.pruneHeld { [self] held in
                    if held == key { return true }
                    switch physicalState(held) {
                    case .down: return true
                    case .up: return false
                    case .unknown:
                        unreadable += 1
                        return true
                    }
                }
                if pruned > 0 { logger.notice("Pruned stale held keys, count \(pruned, privacy: .public)") }
                if unreadable > 0 { logger.notice("Kept unreadable held keys, count \(unreadable, privacy: .public)") }
            }
            blockedBy = commandBlockReason(for: identifier)
        }
        let command = tapTracker.update(key, pressed: pressed, blockedBy: blockedBy)
        if let drop = tapTracker.completedDrop { recordDrop(drop) }
        guard let command else { return }
        // Keep the HID callback short; queued work must still be enabled and connected.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.isEnabled else {
                self.recordDrop(.init(reason: .disabled))
                return
            }
            guard self.targetDevices.contains(identifier) else {
                self.recordDrop(.init(reason: .notTargetDevice))
                return
            }
            if command == 0xe3 { self.switchToEnglish() } else { self.switchToJapanese() }
        }
    }

    private func commandBlockReason(for identifier: UInt64) -> CommandTapTracker.DropReason? {
        if !isEnabled { return .disabled }
        if !targetDevices.contains(identifier) { return .notTargetDevice }
        let otherModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
        if !CGEventSource.flagsState(.combinedSessionState).intersection(otherModifiers).isEmpty {
            return .otherModifier
        }
        if NSEvent.pressedMouseButtons != 0 { return .mouseButton }
        return nil
    }

    private enum PhysicalState { case down, up, unknown }

    // Only a key that reads as released (or whose device is gone) counts as stale.
    // When the state cannot be read, keep the key: a wrong prune could fire a tap mid-chord.
    private func physicalState(_ key: CommandTapTracker.Key) -> PhysicalState {
        guard let device = devicesByID[key.device] else { return .up }
        let match = [kIOHIDElementUsagePageKey: key.page, kIOHIDElementUsageKey: key.usage]
        let elements = (IOHIDDeviceCopyMatchingElements(device, match as CFDictionary, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? [])
            .filter { (1...4).contains(IOHIDElementGetType($0).rawValue) }
        var state: PhysicalState = .unknown
        for element in elements {
            let read: PhysicalState = withUnsafeTemporaryAllocation(of: Unmanaged<IOHIDValue>.self, capacity: 1) { buffer in
                guard let pointer = buffer.baseAddress,
                      IOHIDDeviceGetValue(device, element, pointer) == kIOReturnSuccess else { return .unknown }
                let value = pointer.pointee.takeUnretainedValue()
                guard IOHIDValueGetLength(value) <= MemoryLayout<CFIndex>.size else { return .unknown }
                return IOHIDValueGetIntegerValue(value) != 0 ? .down : .up
            }
            if read == .down { return .down }
            if read == .up { state = .up }
        }
        return state
    }

    private func recordDrop(_ drop: CommandTapTracker.Drop) {
        // Normal shortcuts are expected; keep them out of the log and the menu.
        guard drop.reason != .chord else { return }
        lastDrop = drop
        if drop.reason == .heldNotEmpty {
            logger.notice("Dropped Command tap: heldNotEmpty (\(drop.heldCount, privacy: .public))")
        } else {
            logger.notice("Dropped Command tap: \(drop.reason.rawValue, privacy: .public)")
        }
    }

    private func switchToEnglish() {
        switchToInputSource(englishInputSourceID, language: "English")
    }

    private func switchToJapanese() {
        switchToInputSource(japaneseInputSourceID, language: "Japanese")
    }

    private func switchToInputSource(_ targetID: String, language: String) {
        let conditions = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
        guard let sources = TISCreateInputSourceList(conditions, false)?.takeRetainedValue() as? [TISInputSource] else {
            return
        }

        let selectableSources: [(String, TISInputSource)] = sources.compactMap { source in
            guard let selectable = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsSelectCapable),
                  Unmanaged<CFBoolean>.fromOpaque(selectable).takeUnretainedValue() == kCFBooleanTrue,
                  let sourceID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
            return (Unmanaged<CFString>.fromOpaque(sourceID).takeUnretainedValue() as String, source)
        }
        // Exact IDs distinguish Google Hiragana (.base) from Alphanumeric (.Roman).
        // Retain only the old Google parent-ID fallback, with an explicit mode order.
        let fallbackIDs = targetID == "com.google.inputmethod.Japanese" ? [
            "com.google.inputmethod.Japanese.base", "com.google.inputmethod.Japanese.Roman"
        ] : []
        for identifier in [targetID] + fallbackIDs {
            if let (_, source) = selectableSources.first(where: { $0.0 == identifier }) {
                let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
                // Within one IME (e.g. Google Alphanumeric <-> Hiragana), send the JIS Eisu/Kana key
                // instead of TISSelectInputSource. The key reaches the focused app like the Globe key,
                // so Electron apps such as Slack switch reliably.
                // Send it even when the system already reports the target: the menu can show Hiragana
                // while the focused app is still typing letters, and the key resyncs that app.
                let currentID = inputSourceString(current, kTISPropertyInputSourceID) ?? ""
                if let keyCode = modeKeyCode(from: currentID, to: identifier, selectableIDs: selectableSources.map { $0.0 }),
                   postKey(keyCode) {
                    // The key normally lands on the target. If it does not (e.g. 英数 picked another
                    // layout), fall back to TISSelectInputSource.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        guard let self = self else { return }
                        let now = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
                        let needsFallback = self.inputSourceString(now, kTISPropertyInputSourceID) != identifier
                        self.logger.info("Posted \(language, privacy: .public) switch, 0.3s fallback ran \(needsFallback, privacy: .public)")
                        guard needsFallback else { return }
                        if TISSelectInputSource(source) == noErr, self.isCJKV(identifier) {
                            self.showTemporaryInputWindow()
                        }
                    }
                    return
                }
                if inputSourceString(current, kTISPropertyInputSourceID) == identifier { return }
                // Apply the workaround even within one IME (e.g. Google Alphanumeric -> Hiragana):
                // Electron apps such as Slack miss that mode change too.
                if TISSelectInputSource(source) == noErr {
                    logger.info("Selected \(language, privacy: .public) input source, 0.3s fallback ran false")
                    if isCJKV(identifier) { showTemporaryInputWindow() }
                }
                return
            }
        }
    }

    // True when the Eisu/Kana keys can switch between the two chosen input sources,
    // so only those users are asked for Accessibility.
    var needsPostEventAccess: Bool {
        let ids = selectableInputSourceIDs()
        return modeKeyCode(from: japaneseInputSourceID, to: englishInputSourceID, selectableIDs: ids) != nil
            && modeKeyCode(from: englishInputSourceID, to: japaneseInputSourceID, selectableIDs: ids) != nil
    }

    // The JIS key that moves from `currentID` to `targetID`, or nil when no key does that reliably.
    // Also returned when already on the target, because the key resyncs an app that missed a change.
    private func modeKeyCode(from currentID: String, to targetID: String, selectableIDs: [String]) -> CGKeyCode? {
        // Modes of one IME (Google Alphanumeric <-> Hiragana, Kotoeri Roman <-> Hiragana).
        if imeFamily(currentID) == imeFamily(targetID), let keyCode = jisModeKeyCode(for: targetID) {
            return keyCode
        }
        // A plain layout (ABC) <-> Kotoeri Hiragana. かな turns Kotoeri on from any layout.
        // 英数 leaves Kotoeri for the plain layout only when Kotoeri has no Roman mode turned on
        // (with one, 英数 stays in Kotoeri) and exactly one plain layout is on.
        let isLayout: (String) -> Bool = { $0.hasPrefix("com.apple.keylayout.") }
        let isKotoeri: (String) -> Bool = { self.imeFamily($0) == "kotoeri" }
        if isKotoeri(targetID), jisModeKeyCode(for: targetID) == CGKeyCode(kVK_JIS_Kana),
           isLayout(currentID) {
            return CGKeyCode(kVK_JIS_Kana)
        }
        if isLayout(targetID), isKotoeri(currentID) || currentID == targetID {
            let kotoeriRomanOn = selectableIDs.contains { isKotoeri($0) && jisModeKeyCode(for: $0) == CGKeyCode(kVK_JIS_Eisu) }
            let layoutCount = selectableIDs.filter(isLayout).count
            if !kotoeriRomanOn && layoutCount == 1 { return CGKeyCode(kVK_JIS_Eisu) }
        }
        return nil
    }

    private func selectableInputSourceIDs() -> [String] {
        let conditions = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
        guard let sources = TISCreateInputSourceList(conditions, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []
        }
        return sources.compactMap { source in
            guard let selectable = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsSelectCapable),
                  Unmanaged<CFBoolean>.fromOpaque(selectable).takeUnretainedValue() == kCFBooleanTrue else { return nil }
            return inputSourceString(source, kTISPropertyInputSourceID)
        }
    }

    private func imeFamily(_ sourceID: String) -> String {
        if sourceID.hasPrefix("com.google.inputmethod.Japanese") { return "google" }
        if sourceID.hasPrefix("com.apple.inputmethod.Kotoeri") { return "kotoeri" }
        return sourceID
    }

    // JIS 英数 (kVK_JIS_Eisu) for alphanumeric modes, かな (kVK_JIS_Kana) for Hiragana modes.
    private func jisModeKeyCode(for sourceID: String) -> CGKeyCode? {
        let hiraganaIDs: Set<String> = [
            "com.google.inputmethod.Japanese",
            "com.google.inputmethod.Japanese.base",
            "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese",
            "com.apple.inputmethod.Kotoeri.KanaTyping.Japanese"
        ]
        let alphanumericIDs: Set<String> = [
            "com.google.inputmethod.Japanese.Roman",
            "com.apple.inputmethod.Kotoeri.RomajiTyping.Roman",
            "com.apple.inputmethod.Kotoeri.KanaTyping.Roman"
        ]
        if hiraganaIDs.contains(sourceID) { return CGKeyCode(kVK_JIS_Kana) }
        if alphanumericIDs.contains(sourceID) { return CGKeyCode(kVK_JIS_Eisu) }
        return nil
    }

    private func postKey(_ keyCode: CGKeyCode) -> Bool {
        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        // The tap fires right as Command is released, so the HID source can still report the
        // Command flag. Kotoeri ignores ⌘+英数/かな, so send the keys with no modifiers.
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func inputSourceString(_ source: TISInputSource, _ property: CFString) -> String? {
        guard let value = TISGetInputSourceProperty(source, property) else { return nil }
        return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
    }

    // CJKV（中国語・日本語・韓国語・ベトナム語）かどうかを判定
    private func isCJKV(_ sourceID: String) -> Bool {
        return sourceID.contains("Japanese") ||
               sourceID.contains("Chinese") ||
               sourceID.contains("Korean") ||
               sourceID.contains("Vietnamese")
    }

    // MARK: - TISSelectInputSource ワークアラウンド
    //
    // 本来は TISSelectInputSource を呼ぶだけでIMEが切り替わるべきだが、
    // macOSのCarbon API（TISSelectInputSource）には既知のバグがあり、
    // CJKV言語でElectronアプリ（Slack、LINEなど）にフォーカスがある場合、
    // メニューバーのIME表示は変わるが実際の入力は切り替わらない。
    //
    // このワークアラウンドは一時的にウィンドウを表示してフォーカスを奪い、
    // 「別アプリに移動して戻る」を人工的に再現することで問題を回避する。
    //
    // 参考:
    // - macism: https://github.com/laishulu/macism
    // - Karabiner-Elements Issue #1602: https://github.com/pqrs-org/Karabiner-Elements/issues/1602
    // - 詳細: docs/electron-ime-sync-issue.md
    //
    private var tempWindow: NSWindow?

    private func showTemporaryInputWindow(waitTimeMs: Int = 50) {
        // 前回のウィンドウがあれば閉じる
        tempWindow?.orderOut(nil)
        tempWindow = nil

        // 画面外に小さなウィンドウを作成
        let rect = NSRect(x: -100, y: -100, width: 1, height: 1)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        window.isReleasedWhenClosed = false

        tempWindow = window

        // ウィンドウを表示（メニューバーアプリではactivateを呼ばない）
        window.orderFrontRegardless()

        // 指定時間後にウィンドウを非表示
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(waitTimeMs)) { [weak self] in
            self?.tempWindow?.orderOut(nil)
            self?.tempWindow = nil
        }
    }

    private func stopHIDManager() {
        for observer in mouseMonitors { NSEvent.removeMonitor(observer) }
        mouseMonitors.removeAll()
        if let manager = hidManager {
            logger.notice("HID monitor stopped")
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerRegisterInputValueCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        hidManager = nil
        targetDevices.removeAll()
        knownDevices.removeAll()
        devicesByID.removeAll()
        tapTracker.reset()
    }

    func stop() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let wakeObserver = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        stopHIDManager()
        tempWindow?.orderOut(nil)
        tempWindow = nil
    }

    deinit {
        stop()
    }
}

import AppKit
import Combine
import CoreGraphics
import IOKit
import Darwin

/// One display attached to the machine.
struct DisplayInfo: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltIn: Bool
    /// 0 to 1, or nil for a display whose backlight is not ours to set, which
    /// is most external monitors.
    let brightness: Float?
    /// What the desktop is currently drawn at, in points.
    let resolution: CGSize
}

/// What is read about one display off the main thread. `DisplayInfo` adds the
/// name, which comes from `NSScreen` and so has to be looked up on main.
private struct DisplayRecord {
    let id: CGDirectDisplayID
    let isBuiltIn: Bool
    let brightness: Float?
    let resolution: CGSize
}

/// Everything one refresh reads.
private struct Reading {
    let records: [DisplayRecord]
    let isMirrored: Bool
    let isLidClosed: Bool
    let isNightShiftOn: Bool
    let nightShiftStrength: Float
    let isTrueToneAvailable: Bool
    let isTrueToneOn: Bool
}

/// One resolution a display will accept.
struct DisplayMode: Identifiable, Equatable {
    /// The size in points, which is what System Settings lists and what
    /// everything is laid out in. A Retina mode is half its pixel size.
    let size: CGSize
    let isCurrent: Bool
    /// Two pixels per point. Worth saying, because a display offers the same
    /// point size both ways and one of them is blurry.
    let isRetina: Bool
    /// Hertz, rounded. Zero for a mode that does not report one, which is what
    /// a display driven at its native timing does.
    let refreshRate: Int
    let mode: CGDisplayMode

    var id: String {
        "\(Int(size.width))x\(Int(size.height))\(isRetina ? "@2x" : "")@\(refreshRate)"
    }
    var label: String {
        "\(Int(size.width)) × \(Int(size.height))"
    }
    var refreshLabel: String? {
        refreshRate > 0 ? "\(refreshRate) Hz" : nil
    }
}

/// Brightness, Night Shift and True Tone.
///
/// All three are read and written directly. Nothing here opens a panel or
/// presses anything, which is the same standard the Bluetooth switch is held
/// to: where macOS exports a real call, the call is used.
///
/// `DisplayServicesGetBrightness` and `DisplayServicesSetBrightness` are not in
/// any published header, but they are plain C functions exported by
/// `DisplayServices` and they answer without an entitlement, verified on this
/// machine. Night Shift and True Tone are `CBBlueLightClient` and
/// `CBTrueToneClient` in `CoreBrightness`, reached through the Objective-C
/// runtime for the same reason.
final class DisplayManager: ObservableObject {
    /// One instance. Display state is a property of the machine, not of a
    /// bar, and there is one bar per screen: two managers on a two-monitor
    /// setup were each polling the same brightness and Night Shift state.
    static let shared = DisplayManager()

    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var isNightShiftOn = false
    @Published private(set) var nightShiftStrength: Float = 0
    @Published private(set) var isTrueToneAvailable = false
    @Published private(set) var isTrueToneOn = false
    /// Whether the displays are showing the same picture.
    ///
    /// Read only. The switch that set it is gone: mirroring two attached
    /// monitors is not what people mean by screen mirroring, and System
    /// Settings can still turn it on, in which case the bar should say so.
    @Published private(set) var isMirrored = false
    /// Whether this is a laptop running with the lid shut.
    ///
    /// The built-in panel is still there, it is simply not online, so it is
    /// missing from the list rather than listed as off. Worth saying: a laptop
    /// in clamshell has no brightness slider, no True Tone, and nothing here
    /// can explain why unless it says the lid is closed.
    @Published private(set) var isLidClosed = false
    /// Set when a control could not be reached at all, so the popup can say so
    /// rather than drawing a switch that does nothing.
    @Published private(set) var failure: String?

    private var timer: Timer?
    private var screenParametersObserver: NSObjectProtocol?

    /// Where every call to the brightness daemon runs, reads and writes alike.
    /// Night Shift and True Tone go through it, and a daemon that stops
    /// answering must hang this queue, never the bar. One serial queue also
    /// keeps a write ahead of the readback that follows it.
    private let queue = DispatchQueue(label: "stege.display", qos: .utility)
    /// Main thread only, like everything below it.
    private var isReading = false
    /// Set by a caller that needs a read after one it cannot join, such as a
    /// resolution change made while a tick was in flight, so that read started
    /// before the change. A tick that finds a read running just skips.
    private var isRefreshPending = false
    /// Counts the writes made here. A read that started before a write holds
    /// the old value, and assigning it would send a slider back under the
    /// pointer, so it is dropped.
    private var writeCount = 0

    private init() {
        // Only the lid is read on main. `NotificationCenterReader` drops the
        // first value of `$isLidClosed` as "the state at launch", which only
        // holds if the state is already there when it subscribes. It is
        // IOKit, so it never waits on the brightness daemon, and the rest
        // fills in from the first read below.
        isLidClosed = Self.readLidClosed()
        refresh()
        // Brightness moves from the keyboard and from ambient light without
        // telling anyone, so the popup would sit on a stale number. Only while
        // something is watching: the timer is started by the popup.
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // A monitor unplugged and plugged back in can land on a different
            // port, so the cached mapping has to go with it.
            DisplayDataChannel.forget()
            self?.refresh()
        }
    }

    deinit {
        timer?.invalidate()
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    /// Called when the popup opens and closes. Reading brightness is a cheap
    /// call, but there is no reason to make it while nothing is on screen.
    func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in self?.read(skippingIfBusy: true)
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Reading

    /// Reads on `queue`, then assigns on main. Callable only from main.
    func refresh() {
        read(skippingIfBusy: false)
    }

    private func read(skippingIfBusy: Bool) {
        guard !isReading else {
            if !skippingIfBusy { isRefreshPending = true }
            return
        }
        isReading = true
        // The dictionary is written on main, so it is copied here rather than
        // read from the queue.
        let external = Self.externalBrightness
        let started = writeCount
        queue.async { [weak self] in
            let reading = Self.read(external: external)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isReading = false
                // A read that a write overtook is dropped, so it asks for
                // another, or with the popup closed and no timer running the
                // list would stay stale.
                if self.writeCount == started {
                    self.apply(reading)
                } else {
                    self.isRefreshPending = true
                }
                if self.isRefreshPending {
                    self.isRefreshPending = false
                    self.read(skippingIfBusy: false)
                }
            }
        }
    }

    private static func read(external: [CGDirectDisplayID: Float]) -> Reading {
        Reading(
            records: activeDisplayRecords(external: external),
            isMirrored: CGDisplayIsInMirrorSet(CGMainDisplayID()) != 0,
            isLidClosed: readLidClosed(),
            isNightShiftOn: readNightShift(),
            nightShiftStrength: readNightShiftStrength(),
            isTrueToneAvailable: readTrueToneAvailable(),
            isTrueToneOn: readTrueTone())
    }

    /// Assigns only what changed. Every `@Published` assignment redraws what
    /// observes it, even with an equal value, so a blind assignment redrew the
    /// popup once a second with nothing different on screen.
    private func apply(_ reading: Reading) {
        let named = reading.records.map { record in
            DisplayInfo(
                id: record.id, name: Self.name(of: record.id),
                isBuiltIn: record.isBuiltIn, brightness: record.brightness,
                resolution: record.resolution)
        }
        assign(\.displays, named)
        assign(\.isMirrored, reading.isMirrored)
        assign(\.isLidClosed, reading.isLidClosed)
        assign(\.isNightShiftOn, reading.isNightShiftOn)
        assign(\.nightShiftStrength, reading.nightShiftStrength)
        assign(\.isTrueToneAvailable, reading.isTrueToneAvailable)
        assign(\.isTrueToneOn, reading.isTrueToneOn)
    }

    private func assign<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<DisplayManager, Value>,
        _ value: Value
    ) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    private static func activeDisplayRecords(
        external: [CGDirectDisplayID: Float]
    ) -> [DisplayRecord] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0
        else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success
        else { return [] }

        return ids.map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            return DisplayRecord(
                id: id,
                isBuiltIn: CGDisplayIsBuiltin(id) != 0,
                brightness: brightness(of: id, external: external),
                resolution: CGSize(
                    width: mode?.width ?? 0, height: mode?.height ?? 0))
        }
        // The built-in panel first, which is the one a laptop's brightness keys
        // act on and the one most people mean.
        .sorted { $0.isBuiltIn && !$1.isBuiltIn }
    }

    /// Whether the lid is shut, straight from the power management root.
    ///
    /// `AppleClamshellState` is published by `IOPMrootDomain` and is 1 while
    /// the lid is closed. Its absence is the answer for a desktop, which has no
    /// lid to ask about, so no separate laptop test is needed. Inferring it
    /// from a missing built-in display in `CGGetOnlineDisplayList` would work
    /// too, but `hw.model` on Apple Silicon is `Mac16,12` with nothing in it to
    /// say whether the machine is a laptop, so there would be no way to tell a
    /// closed lid from a Mac mini.
    private static func readLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        // Taken once: each `takeRetainedValue()` releases, and a second one on
        // the same value is a double release.
        let value = IORegistryEntryCreateCFProperty(
            root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) == true || (value as? Int) == 1
    }

    /// The name macOS shows in System Settings, where it publishes one. Main
    /// thread only, `NSScreen.screens` is not safe to read from another.
    private static func name(of id: CGDirectDisplayID) -> String {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
                == id
        }
        if let name = screen?.localizedName, !name.isEmpty { return name }
        return CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display"
    }

    // MARK: - Resolution

    /// The resolutions a display will accept, as System Settings lists them.
    ///
    /// `CGDisplayCopyAllDisplayModes` hands back everything the panel can do,
    /// which is dozens of entries: every refresh rate, every pixel encoding,
    /// and modes macOS will not put a desktop on. Only the usable ones are
    /// kept, one per point size, preferring the Retina version where a
    /// display offers the same size both ways, and the list is capped so a
    /// monitor with twenty modes does not make a popup taller than the screen.
    func modes(for display: DisplayInfo) -> [DisplayMode] {
        let options =
            [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue]
            as CFDictionary
        guard
            let all = CGDisplayCopyAllDisplayModes(display.id, options)
                as? [CGDisplayMode]
        else { return [] }

        let current = CGDisplayCopyDisplayMode(display.id)
        var best: [String: DisplayMode] = [:]
        for mode in all where mode.isUsableForDesktopGUI() {
            let size = CGSize(width: mode.width, height: mode.height)
            let isRetina = mode.pixelWidth > mode.width
            let key = "\(mode.width)x\(mode.height)"
            let candidate = DisplayMode(
                size: size,
                isCurrent: mode.ioDisplayModeID == current?.ioDisplayModeID,
                isRetina: isRetina,
                refreshRate: Int(mode.refreshRate.rounded()),
                mode: mode)
            // The current mode always wins its slot, so the tick is never on a
            // row that is not the one in use. Otherwise the sharper of the two,
            // then the faster: a display offering the same size at 60 and 120
            // should be listed at 120.
            if let existing = best[key] {
                if existing.isCurrent { continue }
                if candidate.isCurrent
                    || (isRetina && !existing.isRetina)
                    || (isRetina == existing.isRetina
                        && candidate.refreshRate > existing.refreshRate)
                {
                    best[key] = candidate
                }
            } else {
                best[key] = candidate
            }
        }
        let sorted = best.values.sorted {
            $0.size.width * $0.size.height > $1.size.width * $1.size.height
        }
        return Self.window(of: 6, around: sorted)
    }

    /// At most `count` modes, centred on the one in use.
    ///
    /// This used to be `prefix(6)`, the six largest, and on a MacBook Air the
    /// mode actually in use is the eighth of fourteen: the list showed six
    /// resolutions, none of them the current one, and so no checkmark anywhere.
    /// Measured against a running system, current 1470x956 sat below 2560x1664,
    /// 2560x1600, 2048x1332, 2048x1280, 1920x1200, 1710x1112 and 1710x1068.
    ///
    /// A window around the current mode also reads better than the top of the
    /// list: the useful neighbours of what you are using are the next size up
    /// and the next size down, which is what System Settings offers. The
    /// arithmetic is `ListWindow`, which is under test.
    static func window(of count: Int, around modes: [DisplayMode])
        -> [DisplayMode]
    {
        let range = ListWindow.range(
            count: count,
            around: modes.firstIndex(where: \.isCurrent),
            total: modes.count)
        return Array(modes[range])
    }

    /// Applied inside a configuration transaction, which is what makes the
    /// change atomic and lets macOS put it back if the display cannot show it.
    func setMode(_ mode: DisplayMode, on display: DisplayInfo) {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success,
            let configuration
        else {
            failure = "The resolution could not be changed"
            return
        }
        CGConfigureDisplayWithDisplayMode(
            configuration, display.id, mode.mode, nil)
        // For this login session only. Writing it permanently is System
        // Settings' job, and a menu bar should not leave a display in a state
        // that survives a restart without being asked to.
        guard CGCompleteDisplayConfiguration(configuration, .forSession)
            == .success
        else {
            failure = "The resolution could not be changed"
            return
        }
        refresh()
    }

    // MARK: - Brightness

    func setBrightness(_ value: Float, on display: DisplayInfo) {
        let clamped = min(1, max(0, value))
        if !display.isBuiltIn {
            Self.externalBrightness[display.id] = clamped
            store(clamped, on: display)
            // Called here, on the thread the slider steps arrive on, and not
            // from a global queue: two steps handed to separate threads can
            // reach the coalescer out of order and leave the monitor one step
            // off the slider. It returns at once, the write itself runs on the
            // channel's own queue.
            DisplayDataChannel.setBrightness(clamped, on: display.id)
            return
        }
        guard let set = Self.setBrightnessFunction else {
            failure = "Brightness cannot be set on this system"
            return
        }
        guard set(display.id, clamped) == 0 else { return }
        store(clamped, on: display)
    }

    /// Written straight back rather than waiting for the next poll, so the
    /// slider does not spring back under the pointer.
    private func store(_ value: Float, on display: DisplayInfo) {
        writeCount += 1
        guard let index = displays.firstIndex(where: { $0.id == display.id })
        else { return }
        displays[index] = DisplayInfo(
            id: display.id, name: display.name,
            isBuiltIn: display.isBuiltIn, brightness: value,
            resolution: display.resolution)
    }

    /// Moves one display by `delta`, for the widget's scroll wheel.
    ///
    /// The built-in panel when there is one, because that is what the
    /// brightness keys act on and what a scroll over the bar most obviously
    /// means. With the lid shut there is none, so the first monitor that
    /// answers over the cable takes it instead.
    func nudgeBrightness(by delta: Float) {
        let display = displays.first { $0.isBuiltIn && $0.brightness != nil }
            ?? displays.first { $0.brightness != nil }
        guard let display, let current = display.brightness else { return }
        setBrightness(current + delta, on: display)
    }

    /// The built-in panel answers `DisplayServices` directly. An external one
    /// only answers over the cable, which costs a round trip and cannot be on
    /// the once-a-second poll, so the last reading is used and
    /// `readExternalBrightness` is what refreshes it.
    private static func brightness(
        of id: CGDirectDisplayID, external: [CGDirectDisplayID: Float]
    ) -> Float? {
        if CGDisplayIsBuiltin(id) == 0 { return external[id] }
        guard let get = getBrightnessFunction else { return nil }
        var value: Float = 0
        guard get(id, &value) == 0 else { return nil }
        return value
    }

    /// What each external monitor last said its backlight was set to.
    nonisolated(unsafe) private static var externalBrightness:
        [CGDirectDisplayID: Float] = [:]

    /// Asks every external monitor over the cable, off the main thread.
    ///
    /// Called when the popup opens, not on the poll: a DDC exchange waits on
    /// the monitor and takes tens of milliseconds even when it goes well, and
    /// three times that when the first reply lands early.
    func readExternalBrightness() {
        let ids = displays.filter { !$0.isBuiltIn }.map(\.id)
        guard !ids.isEmpty, DisplayDataChannel.isAvailable else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [CGDirectDisplayID: Float] = [:]
            for id in ids {
                if let value = DisplayDataChannel.brightness(of: id) {
                    found[id] = value
                }
            }
            guard !found.isEmpty else { return }
            DispatchQueue.main.async {
                for (id, value) in found { Self.externalBrightness[id] = value }
                self.refresh()
            }
        }
    }

    private typealias GetBrightness = @convention(c) (
        CGDirectDisplayID, UnsafeMutablePointer<Float>
    ) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float)
        -> Int32

    private static let displayServices: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        RTLD_LAZY)

    private static let getBrightnessFunction: GetBrightness? = {
        guard let handle = displayServices,
            let symbol = dlsym(handle, "DisplayServicesGetBrightness")
        else { return nil }
        return unsafeBitCast(symbol, to: GetBrightness.self)
    }()

    private static let setBrightnessFunction: SetBrightness? = {
        guard let handle = displayServices,
            let symbol = dlsym(handle, "DisplayServicesSetBrightness")
        else { return nil }
        return unsafeBitCast(symbol, to: SetBrightness.self)
    }()

    // MARK: - Night Shift

    /// Called through a typed function pointer rather than `perform(_:with:)`.
    ///
    /// `setEnabled:` takes a `BOOL`, a primitive, and `perform(_:with:)` passes
    /// an object. The method then reads the pointer as its boolean, and a
    /// non-nil pointer is always true, so the switch turned Night Shift on and
    /// could never turn it off again.
    func setNightShift(_ on: Bool) {
        guard let client = Self.blueLightClient,
            let method = class_getInstanceMethod(
                type(of: client), Selector(("setEnabled:")))
        else {
            failure = "Night Shift is not available on this system"
            return
        }
        typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool) -> Bool
        let implementation = unsafeBitCast(
            method_getImplementation(method), to: SetEnabled.self)
        nonisolated(unsafe) let unsafeClient = client
        queue.async {
            _ = implementation(unsafeClient, Selector(("setEnabled:")), on)
        }
        // Believed straight away so the switch moves under the pointer, then
        // read back once the change has settled. Reading immediately catches
        // the old value.
        writeCount += 1
        isNightShiftOn = on
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refresh()
        }
    }

    func setNightShiftStrength(_ value: Float) {
        guard let client = Self.blueLightClient,
            let method = class_getInstanceMethod(
                type(of: client), Selector(("setStrength:commit:")))
        else { return }
        typealias SetStrength = @convention(c) (
            AnyObject, Selector, Float, Bool
        ) -> Bool
        let implementation = unsafeBitCast(
            method_getImplementation(method), to: SetStrength.self)
        let clamped = min(1, max(0, value))
        nonisolated(unsafe) let unsafeClient = client
        queue.async {
            _ = implementation(
                unsafeClient, Selector(("setStrength:commit:")), clamped, true)
        }
        writeCount += 1
        nightShiftStrength = clamped
    }

    /// `getBlueLightStatus:` fills a struct whose first two bytes are whether
    /// the tint is available and whether it is switched on, confirmed by
    /// toggling it and watching which byte moved. Only those two are read, so
    /// a later macOS reordering the rest of the struct cannot mislead this.
    private static func readNightShift() -> Bool {
        guard let client = blueLightClient,
            let method = class_getInstanceMethod(
                type(of: client), Selector(("getBlueLightStatus:")))
        else { return false }
        typealias GetStatus = @convention(c) (
            AnyObject, Selector, UnsafeMutableRawPointer
        ) -> Bool
        let implementation = unsafeBitCast(
            method_getImplementation(method), to: GetStatus.self)
        var buffer = [UInt8](repeating: 0, count: 256)
        return buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                implementation(
                    client, Selector(("getBlueLightStatus:")), base)
            else { return false }
            return raw[1] != 0
        }
    }

    private static func readNightShiftStrength() -> Float {
        guard let client = blueLightClient,
            let method = class_getInstanceMethod(
                type(of: client), Selector(("getStrength:")))
        else { return 0 }
        typealias GetStrength = @convention(c) (
            AnyObject, Selector, UnsafeMutablePointer<Float>
        ) -> Bool
        let implementation = unsafeBitCast(
            method_getImplementation(method), to: GetStrength.self)
        var value: Float = 0
        guard implementation(client, Selector(("getStrength:")), &value) else {
            return 0
        }
        return value
    }

    private static let blueLightClient: NSObject? = {
        _ = dlopen(
            "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
            RTLD_LAZY)
        guard let type = NSClassFromString("CBBlueLightClient") as? NSObject.Type
        else { return nil }
        return type.init()
    }()

    // MARK: - True Tone

    func setTrueTone(_ on: Bool) {
        guard let client = Self.trueToneClient else { return }
        // Checked here so the failure shows at once, the write itself joins
        // the other display calls on `queue`.
        guard client.responds(to: Selector(("setEnabled:"))) else {
            failure = "True Tone is not available on this system"
            return
        }
        nonisolated(unsafe) let unsafeClient = client
        queue.async {
            GuardedKeyValue.write(on, forKey: "enabled", on: unsafeClient)
        }
        writeCount += 1
        isTrueToneOn = on
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refresh()
        }
    }

    private static func readTrueTone() -> Bool {
        guard let client = trueToneClient,
            let value = GuardedKeyValue.read("enabled", of: client) as? Bool
        else { return false }
        return value
    }

    /// Only Macs with the sensor have it at all, so the row is left out rather
    /// than drawn as a switch that cannot move. A key a later macOS renamed
    /// reads as unavailable, the same as a missing class.
    private static func readTrueToneAvailable() -> Bool {
        guard let client = trueToneClient else { return false }
        let available =
            GuardedKeyValue.read("available", of: client) as? Bool ?? false
        let supported =
            GuardedKeyValue.read("supported", of: client) as? Bool ?? false
        return available && supported
    }

    private static let trueToneClient: NSObject? = {
        _ = dlopen(
            "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
            RTLD_LAZY)
        guard let type = NSClassFromString("CBTrueToneClient") as? NSObject.Type
        else { return nil }
        return type.init()
    }()
}

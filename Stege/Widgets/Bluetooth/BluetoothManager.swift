import Combine
import CoreBluetooth
import Darwin
import Foundation
import IOBluetooth
import IOKit.ps

/// A Bluetooth device, paired or merely in range.
struct BluetoothDevice: Identifiable, Equatable {
    let id: String
    let name: String
    /// 0 to 1, or nil when the device does not report a battery level.
    let batteryLevel: Double?
    let isConnected: Bool
    let isPaired: Bool
    /// What the device says it is, from its class of device record, or for a
    /// Low Energy device, which has none, from the category it reports on the
    /// accessory power source list, so the row can draw the right symbol
    /// without guessing from the name.
    var kind: Kind = .unknown

    enum Kind {
        case keyboard
        case pointing
        case headphones
        case speaker
        case phone
        case computer
        case watch
        case unknown
    }
}

/// Bluetooth power state and connected devices.
///
/// `IOBluetooth` is used rather than `CoreBluetooth`: `CoreBluetooth` describes
/// devices this app could connect to as a client, and would prompt for
/// permission, while the bar only needs to report what the system is already
/// connected to.
final class BluetoothManager: NSObject, ObservableObject {
    /// One instance. Bluetooth state is a property of the machine, not of a
    /// bar, and there is one bar per screen: two managers on a two-monitor
    /// setup were each polling the same radio on the same 30s timer.
    static let shared = BluetoothManager()

    @Published private(set) var isPoweredOn = false
    /// Everything the system has paired, connected or not, so the popup can
    /// connect one back rather than only report what is already up.
    @Published private(set) var devices: [BluetoothDevice] = []
    /// Devices found by an inquiry that are not paired yet.
    @Published private(set) var discovered: [BluetoothDevice] = []
    @Published private(set) var isScanning = false
    /// Ends a scan that the radio never reports the end of. See `startScan`.
    private var scanDeadline: Timer?
    /// The address a connect, disconnect or pair is in flight for.
    /// The device an action is in flight for, and which action it is, so a row
    /// can say `Connecting…` rather than only spinning. Wi-Fi keeps its scan
    /// and its join apart for the same reason.
    enum Activity {
        case connecting
        case disconnecting
        case pairing

        var label: String {
            switch self {
            case .connecting: return "Connecting…"
            case .disconnecting: return "Disconnecting…"
            case .pairing: return "Pairing…"
            }
        }
    }

    @Published private(set) var busy: String?
    @Published private(set) var activity: Activity?
    /// Set when an action did not take, so the popup can say so.
    @Published private(set) var failure: String?
    /// Whether the app is allowed to read Bluetooth at all.
    ///
    /// Read through `CBManager.authorization`, which reports the current state
    /// without instantiating a central manager and therefore without prompting.
    /// `IOBluetooth` exposes no equivalent, and without this a denied
    /// permission is indistinguishable from Bluetooth simply being switched
    /// off, so the widget cannot tell the user which one it is.
    @Published private(set) var isAuthorized = true

    /// Set while the Control Center switch is being pressed, so the popup can
    /// show that something is happening rather than looking unresponsive.
    @Published private(set) var isSwitchingPower = false

    private var timer: Timer?
    /// Serialises reads so a slow one cannot overlap the next tick.
    private let queue = DispatchQueue(label: "stege.bluetooth", qos: .utility)
    /// Where `openConnection` and `closeConnection` run. Both block until the
    /// link comes up or the attempt times out, which for a device that is
    /// switched off or out of range is many seconds. On `queue` they held up
    /// every refresh and every `confirmToggle` poll behind them, so the row
    /// sat on `Connecting…` with nothing reading the real state.
    private let actionQueue = DispatchQueue(
        label: "stege.bluetooth.action", qos: .userInitiated)
    private var isReading = false
    /// Which devices the accessory power source list is trusted for, see
    /// `BluetoothAccessoryState`. Only touched on `queue`.
    private var accessoryMemory = BluetoothAccessoryState.Memory()
    /// Set when a refresh is asked for while one is already in flight, so
    /// that request is not simply lost. A device reconnecting on its own
    /// right after `toggleConnection` fired its own read otherwise had
    /// nothing pick that reconnect back up until the thirty second
    /// safety-net timer, leaving the popup on a stale "disconnected" answer
    /// in the meantime.
    private var refreshQueued = false

    /// The direction each device with an outstanding `toggleConnection` call
    /// is waiting on, keyed by address, so a connect/disconnect notification
    /// that arrives after `confirmToggle` gave up can still resolve that
    /// device correctly without disturbing any other device's own pending
    /// toggle. See `confirmToggle` for why its own poll budget is not always
    /// enough on its own.
    private var pendingToggles: [String: Bool] = [:]

    /// Held so they can be unregistered. `IOBluetooth` hands back a
    /// notification object per registration, and dropping it without
    /// unregistering leaves the callback live.
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [IOBluetoothUserNotification] = []

    /// Held for the length of one scan or one pairing. Both are one at a time:
    /// the radio can only do one inquiry, and pairing two devices at once is
    /// not something the popup can express.
    private var activeInquiry: IOBluetoothDeviceInquiry?
    private var activePairing: IOBluetoothDevicePair?

    /// A slow safety net, not the main refresh.
    ///
    /// Connecting and disconnecting are delivered as notifications, so the
    /// timer no longer carries them. What it still covers has no notification
    /// at all: the controller being switched on or off, battery levels, and a
    /// Low Energy device leaving the accessory power source list when
    /// `IOBluetooth` misses its disconnect.
    private init(interval: TimeInterval = 30.0) {
        super.init()
        refresh()
        prepareIOBluetooth { [weak self] in self?.registerForConnections() }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) {
            [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        timer?.invalidate()
        scanDeadline?.invalidate()
        activeInquiry?.stop()
        connectNotification?.unregister()
        disconnectNotifications.forEach { $0.unregister() }
    }

    /// Runs `completion` on the main thread once `IOBluetooth` is ready.
    ///
    /// The first registration creates a process-wide coordinator that blocks
    /// until macOS has decided the Bluetooth permission, which can mean waiting
    /// on a dialog. Done on the main thread, as the first panel's views were
    /// built, that stopped the whole bar from appearing until it was answered.
    /// A throwaway registration here, made and dropped on a background thread,
    /// takes that wait, and the real one afterwards finds the coordinator
    /// already built. It cannot be made on that thread for good: the callbacks
    /// are delivered on the run loop of the thread that registered, and a
    /// pool thread has none.
    private func prepareIOBluetooth(then completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            IOBluetoothDevice.register(
                forConnectNotifications: self,
                selector: #selector(self.deviceConnected(_:device:)))?
                .unregister()
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func registerForConnections() {
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:)))

        // Only future connections are announced, so anything already connected
        // when the bar starts needs its disconnect notification taken here or
        // unplugging it would go unnoticed until the safety net ran.
        queue.async { [weak self] in
            guard let self,
                let paired = IOBluetoothDevice.pairedDevices()
                    as? [IOBluetoothDevice]
            else { return }
            let connected = paired.filter { $0.isConnected() }
            DispatchQueue.main.async {
                for device in connected {
                    self.watchForDisconnect(of: device)
                }
            }
        }
    }

    private func watchForDisconnect(of device: IOBluetoothDevice) {
        guard
            let notification = device.register(
                forDisconnectNotification: self,
                selector: #selector(deviceDisconnected(_:device:)))
        else { return }
        disconnectNotifications.append(notification)
    }

    @objc private func deviceConnected(
        _ notification: IOBluetoothUserNotification, device: IOBluetoothDevice
    ) {
        // Registered per device, because `IOBluetooth` has no global
        // disconnect notification the way it has a global connect one.
        watchForDisconnect(of: device)
        resolvePendingToggle(for: device, shouldConnect: true)
        if let address = device.addressString {
            // Queued ahead of the read below, on the same serial queue.
            queue.async { [weak self] in
                self?.accessoryMemory.forget(address)
            }
        }
        refresh()
    }

    @objc private func deviceDisconnected(
        _ notification: IOBluetoothUserNotification, device: IOBluetoothDevice
    ) {
        notification.unregister()
        disconnectNotifications.removeAll { $0 === notification }
        resolvePendingToggle(for: device, shouldConnect: false)
        refresh()
    }

    /// Clears a toggle's busy state and, importantly, a failure message it
    /// already showed, once the real notification for it arrives, however
    /// long that took.
    ///
    /// `confirmToggle` cannot poll forever without blocking every other row
    /// for as long as it waits, so its budget, `confirmAttempts`, is wide
    /// but still bounded and can still give up before a device slower than
    /// even that lands. Without this, that gave-up-too-soon read stuck
    /// around as a false `Could not connect`/`Could not disconnect` even
    /// after the device had, moments later, genuinely finished.
    private func resolvePendingToggle(for device: IOBluetoothDevice, shouldConnect: Bool) {
        guard let address = device.addressString,
            pendingToggles[address] == shouldConnect
        else { return }
        pendingToggles[address] = nil
        // A pending entry outlives `busy` on purpose, see `confirmToggle`, so
        // by the time a slow notification lands `busy` may already belong to
        // a different device's toggle or to a pairing. Only clear the shared
        // published state when it is still this device's to clear.
        guard busy == address else { return }
        clearBusyState()
        failure = nil
    }

    /// Clears the busy spinner and its label. Shared by `resolvePendingToggle`
    /// and `confirmToggle` so the two places a toggle can finish agree on what
    /// finishing clears.
    private func clearBusyState() {
        busy = nil
        activity = nil
    }

    /// Reads on a background queue, never on the main thread.
    ///
    /// `IOBluetooth` access is gated by TCC, and the very first call blocks
    /// while the system decides whether to prompt. Doing that on the main
    /// thread freezes the whole bar, not just this widget: every other widget
    /// stops rendering until it returns.
    private func refresh() {
        guard !isReading else {
            refreshQueued = true
            return
        }
        isReading = true

        let authorized = CBManager.authorization == .allowedAlways

        queue.async { [weak self] in
            guard let self else { return }
            guard authorized else {
                DispatchQueue.main.async {
                    self.finishReading()
                    self.isAuthorized = false
                    self.isPoweredOn = false
                    self.devices = []
                }
                return
            }
            let powered =
                IOBluetoothHostController.default()?.powerState
                == kBluetoothHCIPowerStateON
            // A controller that is off has nothing paired to it that can be
            // reached. `IOBluetoothDevice.isConnected()` keeps answering yes
            // from its cached objects for a while after the radio goes down,
            // so asking it at all here means listing devices as connected to a
            // radio that is not running.
            let connected = powered ? self.connectedDevices() : []

            DispatchQueue.main.async {
                self.finishReading()
                self.isAuthorized = true
                // Assigned separately. These used to share one guard, so a
                // read where only the power had changed wrote the same stale
                // device array straight back and the list kept its blue
                // connected dots after the radio was switched off.
                if powered != self.isPoweredOn {
                    self.isPoweredOn = powered
                    // The radio can move after `readBackPower` gave up, so
                    // its "did not turn" message would contradict the switch.
                    if self.failure?.hasPrefix("Bluetooth did not turn") == true {
                        self.failure = nil
                    }
                }
                if connected != self.devices { self.devices = connected }
            }
        }
    }

    /// Ends the in-flight read and starts the one that arrived while it was
    /// running, if any, rather than leaving it dropped.
    private func finishReading() {
        isReading = false
        guard refreshQueued else { return }
        refreshQueued = false
        refresh()
    }

    /// Turns the radio on or off.
    ///
    /// `IOBluetoothPreferenceSetControllerPowerState` is not in any published
    /// header, but it is a plain C function exported by `IOBluetooth` and it is
    /// what `blueutil` has always used. It sets the state directly and returns
    /// immediately.
    ///
    /// This used to press the switch in Control Center's own Bluetooth panel,
    /// which meant the panel visibly opened and closed every time. Nothing
    /// about the bar should look like it is operating the menu bar it replaced,
    /// so where a real call exists it is used, and the panel is left for the
    /// two settings that have no call at all.
    func setPower(_ on: Bool) {
        guard !isSwitchingPower, on != isPoweredOn else { return }
        guard let set = Self.setControllerPowerState else {
            failure = "Bluetooth cannot be switched on this system"
            return
        }
        isSwitchingPower = true
        failure = nil
        _ = set(on ? 1 : 0)
        // Left true until the read-back sees the radio move. It used to be
        // cleared on the next line, in the same runloop tick, so SwiftUI never
        // rendered a frame with it set and the header spinner was unreachable.
        readBackPower(until: !on, attempt: 0)
    }

    private typealias SetPowerState = @convention(c) (Int32) -> Int32

    /// Looked up once. `IOBluetooth` is already linked, but the symbol is not
    /// declared anywhere, so it is reached by name rather than called directly.
    private static let setControllerPowerState: SetPowerState? = {
        guard
            let handle = dlopen(
                "/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth",
                RTLD_LAZY),
            let symbol = dlsym(
                handle, "IOBluetoothPreferenceSetControllerPowerState")
        else { return nil }
        return unsafeBitCast(symbol, to: SetPowerState.self)
    }()

    /// The radio takes a moment to come up, and the only thing watching it
    /// otherwise is a thirty second timer, so the popup would sit on the old
    /// answer until long after the switch had moved.
    private func readBackPower(until previous: Bool, attempt: Int) {
        guard attempt < 12 else {
            // Gave up. The radio never reported the move, so let the switch go
            // rather than leaving it spinning for the rest of the session.
            isSwitchingPower = false
            failure = previous
                ? "Bluetooth did not turn off" : "Bluetooth did not turn on"
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            [weak self] in
            guard let self else { return }
            self.refresh()
            guard self.isPoweredOn == previous else {
                // The power has moved, but the device list settles after it
                // does, so keep reading for a moment rather than handing the
                // next thirty seconds to the safety-net timer.
                self.isSwitchingPower = false
                self.settle(attempt: 0)
                return
            }
            self.readBackPower(until: previous, attempt: attempt + 1)
        }
    }

    /// A few more reads once the power has moved, so devices that drop off
    /// after the controller does are noticed straight away.
    private func settle(attempt: Int) {
        guard attempt < 4 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.refresh()
            self.settle(attempt: attempt + 1)
        }
    }

    /// What the device is, from the class of device record every Bluetooth
    /// device carries.
    ///
    /// This used to be guessed from the name, which failed on anything not
    /// spelling out what it was: `MX Master 3S` contains neither "mouse" nor
    /// "trackpad". The record is the device's own answer.
    private static func kind(of device: IOBluetoothDevice)
        -> BluetoothDevice.Kind
    {
        switch Int(device.deviceClassMajor) {
        case kBluetoothDeviceClassMajorPeripheral:
            // Masked against the constants rather than shifted by hand, so the
            // alignment is whatever `IOBluetooth` defines rather than what this
            // guessed it to be. A device can claim both, and a combo is more
            // useful drawn as a keyboard.
            let minor = Int(device.deviceClassMinor)
            if minor & kBluetoothDeviceClassMinorPeripheral1Keyboard != 0 {
                return .keyboard
            }
            if minor & kBluetoothDeviceClassMinorPeripheral1Pointing != 0 {
                return .pointing
            }
            return .unknown
        case kBluetoothDeviceClassMajorAudio:
            switch Int(device.deviceClassMinor) {
            case kBluetoothDeviceClassMinorAudioHeadset,
                kBluetoothDeviceClassMinorAudioHandsFree,
                kBluetoothDeviceClassMinorAudioHeadphones:
                return .headphones
            default:
                return .speaker
            }
        case kBluetoothDeviceClassMajorPhone: return .phone
        case kBluetoothDeviceClassMajorComputer: return .computer
        case kBluetoothDeviceClassMajorWearable: return .watch
        default: return .unknown
        }
    }

    private static func kind(for category: BluetoothAccessoryState.Category)
        -> BluetoothDevice.Kind
    {
        switch category {
        case .pointing: return .pointing
        case .keyboard: return .keyboard
        case .headphones: return .headphones
        }
    }

    /// Every paired device, connected first and then by name, which is the
    /// order the system's own list uses. Runs on `queue`, the only place
    /// `accessoryMemory` is touched.
    private func connectedDevices() -> [BluetoothDevice] {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]
        else { return [] }
        let reported = paired.map { device in
            (
                device: device,
                state: BluetoothAccessoryState.Device(
                    address: device.addressString ?? UUID().uuidString,
                    name: device.name ?? device.addressString ?? "Unknown",
                    reportsConnected: device.isConnected(),
                    hasClassOfDevice: device.classOfDevice != 0)
            )
        }
        let resolutions = BluetoothAccessoryState.resolve(
            reported.map(\.state), accessories: Self.accessories(),
            memory: &accessoryMemory)
        return
            reported
            .map { device, state -> BluetoothDevice in
                let resolution = resolutions[state.address]
                var kind = Self.kind(of: device)
                if kind == .unknown, let category = resolution?.category {
                    kind = Self.kind(for: category)
                }
                let batteryLevel: Double? =
                    resolution?.batteryLevel ?? Self.batteryLevel(for: device)
                return BluetoothDevice(
                    id: state.address,
                    name: state.name,
                    batteryLevel: batteryLevel,
                    isConnected: resolution?.isConnected
                        ?? state.reportsConnected,
                    isPaired: true,
                    kind: kind)
            }
            .sorted {
                $0.isConnected == $1.isConnected
                    ? $0.name.localizedCaseInsensitiveCompare($1.name)
                        == .orderedAscending
                    : $0.isConnected
            }
    }

    private typealias CopyPowerSourcesByType =
        @convention(c) (Int32) -> Unmanaged<CFTypeRef>?

    /// The accessory power source type, the list `pmset -g accps` prints.
    private static let accessoryPowerSourceType: Int32 = 4

    /// Looked up once, the same as `setControllerPowerState`: `IOKit` exports
    /// it, but no public header declares it.
    private static let copyPowerSourcesByType: CopyPowerSourcesByType? = {
        guard
            let handle = dlopen(
                "/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
            let symbol = dlsym(handle, "IOPSCopyPowerSourcesByType")
        else { return nil }
        return unsafeBitCast(symbol, to: CopyPowerSourcesByType.self)
    }()

    /// The Bluetooth entries of the accessory power source list, or nil when
    /// the list cannot be read at all, which `BluetoothAccessoryState.resolve`
    /// treats differently from an empty one.
    private static func accessories() -> [BluetoothAccessoryState.Accessory]? {
        guard let copy = copyPowerSourcesByType,
            let snapshot = copy(accessoryPowerSourceType)?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(snapshot)?
                .takeRetainedValue() as? [CFTypeRef]
        else { return nil }

        return sources.compactMap { source in
            guard
                let description = IOPSGetPowerSourceDescription(
                    snapshot, source)?.takeUnretainedValue() as? [String: Any],
                // A USB accessory with the same name as a paired device would
                // otherwise vouch for it.
                let transport = description[kIOPSTransportTypeKey as String]
                    as? String,
                transport.contains("Bluetooth"),
                let name = description[kIOPSNameKey as String] as? String
            else { return nil }

            var level: Double?
            if let current = description[kIOPSCurrentCapacityKey as String]
                as? Int,
                let maximum = description[kIOPSMaxCapacityKey as String] as? Int
            {
                level = BluetoothAccessoryState.level(
                    current: current, maximum: maximum)
            }
            // No public constant names this key.
            let category = (description["Accessory Category"] as? String)
                .flatMap(BluetoothAccessoryState.Category.init)
            return BluetoothAccessoryState.Accessory(
                name: name, level: level, category: category)
        }
    }

    // MARK: - Acting on a device

    private static func device(withAddress address: String) -> IOBluetoothDevice? {
        IOBluetoothDevice(addressString: address)
    }

    /// Connects or disconnects, whichever the device is not already.
    ///
    /// `openConnection` brings up the baseband link and macOS restores the
    /// profiles on top of it, which is what makes a headset audible again
    /// without this having to know anything about audio.
    func toggleConnection(_ device: BluetoothDevice) {
        guard busy == nil else { return }
        busy = device.id
        failure = nil
        let address = device.id
        let shouldConnect = !device.isConnected
        activity = shouldConnect ? .connecting : .disconnecting

        actionQueue.async { [weak self] in
            guard let target = Self.device(withAddress: address) else {
                DispatchQueue.main.async {
                    self?.busy = nil
                    self?.activity = nil
                    self?.failure = "\(device.name) is not reachable"
                }
                return
            }
            let result =
                shouldConnect
                ? target.openConnection() : target.closeConnection()
            DispatchQueue.main.async {
                guard let self else { return }
                guard result == kIOReturnSuccess else {
                    self.busy = nil
                    self.activity = nil
                    self.failure = Self.toggleFailureMessage(
                        name: device.name, shouldConnect: shouldConnect)
                    self.refresh()
                    return
                }
                // Success here only means the request was accepted, not that
                // the link is actually up or down yet, the same gap
                // `readBackPower` polls the radio across for `setPower`.
                // Trusting it immediately is what let a device that
                // reconnects itself right after being told to disconnect
                // look, for a moment the row had already stopped watching,
                // like the disconnect had worked.
                self.pendingToggles[address] = shouldConnect
                self.confirmToggle(
                    device: device, target: target,
                    shouldConnect: shouldConnect, attempt: 0)
            }
        }
    }

    private static func toggleFailureMessage(
        name: String, shouldConnect: Bool
    ) -> String {
        shouldConnect ? "Could not connect \(name)" : "Could not disconnect \(name)"
    }

    /// How many quarter-second polls `confirmToggle` allows itself, five
    /// seconds total. See `confirmToggle` for what this budget is sized
    /// against.
    private static let confirmAttempts = 20

    /// Polls the device's real state until it matches the action just taken,
    /// so the row keeps saying `Connecting…`/`Disconnecting…` for as long as
    /// that is actually true rather than for however long the API call
    /// happened to take to return.
    ///
    /// A quarter second apart, up to `confirmAttempts` times. A real JBL
    /// Flip 4's A2DP teardown was measured taking longer than the one and a
    /// half seconds this first allowed itself, showing a false failure that
    /// `resolvePendingToggle` then had to clear after the fact once the real
    /// notification finally arrived. Widened so that catching the real
    /// disconnect in time, not a late notification cleaning up after a
    /// missed one, is the common case, while `resolvePendingToggle` stays as
    /// the safety net for whatever is still slower than even this. Every
    /// other row is blocked for as long as this one is busy, the same
    /// one-at-a-time rule the nearby scan already follows, so this is wide
    /// rather than unbounded.
    ///
    /// `observedDesiredState` latches the first moment the real state
    /// actually matched, rather than only checking the very last sample: a
    /// device that disconnects and then reconnects itself within this window,
    /// ordinary for paired HID and audio devices, really did disconnect, if
    /// only briefly, and reporting that as a failure would be wrong.
    /// `refresh()` at the end still picks up whichever state is current by
    /// then, connected or not, regardless of which way this reads.
    private func confirmToggle(
        device: BluetoothDevice, target: IOBluetoothDevice,
        shouldConnect: Bool, attempt: Int, observedDesiredState: Bool = false
    ) {
        // `isConnected()` off the main thread, the same as every other
        // `IOBluetoothDevice` read in this file: `refresh()`'s own doc
        // comment is why, crossing into `IOBluetooth` on the main thread
        // freezes the whole bar for as long as the call takes, not just this
        // widget.
        queue.async { [weak self] in
            let matches = target.isConnected() == shouldConnect
            DispatchQueue.main.async {
                guard let self else { return }
                // A connect/disconnect notification already resolved this
                // device's toggle, see `resolvePendingToggle`, so there is
                // nothing left for this poll to decide.
                guard self.pendingToggles[device.id] == shouldConnect else { return }
                guard matches || attempt >= Self.confirmAttempts else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        [weak self] in
                        self?.confirmToggle(
                            device: device, target: target,
                            shouldConnect: shouldConnect,
                            attempt: attempt + 1,
                            observedDesiredState: observedDesiredState || matches)
                    }
                    return
                }
                self.clearBusyState()
                if !matches && !observedDesiredState {
                    // Gave up without ever seeing the state move. This
                    // device's `pendingToggles` entry is left set on purpose,
                    // a real but slow notification, a JBL Flip 4's disconnect
                    // among them, can still arrive and clear this failure
                    // through `resolvePendingToggle`, so this is only ever a
                    // provisional answer, not the final word.
                    self.failure = Self.toggleFailureMessage(
                        name: device.name, shouldConnect: shouldConnect)
                } else {
                    self.pendingToggles[device.id] = nil
                }
                self.refresh()
            }
        }
    }

    /// Pairs a device found by the inquiry.
    ///
    /// The delegate answers only the confirmation macOS would otherwise put on
    /// screen itself. A device that wants a typed PIN is left to the system,
    /// which has the UI for it, and reports back as a failure here.
    func pair(_ device: BluetoothDevice) {
        guard busy == nil else { return }
        guard let target = Self.device(withAddress: device.id) else { return }
        busy = device.id
        activity = .pairing
        failure = nil
        // Built and set by selector rather than through `pairWithDevice:` or
        // `device`. Each macOS SDK imports those differently, a factory
        // initialiser or a plain method, a property or a getter, so a source
        // form that compiles against one fails against the next. The selector
        // is the same on all of them.
        let pairing = IOBluetoothDevicePair()
        _ = pairing.perform(Selector(("setDevice:")), with: target)
        pairing.delegate = self
        activePairing = pairing
        if pairing.start() != kIOReturnSuccess {
            busy = nil
            activity = nil
            failure = "Could not start pairing \(device.name)"
            activePairing = nil
        }
    }

    // MARK: - Discovery

    /// How long a scan runs before it is stopped here.
    ///
    /// Longer than the eight second inquiry, because the inquiry is only the
    /// first half: `updateNewDeviceNames` then sends a name request to each
    /// device it found, and each of those has its own timeout. Two seconds of
    /// slack, and then it is over whatever the radio thinks.
    private static let scanDuration: TimeInterval = 10

    /// Looks for devices that are not paired yet.
    ///
    /// Stopped as soon as the popup goes away: an inquiry keeps the radio busy,
    /// and one left running would degrade whatever is already connected.
    ///
    /// It is stopped on a deadline as well. `deviceInquiryComplete` is the
    /// documented way to learn a scan has ended and it does not always arrive:
    /// observed here spinning past twelve seconds with an eight second inquiry
    /// length and nothing found, which leaves the popup saying `Looking…` for
    /// as long as it is open and the radio busy for as long as that.
    func startScan() {
        guard !isScanning else { return }
        discovered = []
        failure = nil
        let inquiry = IOBluetoothDeviceInquiry(delegate: self)
        inquiry?.updateNewDeviceNames = true
        inquiry?.inquiryLength = 8
        activeInquiry = inquiry
        if inquiry?.start() == kIOReturnSuccess {
            isScanning = true
            scanDeadline?.invalidate()
            scanDeadline = Timer.scheduledTimer(
                withTimeInterval: Self.scanDuration, repeats: false
            ) { [weak self] _ in
                self?.stopScan()
            }
        } else {
            failure = "Could not start scanning"
            activeInquiry = nil
        }
    }

    func stopScan() {
        scanDeadline?.invalidate()
        scanDeadline = nil
        activeInquiry?.stop()
        activeInquiry = nil
        isScanning = false
    }

    /// Battery level from the Bluetooth preferences, for a device the accessory
    /// power source list gives none for.
    ///
    /// There is no public API for this. Older macOS releases store it per
    /// device address under the Bluetooth preferences domain, which is readable
    /// without any permission. On macOS 26.7.3 that domain held no levels for
    /// devices that were reporting one, so there the accessory list is the
    /// only source.
    private static func batteryLevel(for device: IOBluetoothDevice) -> Double? {
        guard let address = device.addressString?.replacingOccurrences(
            of: ":", with: "-").lowercased(),
            let defaults = UserDefaults(suiteName: "com.apple.Bluetooth"),
            let cache = defaults.dictionary(forKey: "DeviceCache"),
            let entry = cache[address] as? [String: Any]
        else { return nil }

        // Single-battery devices report one percentage. Split devices, AirPods
        // and their case, report several, and the lowest is the one worth
        // surfacing.
        let keys = [
            "BatteryPercent", "BatteryPercentSingle", "BatteryPercentLeft",
            "BatteryPercentRight", "BatteryPercentCase",
        ]
        let levels = keys.compactMap { entry[$0] as? Double }.filter { $0 > 0 }
        guard let lowest = levels.min() else { return nil }
        // Stored as a fraction by some devices and a percentage by others,
        // and exactly `1` is genuinely ambiguous between them: a fraction
        // device at 100% and a percentage device at 1% write the identical
        // value here, with nothing else in this dictionary to tell them
        // apart. Left resolving to the fraction reading on purpose. A fully
        // charged fraction device hits this constantly, every time such a
        // device tops off, where a percentage device sitting at exactly 1%
        // is a narrow, rare snapshot. Reading the operator the other way
        // does not fix the ambiguity, it only breaks the common case to fix
        // the rare one.
        return lowest > 1 ? lowest / 100 : lowest
    }
}


// MARK: - Inquiry

extension BluetoothManager: IOBluetoothDeviceInquiryDelegate {
    func deviceInquiryDeviceFound(
        _ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!
    ) {
        add(device)
    }

    /// Names arrive after the addresses do, so a device first appears as its
    /// address and is rewritten once the radio has read the name.
    func deviceInquiryDeviceNameUpdated(
        _ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!,
        devicesRemaining: UInt32
    ) {
        add(device)
    }

    func deviceInquiryComplete(
        _ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool
    ) {
        scanDeadline?.invalidate()
        scanDeadline = nil
        isScanning = false
        activeInquiry = nil
    }

    private func add(_ device: IOBluetoothDevice?) {
        guard let device, let address = device.addressString else { return }
        // Already-paired devices are in the list above, and offering to pair
        // one again would do nothing.
        guard !device.isPaired() else { return }
        let entry = BluetoothDevice(
            id: address,
            name: device.name ?? address,
            batteryLevel: nil,
            isConnected: device.isConnected(),
            isPaired: false)
        if let index = discovered.firstIndex(where: { $0.id == address }) {
            discovered[index] = entry
        } else {
            discovered.append(entry)
        }
    }
}

// MARK: - Pairing

extension BluetoothManager: IOBluetoothDevicePairDelegate {
    /// Answering yes here is the same click the system dialog would ask for,
    /// and the request only arrives because this app started the pairing.
    func devicePairingUserConfirmationRequest(
        _ sender: Any!, numericValue: BluetoothNumericValue
    ) {
        activePairing?.replyUserConfirmation(true)
    }

    func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        busy = nil
        activity = nil
        activePairing = nil
        if error != kIOReturnSuccess {
            failure = "Pairing did not complete"
        }
        refresh()
        discovered = []
    }
}

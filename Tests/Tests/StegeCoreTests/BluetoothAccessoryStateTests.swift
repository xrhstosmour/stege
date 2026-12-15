import Testing

@testable import StegeCore

struct BluetoothAccessoryStateTests {
    private typealias State = BluetoothAccessoryState

    private func lowEnergy(_ name: String, reportsConnected: Bool) -> State.Device {
        State.Device(
            address: name, name: name, reportsConnected: reportsConnected,
            hasClassOfDevice: false)
    }

    private func classic(_ name: String, reportsConnected: Bool) -> State.Device {
        State.Device(
            address: name, name: name, reportsConnected: reportsConnected,
            hasClassOfDevice: true)
    }

    private func listed(
        _ name: String, level: Double?, category: State.Category? = nil
    ) -> State.Accessory {
        State.Accessory(name: name, level: level, category: category)
    }

    @Test func aMouseMovedToAnotherMacStopsShowingConnected() {
        var memory = State.Memory()
        // `IOBluetooth` still says the second mouse is connected after it
        // left, which is what the popup used to show.
        let devices = [
            lowEnergy("Air60 BT5.0", reportsConnected: true),
            lowEnergy("MX Master 3", reportsConnected: true),
            lowEnergy("MX Master 3S B", reportsConnected: true),
            classic("WF-1000XM5", reportsConnected: true),
        ]
        let connected = [
            listed("Air60 BT5.0", level: 0.8, category: .keyboard),
            listed("MX Master 3", level: 1, category: .pointing),
            listed("WF-1000XM5", level: 1, category: .headphones),
        ]
        _ = State.resolve(
            devices,
            accessories: connected
                + [listed("MX Master 3S B", level: 0.5, category: .pointing)],
            memory: &memory)

        let result = State.resolve(
            devices, accessories: connected, memory: &memory)

        #expect(result.values.filter(\.isConnected).count == 3)
        #expect(
            result["MX Master 3S B"]
                == State.Resolution(
                    isConnected: false, batteryLevel: nil, category: .pointing))
        #expect(
            result["Air60 BT5.0"]
                == State.Resolution(
                    isConnected: true, batteryLevel: 0.8, category: .keyboard))
        #expect(
            result["MX Master 3"]
                == State.Resolution(
                    isConnected: true, batteryLevel: 1, category: .pointing))
        #expect(
            result["WF-1000XM5"]
                == State.Resolution(
                    isConnected: true, batteryLevel: 1, category: .headphones))
    }

    @Test func aMouseNamedLikeTheStartOfAnotherDoesNotTakeItsState() {
        var memory = State.Memory()
        let result = State.resolve(
            [
                lowEnergy("MX Master 3", reportsConnected: true),
                lowEnergy("MX Master 3S B", reportsConnected: false),
            ],
            accessories: [listed("MX Master 3", level: 1, category: .pointing)],
            memory: &memory)

        #expect(result["MX Master 3"]?.isConnected == true)
        #expect(
            result["MX Master 3S B"]
                == State.Resolution(
                    isConnected: false, batteryLevel: nil, category: nil))
    }

    @Test func aDeviceTheListHasNeverShownKeepsWhatBluetoothSays() {
        var memory = State.Memory()
        let result = State.resolve(
            [
                lowEnergy("Speaker", reportsConnected: true),
                lowEnergy("Tracker", reportsConnected: false),
            ],
            accessories: [], memory: &memory)

        #expect(result["Speaker"]?.isConnected == true)
        #expect(result["Tracker"]?.isConnected == false)
    }

    @Test func anUnreadableListLeavesEveryDeviceAsBluetoothSays() {
        var memory = State.Memory()
        let devices = [lowEnergy("MX Master 3", reportsConnected: true)]
        _ = State.resolve(
            devices, accessories: [listed("MX Master 3", level: 1)],
            memory: &memory)

        let result = State.resolve(devices, accessories: nil, memory: &memory)

        #expect(
            result["MX Master 3"]
                == State.Resolution(
                    isConnected: true, batteryLevel: nil, category: nil))
    }

    @Test func twoPairedDevicesWithOneNameDoNotUseTheList() {
        var memory = State.Memory()
        let devices = [
            State.Device(
                address: "first", name: "Keyboard", reportsConnected: false,
                hasClassOfDevice: false),
            State.Device(
                address: "second", name: "Keyboard", reportsConnected: true,
                hasClassOfDevice: false),
        ]
        let result = State.resolve(
            devices,
            accessories: [listed("Keyboard", level: 0.4, category: .keyboard)],
            memory: &memory)

        #expect(
            result["first"]
                == State.Resolution(
                    isConnected: false, batteryLevel: nil, category: nil))
        #expect(
            result["second"]
                == State.Resolution(
                    isConnected: true, batteryLevel: nil, category: nil))
    }

    @Test func theLowestChargeShowsWhenTheListRepeatsAName() {
        var memory = State.Memory()
        let result = State.resolve(
            [lowEnergy("Earbuds", reportsConnected: true)],
            accessories: [
                listed("Earbuds", level: 0.9), listed("Earbuds", level: 0.3),
            ],
            memory: &memory)

        #expect(result["Earbuds"]?.batteryLevel == 0.3)
    }

    @Test func aClassicDeviceTakesItsChargeFromTheListButNotItsState() {
        var memory = State.Memory()
        let headset = [classic("WF-1000XM5", reportsConnected: true)]
        let listedOnce = State.resolve(
            headset, accessories: [listed("WF-1000XM5", level: 0.7)],
            memory: &memory)

        let goneFromList = State.resolve(
            headset, accessories: [], memory: &memory)

        #expect(listedOnce["WF-1000XM5"]?.batteryLevel == 0.7)
        #expect(goneFromList["WF-1000XM5"]?.isConnected == true)
    }

    @Test func aMouseThatReconnectsShowsConnectedBeforeTheListCatchesUp() {
        var memory = State.Memory()
        let mouse = [lowEnergy("MX Master 3S B", reportsConnected: true)]
        _ = State.resolve(
            mouse, accessories: [listed("MX Master 3S B", level: 0.5)],
            memory: &memory)
        let gone = State.resolve(mouse, accessories: [], memory: &memory)

        memory.forget("MX Master 3S B")
        let back = State.resolve(mouse, accessories: [], memory: &memory)

        #expect(gone["MX Master 3S B"]?.isConnected == false)
        #expect(back["MX Master 3S B"]?.isConnected == true)
    }

    @Test func theChargeIsTheShareOfTheMaximumCapacity() {
        #expect(State.level(current: 80, maximum: 100) == 0.8)
        #expect(State.level(current: 120, maximum: 100) == 1)
        #expect(State.level(current: 80, maximum: 0) == nil)
    }

    @Test func onlyTheCategoriesSeenOnThisMacPickASymbol() {
        #expect(State.Category(accessoryCategory: "Mouse") == .pointing)
        #expect(State.Category(accessoryCategory: "Keyboard") == .keyboard)
        #expect(State.Category(accessoryCategory: "Headset") == .headphones)
        #expect(State.Category(accessoryCategory: "Gamepad") == nil)
    }
}

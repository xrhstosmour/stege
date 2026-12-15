import Foundation

/// Decides which paired Bluetooth devices are connected, and their battery
/// levels, from `IOBluetooth` together with the accessory power source list.
///
/// `IOBluetoothDevice.isConnected()` can keep answering yes for a Bluetooth
/// Low Energy device after it disconnected: a mouse moved to another Mac
/// with its switch button still showed connected here, while a fresh process
/// asking the same question was told no. The accessory power source list
/// does drop such a device, and it also carries the battery level and
/// category the device reports, which `IOBluetooth` has for neither.
///
/// The list only covers devices that report a battery, so it is trusted for
/// a device only once it has been seen there. A device it has never listed
/// keeps whatever `IOBluetooth` says. Classic devices, the ones with a class
/// of device record, always do: `IOBluetooth` tracks them correctly.
enum BluetoothAccessoryState {
    /// What an accessory says it is, for devices whose missing class of
    /// device record leaves the row without a symbol.
    enum Category: Equatable {
        case pointing
        case keyboard
        case headphones

        /// From the accessory list's category string. Only the values seen on
        /// macOS 26.7.3 are mapped, anything else leaves the row on its
        /// generic symbol rather than guessing.
        init?(accessoryCategory: String) {
            switch accessoryCategory {
            case "Mouse": self = .pointing
            case "Keyboard": self = .keyboard
            case "Headset": self = .headphones
            default: return nil
            }
        }
    }

    /// One entry of the accessory power source list.
    struct Accessory: Equatable {
        let name: String
        /// 0 to 1, or nil when the entry carries no usable capacity.
        let level: Double?
        let category: Category?
    }

    /// One paired device as `IOBluetooth` reports it.
    struct Device: Equatable {
        let address: String
        let name: String
        let reportsConnected: Bool
        /// False for Bluetooth Low Energy devices, whose class of device is 0.
        let hasClassOfDevice: Bool
    }

    struct Resolution: Equatable {
        let isConnected: Bool
        /// From the list, and only for a connected device, so a device that
        /// has left never shows the charge the list had for it.
        let batteryLevel: Double?
        let category: Category?
    }

    /// What earlier reads learned, kept for the life of the process.
    struct Memory: Equatable {
        /// Devices the accessory list has listed since their last connect,
        /// and is therefore trusted for.
        var listed: Set<String> = []
        /// The category each device was last listed with, so a disconnected
        /// device keeps its symbol.
        var categories: [String: Category] = [:]

        /// Called when `IOBluetooth` reports a connect. The list can take a
        /// moment to pick a device up, and trusting it straight away would
        /// show a device that just reconnected as still gone until it did.
        mutating func forget(_ address: String) {
            listed.remove(address)
        }
    }

    /// A capacity reading as a fraction, or nil when the maximum is missing.
    static func level(current: Int, maximum: Int) -> Double? {
        guard maximum > 0 else { return nil }
        return min(max(Double(current) / Double(maximum), 0), 1)
    }

    /// Resolves every device in `devices`, keyed by address.
    ///
    /// `accessories` is nil when the list could not be read at all, which is
    /// not the same as an empty list: an empty list means nothing that
    /// reports a battery is connected, and every device it was trusted for
    /// has left.
    ///
    /// Devices are matched to entries by exact name, because the entries
    /// carry no Bluetooth address. `MX Master 3` is a prefix of
    /// `MX Master 3S B`, so a looser match would put one mouse's state on the
    /// other. Two paired devices with the same name cannot be told apart at
    /// all, so for them the list is not used.
    static func resolve(
        _ devices: [Device], accessories: [Accessory]?, memory: inout Memory
    ) -> [String: Resolution] {
        let entries = Dictionary(grouping: accessories ?? [], by: \.name)
        let pairedNames = Dictionary(grouping: devices, by: \.name)

        var resolutions: [String: Resolution] = [:]
        for device in devices {
            let isAmbiguous = (pairedNames[device.name]?.count ?? 0) > 1
            let matches =
                accessories == nil || isAmbiguous
                ? [] : entries[device.name] ?? []
            let isListed = !matches.isEmpty

            if isListed {
                memory.listed.insert(device.address)
                if let category = matches.compactMap(\.category).first {
                    memory.categories[device.address] = category
                }
            }

            let isConnected: Bool
            if device.hasClassOfDevice || accessories == nil || isAmbiguous {
                isConnected = device.reportsConnected
            } else if isListed {
                isConnected = true
            } else if memory.listed.contains(device.address) {
                isConnected = false
            } else {
                isConnected = device.reportsConnected
            }

            resolutions[device.address] = Resolution(
                isConnected: isConnected,
                batteryLevel: isConnected
                    ? matches.compactMap(\.level).min() : nil,
                category: memory.categories[device.address])
        }
        return resolutions
    }
}

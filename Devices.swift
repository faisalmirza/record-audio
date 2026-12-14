// Microphone selection: list, menu, and --mic matching.

import AVFoundation
import Foundation

struct InputDevice {
    var id: String // AVCaptureDevice.uniqueID
    var name: String
    var isDefault: Bool
}

func inputDevices() -> [InputDevice] {
    let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
    let def = AVCaptureDevice.default(for: .audio)?.uniqueID
    var seen = Set<String>()
    var list: [InputDevice] = []
    for d in session.devices where d.isConnected && !seen.contains(d.uniqueID) {
        seen.insert(d.uniqueID)
        list.append(InputDevice(id: d.uniqueID, name: d.localizedName, isDefault: d.uniqueID == def))
    }
    return list
}

func printDeviceList(_ devices: [InputDevice]) {
    print("  0) No microphone (system audio only)")
    for (i, d) in devices.enumerated() {
        print("  \(i + 1)) \(d.name)\(d.isDefault ? "  [default]" : "")")
    }
}

enum MicChoice {
    case none
    case device(InputDevice)
}

/// --mic "<name or number>": the number from --list-devices (0 = none), "none",
/// or a case-insensitive part of the name.
func matchMic(_ query: String, in devices: [InputDevice]) throws -> MicChoice {
    let q = query.trimmingCharacters(in: .whitespaces)
    if q.lowercased() == "none" || q == "0" { return .none }
    if let n = Int(q) {
        guard n >= 1 && n <= devices.count else { throw err("no input device number \(n) (see --list-devices)") }
        return .device(devices[n - 1])
    }
    let lq = q.lowercased()
    if let exact = devices.first(where: { $0.name.lowercased() == lq }) { return .device(exact) }
    let hits = devices.filter { $0.name.lowercased().contains(lq) }
    switch hits.count {
    case 1: return .device(hits[0])
    case 0: throw err("no input device matches \"\(q)\". Devices: \(devices.map { $0.name }.joined(separator: ", "))")
    default: throw err("\"\(q)\" matches more than one device: \(hits.map { $0.name }.joined(separator: ", "))")
    }
}

/// Numbered menu on the terminal. Enter = the system default device.
func micMenu(_ devices: [InputDevice]) -> MicChoice {
    let defIndex = devices.firstIndex { $0.isDefault }
    print("Microphone:")
    printDeviceList(devices)
    while true {
        let def = defIndex.map { "\($0 + 1)" } ?? "0"
        print("Choose [\(def)]: ", terminator: "")
        guard let line = readLine() else { return defIndex.map { .device(devices[$0]) } ?? .none }
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty { return defIndex.map { .device(devices[$0]) } ?? .none }
        if let n = Int(l), n >= 0, n <= devices.count {
            return n == 0 ? .none : .device(devices[n - 1])
        }
        print("Enter a number from 0 to \(devices.count).")
    }
}

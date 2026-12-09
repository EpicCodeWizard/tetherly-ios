import AVFoundation

struct DataSourceInfo: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let location: String
    let orientation: String
    let supportedPatterns: [String]
    let selectedPattern: String?
    let preferredPattern: String?
}

struct InputInfo: Identifiable, Hashable, Sendable {
    let id: String  // port UID
    let name: String
    let type: String
    let channels: Int
    let dataSources: [DataSourceInfo]
    let selectedDataSource: Int?
    let preferredDataSource: Int?
    let isCurrent: Bool
}

enum InputCatalog {
    /// Call after the session is active.
    static func probe() -> [InputInfo] {
        let s = AVAudioSession.sharedInstance()
        let current = Set(s.currentRoute.inputs.map(\.uid))
        return (s.availableInputs ?? []).map { port in
            InputInfo(id: port.uid, name: port.portName, type: portTypeName(port.portType),
                      channels: port.channels?.count ?? 0,
                      dataSources: (port.dataSources ?? []).map(info),
                      selectedDataSource: port.selectedDataSource?.dataSourceID.intValue,
                      preferredDataSource: port.preferredDataSource?.dataSourceID.intValue,
                      isCurrent: current.contains(port.uid))
        }
    }

    static func info(_ d: AVAudioSessionDataSourceDescription) -> DataSourceInfo {
        DataSourceInfo(id: d.dataSourceID.intValue, name: d.dataSourceName,
                       location: d.location?.rawValue ?? "unknown", orientation: d.orientation?.rawValue ?? "unknown",
                       supportedPatterns: (d.supportedPolarPatterns ?? []).map(patternName),
                       selectedPattern: d.selectedPolarPattern.map(patternName),
                       preferredPattern: d.preferredPolarPattern.map(patternName))
    }

    static func patternName(_ p: AVAudioSession.PolarPattern) -> String {
        switch p {
        case .omnidirectional: return "omnidirectional"
        case .cardioid: return "cardioid"
        case .subcardioid: return "subcardioid"
        case .stereo: return "stereo"
        default: return p.rawValue
        }
    }

    static func pattern(_ name: String) -> AVAudioSession.PolarPattern? {
        switch name {
        case "omnidirectional": return .omnidirectional
        case "cardioid": return .cardioid
        case "subcardioid": return .subcardioid
        case "stereo": return .stereo
        default: return nil
        }
    }

    static func portTypeName(_ t: AVAudioSession.Port) -> String {
        switch t {
        case .builtInMic: return "Built-in microphone"
        case .headsetMic: return "Headset microphone"
        case .usbAudio: return "USB audio"
        case .bluetoothHFP: return "Bluetooth (HFP)"
        case .lineIn: return "Line in"
        case .carAudio: return "Car audio"
        default: return t.rawValue
        }
    }

    static func report(_ inputs: [InputInfo]) -> String {
        var lines = ["INPUTS (\(inputs.count))"]
        for i in inputs {
            lines.append("\(i.isCurrent ? "*" : " ") \(i.name) [\(i.type)] uid \(i.id) channels \(i.channels)")
            for d in i.dataSources {
                let sel = i.selectedDataSource == d.id ? " selected" : ""
                lines.append("    source \(d.id) \(d.name) \(d.location)/\(d.orientation)\(sel) patterns \(d.supportedPatterns.joined(separator: ",")) current \(d.selectedPattern ?? "none")")
            }
        }
        return lines.joined(separator: "\n")
    }
}

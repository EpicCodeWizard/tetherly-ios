import AVFoundation
import CameraRuntime
import CameraSettings
import CoreMedia
import ObjectiveC

struct ObjCProp: Sendable, Hashable, Identifiable {
    enum Kind: Sendable, Hashable { case bool, int, double, point, time, string, other(String) }

    let declaringClass: String
    let name: String
    let kind: Kind
    let readOnly: Bool
    let isPublic: Bool
    var id: String { "\(declaringClass).\(name)" }

    var valueKind: ValueKind {
        switch kind {
        case .bool: return .bool
        case .int: return .int(min: nil, max: nil, unit: nil)
        case .double: return .double(min: nil, max: nil, unit: nil)
        case .point, .time: return .string  // "x,y" / "value/timescale"
        case .string: return .string
        case .other: return .json
        }
    }

    var writable: Bool {
        guard !readOnly else { return false }
        if case .other = kind { return false }
        return true
    }
}

/// Runtime enumeration and KVC behind an Objective-C exception barrier, so a bad key can't crash the app.
enum ObjCProperties {
    static let publicRoots = ["AVCaptureDevice", "AVCaptureDeviceFormat", "AVCaptureSession", "AVCaptureConnection",
                              "AVCaptureOutput", "AVCaptureVideoDataOutput", "AVCaptureDeviceInput"]

    static func properties(of object: AnyObject) -> [ObjCProp] {
        var chain: [AnyClass] = []
        var c: AnyClass? = object_getClass(object)
        while let cls = c, cls != NSObject.self {
            chain.append(cls)
            c = class_getSuperclass(cls)
        }
        let publicNames = chain.reduce(into: Set<String>()) { acc, cls in
            if let names = PublicAPI.objcProperties[NSStringFromClass(cls)] { acc.formUnion(names) }
        }
        var seen = Set<String>()
        var out: [ObjCProp] = []
        for cls in chain {
            var count: UInt32 = 0
            guard let list = class_copyPropertyList(cls, &count) else { continue }
            defer { free(list) }
            for i in 0..<Int(count) {
                let p = list[i]
                let name = String(cString: property_getName(p))
                guard !seen.contains(name), let attrs = property_getAttributes(p).map({ String(cString: $0) }) else { continue }
                seen.insert(name)
                let parts = attrs.split(separator: ",").map(String.init)
                let type = parts.first.map { String($0.dropFirst()) } ?? ""
                out.append(ObjCProp(declaringClass: NSStringFromClass(cls), name: name, kind: kind(of: type),
                                    readOnly: parts.contains("R"), isPublic: publicNames.contains(name)))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    static func kind(of type: String) -> ObjCProp.Kind {
        switch type {
        case "B", "c": return .bool
        case "q", "i", "s", "l", "Q", "I", "S", "L", "C": return .int
        case "d", "f": return .double
        case "@\"NSString\"": return .string
        default:
            if type.hasPrefix("{CGPoint") { return .point }
            if type.hasPrefix("{?=qiIq}") || type.hasPrefix("{CMTime") || type.hasPrefix("{_CMTime") { return .time }
            return .other(type)
        }
    }

    static func read(_ object: AnyObject, _ prop: ObjCProp) -> String {
        var result = "?"
        let err = cf_objc_try {
            let v = (object as AnyObject).value(forKey: prop.name)
            switch prop.kind {
            case .point:
                if let p = (v as? NSValue)?.cgPointValue { result = String(format: "%.3f,%.3f", p.x, p.y) } else { result = "\(v ?? "nil")" }
            case .time:
                if let t = (v as? NSValue)?.timeValue { result = t.isValid ? "\(t.value)/\(t.timescale)" : "invalid" } else { result = "\(v ?? "nil")" }
            default:
                result = v.map { "\($0)" } ?? "nil"
            }
        }
        return err.map { "error: \($0)" } ?? result
    }

    /// Returns nil or the error text. The caller holds any needed device or session lock.
    static func write(_ object: AnyObject, _ prop: ObjCProp, _ value: SettingValue) -> String? {
        guard prop.writable else { return "read-only" }
        let boxed: Any?
        switch prop.kind {
        case .bool: boxed = value.boolValue.map { NSNumber(value: $0) }
        case .int: boxed = value.intValue.map { NSNumber(value: $0) }
        case .double: boxed = value.doubleValue.map { NSNumber(value: $0) }
        case .string: boxed = value.stringValue.map { $0 as NSString }
        case .point:
            let parts = value.stringValue?.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? []
            boxed = parts.count == 2 ? NSValue(cgPoint: CGPoint(x: parts[0], y: parts[1])) : nil
        case .time:
            let parts = value.stringValue?.split(separator: "/").compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) } ?? []
            boxed = parts.count == 2 ? NSValue(time: CMTime(value: parts[0], timescale: Int32(parts[1]))) : nil
        case .other: boxed = nil
        }
        guard let boxed else { return "value \(value) does not fit type \(prop.kind)" }
        return cf_objc_try { (object as AnyObject).setValue(boxed, forKey: prop.name) }
    }

    static func writeRaw(_ object: AnyObject, key: String, value: SettingValue) -> String? {
        let boxed: Any
        switch value {
        case .bool(let b): boxed = NSNumber(value: b)
        case .int(let i): boxed = NSNumber(value: i)
        case .double(let d): boxed = NSNumber(value: d)
        case .string(let s): boxed = s as NSString
        default: return "only bool/int/double/string values are supported for KVC"
        }
        guard (object as AnyObject).responds(to: NSSelectorFromString("set" + key.prefix(1).uppercased() + key.dropFirst() + ":")) else {
            return "no setter for \(key) on \(type(of: object))"
        }
        return cf_objc_try { (object as AnyObject).setValue(boxed, forKey: key) }
    }
}

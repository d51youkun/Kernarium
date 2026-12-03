// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What an APK's own binary `AndroidManifest.xml` says of the app: its
/// package, its version and the activity its launcher opens. Reading it
/// changes nothing of the file: the install streams the APK to Android as
/// it always did, and this is only how the host knows which app to open
/// once Android has taken it.
public struct ApkManifest: Equatable, Sendable {
    public var packageName: String
    public var versionName: String?
    public var versionCode: Int?
    /// The app's name, when the manifest carries it as words; a reference
    /// into the resources (the usual case) is not followed and reads nil.
    public var label: String?
    /// The launcher activity, its class name in full: the component
    /// `AppModel.requestAndroidApp` opens.
    public var launcher: AndroidComponent?

    /// The manifest at the root of the APK at `url`, or nil for a file
    /// that is not an APK or whose manifest does not parse. Only the
    /// archive's directory and the one small entry are read.
    public static func read(fromApkAt url: URL) -> ApkManifest? {
        guard let source = try? ZipFileSource(contentsOf: url),
              let archive = try? ZipArchive(source: source),
              let entry = archive.entry(named: "AndroidManifest.xml"),
              let data = try? archive.data(of: entry, limit: 16 * 1024 * 1024)
        else { return nil }
        return read(fromManifestData: data)
    }

    /// Parses one binary AndroidManifest.xml (the compiled XML an APK
    /// carries, not the text form).
    public static func read(fromManifestData data: Data) -> ApkManifest? {
        guard data.count >= 8, data.uint16(at: 0) == 0x0003 else { return nil }
        var strings: [String] = []
        var packageName: String?
        var versionName: String?
        var versionCode: Int?
        var label: String?
        var launcher: AndroidComponent?

        // One open element: its name, its attributes by name, and, for an
        // intent-filter, the actions and categories its children named.
        struct Element {
            var name: String
            var attributes: [String: AttributeValue]
            var filterActions: Set<String> = []
            var filterCategories: Set<String> = []
        }
        enum AttributeValue {
            case string(String)
            case int(Int)
            case other
        }
        var stack: [Element] = []

        func string(_ index: UInt32) -> String? {
            guard index != 0xFFFF_FFFF, Int(index) < strings.count else { return nil }
            return strings[Int(index)]
        }

        var offset = 8
        while offset + 8 <= data.count {
            let type = data.uint16(at: offset)
            let size = Int(data.uint32(at: offset + 4))
            guard size >= 8, offset + size <= data.count else { break }
            defer { offset += size }
            switch type {
            case 0x0001: // The string pool.
                strings = Self.stringPool(in: data, at: offset) ?? []
            case 0x0102: // A start element.
                guard size >= 36 else { continue }
                let nameIndex = data.uint32(at: offset + 20)
                guard let elementName = string(nameIndex) else { continue }
                var attributes: [String: AttributeValue] = [:]
                let count = Int(data.uint16(at: offset + 28))
                for index in 0..<count {
                    let at = offset + 36 + index * 20
                    guard at + 20 <= offset + size else { break }
                    guard let attributeName = string(data.uint32(at: at + 4)) else { continue }
                    let rawValue = data.uint32(at: at + 8)
                    let valueType = data[at + 15]
                    let valueData = data.uint32(at: at + 16)
                    switch valueType {
                    case 0x03: // A string: the raw value when there is one.
                        if let value = string(rawValue) ?? string(valueData) { attributes[attributeName] = .string(value) }
                    case 0x10: // A decimal integer.
                        attributes[attributeName] = .int(Int(Int32(bitPattern: valueData)))
                    default:
                        attributes[attributeName] = .other
                    }
                }
                // An action or a category names itself to the filter that
                // holds it, which is the element under it on the stack.
                if elementName == "action" || elementName == "category",
                   case let .string(value)? = attributes["name"], !stack.isEmpty {
                    if elementName == "action" { stack[stack.count - 1].filterActions.insert(value) }
                    else { stack[stack.count - 1].filterCategories.insert(value) }
                }
                stack.append(Element(name: elementName, attributes: attributes))
                switch elementName {
                case "manifest":
                    if case let .string(value)? = attributes["package"] { packageName = value }
                    if case let .string(value)? = attributes["versionName"] { versionName = value }
                    if case let .int(value)? = attributes["versionCode"] { versionCode = value }
                case "application":
                    if case let .string(value)? = attributes["label"] { label = value }
                default:
                    break
                }
            case 0x0103: // An end element.
                guard let element = stack.popLast() else { continue }
                if element.name == "intent-filter", launcher == nil, let packageName,
                   element.filterActions.contains("android.intent.action.MAIN"),
                   element.filterCategories.contains("android.intent.category.LAUNCHER"),
                   let parent = stack.last, parent.name == "activity" || parent.name == "activity-alias",
                   case let .string(className)? = parent.attributes["name"] {
                    launcher = AndroidComponent(packageName: packageName, activityClass: Self.fullClassName(className, package: packageName))
                }
            default:
                break
            }
        }
        guard let packageName else { return nil }
        return ApkManifest(
            packageName: packageName, versionName: versionName, versionCode: versionCode, label: label, launcher: launcher)
    }

    /// A class name as the manifest may write it: in full, `.Name` against
    /// the package, or a bare name the package holds.
    private static func fullClassName(_ name: String, package: String) -> String {
        if name.hasPrefix(".") { return package + name }
        if !name.contains(".") { return package + "." + name }
        return name
    }

    /// The strings of the pool chunk at `offset`: UTF-16, or UTF-8 when
    /// the pool's flags say so, each length in the form the pool writes
    /// (a high bit makes the length two units).
    private static func stringPool(in data: Data, at offset: Int) -> [String]? {
        guard offset + 28 <= data.count else { return nil }
        let count = Int(data.uint32(at: offset + 8))
        let utf8 = data.uint32(at: offset + 16) & 0x100 != 0
        let stringsStart = offset + Int(data.uint32(at: offset + 20))
        guard count <= 1_000_000 else { return nil }
        var strings: [String] = []
        strings.reserveCapacity(count)
        for index in 0..<count {
            let at = offset + 28 + index * 4
            guard at + 4 <= data.count else { return nil }
            let position = stringsStart + Int(data.uint32(at: at))
            guard position < data.count else { return nil }
            if utf8 {
                var cursor = position
                // The length in characters, then the length in bytes, each
                // one byte or two; then the bytes and a terminator.
                for _ in 0..<2 {
                    guard cursor < data.count else { return nil }
                    cursor += data[cursor] & 0x80 != 0 ? 2 : 1
                }
                guard let end = data[cursor...].firstIndex(of: 0) else { return nil }
                strings.append(String(decoding: data[cursor..<end], as: UTF8.self))
            } else {
                var cursor = position
                guard cursor + 2 <= data.count else { return nil }
                var length = Int(data.uint16(at: cursor))
                cursor += 2
                if length & 0x8000 != 0 {
                    guard cursor + 2 <= data.count else { return nil }
                    length = (length & 0x7FFF) << 16 | Int(data.uint16(at: cursor))
                    cursor += 2
                }
                let end = cursor + length * 2
                guard end <= data.count else { return nil }
                strings.append(String(data: Data(data[cursor..<end]), encoding: .utf16LittleEndian) ?? "")
            }
        }
        return strings
    }
}

private extension Data {
    func uint16(at index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }

    func uint32(at index: Int) -> UInt32 {
        UInt32(self[index]) | UInt32(self[index + 1]) << 8 | UInt32(self[index + 2]) << 16 | UInt32(self[index + 3]) << 24
    }
}

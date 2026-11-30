import Foundation

struct DLNAServiceEndpoint: Codable, Hashable {
    let type: String
    let controlURL: String
    var scpdURL: String?

    static func matches(_ type: String, service: String) -> Bool {
        let prefix = "urn:schemas-upnp-org:service:\(service):"
        guard type.hasPrefix(prefix), let version = Int(type.dropFirst(prefix.count)) else { return false }
        return (1...999).contains(version) && type == prefix + String(version)
    }

    static func resolve(_ value: String, relativeTo base: URL, host: String) -> URL? {
        guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
              url.scheme == "http", url.host == host, url.user == nil,
              url.password == nil, url.fragment == nil else { return nil }
        return url
    }
}

struct DLNADeviceDescription {
    let transport: DLNAServiceEndpoint
    let rendering: DLNAServiceEndpoint?
    let name: String?
    let model: String?

    init?(data: Data, at url: URL, host: String) {
        guard let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else { return nil }
        func text(_ name: String, in node: XMLNode) -> String? {
            guard let value = (try? node.nodes(forXPath: "./*[local-name()='\(name)']"))?.first?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        guard let root = doc.rootElement() else { return nil }
        let base: URL
        if let advertised = text("URLBase", in: root) {
            guard let resolved = DLNAServiceEndpoint.resolve(advertised, relativeTo: url, host: host) else { return nil }
            base = resolved
        } else {
            base = url
        }
        // Prefer the services on the same renderer device, not an unrelated
        // embedded device that happens to advertise RenderingControl.
        for services in (try? doc.nodes(forXPath: "//*[local-name()='device']/*[local-name()='serviceList']")) ?? [] {
            func endpoint(_ name: String) -> DLNAServiceEndpoint? {
                for service in (try? services.nodes(forXPath: "./*[local-name()='service']")) ?? [] {
                    guard let type = text("serviceType", in: service), DLNAServiceEndpoint.matches(type, service: name),
                          let control = text("controlURL", in: service),
                          let resolved = DLNAServiceEndpoint.resolve(control, relativeTo: base, host: host) else { continue }
                    let scpd = text("SCPDURL", in: service)
                        .flatMap { DLNAServiceEndpoint.resolve($0, relativeTo: base, host: host) }
                    return .init(type: type, controlURL: resolved.absoluteString, scpdURL: scpd?.absoluteString)
                }
                return nil
            }
            guard let transport = endpoint("AVTransport"), let device = services.parent else { continue }
            self.transport = transport
            rendering = endpoint("RenderingControl")
            name = text("friendlyName", in: device)
            model = text("modelName", in: device)
            return
        }
        return nil
    }
}

enum RenderingControl {
    static let channel = [("InstanceID", "0"), ("Channel", "Master")]

    struct VolumeRange: Equatable {
        let min: Int
        let max: Int
        let step: Int
        let keyStep: Int

        static let standard = Self(min: 0, max: 100, step: 1, keyStep: 2)

        var lastStep: Int { min + (max - min) / step * step }
        func contains(_ value: Int) -> Bool { (min...max).contains(value) }

        func quantized(_ value: Int) -> Int {
            let offset = Swift.max(min, Swift.min(lastStep, value)) - min
            return min + (offset + step / 2) / step * step
        }

        func advance(_ level: Int, by count: Int) -> Int {
            guard contains(level), count != 0 else { return level }
            let target = quantized(level + keyStep * count)
            return (count > 0 ? target > level : target < level) ? target : level
        }

        func label(_ value: Int) -> String {
            if min == 0, max == 100 { return "\(value)%" }
            return "\(value) (\(min)–\(max))"
        }
    }

    static func declaredVolumeRange(in data: Data) -> VolumeRange? {
        guard let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else { return nil }
        func text(_ xpath: String, in node: XMLNode) -> String? {
            guard let nodes = try? node.nodes(forXPath: xpath), nodes.count == 1 else { return nil }
            return nodes.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Prefer the state variable attached to SetVolume's DesiredVolume. Some
        // descriptions omit the action list but still describe the standard Volume variable.
        let related = text("""
            /*[local-name()='scpd']/*[local-name()='actionList']/*[local-name()='action'][*[local-name()='name']='SetVolume']\
            /*[local-name()='argumentList']/*[local-name()='argument'][*[local-name()='name']='DesiredVolume']\
            /*[local-name()='relatedStateVariable']
            """, in: doc) ?? "Volume"
        guard let variables = try? doc.nodes(forXPath: "/*[local-name()='scpd']/*[local-name()='serviceStateTable']/*[local-name()='stateVariable']")
            .filter({ text("./*[local-name()='name']", in: $0) == related }), variables.count == 1,
            let range = (try? variables[0].nodes(forXPath: "./*[local-name()='allowedValueRange']"))?.first else { return nil }
        func number(_ name: String) -> Int? {
            text("./*[local-name()='\(name)']", in: range).flatMap(Int.init)
        }
        guard let min = number("minimum"), let max = number("maximum"),
              (0...65535).contains(min), (0...65535).contains(max), min < max else { return nil }
        let stepText = text("./*[local-name()='step']", in: range)
        guard let step = stepText == nil ? 1 : stepText.flatMap(Int.init) else { return nil }
        guard (1...(max - min)).contains(step) else { return nil }
        return .init(min: min, max: max, step: step, keyStep: step)
    }

    static func volume(in response: String, service: String, range: VolumeRange = .standard) -> Int? {
        guard let text = value("CurrentVolume", in: "GetVolume", response: response, service: service),
              let volume = Int(text), range.contains(volume) else { return nil }
        return volume
    }

    static func mute(in response: String, service: String) -> Bool? {
        switch value("CurrentMute", in: "GetMute", response: response, service: service) {
        case "0", "false", "no": return false
        case "1", "true", "yes": return true
        default: return nil
        }
    }

    static func acknowledged(_ action: String, response: String, service: String) -> Bool {
        responseNode(action, response: response, service: service) != nil
    }

    private static func value(_ field: String, in action: String, response: String, service: String) -> String? {
        guard let node = responseNode(action, response: response, service: service),
              let matches = try? node.nodes(forXPath: "./*[local-name()='\(field)']"), matches.count == 1 else { return nil }
        return matches.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func responseNode(_ action: String, response: String, service: String) -> XMLNode? {
        guard let doc = try? XMLDocument(data: Data(response.utf8), options: [.nodeLoadExternalEntitiesNever]),
              let nodes = try? doc.nodes(forXPath: "/*[local-name()='Envelope']/*[local-name()='Body']/*"),
              nodes.count == 1, let node = nodes.first,
              node.localName == "\(action)Response", node.uri == service else { return nil }
        return node
    }
}

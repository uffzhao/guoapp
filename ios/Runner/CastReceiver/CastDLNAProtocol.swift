//
//  CastDLNAProtocol.swift
//  Runner
//
//  Loopback DLNA/UPnP MediaRenderer protocol layer for the on-device virtual TV.
//
//  This file is pure Foundation (no UIKit / AVFoundation / Flutter) so the
//  exact wire contract can be exercised on the macOS host as well as on iOS.
//  It is an independent, from-scratch implementation of the UPnP Device
//  Architecture / DLNA MediaRenderer contract; no third-party or reference
//  receiver source is vendored.
//

import Foundation

/// UPnP device / service type URNs and loopback port contract.
public enum CastURN {
    public static let mediaRendererDevice = "urn:schemas-upnp-org:device:MediaRenderer:1"
    public static let avTransport = "urn:schemas-upnp-org:service:AVTransport:1"
    public static let renderingControl = "urn:schemas-upnp-org:service:RenderingControl:1"

    public static let avTransportServiceId = "urn:upnp-org:serviceId:AVTransport"
    public static let renderingControlServiceId = "urn:upnp-org:serviceId:RenderingControl"

    /// SSDP responder, bound to loopback only.
    public static let ssdpPort: UInt16 = 19001
    /// Device description + SOAP control HTTP server, bound to loopback only.
    public static let httpPort: UInt16 = 18080

    public static let baseURL = "http://127.0.0.1:\(httpPort)"
    public static let location = "\(baseURL)/description.xml"
}

// MARK: - REL_TIME helpers

/// Conversions between seconds and the UPnP `REL_TIME` `H:MM:SS[.fff]` form.
public enum CastRelTime {
    /// Formats whole-second `REL_TIME`, rounding any fractional second.
    public static func format(seconds: Double) -> String {
        let value = max(0, seconds.rounded())
        var total = Int(value)
        let hours = total / 3600
        total -= hours * 3600
        let minutes = total / 60
        let secs = total - minutes * 60
        func two(_ v: Int) -> String { String(format: "%02d", v) }
        return "\(two(hours)):\(two(minutes)):\(two(secs))"
    }

    /// Parses `H:MM:SS[.fff]`; returns nil for empty / `NOT_IMPLEMENTED` / malformed.
    public static func parse(_ raw: String?) -> Double? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if value.isEmpty || value == "NOT_IMPLEMENTED" || value.hasPrefix("-") { return nil }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Int(parts[0]),
              let minutes = Int(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }
}

// MARK: - Minimal XML model

/// A tiny XML node sufficient for parsing SOAP requests and building responses.
/// Lookups use the local name (after any namespace prefix), so `s:Body` and
/// `Body` are equivalent to callers.
public final class CastXmlNode {
    public let name: String
    public var attributes: [String: String]
    public var children: [CastXmlNode]
    public var textSegments: [String]

    init(name: String,
         attributes: [String: String] = [:],
         children: [CastXmlNode] = [],
         textSegments: [String] = []) {
        self.name = name
        self.attributes = attributes
        self.children = children
        self.textSegments = textSegments
    }

    public var localName: String { CastXmlNode.localName(name) }

    /// Trimmed, document-order concatenation of all text in the subtree.
    public var text: String {
        var out = ""
        func walk(_ node: CastXmlNode) {
            for segment in node.textSegments { out += segment }
            for child in node.children { walk(child) }
        }
        walk(self)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func child(_ local: String) -> CastXmlNode? {
        children.first { $0.localName == local }
    }

    public func firstDescendant(_ local: String) -> CastXmlNode? {
        for child in children {
            if child.localName == local { return child }
            if let hit = child.firstDescendant(local) { return hit }
        }
        return nil
    }

    static func localName(_ qualified: String) -> String {
        guard let range = qualified.range(of: ":") else { return qualified }
        return String(qualified[range.upperBound...])
    }
}

public enum CastXmlError: Error { case malformed(String) }

/// Parses a small XML document into a node tree.
public func castParseXml(_ source: String) throws -> CastXmlNode {
    let reader = _CastXmlReader(source: source)
    guard let root = try reader.readDocument() else {
        throw CastXmlError.malformed("empty or non-XML document")
    }
    return root
}

private final class _CastXmlReader {
    let source: String
    var index: String.Index

    init(source: String) {
        self.source = source
        self.index = source.startIndex
    }

    func readDocument() throws -> CastXmlNode? {
        while index < source.endIndex {
            if source[index...].hasPrefix("<?") {
                skipUntil("?>")
            } else if source[index...].hasPrefix("<!--") {
                skipUntil("-->")
            } else if source[index...].hasPrefix("<!") {
                // DOCTYPE / declarations.
                skipUntil(">")
            } else if source[index...].hasPrefix("<") {
                return try readElement()
            } else {
                index = source.index(after: index)
            }
        }
        return nil
    }

    private func skipUntil(_ terminator: String) {
        if let range = source.range(of: terminator, range: index..<source.endIndex) {
            index = range.upperBound
        } else {
            index = source.endIndex
        }
    }

    private func readElement() throws -> CastXmlNode? {
        // index points at '<'.
        index = source.index(after: index)
        var segments: [String] = []
        var children: [CastXmlNode] = []

        var quote: Character?
        var p = index
        while p < source.endIndex {
            let ch = source[p]
            if let active = quote {
                if ch == active { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                break
            }
            p = source.index(after: p)
        }
        guard p < source.endIndex else { return nil }

        var header = String(source[index..<p]).trimmingCharacters(in: .whitespacesAndNewlines)
        index = source.index(after: p)

        let selfClosing = header.hasSuffix("/")
        if selfClosing { header.removeLast() }
        header = header.trimmingCharacters(in: .whitespaces)

        let parsed = parseHeader(header)

        if selfClosing {
            return CastXmlNode(name: parsed.name, attributes: parsed.attrs)
        }

        while index < source.endIndex {
            if source[index...].hasPrefix("</") {
                if let close = source.range(of: ">", range: index..<source.endIndex) {
                    index = close.upperBound
                } else {
                    index = source.endIndex
                }
                break
            } else if source[index...].hasPrefix("<!--") {
                skipUntil("-->")
            } else if source[index...].hasPrefix("<![CDATA[") {
                let start = source.index(index, offsetBy: "<![CDATA[".count)
                if let endRange = source.range(of: "]]>", range: start..<source.endIndex) {
                    segments.append(String(source[start..<endRange.lowerBound]))
                    index = endRange.upperBound
                } else {
                    throw CastXmlError.malformed("unterminated CDATA")
                }
            } else if source[index...].hasPrefix("<?") {
                skipUntil("?>")
            } else if source[index...].hasPrefix("<") {
                if let child = try readElement() { children.append(child) }
            } else {
                let next = source.range(of: "<", range: index..<source.endIndex)
                let end = next?.lowerBound ?? source.endIndex
                segments.append(castUnescape(String(source[index..<end])))
                index = end
            }
        }

        return CastXmlNode(name: parsed.name,
                           attributes: parsed.attrs,
                           children: children,
                           textSegments: segments)
    }

    private func parseHeader(_ header: String) -> (name: String, attrs: [String: String]) {
        guard let nameRange = header.range(of: #"^[^\s]+"#, options: .regularExpression) else {
            return (header, [:])
        }
        let name = String(header[nameRange])
        var attrs: [String: String] = [:]
        let remainder = String(header[nameRange.upperBound...])
        let pattern = #"[\w:.-]+\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return (name, attrs) }
        let nsRemainder = remainder as NSString
        regex.enumerateMatches(in: remainder, range: NSRange(location: 0, length: nsRemainder.length)) { match, _, _ in
            guard let match = match else { return }
            let full = nsRemainder.substring(with: match.range)
            guard let eq = full.firstIndex(of: "=") else { return }
            let key = full[..<eq].trimmingCharacters(in: .whitespaces)
            var value = full[full.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") || value.hasPrefix("'") { value.removeFirst() }
            if value.hasSuffix("\"") || value.hasSuffix("'") { value.removeLast() }
            attrs[key] = castUnescape(value)
        }
        return (name, attrs)
    }
}

/// XML-escapes text node / attribute content.
public func castEscape(_ input: String) -> String {
    input
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}

/// Reverses the five predefined XML entities plus numeric character references.
public func castUnescape(_ input: String) -> String {
    var out = CastXmlEntities.hexEntities(in: input)
    out = CastXmlEntities.decEntities(in: out)
    return out
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&apos;", with: "'")
}

enum CastXmlEntities {
    static func hexEntities(in input: String) -> String {
        replace(#"&#x([0-9a-fA-F]+);"#, in: input) { UInt32($0, radix: 16) }
    }

    static func decEntities(in input: String) -> String {
        replace(#"&#(\d+);"#, in: input) { UInt32($0, radix: 10) }
    }

    private static func replace(_ pattern: String,
                                in input: String,
                                using makeScalar: (String) -> UInt32?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var result = ""
        var location = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: location, length: match.range.location - location))
            if match.numberOfRanges == 2,
               let scalar = makeScalar(ns.substring(with: match.range(at: 1))),
               let scalarVal = Unicode.Scalar(scalar) {
                result += String(scalarVal)
            }
            location = match.range.location + match.range.length
        }
        result += ns.substring(with: NSRange(location: location, length: ns.length - location))
        return result
    }
}

// MARK: - SOAP

/// A parsed inbound SOAP control call.
public struct CastSoapCall {
    public let action: String
    public let arguments: [String: String]
}

public enum CastSoap {
    /// Extracts the action (from `SOAPACTION`, falling back to the body element)
    /// and its direct-child argument map.
    public static func parseCall(soapActionHeader: String?, body: String) throws -> CastSoapCall {
        var action = action(fromHeader: soapActionHeader)

        var arguments: [String: String] = [:]
        if let root = try? castParseXml(body),
           let soapBody = root.firstDescendant("Body") {
            if let actionNode = bodyActionElement(soapBody) {
                if action == nil { action = actionNode.localName }
                for child in actionNode.children {
                    arguments[child.localName] = child.text
                }
            }
        }

        guard let resolved = action, !resolved.isEmpty else {
            throw CastXmlError.malformed("SOAP request without an action")
        }
        return CastSoapCall(action: resolved, arguments: arguments)
    }

    private static func action(fromHeader header: String?) -> String? {
        guard var value = header?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if value.hasPrefix("\"") || value.hasPrefix("'") { value.removeFirst() }
        if value.hasSuffix("\"") || value.hasSuffix("'") { value.removeLast() }
        guard let hash = value.lastIndex(of: "#") else { return nil }
        return String(value[value.index(after: hash)...])
    }

    private static func bodyActionElement(_ body: CastXmlNode) -> CastXmlNode? {
        // The first element child of Body is the action element.
        body.children.first { _ in true }
    }

    /// Builds a successful SOAP response. `elements` are emitted as direct
    /// children of the `<u:<action>Response>` element.
    public static func response(service: String,
                                action: String,
                                elements: [(name: String, value: String)] = []) -> String {
        var inner = ""
        for element in elements {
            inner += "<\(element.name)>\(castEscape(element.value))</\(element.name)>"
        }
        return envelope(body:
            "<u:\(action)Response xmlns:u=\"\(service)\">\(inner)</u:\(action)Response>")
    }

    /// Builds a UPnP SOAP fault (responded with HTTP 500).
    public static func fault(code: String, description: String) -> String {
        let body =
            "<s:Fault><faultcode>s:\(castEscape(code))</faultcode>" +
            "<faultstring>UPnPError</faultstring><detail>" +
            "<u:UPnPError xmlns:u=\"urn:schemas-upnp-org:control-1-0\">" +
            "<errorCode>\(castEscape(code))</errorCode>" +
            "<errorDescription>\(castEscape(description))</errorDescription>" +
            "</u:UPnPError></detail></s:Fault>"
        return envelope(body: body)
    }

    private static func envelope(body: String) -> String {
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " +
        "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">" +
        "<s:Body>\(body)</s:Body></s:Envelope>"
    }
}

// MARK: - SSDP response

public enum CastSsdp {
    /// Builds the unicast HTTPU reply for a matching `M-SEARCH`.
    public static func reply(location: String = CastURN.location,
                             usn: String,
                             date: String) -> String {
        "HTTP/1.1 200 OK\r\n" +
        "CACHE-CONTROL: max-age=1800\r\n" +
        "DATE: \(date)\r\n" +
        "EXT:\r\n" +
        "LOCATION: \(location)\r\n" +
        "SERVER: duanju/1.0 UPnP/1.1 VirtualTV/1.0\r\n" +
        "ST: \(CastURN.mediaRendererDevice)\r\n" +
        "USN: \(usn)\r\n" +
        "\r\n"
    }

    /// Whether the responder should answer a datagram with the given `ST`.
    public static func shouldRespond(searchTarget: String) -> Bool {
        switch searchTarget.uppercased() {
        case "SSDP:ALL", "UPNP:ROOTDEVICE", CastURN.mediaRendererDevice.uppercased():
            return true
        default:
            return searchTarget.lowercased().hasPrefix("uuid:")
        }
    }

    /// Extracts a lower-cased header map from an HTTPU datagram.
    public static func headers(of datagram: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in datagram.split(whereSeparator: { $0.isNewline }) {
            let raw = String(line)
            guard let colon = raw.firstIndex(of: ":") else { continue }
            let key = String(raw[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if map[key] == nil { map[key] = value }
        }
        return map
    }
}

// MARK: - Device description / SCPD

public enum CastDescription {
    public static func deviceXML(udn: String,
                                 friendlyName: String,
                                 manufacturer: String,
                                 modelName: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0" configId="1">
          <specVersion><major>1</major><minor>1</minor></specVersion>
          <URLBase>\(CastURN.baseURL)</URLBase>
          <device>
            <deviceType>\(CastURN.mediaRendererDevice)</deviceType>
            <friendlyName>\(castEscape(friendlyName))</friendlyName>
            <manufacturer>\(castEscape(manufacturer))</manufacturer>
            <manufacturerURL>https://www.duanju.local</manufacturerURL>
            <modelDescription>Loopback virtual TV for cast self-test</modelDescription>
            <modelName>\(castEscape(modelName))</modelName>
            <modelNumber>1.0</modelNumber>
            <modelURL>https://www.duanju.local</modelURL>
            <serialNumber>00000000</serialNumber>
            <UDN>\(castEscape(udn))</UDN>
            <iconList />
            <serviceList>
              <service>
                <serviceType>\(CastURN.avTransport)</serviceType>
                <serviceId>\(CastURN.avTransportServiceId)</serviceId>
                <controlURL>/control/avtransport</controlURL>
                <eventSubURL>/event/avtransport</eventSubURL>
                <SCPDURL>/service/avtransport.xml</SCPDURL>
              </service>
              <service>
                <serviceType>\(CastURN.renderingControl)</serviceType>
                <serviceId>\(CastURN.renderingControlServiceId)</serviceId>
                <controlURL>/control/rendering</controlURL>
                <eventSubURL>/event/rendering</eventSubURL>
                <SCPDURL>/service/rendering.xml</SCPDURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
    }

    public static let avTransportSCPD: String = scpd(arguments: [
        ("SetAVTransportURI", [("InstanceID", "ui4"), ("CurrentURI", "uri"), ("CurrentURIMetaData", "string")], []),
        ("Play", [("InstanceID", "ui4"), ("Speed", "string")], []),
        ("Pause", [("InstanceID", "ui4")], []),
        ("Stop", [("InstanceID", "ui4")], []),
        ("Seek", [("InstanceID", "ui4"), ("Unit", "string"), ("Target", "string")], []),
        ("GetPositionInfo", [("InstanceID", "ui4")],
         [("Track", "string"), ("TrackDuration", "string"), ("RelTime", "string")]),
        ("GetTransportInfo", [("InstanceID", "ui4")], [("CurrentTransportState", "string")]),
    ])

    public static let renderingControlSCPD: String = scpd(arguments: [
        ("SetVolume", [("InstanceID", "ui4"), ("Channel", "string"), ("DesiredVolume", "ui2")], []),
        ("GetVolume", [("InstanceID", "ui4"), ("Channel", "string")], [("CurrentVolume", "ui2")]),
        ("SetMute", [("InstanceID", "ui4"), ("Channel", "string"), ("DesiredMute", "boolean")], []),
        ("GetMute", [("InstanceID", "ui4"), ("Channel", "string")], [("CurrentMute", "boolean")]),
    ])

    private static func scpd(arguments: [(action: String, inputs: [(String, String)], outputs: [(String, String)])]) -> String {
        var actions = ""
        for spec in arguments {
            var args = ""
            var index = 0
            for (name, stateVar) in spec.inputs {
                args += argument(name: name, stateVar: stateVar, direction: "in", index: &index)
            }
            for (name, stateVar) in spec.outputs {
                args += argument(name: name, stateVar: stateVar, direction: "out", index: &index)
            }
            actions += "<action><name>\(spec.action)</name><argumentList>\(args)</argumentList></action>"
        }
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
            "<scpd xmlns=\"urn:schemas-upnp-org:service-1-0\">" +
            "<specVersion><major>1</major><minor>1</minor></specVersion>" +
            "<actionList>\(actions)</actionList></scpd>"
    }

    private static func argument(name: String, stateVar: String, direction: String, index: inout Int) -> String {
        let retval = (direction == "out" && index == 0) ? "<retval/>" : ""
        index += 1
        return "<argument><name>\(name)</name>" +
            "<direction>\(direction)</direction>" +
            "<relatedStateVariable>\(stateVar)</relatedStateVariable>\(retval)</argument>"
    }
}

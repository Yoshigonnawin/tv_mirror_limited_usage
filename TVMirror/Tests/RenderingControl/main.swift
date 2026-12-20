import Foundation

let host = "192.168.1.50"
let location = URL(string: "http://\(host):9197/dmr")!
let rcs = "urn:schemas-upnp-org:service:RenderingControl:1"
let avt = "urn:schemas-upnp-org:service:AVTransport:1"

// Representative Samsung-style DMR description, not a capture from a live TV.
func description(_ control: String, urlBase: String = "", embedded: Bool = false) -> DLNADeviceDescription? {
    let service = """
        <service><serviceType>\(rcs)</serviceType><controlURL>\(control)</controlURL></service>
        """
    let xml = """
        <root xmlns="urn:schemas-upnp-org:device-1-0">\(urlBase)
          <device><friendlyName>Fixture TV</friendlyName><modelName>Fixture model</modelName>
            <serviceList>
              <service><serviceType>\(avt)</serviceType><controlURL>/upnp/control/AVTransport1</controlURL></service>
              \(embedded ? "" : service)
            </serviceList>
            \(embedded ? "<deviceList><device><serviceList>\(service)</serviceList></device></deviceList>" : "")
          </device>
        </root>
        """
    return DLNADeviceDescription(data: Data(xml.utf8), at: location, host: host)
}

let path = "/upnp/control/RenderingControl1"
let desc = description(path)!
precondition(desc.name == "Fixture TV" && desc.model == "Fixture model")
precondition(desc.transport.controlURL == "http://\(host):9197/upnp/control/AVTransport1")
precondition(desc.rendering == .init(type: rcs, controlURL: "http://\(host):9197\(path)"))
precondition(description("control/audio", urlBase: "<URLBase>http://\(host):9197/upnp/</URLBase>")?
    .rendering?.controlURL == "http://\(host):9197/upnp/control/audio")
precondition(description("http://\(host):9197\(path)")?.rendering == desc.rendering)
precondition(description("http://192.168.1.51\(path)")!.rendering == nil)
precondition(description("http://user@\(host)\(path)")!.rendering == nil)
precondition(description(path, embedded: true)!.rendering == nil)
precondition(description(path, urlBase: "<URLBase>http://192.168.1.51/</URLBase>") == nil)

func envelope(_ inner: String) -> String {
    "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>\(inner)</s:Body></s:Envelope>"
}
func response(_ action: String, _ fields: String = "", namespace: String = rcs) -> String {
    envelope("<r:\(action)Response xmlns:r=\"\(namespace)\">\(fields)</r:\(action)Response>")
}
let level = "<CurrentVolume>  38\n </CurrentVolume>"
precondition(RenderingControl.volume(in: response("GetVolume", level), service: rcs) == 38)
precondition(RenderingControl.volume(in: response("GetVolume", level + level), service: rcs) == nil)
precondition(RenderingControl.volume(in: response("GetVolume", level, namespace: avt), service: rcs) == nil)
for bad in ["-1", "101", "15.2", ""] {
    precondition(RenderingControl.volume(in: response("GetVolume", "<CurrentVolume>\(bad)</CurrentVolume>"), service: rcs) == nil)
}
precondition(RenderingControl.mute(in: response("GetMute", "<CurrentMute>1</CurrentMute>"), service: rcs) == true)
precondition(RenderingControl.mute(in: response("GetMute", "<CurrentMute>false</CurrentMute>"), service: rcs) == false)
precondition(RenderingControl.mute(in: response("GetMute", "<CurrentMute>2</CurrentMute>"), service: rcs) == nil)
for action in ["SetVolume", "SetMute"] {
    precondition(RenderingControl.acknowledged(action, response: response(action), service: rcs))
    precondition(!RenderingControl.acknowledged(action, response: envelope("<s:Fault/>"), service: rcs))
}
print("RenderingControl: Samsung-style description, same-host endpoint, volume/mute responses and SOAP faults OK")

let dmr = """
<root><device><serviceList>
<service><serviceType>\(avt)</serviceType><controlURL>/av</controlURL></service>
<service><serviceType>\(rcs)</serviceType><controlURL>/renderer</controlURL><SCPDURL>xml/RenderingControl.xml</SCPDURL></service>
</serviceList></device></root>
"""
func parseDMR(_ xml: String) -> DLNAServiceEndpoint? {
    DLNADeviceDescription(data: Data(xml.utf8), at: location, host: host)?.rendering
}
precondition(parseDMR(dmr)?.scpdURL == "http://\(host):9197/xml/RenderingControl.xml")
precondition(parseDMR(dmr.replacingOccurrences(of: "xml/RenderingControl.xml", with: "http://192.168.1.51/scpd"))?.scpdURL == nil)
func scpd(_ range: String) -> Data {
    Data("""
        <scpd xmlns="urn:schemas-upnp-org:service-1-0">
          <actionList><action><name>SetVolume</name><argumentList><argument>
            <name>DesiredVolume</name><relatedStateVariable>OutputVolume</relatedStateVariable>
          </argument></argumentList></action></actionList>
          <serviceStateTable>
            <stateVariable><name>VolumeDB</name><allowedValueRange><minimum>-100</minimum></allowedValueRange></stateVariable>
            <stateVariable><name>OutputVolume</name><allowedValueRange>\(range)</allowedValueRange></stateVariable>
          </serviceStateTable>
        </scpd>
        """.utf8)
}
let limits = "<minimum>5</minimum><maximum>47</maximum>"
let range = RenderingControl.declaredVolumeRange(in: scpd(limits + "<step>5</step>"))!
precondition(range.min == 5 && range.max == 47 && range.step == 5 && range.lastStep == 45)
precondition(range.quantized(48) == 45 && range.quantized(13) == 15 && range.quantized(0) == 5)
precondition(range.advance(15, by: -2) == 5 && range.advance(46, by: 1) == 46)
precondition(range.label(15) == "15 (5–47)")
precondition(RenderingControl.volume(in: response("GetVolume", "<CurrentVolume>47</CurrentVolume>"), service: rcs, range: range) == 47)
precondition(RenderingControl.volume(in: response("GetVolume", "<CurrentVolume>48</CurrentVolume>"), service: rcs, range: range) == nil)
precondition(RenderingControl.declaredVolumeRange(in: scpd(limits))?.step == 1)
for bad in ["0", "-1", "50", "invalid"] {
    precondition(RenderingControl.declaredVolumeRange(in: scpd(limits + "<step>\(bad)</step>")) == nil)
}
print("RenderingControl SCPD: same-host read-only endpoint; advertised min/max/step drive bounds and snapping")

// Compile with TVMirror/Sources/{VideoEncoder,SPS}.swift. No VideoToolbox session is created.
var messages: [String] = []
func log(_ message: String) { messages.append(message) }
func now() -> Double { fatalError("unexpected clock access") }
func tr(_ en: String, _ ru: String) -> String { en }

VideoEncoder.logStartup("test", requestedLTR: false, ltrStatus: -12900, actualLTR: true, prepareStatus: -12902)
precondition(messages.contains { $0.contains("EnableLTR=false") && $0.contains("status=-12900") })
precondition(messages.contains { $0.contains("VTCompressionSessionPrepareToEncodeFrames") && $0.contains("status=-12902") })
precondition(messages.last?.contains("LTR: yes") == true, "failed disable must not claim LTR is off")

messages.removeAll()
VideoEncoder.logStartup("test", requestedLTR: true, ltrStatus: -12900, actualLTR: nil, prepareStatus: 0)
precondition(messages.count == 2 && messages.last?.contains("LTR: unknown") == true)

messages.removeAll()
VideoEncoder.logStartup("test", requestedLTR: true, ltrStatus: 0, actualLTR: false, prepareStatus: 0)
precondition(messages.count == 1 && messages[0].contains("LTR: no"), "readback takes precedence")
print("VideoEncoder: rejected LTR, effective or unknown LTR and preparation errors logged")

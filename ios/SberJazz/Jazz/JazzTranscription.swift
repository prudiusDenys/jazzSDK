//
//  JazzTranscription.swift
//  SberJazz
//
//  Transcription (ASR) of the Jazz meeting, forwarded to JS.
//
//  The iOS SDK has no public API for the transcript: its text only reaches
//  `JazzActiveConferenceState.messages`, which the SDK hands to a custom
//  meeting overlay — and that overlay replaces Jazz's own controls. So the
//  tap reads a copy of what the SDK itself receives, from two places.
//
//  1. The meeting's service WebSocket (`wss://<host>/connector`). The SDK
//     opens it with `URLSessionWebSocketTask` and gets every phrase as
//
//       {"event": "transcription-message", "roomId": …, "groupId": …,
//        "payload": {"message": {"id": "36295", "participantId": "2NoBCdrK",
//          "participantName": "…", "createdAt": 1796583573, "text": "…"}}}
//
//     (`createdAt` in seconds). We swap
//     `-[NSURLSessionWebSocketTask receiveMessageWithCompletionHandler:]` and
//     wrap its completion handler: the SDK still gets every message, the tap
//     only looks at text messages that mention `"transcription-`. This is
//     where transcription arrives in meetings checked so far.
//
//  2. JazzCore's `JitsiMeetView`, which passes meeting events to its delegate
//     through the public `JitsiMeetViewDelegate` protocol
//     (JazzCore/Headers/JitsiMeetViewDelegate.h):
//
//       asrResult:          {id: speaker's participant id, text, timestamp}
//       asrStatusUpdated:   {isEnabled}
//       participantJoined:  {participantId, name, role, isLocal?}
//       participantUpdated: {id, displayName, ...}
//       displayNameChanged: {id, displayName}
//       conferenceTerminated:
//
//     The delegate is an internal SDK class. We swap `-[JitsiMeetView
//     setDelegate:]`, and the first time the SDK sets a delegate of some
//     class, wrap those methods in that class: the SDK still gets every event
//     first, then the tap reads a copy. Kept for meetings whose ASR goes
//     through Jitsi; once the socket has delivered a phrase in a meeting,
//     Jitsi's `asrResult:` is ignored so that no phrase is reported twice.
//
//  Everything is looked up by name at run time — the app does not import
//  JazzCore, whose umbrella header drags in its own copy of React Native.
//  Checked with JazzSDK 25.3.1020; if a later SDK renames these, the tap
//  logs a warning and transcription events simply stop arriving.
//

import Foundation
import ObjectiveC

/// What the tap reports to the module (always on the main queue).
protocol JazzTranscriptionSink: AnyObject {
  func transcriptionTap(didReceive message: JazzTranscriptionTap.Message)
  func transcriptionTap(didChangeIsOn isOn: Bool)
}

final class JazzTranscriptionTap {
  struct Message {
    let id: String
    let text: String
    /// Milliseconds since 1970-01-01.
    let timestamp: Double
    let senderId: String
    let senderName: String

    var payload: [String: Any] {
      [
        "id": id,
        "text": text,
        "timestamp": timestamp,
        "senderId": senderId,
        "senderName": senderName,
      ]
    }
  }

  static let shared = JazzTranscriptionTap()

  /// Receives events; the module re-registers itself on every JS reload.
  weak var sink: JazzTranscriptionSink?

  /// Whether transcription is on in the current meeting. Main queue only.
  private(set) var isOn = false

  /// Participant id → display name, for the speaker's name. Main queue only.
  private var names: [String: String] = [:]

  /// The socket has delivered a phrase in the current meeting, so Jitsi's
  /// `asrResult:` would only duplicate it. Main queue only.
  private var socketDelivers = false

  private var installed = false
  private var hookedClasses: Set<ObjectIdentifier> = []
  private let lock = NSLock()

  private init() {}

  // MARK: - Installation

  /// Installs both taps. Idempotent; call before the SDK opens a meeting
  /// (the module does it in its initializer).
  func install() {
    lock.lock()
    defer { lock.unlock() }
    guard !installed else { return }
    installed = true

    installSocketTap()
    installJitsiTap()
  }

  /// The module calls this when Jazz has no meeting any more: a meeting on
  /// the socket path sends no `conferenceTerminated:`. Main queue only.
  func conferenceEnded() {
    names.removeAll()
    socketDelivers = false
    setIsOn(false)
  }

  private static let receiveSelector = NSSelectorFromString("receiveMessageWithCompletionHandler:")

  private func installSocketTap() {
    // The concrete task class is private; take it from a task that is never
    // started.
    let probe = URLSession.shared.webSocketTask(with: URL(string: "wss://localhost")!)
    defer { probe.cancel() }
    guard
      let taskClass = object_getClass(probe),
      let method = class_getInstanceMethod(taskClass, Self.receiveSelector)
    else {
      NSLog("Jazz: URLSessionWebSocketTask.receiveMessage не найден — транскрибация в JS работать не будет")
      return
    }

    typealias Handler = @convention(block) (AnyObject?, NSError?) -> Void
    typealias Receive = @convention(c) (AnyObject, Selector, Handler) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Receive.self)
    let selector = Self.receiveSelector
    let replacement: @convention(block) (AnyObject, @escaping Handler) -> Void = { task, handler in
      let wrapped: Handler = { message, error in
        if let message {
          JazzTranscriptionTap.inspect(socketMessage: message)
        }
        handler(message, error)
      }
      original(task, selector, wrapped)
    }
    method_setImplementation(method, imp_implementationWithBlock(replacement))
  }

  private static let setDelegateSelector = NSSelectorFromString("setDelegate:")

  private func installJitsiTap() {
    guard
      let viewClass = NSClassFromString("JitsiMeetView"),
      let method = class_getInstanceMethod(viewClass, Self.setDelegateSelector)
    else {
      NSLog("Jazz: JitsiMeetView.setDelegate: не найден — транскрибация через Jitsi работать не будет")
      return
    }

    typealias Setter = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
    let selector = Self.setDelegateSelector
    let replacement: @convention(block) (AnyObject, AnyObject?) -> Void = { view, delegate in
      if let delegate {
        JazzTranscriptionTap.shared.hookDelegateClass(of: delegate)
      }
      original(view, selector, delegate)
    }
    method_setImplementation(method, imp_implementationWithBlock(replacement))
  }

  private func hookDelegateClass(of delegate: AnyObject) {
    guard let cls = object_getClass(delegate) else { return }

    lock.lock()
    defer { lock.unlock() }
    // A class whose superclass is already wrapped would report every event
    // twice: its inherited methods already call the tap.
    var ancestor: AnyClass? = cls
    while let current = ancestor {
      if hookedClasses.contains(ObjectIdentifier(current)) { return }
      ancestor = class_getSuperclass(current)
    }
    hookedClasses.insert(ObjectIdentifier(cls))

    wrap(cls, "asrResult:") { $0.handleAsrResult($1) }
    wrap(cls, "asrStatusUpdated:") { $0.handleAsrStatus($1) }
    wrap(cls, "participantJoined:") { $0.rememberName($1, idKey: "participantId", nameKey: "name") }
    wrap(cls, "participantUpdated:") { $0.rememberName($1, idKey: "id", nameKey: "displayName") }
    wrap(cls, "displayNameChanged:") { $0.rememberName($1, idKey: "id", nameKey: "displayName") }
    wrap(cls, "conferenceTerminated:") { tap, _ in tap.conferenceEnded() }
  }

  /// Makes `selector` of `cls` call the existing implementation (own or
  /// inherited, if any) and then `handler` on the main queue.
  private func wrap(
    _ cls: AnyClass,
    _ selectorName: String,
    handler: @escaping (JazzTranscriptionTap, [String: Any]) -> Void
  ) {
    let selector = NSSelectorFromString(selectorName)
    typealias Callback = @convention(c) (AnyObject, Selector, NSDictionary?) -> Void

    let existing = class_getInstanceMethod(cls, selector)
    let original = existing.map { unsafeBitCast(method_getImplementation($0), to: Callback.self) }

    let replacement: @convention(block) (AnyObject, NSDictionary?) -> Void = { receiver, data in
      original?(receiver, selector, data)
      // Copy before hopping queues: the dictionary belongs to JazzCore.
      let payload = (data as? [String: Any]) ?? [:]
      DispatchQueue.main.async {
        handler(JazzTranscriptionTap.shared, payload)
      }
    }
    let imp = imp_implementationWithBlock(replacement)

    // Add to this class first, so an inherited implementation is wrapped for
    // this class only; replace in place when the class has its own.
    // "v@:@" is `- (void)name:(NSDictionary *)data`.
    let types = existing.flatMap(method_getTypeEncoding)
    let added = types.map { class_addMethod(cls, selector, imp, $0) }
      ?? class_addMethod(cls, selector, imp, "v@:@")
    if !added, let existing {
      method_setImplementation(existing, imp)
    }
  }

  // MARK: - Socket messages (any queue)

  private static let transcriptionMarker = "\"transcription-"
  private static let transcriptionMarkerData = Data(transcriptionMarker.utf8)

  /// Picks transcription events out of every message any WebSocket task in
  /// the app receives, so it bails out cheaply on everything else.
  private static func inspect(socketMessage: AnyObject) {
    guard let message = socketMessage as? NSObject else { return }

    let data: Data
    if let string = message.value(forKey: "string") as? String {
      guard string.contains(transcriptionMarker) else { return }
      data = Data(string.utf8)
    } else if let raw = message.value(forKey: "data") as? Data {
      guard raw.first == UInt8(ascii: "{"), raw.range(of: transcriptionMarkerData) != nil else {
        return
      }
      data = raw
    } else {
      return
    }

    guard
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let event = json["event"] as? String
    else { return }
    let payload = json["payload"] as? [String: Any] ?? [:]

    DispatchQueue.main.async {
      JazzTranscriptionTap.shared.handleSocketEvent(event, payload: payload)
    }
  }

  // MARK: - Events (main queue)

  private func handleSocketEvent(_ event: String, payload: [String: Any]) {
    switch event {
    case "transcription-message":
      guard
        let message = payload["message"] as? [String: Any],
        let text = Self.string(message["text"]), !text.isEmpty
      else { return }
      socketDelivers = true
      let senderId = Self.string(message["participantId"]) ?? ""
      let senderName = Self.string(message["participantName"]).flatMap { $0.isEmpty ? nil : $0 }
      deliver(Message(
        id: Self.string(message["id"]) ?? UUID().uuidString,
        text: text,
        timestamp: Self.milliseconds(message["createdAt"]),
        senderId: senderId,
        senderName: senderName ?? name(of: senderId)
      ))
    case "transcription-started":
      setIsOn(true)
    case "transcription-stopped":
      setIsOn(false)
    default:
      break
    }
  }

  private func handleAsrResult(_ data: [String: Any]) {
    guard !socketDelivers else { return }
    guard let text = Self.string(data["text"]), !text.isEmpty else { return }
    let senderId = Self.string(data["id"]) ?? ""
    deliver(Message(
      id: UUID().uuidString,
      text: text,
      timestamp: Self.milliseconds(data["timestamp"]),
      senderId: senderId,
      senderName: name(of: senderId)
    ))
  }

  private func deliver(_ message: Message) {
    // A phrase means transcription is on, even if its status was missed.
    setIsOn(true)
    sink?.transcriptionTap(didReceive: message)
  }

  private func handleAsrStatus(_ data: [String: Any]) {
    guard let isEnabled = Self.bool(data["isEnabled"]) else { return }
    setIsOn(isEnabled)
  }

  private func setIsOn(_ value: Bool) {
    guard value != isOn else { return }
    isOn = value
    sink?.transcriptionTap(didChangeIsOn: value)
  }

  private func rememberName(_ data: [String: Any], idKey: String, nameKey: String) {
    guard
      let id = Self.string(data[idKey]), !id.isEmpty,
      let name = Self.string(data[nameKey]), !name.isEmpty
    else { return }
    names[id] = name
  }

  /// Jitsi ids sometimes carry a `-suffix` (Jazz strips it for
  /// `participantUpdated`), so fall back to the part before the dash.
  private func name(of participantId: String) -> String {
    if let name = names[participantId] { return name }
    let base = Self.baseId(participantId)
    if let name = names[base] { return name }
    return names.first(where: { Self.baseId($0.key) == base })?.value ?? ""
  }

  // MARK: - Parsing

  private static func baseId(_ id: String) -> String {
    String(id.split(separator: "-", maxSplits: 1).first ?? Substring(id))
  }

  private static func string(_ value: Any?) -> String? {
    switch value {
    case let string as String: return string
    case let number as NSNumber: return number.stringValue
    default: return nil
    }
  }

  /// The header documents `"true"` strings; the JS side sends booleans.
  private static func bool(_ value: Any?) -> Bool? {
    switch value {
    case let number as NSNumber: return number.boolValue
    case let string as String: return (string as NSString).boolValue
    default: return nil
    }
  }

  /// Jazz forwards the server's timestamp as is. Normalise to milliseconds
  /// (seconds and microseconds are told apart by magnitude) and fall back to
  /// "now" when it is missing.
  private static func milliseconds(_ value: Any?) -> Double {
    let raw: Double?
    switch value {
    case let number as NSNumber: raw = number.doubleValue
    case let string as String: raw = Double(string)
    default: raw = nil
    }
    guard let raw, raw > 0 else { return Date().timeIntervalSince1970 * 1000 }
    if raw < 1e11 { return raw * 1000 }  // seconds
    if raw > 1e14 { return raw / 1000 }  // microseconds
    return raw
  }
}

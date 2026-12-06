//
//  JazzTranscription.swift
//  SberJazz
//
//  Transcription (ASR) of the Jazz meeting, forwarded to JS.
//
//  The iOS SDK has no public API for the transcript: its text only reaches
//  `JazzActiveConferenceState.messages`, which the SDK hands to a custom
//  meeting overlay — and that overlay replaces Jazz's own controls.
//
//  Underneath, though, the meeting runs in JazzCore's `JitsiMeetView`, which
//  passes every meeting event to its delegate through the public
//  `JitsiMeetViewDelegate` protocol (JazzCore/Headers/JitsiMeetViewDelegate.h):
//
//    asrResult:          {id: speaker's participant id, text, timestamp}
//    asrStatusUpdated:   {isEnabled}
//    participantJoined:  {participantId, name, role, isLocal?}
//    participantUpdated: {id, displayName, ...}
//    displayNameChanged: {id, displayName}
//    conferenceTerminated:
//
//  The delegate is an internal SDK class. We swap `-[JitsiMeetView
//  setDelegate:]`, and the first time the SDK sets a delegate of some class,
//  wrap those methods in that class: the SDK still gets every event first,
//  then the tap reads a copy. JitsiMeetView itself checks
//  `respondsToSelector:` and calls `performSelector:withObject:` (see
//  `-[ExternalAPI sendEvent:data:scope:]`), so wrapping is invisible to it.
//
//  Everything is looked up by name at run time — the app does not import
//  JazzCore, whose umbrella header drags in its own copy of React Native.
//  Checked with JazzSDK 25.3.1020; if a later SDK renames these, the tap
//  logs a warning and transcription events simply stop arriving.
//
//  Only meetings that run on JitsiMeetView are covered. Meetings on the SDK's
//  newer engine (JazzNext, a WebSocket-based stack) do not go through
//  JitsiMeetView and produce no transcription events here.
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

  private var installed = false
  private var hookedClasses: Set<ObjectIdentifier> = []
  private let lock = NSLock()

  private init() {}

  // MARK: - Installation

  /// Swaps `-[JitsiMeetView setDelegate:]`. Idempotent; call before the SDK
  /// opens a meeting (the module does it in its initializer).
  func install() {
    lock.lock()
    defer { lock.unlock() }
    guard !installed else { return }
    installed = true
    installDiagnostics()  // DEBUG JazzASR
    NSLog("JazzASR: install, JitsiMeetView = \(NSClassFromString("JitsiMeetView") != nil)")  // DEBUG JazzASR

    guard
      let viewClass = NSClassFromString("JitsiMeetView"),
      let method = class_getInstanceMethod(viewClass, Self.setDelegateSelector)
    else {
      NSLog("Jazz: JitsiMeetView.setDelegate: не найден — транскрибация в JS работать не будет")
      return
    }

    typealias Setter = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
    let selector = Self.setDelegateSelector
    let replacement: @convention(block) (AnyObject, AnyObject?) -> Void = { view, delegate in
      NSLog("JazzASR: JitsiMeetView.setDelegate: \(delegate.map { String(describing: type(of: $0)) } ?? "nil")")  // DEBUG JazzASR
      if let delegate {
        JazzTranscriptionTap.shared.hookDelegateClass(of: delegate)
      }
      original(view, selector, delegate)
    }
    method_setImplementation(method, imp_implementationWithBlock(replacement))
  }

  // MARK: - DEBUG JazzASR: диагностика, убрать после отладки

  /// Логирует имена всех событий Jitsi (JS JazzCore → native) и входящие
  /// сообщения WebSocket, где встречается "transcri" или "asr".
  private func installDiagnostics() {
    if let api = NSClassFromString("ExternalAPI"),
      let m = class_getInstanceMethod(api, NSSelectorFromString("sendEvent:data:scope:"))
    {
      typealias Send = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void
      let original = unsafeBitCast(method_getImplementation(m), to: Send.self)
      let sel = NSSelectorFromString("sendEvent:data:scope:")
      let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> Void = {
        api, name, data, scope in
        NSLog("JazzASR: jitsi событие \(name.map { "\($0)" } ?? "nil")")
        original(api, sel, name, data, scope)
      }
      method_setImplementation(m, imp_implementationWithBlock(block))
      NSLog("JazzASR: диагностика ExternalAPI установлена")
    } else {
      NSLog("JazzASR: ExternalAPI.sendEvent:data:scope: не найден")
    }

    let task = URLSession.shared.webSocketTask(with: URL(string: "wss://jazzasr.invalid")!)
    let taskClass: AnyClass = object_getClass(task)!
    let sel = NSSelectorFromString("receiveMessageWithCompletionHandler:")
    guard let m = class_getInstanceMethod(taskClass, sel) else {
      NSLog("JazzASR: \(NSStringFromClass(taskClass)).receiveMessage не найден")
      return
    }
    typealias Handler = @convention(block) (AnyObject?, NSError?) -> Void
    typealias Receive = @convention(c) (AnyObject, Selector, Handler) -> Void
    let original = unsafeBitCast(method_getImplementation(m), to: Receive.self)
    var count = 0
    let block: @convention(block) (AnyObject, @escaping Handler) -> Void = { task, handler in
      let wrapped: Handler = { message, error in
        if let message = message as? NSObject {
          count += 1
          let text = (message.value(forKey: "string") as? String)
            ?? (message.value(forKey: "data") as? Data).flatMap { String(data: $0, encoding: .utf8) }
            ?? ""
          let lower = text.lowercased()
          if count <= 3 || lower.contains("transcri") || lower.contains("asr") {
            NSLog("JazzASR: ws #\(count) \(text.prefix(1500))")
          }
        }
        handler(message, error)
      }
      original(task, sel, wrapped)
    }
    method_setImplementation(m, imp_implementationWithBlock(block))
    NSLog("JazzASR: диагностика WebSocket установлена на \(NSStringFromClass(taskClass))")
  }

  private static let setDelegateSelector = NSSelectorFromString("setDelegate:")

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
    NSLog("JazzASR: оборачиваю класс \(NSStringFromClass(cls))")  // DEBUG JazzASR

    wrap(cls, "asrResult:") { $0.handleAsrResult($1) }
    wrap(cls, "asrStatusUpdated:") { $0.handleAsrStatus($1) }
    wrap(cls, "participantJoined:") { $0.rememberName($1, idKey: "participantId", nameKey: "name") }
    wrap(cls, "participantUpdated:") { $0.rememberName($1, idKey: "id", nameKey: "displayName") }
    wrap(cls, "displayNameChanged:") { $0.rememberName($1, idKey: "id", nameKey: "displayName") }
    wrap(cls, "conferenceTerminated:") { tap, _ in tap.handleConferenceTerminated() }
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
    NSLog("JazzASR:   \(selectorName) есть в классе: \(existing != nil)")  // DEBUG JazzASR
    let original = existing.map { unsafeBitCast(method_getImplementation($0), to: Callback.self) }

    let replacement: @convention(block) (AnyObject, NSDictionary?) -> Void = { receiver, data in
      original?(receiver, selector, data)
      // Copy before hopping queues: the dictionary belongs to JazzCore.
      let payload = (data as? [String: Any]) ?? [:]
      NSLog("JazzASR: событие \(selectorName) \(payload)")  // DEBUG JazzASR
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

  // MARK: - Events (main queue)

  private func handleAsrResult(_ data: [String: Any]) {
    guard let text = Self.string(data["text"]), !text.isEmpty else { return }
    let senderId = Self.string(data["id"]) ?? ""
    let message = Message(
      id: UUID().uuidString,
      text: text,
      timestamp: Self.milliseconds(data["timestamp"]),
      senderId: senderId,
      senderName: name(of: senderId)
    )
    // A phrase means transcription is on, even if its status was missed.
    setIsOn(true)
    sink?.transcriptionTap(didReceive: message)
  }

  private func handleAsrStatus(_ data: [String: Any]) {
    guard let isEnabled = Self.bool(data["isEnabled"]) else { return }
    setIsOn(isEnabled)
  }

  private func handleConferenceTerminated() {
    names.removeAll()
    setIsOn(false)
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

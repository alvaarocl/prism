// SPDX-License-Identifier: GPL-2.0-or-later
import CoreAudio
import Foundation
import PrismCore

/// Keeps the default input on the right microphone. Event driven; never opens an audio stream,
/// so it needs no microphone permission. Everything runs on the queue given at creation.
public final class AudioService: @unchecked Sendable {
  private let queue: DispatchQueue
  private var settings: MacSettings
  private var lidClosed = false
  private var last: AudioState?
  /// macOS picks a microphone for a few seconds after devices change. Later changes are the user's.
  private var settlingUntil = Date.distantPast
  private var corrections: [Date] = []
  private var pending: DispatchWorkItem?
  public var changed: ((AudioState) -> Void)?

  public init(queue: DispatchQueue, settings: MacSettings) {
    self.queue = queue
    self.settings = settings
  }
  public func start(lidClosed: Bool) {
    self.lidClosed = lidClosed
    let watched = [
      kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
      kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyServiceRestarted,
    ]
    for selector in watched {
      var address = Self.address(selector)
      AudioObjectAddPropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject), &address, queue
      ) { [weak self] _, _ in
        if selector == kAudioHardwarePropertyServiceRestarted { self?.settle() }
        self?.schedule()
      }
    }
    settle()
    evaluate()
  }
  public func update(_ settings: MacSettings) {
    self.settings = settings
    settle()
    evaluate()
  }
  public func environmentChanged(lidClosed: Bool) {
    self.lidClosed = lidClosed
    settle()
    evaluate()
  }
  private func settle() {
    settlingUntil = Date().addingTimeInterval(5)
    for delay in [1.5, 4.5] {
      queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.evaluate() }
    }
  }
  /// One connection produces a burst of notifications; act once they pause.
  private func schedule() {
    pending?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.evaluate() }
    pending = work
    queue.asyncAfter(deadline: .now() + 0.25, execute: work)
  }
  private func evaluate() {
    let ids = Self.values(
      AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, AudioObjectID.self)
    var known: [String: AudioObjectID] = [:]
    let devices = ids.compactMap { id -> AudioDevice? in
      guard let device = Self.describe(id) else { return nil }
      known[device.uid] = id
      return device
    }
    func uid(_ selector: AudioObjectPropertySelector) -> String? {
      let id = Self.values(
        AudioObjectID(kAudioObjectSystemObject), selector, AudioObjectID.self
      ).first
      return known.first { $0.value == id }?.key
    }
    var state = AudioState(
      devices: devices, input: uid(kAudioHardwarePropertyDefaultInputDevice),
      output: uid(kAudioHardwarePropertyDefaultOutputDevice), lidClosed: lidClosed)
    if let last, Set(last.devices) != Set(state.devices) || last.output != state.output {
      settle()
    }
    let forced = Date() < settlingUntil || state.currentInput?.transport == .bluetooth
    if forced, let target = MicrophonePolicy.target(state, settings: settings),
      target != state.input, let id = known[target], mayCorrect(), Self.setDefaultInput(id)
    {
      state.input = target
    }
    if state != last {
      last = state
      changed?(state)
    }
  }
  /// If another program keeps changing the input too, back off instead of fighting it.
  private func mayCorrect() -> Bool {
    let now = Date()
    corrections.removeAll { now.timeIntervalSince($0) > 20 }
    guard corrections.count < 8 else {
      queue.asyncAfter(deadline: .now() + 30) { [weak self] in self?.evaluate() }
      return false
    }
    corrections.append(now)
    return true
  }

  private static func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }
  private static func values<T: FixedWidthInteger>(
    _ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ type: T.Type,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> [T] {
    var address = address(selector, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
      return []
    }
    var result = [T](repeating: 0, count: Int(size) / MemoryLayout<T>.stride)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else {
      return []
    }
    return Array(result.prefix(Int(size) / MemoryLayout<T>.stride))
  }
  private static func text(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String?
  {
    var address = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else {
      return nil
    }
    return value?.takeRetainedValue() as String?
  }
  private static func describe(_ id: AudioObjectID) -> AudioDevice? {
    guard let uid = text(id, kAudioDevicePropertyDeviceUID),
      values(id, kAudioDevicePropertyIsHidden, UInt32.self).first != 1
    else { return nil }
    func hasStreams(_ scope: AudioObjectPropertyScope) -> Bool {
      !values(id, kAudioDevicePropertyStreams, AudioObjectID.self, scope: scope).isEmpty
    }
    let transport: AudioTransport =
      switch values(id, kAudioDevicePropertyTransportType, UInt32.self).first {
      case kAudioDeviceTransportTypeBuiltIn: .builtIn
      case kAudioDeviceTransportTypeUSB: .usb
      case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
      case kAudioDeviceTransportTypeContinuityCaptureWired,
        kAudioDeviceTransportTypeContinuityCaptureWireless:
        .continuity
      case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: .virtual
      default: .other
      }
    return AudioDevice(
      uid: uid, name: text(id, kAudioObjectPropertyName) ?? uid,
      model: text(id, kAudioDevicePropertyModelUID) ?? "", transport: transport,
      hasInput: hasStreams(kAudioObjectPropertyScopeInput),
      hasOutput: hasStreams(kAudioObjectPropertyScopeOutput))
  }
  private static func setDefaultInput(_ id: AudioObjectID) -> Bool {
    var address = address(kAudioHardwarePropertyDefaultInputDevice)
    var id = id
    return AudioObjectSetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
      UInt32(MemoryLayout<AudioObjectID>.size), &id) == noErr
  }
}

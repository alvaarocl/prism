// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

public struct MacSettings: Codable, Equatable, Sendable {
  public var manageMicrophone = true
  /// Choice per output name. Names survive a USB port change; device UIDs may not.
  public var microphones: [String: MicrophoneChoice] = [:]
  public var fixedBacklight = true
  public var backlightLevel = 0.5
  public init() {}
}
public enum MicrophoneChoice: Codable, Hashable, Sendable {
  case automatic, mac, own
  case device(uid: String)
}
public enum AudioTransport: String, Codable, Sendable {
  case builtIn, usb, bluetooth, continuity, virtual, other
}
public struct AudioDevice: Codable, Hashable, Identifiable, Sendable {
  public var uid: String
  public var name: String
  public var model: String
  public var transport: AudioTransport
  public var hasInput: Bool
  public var hasOutput: Bool
  public var id: String { uid }
  public init(
    uid: String, name: String, model: String = "", transport: AudioTransport, hasInput: Bool,
    hasOutput: Bool
  ) {
    self.uid = uid
    self.name = name
    self.model = model
    self.transport = transport
    self.hasInput = hasInput
    self.hasOutput = hasOutput
  }
}
public struct AudioState: Codable, Equatable, Sendable {
  public var devices: [AudioDevice]
  public var input: String?
  public var output: String?
  public var lidClosed: Bool
  public init(devices: [AudioDevice], input: String?, output: String?, lidClosed: Bool = false) {
    self.devices = devices
    self.input = input
    self.output = output
    self.lidClosed = lidClosed
  }
  public var currentInput: AudioDevice? { devices.first { $0.uid == input && $0.hasInput } }
  public var currentOutput: AudioDevice? { devices.first { $0.uid == output && $0.hasOutput } }
  /// The Mac's own microphone, which hardware disconnects while the lid is closed.
  public var macMicrophone: AudioDevice? {
    guard !lidClosed else { return nil }
    return devices.first { $0.uid == "BuiltInMicrophoneDevice" && $0.hasInput }
      ?? devices.first { $0.transport == .builtIn && $0.hasInput }
  }
  /// The microphone belonging to an output. macOS may publish a headset as one or two devices.
  public func ownMicrophone(of output: AudioDevice) -> AudioDevice? {
    if output.hasInput { return output }
    return devices.first {
      $0.hasInput && $0.transport == output.transport && $0.transport != .builtIn
        && ($0.name == output.name || (!output.model.isEmpty && $0.model == output.model))
    }
  }
}
public enum MicrophonePolicy {
  /// UID that should be the default input, or nil to leave the current one alone.
  public static func target(_ state: AudioState, settings: MacSettings) -> String? {
    guard settings.manageMicrophone, let output = state.currentOutput else { return nil }
    let mac = state.macMicrophone?.uid
    switch settings.microphones[output.name] ?? .automatic {
    case .mac: return mac
    case .own: return state.ownMicrophone(of: output)?.uid ?? mac
    case .device(let uid):
      if state.devices.contains(where: { $0.uid == uid && $0.hasInput }) { return uid }
    case .automatic: break
    }
    let input = state.currentInput
    // A virtual microphone (noise removal, routing) is always a deliberate choice.
    if input?.transport == .virtual { return nil }
    // Opening a Bluetooth microphone drops the headset to call quality, so never pick one.
    if output.transport == .bluetooth || output.name.localizedCaseInsensitiveContains("airpods") {
      return mac
    }
    if output.transport == .usb, let own = state.ownMicrophone(of: output) { return own.uid }
    // Speakers, displays and virtual outputs: keep a wired or standalone USB microphone.
    if let input {
      if input.transport == .builtIn { return nil }
      if input.transport == .usb,
        !state.devices.contains(where: {
          $0.hasOutput && state.ownMicrophone(of: $0)?.uid == input.uid
        })
      {
        return nil
      }
      if output.transport == .virtual, input.transport != .bluetooth { return nil }
    }
    return mac
  }
}

// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import ObjectiveC
import PrismCore

/// Holds the built-in keyboard at a fixed level. With macOS's automatic adjustment on, a bright
/// room forces the backlight to zero and ignores any requested level, so it must be off.
/// CoreBrightness is private: every selector is checked, and the feature is reported as
/// unavailable if Apple changes it. Everything runs on the queue given at creation.
public final class KeyboardBacklight: @unchecked Sendable {
  private typealias Notify = @convention(block) (NSString?, NSObject?) -> Void
  private let queue: DispatchQueue
  private var settings: MacSettings
  private var lidClosed = false
  private var client: NSObject?
  private var keyboard: UInt64 = 0
  /// Changes this soon after ours, or after a wake or reconnection, are not the user's.
  private var settlingUntil = Date.distantPast
  private var autoCorrections: [Date] = []
  /// Called when the user picks a level with the brightness keys.
  public var levelChosen: ((Double) -> Void)?

  public init(queue: DispatchQueue, settings: MacSettings) {
    self.queue = queue
    self.settings = settings
  }
  public func start(lidClosed: Bool) -> Bool {
    self.lidClosed = lidClosed
    guard connect() else { return false }
    enforce()
    return true
  }
  public func update(_ settings: MacSettings) {
    let wasFixed = self.settings.fixedBacklight
    self.settings = settings
    if settings.fixedBacklight {
      enforce()
    } else if wasFixed {
      setAutomatic(true)
    }
  }
  public func enforce(lidClosed: Bool? = nil) {
    if let lidClosed { self.lidClosed = lidClosed }
    guard settings.fixedBacklight, client != nil else { return }
    settlingUntil = Date().addingTimeInterval(4)
    apply()
    // macOS can adjust the light again shortly after a wake or a keyboard change.
    for delay in [1.0, 3.0] {
      queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.apply() }
    }
  }
  private func apply() {
    guard settings.fixedBacklight, !lidClosed else { return }
    if isAutomatic { setAutomatic(false) }
    if abs(level - settings.backlightLevel) > 0.01 { setLevel(settings.backlightLevel) }
  }
  private func received(_ key: String, _ value: Double) {
    guard settings.fixedBacklight, !lidClosed else { return }
    switch key {
    case "KeyboardBacklightABEnabled" where value != 0:
      let now = Date()
      autoCorrections.removeAll { now.timeIntervalSince($0) > 20 }
      guard autoCorrections.count < 5 else { return }
      autoCorrections.append(now)
      enforce()
    case "KeyboardBacklightBrightness" where Date() >= settlingUntil && !isAutomatic:
      // Zero is respected for now but not stored: macOS also reports it when it turns the light
      // off by itself. A permanent zero is chosen in Prism.
      guard value > 0.01, abs(value - settings.backlightLevel) > 0.01 else { return }
      settings.backlightLevel = value
      levelChosen?(value)
    default: break
    }
  }

  // MARK: CoreBrightness

  private func connect() -> Bool {
    let path = "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
    guard dlopen(path, RTLD_NOW) != nil,
      let type = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type
    else { return false }
    let object = type.init()
    let needed = [
      "copyKeyboardBacklightIDs", "isKeyboardBuiltIn:", "brightnessForKeyboard:",
      "setBrightness:forKeyboard:", "isAutoBrightnessEnabledForKeyboard:",
      "enableAutoBrightness:forKeyboard:", "registerNotificationForKeys:keyboardID:block:",
    ]
    guard needed.allSatisfy({ object.responds(to: NSSelectorFromString($0)) }),
      let ids = object.perform(NSSelectorFromString("copyKeyboardBacklightIDs"))?
        .takeRetainedValue() as? [NSNumber]
    else { return false }
    client = object
    typealias Get = @convention(c) (AnyObject, Selector, UInt64) -> Bool
    let builtIn = function("isKeyboardBuiltIn:", Get.self)
    guard let id = ids.first(where: { builtIn.0(object, builtIn.1, $0.uint64Value) }) else {
      client = nil
      return false
    }
    keyboard = id.uint64Value
    let block: Notify = { [weak self] key, value in
      guard let self, let key = key as String?, let value = (value as? NSNumber)?.doubleValue
      else { return }
      self.queue.async { self.received(key, value) }
    }
    typealias Register = @convention(c) (AnyObject, Selector, NSArray, UInt64, Notify) -> Void
    let register = function("registerNotificationForKeys:keyboardID:block:", Register.self)
    register.0(
      object, register.1, ["KeyboardBacklightBrightness", "KeyboardBacklightABEnabled"], keyboard,
      block)
    return true
  }
  private func function<F>(_ name: String, _ type: F.Type) -> (F, Selector) {
    let selector = NSSelectorFromString(name)
    return (unsafeBitCast(client!.method(for: selector), to: type), selector)
  }
  private var level: Double {
    typealias Get = @convention(c) (AnyObject, Selector, UInt64) -> Float
    let f = function("brightnessForKeyboard:", Get.self)
    return Double(f.0(client!, f.1, keyboard))
  }
  private var isAutomatic: Bool {
    typealias Get = @convention(c) (AnyObject, Selector, UInt64) -> Bool
    let f = function("isAutoBrightnessEnabledForKeyboard:", Get.self)
    return f.0(client!, f.1, keyboard)
  }
  private func setLevel(_ value: Double) {
    typealias Set = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
    let f = function("setBrightness:forKeyboard:", Set.self)
    _ = f.0(client!, f.1, Float(min(1, max(0, value.isFinite ? value : 0.5))), keyboard)
  }
  private func setAutomatic(_ on: Bool) {
    guard client != nil else { return }
    typealias Set = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Bool
    let f = function("enableAutoBrightness:forKeyboard:", Set.self)
    _ = f.0(client!, f.1, on, keyboard)
  }
}

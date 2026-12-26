import Darwin
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import IOKit
import IOKit.pwr_mgt
import PrismCore
import PrismHardware

final class Runtime: @unchecked Sendable {
  let queue = DispatchQueue(label: "com.alvaarocl.prism.agent", qos: .utility)
  let hardware = HIDService()
  var status = AgentStatus(pid: getpid())
  var observer: DispatchSourceFileSystemObject?
  var lastRequest: UUID?
  var restored = Set<String>()
  var retrying = Set<String>()
  let audio: AudioService
  let backlight: KeyboardBacklight
  var mac: MacSettings
  var rootPort: io_connect_t = 0
  var powerPort: IONotificationPortRef?
  var notifier: io_object_t = 0
  var lidNotifier: io_object_t = 0
  init() throws {
    try AgentFiles.prepare()
    mac = AgentFiles.read(MacSettings.self, from: "mac.json") ?? MacSettings()
    audio = AudioService(queue: queue, settings: mac)
    backlight = KeyboardBacklight(queue: queue, settings: mac)
    status.mac = mac
    status.applied = AgentFiles.read([String: Lighting].self, from: "applied.json") ?? [:]
    status.polling = AgentFiles.read([String: Int].self, from: "polling.json") ?? [:]
    lastRequest = AgentFiles.read(AgentRequest.self, from: "request.json")?.id
    let fd = open(AgentFiles.directory.path, O_EVTONLY)
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .rename], queue: queue)
    source.setEventHandler { [weak self] in self?.command() }
    source.setCancelHandler { close(fd) }
    observer = source
    source.resume()
    hardware.changed = { [weak self] devices in
      guard let self else { return }
      self.queue.async {
        self.status.devices = devices
        self.restored.formIntersection(Set(devices.map(\.id)))
        self.publish()
        for device in devices { self.restore(device) }
        // Attaching or removing a keyboard is when macOS re-evaluates its own backlight.
        self.backlight.enforce()
      }
    }
    hardware.failed = { [weak self] error in
      guard let self else { return }
      self.queue.async {
        self.status.error = error
        self.publish()
        // The keepalive stopped. Usually an unplug; otherwise bring the colour back.
        self.queue.asyncAfter(deadline: .now() + 1) {
          let keyboards = self.status.devices.filter { $0.driver == .hyperX }
          if keyboards.isEmpty {
            self.status.error = nil
            self.publish()
          }
          for device in keyboards {
            self.restored.remove(device.id)
            self.restore(device)
          }
        }
      }
    }
    audio.changed = { [weak self] state in
      self?.status.audio = state
      self?.publish()
    }
    backlight.levelChosen = { [weak self] level in
      guard let self else { return }
      self.mac.backlightLevel = level
      self.saveMac()
      self.publish()
    }
    queue.async { [self] in
      let closed = lidClosed()
      audio.start(lidClosed: closed)
      status.backlightAvailable = backlight.start(lidClosed: closed)
      publish()
    }
    hardware.start()
  }
  /// Interfaces of one keyboard appear one by one, so the first attempts after plugging it in may fail.
  func restore(_ device: Peripheral, attempt: Int = 0) {
    guard device.driver == .hyperX, !restored.contains(device.id),
      attempt > 0 || !retrying.contains(device.id),
      status.devices.contains(where: { $0.id == device.id }),
      let light = status.applied[device.identifier]
    else {
      if attempt > 0 { retrying.remove(device.id) }
      return
    }
    retrying.insert(device.id)
    hardware.apply(device, lighting: light) { [self] error in
      queue.async {
        let delays: [Double] = [0.5, 1, 2, 4, 8, 15, 30]
        if error == nil {
          self.restored.insert(device.id)
          self.retrying.remove(device.id)
        } else if attempt < delays.count {
          self.queue.asyncAfter(deadline: .now() + delays[attempt]) {
            self.restore(device, attempt: attempt + 1)
          }
          return
        } else {
          self.retrying.remove(device.id)
        }
        self.status.error = error
        self.publish()
      }
    }
  }
  func saveMac() {
    status.mac = mac
    try? AgentFiles.write(mac, to: "mac.json")
  }
  func lidClosed() -> Bool {
    let root = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return false }
    defer { IOObjectRelease(root) }
    return IORegistryEntryCreateCFProperty(
      root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
      as? Bool ?? false
  }
  func macConditionsChanged() {
    let closed = lidClosed()
    audio.environmentChanged(lidClosed: closed)
    backlight.enforce(lidClosed: closed)
  }
  func publish() { try? AgentFiles.write(status, to: "status.json") }
  func command() {
    guard let request = AgentFiles.read(AgentRequest.self, from: "request.json"),
      request.id != lastRequest
    else { return }
    lastRequest = request.id
    if let settings = request.mac {
      mac = settings
      saveMac()
      audio.update(settings)
      backlight.update(settings)
      status.completedRequest = request.id
      status.error = nil
      publish()
      return
    }
    guard let device = status.devices.first(where: { $0.id == request.deviceID }) else {
      status.completedRequest = request.id
      status.error = "Dispositivo desconectado."
      publish()
      return
    }
    hardware.apply(device, lighting: request.lighting, polling: request.polling) { [self] error in
      queue.async {
        if error == nil, let light = request.lighting {
          self.status.applied[device.identifier] = light
          if device.driver == .hyperX { self.restored.insert(device.id) }
          try? AgentFiles.write(self.status.applied, to: "applied.json")
        }
        if error == nil, let rate = request.polling {
          self.status.polling?[device.identifier] = rate
          try? AgentFiles.write(self.status.polling ?? [:], to: "polling.json")
        }
        self.status.completedRequest = request.id
        self.status.error = error
        self.publish()
      }
    }
  }
  func power(_ type: UInt32, _ argument: UnsafeMutableRawPointer?) {
    // IOMessage.h iokit_common_msg values; these C macros do not import into Swift.
    switch type {
    case 0xe000_0270: IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    case 0xe000_0280:
      hardware.suspend()
      IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    case 0xe000_0300:
      queue.async {
        self.restored.removeAll()
        self.hardware.refresh()
        self.macConditionsChanged()
      }
    default: break
    }
  }
  func registerPower() {
    rootPort = IORegisterForSystemPower(
      Unmanaged.passUnretained(self).toOpaque(), &powerPort,
      { context, _, type, argument in
        guard let context else { return }
        Unmanaged<Runtime>.fromOpaque(context).takeUnretainedValue().power(type, argument)
      }, &notifier)
    if let powerPort,
      let source = IONotificationPortGetRunLoopSource(powerPort)?.takeUnretainedValue()
    {
      CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }
    let root = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return }
    IOServiceAddInterestNotification(
      powerPort, root, kIOGeneralInterest,
      { context, _, type, _ in
        // kIOPMMessageClamshellStateChange, IOPM.h
        guard type == 0xe003_4100, let context else { return }
        let runtime = Unmanaged<Runtime>.fromOpaque(context).takeUnretainedValue()
        runtime.queue.async { runtime.macConditionsChanged() }
      }, Unmanaged.passUnretained(self).toOpaque(), &lidNotifier)
    IOObjectRelease(root)
  }
}
try AgentFiles.prepare()
let lockFD = open(
  AgentFiles.directory.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR, 0o600)
guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { exit(0) }
let runtime = try Runtime()
runtime.registerPower()
CFRunLoopRun()

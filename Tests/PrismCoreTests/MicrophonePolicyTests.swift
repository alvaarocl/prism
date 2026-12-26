import Foundation
import Testing
@testable import PrismCore

private let mac = AudioDevice(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transport: .builtIn, hasInput: true, hasOutput: false)
private let speakers = AudioDevice(uid: "speakers", name: "MacBook Pro Speakers", transport: .builtIn, hasInput: false, hasOutput: true)
private let podsOut = AudioDevice(uid: "AA:output", name: "AirPods Max", transport: .bluetooth, hasInput: false, hasOutput: true)
private let podsIn = AudioDevice(uid: "AA:input", name: "AirPods Max", transport: .bluetooth, hasInput: true, hasOutput: false)
private let razer = AudioDevice(uid: "razer", name: "Razer BlackShark V2 HS 2.4", transport: .usb, hasInput: true, hasOutput: true)
private let phone = AudioDevice(uid: "phone", name: "iPhone Microphone", transport: .continuity, hasInput: true, hasOutput: false)
private let studio = AudioDevice(uid: "studio", name: "USB Mic", transport: .usb, hasInput: true, hasOutput: false)
private let virtualMic = AudioDevice(uid: "virtual", name: "Noise removal", transport: .virtual, hasInput: true, hasOutput: false)
private let all = [mac, speakers, podsOut, podsIn, razer, phone, studio, virtualMic]

private func target(_ input: AudioDevice, _ output: AudioDevice, choice: MicrophoneChoice? = nil, devices: [AudioDevice] = all, lid: Bool = false) -> String? {
    var settings = MacSettings()
    settings.microphones[output.name] = choice
    return MicrophonePolicy.target(AudioState(devices: devices, input: input.uid, output: output.uid, lidClosed: lid), settings: settings)
}

@Test func airPodsUseTheMacMicrophone() {
    #expect(target(podsIn, podsOut) == mac.uid)
    #expect(target(razer, podsOut) == mac.uid)
    // macOS may switch the input before the output.
    #expect(target(podsIn, speakers) == mac.uid)
}
@Test func usbHeadsetUsesItsOwnMicrophone() {
    #expect(target(mac, razer) == razer.uid)
    #expect(target(podsIn, razer) == razer.uid)
    let out = AudioDevice(uid: "o", name: "Headset", model: "m", transport: .usb, hasInput: false, hasOutput: true)
    let mic = AudioDevice(uid: "i", name: "Headset mic", model: "m", transport: .usb, hasInput: true, hasOutput: false)
    #expect(target(mac, out, devices: [mac, out, mic]) == mic.uid)
}
@Test func speakersDropHeadsetAndPhoneMicrophonesButKeepDeliberateOnes() {
    #expect(target(razer, speakers) == mac.uid)
    #expect(target(phone, speakers) == mac.uid)
    #expect(target(studio, speakers) == nil)
    #expect(target(mac, speakers) == nil)
    #expect(target(virtualMic, podsOut) == nil)
}
@Test func explicitChoicesWinAndMissingDevicesFallBack() {
    #expect(target(mac, podsOut, choice: .own) == podsIn.uid)
    #expect(target(razer, razer, choice: .mac) == mac.uid)
    #expect(target(mac, podsOut, choice: .device(uid: studio.uid)) == studio.uid)
    #expect(target(podsIn, podsOut, choice: .device(uid: "gone")) == mac.uid)
}
@Test func closedLidNeverSelectsTheDisconnectedMacMicrophone() {
    #expect(target(podsIn, podsOut, lid: true) == nil)
    #expect(target(mac, razer, lid: true) == razer.uid)
}
@Test func disabledManagementLeavesInputAlone() {
    var settings = MacSettings()
    settings.manageMicrophone = false
    #expect(MicrophonePolicy.target(AudioState(devices: all, input: podsIn.uid, output: podsOut.uid), settings: settings) == nil)
}
@Test func statusFromOlderAgentStillDecodes() throws {
    let old = #"{"pid":1,"devices":[],"applied":{},"polling":{}}"#
    let status = try JSONDecoder().decode(AgentStatus.self, from: Data(old.utf8))
    #expect(status.mac == nil && status.audio == nil)
}

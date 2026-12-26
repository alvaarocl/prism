// SPDX-License-Identifier: GPL-2.0-or-later
import PrismCore
import SwiftUI

enum MacPage: String, CaseIterable, Identifiable {
  case microphone = "mac.microphone"
  case keyboard = "mac.keyboard"
  var id: String { rawValue }
  var title: String { self == .microphone ? "Micrófono" : "Teclado del Mac" }
  var detail: String { self == .microphone ? "Según los cascos" : "Retroiluminación" }
  var symbol: String { self == .microphone ? "mic" : "laptopcomputer" }
}
struct MacWorkspace: View {
  let store: DeviceStore
  let page: MacPage
  var body: some View {
    VStack(alignment: .leading, spacing: 24) {
      switch page {
      case .microphone: microphone
      case .keyboard: keyboard
      }
    }
  }
  private var manage: Binding<Bool> {
    Binding(
      get: { store.mac.manageMicrophone },
      set: { on in store.updateMac { $0.manageMicrophone = on } })
  }
  private func choice(_ output: String) -> Binding<MicrophoneChoice> {
    Binding(
      get: { store.mac.microphones[output] ?? .automatic },
      set: { value in
        store.updateMac { $0.microphones[output] = value == .automatic ? nil : value }
      })
  }
  /// Connected outputs, plus the ones that already have a saved choice.
  private var outputs: [String] {
    let connected = store.audio?.devices.filter(\.hasOutput).map(\.name) ?? []
    return Set(connected).union(store.mac.microphones.keys).sorted()
  }
  @ViewBuilder private var microphone: some View {
    card("Micrófono automático") {
      Toggle("Elegir el micrófono según los cascos", isOn: manage).toggleStyle(.switch)
      Divider()
      LabeledContent("Salida actual", value: store.audio?.currentOutput?.name ?? "—")
      LabeledContent("Micrófono actual", value: store.audio?.currentInput?.name ?? "—")
      Text(
        "En Automático, los cascos Bluetooth usan el micrófono del Mac para no perder calidad de sonido, y los cascos USB usan el suyo. Con la tapa cerrada, el micrófono del Mac no funciona y Prism no lo selecciona."
      ).font(.caption).foregroundStyle(.secondary)
    }
    card("Con cada salida de audio") {
      ForEach(outputs, id: \.self) { output in
        Picker(output, selection: choice(output)) {
          Text("Automático").tag(MicrophoneChoice.automatic)
          Text("Micrófono del Mac").tag(MicrophoneChoice.mac)
          Text("El de estos cascos").tag(MicrophoneChoice.own)
          ForEach(extraInputs(for: output)) { device in
            Text(device.name).tag(MicrophoneChoice.device(uid: device.uid))
          }
          if case .device(let uid) = store.mac.microphones[output],
            !extraInputs(for: output).contains(where: { $0.uid == uid })
          {
            Text("Micrófono desconectado").tag(MicrophoneChoice.device(uid: uid))
          }
        }
      }
    }.disabled(!store.mac.manageMicrophone)
  }
  private func extraInputs(for output: String) -> [AudioDevice] {
    store.audio?.devices.filter {
      $0.hasInput && $0.transport != .builtIn && $0.name != output
    } ?? []
  }
  @ViewBuilder private var keyboard: some View {
    if store.backlightAvailable {
      card("Retroiluminación") {
        Toggle(
          "Mantener siempre el mismo brillo",
          isOn: Binding(
            get: { store.mac.fixedBacklight },
            set: { on in store.updateMac { $0.fixedBacklight = on } })
        ).toggleStyle(.switch)
        Divider()
        HStack {
          Text("Brillo")
          Slider(
            value: Binding(
              get: { store.mac.backlightLevel },
              set: { value in store.updateMac { $0.backlightLevel = value } }), in: 0...1
          ).accessibilityLabel("Brillo del teclado del Mac")
          Text("\(Int((store.mac.backlightLevel * 100).rounded())) %")
            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).frame(width: 45)
        }.disabled(!store.mac.fixedBacklight)
        Text(
          "Prism desactiva el ajuste automático de macOS, que apaga el teclado cuando hay mucha luz, y recupera este brillo al despertar y al conectar o quitar teclados. Si lo cambias con las teclas de brillo, Prism recuerda el nuevo valor."
        ).font(.caption).foregroundStyle(.secondary)
      }
    } else {
      ContentUnavailableView(
        "Retroiluminación no disponible", systemImage: "lightbulb.slash",
        description: Text("Prism no puede controlar la luz del teclado de este Mac."))
    }
  }
  private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: 18) {
      Text(title).font(.headline)
      content()
    }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
      .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 14))
      .overlay(
        RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.07), lineWidth: 0.5))
  }
}

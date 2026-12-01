//
//  HeadphonesModel.swift
//  Observable view model wrapping the Obj-C++ HeadphonesBridge for SwiftUI.
//

import Foundation
import Combine

private let lastAmbientModeKey = "LastAmbientMode"

private let keepSpeakToChatOffKey = "KeepSpeakToChatOffOnConnect"

struct PairedDeviceInfo: Identifiable, Equatable {
    let name: String
    let address: String
    let slot: Int              // 0 = paired only, 1/2 = connected
    let classOfDevice: Int     // -1 if not reported
    let playback: Bool
    let isThisMac: Bool

    var id: String { address }
    var connected: Bool { slot != 0 }
}

final class HeadphonesModel: ObservableObject {
    // One connection per app: the window and the menu-bar item drive the same model.
    static let shared = HeadphonesModel()

    private let bridge = HeadphonesBridge()

    @Published var connected = false
    @Published var connecting = false
    @Published var deviceName = ""
    @Published var supportsVpt = false
    @Published var maxAmbientLevel = 20

    @Published var mode: SHCAmbientMode = SHCAmbientMode(rawValue: UserDefaults.standard.integer(forKey: lastAmbientModeKey)) ?? .off
    private var confirmedMode: SHCAmbientMode = SHCAmbientMode(rawValue: UserDefaults.standard.integer(forKey: lastAmbientModeKey)) ?? .off
    @Published var ambientLevel = 10
    @Published var focusOnVoice = false
    @Published var focusOnVoiceAvailable = false

    @Published var batteryLevel = -1
    @Published var batteryCharging = false
    @Published var hasDualBattery = false
    @Published var batteryLeft = -1
    @Published var batteryRight = -1
    @Published var batteryCase = -1
    @Published var batteryLeftCharging = false
    @Published var batteryRightCharging = false
    @Published var batteryCaseCharging = false
    @Published var eqPreset = 0
    @Published var supportsEqualizer = false
    @Published var eqBands = [0, 0, 0, 0, 0]
    @Published var tenBandEqualizer = false
    @Published var clearBass = 0
    @Published var supportsDsee = false
    @Published var dsee = false

    @Published var hasAutoPowerOff = false
    @Published var autoPowerOff = 0
    @Published var firmware = ""
    @Published var codec = ""
    @Published var hasSpeakToChat = false
    @Published var speakToChat = false
    // Force Speak-to-Chat off each time we connect (it pauses audio whenever it hears
    // speech, which is hostile to dictation). Flipping this takes effect next connect.
    @Published var keepSpeakToChatOff = UserDefaults.standard.object(forKey: keepSpeakToChatOffKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepSpeakToChatOff, forKey: keepSpeakToChatOffKey) }
    }
    @Published var hasAdaptiveVolume = false
    @Published var adaptiveVolume = false
    @Published var deviceMac = ""
    @Published var protocolVersion = ""

    @Published var hasPairedDevices = false
    @Published var pairedDevices: [PairedDeviceInfo] = []
    @Published var hasPlaybackPinState = false
    @Published var playbackPinned = false
    // Multipoint ("Connect to 2 devices"). Device-persistent - no app-enforced default; the
    // toggle just mirrors the on-device state.
    @Published var hasMultipointSetting = false
    @Published var multipointEnabled = false
    @Published var multipointDiagnostics = ""
    @Published var refreshingMultipoint = false
    @Published var multipointBusy = false

    // True from connect until the first multipoint read has finished. Those reads run after the
    // capability probes, so on a v2 headset this can take several seconds.
    var multipointLoading: Bool {
        connected && protocolVersion == "v2" && multipointDiagnostics.isEmpty
    }

    @Published var errorMessage: String?

    private var pollTimer: Timer?
    private var dynamicTimer: Timer?
    private var dynamicRefreshInFlight = false
    private var autoConnectTimer: Timer?
    private var automaticConnectionPaused = false
    private var pendingAutomaticConnection = false
    private var pendingAutomaticAddress: String?

    // Slider-drag coalescing (mirrors the ImGui in-flight gate in CrossPlatformGUI).
    // While an exchange is in flight, only the latest value is remembered; when the
    // exchange completes, at most one more send fires with that latest value. All
    // state is main-thread-confined (bridge completions arrive on the main queue).
    private var pushInFlight = false
    private var pendingPush: (mode: SHCAmbientMode, level: Int, focusVoice: Bool)?
    private var eqInFlight = false
    private var pendingEq: (bass: Int, bands: [Int])?

    // Armed on each successful connect; consumed once Speak-to-Chat capability is
    // confirmed, so the off-on-connect enforcement fires at most once per connection.
    private var s2cAutoDisablePending = false

    func connect() {
        automaticConnectionPaused = false
        connect(automatically: false)
    }

    func startAutomaticConnection() {
        guard autoConnectTimer == nil else { return }
        bridge.deviceConnectedHandler = { [weak self] address in
            guard let self = self, !self.automaticConnectionPaused else { return }
            if self.connecting {
                if HeadphonesBridge.extendedDiagnosticsEnabled() { NSLog("SonyBridge: automatic retry queued: Bluetooth notification during connection") }
                self.pendingAutomaticConnection = true
                self.pendingAutomaticAddress = address
            } else {
                self.connect(automatically: true, address: address)
            }
        }
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if !self.connected && !self.connecting && !self.automaticConnectionPaused && HeadphonesBridge.extendedDiagnosticsEnabled() {
                NSLog("SonyBridge: automatic retry: 10-second connection timer fired")
            }
            self.connect(automatically: true)
        }
        RunLoop.main.add(timer, forMode: .common)
        autoConnectTimer = timer
        connect(automatically: true)
    }

    private func connect(automatically: Bool, address: String? = nil) {
        guard !connecting && !connected && (!automatically || !automaticConnectionPaused) else { return }
        connecting = true
        errorMessage = nil
        DispatchQueue.main.async {
            let completion: (Bool, String?) -> Void = { ok, error in
                self.connecting = false
                if ok {
                    self.pendingAutomaticConnection = false
                    self.pendingAutomaticAddress = nil
                    self.s2cAutoDisablePending = true
                    self.syncFromBridge()
                    self.syncBatteryFromBridge()
                    self.startWatchingConnection()
                    self.refreshStatus()
                    self.startDynamicPolling()
                } else if !automatically, let error = error {
                    self.errorMessage = error
                }
                if !ok && self.pendingAutomaticConnection {
                    if HeadphonesBridge.extendedDiagnosticsEnabled() { NSLog("SonyBridge: automatic retry starting immediately: queued Bluetooth notification after failed attempt") }
                    self.pendingAutomaticConnection = false
                    let address = self.pendingAutomaticAddress
                    self.pendingAutomaticAddress = nil
                    self.connect(automatically: true, address: address)
                }
            }
            if automatically, let address = address {
                self.bridge.autoConnect(toAddress: address, completion: completion)
            } else if automatically {
                self.bridge.autoConnect(completion: completion)
            } else {
                self.bridge.scanAndConnect(completion: completion)
            }
        }
    }

    func refreshStatus() {
        bridge.refreshStatus { ambientRead in
            if ambientRead && !self.pushInFlight { self.syncAmbientFromBridge() }
            self.syncBatteryFromBridge()
            self.eqPreset = self.bridge.eqPreset
            self.supportsEqualizer = self.bridge.supportsEqualizer
            self.clearBass = self.bridge.clearBass
            self.supportsDsee = self.bridge.supportsDsee
            self.dsee = self.bridge.dsee
            self.tenBandEqualizer = self.bridge.tenBandEqualizer
            self.eqBands = self.readEqBands()
            self.hasAutoPowerOff = self.bridge.hasAutoPowerOff
            self.autoPowerOff = self.bridge.autoPowerOff
            self.firmware = self.bridge.firmware ?? ""
            self.codec = self.bridge.codec ?? ""
            self.hasSpeakToChat = self.bridge.hasSpeakToChat
            self.speakToChat = self.bridge.speakToChat
            self.hasAdaptiveVolume = self.bridge.hasAdaptiveVolume
            self.adaptiveVolume = self.bridge.adaptiveVolume
            self.syncMultipointFromBridge()
            // Speak-to-Chat capability is only confirmed by the probeCapabilities pass
            // (the second completion), so this stays armed until then and fires at most
            // once per connect. The device stays untouched unless it reports S2C on.
            if self.s2cAutoDisablePending && self.hasSpeakToChat {
                self.s2cAutoDisablePending = false
                if self.keepSpeakToChatOff && self.speakToChat {
                    self.setSpeakToChat(false)
                }
            }
        }
    }

    func refreshMultipoint() {
        refreshingMultipoint = true
        bridge.refreshMultipoint {
            self.refreshingMultipoint = false
            self.syncMultipointFromBridge()
        }
    }

    func switchPlayback(to device: PairedDeviceInfo, fix: Bool) {
        multipointBusy = true
        errorMessage = nil
        bridge.switchPlayback(toAddress: device.address, fix: fix) { ok, error in
            self.multipointBusy = false
            if !ok, let error = error { self.errorMessage = error }
            self.syncMultipointFromBridge()
        }
    }

    func setPlaybackPinned(_ pinned: Bool) {
        multipointBusy = true
        errorMessage = nil
        bridge.setPlaybackPinned(pinned) { ok, error in
            self.multipointBusy = false
            if !ok, let error = error { self.errorMessage = error }
            self.syncMultipointFromBridge()
        }
    }

    private func syncMultipointFromBridge() {
        hasPairedDevices = bridge.hasPairedDevices
        pairedDevices = bridge.pairedDevices.map {
            PairedDeviceInfo(name: $0.name, address: $0.address, slot: $0.slot,
                             classOfDevice: $0.classOfDevice, playback: $0.playback, isThisMac: $0.isThisMac)
        }
        hasPlaybackPinState = bridge.hasPlaybackPinState
        playbackPinned = bridge.playbackPinned
        hasMultipointSetting = bridge.hasMultipointSetting
        multipointEnabled = bridge.multipointEnabled
        multipointDiagnostics = bridge.multipointDiagnostics
    }

    private func readEqBands() -> [Int] {
        (0..<bridge.equalizerBandCount).map { bridge.equalizerBand(at: $0) }
    }

    private func syncBatteryFromBridge() {
        assignIfChanged(\.batteryLevel, bridge.batteryLevel)
        assignIfChanged(\.batteryCharging, bridge.batteryCharging)
        assignIfChanged(\.hasDualBattery, bridge.hasDualBattery)
        assignIfChanged(\.batteryLeft, bridge.batteryLeft)
        assignIfChanged(\.batteryRight, bridge.batteryRight)
        assignIfChanged(\.batteryCase, bridge.batteryCase)
        assignIfChanged(\.batteryLeftCharging, bridge.batteryLeftCharging)
        assignIfChanged(\.batteryRightCharging, bridge.batteryRightCharging)
        assignIfChanged(\.batteryCaseCharging, bridge.batteryCaseCharging)
    }

    func setAutoPowerOff(_ index: Int) {
        autoPowerOff = index
        errorMessage = nil
        bridge.setAutoPowerOff(index) { ok, error in if !ok, let e = error { self.errorMessage = e } }
    }

    func setSpeakToChat(_ on: Bool) {
        speakToChat = on
        errorMessage = nil
        bridge.setSpeakToChat(on) { ok, error in if !ok, let e = error { self.errorMessage = e } }
    }

    func setAdaptiveVolume(_ on: Bool) {
        adaptiveVolume = on
        errorMessage = nil
        bridge.setAdaptiveVolume(on) { ok, error in if !ok, let e = error { self.errorMessage = e } }
    }

    func setMultipoint(_ on: Bool) {
        multipointEnabled = on
        errorMessage = nil
        bridge.setMultipoint(on) { ok, error in if !ok, let e = error { self.errorMessage = e } }
    }

    // Every @Published setter fires objectWillChange — and a full ContentView body
    // re-evaluation — even when the value is unchanged. The 2s poll mostly re-reads
    // cached bridge values, so gate writes to real changes.
    private func assignIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<HeadphonesModel, T>, _ newValue: T) {
        if self[keyPath: keyPath] != newValue {
            self[keyPath: keyPath] = newValue
        }
    }

    // Poll the button-changeable state so the app stays in sync when you use the headphone's own controls.
    private func startDynamicPolling() {
        stopDynamicPolling()
        var tick = 0
        dynamicTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.connected else { return }
            // Every 5th tick (10 s), also re-read which device has playback, so the menu-bar icon follows
            // changes made from the phone. Skipped while a multipoint write or refresh is in flight.
            tick += 1
            if tick % 5 == 0 && self.hasPairedDevices && !self.multipointBusy && !self.refreshingMultipoint {
                self.bridge.refreshMultipoint { self.syncMultipointFromBridge() }
            }
            guard !self.dynamicRefreshInFlight else { return }
            self.dynamicRefreshInFlight = true
            self.bridge.refreshDynamic { ambientRead in
                self.dynamicRefreshInFlight = false
                // Only publish what refreshDynamic actually re-read: ambient/NC state and the battery.
                // EQ and DSEE aren't re-read on this path - they'd come straight back from the C++ cache,
                // so a failed write would snap back two seconds later and an EQ drag would fight the timer.
                if ambientRead && !self.pushInFlight { self.syncAmbientFromBridge() }
                self.syncBatteryFromBridge()
            }
        }
    }

    private func stopDynamicPolling() {
        dynamicTimer?.invalidate()
        dynamicTimer = nil
    }

    // The controls below update optimistically and are corrected here if the write failed, rather than
    // being silently overwritten by the next poll tick.
    func setEqualizer(_ preset: Int) {
        if preset == 0xA0 {
            applyCustomEq()
            return
        }
        eqPreset = preset
        errorMessage = nil
        bridge.setEqualizerPreset(preset) { ok, error in
            if !ok {
                self.eqPreset = self.bridge.eqPreset
                if let error = error { self.errorMessage = error }
                return
            }
            // The bridge re-reads the EQ after the write, so this picks up the band values that belong to
            // the preset just selected - in particular the custom curve the device restores for Manual,
            // which is what the sliders below the chips show.
            self.eqPreset = self.bridge.eqPreset
            self.clearBass = self.bridge.clearBass
            self.eqBands = self.readEqBands()
        }
    }

    // Manual EQ (preset byte 0xA0 = 160). Called as the user drags a band or clear-bass slider.
    func applyCustomEq() {
        eqPreset = 0xA0
        errorMessage = nil
        if eqInFlight {
            pendingEq = (clearBass, eqBands)
            return
        }
        sendCustomEq((clearBass, eqBands))
    }

    private func sendCustomEq(_ sent: (bass: Int, bands: [Int])) {
        eqInFlight = true
        bridge.setCustomEqualizerBass(sent.bass, bands: sent.bands.map { NSNumber(value: $0) }) { ok, error in
            self.eqInFlight = false
            if let pending = self.pendingEq {
                self.pendingEq = nil
                if pending != sent {
                    self.sendCustomEq(pending)
                    return
                }
            }
            if !ok, let error = error { self.errorMessage = error }
        }
    }

    func setDsee(_ on: Bool) {
        dsee = on
        errorMessage = nil
        bridge.setDsee(on) { ok, error in
            if !ok {
                self.dsee = self.bridge.dsee
                if let error = error { self.errorMessage = error }
            }
        }
    }

    func disconnect() {
        automaticConnectionPaused = true
        pendingAutomaticConnection = false
        pendingAutomaticAddress = nil
        stopWatchingConnection()
        stopDynamicPolling()
        pendingPush = nil
        pendingEq = nil
        s2cAutoDisablePending = false
        bridge.disconnect()
        connected = false
        deviceName = ""
        syncMultipointFromBridge()
    }

    // The headset can drop the RFCOMM link on its own (idle power-save). Poll so the UI reflects reality
    // instead of showing a stale "Connected" state.
    private func startWatchingConnection() {
        stopWatchingConnection()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.connected && !self.bridge.connected {
                self.connected = false
                self.deviceName = ""
                self.errorMessage = "Headphones disconnected."
                self.stopWatchingConnection()
                self.stopDynamicPolling()
                // Release the dead session too, so a reconnect starts clean and the device list doesn't
                // linger with Fix/Switch enabled.
                if HeadphonesBridge.extendedDiagnosticsEnabled() { NSLog("SonyBridge: link loss detected; cleaning up; automatic retry follows timer or Bluetooth notification") }
                self.bridge.disconnect()
                self.syncMultipointFromBridge()
            }
        }
    }

    private func stopWatchingConnection() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func setMode(_ newMode: SHCAmbientMode) {
        mode = newMode
        pushState()
    }

    func setLevel(_ level: Int) {
        ambientLevel = level
        if mode == .ambientSound { pushState() }
    }

    func setFocusOnVoice(_ on: Bool) {
        focusOnVoice = on
        pushState()
    }

    private func pushState() {
        errorMessage = nil
        if pushInFlight {
            pendingPush = (mode, ambientLevel, focusOnVoice)
            return
        }
        sendPush((mode, ambientLevel, focusOnVoice))
    }

    private func sendPush(_ sent: (mode: SHCAmbientMode, level: Int, focusVoice: Bool)) {
        pushInFlight = true
        bridge.applyMode(sent.mode, level: sent.level, focusVoice: sent.focusVoice) { ok, error in
            self.pushInFlight = false
            if ok {
                self.confirmedMode = sent.mode
                UserDefaults.standard.set(sent.mode.rawValue, forKey: lastAmbientModeKey)
            }
            if let pending = self.pendingPush {
                self.pendingPush = nil
                if pending != sent {
                    self.sendPush(pending)
                    return
                }
            }
            self.assignIfChanged(\.focusOnVoiceAvailable, self.bridge.focusOnVoiceAvailable)
            if !ok {
                self.mode = self.confirmedMode
                if let error = error { self.errorMessage = error }
            }
        }
    }

    private func syncFromBridge() {
        assignIfChanged(\.connected, bridge.connected)
        assignIfChanged(\.deviceName, bridge.deviceName ?? "")
        assignIfChanged(\.deviceMac, bridge.deviceMac ?? "")
        assignIfChanged(\.protocolVersion, bridge.protocolVersionString ?? "")
        assignIfChanged(\.supportsVpt, bridge.supportsVpt)
        assignIfChanged(\.supportsEqualizer, bridge.supportsEqualizer)
        assignIfChanged(\.supportsDsee, bridge.supportsDsee)
        assignIfChanged(\.maxAmbientLevel, bridge.maxAmbientLevel)
        assignIfChanged(\.focusOnVoiceAvailable, bridge.focusOnVoiceAvailable)
    }

    private func syncAmbientFromBridge() {
        confirmedMode = bridge.mode
        UserDefaults.standard.set(confirmedMode.rawValue, forKey: lastAmbientModeKey)
        assignIfChanged(\.mode, confirmedMode)
        let level = bridge.ambientLevel
        if level > 0 { assignIfChanged(\.ambientLevel, level) }
        assignIfChanged(\.focusOnVoice, bridge.focusOnVoice)
        assignIfChanged(\.focusOnVoiceAvailable, bridge.focusOnVoiceAvailable)
    }
}

// Playback-pin shortcuts shared by the menu-bar menu and the quick-controls panel.
extension HeadphonesModel {
    var thisMac: PairedDeviceInfo? {
        pairedDevices.first { $0.isThisMac && $0.connected }
    }

    var playbackPinnedToThisMac: Bool {
        playbackPinned && thisMac?.playback == true
    }

    var playbackDevice: PairedDeviceInfo? {
        connected ? pairedDevices.first { $0.playback } : nil
    }

    func pinPlaybackToThisMac() {
        if let thisMac = thisMac { switchPlayback(to: thisMac, fix: true) }
    }
}

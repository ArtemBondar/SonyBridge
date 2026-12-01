//
//  HeadphonesBridge.mm
//  Obj-C++ implementation owning the C++ core. Mirrors the connect/apply flow the old ViewController had.
//

#import "HeadphonesBridge.h"
#import "DiagnosticLogging.h"
#import <IOBluetoothUI/IOBluetoothUI.h>
#import <IOBluetooth/IOBluetooth.h>
#import <os/log.h>

#include <atomic>
#include <memory>
#include "MacOSBluetoothConnector.h"
#include "BluetoothWrapper.h"
#include "Headphones.h"
// RecoverableException comes in transitively via BluetoothWrapper.h -> IBluetoothConnector.h -> Exceptions.h.
// (Exceptions.h isn't a project file reference, so it can't be #included directly from this directory.)

// The dynamic poll fires every 2s; re-read the battery every 15th tick (~30s), which is far more often
// than a headphone battery meaningfully moves but cheap enough not to crowd out the ambient/NC polling.
static const unsigned kBatteryPollEveryNTicks = 15;

@interface SHCPairedDevice ()
@property (nonatomic, copy, readwrite) NSString *name;
@property (nonatomic, copy, readwrite) NSString *address;
@property (nonatomic, readwrite) NSInteger slot;
@property (nonatomic, readwrite) NSInteger classOfDevice;
@property (nonatomic, readwrite) BOOL playback;
@property (nonatomic, readwrite) BOOL isThisMac;
@end

@implementation SHCPairedDevice
@end

// IOBluetooth formats addresses as "aa-bb-cc-dd-ee-ff"; the headset reports "AA:BB:CC:DD:EE:FF".
static NSString *SHCNormalizedAddress(NSString *address) {
    return [[address uppercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@":"];
}
static BOOL SHCLooksLikeSonyHeadset(NSString *name);

@implementation HeadphonesBridge {
    std::unique_ptr<BluetoothWrapper> _bt;
    // Queued operations retain the current device state so disconnecting cannot invalidate a raw pointer
    // while a Bluetooth read or write is still completing.
    std::shared_ptr<Headphones> _hp;
    NSString *_deviceName;
    NSString *_deviceMac;
    std::atomic_bool _initialized;
    std::atomic_uint64_t _sessionGeneration;
    // Only touched inside blocks on _cmdQueue, which is serial.
    unsigned _dynamicTick;
    // A failed initial handshake defers the full refresh until a dynamic poll reconnects it.
    // Both fields are confined to _cmdQueue.
    void (^_deferredStatusCompletion)(BOOL);
    uint64_t _deferredStatusGeneration;
    // All device I/O runs on this serial queue. Bluetooth commands are stateful, and serializing reads with
    // writes also prevents a slow capability probe from racing a user action or dynamic refresh.
    dispatch_queue_t _cmdQueue;
    dispatch_group_t _cleanupGroup;
    IOBluetoothUserNotification *_connectNotification;
}

+ (BOOL)extendedDiagnosticsEnabled { return SHCDiagnosticsEnabled(); }

- (instancetype)init {
    if ((self = [super init])) {
        _bt = std::make_unique<BluetoothWrapper>(std::make_unique<MacOSBluetoothConnector>());
        _initialized = false;
        _sessionGeneration = 0;
        _cmdQueue = dispatch_queue_create("com.sonybridge.commands", DISPATCH_QUEUE_SERIAL);
        _cleanupGroup = dispatch_group_create();
        _connectNotification = [IOBluetoothDevice registerForConnectNotifications:self selector:@selector(bluetoothDeviceConnected:device:)];
    }
    return self;
}

- (void)bluetoothDeviceConnected:(IOBluetoothUserNotification *)notification device:(IOBluetoothDevice *)device {
    NSString *lastAddress = [[NSUserDefaults standardUserDefaults] stringForKey:@"LastSonyHeadphoneAddress"];
    BOOL knownDevice = lastAddress && [SHCNormalizedAddress(device.addressString ?: @"") isEqualToString:SHCNormalizedAddress(lastAddress)];
    if (!knownDevice && !SHCLooksLikeSonyHeadset(device.name)) return;
    NSString *address = device.addressString;
    if (address) dispatch_async(dispatch_get_main_queue(), ^{ if (self.deviceConnectedHandler) self.deviceConnectedHandler(address); });
}

- (void)dealloc {
    [_connectNotification unregister];
}

- (BOOL)connected {
    return _bt && _bt->isConnected();
}

- (nullable NSString *)deviceName {
    return _deviceName;
}

- (nullable NSString *)deviceMac {
    return _deviceMac;
}

- (nullable NSString *)protocolVersionString {
    if (!self.connected) return nil;
    return _bt->getProtocolVersion() == SonyProtocolVersion::V2 ? @"v2" : @"v1";
}

- (BOOL)supportsVpt {
    if (!self.connected) return NO;
    return _bt->getProtocolVersion() == SonyProtocolVersion::V1;
}

- (NSInteger)maxAmbientLevel {
    return 20;
}

- (SHCAmbientMode)mode {
    if (!_hp) return SHCAmbientModeOff;
    if (!_hp->getAmbientSoundControl()) return SHCAmbientModeOff;
    return _hp->getAsmLevel() > 0 ? SHCAmbientModeAmbientSound : SHCAmbientModeNoiseCanceling;
}

- (NSInteger)ambientLevel {
    return _hp ? _hp->getAsmLevel() : 0;
}

- (BOOL)focusOnVoice {
    return _hp ? _hp->getFocusOnVoice() : NO;
}

- (BOOL)focusOnVoiceAvailable {
    return _hp ? _hp->isFocusOnVoiceAvailable() : NO;
}

- (NSInteger)batteryLevel {
    return _hp ? _hp->getBatteryLevel() : -1;
}

- (BOOL)batteryCharging {
    return _hp ? _hp->isBatteryCharging() : NO;
}

- (BOOL)hasDualBattery { return _hp && _hp->hasDualBattery(); }
- (NSInteger)batteryLeft { return _hp ? _hp->getBatteryLeft() : -1; }
- (NSInteger)batteryRight { return _hp ? _hp->getBatteryRight() : -1; }
- (NSInteger)batteryCase { return _hp ? _hp->getBatteryCase() : -1; }
- (BOOL)batteryLeftCharging { return _hp && _hp->isBatteryLeftCharging(); }
- (BOOL)batteryRightCharging { return _hp && _hp->isBatteryRightCharging(); }
- (BOOL)batteryCaseCharging { return _hp && _hp->isBatteryCaseCharging(); }

- (NSInteger)eqPreset {
    return _hp ? (NSInteger)_hp->getEqualizerPreset() : 0;
}

- (BOOL)supportsEqualizer {
    return _hp && _hp->hasEqualizer();
}

- (NSInteger)clearBass {
    return _hp ? _hp->getClearBass() : 0;
}

- (BOOL)dsee {
    return _hp ? _hp->getDsee() : NO;
}

- (BOOL)supportsDsee {
    return _hp && _hp->hasDsee();
}

- (NSInteger)equalizerBandCount {
    return _hp ? _hp->getEqualizerBandCount() : 5;
}

- (BOOL)tenBandEqualizer {
    return _hp && _hp->isTenBandEqualizer();
}

- (NSInteger)equalizerBandAtIndex:(NSInteger)index {
    return _hp ? _hp->getEqualizerBand((int)index) : 0;
}

- (BOOL)hasAutoPowerOff { return _hp && _hp->hasAutoPowerOff(); }
- (NSInteger)autoPowerOff { return _hp ? _hp->getAutoPowerOff() : 0; }
- (BOOL)hasFirmware { return _hp && _hp->hasFirmware(); }
- (nullable NSString *)firmware { return _hp ? @(_hp->getFirmware().c_str()) : nil; }
- (BOOL)hasCodec { return _hp && _hp->hasCodec(); }
- (nullable NSString *)codec { return _hp ? @(_hp->getCodec().c_str()) : nil; }
- (BOOL)hasSpeakToChat { return _hp && _hp->hasSpeakToChat(); }
- (BOOL)speakToChat { return _hp && _hp->getSpeakToChat(); }
- (BOOL)hasAdaptiveVolume { return _hp && _hp->hasAdaptiveVolume(); }
- (BOOL)adaptiveVolume { return _hp && _hp->getAdaptiveVolume(); }

- (BOOL)hasPairedDevices { return _hp && _hp->hasPairedDevices(); }
- (BOOL)hasPlaybackPinState { return _hp && _hp->hasPlaybackPinState(); }
- (BOOL)playbackPinned { return _hp && _hp->isPlaybackPinned(); }
- (BOOL)hasMultipointSetting { return _hp && _hp->hasMultipointSetting(); }
- (BOOL)multipointEnabled { return _hp && _hp->getMultipointEnabled(); }
- (NSString *)multipointDiagnostics { return _hp ? @(_hp->getMultipointDiagnostics().c_str()) : @""; }

- (NSArray<SHCPairedDevice *> *)pairedDevices {
    if (!_hp) return @[];
    NSString *hostAddress = SHCNormalizedAddress([[IOBluetoothHostController defaultController] addressAsString] ?: @"");
    NSMutableArray<SHCPairedDevice *> *result = [NSMutableArray array];
    for (const auto &device : _hp->getPairedDevices()) {
        SHCPairedDevice *item = [SHCPairedDevice new];
        // Names are UTF-8 as far as we know; fall back to Latin-1 so a bad byte can't drop the row.
        NSString *name = [[NSString alloc] initWithBytes:device.name.data() length:device.name.size() encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithBytes:device.name.data() length:device.name.size() encoding:NSISOLatin1StringEncoding];
        item.name = name ?: @"";
        item.address = SHCNormalizedAddress(@(device.address.c_str()));
        item.slot = device.slot;
        item.classOfDevice = device.classOfDevice;
        item.playback = device.playback;
        item.isThisMac = hostAddress.length > 0 && [item.address isEqualToString:hostAddress];
        [result addObject:item];
    }
    return result;
}

static BOOL SHCLooksLikeSonyHeadset(NSString *name) {
    if (name.length == 0) return NO;
    NSArray<NSString *> *prefixes = @[@"WH-", @"WF-", @"WI-", @"MDR-", @"XB", @"LinkBuds", @"ULT"];
    for (NSString *p in prefixes) {
        if ([name hasPrefix:p] || [name containsString:p]) return YES;
    }
    return NO;
}

- (void)scanAndConnectWithCompletion:(void (^)(BOOL, NSString * _Nullable))completion {
    // Prefer the already system-connected Sony headset (Sony-app "My Device" behaviour) and skip the
    // native picker, which shows a confusing empty list when nothing is connected.
    IOBluetoothDevice *device = nil;
    for (IOBluetoothDevice *paired in [IOBluetoothDevice pairedDevices]) {
        if ([paired isConnected] && SHCLooksLikeSonyHeadset([paired name])) {
            device = paired;
            break;
        }
    }
    // BLE/audio-only headsets (e.g. ULT WEAR) report isConnected == NO; fall back to any paired Sony headset.
    if (!device) {
        for (IOBluetoothDevice *paired in [IOBluetoothDevice pairedDevices]) {
            if (SHCLooksLikeSonyHeadset([paired name])) {
                device = paired;
                break;
            }
        }
    }

    if (!device) {
        // Fall back to the native picker if we can't auto-identify a connected Sony device.
        IOBluetoothDeviceSelectorController *selector = [IOBluetoothDeviceSelectorController deviceSelector];
        if ([selector runModal] != kIOBluetoothUISuccess) {
            completion(NO, nil); // user cancelled - not an error
            return;
        }
        device = [[selector getResults] lastObject];
    }

    if (!device) {
        completion(NO, @"No connected Sony headset found. Connect your headphones in macOS Bluetooth settings first.");
        return;
    }

    [self connectDevice:device completion:completion];
}

- (void)autoConnectWithCompletion:(void (^)(BOOL, NSString * _Nullable))completion {
    NSString *lastAddress = [[NSUserDefaults standardUserDefaults] stringForKey:@"LastSonyHeadphoneAddress"];
    IOBluetoothDevice *candidate = nil;
    IOBluetoothDevice *lastDevice = nil;
    IOBluetoothDevice *soleSony = nil;
    NSUInteger sonyCount = 0;
    for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
        if (lastAddress && [SHCNormalizedAddress([device addressString] ?: @"") isEqualToString:SHCNormalizedAddress(lastAddress)]) {
            lastDevice = device;
            if ([device isConnected]) { candidate = device; break; }
        }
        if (!candidate && [device isConnected] && SHCLooksLikeSonyHeadset([device name])) candidate = device;
        if (SHCLooksLikeSonyHeadset([device name])) { soleSony = device; sonyCount++; }
    }
    if (!candidate) candidate = lastDevice ?: (sonyCount == 1 ? soleSony : nil);
    if (!candidate) { completion(NO, nil); return; }
    [self connectDevice:candidate completion:completion];
}

- (void)autoConnectToAddress:(NSString *)address completion:(void (^)(BOOL, NSString * _Nullable))completion {
    IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:address];
    if (!device) { completion(NO, @"Bluetooth device is no longer available."); return; }
    [self connectDevice:device completion:completion];
}

- (void)connectDevice:(IOBluetoothDevice *)device completion:(void (^)(BOOL, NSString * _Nullable))completion {

    // A device without an address string would hand std::string a null char* below (undefined
    // behaviour); getConnectedDevices() applies the same guard.
    NSString *address = [device addressString];
    if (!address) {
        completion(NO, @"The selected device has no Bluetooth address.");
        return;
    }

    // Drain operations belonging to the previous session before opening a new channel. Otherwise
    // a queued old-session probe can send through the shared BluetoothWrapper after reconnect.
    dispatch_async(_cmdQueue, ^{
    // Do not start a new connection until asynchronous teardown has finished.
    dispatch_group_wait(self->_cleanupGroup, DISPATCH_TIME_FOREVER);
    try {
        _bt->connect([address UTF8String]);
    } catch (const std::exception &exc) {
        NSString *message = @(exc.what());
        NSLog(@"SonyBridge: Bluetooth connection failed: %@", message);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, message); });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self finishConnectingDevice:device deadline:[NSDate dateWithTimeIntervalSinceNow:8] completion:completion];
    });
    });
}

- (void)finishConnectingDevice:(IOBluetoothDevice *)device deadline:(NSDate *)deadline completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_bt->isConnected()) {
        if ([deadline timeIntervalSinceNow] > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self finishConnectingDevice:device deadline:deadline completion:completion];
            });
        } else {
            self->_bt->reportOpenTimeout();
            SHC_DIAGNOSTIC(@"SonyBridge: RFCOMM channel did not become open within 8000 ms; cleaning up");
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                self->_bt->disconnect();
                dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"Connection timed out."); });
            });
        }
        return;
    }

    _deviceName = [device nameOrAddress];
    _deviceMac = [device addressString];
    _hp = std::make_shared<Headphones>(*_bt);
    auto generation = ++_sessionGeneration;
    SHC_DIAGNOSTIC(@"SonyBridge: session=%llu connected protocol=%s", (unsigned long long)generation, _bt->getProtocolVersion() == SonyProtocolVersion::V2 ? "V2" : "V1");
    // Lets requestBattery() probe the per-earbud layout first on TWS models (WF-*/LinkBuds).
    _hp->setDeviceName(_deviceName ? [_deviceName UTF8String] : "");
    NSString *batteryKey = [@"SonyBatterySubtype." stringByAppendingString:SHCNormalizedAddress(_deviceMac)];
    NSNumber *batterySubtype = [[NSUserDefaults standardUserDefaults] objectForKey:batteryKey];
    if (batterySubtype) _hp->setPreferredDualBatterySubtype(batterySubtype.intValue);
    // A link the headset dropped on its own never went through -disconnect, so reset here: every new
    // Headphones needs the init handshake (its reply also gates the multipoint reads).
    _initialized = false;
    [[NSUserDefaults standardUserDefaults] setObject:_deviceMac forKey:@"LastSonyHeadphoneAddress"];
    completion(YES, nil);
}

- (void)disconnect {
    auto generation = _sessionGeneration.load();
    SHC_DIAGNOSTIC(@"SonyBridge: session=%llu disconnect requested", (unsigned long long)generation);
    ++_sessionGeneration;
    dispatch_async(_cmdQueue, ^{
        if (self->_deferredStatusGeneration != self->_sessionGeneration.load()) {
            self->_deferredStatusCompletion = nil;
        }
    });
    _hp.reset();
    _deviceName = nil;
    _deviceMac = nil;
    _initialized = false;
    if (_bt) {
        dispatch_group_enter(_cleanupGroup);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            self->_bt->disconnect();
            dispatch_group_leave(self->_cleanupGroup);
        });
    }
}

- (void)refreshStatusWithCompletion:(void (^)(BOOL))completion {
    if (!_hp || !self.connected) { completion(NO); return; }
    auto hp = _hp;
    const auto generation = _sessionGeneration.load();
    NSString *address = [_deviceMac copy];
    dispatch_async(_cmdQueue, ^{
        auto current = [&] { return self->_sessionGeneration.load() == generation; };
        if (!current()) return;
        // Every method chooses its command family from the SDP-confirmed protocol version. This is
        // essential for v1: 0x22 powers off an XM4 but requests battery state on v2.
        if (!self->_initialized.load()) {
            auto started = std::chrono::steady_clock::now();
            SHC_DIAGNOSTIC(@"SonyBridge: session=%llu initialization started", (unsigned long long)generation);
            try {
                SHCOperationScope operation("initDevice"); hp->initDevice();
                if (current()) self->_initialized = true;
                SHC_DIAGNOSTIC(@"SonyBridge: session=%llu initialization completed elapsed_ms=%lld current=%d", (unsigned long long)generation, (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count(), current());
            } catch (std::exception &exc) {
                SHC_DIAGNOSTIC(@"SonyBridge: session=%llu initialization failed elapsed_ms=%lld", (unsigned long long)generation, (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count());
                os_log_error(OS_LOG_DEFAULT, "SonyBridge: initialization failed: %{public}s", exc.what());
            }
        }
        if (!current()) return;
        if (!self->_initialized.load()) {
            NSLog(@"SonyBridge: initialization failed; will retry on the next refresh");
            self->_deferredStatusGeneration = generation;
            self->_deferredStatusCompletion = [completion copy];
            return;
        }
        // An explicit full refresh may have succeeded before the dynamic retry.
        self->_deferredStatusCompletion = nil;
        BOOL ambientRead = NO;
        try { SHCOperationScope operation("requestAmbientState"); ambientRead = hp->requestAmbientState(); }
        catch (std::exception &exc) { os_log_error(OS_LOG_DEFAULT, "SonyBridge: ambient read failed: %{public}s", exc.what()); }
        if (!current()) return;
        try { SHCOperationScope operation("requestBattery"); hp->requestBattery(); } catch (std::exception &exc) {}
        if (!current()) return;
        if (!hp->hasBattery()) NSLog(@"SonyBridge: headset did not provide a battery reading during initial refresh");
        if (hp->preferredDualBatterySubtype() >= 0) {
            NSString *key = [@"SonyBatterySubtype." stringByAppendingString:SHCNormalizedAddress(address ?: @"")];
            [[NSUserDefaults standardUserDefaults] setInteger:hp->preferredDualBatterySubtype() forKey:key];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ if (self->_sessionGeneration.load() == generation) completion(ambientRead); });
        try { SHCOperationScope operation("requestEqualizer"); hp->requestEqualizer(); } catch (std::exception &exc) {}
        if (!current()) return;
        try { SHCOperationScope operation("requestDsee"); hp->requestDsee(); } catch (std::exception &exc) {}
        if (!current()) return;
        dispatch_async(dispatch_get_main_queue(), ^{ if (self->_sessionGeneration.load() == generation) completion(NO); });

        // ...then the optional-feature probes and the multipoint discovery (its general-settings slot search),
        // which can each take a couple seconds to time out on a device that doesn't support them. Update the
        // UI again once they've settled. requestMultipoint() is a no-op on v1.
        try { SHCOperationScope operation("probeCapabilities"); hp->probeCapabilities(); } catch (std::exception &exc) {}
        if (!current()) return;
        try { SHCOperationScope operation("requestMultipoint"); hp->requestMultipoint(); } catch (std::exception &exc) {}
        dispatch_async(dispatch_get_main_queue(), ^{ if (self->_sessionGeneration.load() == generation) completion(NO); });
    });
}

- (void)refreshMultipointWithCompletion:(void (^)(void))completion {
    // GETs only, and v2 only: on v1 these opcodes are unverified (0x22-style collisions are possible).
    if (!_hp || !self.connected || _bt->getProtocolVersion() != SonyProtocolVersion::V2 || !_initialized.load()) {
        completion();
        return;
    }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        try { SHCOperationScope operation("requestMultipoint"); hp->requestMultipoint(); } catch (std::exception &exc) {}
        dispatch_async(dispatch_get_main_queue(), ^{ completion(); });
    });
}

static NSString *_Nullable SHCSourceSwitchError(int result) {
    switch (result) {
        case V2Table2Command::RESULT_SUCCESS: return nil;
        case V2Table2Command::RESULT_FAIL_CALLING: return @"The headset refused: a call is in progress.";
        case V2Table2Command::RESULT_FAIL_A2DP_NOT_CONNECTED: return @"The headset refused: that device isn't connected for audio.";
        case V2Table2Command::RESULT_FAIL_VOICE_ASSISTANT: return @"The headset refused: the voice assistant has priority.";
        case V2Table2Command::RESULT_NO_CONFIRMATION: return @"The headset didn't confirm the change. Showing the state it reports now.";
        default: return [NSString stringWithFormat:@"The headset refused the change (result %d).", result];
    }
}

- (void)runMultipointWrite:(int (^)(Headphones *hp))write completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected || _bt->getProtocolVersion() != SonyProtocolVersion::V2 || !_initialized.load()) {
        completion(NO, @"Not connected.");
        return;
    }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil;
        try {
            SHCOperationScope operation("multipointWrite");
            error = SHCSourceSwitchError(write(hp.get()));
        } catch (std::exception &exc) {
            error = @(exc.what());
        }
        try { SHCOperationScope operation("requestMultipoint"); hp->requestMultipoint(); } catch (std::exception &exc) {}
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error == nil, error); });
    });
}

- (void)switchPlaybackToAddress:(NSString *)address fix:(BOOL)fix completion:(void (^)(BOOL, NSString * _Nullable))completion {
    std::string target = address.UTF8String ?: "";
    [self runMultipointWrite:^int(Headphones *hp) {
        // Decide from the state as of this queued write, not the tap: a poll or the phone may have moved
        // playback in between, and a stale "already playing" would fix playback to the wrong device.
        bool alreadyPlaying = false;
        for (const auto &device : hp->getPairedDevices()) {
            if (device.playback && strcasecmp(device.address.c_str(), target.c_str()) == 0) alreadyPlaying = true;
        }
        bool pinned = hp->isPlaybackPinned();
        if (!fix) {
            // The headset keeps "fixed" on across a switch (the fix moves to the new device), so a plain
            // switch frees it afterwards. A refused switch leaves the fix untouched.
            int result = hp->switchPlaybackDevice(target);
            if (result != V2Table2Command::RESULT_SUCCESS || !pinned) return result;
            return hp->setPlaybackPinned(false);
        }
        // A fixed playback device may refuse a switch, so free it first.
        BOOL unfixed = NO;
        if (pinned && !alreadyPlaying) {
            int result = hp->setPlaybackPinned(false);
            if (result != V2Table2Command::RESULT_SUCCESS) return result;
            unfixed = YES;
        }
        if (!alreadyPlaying) {
            int result = hp->switchPlaybackDevice(target);
            if (result != V2Table2Command::RESULT_SUCCESS) {
                // Don't leave the old device unfixed after a refused switch (e.g. mid-call).
                if (unfixed) hp->setPlaybackPinned(true);
                return result;
            }
        }
        return hp->setPlaybackPinned(true);
    } completion:completion];
}

- (void)setPlaybackPinned:(BOOL)pinned completion:(void (^)(BOOL, NSString * _Nullable))completion {
    [self runMultipointWrite:^int(Headphones *hp) {
        return hp->setPlaybackPinned(pinned);
    } completion:completion];
}

- (void)refreshDynamicWithCompletion:(void (^)(BOOL))completion {
    if (!_hp || !self.connected) { completion(NO); return; }
    auto hp = _hp;
    const auto generation = _sessionGeneration.load();
    dispatch_async(_cmdQueue, ^{
        if (self->_sessionGeneration.load() != generation) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        if (!self->_initialized.load()) {
            auto started = std::chrono::steady_clock::now();
            SHC_DIAGNOSTIC(@"SonyBridge: session=%llu initialization retry started", (unsigned long long)generation);
            try {
                SHCOperationScope operation("initDevice"); hp->initDevice();
                bool current = self->_sessionGeneration.load() == generation;
                if (current) self->_initialized = true;
                SHC_DIAGNOSTIC(@"SonyBridge: session=%llu initialization retry completed elapsed_ms=%lld current=%d", (unsigned long long)generation, (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count(), current);
            } catch (std::exception &exc) {
                SHC_DIAGNOSTIC(@"SonyBridge: session=%llu initialization retry failed elapsed_ms=%lld", (unsigned long long)generation, (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count());
                os_log_error(OS_LOG_DEFAULT, "SonyBridge: initialization retry failed: %{public}s", exc.what());
            }
        }
        if (self->_sessionGeneration.load() != generation || !self->_initialized.load()) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        if (self->_deferredStatusCompletion && self->_deferredStatusGeneration == generation) {
            void (^deferredCompletion)(BOOL) = self->_deferredStatusCompletion;
            self->_deferredStatusCompletion = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_sessionGeneration.load() == generation) {
                    [self refreshStatusWithCompletion:deferredCompletion];
                }
            });
        }
        // The headphone's physical button only changes ambient/NC, so that's all we poll (keeps traffic low).
        // requestAmbientState() is protocol-aware (v2 uses 66 17, v1 uses 66 02), so this is safe on both.
        BOOL ambientRead = NO;
        try { SHCOperationScope operation("requestAmbientState"); ambientRead = hp->requestAmbientState(); }
        catch (std::exception &exc) { os_log_error(OS_LOG_DEFAULT, "SonyBridge: ambient poll failed: %{public}s", exc.what()); }
        if (self->_sessionGeneration.load() != generation) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        // Retry missing readings promptly, then poll at the normal interval. requestBattery chooses
        // the protocol-specific command, including the safe v1 battery inquiry.
        if (!hp->hasBattery() || self->_dynamicTick++ % kBatteryPollEveryNTicks == 0) {
            try { SHCOperationScope operation("requestBattery"); hp->requestBattery(); } catch (std::exception &exc) {}
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ambientRead); });
    });
}

- (void)setEqualizerPreset:(NSInteger)preset completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected) {
        completion(NO, @"Not connected.");
        return;
    }
    if (!_hp->hasEqualizer()) {
        completion(NO, @"Equalizer control isn't supported on this device yet.");
        return;
    }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil;
        BOOL ok = YES;
        try {
            SHCOperationScope operation("setEqualizerPreset"); hp->setEqualizerPreset(static_cast<EQ_PRESET>((unsigned char)preset));
        } catch (std::exception &exc) {
            ok = NO;
            error = @(exc.what());
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(ok, error);
        });
    });
}

- (void)setCustomEqualizerBass:(NSInteger)bass bands:(NSArray<NSNumber *> *)bands completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected || !_hp->hasEqualizer()) {
        completion(NO, @"Equalizer control isn't supported on this device yet.");
        return;
    }
    std::vector<int> cbands;
    for (NSNumber *n in bands) cbands.push_back((int)n.integerValue);
    int cbass = (int)bass;
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil; BOOL ok = YES;
        try {
            SHCOperationScope operation("setEqualizerCustom"); hp->setEqualizerCustom(cbass, cbands);
        } catch (std::exception &exc) { ok = NO; error = @(exc.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, error); });
    });
}

- (void)setDsee:(BOOL)enabled completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected || !_hp->hasDsee()) {
        completion(NO, @"Not supported on this device.");
        return;
    }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil; BOOL ok = YES;
        try {
            SHCOperationScope operation("setDsee"); hp->setDsee(enabled);
        } catch (std::exception &exc) { ok = NO; error = @(exc.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, error); });
    });
}

- (void)applyMode:(SHCAmbientMode)mode
            level:(NSInteger)level
       focusVoice:(BOOL)focusVoice
       completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected) {
        completion(NO, @"Not connected.");
        return;
    }

    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil;
        BOOL ok = YES;
        try {
            SHCOperationScope operation("applyAmbientMode");
            switch (mode) {
                case SHCAmbientModeOff:
                    hp->setAmbientSoundControl(false);
                    break;
                case SHCAmbientModeNoiseCanceling:
                    hp->setAmbientSoundControl(true);
                    hp->setAsmLevel(0);
                    hp->setFocusOnVoice(false);
                    break;
                case SHCAmbientModeAmbientSound:
                    hp->setAmbientSoundControl(true);
                    hp->setAsmLevel((int)MAX(level, 1));
                    hp->setFocusOnVoice(focusVoice);
                    break;
            }
            if (hp->isChanged()) hp->setChanges();
        } catch (RecoverableException &exc) {
            ok = NO;
            error = @(exc.what());
        } catch (std::exception &exc) {
            ok = NO;
            error = @(exc.what());
        }
        // The write never landed, so stop it counting as pending - otherwise the ambient read-back stays
        // suppressed and the UI freezes on a value the headphones never took.
        if (!ok) hp->discardAmbientChanges();
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(ok, error);
        });
    });
}

- (void)setAutoPowerOff:(NSInteger)index completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected) { completion(NO, @"Not connected."); return; }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil; BOOL ok = YES;
        try { SHCOperationScope operation("setAutoPowerOff"); hp->setAutoPowerOff((int)index); } catch (std::exception &exc) { ok = NO; error = @(exc.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, error); });
    });
}

- (void)setSpeakToChat:(BOOL)enabled completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected) { completion(NO, @"Not connected."); return; }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil; BOOL ok = YES;
        try { SHCOperationScope operation("setSpeakToChat"); hp->setSpeakToChat(enabled); } catch (std::exception &exc) { ok = NO; error = @(exc.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, error); });
    });
}

- (void)setAdaptiveVolume:(BOOL)enabled completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected) { completion(NO, @"Not connected."); return; }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil; BOOL ok = YES;
        try { SHCOperationScope operation("setAdaptiveVolume"); hp->setAdaptiveVolume(enabled); } catch (std::exception &exc) { ok = NO; error = @(exc.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, error); });
    });
}

- (void)setMultipoint:(BOOL)enabled completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!_hp || !self.connected) { completion(NO, @"Not connected."); return; }
    auto hp = _hp;
    dispatch_async(_cmdQueue, ^{
        NSString *error = nil; BOOL ok = YES;
        try { SHCOperationScope operation("setMultipoint"); hp->setMultipoint(enabled); } catch (std::exception &exc) { ok = NO; error = @(exc.what()); }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, error); });
    });
}

@end

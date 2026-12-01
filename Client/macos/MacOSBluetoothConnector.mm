#include "MacOSBluetoothConnector.h"
#import "DiagnosticLogging.h"

static std::atomic<unsigned long long> nextAttemptId{0};

MacOSBluetoothConnector::MacOSBluetoothConnector()
{
    
}
MacOSBluetoothConnector::~MacOSBluetoothConnector()
{
    // A failed or remotely closed connection can leave a finished-but-joinable std::thread even when
    // isConnected() is false. Always perform the idempotent cleanup before the thread is destroyed.
    disconnect();
}

@interface AsyncCommDelegate : NSObject <IOBluetoothRFCOMMChannelDelegate> {
@public
    MacOSBluetoothConnector* delegateCPP;
    unsigned long long attemptId;
}
@end

@implementation AsyncCommDelegate {
}
- (void)rfcommChannelClosed:(IOBluetoothRFCOMMChannel *)rfcommChannel{
    // The connector worker can release its delegate as soon as handleChannelClosed wakes it.
    // Keep this receiver alive through the callback, and stop new callbacks on the closed channel.
    __attribute__((objc_precise_lifetime)) AsyncCommDelegate *keepAlive = self;
    (void)keepAlive;
    [rfcommChannel setDelegate:nil];
#ifdef SHC_DEBUG_PROTOCOL
    fprintf(stderr, "[connect] rfcommChannelClosed\n");
#endif
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu RFCOMM channel closed by peer", attemptId);
    delegateCPP->handleChannelClosed();
}

- (void)rfcommChannelOpenComplete:(IOBluetoothRFCOMMChannel *)rfcommChannel status:(IOReturn)error {
    delegateCPP->noteOpenComplete();
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu RFCOMM open completion status=0x%08x", attemptId, (unsigned)error);
    if (error != kIOReturnSuccess) {
        NSLog(@"SonyBridge: RFCOMM open failed with status 0x%08x", error);
    }
}

-(void)rfcommChannelData:(IOBluetoothRFCOMMChannel *)rfcommChannel data:(void *)dataPointer length:(size_t)dataLength
{
    delegateCPP->enqueueReceivedData((const unsigned char*)dataPointer, dataLength);
}


@end

#ifdef SHC_DEBUG_PROTOCOL
static void _debugHexDump(const char* label, const char* buf, size_t length)
{
    fprintf(stderr, "[%s] ", label);
    for (size_t i = 0; i < length; i++)
    {
        fprintf(stderr, "%02x ", (unsigned char)buf[i]);
    }
    fprintf(stderr, "\n");
}
#endif

int MacOSBluetoothConnector::send(char* buf, size_t length)
{
#ifdef SHC_DEBUG_PROTOCOL
    _debugHexDump("send", buf, length);
#endif
    IOBluetoothRFCOMMChannel *channel = nil;
    {
        std::lock_guard<std::mutex> g(channelMtx);
        channel = (__bridge IOBluetoothRFCOMMChannel*)rfcommchannel;
    }
    if (channel == nil) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu write failed: channel closed", attemptId.load());
        throw RecoverableException("Bluetooth connection is closed", false);
    }
    IOReturn result = [channel writeSync:(void*)buf length:length];
    if (result != kIOReturnSuccess) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu write failed status=0x%08x", attemptId.load(), (unsigned)result);
        throw RecoverableException("Bluetooth write failed", false);
    }
    return (int)length;
}


void MacOSBluetoothConnector::connectToMac(MacOSBluetoothConnector* macOSBluetoothConnector, std::promise<void> connectPromise)
{
    const auto attempt = macOSBluetoothConnector->attemptId.load();
    // get device
    IOBluetoothDevice *device = (__bridge IOBluetoothDevice *)macOSBluetoothConnector->rfcommDevice;
    // try the v1 service UUID first, then fall back to the v2 (newer-generation) UUID.
    IOBluetoothSDPUUID *sppServiceUUIDV1 = [IOBluetoothSDPUUID uuidWithBytes:(void*)SERVICE_UUID_IN_BYTES length: 16];
    IOBluetoothSDPServiceRecord *sppServiceRecord = [device getServiceRecordForUUID:sppServiceUUIDV1];
    SonyProtocolVersion protocolVersion = SonyProtocolVersion::V1;
#ifdef SHC_DEBUG_PROTOCOL
    fprintf(stderr, "[connect] v1 getServiceRecordForUUID -> %s\n", sppServiceRecord == nil ? "nil" : "found");
#endif

    if (sppServiceRecord == nil) {
        IOBluetoothSDPUUID *sppServiceUUIDV2 = [IOBluetoothSDPUUID uuidWithBytes:(void*)SERVICE_UUID_V2_IN_BYTES length: 16];
        sppServiceRecord = [device getServiceRecordForUUID:sppServiceUUIDV2];
        protocolVersion = SonyProtocolVersion::V2;
#ifdef SHC_DEBUG_PROTOCOL
        fprintf(stderr, "[connect] v2 getServiceRecordForUUID -> %s\n", sppServiceRecord == nil ? "nil" : "found");
#endif
    }

    if (sppServiceRecord == nil) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu service lookup failed (V1 and V2)", attempt);
        RecoverableException exc = RecoverableException("Couldn't find the Sony service record on this device (neither protocol version) - is this a supported headset?", false);
        std::exception_ptr excPtr = std::make_exception_ptr(exc);
        connectPromise.set_exception(excPtr);
        return;
    }

    // get rfcommChannelID from sppServiceRecord
    UInt8 rfcommChannelID = 0;
    IOReturn channelIdStatus = [sppServiceRecord getRFCOMMChannelID:&rfcommChannelID];
#ifdef SHC_DEBUG_PROTOCOL
    fprintf(stderr, "[connect] protocolVersion=%s getRFCOMMChannelID -> 0x%x, channelID=%u\n", protocolVersion == SonyProtocolVersion::V2 ? "V2" : "V1", channelIdStatus, (unsigned)rfcommChannelID);
#endif
    if (channelIdStatus != kIOReturnSuccess) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu channel lookup failed status=0x%08x", attempt, (unsigned)channelIdStatus);
        RecoverableException exc = RecoverableException("Found the Sony service record, but it has no RFCOMM channel.", false);
        std::exception_ptr excPtr = std::make_exception_ptr(exc);
        connectPromise.set_exception(excPtr);
        return;
    }
    // setup delegate
    // IOBluetooth does not retain its delegate. ARC may otherwise release this local after its
    // last use in the open block, long before the worker finishes waiting for disconnection.
    __attribute__((objc_precise_lifetime)) AsyncCommDelegate* asyncCommDelegate = [[AsyncCommDelegate alloc] init];
    asyncCommDelegate->delegateCPP = macOSBluetoothConnector;
    asyncCommDelegate->attemptId = attempt;
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu service found protocol=%s", attempt, protocolVersion == SonyProtocolVersion::V2 ? "V2" : "V1");
    // The async channel's callbacks need a running run loop. This worker parks below, so
    // create and publish the channel on the main run loop before allowing it to deliver callbacks.
    macOSBluetoothConnector->running = true;
    __block IOReturn openResult = kIOReturnError;
    __block bool closedDuringOpen = false;
    dispatch_sync(dispatch_get_main_queue(), ^{
        IOBluetoothRFCOMMChannel *channel = nil;
        openResult = [device openRFCOMMChannelAsync:&channel withChannelID:rfcommChannelID delegate:asyncCommDelegate];
        // A synchronous close callback must not be overwritten by a stale channel publication.
        closedDuringOpen = !macOSBluetoothConnector->running;
        if (openResult == kIOReturnSuccess && !closedDuringOpen) {
            std::lock_guard<std::mutex> g(macOSBluetoothConnector->channelMtx);
            macOSBluetoothConnector->rfcommchannel = (void*)CFBridgingRetain(channel);
        }
    });
#ifdef SHC_DEBUG_PROTOCOL
    fprintf(stderr, "[connect] openRFCOMMChannelAsync -> 0x%x\n", openResult);
#endif
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu RFCOMM open request status=0x%08x closed_during_open=%d", attempt, (unsigned)openResult, closedDuringOpen);
    if (openResult != kIOReturnSuccess || closedDuringOpen) {
        macOSBluetoothConnector->running = false;
        RecoverableException exc = RecoverableException("Could not open the rfcomm.", false);
        std::exception_ptr excPtr = std::make_exception_ptr(exc);
        connectPromise.set_exception(excPtr);
        return;
    }
    macOSBluetoothConnector->protocolVersion = protocolVersion;

    // tell the other tread that we are done connecting
    connectPromise.set_value();

    // Park until disconnect. Every delegate callback (data and channel-closed) is delivered on
    // the main thread's run loop — this thread's run loop has no sources, so there is nothing
    // to pump here. The retained rfcommchannel keeps the channel alive for the connection;
    // the wait returns exactly once, when a running=false setter notifies.
    // Setters must store running=false while holding disconnectionMutex (see disconnect()),
    // or a notify landing between this predicate check and the block would be lost forever.
    std::unique_lock<std::mutex> lk(macOSBluetoothConnector->disconnectionMutex);
    macOSBluetoothConnector->disconnectionConditionVariable.wait(
        lk, [&]() { return !macOSBluetoothConnector->running; });

    lk.unlock();
}
void MacOSBluetoothConnector::connect(const std::string& addrStr){
    std::lock_guard<std::mutex> lifecycleGuard(lifecycleMtx);
    // Reconnects must reap the previous worker first. Assigning over a joinable std::thread terminates.
    if (uthread.joinable()) {
        disconnectLocked();
    }
    const auto attempt = ++nextAttemptId;
    attemptId = attempt;
    readTimeoutLogged = false;
    openCompletionObserved = false;
    const auto started = std::chrono::steady_clock::now();
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu connection started", attempt);
    // convert mac address to nsstring
    NSString *addressNSString = [NSString stringWithCString:addrStr.c_str() encoding:[NSString defaultCStringEncoding]];
    // get device based on mac address
    IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:addressNSString];
    // if device is not connected
    if (![device isConnected]) {
        IOReturn status = [device openConnection];
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu base connection request status=0x%08x", attempt, (unsigned)status);
    }
    std::promise<void> connectPromise;
    std::future<void> connectFuture = connectPromise.get_future();

    // store the device in a variable
    rfcommDevice = (__bridge void*) device;
    uthread = std::thread(MacOSBluetoothConnector::connectToMac, this, std::move(connectPromise));
    
    // Wait until SDP lookup and the asynchronous open request have started. If setup fails, reap the
    // worker before propagating the exception so destruction cannot encounter a joinable thread.
    try {
        connectFuture.get();
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu setup submitted elapsed_ms=%lld", attempt, (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count());
    } catch (...) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu setup failed elapsed_ms=%lld", attempt, (long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count());
        // running=false must be stored under disconnectionMutex: connectToMac's untimed wait
        // would otherwise miss a notify racing its predicate check and never wake.
        {
            std::lock_guard<std::mutex> g(disconnectionMutex);
            running = false;
        }
        disconnectionConditionVariable.notify_all();
        receiveDataConditionVariable.notify_all();
        if (uthread.joinable()) uthread.join();
        throw;
    }
}

void MacOSBluetoothConnector::enqueueReceivedData(const unsigned char* data, size_t length)
{
    // A zero-length RFCOMM frame carries no message bytes; queuing it would make recv() return 0,
    // which BluetoothWrapper treats as a closed connection.
    if (length == 0) return;

    std::lock_guard<std::mutex> g(receiveDataMutex);
    receivedBytes.emplace_back(data, data + length);
    receivedBytesTotal += length;

    // Nothing drains the queue between command exchanges, so a flooding device would otherwise grow
    // it without bound. Drop the oldest chunks past the cap (never the newest one); the wrapper's
    // START/END marker scan resynchronizes on whatever survives.
    while (receivedBytesTotal > RECEIVE_BUFFER_CAP && receivedBytes.size() > 1) {
        receivedBytesTotal -= receivedBytes.front().size();
        receivedBytes.pop_front();
    }

    receiveDataConditionVariable.notify_one();
}

int MacOSBluetoothConnector::recv(char* buf, size_t length)
{
    // wait for newly received data, but time out so an unanswered inquiry (probing an unsupported
    // feature) or a dropped link doesn't block the caller forever.
    std::unique_lock<std::mutex> g(receiveDataMutex);
    bool gotData = receiveDataConditionVariable.wait_for(g, std::chrono::milliseconds(2500),
        [this]{ return !receivedBytes.empty() || !running; });
    if (!running && receivedBytes.empty()) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu read failed: connection closed", attemptId.load());
        throw RecoverableException("Bluetooth connection closed", false);
    }
    if (!gotData || receivedBytes.empty()) {
        if (SHCDiagnosticsEnabled() && !readTimeoutLogged.exchange(true)) {
            SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu first read timeout after 2500 ms (additional timeouts suppressed)", attemptId.load());
        }
        throw RecoverableException("recv timed out", false);
    }

    // fill the buf with the new data
    std::vector<unsigned char> receivedVector = receivedBytes.front();
    receivedBytes.pop_front();
    receivedBytesTotal -= receivedVector.size();

    size_t lengthCopied = std::min(length, receivedVector.size());

    // copy the first amount of bytes
    std::memcpy(buf, receivedVector.data(), lengthCopied);

    // too much data, save it for next time
    if (receivedVector.size() > length){
        receivedVector.erase(receivedVector.begin(), receivedVector.begin() + lengthCopied);
        receivedBytes.push_front(receivedVector);
        receivedBytesTotal += receivedVector.size();
    }

#ifdef SHC_DEBUG_PROTOCOL
    _debugHexDump("recv", buf, lengthCopied);
#endif

    return (int)lengthCopied;
}

SonyProtocolVersion MacOSBluetoothConnector::getProtocolVersion() noexcept
{
    return protocolVersion;
}

std::vector<BluetoothDevice> MacOSBluetoothConnector::getConnectedDevices()
{
    // create the output vector
    std::vector<BluetoothDevice> res;
    // List every paired device, not just ones macOS reports as connected: [isConnected] returns NO for
    // headsets connected only for audio/BLE (e.g. Sony ULT WEAR), which hid them from the picker. connect()
    // opens the RFCOMM link on demand, so a paired-but-"disconnected" device still works.
    for (IOBluetoothDevice* device in [IOBluetoothDevice pairedDevices]) {
        if (![device addressString]) continue;
        BluetoothDevice dev;
        dev.mac = [[device addressString] UTF8String];
        dev.name = [device name] ? [[device name] UTF8String] : "Unknown Device";
        res.push_back(dev);
    }
    
    return res;
}

void MacOSBluetoothConnector::disconnect() noexcept
{
    std::lock_guard<std::mutex> lifecycleGuard(lifecycleMtx);
    disconnectLocked();
}

void MacOSBluetoothConnector::disconnectLocked() noexcept
{
    bool active = running || uthread.joinable();
    if (active) {
        SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu disconnect cleanup started", attemptId.load());
    }
    // running=false must be stored under disconnectionMutex: connectToMac's untimed wait
    // would otherwise miss a notify racing its predicate check and never wake.
    {
        std::lock_guard<std::mutex> g(disconnectionMutex);
        running = false;
    }
    disconnectionConditionVariable.notify_all();
    receiveDataConditionVariable.notify_all();
    closeConnection();

    if (uthread.joinable()) {
        // The delegate only calls handleChannelClosed(), but retain this guard so future callbacks cannot
        // accidentally reintroduce a self-join termination.
        if (uthread.get_id() == std::this_thread::get_id()) {
            uthread.detach();
        } else {
            uthread.join();
        }
    }

    std::lock_guard<std::mutex> g(receiveDataMutex);
    receivedBytes.clear();
    receivedBytesTotal = 0;
    if (active) SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu disconnect cleanup completed", attemptId.load());
}
void MacOSBluetoothConnector::closeConnection() {
    // Only one close path owns the channel pointer. A remote-close callback clears it first.
    IOBluetoothRFCOMMChannel *chan = nil;
    {
        std::lock_guard<std::mutex> g(channelMtx);
        chan = (IOBluetoothRFCOMMChannel*)CFBridgingRelease(rfcommchannel);
        rfcommchannel = nullptr;
    }
    if (chan == nil) return;
    [chan setDelegate: nil];
    // close the channel
    [chan closeChannel];
}

void MacOSBluetoothConnector::handleChannelClosed() noexcept
{
    {
        std::lock_guard<std::mutex> g(channelMtx);
        if (rfcommchannel) CFRelease(rfcommchannel);
        rfcommchannel = nullptr;
    }
    // running=false must be stored under disconnectionMutex: connectToMac's untimed wait
    // would otherwise miss a notify racing its predicate check and never wake.
    {
        std::lock_guard<std::mutex> g(disconnectionMutex);
        running = false;
    }
    disconnectionConditionVariable.notify_all();
    receiveDataConditionVariable.notify_all();
}


bool MacOSBluetoothConnector::isConnected() noexcept
{
    if (!running)
        return false;
    std::lock_guard<std::mutex> g(channelMtx);
    IOBluetoothRFCOMMChannel *chan = (__bridge IOBluetoothRFCOMMChannel*)rfcommchannel;
    return chan != nil && chan.isOpen;
}

void MacOSBluetoothConnector::noteOpenComplete() noexcept { openCompletionObserved = true; }

void MacOSBluetoothConnector::reportOpenTimeout() noexcept {
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu channel-open timeout callback_observed=%d", attemptId.load(), openCompletionObserved.load());
}

void MacOSBluetoothConnector::reportProtocolFailure(const char* operation, const char* phase, const char* category, long long elapsedMs) noexcept {
    SHC_DIAGNOSTIC(@"SonyBridge: attempt=%llu operation=%s phase=%s failure=%s elapsed_ms=%lld", attemptId.load(), operation, phase, category, elapsedMs);
}

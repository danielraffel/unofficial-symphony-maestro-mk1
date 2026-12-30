/* Execute the real proxy render callback without starting its daemon or opening
   hardware. Synthetic shmem and output buffers cover both AudioUnit layouts. */
#include <Block.h>
#include <pthread.h>
#include <stdatomic.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>
#include <AudioToolbox/AudioToolbox.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <xpc/xpc.h>

static AudioObjectID scriptedAudioDevice, scriptedBoundDevice;
static uint64_t scriptedRegistryID;
static _Atomic unsigned scriptedOpens, scriptedCloses;
static unsigned scriptedAudioStops, scriptedAudioStarts;
static bool testingDeviceChange;
static bool scriptedUSBEnvironment, scriptedUSBMissing;
static bool scriptedJAM;
static bool scriptedRateUnreadable;
/* The scripted Symphony as macOS leaves it before it has selected a configuration. */
static bool scriptedUnconfigured;
static uint16_t scriptedProductID, scriptedSecondProductID;
static _Atomic uint64_t scriptedNowNs;
static unsigned scriptedSleeps;
static dispatch_source_t capturedUnlockTimer;
static dispatch_block_t unlockTick, scheduledReconcile;
static dispatch_source_t scheduledTimer;
static bool captureReconcile;

static uint64_t test_monotonic_clock(clockid_t clock)
{
    return scriptedNowNs && clock == CLOCK_MONOTONIC ? scriptedNowNs : clock_gettime_nsec_np(clock);
}

static int test_usleep(useconds_t micros)
{
    if (!scriptedNowNs) return usleep(micros);
    ++scriptedSleeps;
    scriptedNowNs += (uint64_t)micros * 1000;
    return 0;
}

static void test_dispatch_source_set_timer(dispatch_source_t timer, dispatch_time_t start,
                                           uint64_t interval, uint64_t leeway)
{
    if (captureReconcile) {
        assert(start >= dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC) &&
               start <= dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        assert(interval == 2 * NSEC_PER_SEC && leeway == 500 * NSEC_PER_MSEC);
        scheduledTimer = timer;
        start = DISPATCH_TIME_FOREVER;
    }
    if (scriptedNowNs && interval == NSEC_PER_SEC) {
        capturedUnlockTimer = timer;
        start = DISPATCH_TIME_FOREVER; /* Drive the real handler with the fake clock. */
    }
    dispatch_source_set_timer(timer, start, interval, leeway);
}

static void test_dispatch_source_set_event_handler(dispatch_source_t timer, dispatch_block_t handler)
{
    if (captureReconcile && timer == scheduledTimer) scheduledReconcile = Block_copy(handler);
    if (scriptedNowNs && timer == capturedUnlockTimer) {
        if (unlockTick) Block_release(unlockTick);
        unlockTick = Block_copy(handler);
    }
    dispatch_source_set_event_handler(timer, handler);
}

/* A second listed device whose entry has gone dead, as in a device list Core
   Audio no longer updates: the list reads as a success, this name does not. */
static bool scriptedDeadEntry, scriptedSymphonyUnlisted;
static OSStatus scriptedListError;
enum { ScriptedOtherDevice = 77 };
static unsigned helperExits;

static unsigned scriptedApogeeCount;
static _Thread_local uint64_t scriptedNextRegistry;
static uint64_t scriptedVanishedRegistry;
static bool hd2Recording, independentFixtures;
static IOUSBDeviceInterface245 **fixture_handle(unsigned id);
static struct { uint64_t registry; uint16_t vendor, bcdDevice; CFStringRef name; } scriptedJamDevice;

static unsigned listenerProbeFailures, listenerProbes;
static IOUSBDeviceInterface245 *scriptedHandle;

static OSStatus test_audio_property_size(AudioObjectID device, const AudioObjectPropertyAddress *address,
                                        UInt32 qualifierSize, const void *qualifier, UInt32 *size)
{
    if (!scriptedAudioDevice && !scriptedUSBEnvironment)
        return AudioObjectGetPropertyDataSize(device, address, qualifierSize, qualifier, size);
    if (address->mSelector != kAudioHardwarePropertyDevices) return kAudioHardwareUnknownPropertyError;
    if (scriptedListError) return scriptedListError;
    *size = scriptedAudioDevice ? sizeof scriptedAudioDevice : 0;
    return noErr;
}

static OSStatus test_audio_property(AudioObjectID device, const AudioObjectPropertyAddress *address,
                                   UInt32 qualifierSize, const void *qualifier, UInt32 *size, void *out)
{
    if (!scriptedAudioDevice)
        return AudioObjectGetPropertyData(device, address, qualifierSize, qualifier, size, out);
    if (device == ScriptedOtherDevice && address->mSelector == kAudioObjectPropertyName) {
        if (scriptedDeadEntry) return kAudioHardwareUnknownPropertyError;
        *(CFStringRef *)out = CFRetain(CFSTR("Built-in Output"));
        return noErr;
    }
    switch (address->mSelector) {
    case kAudioHardwarePropertyDevices:
        if (scriptedSymphonyUnlisted) { *(AudioObjectID *)out = ScriptedOtherDevice; return noErr; }
        *(AudioObjectID *)out = scriptedAudioDevice; return noErr;
    case kAudioObjectPropertyName: *(CFStringRef *)out = CFRetain(CFSTR("Symphony I/O")); return noErr;
    case kAudioDevicePropertyTransportType: *(UInt32 *)out = kAudioDeviceTransportTypeUSB; return noErr;
    case kAudioDevicePropertyNominalSampleRate:
        if (scriptedRateUnreadable) return kAudioHardwareNotRunningError;
        *(Float64 *)out = 48000; return noErr;
    case kAudioDevicePropertyDeviceIsRunning: *(UInt32 *)out = 1; return noErr;
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus test_set_audio_property(AudioObjectID device, const AudioObjectPropertyAddress *address,
                                       UInt32 qualifierSize, const void *qualifier, UInt32 size, const void *data)
{
    return scriptedAudioDevice ? noErr : AudioObjectSetPropertyData(device, address, qualifierSize, qualifier, size, data);
}

static OSStatus test_add_audio_listener(AudioObjectID device, const AudioObjectPropertyAddress *address,
                                        AudioObjectPropertyListenerProc callback, void *context)
{
    return scriptedAudioDevice ? noErr : AudioObjectAddPropertyListener(device, address, callback, context);
}

static OSStatus test_remove_audio_listener(AudioObjectID device, const AudioObjectPropertyAddress *address,
                                           AudioObjectPropertyListenerProc callback, void *context)
{
    return scriptedAudioDevice ? noErr : AudioObjectRemovePropertyListener(device, address, callback, context);
}

static OSStatus test_stop_audio(AudioUnit unit)
{
    if (!scriptedAudioDevice) return AudioOutputUnitStop(unit);
    ++scriptedAudioStops;
    return noErr;
}

static OSStatus test_dispose_audio(AudioComponentInstance unit)
{
    return scriptedAudioDevice ? noErr : AudioComponentInstanceDispose(unit);
}

static AudioComponent test_find_audio_component(AudioComponent component, const AudioComponentDescription *desc)
{
    return scriptedAudioDevice ? (AudioComponent)(uintptr_t)1 : AudioComponentFindNext(component, desc);
}

static OSStatus test_new_audio_unit(AudioComponent component, AudioComponentInstance *instance)
{
    if (!scriptedAudioDevice) return AudioComponentInstanceNew(component, instance);
    *instance = (AudioUnit)(uintptr_t)2;
    return noErr;
}

static OSStatus test_set_audio_unit_property(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                                            AudioUnitElement element, const void *data, UInt32 size)
{
    if (!scriptedAudioDevice) return AudioUnitSetProperty(unit, property, scope, element, data, size);
    if (property == kAudioOutputUnitProperty_CurrentDevice) scriptedBoundDevice = *(const AudioObjectID *)data;
    return noErr;
}

static OSStatus test_initialize_audio(AudioUnit unit)
{
    return scriptedAudioDevice ? noErr : AudioUnitInitialize(unit);
}

static OSStatus test_start_audio(AudioUnit unit)
{
    if (!scriptedAudioDevice) return AudioOutputUnitStart(unit);
    ++scriptedAudioStarts;
    return noErr;
}

static io_service_t test_find_usb_service(mach_port_t port, CFDictionaryRef match)
{
    if (!scriptedAudioDevice && !scriptedUSBEnvironment) return IOServiceGetMatchingService(port, match);
    // Explicit buses exercise the product iterator, including same-PID peers.
    if (scriptedApogeeCount) { CFRelease(match); return 0; }
    if (scriptedProductID) {
        const void *value = CFDictionaryGetValue(match, CFSTR(kUSBProductID));
        int product = 0;
        if (!value || !CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &product) ||
            ((uint16_t)product != scriptedProductID && (uint16_t)product != scriptedSecondProductID)) {
            CFRelease(match);
            return 0;
        }
        CFDictionaryRef properties = CFDictionaryGetValue(match, CFSTR(kIOPropertyMatchKey));
        CFStringRef required = properties ? CFDictionaryGetValue(properties, CFSTR("USB Product Name")) : NULL;
        CFStringRef actual = product == 9 ? (scriptedJAM ? CFSTR("Jam") : CFSTR("Symphony I/O : Pro Tools HD"))
                                          : CFSTR("Symphony I/O : Standalone");
        if (required && !CFEqual(required, actual)) {
            CFRelease(match);
            return 0;
        }
    }
    CFRelease(match);
    return scriptedUSBMissing ? 0 : 1;
}

/* The Apogee listing: one iterator and one entry per scripted device. Every
   object handed out must come back through IOObjectRelease. */
enum { ScriptedIterator = 0x7000, ScriptedEntry = 0x7100, ScriptedEntryLimit = 64 };
typedef struct { uint16_t pid; uint32_t location; uint64_t registry; bool noLocation; } ScriptedApogeeEntry;
static ScriptedApogeeEntry scriptedApogee[ScriptedEntryLimit];
// Status and selection can enumerate on a different thread from the USB queue.
static _Thread_local ScriptedApogeeEntry scriptedMatches[ScriptedEntryLimit];
static _Thread_local unsigned scriptedMatchCount, scriptedApogeeNext;
static _Atomic unsigned scriptedApogeeListings, scriptedProductListings;
static _Atomic int scriptedIteratorsOpen, scriptedEntriesOpen;
static bool scriptedListingFails;

static CFStringRef scripted_product_name(ScriptedApogeeEntry entry)
{
    if (scriptedJamDevice.registry && entry.registry == scriptedJamDevice.registry) return scriptedJamDevice.name;
    if (scriptedJAM && entry.pid == 9) return CFSTR("Jam");
    return entry.pid == 9 ? CFSTR("Symphony I/O : Pro Tools HD") : CFSTR("Symphony I/O : Standalone");
}

static bool scripted_entry(io_object_t object)
{
    return object >= ScriptedEntry && object < ScriptedEntry + 256 * ScriptedEntryLimit;
}

static kern_return_t test_usb_registry_id(io_registry_entry_t service, uint64_t *id)
{
    if (!scriptedAudioDevice && !scriptedUSBEnvironment) return IORegistryEntryGetRegistryEntryID(service, id);
    *id = !scripted_entry(service) ? scriptedRegistryID :
          hd2Recording ? (service - ScriptedEntry) / ScriptedEntryLimit :
          scriptedMatches[service - ScriptedEntry].registry;
    return kIOReturnSuccess;
}

static kern_return_t test_release_usb_service(io_object_t service)
{
    if (service == ScriptedIterator) { --scriptedIteratorsOpen; return kIOReturnSuccess; }
    if (scripted_entry(service)) { --scriptedEntriesOpen; return kIOReturnSuccess; }
    return (scriptedAudioDevice || scriptedUSBEnvironment) ? kIOReturnSuccess : IOObjectRelease(service);
}

static kern_return_t test_matching_services(mach_port_t port, CFDictionaryRef match, io_iterator_t *iterator)
{
    if (!scriptedAudioDevice && !scriptedUSBEnvironment) return IOServiceGetMatchingServices(port, match, iterator);
    const void *vendor = CFDictionaryGetValue(match, CFSTR(kUSBVendorID));
    int vid = 0;
    /* macOS matches a USB device on the vendor alone only when the product is
       the wildcard "*"; without it the lookup succeeds and finds nothing
       (seen on hardware with 0.9.46: "no Apogee USB device" with a unit attached). */
    const void *product = CFDictionaryGetValue(match, CFSTR(kUSBProductID));
    int requestedProduct = 0;
    const bool productSpecific = product && CFGetTypeID(product) == CFNumberGetTypeID() &&
        CFNumberGetValue((CFNumberRef)product, kCFNumberIntType, &requestedProduct);
    bool apogee = vendor && CFNumberGetValue((CFNumberRef)vendor, kCFNumberIntType, &vid) && vid == 0x0c60 &&
                  (productSpecific || (product && CFGetTypeID(product) == CFStringGetTypeID() && CFEqual(product, CFSTR("*"))));
    CFDictionaryRef properties = CFDictionaryGetValue(match, CFSTR(kIOPropertyMatchKey));
    CFStringRef required = properties ? CFDictionaryGetValue(properties, CFSTR("USB Product Name")) : NULL;
    if (productSpecific) ++scriptedProductListings;
    else ++scriptedApogeeListings;
    *iterator = 0;
    scriptedMatchCount = 0;
    // The older fixtures describe a bus with two scalars. Neither their
    // synthetic devices nor filtered matches ever replace the scripted bus.
    ScriptedApogeeEntry legacy[] = {
        {scriptedProductID, 0x1000, scriptedRegistryID, false},
        {scriptedSecondProductID, 0x2000, scriptedRegistryID + 1, false}
    };
    const ScriptedApogeeEntry *bus = scriptedApogeeCount ? scriptedApogee : legacy;
    unsigned count = scriptedApogeeCount;
    if (!count && !scriptedUSBMissing && scriptedProductID) count = scriptedSecondProductID ? 2 : 1;
    for (unsigned i = 0; i < count; ++i) {
        if (scriptedJamDevice.registry && bus[i].registry == scriptedJamDevice.registry && vid != scriptedJamDevice.vendor) continue;
        if (productSpecific && (scriptedUSBMissing || bus[i].pid != requestedProduct ||
            (scriptedVanishedRegistry && bus[i].registry == scriptedVanishedRegistry))) continue;
        if (required && !CFEqual(required, scripted_product_name(bus[i]))) continue;
        scriptedMatches[scriptedMatchCount++] = bus[i];
    }
    CFRelease(match);
    if (!apogee || scriptedListingFails) return kIOReturnError;
    if (!scriptedMatchCount) return kIOReturnSuccess;
    scriptedApogeeNext = 0;
    ++scriptedIteratorsOpen;
    *iterator = ScriptedIterator;
    return kIOReturnSuccess;
}

static io_object_t test_iterator_next(io_iterator_t iterator)
{
    if (iterator != ScriptedIterator) return IOIteratorNext(iterator);
    if (scriptedApogeeNext >= scriptedMatchCount) return 0;
    ++scriptedEntriesOpen;
    /* Retained service names must survive a handoff to another thread.
       Only property reads during the walk use the thread-local index. */
    unsigned index = scriptedApogeeNext++;
    uint64_t id = hd2Recording ? scriptedMatches[index].registry : 0;
    assert(id < 256);
    return ScriptedEntry + index + (unsigned)id * ScriptedEntryLimit;
}

static CFTypeRef test_registry_property(io_registry_entry_t entry, CFStringRef key,
                                        CFAllocatorRef allocator, IOOptionBits options)
{
    if (entry == 1 && (scriptedAudioDevice || scriptedUSBEnvironment) &&
        CFEqual(key, CFSTR("kUSBCurrentConfiguration"))) {
        if (scriptedUnconfigured) return NULL;
        int configuration = 1;
        return CFNumberCreate(NULL, kCFNumberIntType, &configuration);
    }
    if (!scripted_entry(entry)) return IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    unsigned i = (entry - ScriptedEntry) % ScriptedEntryLimit;
    int value;
    if (CFEqual(key, CFSTR("USB Product Name"))) return CFRetain(scripted_product_name(scriptedMatches[i]));
    if (CFEqual(key, CFSTR("bcdDevice")) && scriptedJamDevice.registry && scriptedMatches[i].registry == scriptedJamDevice.registry)
        value = scriptedJamDevice.bcdDevice;
    else if (CFEqual(key, CFSTR(kUSBProductID))) value = scriptedMatches[i].pid;
    else if (CFEqual(key, CFSTR("locationID")) && !scriptedMatches[i].noLocation) value = (int)scriptedMatches[i].location;
    else return NULL;
    return CFNumberCreate(NULL, kCFNumberIntType, &value);
}

/* What the helper logs at the level the system log stores. */
static char keptLog[32768];
static size_t keptLength;
static pthread_mutex_t fixtureLock = PTHREAD_MUTEX_INITIALIZER;
static void test_kept_log(const char *line)
{
    pthread_mutex_lock(&fixtureLock);
    int n = snprintf(keptLog + keptLength, sizeof keptLog - keptLength, "%s\n", line);
    if (n > 0 && keptLength + (size_t)n < sizeof keptLog) keptLength += (size_t)n;
    pthread_mutex_unlock(&fixtureLock);
}
#define KEPT_LOG_LINE(text) test_kept_log(text)

static HRESULT test_query_usb_interface(void *self, REFIID iid, LPVOID *out)
{
    (void)self; (void)iid;
    *out = hd2Recording ? fixture_handle((unsigned)scriptedNextRegistry) : &scriptedHandle;
    return S_OK;
}

static IOCFPlugInInterface scriptedPlugin = {.QueryInterface = test_query_usb_interface};
static IOCFPlugInInterface *scriptedPluginHandle = &scriptedPlugin;

static kern_return_t test_create_usb_plugin(io_service_t service, CFUUIDRef type, CFUUIDRef interface,
                                          IOCFPlugInInterface ***plugin, SInt32 *score)
{
    if (!scriptedAudioDevice && !scriptedUSBEnvironment)
        return IOCreatePlugInInterfaceForService(service, type, interface, plugin, score);
    test_usb_registry_id(service, &scriptedNextRegistry);
    *plugin = &scriptedPluginHandle;
    return kIOReturnSuccess;
}

static kern_return_t test_destroy_usb_plugin(IOCFPlugInInterface **plugin)
{
    return (scriptedAudioDevice || scriptedUSBEnvironment) ? kIOReturnSuccess : IODestroyPlugInInterface(plugin);
}

/* XPC crosses a process boundary even with an in-process listener.
   Account for both handoffs explicitly. The fixture publisher finishes
   setting up its bus before delivery, the reader waits for the response
   before inspecting it. No lock spans a callback or an XPC call. */
static _Atomic unsigned requestsInTransit, repliesInTransit;
static dispatch_group_t fixturePeers;
static dispatch_semaphore_t peerGone;
static xpc_connection_t testPeer;
static xpc_handler_t testPeerHandler;
static xpc_object_t testVolumeState;
static xpc_object_t test_create_reply(xpc_object_t message)
{
    if (xpc_dictionary_get_bool(message, "testReply")) return xpc_dictionary_create(NULL, NULL, 0);
    return xpc_dictionary_create_reply(message);
}
static void test_set_event_handler(xpc_connection_t peer, xpc_handler_t handler)
{
    if (peer == testPeer) testPeerHandler = Block_copy(handler);
    else {
        dispatch_group_enter(fixturePeers);
        xpc_connection_set_event_handler(peer, ^(xpc_object_t msg) {
            if (xpc_get_type(msg) == XPC_TYPE_DICTIONARY) assert(atomic_fetch_sub(&requestsInTransit, 1));
            handler(msg);
            if (msg == XPC_ERROR_CONNECTION_INVALID) {
                if (peerGone) dispatch_semaphore_signal(peerGone);
                dispatch_group_leave(fixturePeers);
            }
        });
    }
}
static void test_resume(xpc_connection_t peer)
{
    if (peer != testPeer) xpc_connection_resume(peer);
}
static void test_send_message(xpc_connection_t peer, xpc_object_t message)
{
    if (peer != testPeer) {
        ++repliesInTransit;
        xpc_connection_send_message(peer, message);
        return;
    }
    if (testVolumeState) xpc_release(testVolumeState);
    testVolumeState = xpc_retain(message);
}

#define xpc_connection_set_event_handler test_set_event_handler
#define xpc_connection_resume test_resume
#define xpc_connection_send_message test_send_message
#define xpc_dictionary_create_reply test_create_reply
#define clock_gettime_nsec_np test_monotonic_clock
#define usleep test_usleep
#define dispatch_source_set_timer test_dispatch_source_set_timer
#define dispatch_source_set_event_handler test_dispatch_source_set_event_handler
#define AudioObjectGetPropertyDataSize test_audio_property_size
#define AudioObjectGetPropertyData test_audio_property
#define AudioObjectSetPropertyData test_set_audio_property
#define AudioObjectAddPropertyListener test_add_audio_listener
#define AudioObjectRemovePropertyListener test_remove_audio_listener
#define AudioOutputUnitStop test_stop_audio
#define AudioComponentInstanceDispose test_dispose_audio
#define AudioComponentFindNext test_find_audio_component
#define AudioComponentInstanceNew test_new_audio_unit
#define AudioUnitSetProperty test_set_audio_unit_property
#define AudioUnitInitialize test_initialize_audio
#define AudioOutputUnitStart test_start_audio
#define IOServiceGetMatchingService test_find_usb_service
#define IORegistryEntryGetRegistryEntryID test_usb_registry_id
#define IOObjectRelease test_release_usb_service
#define IOServiceGetMatchingServices test_matching_services
#define IOIteratorNext test_iterator_next
#define IORegistryEntryCreateCFProperty test_registry_property
#define IOCreatePlugInInterfaceForService test_create_usb_plugin
#define IODestroyPlugInInterface test_destroy_usb_plugin
#include "USBProtectionAuthority.h"
#include <sys/stat.h>
#include <assert.h>
/* Exercise the real sender check with this locally signed binary. The
   production requirement must reject the same sender. */
static bool useFixtureRequirement;
static bool fixture_authority(xpc_object_t message)
{
    return useFixtureRequirement ? signed_message_matches(message, CFSTR("identifier \"maestro.pairs.fixture\""))
                                 : signed_maestro_message(message);
}
static bool diskFull, renameFails, wrongOwner;
static int pairReadError;
static ssize_t pair_test_read(int fd, void *data, size_t size)
{
    if (pairReadError) {
        errno = pairReadError;
        pairReadError = 0;
        return -1;
    }
    return read(fd, data, size);
}
static ssize_t pair_test_write(int fd, const void *data, size_t size)
{
    if (diskFull) { errno = ENOSPC; return -1; }
    return write(fd, data, size);
}
static unsigned planAttributeReads;
static int failedPlanSlot = -1;
static ssize_t plan_test_get(int fd, const char *name, void *data, size_t size,
                             uint32_t position, int flags)
{
    ++planAttributeReads;
    char failed[64];
    snprintf(failed,sizeof failed,"com.danielraffel.maestro.restore.%d",failedPlanSlot);
    if (!strcmp(name,failed)) { errno = EIO; return -1; }
    return fgetxattr(fd,name,data,size,position,flags);
}
static bool failPlanSync, failPlanRemove, failPlanTruncate;
static int plan_test_fsync(int fd)
{
    if (failPlanSync) { errno = ENOSPC; return -1; }
    return fsync(fd);
}
static int plan_test_remove(int fd, const char *name, int flags)
{
    if (failPlanRemove) { errno = EIO; return -1; }
    return fremovexattr(fd, name, flags);
}
static int plan_test_set(int fd, const char *name, const void *data, size_t size,
                         uint32_t position, int flags)
{
    if (!size && failPlanTruncate) { errno = EIO; return -1; }
    return fsetxattr(fd, name, data, size, position, flags);
}
static int pair_test_rename(int a, const char *from, int b, const char *to)
{
    if (renameFails) { errno = EIO; return -1; }
    return renameat(a, from, b, to);
}
static int pair_test_stat(int fd, struct stat *st)
{
    int result = fstat(fd, st);
    if (!result && wrongOwner && S_ISREG(st->st_mode)) ++st->st_uid;
    return result;
}
#define fsync plan_test_fsync
#define fgetxattr plan_test_get
#define fremovexattr plan_test_remove
#define fsetxattr plan_test_set
#define read pair_test_read
#define write pair_test_write
#define renameat pair_test_rename
#define fstat pair_test_stat
#define signed_maestro_message fixture_authority
#define PROTECTED_UID geteuid()
static dispatch_block_t nextReplay;
static uint64_t replayDue;
static void test_replay_after(uint64_t delay, dispatch_block_t block)
{
    if (nextReplay) Block_release(nextReplay);
    nextReplay = Block_copy(block);
    replayDue = scriptedNowNs + delay;
}
#define REPLAY_AFTER(delay, block) test_replay_after(delay,block)
static unsigned workersCreated, sleepAcks;
static char workerKey;
static dispatch_queue_t fixture_queue(const char *label, dispatch_queue_attr_t attr)
{
    dispatch_queue_t queue = dispatch_queue_create(label, attr);
    if (!strcmp(label, "com.danielraffel.Maestro.control")) {
        ++workersCreated;
        dispatch_queue_set_specific(queue, &workerKey, queue, NULL);
    }
    return queue;
}
static IOReturn fixture_allow_power(io_connect_t root, long argument)
{
    (void)root; (void)argument;
    ++sleepAcks;
    return kIOReturnSuccess;
}
#define IOAllowPowerChange fixture_allow_power
#define dispatch_queue_create fixture_queue
static dispatch_queue_t check_enqueue(dispatch_queue_t queue);
#define dispatch_async(queue, ...) dispatch_async(check_enqueue(queue), __VA_ARGS__)
#define main maestro_proxy_daemon_main
/* A real exit here would end the suite early and pass it. */
#define HELPER_EXIT() ((void)++helperExits)
#include "MaestroVolumeProxy.c"
#undef dispatch_async
#undef main
#undef IOAllowPowerChange
#undef dispatch_queue_create
#undef fsync
#undef fgetxattr
#undef fremovexattr
#undef fsetxattr
#undef read
#undef write
#undef renameat
#undef fstat
#undef signed_maestro_message
#undef xpc_connection_set_event_handler
#undef xpc_connection_resume
#undef xpc_connection_send_message
#undef xpc_dictionary_create_reply
#undef clock_gettime_nsec_np
#undef usleep
#undef dispatch_source_set_timer
#undef dispatch_source_set_event_handler
#include <assert.h>

static _Atomic int failures;
#define CHECK(condition, message) do { \
    if (!(condition)) { fprintf(stderr, "FAIL: %s\n", message); ++failures; } \
} while (0)

/* Arm only for one request after fencing both workers and discovery. Probe
   at dispatch itself, so moving the unlock past an earlier hook cannot pass. */
static _Atomic(dispatch_queue_t) watchedOwner;
static dispatch_queue_t check_enqueue(dispatch_queue_t queue)
{
    if (queue && queue == watchedOwner) {
        int result = pthread_mutex_trylock(&gControlStatusLock);
        if (!result) pthread_mutex_unlock(&gControlStatusLock);
        CHECK(result == EBUSY, "request enqueue must hold the status lock");
        watchedOwner = NULL;
    }
    return queue;
}

static void check_render(int planar, float left, float right)
{
    enum { frames = 8, channels = MAESTRO_SHM_CHANNELS };
    MaestroAudioShm* shm = calloc(1, sizeof(*shm));
    assert(shm);
    float input[frames * channels];
    float output[frames * channels] = {0};
    /* Different signs and levels expose accidental mixing, channel swaps, and
       normalization, while each channel still has an exact known peak. */
    for (unsigned f = 0; f < frames; ++f)
        for (unsigned ch = 0; ch < channels; ++ch)
            input[f * channels + ch] = (f & 1 ? -1.f : 1.f) * (ch + 1) / 128.f;
    maestro_shm_write_at(shm, 0, input, frames);
    size_t bytes = offsetof(AudioBufferList, mBuffers) +
                   (planar ? channels : 1) * sizeof(AudioBuffer);
    AudioBufferList* buffers = calloc(1, bytes);
    assert(buffers);
    buffers->mNumberBuffers = planar ? channels : 1;
    for (unsigned ch = 0; ch < buffers->mNumberBuffers; ++ch) {
        buffers->mBuffers[ch].mNumberChannels = planar ? 1 : channels;
        buffers->mBuffers[ch].mDataByteSize = sizeof(float) * frames * (planar ? 1 : channels);
        buffers->mBuffers[ch].mData = planar ? output + ch * frames : output;
    }
    AudioTimeStamp timestamp = {0};
    timestamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    AudioUnitRenderActionFlags flags = 0;
    gSwReturnPeakL = gSwReturnPeakR = 0;
    memset(gSwPeak, 0, sizeof(gSwPeak));
    CHECK(render_callback(shm, &flags, &timestamp, 0, frames, buffers) == noErr,
          "render callback succeeds");
    for (unsigned f = 0; f < frames; ++f) {
        for (unsigned ch = 0; ch < channels; ++ch) {
            float actual = output[planar ? ch * frames + f : f * channels + ch];
            float expected = input[f * channels + ch] * (ch == 0 ? left : ch == 1 ? right : 1.f);
            CHECK(fabsf(actual - expected) < 1e-7f,
                  "only channels 1-2 are scaled, without mixing other channels");
        }
    }
    CHECK(fabsf(gSwReturnPeakL - left / 128.f) < 1e-7f &&
          fabsf(gSwReturnPeakR - 2.f * right / 128.f) < 1e-7f,
          "software output meters match rendered stereo samples");
    for (unsigned ch = 2; ch < channels; ++ch)
        CHECK(gSwPeak[ch] == (ch + 1) / 128.f, "channels 3-16 meter peaks unchanged");
    free(buffers);
    free(shm);
}

static UInt32 mock_transport;
static bool mock_transport_readable = true;

static bool mock_transport_query(AudioObjectID device, UInt32 *transportType)
{
    (void)device;
    if (!mock_transport_readable || !transportType) return false;
    *transportType = mock_transport;
    return true;
}

static void check_transport_filter(void)
{
    g_transport_query = mock_transport_query;

    mock_transport = kAudioDeviceTransportTypeUSB;
    mock_transport_readable = true;
    CHECK(device_is_usb(101), "USB transport is accepted");

    mock_transport = kAudioDeviceTransportTypeThunderbolt;
    CHECK(!device_is_usb(102), "Thunderbolt transport is rejected");

    mock_transport = kAudioDeviceTransportTypeVirtual;
    CHECK(!device_is_usb(103), "virtual transport is rejected");

    mock_transport_readable = false;
    CHECK(!device_is_usb(104), "unreadable transport is rejected closed");

    g_transport_query = query_device_transport;
}


/* A second configure of the same enumeration is skipped only inside the
   hold-off, and never for a handle that was not configured at all. */
static void check_reconfigure_holdoff(void)
{
    const uint64_t t = 1000ull * 1000000000ull;
    CHECK(!configured_recently(t, 0), "an unconfigured handle must be configured");
    CHECK(configured_recently(t + 200000000ull, t), "0.2 s after a configure is a repeat");
    CHECK(configured_recently(t + 1000000000ull, t), "1 s after a configure is a repeat");
    CHECK(!configured_recently(t + MAESTRO_RECONFIGURE_HOLDOFF_NS, t),
          "at the hold-off the unit is configured again");
    CHECK(!configured_recently(t - 1, t), "a clock that went backwards must not suppress a configure");
    gConfiguredAtNs = t;
    close_usb_device();
    CHECK(gConfiguredAtNs == 0, "closing the handle must forget the configure");
}

static void check_digital_settings(void)
{
    char path[] = "/tmp/maestro-proxy-digital-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);
    gDigitalStatePath = path;
    const uint8_t spdif = 1, replace = 6, mirror = 3, off = 0, bad = 9;
    /* SymphonyIOOptionBoardType: 8x8 AES 2, 8x8 Optical 3, A16 IP 4, 16x16 6. */
    enum { AES = 2, OPT = 3, AD16 = 4, ADDA16 = 6 };
    CHECK(!digital_has_replay(0) && !digital_has_replay(1),
          "first run: nothing to replay, so no board-type read");
    CHECK(note_digital_write(0x34, 1, &spdif, 1, AD16), "slot 2 S/PDIF format is remembered");
    CHECK(!note_digital_write(0x34, 1, &spdif, 1, AD16), "an unchanged value is not a change");
    CHECK(note_digital_write(0x35, 0, &replace, 1, OPT), "slot 1 Replaces is remembered");
    CHECK(note_digital_write(0x36, 1, &mirror, 1, AD16), "slot 2 Mirrors is remembered");
    CHECK(!note_digital_write(0x36, 0, &off, 1, OPT), "Mirrors Off is not a choice");
    CHECK(!note_digital_write(0x35, 0, &bad, 1, OPT), "out-of-range Replaces is ignored");
    CHECK(!note_digital_write(0x34, 0x10000, &spdif, 1, OPT), "board index must be the whole nValue");
    CHECK(!note_digital_write(0x31, 0, &spdif, 1, OPT), "other commands are not remembered");
    save_digital_state();
    for (int i = 0; i < 3; i++) gSavedDigital[i][0] = gSavedDigital[i][1] = -1;
    gSavedDigitalBoardType[0] = gSavedDigitalBoardType[1] = -1;
    load_digital_state();
    CHECK(gSavedDigital[0][0] == -1 && gSavedDigital[0][1] == 1, "format reloads per board");
    CHECK(gSavedDigital[1][0] == 6 && gSavedDigital[1][1] == -1, "Replaces reloads per board");
    CHECK(gSavedDigital[2][0] == -1 && gSavedDigital[2][1] == 3, "Mirrors reloads per board");
    CHECK(gSavedDigitalBoardType[0] == OPT && gSavedDigitalBoardType[1] == AD16,
          "the card each board's values belong to reloads");

    /* Replaces 6 is Optical 3-4 on the 8x8 it was chosen on and Analog 11-12
       on a 16x16: it goes back only on the same type of card. */
    CHECK(digital_has_replay(0) && digital_has_replay(1), "both boards have something to replay");
    CHECK(digital_replay_allowed(gSavedDigitalBoardType[0], OPT), "same card: replayed");
    CHECK(!digital_replay_allowed(gSavedDigitalBoardType[0], ADDA16), "card swapped: not replayed");
    CHECK(!digital_replay_allowed(gSavedDigitalBoardType[0], AES),
          "8x8 AES/OPT switched to AES: not replayed");
    CHECK(!digital_replay_allowed(gSavedDigitalBoardType[0], -1), "card type unreadable: not replayed");
    CHECK(!digital_replay_allowed(-1, OPT), "values with no known card: not replayed");
    /* The first write to a different card drops what the old one had. */
    CHECK(note_digital_write(0x36, 0, &mirror, 1, ADDA16), "a write to the new card is remembered");
    CHECK(gSavedDigital[1][0] == -1 && gSavedDigital[2][0] == 3 && gSavedDigitalBoardType[0] == ADDA16,
          "the old card's Replaces is forgotten, the new card's Mirrors kept");

    /* A file from before the card types were stored, or a damaged one, is
       ignored whole. */
    FILE *f = fopen(path, "w");
    assert(f);
    fputs("1 1 6 6 3 3\n", f);
    fclose(f);
    for (int i = 0; i < 3; i++) gSavedDigital[i][0] = gSavedDigital[i][1] = -1;
    gSavedDigitalBoardType[0] = gSavedDigitalBoardType[1] = -1;
    load_digital_state();
    CHECK(!digital_has_replay(0) && !digital_has_replay(1), "values without card types are not loaded");
    f = fopen(path, "w");
    assert(f);
    fputs("1 7 9 -1 0 3 3 99\n", f);
    fclose(f);
    load_digital_state();
    CHECK(gSavedDigital[0][0] == 1 && gSavedDigital[0][1] == -1, "an out-of-range format is dropped");
    CHECK(gSavedDigital[1][0] == -1 && gSavedDigital[2][0] == -1 && gSavedDigital[2][1] == 3,
          "out-of-range Replaces and Mirrors Off are dropped");
    CHECK(gSavedDigitalBoardType[0] == OPT && gSavedDigitalBoardType[1] == -1,
          "an unknown card type is dropped, so its board is never replayed");
    for (int i = 0; i < 3; i++) gSavedDigital[i][0] = gSavedDigital[i][1] = -1;
    gSavedDigitalBoardType[0] = gSavedDigitalBoardType[1] = -1;
    unlink(path);
}

static void check_optical_format_gate(void)
{
    /* SymphonyIOOptionBoardType: 0 none, 1 MicPre8, 2 AnalogAES, 3 Optical,
       4 AD16, 5 DA16, 6 ADDA16, 7 2x6; -1 = the read failed. */
    CHECK(!proxy_boot_sends_optical_format(2), "AES card: no optical format");
    for (int t = -1; t <= 7; t++)
        if (t != 2)
            CHECK(proxy_boot_sends_optical_format(t), "every other card, and a failed read, unchanged");
}

static void check_mixer_param_payload(void)
{
    const uint8_t on = 1, off = 0, odd = 7, fader = 48, pan = 64, top = 255;
    CHECK(mixer_param_payload(0xB3, &on, 1) == 1, "mute payload 1 is logged as 1");
    CHECK(mixer_param_payload(0xB3, &off, 1) == 0, "mute payload 0 is logged as 0");
    CHECK(mixer_param_payload(0xB2, &on, 1) == 1, "solo payload 1 is logged as 1");
    CHECK(mixer_param_payload(0xB2, &odd, 1) == 1, "any non-zero solo byte is on");
    CHECK(mixer_param_payload(0xB0, &fader, 1) == 48, "a fader write logs the byte sent");
    CHECK(mixer_param_payload(0xB0, &off, 1) == 0, "a fader at the bottom logs 0, not 'no value'");
    CHECK(mixer_param_payload(0xB1, &pan, 1) == 64, "a pan write logs the byte sent");
    CHECK(mixer_param_payload(0xB1, &top, 1) == 255, "the byte is logged unsigned");
    CHECK(mixer_param_payload(0xB4, &on, 1) == -1, "other requests keep the plain log line");
    CHECK(mixer_param_payload(0xAF, &on, 1) == -1, "other requests keep the plain log line");
    CHECK(mixer_param_payload(0xB3, NULL, 0) == -1, "empty mute payload is not logged as a state");
    CHECK(mixer_param_payload(0xB0, NULL, 0) == -1, "empty fader payload is not logged as a value");
}

/* What a configure leaves on the unit: every audible destination (both I/O
   boards and both headphones) on a USB playback channel, none on a mixer. */
static void check_direct_route_table(void)
{
    uint8_t table[DIRECT_ROUTE_COUNT][2];
    unsigned count = direct_route_table(table);
    CHECK(count == DIRECT_ROUTE_COUNT, "the table has every I/O board and headphone destination");
    bool seen[256] = { false };
    for (unsigned i = 0; i < count; i++) {
        seen[table[i][0]] = true;
        CHECK(!ROUTE_SRC_IS_MIXER(table[i][1]), "no destination is routed from a mixer");
        CHECK(table[i][1] >= 0xC0 && table[i][1] <= 0xCF, "every source is a USB playback channel");
    }
    for (unsigned d = 0x20; d <= 0x3F; d++) CHECK(seen[d], "every I/O board output is written");
    for (unsigned d = 224; d <= 227; d++) CHECK(seen[d], "both headphones' crosspoints are written");
    /* Headphones 1 and 2 play USB 1-2, as the firmware powers on. */
    for (unsigned i = 0; i < count; i++)
        if (table[i][0] >= 224)
            CHECK(table[i][1] == 0xC0 + (table[i][0] & 1), "a headphone plays USB 1-2, left and right");
    CHECK(ROUTE_SRC_IS_MIXER(64) && ROUTE_SRC_IS_MIXER(65) && ROUTE_SRC_IS_MIXER(96) && ROUTE_SRC_IS_MIXER(97)
          && !ROUTE_SRC_IS_MIXER(0xC0) && !ROUTE_SRC_IS_MIXER(0xEC), "the mixer outputs are 64/65 and 96/97");
    CHECK(MAESTRO_HELPER_VERSION >= 2, "the version Maestro asks for says headphones are direct after a configure");
}

/* The volume and mute keys of "Maestro USB": which vendor command and index
   each chosen output gets, the Line-mode no-op, and the kept state. */
static void check_monitor_output(void)
{
    MonitorKeyWrite w = monitor_key_write(MONITOR_OUTPUT_SPEAKERS, false, false);
    CHECK(w.send && w.request == 0x26 && w.nValue == 0, "speakers: a volume key is SpeakerVolume (0x26)");
    w = monitor_key_write(MONITOR_OUTPUT_SPEAKERS, false, true);
    CHECK(w.send && w.request == 0x27 && w.nValue == 0, "speakers: the mute key is SpeakerMute (0x27)");
    w = monitor_key_write(MONITOR_OUTPUT_HP1, false, false);
    CHECK(w.send && w.request == 0x23 && w.nValue == 0, "Headphone 1: a volume key is HeadphoneVolume (0x23) index 0");
    w = monitor_key_write(MONITOR_OUTPUT_HP1, false, true);
    CHECK(w.send && w.request == 0x24 && w.nValue == 0, "Headphone 1: the mute key is HeadphoneMute (0x24) index 0");
    w = monitor_key_write(MONITOR_OUTPUT_HP2, false, false);
    CHECK(w.send && w.request == 0x23 && w.nValue == 1, "Headphone 2: a volume key is HeadphoneVolume (0x23) index 1");
    w = monitor_key_write(MONITOR_OUTPUT_HP2, false, true);
    CHECK(w.send && w.request == 0x24 && w.nValue == 1, "Headphone 2: the mute key is HeadphoneMute (0x24) index 1");
    /* Line mode: the speakers are not moved, a chosen headphone is. */
    CHECK(!monitor_key_write(MONITOR_OUTPUT_SPEAKERS, true, false).send, "speakers in Line mode: a volume key writes nothing");
    w = monitor_key_write(MONITOR_OUTPUT_SPEAKERS, true, true);
    CHECK(w.send && w.request == 0x27 && w.nValue == 0, "speakers in Line mode: the mute key is still SpeakerMute (0x27)");
    w = monitor_key_write(MONITOR_OUTPUT_HP1, true, false);
    CHECK(w.send && w.request == 0x23 && w.nValue == 0, "Headphone 1 in Line mode is still moved");
    w = monitor_key_write(MONITOR_OUTPUT_HP2, true, true);
    CHECK(w.send && w.request == 0x24 && w.nValue == 1, "Headphone 2 in Line mode is still muted");
    /* Anything else is the speakers (the default), never a headphone. */
    w = monitor_key_write(0, false, false);
    CHECK(w.send && w.request == 0x26, "an unknown output is the speakers");
    CHECK(!monitor_output_valid(0) && !monitor_output_valid(4) && monitor_output_valid(1) &&
          monitor_output_valid(2) && monitor_output_valid(3), "outputs 1-3 only");
    /* A configure or recovery puts the kept level on the chosen output; the
       speakers get theirs in Line mode too, as before. */
    w = monitor_restore_write(MONITOR_OUTPUT_SPEAKERS, false);
    CHECK(w.send && w.request == 0x26, "restore: speakers");
    w = monitor_restore_write(MONITOR_OUTPUT_HP2, true);
    CHECK(w.send && w.request == 0x24 && w.nValue == 1, "restore: Headphone 2 mute");

    /* The speaker mode Maestro writes through the helper. */
    uint8_t off = 0, stereo = 2;
    gSpeakerLineMode = false;
    CHECK(note_speaker_mode(0x25, 0, &off, 1) && gSpeakerLineMode, "speaker mode 0 is Line");
    CHECK(!note_speaker_mode(0x25, 0, &off, 1), "the same mode again changes nothing");
    CHECK(!note_speaker_mode(0x26, 0, &stereo, 1) && gSpeakerLineMode, "another command is not a speaker mode");
    CHECK(!note_speaker_mode(0x25, 0, &stereo, 0) && gSpeakerLineMode, "an empty write is not a speaker mode");
    CHECK(note_speaker_mode(0x25, 0, &stereo, 1) && !gSpeakerLineMode, "speaker mode 2 is not Line");

    /* The state file. Its first two numbers are always the speaker's, so a
       helper before version 3 reading it after a downgrade writes the
       speakers their own level and never a headphone's. */
    char text[160];
    VolumeState st = { .speakerAttenuation = 12, .speakerKnown = true, .output = MONITOR_OUTPUT_HP2,
                       .line = true, .targetAttenuation = 37, .targetMuted = true };
    format_volume_state(text, sizeof(text), &st);
    CHECK(strcmp(text, "12 0 3 1 37 1 1 headphones none 0 0 0 0 0 0 0 0\n") == 0, "state line: speaker first, then output, Line, the output's level");
    {
        unsigned oldAtt = 99; int oldMuted = 9;   /* what a version-2 helper reads */
        CHECK(sscanf(text, "%u %d", &oldAtt, &oldMuted) == 2 && oldAtt == 12 && oldMuted == 0,
              "an older helper reads the speaker's level from a file written with a headphone chosen");
    }
    VolumeState back;
    memset(&back, 0, sizeof(back));
    CHECK(parse_volume_state(text, &back) && back.speakerAttenuation == 12 && !back.speakerMuted && back.speakerKnown &&
          back.output == MONITOR_OUTPUT_HP2 && back.line && back.targetAttenuation == 37 && back.targetMuted,
          "state round trip");
    CHECK(parse_volume_state("12 0\n", &back) && back.speakerAttenuation == 12 && back.speakerKnown &&
          back.output == MONITOR_OUTPUT_SPEAKERS && !back.line && back.targetAttenuation == 12 && !back.targetMuted,
          "an older helper's two-number file is the speakers");
    CHECK(parse_volume_state("12 1 1 1 40 0 1\n", &back) && back.output == MONITOR_OUTPUT_SPEAKERS && back.line &&
          back.targetAttenuation == 12 && back.targetMuted, "with the speakers chosen their own level is the output's");
    CHECK(parse_volume_state("12 0 9 1\n", &back) && back.output == MONITOR_OUTPUT_SPEAKERS && !back.line,
          "an output that cannot be one is the speakers, not in Line mode");
    CHECK(parse_volume_state("12 0 2 0\n", &back) && back.output == MONITOR_OUTPUT_SPEAKERS && back.targetAttenuation == 12,
          "a headphone without its own level is not taken: the speakers");
    CHECK(parse_volume_state("12 0 2 0 70 0 1\n", &back) && back.output == MONITOR_OUTPUT_SPEAKERS,
          "a headphone level above 64 is not taken");
    CHECK(parse_volume_state("20 0 2 0 33 0 0\n", &back) && !back.speakerKnown && back.output == MONITOR_OUTPUT_HP1 &&
          back.targetAttenuation == 33, "a speaker level nobody set is marked as such");
    CHECK(!parse_volume_state("65 0 2 0 10 0 1\n", &back), "a speaker attenuation above 64 is refused");
    CHECK(!parse_volume_state("garbage", &back), "a damaged file is refused");
    CHECK(parse_volume_state("12 0 3 1 37 1 1 headphones none 0 0 0 0 0 0 0 99 future\n", &back),
          "state parser ignores extension tokens after known fields");
    CHECK(parse_volume_state("12 0 3 1 37 1 1 headphones none 0 0 0 0 0 0 0 0 0 0 0 99\n", &back),
          "state parser ignores extensions after the follow suffix");

    /* The speaker's level is kept apart while a headphone is chosen. */
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS; gCachedAttenuation = 15; gCachedMuted = true; gHasReceivedVolume = true;
    note_target_level();
    CHECK(gSpeakerAttenuation == 15 && gSpeakerMuted && gHasSpeakerLevel, "with the speakers chosen the kept level is theirs");
    gMonitorOutput = MONITOR_OUTPUT_HP1; gCachedAttenuation = 44; gCachedMuted = false;
    note_target_level();
    CHECK(gSpeakerAttenuation == 15 && gSpeakerMuted, "a headphone's level never becomes the speaker's");
    uint8_t nine = 9, zero = 0, tooMuch = 70;
    CHECK(note_speaker_level(0x26, 0, &nine, 1) && gSpeakerAttenuation == 9, "a speaker level Maestro writes is kept");
    CHECK(note_speaker_level(0x27, 0, &zero, 1) && !gSpeakerMuted, "a speaker mute Maestro writes is kept");
    CHECK(!note_speaker_level(0x23, 0, &nine, 1) && !note_speaker_level(0x26, 1, &nine, 1) &&
          !note_speaker_level(0x26, 0, &tooMuch, 1) && gSpeakerAttenuation == 9 && gCachedAttenuation == 44,
          "nothing else is taken for the speaker level");

    /* With the speakers chosen, a level Maestro writes is also the kept level
       a recovery replays: a louder value the Mac's control set before (the
       linear USB mirror put -36 dB there after Maestro set -52) is replaced. */
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS; gSpeakerLineMode = false;
    gCachedAttenuation = 36; gCachedMuted = false; gHasReceivedVolume = true;
    gSpeakerAttenuation = 52; gSpeakerMuted = false; gHasSpeakerLevel = true;
    uint8_t fiftyTwo = 52, one = 1;
    CHECK(note_speaker_level(0x26, 0, &fiftyTwo, 1) && gCachedAttenuation == 52 && gSpeakerAttenuation == 52,
          "Maestro's speaker level replaces a louder kept level even when the speaker copy already matched");
    note_target_level();
    CHECK(gSpeakerAttenuation == 52 && gCachedAttenuation == 52 && gHasSpeakerLevel,
          "saving does not put the louder level back on the speakers");
    CHECK(!note_speaker_level(0x26, 0, &fiftyTwo, 1), "the same level again changes nothing");
    gHasReceivedVolume = false; gCachedAttenuation = 20;
    CHECK(note_speaker_level(0x26, 0, &fiftyTwo, 1) && gCachedAttenuation == 52 && gHasReceivedVolume,
          "before any key a written level is kept, so a configure uses it and not 20 dB");
    CHECK(note_speaker_level(0x27, 0, &one, 1) && gCachedMuted && gSpeakerMuted, "a speaker mute is kept for a recovery");
    note_target_level();
    CHECK(gSpeakerMuted && gCachedMuted, "and survives a save");
    CHECK(note_speaker_level(0x27, 0, &zero, 1) && !gCachedMuted && !gSpeakerMuted, "an unmute too");
    /* What restore_cached_volume() replays is never louder than the level last set. */
    gStartupVolumeWaitUntilNs = 1000;
    CHECK(startup_volume_refusal_should_report(10, 36) && !startup_volume_refusal_should_report(10, 52),
          "the start-up guard refuses anything louder than the level Maestro set");
    gStartupVolumeWaitUntilNs = 0;
    /* In Line mode the speakers are not the keys' output: the kept level stays. */
    gSpeakerLineMode = true; gCachedAttenuation = 30;
    CHECK(note_speaker_level(0x26, 0, &nine, 1) && gSpeakerAttenuation == 9 && gCachedAttenuation == 30,
          "in Line mode only the speaker copy follows");
    gSpeakerLineMode = false;
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS; gCachedAttenuation = 20; gCachedMuted = false; gHasReceivedVolume = false;
    gSpeakerAttenuation = 20; gSpeakerMuted = false; gHasSpeakerLevel = false;

    /* After the output changed, a volume or mute set is taken only when it is
       the new output's own value, until Maestro has set the Mac's control or
       the wait ran out. */
    uint64_t wait = 0;
    CHECK(slider_set_admitted(100, &wait, 8, 40), "nothing waited for: every set is taken");
    wait = 1000;
    CHECK(!slider_set_admitted(100, &wait, 8, 40) && wait == 1000, "the old output's louder level is not taken for the new output");
    CHECK(!slider_set_admitted(999, &wait, 39, 40) && wait == 1000, "nor one step louder");
    CHECK(slider_set_admitted(200, &wait, 41, 40) && wait == 1000, "turning down is taken at once, and the wait goes on");
    CHECK(slider_set_admitted(200, &wait, 64, 40) && wait == 1000, "down to silence too");
    /* Mute: 1 is muted. */
    CHECK(slider_set_admitted(200, &wait, 1, 0) && wait == 1000, "mute on is taken at once");
    CHECK(!slider_set_admitted(200, &wait, 0, 1) && wait == 1000, "an unmute is not");
    CHECK(slider_set_admitted(500, &wait, 40, 40) && wait == 0, "the new output's own level ends the wait");
    CHECK(slider_set_admitted(501, &wait, 8, 40), "after that a key is taken");
    wait = 1000;
    CHECK(slider_set_admitted(1000, &wait, 8, 40) && wait == 0, "the wait runs out");
    CHECK(MAESTRO_HELPER_VERSION >= 5, "helper carries background front-panel follow");
}

static void test_startup_volume_window(void)
{
    gVolumeWaitUntilNs = gMuteWaitUntilNs = 0;
    gStartupVolumeWaitUntilNs = gStartupMuteWaitUntilNs = 0;
    gCachedAttenuation = 30;
    arm_startup_volume_window(1000);
    CHECK(gStartupVolumeWaitUntilNs == 1000 + STARTUP_WAIT_NS &&
          gStartupMuteWaitUntilNs == 1000 + STARTUP_WAIT_NS,
          "start-up arms both windows for five seconds");
    gVolumeWaitUntilNs = 1000 + STARTUP_WAIT_NS;
    CHECK(!slider_set_admitted(2000, &gVolumeWaitUntilNs, 10, gCachedAttenuation),
          "inside the window a louder restored volume is refused");
    CHECK(startup_volume_refusal_should_report(2000, 10),
          "a refused louder restore is reported back to the plug-in");
    CHECK(startup_volume_refusal_should_report(3000, 5),
          "a second louder restore is still refused during the start-up window");
    gCachedMuted = true;
    CHECK(startup_mute_refusal_should_report(3000, false),
          "a refused start-up unmute is reported back to the plug-in");
    CHECK(!startup_mute_refusal_should_report(3000, true),
          "a start-up mute is not reported as a refusal");
    CHECK(gStartupVolumeWaitUntilNs == 1000 + STARTUP_WAIT_NS,
          "reporting the kept volume does not end the start-up window");
    CHECK(!startup_volume_refusal_should_report(1000 + STARTUP_WAIT_NS, 5) &&
          gStartupVolumeWaitUntilNs == 0,
          "the start-up window ends when its timer expires");
    CHECK(slider_set_admitted(2000, &gVolumeWaitUntilNs, 40, gCachedAttenuation),
          "turning down is taken");
    gMuteWaitUntilNs = 1000 + STARTUP_WAIT_NS;
    CHECK(!slider_set_admitted(2000, &gMuteWaitUntilNs, 0, 1), "an unmute is refused");
    CHECK(slider_set_admitted(1000 + STARTUP_WAIT_NS, &gVolumeWaitUntilNs, 10, gCachedAttenuation),
          "after the window a louder set is taken");
    gVolumeWaitUntilNs = 9000000000ull;
    arm_startup_volume_window(1000);
    CHECK(gVolumeWaitUntilNs == 9000000000ull, "a longer wait already armed is not shortened");
    gVolumeWaitUntilNs = gMuteWaitUntilNs = 0;
    gStartupVolumeWaitUntilNs = gStartupMuteWaitUntilNs = 0;
}

static void test_background_front_panel_follow(void)
{
    uint8_t bytes[12] = { 0, 0, 0xBB, 0x80, 0, 1, 0, 0, 0, 37, 1, 0 };
    FrontPanelPoll poll;
    gUnitIdentity = 42;
    gHeadphones = (HeadphoneBlock){ .identity = 42 };
    gSpeakerModeKnown = true;
    gSpeakerLineMode = false;
    gSpeakerAttenuation = 20;
    gSpeakerMuted = false;
    gHasSpeakerLevel = true;
    gHeadphones.outputs[0].levelKnown = true;
    gHeadphones.outputs[0].attenuation = 20;
    gMonitorOutput = MONITOR_OUTPUT_HP1;
    gCachedAttenuation = 20;
    gCachedMuted = false;
    gVolumeStateDirty = false;
    gQueue = NULL;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll) && poll.selection == 0 &&
          poll.attenuation == 37,
          "0x28 decodes a headphone change");
    CHECK(apply_follow_front_panel_poll(&poll) && gHeadphones.outputs[0].levelKnown &&
          gHeadphones.outputs[0].attenuation == 37 && gCachedAttenuation == 37,
          "a believed headphone change is adopted and moves the selected cache");
    bytes[9] = 20;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll) && apply_follow_front_panel_poll(&poll) &&
          gHeadphones.outputs[0].attenuation == 20,
          "a live level update is followed down even after the popup flag changes");

    bytes[7] = 2; bytes[8] = 3; bytes[9] = 127; bytes[10] = 0;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll) && apply_follow_front_panel_poll(&poll) &&
          gHeadphones.outputs[0].muteKnown && gHeadphones.outputs[0].muted &&
          gCachedMuted,
          "a MicPre selection still applies mute-all while ignoring its gain");
    gHeadphones.outputs[0].muted = false;
    CHECK(apply_follow_front_panel_poll(&poll) && gHeadphones.outputs[0].muted,
          "an identical clear-on-read mute-all pulse is a new event");

    bytes[8] = 2; bytes[9] = 31; bytes[10] = 1;
    gSpeakerLineMode = true;
    gSpeakerAttenuation = 20;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll) && !apply_follow_front_panel_poll(&poll) &&
          gSpeakerAttenuation == 20,
          "speaker level changes are ignored in Line mode");
    gSpeakerLineMode = false;
    gHeadphones.outputs[0].attenuation = 64;
    gHeadphones.outputs[0].levelKnown = true;
    gSpeakerAttenuation = 64;
    bytes[7] = 2; bytes[8] = 3; bytes[9] = 127; bytes[10] = 0;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll), "attenuation-64 pulse parses");
    bool changedAt64 = apply_follow_front_panel_poll(&poll);
    CHECK(!changedAt64, "attenuation 64 skips unknown or silent outputs");
    CHECK(gHeadphones.outputs[0].muted, "attenuation 64 keeps a headphone mute pulse from changing it");

    bytes[7] = 0; bytes[8] = 11; bytes[9] = 127;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll) && poll.selection == 11,
          "the app's accepted selection value 11 does not invalidate the whole reply");

    VolumeState state;
    CHECK(parse_volume_state("12 0\n", &state) && !state.followFrontPanel,
          "old state files default follow off");
    char persisted[160];
    state = (VolumeState){ .speakerAttenuation = 12, .speakerKnown = true,
                           .output = MONITOR_OUTPUT_SPEAKERS, .targetAttenuation = 12,
                           .followFrontPanel = true };
    CHECK(format_volume_state(persisted, sizeof persisted, &state) > 0 &&
          parse_volume_state(persisted, &state) && state.followFrontPanel,
          "the global follow option persists without a unit identity");
    CHECK(parse_volume_state("12 0 1 0 12 0 1 headphones 42 20 1 0 0 20 0 0 0 2 0\n", &state) &&
          !state.followFrontPanel && state.speakerAttenuation == 12 && state.headphones.identity == 42,
          "an invalid follow suffix is ignored: the option is off and the rest of the file is kept");
    {
        /* Residue with plausible first bytes but an impossible flag byte. */
        uint8_t reply[12] = { 0x00, 0x00, 0xBB, 0x80, 0, 0, 0, 0, 0, 30, 0, 0 };
        FrontPanelPoll parsed;
        CHECK(parse_front_panel_poll(reply, sizeof reply, &parsed), "a valid front-panel reply is accepted");
        reply[10] = 2;
        CHECK(!parse_front_panel_poll(reply, sizeof reply, &parsed), "a reply with an impossible popup flag is rejected");
        reply[10] = 0; reply[11] = 7;
        CHECK(!parse_front_panel_poll(reply, sizeof reply, &parsed), "a reply with an impossible meters-cleared flag is rejected");
        /* A helper whose option was never on writes the 0.9.36 line, also
           after Maestro told it the speaker mode. */
        VolumeState legacy = { .speakerAttenuation = 12, .speakerKnown = true,
                               .output = MONITOR_OUTPUT_SPEAKERS, .targetAttenuation = 12,
                               .speakerModeKnown = true };
        char line[160];
        CHECK(format_volume_state(line, sizeof line, &legacy) > 0 &&
              strcmp(line, "12 0 1 0 12 0 1 headphones none 0 0 0 0 0 0 0 0\n") == 0,
              "with the option never on the state line is the 0.9.36 one");
    }
    state = (VolumeState){ .speakerAttenuation = 12, .speakerKnown = true,
                           .output = MONITOR_OUTPUT_SPEAKERS, .targetAttenuation = 12,
                           .followFrontPanel = true };
    state.headphones.identity = 42;
    state.headphones.outputs[1].followMuteChanged = true;
    CHECK(format_volume_state(persisted, sizeof persisted, &state) > 0 &&
          parse_volume_state(persisted, &state) &&
          !state.headphones.outputs[0].followMuteChanged && state.headphones.outputs[1].followMuteChanged,
          "a followed front-panel mute change survives a helper restart");
    CHECK(parse_volume_state("12 0 1 0 12 0 1 headphones 42 20 1 0 0 20 0 0 0 1 1 1 1 0 1 9 9\n", &state) &&
          state.followFrontPanel && state.headphones.outputs[1].followMuteChanged,
          "fields a newer helper appends are ignored");
    char optionDirectory[] = "/tmp/maestro-follow-option-XXXXXX";
    assert(mkdtemp(optionDirectory));
    gVolumeStateDirectory = optionDirectory;
    gFollowFrontPanel = false;
    CHECK(set_follow_front_panel(true) && gFollowFrontPanel,
          "enabling follow persists the option and retains the new value");
    char optionStatePath[PATH_MAX];
    snprintf(optionStatePath, sizeof optionStatePath, "%s/%s", optionDirectory, VOLUME_STATE_NAME);
    unlink(optionStatePath);
    CHECK(mkdir(optionStatePath, 0700) == 0 && !set_follow_front_panel(false) && gFollowFrontPanel,
          "a failed option write reports failure and keeps the previous value");
    rmdir(optionStatePath);
    CHECK(rmdir(optionDirectory) == 0, "follow option test removes its temporary directory");
    gVolumeStateDirectory = VOLUME_STATE_DIR;
    gFollowFrontPanel = false;
    CHECK(gFollowFrontPanelTimer == NULL, "follow timer is absent while the option is off");
    gQueue = dispatch_queue_create("maestro.follow-timer-test", DISPATCH_QUEUE_SERIAL);
    gFollowFrontPanel = true;
    start_follow_front_panel_timer();
    dispatch_source_t timer = gFollowFrontPanelTimer;
    start_follow_front_panel_timer();
    CHECK(timer != NULL && gFollowFrontPanelTimer == timer, "enabling follow creates one timer");
    stop_follow_front_panel_timer();
    CHECK(gFollowFrontPanelTimer == NULL, "disabling follow cancels and releases the timer");
    gFollowFrontPanel = false;
    dispatch_release(gQueue);
    gQueue = NULL;
    const uint64_t now = 100 * NSEC_PER_SEC;
    gUSBDev = (IOUSBDeviceInterface245 **)(uintptr_t)1;
    gFollowFrontPanel = true;
    gHeadphoneMuteChanged[0] = false;
    gHeadphoneMuteFollowChanged[0] = false;
    gVolumeStateDirty = false;
    gUnitIdentity = 42;
    gConfiguredAtNs = now - FRONT_PANEL_FOLLOW_CONFIGURE_HOLDOFF_NS;
    gLockedForPower = false;
    gAppPeerCount = 0; gAppPeerOverflow = false; gLastAppCommandNs = 0;
    gStartupVolumeWaitUntilNs = gStartupMuteWaitUntilNs = gVolumeWaitUntilNs = gMuteWaitUntilNs = 0;
    CHECK(follow_front_panel_tick_allowed(now), "all follow tick gates admit a ready closed-app unit");
    gFollowFrontPanel = false;
    CHECK(!follow_front_panel_tick_allowed(now), "option off has no follow tick");
    gFollowFrontPanel = true; gAppPeerCount = 1;
    CHECK(!follow_front_panel_tick_allowed(now), "an app peer blocks follow");
    gAppPeerCount = 0; gLastAppCommandNs = now - FRONT_PANEL_FOLLOW_APP_QUIET_NS + 1;
    CHECK(!follow_front_panel_tick_allowed(now), "the app command quiet window blocks follow");
    gLastAppCommandNs = 0; gConfiguredAtNs = 0;
    CHECK(!follow_front_panel_tick_allowed(now), "an unconfigured unit blocks follow");
    gConfiguredAtNs = now - FRONT_PANEL_FOLLOW_CONFIGURE_HOLDOFF_NS; gLockedForPower = true;
    CHECK(!follow_front_panel_tick_allowed(now), "sleep power lock blocks follow");
    gLockedForPower = false; gStartupVolumeWaitUntilNs = now + NSEC_PER_SEC;
    CHECK(!follow_front_panel_tick_allowed(now), "startup window blocks follow");
    gStartupVolumeWaitUntilNs = 0; gUSBDev = NULL;
    gUnitIdentity = 0;
    gFollowFrontPanel = false;
    gVolumeStateDirty = false;
}

/* Script the real configure against an IOUSBDeviceInterface245 control endpoint.
   The legacy speaker, clock, board and routing transfers are allowed through;
   every lock, identity, decoy and headphone transfer must match in order. */
typedef struct {
    bool read;
    uint8_t request;
    uint16_t index, length;
    IOReturn status;
    uint8_t bytes[64];
} RestoreTransfer;

static const RestoreTransfer *restoreScript;
static size_t restoreLength, restorePosition;
static bool startupStaysAtZero, strictRestoreScript;
static unsigned startupZeroReads;

/* Endpoint state belongs to an attachment. Tests may swap the endpoint at a
   transfer boundary, independently of the helper's route shadow. */
typedef struct {
    RestoreTransfer trace[680];
    uint16_t values[680];
    uint64_t submittedAt[680];
    uint64_t unit;
    uint8_t cards[2], startup, routes[256], atUnlock[256], residue[64];
    uint8_t hpLevel[2], hpMute[2];
    unsigned hpLevelWrites, hpMuteWrites;
    uint8_t headphones, inserts[8], returns[8], meter;
    bool locked;
    unsigned unlocks, transfers;
    bool selectedDirect[256];
} RestoreEndpoint;
typedef enum { EndNormal, EndTimeout, EndUnplug, EndShort } EndpointResult;
static RestoreEndpoint *endpoint;
static uint8_t echoControlCommand;
static bool controlFirmwareFixture, controlNeverAnswers, controlWedged, metadataOffline;
static uint64_t controlBootEnd;
/* A unit that has just powered on can hold a request made after its first
   answer (two tester reports, 2026-12-17: the first read answered in 1 ms and
   a request 0.4 s and 1.5 s later was held past 150 ms). Cutting a held
   request short leaves the control endpoint refusing everything. */
static uint64_t controlHoldStart, controlHoldEnd;
static bool controlEndpointDead;
static unsigned bootRequests;
static uint32_t transferTimeout;
static EndpointResult (^endpointFault)(IOUSBDevRequest *);
static IOReturn endpoint_control(RestoreEndpoint *unit, IOUSBDevRequest *r)
{
    assert(unit->transfers < sizeof unit->trace / sizeof *unit->trace);
    unit->submittedAt[unit->transfers] = scriptedNowNs;
    unit->values[unit->transfers] = r->wValue;
    RestoreTransfer *trace = &unit->trace[unit->transfers++];
    *trace = (RestoreTransfer){.read = r->bmRequestType == 0xc0, .request = r->bRequest,
                               .index = r->wIndex, .length = r->wLength};
    CHECK((independentFixtures || gControl.dev || !r->wValue || (r->bRequest >= 0xb0 && r->bRequest <= 0xb3) || r->bRequest == 0x20 || r->bRequest == 0x21) && r->wLength <= sizeof trace->bytes, "configure request bounds");
    if (r->wLength > sizeof trace->bytes) return trace->status = kIOReturnError;
    if (!trace->read) memcpy(trace->bytes, r->pData, r->wLength);
    EndpointResult result = endpointFault ? endpointFault(r) : EndNormal;
    uint8_t *bytes = r->pData;
    bool read = r->bmRequestType == 0xc0;
    CHECK(read || r->bmRequestType == 0x40, "vendor device recipient");
    if (result == EndShort) { r->wLenDone = 0; return kIOReturnSuccess; }
    if (result == EndUnplug) return trace->status = kIOReturnNoDevice;
    if (result == EndTimeout) return trace->status = kIOReturnTimeout;
    if (read) {
        if (r->wLength > sizeof unit->residue) return kIOReturnError;
        if (r->bRequest != echoControlCommand) memset(unit->residue, 0, sizeof unit->residue);
        switch (r->bRequest) {
        case 0xc0:
            for (unsigned i = 0; i < 8; ++i)
                unit->residue[7-i] = (uint8_t)(unit->unit >> (8*i));
            break;
        case 0xa0:
            if (r->bRequest != echoControlCommand)
                memcpy(unit->residue, controlFirmwareFixture ? (uint8_t[]){1,6,0x72} : (uint8_t[]){7,2,3}, 3);
            break;
        case 0xa1: if (r->wIndex < 2) unit->residue[0] = unit->cards[r->wIndex]; break;
        case 0xdb: unit->residue[0] = unit->startup; break;
        case 0x23: if (r->wIndex < 2) unit->residue[0]=unit->hpLevel[r->wIndex]; break;
        case 0x24: if (r->wIndex < 2) unit->residue[0]=unit->hpMute[r->wIndex]; break;
        case 0x26: unit->residue[0] = 20; break;
        case 0x28:
            if (r->bRequest != echoControlCommand)
                memcpy(unit->residue, (uint8_t[]){0,0,0xbb,0x80,0,1,0,0,0,20,0,0}, 12);
            break;
        case 0xc8: if (r->wIndex < 8) unit->residue[0] = unit->inserts[r->wIndex]; break;
        case 0xc9: if (r->wIndex < 8) unit->residue[0] = unit->returns[r->wIndex]; break;
        case 0x30: unit->residue[0] = unit->meter; break;
        case 0x54: unit->residue[0] = unit->headphones; break;
        case 0x31: if (r->wIndex < 256) unit->residue[0] = unit->routes[r->wIndex]; break;
        }
        memcpy(bytes, unit->residue, r->wLength);
        memcpy(trace->bytes, bytes, r->wLength);
    } else {
        if (r->bRequest == 0xc8 && r->wIndex < 8) unit->inserts[r->wIndex] = bytes[0];
        if (r->bRequest == 0xc9 && r->wIndex < 8) unit->returns[r->wIndex] = bytes[0];
        if (r->bRequest == 0x54) unit->headphones = bytes[0];
        if (r->bRequest == 0x31) {
            for (unsigned i = 0; i+1 < r->wLength; i+=2) {
                unit->routes[bytes[i]] = bytes[i+1];
                if (bytes[i+1] >= 0xc0 && bytes[i+1] <= 0xcf) unit->selectedDirect[bytes[i]] = true;
            }
        } else if (r->bRequest == 0x23 && r->wIndex < 2) {
            unit->hpLevel[r->wIndex]=bytes[0]; ++unit->hpLevelWrites;
        } else if (r->bRequest == 0x24 && r->wIndex < 2) {
            unit->hpMute[r->wIndex]=bytes[0]; ++unit->hpMuteWrites;
        } else if (r->bRequest == 0xdd && r->wLength == 1) {
            unit->locked = bytes[0] != 0;
            if (!unit->locked) {
                ++unit->unlocks;
                memcpy(unit->atUnlock, unit->routes, sizeof unit->routes);
            }
        }
    }
    r->wLenDone = r->wLength;
    return kIOReturnSuccess;
}

static unsigned failSpeakerReads;   /* the next N 0x26 reads get no answer */
static bool modeChangeOnFailedProbe; /* ...and the unit re-enumerates as Pro Tools HD */
/* A request the unit holds, as one just switched on does (3.3 s on 0xA1 at
   the 2026-12-20 failure). Applied once. */
static uint8_t heldRequest;
static uint64_t heldRequestNs;

typedef struct {
    IOUSBDeviceInterface245 *handle;  /* must be first: this is the IOKit self */
    RestoreEndpoint unit;
    dispatch_queue_t owner;
    uint64_t opened;
    unsigned successful, releases;
    bool live, first, failOpen, silent, noMetadata;
    int hold;
    dispatch_semaphore_t entered, resume;
} FixtureDevice;
static FixtureDevice devices[256];

static IOReturn scripted_control(void *self, IOUSBDevRequest *request)
{
    (void)self;
    CHECK(!independentFixtures || self == &devices[107].handle, "no untimed audio traffic on a control handle");
    if (controlEndpointDead) return kIOReturnNotResponding;
    if (heldRequest && request->bRequest == heldRequest && scriptedNowNs) {
        scriptedNowNs += heldRequestNs;
        heldRequest = 0;
    }
    if (failSpeakerReads && (request->bmRequestType & 0x80) && request->bRequest == VCMD_SPEAKER_VOL) {
        --failSpeakerReads;
        if (modeChangeOnFailedProbe) scriptedProductID = 0x0F;   /* now Pro Tools HD */
        return kIOReturnNotResponding;
    }
    if (controlHoldEnd && scriptedNowNs >= controlHoldStart && scriptedNowNs < controlHoldEnd) {
        uint64_t deadline = scriptedNowNs + (uint64_t)transferTimeout * NSEC_PER_MSEC;
        if (transferTimeout && deadline < controlHoldEnd) {
            controlEndpointDead = true;
            scriptedNowNs = deadline;
            return kIOReturnTimeout;
        }
        scriptedNowNs = controlHoldEnd;
    }
    if (controlBootEnd && (scriptedNowNs < controlBootEnd || controlNeverAnswers || controlWedged)) {
        ++bootRequests;
        CHECK(request->bmRequestType == 0xc0 && request->bRequest == 0xa1 && !request->wIndex &&
              !request->wValue && request->wLength == 1 && !gControl.token,
              "boot receives only a patient slot-zero GET before publication");
        uint64_t deadline = scriptedNowNs + (uint64_t)transferTimeout * NSEC_PER_MSEC;
        if (transferTimeout && deadline < controlBootEnd) controlWedged = true;
        if (controlNeverAnswers || controlWedged) {
            scriptedNowNs = deadline;
            return kIOReturnTimeout;
        }
        scriptedNowNs = controlBootEnd;
    }
    if (metadataOffline && (request->bRequest == 0xc0 || request->bRequest == 0xa0)) return kIOReturnTimeout;
    if (hd2Recording) return endpoint_control(&((FixtureDevice *)self)->unit, request);
    if (endpoint) return endpoint_control(endpoint, request);
    bool read = (request->bmRequestType & 0x80) != 0;
    if (testingDeviceChange && scriptedOpens == 1 && read && request->bRequest == VCMD_SPEAKER_VOL) {
        if (++listenerProbes <= listenerProbeFailures) return kIOReturnNotResponding;
    }
    if (startupStaysAtZero && read && request->bRequest == 0xDB) {
        ++startupZeroReads;
        *(uint8_t *)request->pData = 0;
        request->wLenDone = 1;
        return kIOReturnSuccess;
    }
    if (!strictRestoreScript) switch (request->bRequest) {
    case VCMD_SPEAKER_VOL:
    case VCMD_SPEAKER_MUTE:
    case VCMD_CLOCK_MODE:
    case VCMD_OPTICAL_FORMAT:
    case VCMD_AUDIO_ROUTING:
    case 0xA1:
        if (read) memset(request->pData, 0, request->wLength);
        request->wLenDone = request->wLength;
        return kIOReturnSuccess;
    default: break;
    }
    CHECK(restorePosition < restoreLength, "unexpected transfer in configure");
    if (restorePosition >= restoreLength) return kIOReturnError;
    const RestoreTransfer *next = &restoreScript[restorePosition++];
    CHECK(next->request == request->bRequest && next->read == read &&
          next->index == request->wIndex && request->wValue == 0 &&
          next->length == request->wLength, "configure transfer matches the script");
    if (next->length != request->wLength) return kIOReturnError;
    if (read) memcpy(request->pData, next->bytes, next->length);
    else CHECK(memcmp(request->pData, next->bytes, next->length) == 0, "configure write payload matches");
    request->wLenDone = next->status == kIOReturnSuccess ? next->length : 0;
    return next->status;
}

// Record the service the fixture was actually asked to open. Do not infer
// the destination of a transfer from the helper's advertised token or PID.
typedef struct { unsigned opens, closes, transfers; } HD2Counts;
static HD2Counts hd2Counts[256];
static bool hd2Trace;
static IOUSBDeviceInterface245 **fixture_handle(unsigned id)
{
    assert(id < 256);
    devices[id].handle = scriptedHandle;
    return &devices[id].handle;
}

static dispatch_time_t fixture_deadline(void)
{
    return dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC);
}

static void fixture_hold(FixtureDevice *d, int op)
{
    if (!d->entered || d->hold != op) return;
    d->hold = -1;
    dispatch_semaphore_signal(d->entered);
    assert(!dispatch_semaphore_wait(d->resume, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)));
}
static char hd2Requests[1024], hd2Events[128];
static dispatch_semaphore_t hd2Reading, hd2Release;
static _Atomic bool hd2ReadEnded;

static void hd2_event(char event, unsigned id)
{
    size_t n = strlen(hd2Events);
    snprintf(hd2Events + n, sizeof hd2Events - n, "%c%u ", event, id);
}

static IOReturn scripted_control_timed(void *self, IOUSBDevRequestTO *request)
{
    /* Until the patient slot GET has been answered on this handle, nothing
       else may reach the unit. After it, the helper reads identity and
       firmware and only then publishes the token (the order 0.9.45 shipped). */
    if (hd2Recording) {
        FixtureDevice *d = self;
        unsigned hd2Handle = (unsigned)(d - devices);
        CHECK(d->live && d->owner == dispatch_get_specific(&workerKey), "only the live owner transfers");
        pthread_mutex_lock(&fixtureLock);
        ++hd2Counts[hd2Handle].transfers;
        if (hd2Trace) {
            size_t n = strlen(hd2Requests);
            snprintf(hd2Requests + n, sizeof hd2Requests - n, "%llu %02x %02x %u %u %u %u %u\n",
                     scriptedNowNs / NSEC_PER_SEC, request->bmRequestType, request->bRequest,
                     request->wValue, request->wIndex, request->wLength,
                     request->noDataTimeout, request->completionTimeout);
        }
        pthread_mutex_unlock(&fixtureLock);
        fixture_hold(d, request->bRequest);
        if (independentFixtures && hd2Handle != 107) {
            if (d->first) {
                CHECK(request->bmRequestType == 0xc0 && request->bRequest == 0xa1 && !request->wValue &&
                      !request->wIndex && request->wLength == 1, "each open starts with the patient slot-zero GET");
            }
            uint32_t ms = d->first || scriptedNowNs - d->opened < 30 * NSEC_PER_SEC ? 30000 : 150;
            CHECK(request->noDataTimeout == ms && request->completionTimeout == ms,
                  "both deadlines use this handle's own grace period");
            if (d->silent || (d->noMetadata && (request->bRequest == 0xa0 || request->bRequest == 0xc0)))
                return kIOReturnTimeout;
            d->first = false;
            IOUSBDevRequest r = { .bmRequestType = request->bmRequestType, .bRequest = request->bRequest,
                .wValue = request->wValue, .wIndex = request->wIndex, .wLength = request->wLength, .pData = request->pData };
            IOReturn result = endpoint_control(&d->unit, &r);
            request->wLenDone = r.wLenDone;
            return result;
        }
        if (hd2Reading && hd2Handle == 102 && request->bRequest == 0xa1 && !gControl.token) {
            dispatch_semaphore_signal(hd2Reading);
            dispatch_semaphore_wait(hd2Release, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            hd2ReadEnded = true;
            return kIOReturnTimeout;
        }
    }
    static void *patientHandle;
    const bool patient = request->bRequest == 0xa1 && request->bmRequestType == 0xc0 &&
                         !request->wIndex && !request->wValue && request->wLength == 1;
    if (gControl.dev && !gControl.token && (patient || patientHandle != (void *)gControl.dev)) {
        CHECK(patient, "only the patient slot GET may be sent before it is answered");
        CHECK(request->noDataTimeout == 30000 && request->completionTimeout == 30000,
              "both deadlines allow the unit to boot");
    } else if (gControl.dev && !gControl.token) {
        CHECK(request->bmRequestType == 0xc0 && !request->wIndex && !request->wValue &&
              ((request->bRequest == 0xc0 && request->wLength == 8) ||
               (request->bRequest == 0xa0 && request->wLength == 3)),
              "only identity and firmware reads lie between the answered GET and the token");
        CHECK(request->noDataTimeout == 30000 && request->completionTimeout == 30000,
              "metadata reads follow the first answer at once, so they are patient too");
    } else {
        /* Patient for 30 s after opening, the 150 ms bound afterwards. */
        const uint32_t bound = self == (void *)gControl.dev &&
            test_monotonic_clock(CLOCK_MONOTONIC) - gControl.openedNs < 30 * NSEC_PER_SEC ? 30000 : 150;
        CHECK(request->noDataTimeout == bound && request->completionTimeout == bound,
              "ready control-only transfers are patient just after opening and bounded afterwards");
    }
    IOUSBDevRequest untimed = {
        .bmRequestType = request->bmRequestType, .bRequest = request->bRequest,
        .wValue = request->wValue, .wIndex = request->wIndex,
        .wLength = request->wLength, .pData = request->pData
    };
    transferTimeout = request->completionTimeout;
    IOReturn result = scripted_control(self, &untimed);
    transferTimeout = 0;
    request->wLenDone = untimed.wLenDone;
    if (gControl.dev && !gControl.token && patient)
        patientHandle = result == kIOReturnSuccess && untimed.wLenDone == 1 ? (void *)gControl.dev : NULL;
    if (gControl.token) patientHandle = NULL;
    return result;
}

static bool scriptedOpenUnavailable;
static uint64_t scriptedOpenNs;
static IOReturn scripted_open(void *self)
{
    (void)self;
    if (hd2Recording) {
        FixtureDevice *d = self;
        unsigned id = (unsigned)(d - devices);
        CHECK(!d->live && id == scriptedNextRegistry, "open uses a distinct resolved service");
        d->owner = dispatch_get_specific(&workerKey);
        pthread_mutex_lock(&fixtureLock);
        ++hd2Counts[id].opens;
        hd2_event('+', id);
        pthread_mutex_unlock(&fixtureLock);
        fixture_hold(d, 0);
        if (d->failOpen) return kIOReturnNotReady;
        if (!scriptedOpenUnavailable) {
            d->live = d->first = true;
            d->opened = scriptedNowNs;
            ++d->successful;
        }
    }
    ++scriptedOpens;
    if (scriptedNowNs) scriptedNowNs += scriptedOpenNs;
    return scriptedOpenUnavailable ? kIOReturnNotReady : kIOReturnSuccess;
}
static IOReturn scripted_close(void *self)
{
    (void)self;
    if (hd2Recording) {
        FixtureDevice *d = self;
        unsigned id = (unsigned)(d - devices);
        CHECK(d->live && d->owner == dispatch_get_specific(&workerKey), "close exactly once on owner");
        d->live = false;
        pthread_mutex_lock(&fixtureLock);
        ++hd2Counts[id].closes;
        hd2_event('-', id);
        pthread_mutex_unlock(&fixtureLock);
    }
    ++scriptedCloses;
    return kIOReturnSuccess;
}
static IOReturn scriptedResetResult = kIOReturnError;
static unsigned scriptedResets;
static IOReturn scripted_reset(void *self) { (void)self; ++scriptedResets; return scriptedResetResult; }
static ULONG scripted_release(void *self)
{
    if (hd2Recording) {
        FixtureDevice *d = self;
        CHECK(!d->live && d->owner == dispatch_get_specific(&workerKey), "release follows close on owner");
        ++d->releases;
    }
    return 0;
}
static IOUSBDeviceInterface245 scriptedDevice = {
    .DeviceRequest = scripted_control, .DeviceRequestTO = scripted_control_timed,
    .USBDeviceOpen = scripted_open, .USBDeviceClose = scripted_close, .ResetDevice = scripted_reset,
    .Release = scripted_release
};
static IOUSBDeviceInterface245 *scriptedHandle = &scriptedDevice;

/* A slow configure leaves its unlock owed until audio has run
   (START_UNLOCK_SETTLE_NS). On gQueue: let that time pass and send it, so a
   trace check sees the unlock the unit gets. */
static unsigned startSettlesFinished;
static void finish_start_settle(void)
{
    if (!gUnlockOwed || !gUnlockSettleUntilNs || app_requested_restore_hold()) return;
    ++startSettlesFinished;
    if (scriptedNowNs && scriptedNowNs < gUnlockSettleUntilNs) scriptedNowNs = gUnlockSettleUntilNs;
    else if (!scriptedNowNs) gUnlockSettleUntilNs = 1; /* real clock: already past */
    service_owed_unlock();
}

static void run_configure_script(const RestoreTransfer *script, size_t length)
{
    restoreScript = script;
    restoreLength = length;
    restorePosition = 0;
    gUSBDev = &scriptedHandle;
    uint64_t previousCount = gConfigureCount;
    CHECK(configure_fpga_routing() == 0, "configure took the final unlock");
    finish_start_settle();
    CHECK(gConfigureCount == previousCount + 1, "configure did not re-enter");
    CHECK(restorePosition == length, "configure consumed the whole script");
}

#define READ_ONE(command, index, byte) {true, command, index, 1, kIOReturnSuccess, {byte}}
#define WRITE_ONE(command, index, byte, status) {false, command, index, 1, status, {byte}}
#define LOCK WRITE_ONE(VCMD_PREF_LOAD_LOCK, 0, 1, kIOReturnSuccess)
#define READY READ_ONE(0xDB, 0, 2)
#define UNLOCK WRITE_ONE(VCMD_PREF_LOAD_LOCK, 0, 0, kIOReturnSuccess)
#define VERSION(byte) {true, 0xA0, 5, 3, kIOReturnSuccess, {byte,2,3}}
#define PREFERENCES(byte) {true, 0xDE, 0, 4, kIOReturnSuccess, {byte,0,0,0}}
#define IDENTITY(first, last) {true, 0xC0, 0, 8, kIOReturnSuccess, {first,0,0,0,0,0,0,last}}
#define BELIEVED_IDENTITY(last) IDENTITY(0, last), READY, IDENTITY(0, last)
#define BELIEVED(command, index, byte) \
    READ_ONE(command, index, byte), READY, READ_ONE(command, index, byte)
#define BELIEVED_TWO(command, index) \
    READ_ONE(command, index, 2), READY, VERSION(7), READ_ONE(command, index, 2)
#define UNBELIEVED_ZERO(command, index) READ_ONE(command, index, 0), VERSION(0), PREFERENCES(0)
#define READY_RESIDUE_ZERO(command, index) \
    READ_ONE(command, index, 0), READ_ONE(0xDB, 0, 0), VERSION(0), PREFERENCES(0)
#define RUN_SCRIPT(script) run_configure_script(script, sizeof script / sizeof script[0])

static bool restoreOwedAfterRecovery;

static void test_recovery_then_device_id_change(uint64_t currentRegistryID, unsigned probeFailures,
                                               unsigned expectedProbes, bool reuse)
{
    /* Both recovery and listener fallback run the real lock/configure/unlock. */
#define CONFIGURE LOCK, READY, BELIEVED_IDENTITY(42), UNLOCK
    static const RestoreTransfer script[] = { CONFIGURE, CONFIGURE };
    static const size_t configureLength = sizeof script / sizeof script[0] / 2;
#undef CONFIGURE
    scriptedAudioDevice = 249;
    scriptedBoundDevice = kAudioObjectUnknown;
    scriptedRegistryID = 12;
    scriptedOpens = scriptedCloses = scriptedAudioStops = scriptedAudioStarts = 0;
    gUSBDev = &scriptedHandle;
    gBoundDeviceID = scriptedAudioDevice;
    gOutputUnit = (AudioUnit)(uintptr_t)1;
    gAudioRing = calloc(1, sizeof *gAudioRing);
    assert(gAudioRing);
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
    gFollowFrontPanel = false;
    gRecoveryDisarmed = 0;
    gLastRecoveryAttempt = 0;
    restoreScript = script;
    restoreLength = sizeof script / sizeof script[0];
    restorePosition = 0;
    const uint64_t configures = gConfigureCount;
    failSpeakerReads = 1;   /* the first look after the pause gets no answer */
    scriptedResets = 0;
    dispatch_sync(gQueue, ^{
        CHECK(try_recover_usb(true) == 0 && restorePosition == configureLength &&
              scriptedOpens == 1 && scriptedCloses == 1 && gConfigureCount == configures + 1,
              "recovery reopens the unit and configures it once");
        CHECK(scriptedResets == 0, "recovery never resets the unit's USB port");
        CHECK(scriptedAudioStops == 0 && gBoundDeviceID == 249,
              "recovery leaves the running AudioUnit alone");
        scriptedAudioDevice = 254;
        scriptedRegistryID = currentRegistryID;
        listenerProbeFailures = probeFailures;
        listenerProbes = 0;
        /* As if recovery's configure could not put a headphone level back. */
        if (restoreOwedAfterRecovery) gHeadphoneLevelRestorePending[0] = true;
        testingDeviceChange = true;
    });
    devices_changed_callback(kAudioObjectSystemObject, 0, NULL, NULL);
    dispatch_sync(gQueue, ^{});
    CHECK(gBoundDeviceID == 254 && scriptedBoundDevice == 254 &&
          scriptedAudioStops == 1 && scriptedAudioStarts == 1 && gOutputUnit,
          "listener rebinds the AudioUnit to the new HAL device ID");
    CHECK(listenerProbes == expectedProbes, "listener probes only the matching enumeration and retries failures");
    CHECK(scriptedCloses == (reuse ? 1u : 2u) && scriptedOpens == scriptedCloses,
          "listener keeps a healthy handle and closes/reopens otherwise");
    CHECK(restorePosition == configureLength * (reuse ? 1u : 2u) &&
          gConfigureCount == configures + (reuse ? 1u : 2u),
          "listener avoids a second lock/configure/unlock only for a healthy matching enumeration");

    testingDeviceChange = false;
    unregister_rate_listener();
    stop_audio_output();
    close_usb_device();
    gBoundDeviceID = kAudioObjectUnknown;
    free(gAudioRing);
    gAudioRing = NULL;
    scriptedAudioDevice = kAudioObjectUnknown;
}

/* 2026-12-20: one transfer failed with a bus transaction error; the port
   reset that followed stopped audio and the unit never answered again. A unit
   that answers after a pause keeps what it holds: no reset, no reopen, no
   configure. */
static void test_recovery_transient_no_reset(void)
{
    gQueue = dispatch_queue_create("maestro.recovery-transient-test", DISPATCH_QUEUE_SERIAL);
    scriptedAudioDevice = 249;
    scriptedOpens = scriptedCloses = scriptedResets = 0;
    failSpeakerReads = 0;
    gUSBDev = &scriptedHandle;
    gRecoveryDisarmed = 0;
    gLastRecoveryAttempt = 0;
    gRecoveryFailures = 2;
    scriptedRegistryID = 12;
    gUSBRegistryID = 12;
    const uint64_t configures = gConfigureCount;
    dispatch_sync(gQueue, ^{
        CHECK(try_recover_usb(true) == 0, "a unit that answers after a pause is recovered");
    });
    CHECK(scriptedResets == 0 && scriptedOpens == 0 && scriptedCloses == 0,
          "a transient failure neither resets nor reopens the unit");
    CHECK(gConfigureCount == configures, "a transient failure configures nothing again");
    CHECK(gRecoveryFailures == 0 && gUSBDev == &scriptedHandle, "the handle is kept and the failure count cleared");
    /* A different enumeration answering is not this handle's unit: reopen. */
    scriptedRegistryID = 13;
    gLastRecoveryAttempt = 0;
    scriptedOpenUnavailable = true;      /* the reopen itself is not under test */
    scriptedNowNs = 1000 * NSEC_PER_SEC; /* fake the back-off sleeps */
    dispatch_sync(gQueue, ^{
        CHECK(try_recover_usb(true) == -1, "an answer from another enumeration is not taken as recovery");
    });
    CHECK(scriptedResets == 0 && scriptedOpens == 5, "it reopens instead, still without a reset");
    scriptedOpenUnavailable = false;
    scriptedNowNs = 0;
    gRecoveryFailures = 0;
    gUSBRegistryID = 0;
    scriptedRegistryID = 0;
    gUSBDev = NULL;
    scriptedAudioDevice = kAudioObjectUnknown;
    dispatch_release(gQueue);
}

/* 2026-12-20 (tester diagnostics): the unit left USB Audio for Pro Tools HD
   mode during recovery; the helper looked for USB Audio for 12 s more. With
   Core Audio no longer listing it, recovery hands over at once. */
static void test_recovery_mode_change_hands_over(void)
{
    gQueue = dispatch_queue_create("maestro.recovery-mode-test", DISPATCH_QUEUE_SERIAL);
    scriptedAudioDevice = 249;
    scriptedOpens = scriptedCloses = scriptedResets = 0;
    failSpeakerReads = 1;
    modeChangeOnFailedProbe = true;
    gUSBDev = &scriptedHandle;
    gRecoveryDisarmed = 0;
    gLastRecoveryAttempt = 0;
    gRecoveryFailures = 0;
    const uint64_t configures = gConfigureCount;
    const uint64_t started = scriptedNowNs = 1000 * NSEC_PER_SEC;
    dispatch_sync(gQueue, ^{
        CHECK(try_recover_usb(true) == -1, "a unit that changed mode is not recovered as USB Audio");
    });
    CHECK(scriptedResets == 0 && scriptedOpens == 0 && gUSBDev == NULL && gConfigureCount == configures,
          "recovery closes the handle, opens nothing and configures nothing");
    CHECK(scriptedNowNs - started < 1 * NSEC_PER_SEC, "recovery hands over without the reopen back-off");
    CHECK(gRecoveryFailures == 0, "a mode change is not a failed recovery");
    modeChangeOnFailedProbe = false;
    scriptedProductID = 0;
    scriptedNowNs = 0;
    scriptedAudioDevice = kAudioObjectUnknown;
    dispatch_release(gQueue);
}

static void test_recovery_rebind(void)
{
    char directory[] = "/tmp/maestro-recovery-rebind-XXXXXX";
    assert(mkdtemp(directory));
    gVolumeStateDirectory = directory;
    gQueue = dispatch_queue_create("maestro.recovery-rebind-test", DISPATCH_QUEUE_SERIAL);
    test_recovery_then_device_id_change(12, 0, 1, true);
    test_recovery_then_device_id_change(12, 1, 2, true);
    test_recovery_then_device_id_change(13, 0, 0, false);
    test_recovery_then_device_id_change(12, 2, 2, false);   /* one retry, then the 0.9.37 path */
    test_recovery_then_device_id_change(0, 0, 0, false);
    /* A headphone restore still owed: the second configure is its retry. */
    restoreOwedAfterRecovery = true;
    test_recovery_then_device_id_change(12, 0, 0, false);
    restoreOwedAfterRecovery = false;
    dispatch_release(gQueue);
    gQueue = NULL;
    char path[sizeof directory + sizeof VOLUME_STATE_NAME + 1];
    snprintf(path, sizeof path, "%s/%s", directory, VOLUME_STATE_NAME);
    unlink(path);
    CHECK(rmdir(directory) == 0, "recovery rebind test removes its temporary directory");
    gVolumeStateDirectory = VOLUME_STATE_DIR;
}

static void test_scripted_front_panel_read(void)
{
    static const RestoreTransfer valid[] = {
        READ_ONE(0xDB, 0, 2),
        {true, 0x28, 1, 12, kIOReturnSuccess, {0, 0, 0xBB, 0x80, 0, 1, 0, 0, 0, 37, 1, 0}}
    };
    restoreScript = valid;
    restoreLength = sizeof valid / sizeof valid[0];
    restorePosition = 0;
    gUSBDev = &scriptedHandle;
    uint8_t bytes[12];
    CHECK(read_front_panel_poll(bytes, sizeof bytes) && restorePosition == 2,
          "a poll uses one decoy and exactly one consuming 0x28 read");
    FrontPanelPoll poll;
    CHECK(parse_front_panel_poll(bytes, sizeof bytes, &poll) && poll.attenuation == 37,
          "the scripted 0x28 payload passes validation");

    static const RestoreTransfer residue[] = {
        READ_ONE(0xDB, 0, 2),
        {true, 0x28, 1, 12, kIOReturnSuccess, {2, 0, 0xBB, 0x80, 0, 1, 0, 0, 0, 37, 1, 0}}
    };
    restoreScript = residue;
    restoreLength = sizeof residue / sizeof residue[0];
    restorePosition = 0;
    CHECK(!read_front_panel_poll(bytes, sizeof bytes) && restorePosition == 2,
          "a residue reply is rejected without a second 0x28 read");
    gUSBDev = NULL;
}

static void test_scripted_follow_tick(void)
{
    const uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    const uint64_t configureCount = gConfigureCount;
    gUSBDev = &scriptedHandle;
    gUnitIdentity = 42;
    gFollowFrontPanel = true;
    gFollowHelperStartNs = 0;
    gConfiguredAtNs = now - FRONT_PANEL_FOLLOW_CONFIGURE_HOLDOFF_NS - 1;
    gLockedForPower = false;
    gAppPeerCount = 0;
    gAppPeerOverflow = false;
    gLastAppCommandNs = 0;
    gStartupVolumeWaitUntilNs = gStartupMuteWaitUntilNs = 0;
    gVolumeWaitUntilNs = gMuteWaitUntilNs = 0;
    gFollowPollBackoffUntilNs = 0;
    gFollowPollBackoffNs = NSEC_PER_SEC;

    /* After enabling follow, the first tick settles an unknown speaker mode
       before consuming the clear-on-read poll. */
    gSpeakerModeKnown = false;
    gSpeakerLineMode = false;
    gHeadphoneRestoreReady = false;
    gSpeakerAttenuation = 20;
    gHasSpeakerLevel = true;
    static const RestoreTransfer modeThenPoll[] = {
        READ_ONE(VCMD_SPEAKER_MODE, 0, 2), VERSION(0), READ_ONE(VCMD_SPEAKER_MODE, 0, 2),
        READ_ONE(0xDB, 0, 2),
        {true, 0x28, 1, 12, kIOReturnSuccess, {0, 0, 0xBB, 0x80, 0, 1, 0, 0, 2, 37, 0, 0}}
    };
    restoreScript = modeThenPoll;
    restoreLength = sizeof modeThenPoll / sizeof modeThenPoll[0];
    restorePosition = 0;
    follow_front_panel_tick();
    CHECK(restorePosition == restoreLength && gSpeakerModeKnown && gSpeakerAttenuation == 37,
          "an enabled follow tick reads an unknown speaker mode before following its level");

    static const RestoreTransfer failed[] = {
        {true, 0xDB, 0, 1, kIOReturnError, {0}}
    };
    for (uint64_t expected = 2; expected <= 8; expected *= 2) {
        restoreScript = failed;
        restoreLength = sizeof failed / sizeof failed[0];
        restorePosition = 0;
        gFollowPollBackoffUntilNs = 0;
        follow_front_panel_tick();
        CHECK(gFollowPollBackoffNs == expected * NSEC_PER_SEC,
              "a failed follow tick doubles its 1, 2, 4, 8 second backoff");
    }
    CHECK(gConfigureCount == configureCount,
          "a failed follow tick never recovers or configures the unit");

    static const RestoreTransfer valid[] = {
        READ_ONE(0xDB, 0, 2),
        {true, 0x28, 1, 12, kIOReturnSuccess, {0, 0, 0xBB, 0x80, 0, 1, 0, 0, 0, 37, 1, 0}}
    };
    restoreScript = valid;
    restoreLength = sizeof valid / sizeof valid[0];
    restorePosition = 0;
    gFollowPollBackoffUntilNs = 0;
    follow_front_panel_tick();
    CHECK(restorePosition == 2 && gFollowPollBackoffNs == NSEC_PER_SEC,
          "a successful follow tick uses one decoy plus one consuming 0x28 and resets backoff");
    CHECK(gConfigureCount == configureCount,
          "a successful follow tick applies notes without recovery or configure");

    gUnitIdentity = 0;
    CHECK(!follow_front_panel_tick_allowed(now), "an unknown identity blocks a follow tick");
    gUnitIdentity = 42;
    gFollowHelperStartNs = now;
    CHECK(!follow_front_panel_tick_allowed(now), "the ten-second helper start holdoff blocks a follow tick");
    gFollowHelperStartNs = 0;
    gUSBDev = NULL;
    gFollowFrontPanel = false;
}

static HeadphoneConfiguration configuration(uint64_t identity)
{
    return (HeadphoneConfiguration){identity, gHelperInstance, gConfigureCount};
}

static void test_followed_unmute_survives_connect_mute(void)
{
    char directory[] = "/tmp/maestro-follow-connect-XXXXXX";
    assert(mkdtemp(directory));
    gVolumeStateDirectory = directory;
    gUSBDev = &scriptedHandle;
    gUnitIdentity = 42;
    gHelperInstance = 77;
    gConfigureCount = 9;
    gFollowFrontPanel = true;
    gHeadphones = (HeadphoneBlock){ .identity = 42, .outputs = {
        {.muted = false, .muteKnown = true, .followMuteChanged = true}
    }};
    gHeadphones.outputs[0].attenuation = 50;
    gHeadphones.outputs[0].levelKnown = true;
    gHeadphoneLevelRestorePending[0] = true;
    FrontPanelPoll louder = { .selection = 0, .attenuation = 30 };
    apply_follow_front_panel_poll(&louder);
    CHECK(gHeadphones.outputs[0].attenuation == 50 && gHeadphoneLevelRestorePending[0],
          "a followed louder headphone level cannot replace a pending quieter restore");
    gHeadphoneMuteRestorePending[0] = true;
    gHeadphones.outputs[0].muted = true;
    FrontPanelPoll unmute = { .selection = 0, .attenuation = 50, .muteAll = 1 };
    apply_follow_front_panel_poll(&unmute);
    CHECK(gHeadphones.outputs[0].muted && gHeadphoneMuteRestorePending[0],
          "a followed headphone unmute cannot replace a pending mute restore");
    gHeadphoneLevelRestorePending[0] = false;
    gHeadphoneMuteRestorePending[0] = false;
    gHeadphones.outputs[0].muted = false;
    gHeadphones.outputs[0].followMuteChanged = true;
    restoreScript = NULL;
    restoreLength = restorePosition = 0;
    CHECK(mute_headphone_at_connect(configuration(42), 0) == HELPER_STATUS_FOLLOW_UNMUTED &&
          restorePosition == 0,
          "a followed unmute refuses the app's guarded connect mute without a USB write");
    CHECK(note_headphone_state(configuration(42), 0, false, 0, true, false, true) == 0 &&
          !gHeadphones.outputs[0].followMuteChanged,
          "the app's unmuted connect seed adopts the followed value and clears its flag");
    close_usb_device();
    char statePath[PATH_MAX];
    snprintf(statePath, sizeof statePath, "%s/%s", directory, VOLUME_STATE_NAME);
    unlink(statePath);
    CHECK(rmdir(directory) == 0, "follow connect test removes its temporary directory");
    gVolumeStateDirectory = VOLUME_STATE_DIR;
    gFollowFrontPanel = false;
}

static void open_test_peer(void)
{
    fixturePeers = dispatch_group_create();
    gQueue = dispatch_queue_create("maestro.test-peer", DISPATCH_QUEUE_SERIAL);
    /* An opaque retainable token. The wrappers give it a handler and
       capture sends without starting a real XPC connection. */
    testPeer = (xpc_connection_t)xpc_dictionary_create(NULL, NULL, 0);
    assert(testPeer);
    handle_peer(testPeer);
    assert(testPeerHandler);
    dispatch_sync(gQueue, ^{});  /* registration precedes direct fixture work */
}

static void send_test_event(xpc_object_t event)
{
    testPeerHandler(event);
    xpc_release(event);
    dispatch_sync(gQueue, ^{});
}

static void drain_fixture_peers(void)
{
    assert(!dispatch_group_wait(fixturePeers, fixture_deadline()));
    dispatch_sync(gQueue, ^{});
    CHECK(!requestsInTransit && !repliesInTransit, "all fixture messages delivered");
}

static void close_test_peer(void)
{
    drain_fixture_peers();
    dispatch_release(fixturePeers);
    if (testPeer && gQueue) dispatch_sync(gQueue, ^{ peer_record_remove(testPeer); });
    /* Let the production save timer drain before releasing this queue and
       reusing the state globals in another test. */
    dispatch_semaphore_t drained = dispatch_semaphore_create(0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 210 * NSEC_PER_MSEC), gQueue, ^{
        dispatch_semaphore_signal(drained);
    });
    assert(dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
    dispatch_release(drained);
    dispatch_release(gQueue);
    gQueue = NULL;
    gAudioPluginPeer = NULL;
    if (testVolumeState) xpc_release(testVolumeState);
    testVolumeState = NULL;
    Block_release(testPeerHandler);
    testPeerHandler = NULL;
    xpc_release(testPeer);
    testPeer = NULL;
}

static void test_peer_classification(void)
{
    gFollowFrontPanel = true;
    open_test_peer();
    dispatch_sync(gQueue, ^{});
    xpc_object_t meter = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(meter, "command", "getSoftwareMeterLevels");
    send_test_event(meter);
    xpc_object_t version = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(version, "command", "helperVersion");
    send_test_event(version);
    xpc_object_t toggle = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(toggle, "command", "setFollowFrontPanel");
    xpc_dictionary_set_bool(toggle, "enabled", true);
    send_test_event(toggle);
    PeerRecord *app = peer_record_find(testPeer);
    CHECK(app && app->appOnlySeen && !app->plugin && gAppPeerCount == 1,
          "the app's meter, version and follow commands keep its peer fail-closed");
    dispatch_sync(gQueue, ^{ peer_record_remove(testPeer); });
    close_test_peer();

    open_test_peer();
    dispatch_sync(gQueue, ^{});
    mark_peer_command(testPeer, true, false);
    mark_peer_command(testPeer, true, true);
    dispatch_sync(gQueue, ^{});
    PeerRecord *plugin = peer_record_find(testPeer);
    CHECK(plugin && plugin->pluginHandshakeSeen && plugin->plugin && gAppPeerCount == 0,
          "the four-command handshake proves a plugin peer only after requestAudioShmem");
    mark_peer_command(testPeer, false, false);
    dispatch_sync(gQueue, ^{});
    CHECK(plugin && plugin->appOnlySeen && !plugin->plugin && gAppPeerCount == 1,
          "a later non-plugin command permanently returns the peer to the app set");
    dispatch_sync(gQueue, ^{ peer_record_remove(testPeer); });
    close_test_peer();
    gFollowFrontPanel = false;
}

static xpc_object_t test_restore_command(const char *command)
{
    xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(msg, "command", command);
    xpc_dictionary_set_bool(msg, "testReply", true);
    return msg;
}

static void enroll_restore_peer(bool enabled)
{
    xpc_object_t request = test_restore_command("holdUnlockForRestore");
    xpc_dictionary_set_bool(request, "enabled", enabled);
    send_test_event(request);
    CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == 0, "enrollment is acknowledged");
}

static bool send_restore_release(void)
{
    send_test_event(test_restore_command("releaseUnlockAfterRestore"));
    CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == 0, "release command returns its owed state");
    return xpc_dictionary_get_bool(testVolumeState, "unlockOwed");
}

static void send_legacy_unlock(void)
{
    const uint8_t unlock = 0;
    xpc_object_t request = test_restore_command("setProperty");
    xpc_dictionary_set_uint64(request, "bRequest", VCMD_PREF_LOAD_LOCK);
    xpc_dictionary_set_data(request, "data", &unlock, sizeof unlock);
    send_test_event(request);
    CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == 0, "legacy unlock is answered OK");
}

static void tick_owed_unlock(void)
{
    assert(gUnlockTimer && unlockTick);
    dispatch_sync(gQueue, unlockTick);
}

#define OUTPUT(dest, source) {false, 0x31, 0, 2, kIOReturnSuccess, {dest, source}}
#define DIRECT_OUTPUTS(base) \
    OUTPUT(base, 192), OUTPUT(base+1, 193), OUTPUT(base+2, 194), OUTPUT(base+3, 195), \
    OUTPUT(base+4, 196), OUTPUT(base+5, 197), OUTPUT(base+6, 198), OUTPUT(base+7, 199), \
    OUTPUT(base+8, 200), OUTPUT(base+9, 201), OUTPUT(base+10, 202), OUTPUT(base+11, 203), \
    OUTPUT(base+12, 204), OUTPUT(base+13, 205), OUTPUT(base+14, 206), OUTPUT(base+15, 207)
static const RestoreTransfer legacy[] = {
        READ_ONE(VCMD_SPEAKER_VOL, 0, 20), LOCK,
        WRITE_ONE(VCMD_SPEAKER_VOL, 0, 20, kIOReturnSuccess),
        WRITE_ONE(VCMD_SPEAKER_MUTE, 0, 0, kIOReturnSuccess),
        {false, VCMD_CLOCK_MODE, 0, 4, kIOReturnSuccess, {1,1,0,0}},
        READ_ONE(0xA1, 0, 0), WRITE_ONE(VCMD_OPTICAL_FORMAT, 0, 0, kIOReturnSuccess),
        READ_ONE(0xA1, 1, 0), WRITE_ONE(VCMD_OPTICAL_FORMAT, 1, 0, kIOReturnSuccess),
        DIRECT_OUTPUTS(32), DIRECT_OUTPUTS(48),
        OUTPUT(224, 192), OUTPUT(225, 193), OUTPUT(226, 192), OUTPUT(227, 193),
        READY, BELIEVED_IDENTITY(42), UNLOCK
    };
#undef DIRECT_OUTPUTS
#undef OUTPUT

/* 2026-12-20: a unit just switched on held configure's first board read for
   3.3 s, configure unlocked it as Maestro connected, audio started 90 ms
   later and Maestro's first clock read wedged endpoint 0. A slow configure
   now leaves the unit locked until audio has run START_UNLOCK_SETTLE_NS. */
static void slow_configure(void)
{
    restoreScript = legacy;
    restoreLength = sizeof legacy / sizeof *legacy - 1;   /* everything but the unlock */
    restorePosition = 0;
    heldRequest = 0xA1;
    heldRequestNs = 3300 * NSEC_PER_MSEC;
    strictRestoreScript = true;
    dispatch_sync(gQueue, ^{
        unregister_rate_listener();
        stop_audio_output();
        gAudioStartedNs = 0;
        close_usb_device();
        init_usb_hardware();
    });
    strictRestoreScript = false;
    heldRequest = 0;
}

static void test_slow_configure_holds_unlock_through_audio_start(void)
{
    static const RestoreTransfer unlock[] = {UNLOCK};
    enroll_restore_peer(false);

    /* No app enrolled: the unlock waits for the settle, then goes once. */
    slow_configure();
    CHECK(restorePosition == restoreLength && gUnlockOwed && gUnlockSettleUntilNs && gUnlockTimer,
          "a slow configure keeps the unit locked through the audio start");
    CHECK(gUnlockSettleUntilNs >= scriptedNowNs + START_UNLOCK_SETTLE_NS - NSEC_PER_SEC,
          "the settle runs about 2 s from configure's end");
    /* Audio that starts late (Core Audio restarting) moves the settle. */
    scriptedNowNs += 3 * NSEC_PER_SEC;
    if (!gAudioRing) gAudioRing = calloc(1, sizeof *gAudioRing);
    assert(gAudioRing);
    dispatch_sync(gQueue, ^{ stop_audio_output(); start_audio_output(gAudioRing); });
    CHECK(gAudioStartedNs && gUnlockSettleUntilNs == gAudioStartedNs + START_UNLOCK_SETTLE_NS,
          "the settle counts from the audio start");
    const uint64_t settle = gUnlockSettleUntilNs;
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    scriptedNowNs = settle - 1;
    tick_owed_unlock();
    CHECK(gUnlockOwed && restorePosition == 0, "no unlock before audio has run");
    send_legacy_unlock();
    CHECK(gUnlockOwed && restorePosition == 0, "an unenrolled app's unlock during the settle is deferred");
    scriptedNowNs = settle;
    tick_owed_unlock();
    CHECK(!gUnlockOwed && restorePosition == 1 && !gUnlockTimer && !gUnlockSettleUntilNs,
          "after the settle the unlock is sent once");

    /* Maestro enrolls during the settle (it connected about 0.5 s before
       configure ended): its restore hold takes over. */
    slow_configure();
    enroll_restore_peer(true);
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    scriptedNowNs = gUnlockSettleUntilNs;
    tick_owed_unlock();
    CHECK(gUnlockOwed && restorePosition == 0, "a late enrollment keeps the unit locked for the restore");
    CHECK(!send_restore_release() && restorePosition == 1 && !gUnlockOwed,
          "the app's release after its restore unlocks");

    /* A release that comes during the settle counts as done for the app and
       is sent once audio has run. */
    enroll_restore_peer(false);
    slow_configure();
    enroll_restore_peer(true);
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    CHECK(!send_restore_release() && gUnlockOwed && restorePosition == 0,
          "an early release is acknowledged without unlocking yet");
    scriptedNowNs = gUnlockSettleUntilNs;
    tick_owed_unlock();
    CHECK(!gUnlockOwed && restorePosition == 1, "the early release is sent after the settle");

    /* A configure of normal length still unlocks at its end. */
    enroll_restore_peer(false);
    restoreScript = legacy; restoreLength = sizeof legacy / sizeof *legacy; restorePosition = 0;
    strictRestoreScript = true;
    dispatch_sync(gQueue, ^{
        stop_audio_output();
        gAudioStartedNs = 0;
        close_usb_device();
        init_usb_hardware();
    });
    strictRestoreScript = false;
    CHECK(restorePosition == restoreLength && !gUnlockOwed && !gUnlockSettleUntilNs,
          "a fast configure keeps its unlock at the end");
    enroll_restore_peer(true);
}

static void test_configure_unlock_hold(void)
{
    char directory[] = "/tmp/maestro-restore-hold-XXXXXX";
    assert(mkdtemp(directory));
    gVolumeStateDirectory = directory;
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
    gHeadphones = (HeadphoneBlock){0};
    gFollowFrontPanel = false;
    gHasReceivedVolume = false;
    gHelperInstance = 1;
    open_test_peer();
    scriptedNowNs = 100 * NSEC_PER_SEC;
    scriptedUSBEnvironment = true;
    scriptedAudioDevice = 254;
    scriptedRegistryID = 12;

    send_test_event(test_restore_command("helperVersion"));
    CHECK(xpc_dictionary_get_uint64(testVolumeState, "helperVersion") >= 8, "version reply advertises control-only support");

    /* This is the full 0.9.39 sequence for an uninitialized, empty slot
       fixture with the follow option disabled. */

    static const RestoreTransfer held[] = {LOCK, READY, BELIEVED_IDENTITY(42)};
    static const RestoreTransfer unlock[] = {UNLOCK};
    static const RestoreTransfer sleepWake[] = {LOCK, UNLOCK};
    static const RestoreTransfer failedUnlock[] = {
        WRITE_ONE(VCMD_PREF_LOAD_LOCK, 0, 0, kIOReturnError),
        WRITE_ONE(VCMD_PREF_LOAD_LOCK, 0, 0, kIOReturnError), UNLOCK
    };
    restoreScript = legacy;
    restoreLength = sizeof legacy / sizeof *legacy;
    restorePosition = 0;
    strictRestoreScript = true;
    dispatch_sync(gQueue, ^{ close_usb_device(); init_usb_hardware(); });
    CHECK(restorePosition == restoreLength && !gUnlockOwed && !gUnlockTimer,
          "no enrolled peer runs exactly the 0.9.39 open/init transfers");
    strictRestoreScript = false;

    enroll_restore_peer(true);
    restoreLength = sizeof legacy / sizeof *legacy - 1;
    restorePosition = 0;
    strictRestoreScript = true;
    dispatch_sync(gQueue, ^{ close_usb_device(); init_usb_hardware(); });
    strictRestoreScript = false;
    CHECK(restorePosition == restoreLength && gUnlockOwed && gUnlockTimer == capturedUnlockTimer && gConfiguredAtNs,
          "configure ends held, starts a repeating timer and counts as configured");
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(xpc_dictionary_get_bool(testVolumeState, "unlockOwed"), "write shadow says unlock is owed");
    send_legacy_unlock();
    CHECK(gUnlockOwed && !gUnlockReleaseAsked, "an enrolled peer's legacy unlock leaves the obligation alone");

    /* Same enumeration, new HAL ID: reuse the held configure. */
    gBoundDeviceID = 249;
    gOutputUnit = (AudioUnit)(uintptr_t)1;
    gAudioRing = calloc(1, sizeof *gAudioRing);
    assert(gAudioRing);
    const uint64_t configure = gConfigureCount;
    devices_changed_callback(kAudioObjectSystemObject, 0, NULL, NULL);
    dispatch_sync(gQueue, ^{});
    CHECK(gConfigureCount == configure && gUnlockOwed && gBoundDeviceID == 254,
          "the listener starts audio on the new ID without reconfiguring or unlocking");
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    CHECK(!send_restore_release() && restorePosition == 1 && !gUnlockTimer,
          "the app releases the reused configuration and the timer is cancelled");
    unregister_rate_listener();
    stop_audio_output();
    gBoundDeviceID = kAudioObjectUnknown;
    free(gAudioRing); gAudioRing = NULL;

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    const uint64_t due = gUnlockDueNs;
    dispatch_source_t originalTimer = gUnlockTimer;
    scriptedNowNs += 5 * NSEC_PER_SEC;
    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    CHECK(gUnlockDueNs == due && gUnlockTimer == originalTimer, "a second configure keeps the due time and timer");
    tick_owed_unlock();
    CHECK(gUnlockOwed && restorePosition == restoreLength, "the timer leaves a live hold alone before deadline");
    scriptedNowNs = due;
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    tick_owed_unlock();
    CHECK(!gUnlockOwed && restorePosition == 1, "the original deadline unlocks exactly once");

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    scriptedNowNs = gUnlockDueNs + 1;
    restoreScript = failedUnlock; restoreLength = sizeof failedUnlock / sizeof *failedUnlock; restorePosition = 0;
    tick_owed_unlock();
    CHECK(gUnlockOwed && restorePosition == 1, "a failed deadline write keeps the unlock owed");
    static const RestoreTransfer normalConfigure[] = {LOCK, READY, BELIEVED_IDENTITY(42), UNLOCK};
    dispatch_sync(gQueue, ^{ RUN_SCRIPT(normalConfigure); });
    CHECK(!gUnlockOwed && !gUnlockTimer, "an overdue configure sends its normal unlock");

    scriptedNowNs += 5 * NSEC_PER_SEC;
    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    restoreScript = failedUnlock; restoreLength = sizeof failedUnlock / sizeof *failedUnlock; restorePosition = 0;
    FILE *log = tmpfile();
    int stderrFd = dup(STDERR_FILENO);
    assert(log && stderrFd >= 0 && dup2(fileno(log), STDERR_FILENO) >= 0);
    const bool owedAfterRequest = send_restore_release();
    const unsigned firstAttempt = (unsigned)restorePosition;
    scriptedNowNs += NSEC_PER_SEC;
    tick_owed_unlock();
    const bool owedAfterRetry = gUnlockOwed;
    const unsigned secondAttempt = (unsigned)restorePosition;
    const off_t beforeSuccess = lseek(fileno(log), 0, SEEK_CUR);
    scriptedNowNs += NSEC_PER_SEC;
    tick_owed_unlock();
    assert(dup2(stderrFd, STDERR_FILENO) >= 0);
    close(stderrFd);
    rewind(log);
    char line[512];
    unsigned failedLogs = 0, releasedLogs = 0;
    bool releasedEarly = false;
    for (long offset = ftell(log); fgets(line, sizeof line, log); offset = ftell(log)) {
        failedLogs += strstr(line, "release failed") != NULL;
        if (strstr(line, "hold released")) {
            ++releasedLogs;
            releasedEarly |= offset < beforeSuccess;
        }
    }
    fclose(log);
    CHECK(owedAfterRequest && firstAttempt == 1 && owedAfterRetry && secondAttempt == 2 &&
          !gUnlockOwed && restorePosition == 3, "failed writes stay owed and are retried on each tick");
    CHECK(failedLogs == 1 && releasedLogs == 1 && !releasedEarly, "failures are throttled and only success is logged as released");

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); close_usb_device(); });
    const uint64_t configuresBeforeReopen = gConfigureCount;
    unsigned opens = scriptedOpens;
    send_legacy_unlock();
    CHECK(gUnlockOwed && !gUSBDev && !gUnlockReleaseAsked, "legacy unlock is swallowed even without a handle");
    scriptedUSBMissing = true;
    CHECK(send_restore_release() && gUnlockOwed && !gLockedForPower && !gUSBDev,
          "a transient registry miss preserves the owed unlock and leaves the power state alone");
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(xpc_dictionary_get_bool(testVolumeState, "unlockOwed"), "closed-handle shadow still reports the obligation");
    scriptedUSBMissing = false;
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    scriptedNowNs += NSEC_PER_SEC;
    tick_owed_unlock();
    CHECK(!gUnlockOwed && scriptedOpens == opens + 1 && restorePosition == 1 &&
          gConfigureCount == configuresBeforeReopen, "the next tick reopens and unlocks without configure");

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    /* Recovery is never refused or cut short by an owed unlock: before each
       of its sleeps it only attempts the unlock that has fallen due. */
    restoreScript = failedUnlock; restoreLength = sizeof failedUnlock / sizeof *failedUnlock; restorePosition = 0;
    scriptedNowNs = gUnlockDueNs;
    dispatch_sync(gQueue, ^{
        CHECK(recovery_can_wait(5 * NSEC_PER_SEC) && restorePosition == 1 && gUnlockOwed,
              "a due unlock is attempted before a recovery sleep, and recovery goes on when it fails");
    });
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    dispatch_sync(gQueue, ^{
        CHECK(recovery_can_wait(5 * NSEC_PER_SEC) && restorePosition == 1 && !gUnlockOwed,
              "the next attempt between recovery steps unlocks");
    });
    CHECK(!gUnlockOwed && !gLockedForPower, "nothing is left owed after recovery's attempts");

    /* Sleep while an unlock is owed and the handle is closed: nothing is
       locked for power, and the unlock is still owed and sent after wake. */
    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); close_usb_device(); set_power_lock(true); });
    CHECK(gUnlockOwed && gUnlockTimer && !gLockedForPower, "sleep with no handle keeps the owed unlock");
    dispatch_sync(gQueue, ^{ power_callback(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); });
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    scriptedNowNs = gUnlockDueNs;
    tick_owed_unlock();
    CHECK(!gUnlockOwed && restorePosition == 1, "after wake the owed unlock is sent");

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    restoreScript = sleepWake; restoreLength = 2; restorePosition = 0;
    dispatch_sync(gQueue, ^{ set_power_lock(true); });
    CHECK(!send_restore_release() && restorePosition == 1 && !gUnlockTimer && gLockedForPower,
          "sleep owns the lock and the app cannot release it");
    dispatch_sync(gQueue, ^{ power_callback(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); });
    CHECK(restorePosition == 2 && !gLockedForPower, "wake uses the original unlock write");

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    testPeerHandler((xpc_object_t)XPC_ERROR_CONNECTION_INVALID);
    dispatch_sync(gQueue, ^{});
    CHECK(restorePosition == 1 && !gUnlockOwed && !app_requested_restore_hold(),
          "last enrolled peer leaving releases immediately");

    enroll_restore_peer(true);
    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    scriptedAudioDevice = kAudioObjectUnknown;
    scriptedUSBMissing = true;
    devices_changed_callback(kAudioObjectSystemObject, 0, NULL, NULL);
    dispatch_sync(gQueue, ^{});
    CHECK(!gUSBDev && gUnlockOwed, "the removal listener closes the handle and preserves the obligation");
    scriptedNowNs = gUnlockDueNs;
    tick_owed_unlock();
    scriptedNowNs += NSEC_PER_SEC;
    tick_owed_unlock();
    CHECK(gUnlockOwed && !gLockedForPower && !gUSBDev, "a gone device remains owed with the timer alive");
    scriptedUSBMissing = false;
    scriptedRegistryID = 13;
    scriptedAudioDevice = 255;
    restoreScript = legacy; restoreLength = sizeof legacy / sizeof *legacy; restorePosition = 0;
    strictRestoreScript = true;
    devices_changed_callback(kAudioObjectSystemObject, 0, NULL, NULL);
    dispatch_sync(gQueue, ^{});
    strictRestoreScript = false;
    CHECK(!gUnlockOwed && !gUnlockTimer && gUSBRegistryID == 13 && restorePosition == restoreLength,
          "a new unit is configured normally and takes the overdue unlock");

    dispatch_sync(gQueue, ^{ RUN_SCRIPT(held); });
    /* A second, unenrolled client still sends its legacy write to the unit. */
    xpc_connection_t enrolledPeer = testPeer;
    testPeer = (xpc_connection_t)xpc_dictionary_create(NULL, NULL, 0);
    assert(testPeer);
    xpc_handler_t enrolledHandler = testPeerHandler;
    handle_peer(testPeer);
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    send_legacy_unlock();
    CHECK(restorePosition == 1 && !gUnlockOwed, "an unenrolled peer's confirmed unlock clears the obligation");
    dispatch_sync(gQueue, ^{ peer_record_remove(testPeer); close_usb_device(); });
    xpc_release(testPeer);
    Block_release(testPeerHandler);
    testPeer = enrolledPeer;
    testPeerHandler = enrolledHandler;

    test_slow_configure_holds_unlock_through_audio_start();

    Block_release(unlockTick);
    unlockTick = NULL;
    capturedUnlockTimer = NULL;
    scriptedUSBEnvironment = false;
    scriptedAudioDevice = kAudioObjectUnknown;
    scriptedNowNs = 0;
    close_test_peer();
    char path[sizeof directory + sizeof VOLUME_STATE_NAME + 1];
    snprintf(path, sizeof path, "%s/%s", directory, VOLUME_STATE_NAME);
    unlink(path);
    CHECK(rmdir(directory) == 0, "hold test removes its temporary state directory");
    gVolumeStateDirectory = VOLUME_STATE_DIR;
}

static void test_seed_preserves_newer_values(const char *path)
{
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
    gHeadphones = (HeadphoneBlock){ .identity = 42 };
    static const RestoreTransfer configured[] = {LOCK, READY, BELIEVED_IDENTITY(42), UNLOCK};
    RUN_SCRIPT(configured);
    static const RestoreTransfer readThenWrite[] = {
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 20),
        WRITE_ONE(VCMD_HEADPHONE_VOL, 0, 55, kIOReturnSuccess)
    };
    restoreScript = readThenWrite;
    restoreLength = sizeof readThenWrite / sizeof readThenWrite[0];
    restorePosition = 0;
    uint8_t readLevel;
    CHECK(read_headphone_level(0, &readLevel) && readLevel == 20, "connect first reads the old level");
    open_test_peer();
    xpc_object_t write = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(write, "command", "setProperty");
    xpc_dictionary_set_uint64(write, "bRequest", VCMD_HEADPHONE_VOL);
    const uint8_t level = 55;
    xpc_dictionary_set_data(write, "data", &level, sizeof level);
    send_test_event(write);
    CHECK(restorePosition == restoreLength, "the volume write passed through to the unit before the seed");
    CHECK(note_headphone_state(configuration(42), 0, true, readLevel, false, false, true) == -5,
          "the helper refuses the stale level seed after a passing write");
    CHECK(note_headphone_state(configuration(42), 0, false, 0, true, true, false) == 0 &&
          note_headphone_state(configuration(42), 0, false, 0, true, false, true) == -5,
          "the helper refuses a stale mute seed after a front-panel mute note");
    close_test_peer();
    CHECK(read_volume_state_file(AT_FDCWD, path) && gHeadphones.outputs[0].attenuation == 55 &&
          gHeadphones.outputs[0].muted, "reopening the state file preserves the later level and mute");

    static const RestoreTransfer reconfigured[] = {
        LOCK, READY, BELIEVED_IDENTITY(42), BELIEVED(VCMD_HEADPHONE_VOL, 0, 55),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 1), UNLOCK
    };
    RUN_SCRIPT(reconfigured);
    CHECK(note_headphone_state(configuration(42), 0, true, 57, false, false, true) == 0 &&
          note_headphone_state(configuration(42), 0, false, 0, true, false, true) == 0,
          "both fields accept seeds again after a new configure");

    static const RestoreTransfer followModeRead[] = {
        LOCK,
        READY, READ_ONE(VCMD_SPEAKER_MODE, 0, 2), READY, VERSION(0), READ_ONE(VCMD_SPEAKER_MODE, 0, 2),
        BELIEVED_IDENTITY(42), BELIEVED(VCMD_HEADPHONE_VOL, 0, 57),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 0), UNLOCK
    };
    gFollowFrontPanel = true;
    RUN_SCRIPT(followModeRead);
    CHECK(gSpeakerModeKnown && !gSpeakerLineMode,
          "follow configure reads and believes the live speaker mode even without a 0x25 write");
    static const RestoreTransfer followModeRead9[] = {
        LOCK,
        READY, READ_ONE(VCMD_SPEAKER_MODE, 0, 9), READY, READ_ONE(VCMD_SPEAKER_MODE, 0, 9),
        BELIEVED_IDENTITY(42), BELIEVED(VCMD_HEADPHONE_VOL, 0, 57),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 0), UNLOCK
    };
    RUN_SCRIPT(followModeRead9);
    CHECK(gSpeakerModeKnown && !gSpeakerLineMode,
          "follow configure accepts the two-speaker-set mode");
    static const RestoreTransfer followModeRead10[] = {
        LOCK,
        READY, READ_ONE(VCMD_SPEAKER_MODE, 0, 10), READY, READ_ONE(VCMD_SPEAKER_MODE, 0, 10),
        BELIEVED_IDENTITY(42), BELIEVED(VCMD_HEADPHONE_VOL, 0, 57),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 0), UNLOCK
    };
    RUN_SCRIPT(followModeRead10);
    CHECK(gSpeakerModeKnown && !gSpeakerLineMode,
          "follow configure accepts the three-speaker-set mode");
    gFollowFrontPanel = false;
}

static void test_verified_restore_reconciles_keys(void)
{
    gMonitorOutput = MONITOR_OUTPUT_HP1;
    gCachedAttenuation = 20;
    gCachedMuted = false;
    gHeadphones = (HeadphoneBlock){ .identity = 42, .outputs = {
        {.attenuation = 50, .levelKnown = true, .muted = true, .muteKnown = true}
    }};
    static const RestoreTransfer restored[] = {
        LOCK, READY, BELIEVED_IDENTITY(42),
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 20),
        WRITE_ONE(VCMD_HEADPHONE_VOL, 0, 50, kIOReturnSuccess),
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 50),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 0),
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 1),
        {true, VCMD_HEADPHONE_VOL, 0, 1, kIOReturnError, {0}},
        {true, VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnError, {0}}, UNLOCK
    };
    open_test_peer();
    gAudioPluginPeer = testPeer;
    RUN_SCRIPT(restored);
    CHECK(gHeadphoneLevelVerified[0] && gHeadphoneMuteVerified[0] &&
          gCachedAttenuation == 50 && gCachedMuted, "failed chosen-output reads fall back to the verified values");
    CHECK(testVolumeState && strcmp(xpc_dictionary_get_string(testVolumeState, "command"), "volumeState") == 0 &&
          xpc_dictionary_get_uint64(testVolumeState, "attenuation") == 50 &&
          xpc_dictionary_get_bool(testVolumeState, "muted"), "the peer receives the restored level and mute");
    if (testVolumeState) {
        /* Apply the plug-in's raw-control conversion to the peer message,
           then send a relative volume-up step through the real key handler. */
        uint64_t raw = 64 - xpc_dictionary_get_uint64(testVolumeState, "attenuation");
        static const RestoreTransfer step[] = {WRITE_ONE(VCMD_HEADPHONE_VOL, 0, 49, kIOReturnSuccess)};
        restoreScript = step;
        restoreLength = 1;
        restorePosition = 0;
        gVolumeWaitUntilNs = gStartupVolumeWaitUntilNs = 0;
        xpc_object_t key = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(key, "command", "setAttenuation");
        xpc_dictionary_set_uint64(key, "attenuation", 64 - (raw + 1));
        send_test_event(key);
        CHECK(restorePosition == 1 && gCachedAttenuation == 49 && gHeadphones.outputs[0].attenuation == 49,
              "the next relative step writes the restored level's adjacent value");
    }
    close_test_peer();
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
}

static void test_headphones_configure(const char *path)
{
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
    gHeadphones = (HeadphoneBlock){ .identity = 42, .outputs = {
        {.attenuation = 40, .levelKnown = true, .muted = true, .muteKnown = true},
        {.attenuation = 12, .levelKnown = true, .muted = false, .muteKnown = true}
    }};
    static const RestoreTransfer restored[] = {
        LOCK, READY, BELIEVED_IDENTITY(42),
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 20),
        WRITE_ONE(VCMD_HEADPHONE_VOL, 0, 40, kIOReturnSuccess),
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 20), /* ACK before Core3 applies it */
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 40),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 0),
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 1),
        BELIEVED(VCMD_HEADPHONE_VOL, 1, 50),
        BELIEVED(VCMD_HEADPHONE_MUTE, 1, 3), UNLOCK
    };
    gVolumeStateDirty = true;
    RUN_SCRIPT(restored);
    CHECK(gUnitIdentity == 42 && gHeadphoneLevelVerified[0] && gHeadphoneLevelVerified[1] &&
          gHeadphoneMuteVerified[0] && gHeadphoneMuteVerified[1], "both fields of both headphones verified");
    CHECK(read_volume_state_file(AT_FDCWD, path) && gHeadphones.identity == 42 &&
          gHeadphones.outputs[0].attenuation == 40 && gHeadphones.outputs[0].muted &&
          gHeadphones.outputs[1].attenuation == 12 && !gHeadphones.outputs[1].muted,
          "an already quieter or muted unit does not ratchet the saved values");

    gMonitorOutput = MONITOR_OUTPUT_HP1;
    static const RestoreTransfer failed[] = {
        LOCK, READY, BELIEVED_IDENTITY(42),
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 20),
        WRITE_ONE(VCMD_HEADPHONE_VOL, 0, 40, kIOReturnNoDevice),
        /* Mask 2 is user-unmuted. A colliding version byte requires a second decoy. */
        READ_ONE(VCMD_HEADPHONE_MUTE, 0, 2), READY, VERSION(2), PREFERENCES(0), READ_ONE(VCMD_HEADPHONE_MUTE, 0, 2),
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnNoDevice),
        BELIEVED(VCMD_HEADPHONE_VOL, 0, 20), BELIEVED_TWO(VCMD_HEADPHONE_MUTE, 0),
        /* HP2 gives back the decoy then a garbage mute mask. */
        READ_ONE(VCMD_HEADPHONE_VOL, 1, 20), READY, READ_ONE(VCMD_HEADPHONE_VOL, 1, 2),
        BELIEVED(VCMD_HEADPHONE_MUTE, 1, 0x30), UNLOCK
    };
    RUN_SCRIPT(failed);
    CHECK(gCachedAttenuation == 20 && !gCachedMuted, "selected headphone cache reflects its believed live values");
    CHECK(!gHeadphoneLevelVerified[0] && !gHeadphoneMuteVerified[0] &&
          !gHeadphoneLevelVerified[1] && !gHeadphoneMuteVerified[1], "failed transfers and invalid mask are unverified");
    CHECK(gHeadphones.outputs[0].attenuation == 40 && gHeadphones.outputs[0].muted &&
          gHeadphones.outputs[1].attenuation == 12 && !gHeadphones.outputs[1].muted,
          "unverified values remain pending in the saved file");

    HeadphoneConfiguration current = configuration(42);
    CHECK(note_headphone_state(current, 0, true, 20, false, false, true) == -4 &&
          note_headphone_state(current, 0, false, 0, true, false, true) == -4,
          "connect observations cannot replace a pending quieter or muted restore");
    CHECK(note_headphone_state(current, 0, true, 45, false, false, true) == 0 &&
          gHeadphones.outputs[0].attenuation == 45, "a pending level seed may only move quieter");
    CHECK(note_headphone_state(current, 1, true, 7, false, false, false) == 0 &&
          gHeadphones.outputs[1].attenuation == 7, "an explicit new observation supersedes a pending restore");
    static const RestoreTransfer pendingMute[] = {
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess), BELIEVED(VCMD_HEADPHONE_MUTE, 0, 1)
    };
    restoreScript = pendingMute;
    restoreLength = sizeof pendingMute / sizeof pendingMute[0];
    restorePosition = 0;
    CHECK(mute_headphone_at_connect(current, 0) == 0 && restorePosition == restoreLength &&
          !gHeadphoneMuteRestorePending[0], "the refused seed's guarded retry confirms the pending mute");

    static const RestoreTransfer noLock[] = {
        WRITE_ONE(VCMD_PREF_LOAD_LOCK, 0, 1, kIOReturnError),
        READ_ONE(VCMD_HEADPHONE_VOL, 0, 20), VERSION(7), READ_ONE(VCMD_HEADPHONE_VOL, 0, 7),
        READ_ONE(VCMD_HEADPHONE_MUTE, 0, 0xFF), VERSION(7), READ_ONE(VCMD_HEADPHONE_MUTE, 0, 0xFF), UNLOCK
    };
    gCachedAttenuation = 34;
    gCachedMuted = true;
    RUN_SCRIPT(noLock);
    CHECK(!gUnitIdentity && !gHeadphoneLevelVerified[0] && !gHeadphoneMuteVerified[0] &&
          gCachedAttenuation == 34 && gCachedMuted, "lock failure cannot restore and unbelieved cache reads keep the cache");

    select_monitor_output(MONITOR_OUTPUT_HP2, 64, true);
    CHECK(gCachedAttenuation == 64 && gCachedMuted &&
          gHeadphones.outputs[1].attenuation == 7 && !gHeadphones.outputs[1].muted,
          "legacy minimum-volume mute updates only the live cache");
    select_monitor_output(MONITOR_OUTPUT_SPEAKERS, gSpeakerAttenuation, gSpeakerMuted);
    gHeadphones.outputs[1] = (HeadphoneState){ .muteKnown = true };
    static const RestoreTransfer masks[] = {
        LOCK, READY, BELIEVED_IDENTITY(42), BELIEVED(VCMD_HEADPHONE_VOL, 0, 45),
        BELIEVED(VCMD_HEADPHONE_MUTE, 0, 1), BELIEVED_TWO(VCMD_HEADPHONE_MUTE, 1), UNLOCK
    };
    RUN_SCRIPT(masks);
    CHECK(gHeadphoneMuteVerified[0] && gHeadphones.outputs[0].muted &&
          gHeadphoneMuteVerified[1] && !gHeadphones.outputs[1].muted, "masks 1 and 2 keep distinct user mutes");

    static const RestoreTransfer zeroIdentity[] = { LOCK, READY, BELIEVED_IDENTITY(0), UNLOCK };
    RUN_SCRIPT(zeroIdentity);
    CHECK(!gUnitIdentity && gHeadphones.identity == 42 && gHeadphones.outputs[0].muteKnown,
          "zero identity leaves the old block intact until a value is invalidated");

    static const RestoreTransfer staleIdentity[] = {
        LOCK, READY, IDENTITY(0, 42), READY, IDENTITY(2, 42), UNLOCK
    };
    RUN_SCRIPT(staleIdentity);
    CHECK(!gUnitIdentity && gHeadphones.identity == 42, "residue identity cannot select a block");

    static const RestoreTransfer pureResidue[] = {
        LOCK, READY, IDENTITY(0, 42), READ_ONE(0xDB, 0, 0),
        {true, 0xA0, 5, 3, kIOReturnSuccess, {0}},
        PREFERENCES(0), UNLOCK
    };
    RUN_SCRIPT(pureResidue);
    CHECK(!gUnitIdentity && gHeadphones.identity == 42,
          "identical prefixes across every decoy cannot prove an identity");

    static const RestoreTransfer different[] = { LOCK, READY, BELIEVED_IDENTITY(43), UNLOCK };
    RUN_SCRIPT(different);
    CHECK(gUnitIdentity == 43 && read_volume_state_file(AT_FDCWD, path) && gHeadphones.identity == 43 &&
          !gHeadphones.outputs[0].levelKnown && !gHeadphones.outputs[0].muteKnown &&
          !gHeadphones.outputs[1].levelKnown && !gHeadphones.outputs[1].muteKnown,
          "a different identity replaced the single headphone block with unknown values");
    CHECK(gHasSpeakerLevel && gSpeakerAttenuation == 12 && gSpeakerMuted, "speaker state remains global");
}

static void test_starting_headphones(void)
{
    gHeadphones = (HeadphoneBlock){ .identity = 42, .outputs = {
        {.attenuation = 40, .levelKnown = true, .muted = true, .muteKnown = true}
    }};
    static const RestoreTransfer starting[] = {
        LOCK, READ_ONE(0xDB, 0, 0), READ_ONE(0xDB, 0, 0), READY,
        BELIEVED_IDENTITY(42),
        READY_RESIDUE_ZERO(VCMD_HEADPHONE_VOL, 0),
        READY_RESIDUE_ZERO(VCMD_HEADPHONE_MUTE, 0),
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess),
        READY_RESIDUE_ZERO(VCMD_HEADPHONE_MUTE, 0),
        READY_RESIDUE_ZERO(VCMD_HEADPHONE_MUTE, 0),
        READY_RESIDUE_ZERO(VCMD_HEADPHONE_MUTE, 0), UNLOCK
    };
    RUN_SCRIPT(starting);
    CHECK(gUnitIdentity == 42 && !gHeadphoneLevelVerified[0] && !gHeadphoneMuteVerified[0] &&
          gHeadphoneLevelRestorePending[0] && gHeadphoneMuteRestorePending[0],
          "all-zero residue allows only a mute precaution, and ACK alone verifies nothing");

    /* The version bytes equal the identity prefix. The preferences reply
       also starts at zero, but differs over the common four bytes. */
    #define STARTING_IDENTITY {true, 0xC0, 0, 8, kIOReturnSuccess, {0,2,3,0,0,0,0,42}}
    gHeadphones.identity = UINT64_C(0x000203000000002A);
    static const RestoreTransfer stillStarting[] = {
        LOCK, STARTING_IDENTITY, VERSION(0), PREFERENCES(0), STARTING_IDENTITY,
        UNBELIEVED_ZERO(VCMD_HEADPHONE_VOL, 0),
        UNBELIEVED_ZERO(VCMD_HEADPHONE_MUTE, 0),
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess),
        UNBELIEVED_ZERO(VCMD_HEADPHONE_MUTE, 0), UNBELIEVED_ZERO(VCMD_HEADPHONE_MUTE, 0),
        UNBELIEVED_ZERO(VCMD_HEADPHONE_MUTE, 0), UNLOCK
    };
    #undef STARTING_IDENTITY
    startupZeroReads = 0;
    startupStaysAtZero = true;
    uint64_t started = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    RUN_SCRIPT(stillStarting);
    uint64_t took = clock_gettime_nsec_np(CLOCK_MONOTONIC) - started;
    startupStaysAtZero = false;
    CHECK(took < 2 * NSEC_PER_SEC && startupZeroReads > 1 && !gHeadphoneRestoreReady &&
          gUnitIdentity == UINT64_C(0x000203000000002A) &&
          !gHeadphoneMuteVerified[0] && gHeadphoneMuteRestorePending[0],
          "a unit stuck at WaitForInit until the deadline still gets the precaution and unlock");
}

static void test_unknown_identity_forgets_values(const char *path)
{
    gHeadphones = (HeadphoneBlock){ .identity = 42, .outputs = {
        {.attenuation = 40, .levelKnown = true, .muted = true, .muteKnown = true}
    }};
    static const RestoreTransfer unknown[] = {LOCK, READY, IDENTITY(0, 42), READY, IDENTITY(2, 42), UNLOCK};
    RUN_SCRIPT(unknown);
    const RestoreTransfer write[] = {WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess)};
    restoreScript = write;
    restoreLength = 1;
    restorePosition = 0;
    uint8_t on = 1;
    bool held;
    CHECK(set_property_write(VCMD_HEADPHONE_MUTE, 0, &on, 1, &held) == 0 && restorePosition == 1,
          "setProperty sends the write on the unidentified open unit");
    CHECK(read_volume_state_file(AT_FDCWD, path) && !gHeadphones.outputs[0].muteKnown &&
          gHeadphones.outputs[0].levelKnown, "the unknown unit's write durably forgets only the affected mute");
    CHECK(note_headphone_state(configuration(42), 0, true, 20, false, false, false) == -2 &&
          read_volume_state_file(AT_FDCWD, path) && !gHeadphones.outputs[0].levelKnown,
          "a refused note also durably invalidates its field during unknown identity");
    static const RestoreTransfer knownAgain[] = {LOCK, READY, BELIEVED_IDENTITY(42), UNLOCK};
    RUN_SCRIPT(knownAgain);
    CHECK(gUnitIdentity == 42 && !gHeadphoneMuteVerified[0] && !gHeadphoneLevelVerified[0],
          "the same unit reopens unmuted without restoring or verifying either stale value");
}

static void test_stale_configuration_cannot_write_or_seed(const char *path)
{
    static const RestoreTransfer known[] = {LOCK, READY, BELIEVED_IDENTITY(43), UNLOCK};
    RUN_SCRIPT(known);
    HeadphoneConfiguration stale[] = {
        {42, gHelperInstance, gConfigureCount},
        {43, gHelperInstance + 1, gConfigureCount},
        {43, gHelperInstance, gConfigureCount - 1}
    };
    for (unsigned i = 0; i < sizeof stale / sizeof stale[0]; ++i) {
        CHECK(note_headphone_state(stale[i], 0, true, 55, false, false, true) == -2 &&
              mute_headphone_at_connect(stale[i], 0) == -2 &&
              !gHeadphones.outputs[0].levelKnown && !gHeadphones.outputs[0].muteKnown,
              "a stale identity, token or count rejects both seed and fallback write");
    }
    const RestoreTransfer write[] = {
        WRITE_ONE(VCMD_HEADPHONE_MUTE, 0, 1, kIOReturnSuccess), BELIEVED(VCMD_HEADPHONE_MUTE, 0, 1)
    };
    restoreScript = write;
    restoreLength = sizeof write / sizeof write[0];
    restorePosition = 0;
    CHECK(mute_headphone_at_connect(configuration(43), 0) == 0 && restorePosition == restoreLength &&
          gHeadphones.outputs[0].muteKnown && gHeadphones.outputs[0].muted,
          "the current triple admits the guarded mute and its readback");
    gMonitorOutput = MONITOR_OUTPUT_HP1;
    gCachedMuted = true;
    CHECK(save_volume_state(), "persist the previous Mac mute");
    CHECK(sync_headphone_mute_at_connect(stale[1], 0, false) == -2 && gCachedMuted &&
          sync_headphone_mute_at_connect(configuration(43), 1, false) == -2 && gCachedMuted,
          "the Mac handoff requires the same configuration and selected headphone");
    CHECK(sync_headphone_mute_at_connect(configuration(43), 0, false) == 0 &&
          !gCachedMuted && gHeadphones.outputs[0].muted && restorePosition == restoreLength,
          "Mac unmute reconciles the live control without a USB write or saved change");
    gCachedMuted = true;
    CHECK(read_volume_state_file(AT_FDCWD, path) && !gCachedMuted && gHeadphones.outputs[0].muted,
          "reopening the file keeps the reconciled cache and the separate saved mute");
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
    gCachedMuted = gSpeakerMuted;
}

static void test_headphone_disk_retry(const char *path)
{
    CHECK(note_headphone_state(configuration(42), 0, true, 55, false, false, false) == -2 &&
          !gHeadphones.outputs[0].levelKnown, "a different unit's note is refused");
    CHECK(unlink(path) == 0 && mkdir(path, 0700) == 0, "make rename fail with a directory at the destination");
    CHECK(note_headphone_state(configuration(43), 0, true, 45, true, true, false) == -3 && gVolumeStateDirty,
          "failed rename is reported and the state stays dirty");
    CHECK(rmdir(path) == 0, "clear the disk failure");
    CHECK(note_headphone_state(configuration(43), 0, true, 45, true, true, false) == 0 && !gVolumeStateDirty,
          "an identical note retries the disk");
    struct stat info;
    CHECK(stat(path, &info) == 0 && (info.st_mode & 0777) == 0600, "state is written with mode 0600");
    CHECK(read_volume_state_file(AT_FDCWD, path) && gHeadphones.identity == 43 &&
          gHeadphones.outputs[0].levelKnown && gHeadphones.outputs[0].attenuation == 45 &&
          gHeadphones.outputs[0].muteKnown && gHeadphones.outputs[0].muted,
          "a restart reads the successful retry");
    close_usb_device();
    CHECK(gUnitIdentity == 0 && note_headphone_state(configuration(43), 0, false, 0, true, false, false) == -2,
          "closing the device clears the believed identity");
}

static void write_state_fixture(const char *path, const char *text)
{
    FILE *f = fopen(path, "w");
    assert(f && fputs(text, f) >= 0 && fclose(f) == 0);
}

static void test_headphone_state_files(const char *path)
{
    write_state_fixture(path, "12 1\n");
    CHECK(read_volume_state_file(AT_FDCWD, path) && gSpeakerAttenuation == 12 && gSpeakerMuted &&
          gHasSpeakerLevel && !gHeadphones.identity && !gHeadphones.outputs[0].muteKnown,
          "an old two-field file loads with an empty block");
    write_state_fixture(path, "12 1 1 0 12 1 1 41 1 1 1 52 1 0 1 1 1\n");
    CHECK(read_volume_state_file(AT_FDCWD, path) && !gHeadphones.identity && !gHeadphones.outputs[0].levelKnown,
          "untagged follow-era state loads without importing headphones or follow");
    write_state_fixture(path, "12 1 1 0 12 1 1 headphones 18446744073709551615 -1 1 1 1 64 1 2 1\n");
    CHECK(read_volume_state_file(AT_FDCWD, path) && gHeadphones.identity == UINT64_MAX &&
          !gHeadphones.outputs[0].levelKnown && gHeadphones.outputs[0].muteKnown &&
          gHeadphones.outputs[1].levelKnown && !gHeadphones.outputs[1].muteKnown,
          "corrupt fields individually become unknown and maximum identity is valid");
    write_state_fixture(path, "12 1 1 0 12 1 1 headphones 18446744073709551616 40 1 1 1\n");
    CHECK(read_volume_state_file(AT_FDCWD, path) && !gHeadphones.identity && !gHeadphones.outputs[0].muteKnown,
          "an overflowing identity cannot claim the block");
    write_state_fixture(path, "18446744073709551628 1\n");
    CHECK(!read_volume_state_file(AT_FDCWD, path) && gSpeakerAttenuation == 12, "corrupt mandatory fields are refused");
}

static void test_volume_save_coalesces_and_cleans_up(const char *path)
{
    CHECK(read_volume_state_file(AT_FDCWD, path), "read the preexisting state");
    unsigned before = gSpeakerAttenuation;
    gVolumeStateDirty = false;
    gQueue = dispatch_queue_create("maestro.volume-state-test", DISPATCH_QUEUE_SERIAL);
    dispatch_sync(gQueue, ^{
        gCachedAttenuation = 31;
        gVolumeStateDirty = true;
        schedule_volume_save();
        gCachedAttenuation = 32;
        schedule_volume_save();
        CHECK(gVolumeSaveScheduled && gVolumeStateDirty, "a burst schedules one pending save");
        FILE *file = fopen(path, "r");
        unsigned actual;
        CHECK(file && fscanf(file, "%u", &actual) == 1 && actual == before,
              "the burst has not written either intermediate level");
        if (file) fclose(file);
    });
    dispatch_semaphore_t timerDone = dispatch_semaphore_create(0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), gQueue, ^{
        CHECK(!gVolumeSaveScheduled && !gVolumeStateDirty && read_volume_state_file(AT_FDCWD, path) &&
              gSpeakerAttenuation == 32, "the deferred flush writes the last level once");
        dispatch_semaphore_signal(timerDone);
    });
    assert(dispatch_semaphore_wait(timerDone, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
    dispatch_release(timerDone);
    dispatch_release(gQueue);
    gQueue = NULL;

    int directory = open_volume_state_directory();
    assert(directory >= 0);
    int stale = openat(directory, ".volume-state.stale", O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(stale >= 0);
    close(stale);
    CHECK(symlinkat(VOLUME_STATE_NAME, directory, ".volume-state.link") == 0, "create abandoned symlink");
    load_volume_state();
    CHECK(faccessat(directory, ".volume-state.stale", F_OK, 0) != 0 &&
          faccessat(directory, ".volume-state.link", F_OK, AT_SYMLINK_NOFOLLOW) != 0 &&
          faccessat(directory, VOLUME_STATE_NAME, F_OK, 0) == 0,
          "startup removes its abandoned temp entries and leaves the state");
    close(directory);
}

static void test_headphone_restore_and_persistence(void)
{
    char directory[] = "/tmp/maestro-headphones-XXXXXX";
    assert(mkdtemp(directory));
    char path[sizeof directory + sizeof VOLUME_STATE_NAME + 1];
    snprintf(path, sizeof path, "%s/%s", directory, VOLUME_STATE_NAME);
    gVolumeStateDirectory = directory;
    test_headphone_state_files(path);
    gHelperInstance = 123;
    test_headphones_configure(path);
    test_starting_headphones();
    test_seed_preserves_newer_values(path);
    test_verified_restore_reconciles_keys();
    test_unknown_identity_forgets_values(path);
    test_stale_configuration_cannot_write_or_seed(path);
    test_headphone_disk_retry(path);
    test_volume_save_coalesces_and_cleans_up(path);
    CHECK(unlink(path) == 0 && rmdir(directory) == 0, "one state file and no temp file left");
    gVolumeStateDirectory = VOLUME_STATE_DIR;
}

static void test_power_actions(void)
{
    CHECK(power_action(kIOMessageSystemWillSleep) == POWER_LOCK, "sleep locks the unit");
    CHECK(power_action(kIOMessageSystemWillPowerOff) == POWER_LOCK, "shutdown locks the unit");
    CHECK(power_action(kIOMessageSystemWillRestart) == POWER_LOCK, "restart locks the unit");
    CHECK(power_action(kIOMessageSystemHasPoweredOn) == POWER_UNLOCK, "wake unlocks it");
    CHECK(power_action(kIOMessageCanSystemSleep) == POWER_NONE, "a sleep query does nothing");
    CHECK(power_action(kIOMessageSystemWillNotSleep) == POWER_NONE, "a cancelled sleep does nothing");
    gUSBDev = NULL; gLockedForPower = true;
    set_power_lock(true);
    CHECK(!gLockedForPower, "with no unit on USB nothing is locked");
    power_callback(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    CHECK(power_lock_held_after(true, 0), "a lock that was written holds");
    CHECK(power_lock_held_after(true, -1), "a lock that returned an error may still have landed: unlock at wake");
    CHECK(power_lock_held_after(false, -1), "a failed unlock leaves it held, so it is retried");
    CHECK(!power_lock_held_after(false, 0), "a written unlock releases it");
}

static void test_latency_defaults_scale_with_rate(void)
{
    CHECK(default_scaled_for_rate(64, 44100.0) == 64, "44.1 kHz keeps the 48 kHz frames");
    CHECK(default_scaled_for_rate(64, 48000.0) == 64, "48 kHz as measured");
    CHECK(default_scaled_for_rate(64, 96000.0) == 128, "96 kHz doubles the frames");
    CHECK(default_scaled_for_rate(32, 192000.0) == 128, "192 kHz quadruples the helper buffer");
    CHECK(default_scaled_for_rate(50, 88200.0) == 92, "88.2 kHz scales by 1.8375");
    CHECK(default_scaled_for_rate(64, 0.0) == 64, "an unknown rate keeps the 48 kHz frames");
}

static void check_write_shadow(void)
{
    shadow_reset();
    CHECK(gRouteShadow[32] == -1 && gDigitalShadow[0][1] == -1, "nothing is known before a write");
    /* configure's direct table, one route per transfer */
    uint8_t table[DIRECT_ROUTE_COUNT][2];
    unsigned n = direct_route_table(table);
    for (unsigned i = 0; i < n; i++) shadow_note_write(0x31, 0, table[i], 2, 1);
    CHECK(gRouteShadow[32] == 192 && gRouteShadow[63] == 192 + 15, "both I/O boards on USB 1-16");
    CHECK(gRouteShadow[224] == 192 && gRouteShadow[225] == 193, "headphone 1 on USB 1-2");
    /* a two-route transfer, then one that failed */
    uint8_t pair[4] = { 32, 64, 33, 65 };
    shadow_note_write(0x31, 0, pair, 4, 1);
    CHECK(gRouteShadow[32] == 64 && gRouteShadow[33] == 65, "a batch sets each destination");
    shadow_note_write(0x31, 0, pair, 2, 0);
    CHECK(gRouteShadow[32] == -1 && gRouteShadow[33] == 65, "a failed write leaves it unknown");
    uint8_t spdif = 1;
    shadow_note_write(0x34, 1, &spdif, 1, 1);
    CHECK(gDigitalShadow[0][1] == 1 && gDigitalShadow[0][0] == -1, "optical format per board");
    shadow_note_write(0x34, 7, &spdif, 1, 1);   /* not a board: ignored */
    uint8_t level = 3;
    shadow_note_write(0x20, 0, &level, 1, 1);   /* not tracked */
    close_usb_device();
    CHECK(gRouteShadow[33] == -1 && gDigitalShadow[0][1] == -1, "a closed handle forgets it all");
    const uint64_t configures = gConfigureCount;
    CHECK(configure_fpga_routing() == -1 && gConfigureCount == configures,
          "no unit open: nothing configured, nothing counted");
}

static void check_digital_write_held(void)
{
    shadow_reset();
    uint8_t adat = 0, spdif = 1;
    bool held = true;
    /* Nothing known: sent (no unit open in the test, so a send fails). */
    CHECK(set_property_write(0x34, 0, &adat, 1, &held) == -1 && !held, "an unknown optical format is sent");
    /* configure's ADAT/SMUX on both boards */
    shadow_note_write(0x34, 0, &adat, 1, 1);
    shadow_note_write(0x34, 1, &adat, 1, 1);
    CHECK(set_property_write(0x34, 0, &adat, 1, &held) == 0 && held, "the same optical format is not sent");
    CHECK(set_property_write(0x34, 1, &adat, 1, &held) == 0 && held, "on either board");
    CHECK(set_property_write(0x34, 1, &spdif, 1, &held) == -1 && !held, "a different format is sent");
    CHECK(gDigitalShadow[0][1] == -1, "a write that failed leaves the format unknown");
    shadow_note_write(0x35, 0, &spdif, 1, 1);
    CHECK(set_property_write(0x35, 0, &spdif, 1, &held) == 0 && held, "S/PDIF Coax Replaces held too");
    CHECK(set_property_write(0x34, 0x10000, &adat, 1, &held) == -1 && !held, "a non-zero wValue is not a board");
    uint8_t level = 0;
    CHECK(set_property_write(0x20, 0, &level, 1, &held) == -1 && !held, "anything else is always sent");
    shadow_reset();
}

static void check_reset_output_once(void)
{
    CHECK(reset_output_still_needed(6, 6), "an output not rebuilt since the request is restarted");
    CHECK(!reset_output_still_needed(6, 7), "an output rebuilt while the request waited is not restarted again");
}

static void send_fixture_message(xpc_connection_t client, xpc_object_t msg, dispatch_queue_t queue,
                                 xpc_handler_t receive)
{
    ++requestsInTransit;
    xpc_connection_send_message_with_reply(client, msg, queue, ^(xpc_object_t reply) {
        assert(atomic_fetch_sub(&repliesInTransit, 1));
        receive(reply);
    });
}
#define xpc_connection_send_message_with_reply send_fixture_message
#include "USBProtectedPairsTests.h"
#undef xpc_connection_send_message_with_reply

static int control_payload_fixture(uint8_t request, bool read, bool controlOnly, bool signedPeer,
                                   uint64_t token, size_t length, uint16_t address, uint16_t index,
                                   const uint8_t *value)
{
    xpc_object_t message = test_restore_command(read ? "getProperty" : "setProperty");
    if (controlOnly) xpc_dictionary_set_bool(message, "controlOnly", true);
    if (token) xpc_dictionary_set_uint64(message, "controlOnlyToken", token);
    xpc_dictionary_set_uint64(message, "bRequest", request);
    xpc_dictionary_set_uint64(message, "wValue", address);
    xpc_dictionary_set_uint64(message, "wIndex", index);
    if (read) {
        xpc_dictionary_set_uint64(message, "dataLength", length);
    } else {
        xpc_dictionary_set_data(message, "data", value, length);
    }
    if (signedPeer) return send_pair_message(message);
    send_test_event(message);
    return (int)xpc_dictionary_get_int64(testVolumeState, "status");
}

static int control_address_fixture(uint8_t request, bool read, bool controlOnly, bool signedPeer,
                                   uint64_t token, size_t length, uint16_t address, uint16_t index)
{
    const uint8_t value[] = {1, 127};
    return control_payload_fixture(request, read, controlOnly, signedPeer, token, length, address, index, value);
}

static int control_property_fixture(uint8_t request, bool read, bool controlOnly, bool signedPeer, uint64_t token, size_t length)
{
    return control_address_fixture(request, read, controlOnly, signedPeer, token, length,
                                   read && request == 0x20 ? 1 : 0, 0);
}

static void report_control_cards(void)
{
    for (unsigned slot = 0; slot < 2; ++slot)
        CHECK(control_address_fixture(0xa1, true, true, true, gControl.token, 1, 0, slot) == 0,
              "verified slot reads describe the installed preamp channels");
}

static int send_control_property(uint8_t request, bool read, bool controlOnly, bool signedPeer)
{
    size_t length = request == 0x20 ? 2 : request == 0xa0 ? 3 : 1;
    return control_property_fixture(request, read, controlOnly, signedPeer, gControl.token, length);
}

static void test_control_only_boot_and_matching(void)
{
    scriptedUSBEnvironment = true;
    scriptedRegistryID = 121;
    scriptedProductID = 9;
    scriptedJAM = true;
    scriptedOpens = 0;
    endpoint = &(RestoreEndpoint){.unit = 42};
    CHECK(!reconcile_control_only_usb(&gControl, false) && !scriptedOpens && !endpoint->transfers && !gControl.token,
          "a JAM alone is never opened or addressed");
    scriptedSecondProductID = 14;
    reconcile_control_only_usb(&gControl, false);
    CHECK(gControl.pid == 14 && gControl.token, "Standalone is selected alongside JAM");
    scriptedUSBMissing = true;
    reconcile_control_only_usb(&gControl, false);
    scriptedSecondProductID = 0;
    scriptedJAM = scriptedUSBMissing = false;
    scriptedProductID = 15;
    scriptedUSBMissing = true;
    init_usb_hardware();
    CHECK(!gControl.token, "startup before registry publication has no attachment");
    scriptedUSBMissing = false;
    scriptedNowNs = 100 * NSEC_PER_SEC;
    scriptedOpenUnavailable = true;
    unsigned beforeOpen = endpoint->transfers;
    reconcile_audio_binding();
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    CHECK(!gControl.token && endpoint->transfers == beforeOpen,
          "published registry entry without a usable handle sends nothing");
    scriptedNowNs += 2 * NSEC_PER_SEC;
    scriptedOpenUnavailable = false;
    controlBootEnd = scriptedNowNs + 3400 * NSEC_PER_MSEC;
    metadataOffline = true;
    reconcile_audio_binding();
    CHECK(bootRequests == 1 && !controlWedged && scriptedNowNs == controlBootEnd && gControl.token,
          "publish only after waiting 3.4 seconds for the slot answer");
    uint64_t token = gControl.token;
    metadataOffline = false;
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_control_only_usb(&gControl, false);
    CHECK(gControl.identity == 42 && gControl.firmware[0] && gControl.token == token,
          "a later tick fills missing identity and firmware on the same attachment");
    scriptedUSBMissing = true;
    reconcile_control_only_usb(&gControl, false);
    scriptedUSBMissing = false;
    controlBootEnd = scriptedNowNs + 3400 * NSEC_PER_MSEC;
    controlNeverAnswers = true;
    controlWedged = false;
    bootRequests = 0;
    reconcile_control_only_usb(&gControl, false);
    reconcile_control_only_usb(&gControl, false);
    CHECK(!gControl.token && !gControl.dev && bootRequests == 1, "silent unit closes and backs off");
    scriptedNowNs += 16 * NSEC_PER_SEC;
    reconcile_control_only_usb(&gControl, false);
    CHECK(!gControl.token && !gControl.dev && !controlWedged && bootRequests == 2,
          "same enumeration retries patiently without app access");
    controlNeverAnswers = controlWedged = false;
    controlBootEnd = scriptedNowNs = 0;
    scriptedUSBMissing = true;
    reconcile_control_only_usb(&gControl, false);
    scriptedUSBMissing = scriptedUSBEnvironment = false;
    scriptedProductID = 0;
    endpoint = NULL;
}

static void test_control_only_discovery_shape(void)
{
    scriptedUSBEnvironment = true;
    scriptedUSBMissing = false;
    scriptedListingFails = false;
    scriptedRegistryID = 0;
    scriptedApogeeCount = 9;
    scriptedApogee[0] = (ScriptedApogeeEntry){0x08, 0x400, 0, false}; // registry ID zero
    scriptedApogee[1] = (ScriptedApogeeEntry){0x0f, 0x300, 901, false};
    scriptedApogee[2] = (ScriptedApogeeEntry){0x09, 0x200, 902, false};
    scriptedApogee[3] = (ScriptedApogeeEntry){0x0e, 0, 903, true};
    scriptedApogee[4] = (ScriptedApogeeEntry){0x0e, 0x200, 905, false}; // duplicate location
    scriptedApogee[5] = (ScriptedApogeeEntry){0xd1, 0x500, 906, false}; // unrelated PID
    scriptedApogee[6] = (ScriptedApogeeEntry){0x09, 0x550, 901, false}; // duplicate registry ID
    scriptedApogee[7] = (ScriptedApogeeEntry){0x0f, 0x100, 907, false};
    scriptedApogee[8] = (ScriptedApogeeEntry){0x08, 0x700, 908, false}; // beyond four
    ControlOnlyUnit units[CONTROL_ONLY_UNIT_LIMIT] = {0};
    unsigned count = 0;
    bool audio = false;
    CHECK(discover_control_only_units(units, &count, &audio) && !audio && count == 4,
          "discovery drops unknown and duplicate entries and caps the list at four");
    CHECK(units[0].registryID == 907 && units[1].registryID == 901 &&
          units[0].productID == 0x0f && units[1].productID == 0x0f &&
          units[2].productID == 0x09 && units[3].productID == 0x0e &&
          units[3].locationID == 0,
          "discovery uses PID priority, keeps a no-location unit, and sorts stably");
    CHECK(scriptedIteratorsOpen == 0 && scriptedEntriesOpen == 0,
          "discovery releases every registry object");
    scriptedApogeeCount = 0;
    scriptedUSBEnvironment = false;
}

static FILE *capturedLog;
static int capturedStderr;
static void capture_log(void)
{
    capturedLog = tmpfile();
    capturedStderr = dup(STDERR_FILENO);
    assert(capturedLog && capturedStderr >= 0 && dup2(fileno(capturedLog), STDERR_FILENO) >= 0);
}
static const char *captured_log(void)
{
    static char text[65536];
    fflush(stderr);
    assert(dup2(capturedStderr, STDERR_FILENO) >= 0);
    close(capturedStderr);
    rewind(capturedLog);
    size_t count = fread(text, 1, sizeof text - 1, capturedLog);
    text[count] = 0;
    fclose(capturedLog);
    /* A check that failed while stderr was captured is still shown. */
    for (const char *at = text; (at = strstr(at, "FAIL: ")); ++at)
        if (at == text || at[-1] == '\n') fprintf(stderr, "%.*s\n", (int)strcspn(at, "\n"), at);
    return text;
}
static unsigned occurrences(const char *text, const char *needle)
{
    unsigned n = 0;
    for (const char *at = text; (at = strstr(at, needle)); at += strlen(needle)) ++n;
    return n;
}

/* One power-on in Pro Tools HD mode: the first read is answered at once, and
   a request `holdAfterMS` later is held for two seconds. */
static void check_control_only_hold_after_first_answer(unsigned holdAfterMS, const char *what)
{
    scriptedUSBEnvironment = true;
    scriptedRegistryID = 131 + holdAfterMS;
    scriptedProductID = 15;
    endpoint = &(RestoreEndpoint){.unit = 42, .cards = {3, 7}};
    scriptedNowNs = 500 * NSEC_PER_SEC;
    controlEndpointDead = false;
    controlHoldStart = controlHoldEnd = 0;
    reconcile_control_only_usb(&gControl, false);
    CHECK(gControl.dev && gControl.token, "the unit is opened and published");
    scriptedNowNs += (uint64_t)holdAfterMS * NSEC_PER_MSEC;
    controlHoldStart = scriptedNowNs;
    controlHoldEnd = scriptedNowNs + 2 * NSEC_PER_SEC;
    uint8_t card = 0xff;
    capture_log();
    bool ok = control_read(&gControl, 0xa1, 0, 0, &card, 1);
    const char *log = captured_log();
    CHECK(ok && card == 3 && !controlEndpointDead, what);
    CHECK(strstr(log, "answered after 2000 ms"), "a slow answer soon after power-on is kept in the log");
    /* Past the grace period the short bound is back, and a failure is named once. */
    scriptedNowNs += 31 * NSEC_PER_SEC;
    controlHoldStart = scriptedNowNs;
    controlHoldEnd = scriptedNowNs + 2 * NSEC_PER_SEC;
    capture_log();
    ok = control_read(&gControl, 0xa1, 0, 0, &card, 1);
    bool again = control_read(&gControl, 0xa1, 0, 0, &card, 1);
    log = captured_log();
    CHECK(!ok && !again && controlEndpointDead, "after the grace period a request is bounded as before");
    CHECK(occurrences(log, "Control-only request 0xA1 index 0 failed") == 1,
          "the first failed request on an attachment is named, once");
    controlEndpointDead = false;
    controlHoldStart = controlHoldEnd = 0;
    scriptedUSBMissing = true;
    reconcile_control_only_usb(&gControl, false);
    scriptedUSBMissing = scriptedUSBEnvironment = false;
    scriptedProductID = 0;
    scriptedNowNs = 0;
    endpoint = NULL;
}

static void test_control_only_hold_after_first_answer(void)
{
    check_control_only_hold_after_first_answer(1300, "a request held 1.3 s after opening is waited for");
    check_control_only_hold_after_first_answer(300, "a request held 0.3 s after opening is waited for");
}

/* Leaves the fake bus as test_control_only_boot_and_matching leaves it. */
static void end_control_discovery_test(void)
{
    scriptedOpenUnavailable = controlNeverAnswers = controlWedged = false;
    scriptedOpenNs = 0;
    controlBootEnd = scriptedNowNs = 0;
    scriptedUSBMissing = true;
    reconcile_control_only_usb(&gControl, false);
    scriptedUSBMissing = scriptedUSBEnvironment = false;
    scriptedProductID = 0;
    scriptedApogeeCount = 0;
    gHelperStartNs = 0;
    endpoint = NULL;
}

/* L1: the 2 s tick that follows a failed open tries again. The open itself
   takes time, so a retry time of "2 s after the failure" lands after it. */
static void test_control_open_retry_next_tick(void)
{
    scriptedUSBEnvironment = true;
    scriptedRegistryID = 131;
    scriptedProductID = 15;
    endpoint = &(RestoreEndpoint){.unit = 42};
    uint64_t tick = scriptedNowNs = 1000 * NSEC_PER_SEC;
    scriptedOpenUnavailable = true;
    scriptedOpenNs = 1300 * NSEC_PER_MSEC;
    scriptedOpens = 0;
    reconcile_audio_binding();
    CHECK(scriptedOpens == 1 && !gControl.dev, "the first tick's open fails");
    scriptedNowNs = tick + scriptedOpenNs + 100 * NSEC_PER_MSEC;
    reconcile_control_only_usb(&gControl, false);
    CHECK(scriptedOpens == 1, "a Core Audio callback right after a failed open does not open again");
    for (unsigned n = 2; n <= 4; ++n) {
        scriptedNowNs = tick += (n % 2 ? 2010 : 1990) * NSEC_PER_MSEC;
        reconcile_audio_binding();
        CHECK(scriptedOpens == n, "L1: each 2 s tick after a failed open tries the open again");
    }
    CHECK(!endpoint->transfers && !gControl.token && !gControl.retrySeconds,
          "failed opens send nothing and start no first-read back-off");

    /* The back-off after a failed FIRST READ is unchanged: 2, 4, 8, 15, 15 s. */
    scriptedOpenUnavailable = false;
    controlBootEnd = 1;
    controlNeverAnswers = true;
    bootRequests = 0;
    const unsigned backoff[] = {2, 4, 8, 15, 15};
    scriptedNowNs = tick += 2 * NSEC_PER_SEC;
    for (unsigned i = 0; i < sizeof backoff / sizeof *backoff; ++i) {
        reconcile_audio_binding();
        const uint64_t failedAt = scriptedNowNs;
        CHECK(bootRequests == i + 1 && gControl.retrySeconds == backoff[i] && !gControl.dev,
              "an unanswered first read closes the handle and backs off 2/4/8/15 s");
        scriptedNowNs = failedAt + backoff[i] * NSEC_PER_SEC - NSEC_PER_MSEC;
        reconcile_audio_binding();
        CHECK(bootRequests == i + 1, "nothing is sent before the back-off ends");
        scriptedNowNs = failedAt + backoff[i] * NSEC_PER_SEC;
    }
    /* An open that fails once the back-off has ended is retried on the next tick too. */
    scriptedOpenUnavailable = true;
    unsigned opens = scriptedOpens;
    reconcile_audio_binding();
    tick = scriptedNowNs - scriptedOpenNs;
    scriptedOpenUnavailable = false;
    scriptedNowNs = tick + 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    CHECK(scriptedOpens == opens + 2 && bootRequests == sizeof backoff / sizeof *backoff + 1 && !controlWedged,
          "after the back-off, a failed open costs one tick and the first read stays patient");
    for (unsigned t = 0; t < endpoint->transfers; ++t)
        CHECK(endpoint->trace[t].read, "only reads");
    end_control_discovery_test();
}

/* L2: one "USBDeviceOpen failed" per enumeration, one line when it opens. */
static void test_control_open_failure_logged_once(void)
{
    scriptedUSBEnvironment = true;
    scriptedRegistryID = 132;
    scriptedProductID = 15;
    endpoint = &(RestoreEndpoint){.unit = 42};
    uint64_t tick = scriptedNowNs = 2000 * NSEC_PER_SEC;
    scriptedOpenUnavailable = true;
    scriptedOpens = 0;
    keptLength = 0;
    capture_log();
    for (unsigned n = 0; n < 5; ++n) {
        scriptedNowNs = tick += 2 * NSEC_PER_SEC;
        reconcile_audio_binding();
    }
    scriptedOpenUnavailable = false;
    controlBootEnd = (scriptedNowNs = tick += 2 * NSEC_PER_SEC) + 3400 * NSEC_PER_MSEC;
    reconcile_audio_binding();
    controlBootEnd = 0;
    uint64_t token = gControl.token;
    /* A new enumeration (replug) may log its own failure once. */
    scriptedUSBMissing = true;
    scriptedNowNs = tick += 6 * NSEC_PER_SEC;
    reconcile_audio_binding();
    scriptedUSBMissing = false;
    scriptedRegistryID = 133;
    scriptedOpenUnavailable = true;
    for (unsigned n = 0; n < 3; ++n) {
        scriptedNowNs = tick += 2 * NSEC_PER_SEC;
        reconcile_audio_binding();
    }
    // The first successful open of this enumeration still times out on 0xA1.
    // Another failed open during that retry must not restart the log sequence.
    scriptedOpenUnavailable = false;
    controlNeverAnswers = true;
    controlBootEnd = 1;
    scriptedNowNs = tick + 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    scriptedOpenUnavailable = true;
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    scriptedOpenUnavailable = controlNeverAnswers = false;
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    const char *log = captured_log();
    CHECK(scriptedOpens == 12 && token && gControl.token, "both enumerations eventually answer");
    CHECK(occurrences(log, "USBDeviceOpen failed: 0xE00002D8") == 2,
          "L2: USBDeviceOpen failed is logged once per enumeration, not on every attempt");
    CHECK(occurrences(log, "Control-only PID 0x0F: open failed, nothing sent") == 2 &&
          occurrences(keptLog, "Control-only PID 0x0F: open failed, nothing sent; "
                               "trying again every 2 s, not logged again until it opens") == 2,
          "the control-only failure line is kept, once per enumeration");
    CHECK(occurrences(log, "Control-only PID 0x0F: opened after 5 failed attempts") == 1 &&
          occurrences(keptLog, "Control-only PID 0x0F: opened after 5 failed attempts") == 1 &&
          occurrences(keptLog, "Control-only PID 0x0F: opened\n") == 0 &&
          occurrences(keptLog, "Control-only PID 0x0F: opened after") == 2,
          "L2: one line when the open finally succeeds after failures");
    end_control_discovery_test();
}

/* M4: what a report needs to tell "not on the bus" from "seen, not answering". */
static void test_log_cap_keeps_current_start(void)
{
    char path[] = "/tmp/proxy-start-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    dprintf(fd, "previous instance\n");
    gHelperLogStart = lseek(fd, 0, SEEK_END);
    for (unsigned i = 0; i < 160; ++i) dprintf(fd, "current %u\n", i);
    CHECK(truncate_helper_log(fd, path), "log cap trims the same file");
    char data[2048] = "";
    ssize_t n = pread(fd, data, sizeof data - 1, 0);
    CHECK(n > 0 && strstr(data, "current 0\n") == data && strstr(data, "current 99\n") &&
          !strstr(data, "current 100\n") && !strstr(data, "previous"),
          "first hundred lines of this helper survive truncation");
    dprintf(fd, "later\n");
    CHECK(truncate_helper_log(fd, path) && pread(fd, data, sizeof data - 1, 0) == n,
          "a second truncation keeps the same startup evidence");
    close(fd);
    unlink(path);
    gHelperLogStart = -1;
}

static void test_log_cap_requires_verified_stderr(void)
{
    char expected[] = "/tmp/proxy-log-expected-XXXXXX";
    char other[] = "/tmp/proxy-log-other-XXXXXX";
    int expectedFD = mkstemp(expected);
    int otherFD = mkstemp(other);
    assert(expectedFD >= 0 && otherFD >= 0);
    dprintf(expectedFD, "expected\n");
    dprintf(otherFD, "other\n");

    gHelperLogStart = -1;
    keptLength = 0;
    keptLog[0] = 0;
    CHECK(truncate_helper_log(expectedFD, expected),
          "verified log identity allows truncation");
    CHECK(lseek(expectedFD, 0, SEEK_END) == 0,
          "verified log is truncated");

    dprintf(expectedFD, "expected remains\n");
    const off_t otherBefore = lseek(otherFD, 0, SEEK_END);
    CHECK(!truncate_helper_log(otherFD, expected),
          "different regular stderr is refused");
    CHECK(lseek(otherFD, 0, SEEK_END) == otherBefore,
          "different regular stderr is left intact");

    char link[] = "/tmp/proxy-log-link-XXXXXX";
    int linkFD = mkstemp(link);
    assert(linkFD >= 0);
    close(linkFD);
    unlink(link);
    CHECK(symlink(expected, link) == 0, "test symlink is created");
    const off_t expectedBefore = lseek(expectedFD, 0, SEEK_END);
    CHECK(!truncate_helper_log(expectedFD, link),
          "symlink at expected path is refused");
    CHECK(lseek(expectedFD, 0, SEEK_END) == expectedBefore,
          "symlink refusal leaves the log intact");
    CHECK(occurrences(keptLog, "helper log cap disabled") == 2,
          "each verification failure keeps one diagnostic line");

    close(expectedFD);
    close(otherFD);
    unlink(expected);
    unlink(other);
    unlink(link);
    gHelperLogStart = -1;
}

static void test_control_discovery_kept_log(void)
{
    scriptedUSBEnvironment = true;
    scriptedUSBMissing = true;
    scriptedRegistryID = 141;
    scriptedProductID = 15;
    endpoint = &(RestoreEndpoint){.unit = 42};
    const uint64_t start = scriptedNowNs = 5000 * NSEC_PER_SEC;
    scriptedOpens = 0;
    keptLength = 0;
    capture_log();

    /* (a) and (b): start line with the version, then the registry, before any open. */
    log_helper_start();
    char startLine[96];
    snprintf(startLine, sizeof startLine, "MaestroVolumeProxy starting (pid %d, helper version %u) at ",
             getpid(), MAESTRO_HELPER_VERSION);
    CHECK(gHelperStartNs == start && occurrences(keptLog, startLine) == 1 &&
          occurrences(keptLog, "MaestroVolumeProxy starting") == 1,
          "M4a: the start line carries the helper version, is kept, and appears once");
    scriptedApogeeCount = 0;
    scriptedApogeeListings = 0;
    first_usb_pass();
    CHECK(scriptedApogeeListings == 2 && occurrences(keptLog, "no Apogee USB device in the registry\n") == 1,
          "M4b: an empty registry is said at start and fresh reconcile listings are counted separately");
    scriptedApogee[0].pid = 0x0f; scriptedApogee[0].location = 0x02110000; scriptedApogee[0].noLocation = false;
    scriptedApogee[1].pid = 0xd1; scriptedApogee[1].location = 0; scriptedApogee[1].noLocation = true;
    scriptedApogeeCount = 2;
    first_usb_pass();
    CHECK(occurrences(keptLog, "Apogee USB devices in the registry: PID 0x0F location 0x02110000, "
                               "PID 0xD1 location unknown\n") == 1,
          "M4b: every Apogee device is listed with PID and locationID");
    for (unsigned i = 0; i < ScriptedEntryLimit; ++i) {
        scriptedApogee[i].pid = (uint16_t)(0x20 + i);
        scriptedApogee[i].location = 0x01000000 + i;
        scriptedApogee[i].noLocation = false;
    }
    scriptedApogeeCount = ScriptedEntryLimit;
    first_usb_pass();
    CHECK(strstr(keptLog, "PID 0x5F location 0x0100003F\n") != NULL,
          "the listing includes every device, including the last of 64");
    scriptedListingFails = true;
    first_usb_pass();
    scriptedListingFails = false;
    CHECK(occurrences(keptLog, "Apogee USB registry could not be read: 0xE00002BC\n") == 1,
          "a registry failure is said, not reported as an empty bus");
    CHECK(!scriptedIteratorsOpen && !scriptedEntriesOpen, "every iterator and registry entry is released");
    CHECK(!scriptedOpens && !endpoint->transfers && !gControl.pid,
          "listing the registry opens nothing and sends nothing");

    /* (c), (d), (e): the unit appears 12 s after start and answers after 3.4 s. */
    scriptedApogeeCount = 0;
    scriptedUSBMissing = false;
    scriptedNowNs = start + 12 * NSEC_PER_SEC;
    controlBootEnd = scriptedNowNs + 3400 * NSEC_PER_MSEC;
    reconcile_audio_binding();
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    controlBootEnd = 0;
    const char *seen = strstr(keptLog, "Control-only PID 0x0F: seen 12 s after helper start\n");
    const char *opened = strstr(keptLog, "Control-only PID 0x0F: opened\n");
    const char *sent = strstr(keptLog, "Control-only PID 0x0F: first read sent (attempt 1), waiting up to 30 s\n");
    const char *answered = strstr(keptLog, "Control-only unit: Pro Tools HD, PID 0x0F: first read answered after 3400 ms\n");
    CHECK(seen && opened && sent && answered && seen < opened && opened < sent && sent < answered && gControl.token,
          "M4c-e: seen, opened, first read sent and its answer are kept, in that order");
    CHECK(occurrences(keptLog, "seen ") == 1 && occurrences(keptLog, ": opened") == 1 &&
          occurrences(keptLog, "first read sent") == 1,
          "an attached unit adds no line on later ticks");

    /* A replug that does not answer: each attempt, its duration and its back-off. */
    scriptedUSBMissing = true;
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    CHECK(occurrences(keptLog, "Control-only unit: detached PID 0x0F\n") == 1, "the detach is kept");
    scriptedUSBMissing = false;
    scriptedRegistryID = 142;
    keptLength = 0;
    keptLog[0] = 0;
    controlBootEnd = 1;
    controlNeverAnswers = true;
    scriptedNowNs = start + 40 * NSEC_PER_SEC;
    reconcile_audio_binding();
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    scriptedNowNs += 4 * NSEC_PER_SEC;
    controlNeverAnswers = false;
    controlBootEnd = scriptedNowNs + 1200 * NSEC_PER_MSEC;
    reconcile_audio_binding();
    controlBootEnd = 0;
    const char *expected[] = {
        "Control-only PID 0x0F: seen 40 s after helper start\n",
        "Control-only PID 0x0F: opened\n",
        "Control-only PID 0x0F: first read sent (attempt 1), waiting up to 30 s\n",
        "Control-only PID 0x0F: first read failed after 30000 ms, retry in 2 s\n",
        "Control-only PID 0x0F: first read sent (attempt 2), waiting up to 30 s\n",
        "Control-only PID 0x0F: first read failed after 30000 ms, retry in 4 s\n",
        "Control-only PID 0x0F: first read sent (attempt 3), waiting up to 30 s\n",
        "Control-only unit: Pro Tools HD, PID 0x0F: first read answered after 1200 ms\n",
    };
    const char *at = keptLog;
    for (unsigned i = 0; i < sizeof expected / sizeof *expected; ++i) {
        const char *found = at ? strstr(at, expected[i]) : NULL;
        CHECK(found == at, expected[i]);
        at = found ? found + strlen(expected[i]) : NULL;
    }
    CHECK(at && !*at && gControl.token, "M4e: nothing else is kept for a slow attach, and it ends attached");

    /* (f) no unit: the registry line once a minute for ten minutes, then never. */
    scriptedUSBMissing = true;
    scriptedNowNs += 2 * NSEC_PER_SEC;
    reconcile_audio_binding();
    scriptedNowNs = 6000 * NSEC_PER_SEC;
    log_helper_start();
    keptLength = 0;
    keptLog[0] = 0;
    scriptedApogeeListings = 0;
    unsigned lines = 0, attachedLines = 0, audioLines = 0;
    for (uint64_t t = 5; t <= 900; t += 2) {
        scriptedNowNs = 6000 * NSEC_PER_SEC + t * NSEC_PER_SEC + 400 * NSEC_PER_MSEC;
        /* Minute 3: a control-only unit is attached. Minute 5: a USB Audio unit is listed. */
        scriptedUSBMissing = !(t >= 170 && t < 190);
        if (!scriptedUSBMissing) controlBootEnd = scriptedNowNs;
        scriptedApogee[0].pid = 0x10;
        scriptedApogeeCount = t >= 290 && t < 310;
        unsigned before = occurrences(keptLog, " Apogee USB device");
        reconcile_audio_binding();
        unsigned added = occurrences(keptLog, " Apogee USB device") - before;
        if (!scriptedUSBMissing) attachedLines += added;
        else if (scriptedApogeeCount) audioLines += added;
        else lines += added;
        if (added) CHECK(t % 60 < 2 && t / 60 >= 1 && t / 60 <= 10, "only on the first tick of minutes 1-10");
    }
    controlBootEnd = 0;
    CHECK(lines == 8 && occurrences(keptLog, "no Apogee USB device in the registry\n") == 8,
          "M4f: with no unit, the registry line repeats once a minute for ten minutes, then never");
    CHECK(!attachedLines && !audioLines,
          "M4f: not while a control-only unit is attached or a USB Audio unit is on the bus");
    CHECK(scriptedApogeeListings == 448 + 9 && !scriptedIteratorsOpen && !scriptedEntriesOpen,
          "448 ticks and nine minute listings (attached at minute three), all released");
    const char *log = captured_log();
    CHECK(strstr(log, "[proxy] MaestroVolumeProxy starting (pid") && strstr(log, "helper version 18)") &&
          strstr(log, "[proxy] no Apogee USB device in the registry") &&
          strstr(log, "[proxy] Control-only PID 0x0F: seen 12 s after helper start") &&
          strstr(log, "[proxy] Control-only PID 0x0F: first read sent (attempt 1), waiting up to 30 s") &&
          strstr(log, "[proxy] Control-only PID 0x0F: first read failed after 30000 ms, retry in 2 s"),
          "the kept lines are in the file log too");
    for (unsigned t = 0; t < endpoint->transfers; ++t)
        CHECK(endpoint->trace[t].read, "discovery only reads");
    end_control_discovery_test();
}

static void test_control_fpga_versions(void)
{
    uint8_t saved[2];
    memcpy(saved, gControl.cards, 2);
    send_pair_message(test_restore_command("helperVersion"));
    CHECK(xpc_dictionary_get_bool(testVolumeState, "controlOnlyFPGAVersions"), "advertises FPGA reads");
    endpoint->transfers = 0;
    for (unsigned index = 0; index < 2; ++index) {
        for (unsigned card = 0; card <= UINT8_MAX; ++card) {
            gControl.cards[index] = card;
            CHECK(control_command_allowed(&gControl, 0xa0, true, gControl.pid, 0, index + 2, 3, NULL)
                  == (card >= 2 && card <= 7), "only an installed converter has a card FPGA");
        }
    }
    for (unsigned value = 1; value <= 3; ++value) {
        CHECK(control_address_fixture(0xa0, true, true, true, gControl.token, 3, 1, value) != 0 &&
              control_address_fixture(0xa0, true, true, true, gControl.token, 2, 0, value) != 0 &&
              control_address_fixture(0xa0, true, true, true, gControl.token ^ 1, 3, 0, value) != 0 &&
              control_payload_fixture(0xa0, false, true, true, gControl.token, 3, 0, value, (uint8_t[]){1,2,3}) != 0,
              "reject wValue, length, stale token and writes");
    }
    for (unsigned value = 2; value <= 6; ++value)
        CHECK(control_address_fixture(0xa0, true, true, true, gControl.token, 3, 0, value) != 0 &&
              !endpoint->transfers, "unknown cards and hardware versions never reach USB");

    gControl.cards[0] = 3;
    gControl.cards[1] = 2;
    endpoint->unit = 0x0106990000000000ULL;
    for (unsigned value = 1; value <= 3; ++value) {
        // Even a version identical to firmware and the other FPGA is real.
        echoControlCommand = value == 3 ? 0xa0 : 0;
        for (unsigned attempt = 0; attempt < 2; ++attempt) {
            int status = control_address_fixture(0xa0, true, true, true, gControl.token, 3, 0, value);
            CHECK((status == 0) == (value != 3), "equal versions pass, identity echo fails");
            unsigned t = 2 * (value - 1);
            CHECK(endpoint->transfers == t + 2 && endpoint->trace[t].request == 0xc0 &&
                  endpoint->trace[t+1].read && endpoint->trace[t+1].request == 0xa0 &&
                  endpoint->values[t+1] == 0 && endpoint->trace[t+1].index == value &&
                  endpoint->trace[t+1].length == 3, "one identity primer and one original USB GET, no retries");
        }
    }
    echoControlCommand = 0;
    endpoint->unit = 42;
    memcpy(gControl.cards, saved, 2);
}

static void test_control_addresses(void)
{
    const struct { uint8_t op; int value, index; uint8_t byte; } invalid[] = {
        {0x10,1,0,1},{0x10,0,2,1},{0x11,0,0,3},{0x12,0,0,4},
        {0x20,0x8000,4,4},{0x20,0x8000,8,3},{0x20,0,0,3},
        {0x21,0,32,1},{0x22,0,-1,1},{0x22,-1,0,1},{0x22,0,-2,1},
        {0x34,0,2,1},{0x34,0,1,1},{0x35,0,1,1},{0x36,0,1,1},{0x35,0,0,9},{0x36,0,0,0},{0x53,1,0,1},
        {0xc3,0,8,1},{0xc4,0,4,1},{0xc5,1,0,1},{0xc6,0,8,1},
        {0xca,0,0,2},{0xc7,0,0,9}
    };
    for (size_t i = 0; i < sizeof invalid / sizeof *invalid; ++i) {
        xpc_object_t m = test_restore_command("setProperty");
        xpc_dictionary_set_bool(m, "controlOnly", true);
        xpc_dictionary_set_uint64(m, "controlOnlyToken", gControl.token);
        xpc_dictionary_set_uint64(m, "bRequest", invalid[i].op);
        if (invalid[i].value >= 0) xpc_dictionary_set_uint64(m, "wValue", invalid[i].value);
        if (invalid[i].index >= 0) xpc_dictionary_set_uint64(m, "wIndex", invalid[i].index);
        if (invalid[i].index == -2) xpc_dictionary_set_string(m, "wIndex", "0");
        uint8_t data[] = {invalid[i].byte,127};
        xpc_dictionary_set_data(m, "data", data, invalid[i].op == 0x20 ? 2 : 1);
        unsigned before = endpoint->transfers;
        CHECK(send_pair_message(m) != 0 && endpoint->transfers == before, "invalid address or payload never transfers");
    }
    const struct { uint8_t op, length; uint16_t value, index; } invalidReads[] = {
        {0xa1, 1, 0, 2}, {0x60, 1, 0x8000, 8}, {0x20, 2, 0x8004, 4},
        {0x51, 5, 0, 1}, {0x54, 1, 1, 0}, {0xa0, 3, 0, 4}, {0xa0, 3, 1, 0},
        {0xc0, 8, 1, 0}, {0xde, 4, 0, 1}
    };
    for (size_t i = 0; i < sizeof invalidReads / sizeof *invalidReads; ++i) {
        unsigned before = endpoint->transfers;
        CHECK(control_address_fixture(invalidReads[i].op, true, true, true, gControl.token,
                                      invalidReads[i].length, invalidReads[i].value, invalidReads[i].index) != 0 &&
              endpoint->transfers == before, "invalid read address never transfers");
    }
    // Exercise the entire byte-sized read command space through the signed handler.
    const uint8_t lengths[256] = {
        [0x23]=1,[0x24]=1,[0x30]=64,[0xe7]=1,[0xe8]=1,[0xe9]=1,
        [0x20]=2,[0x21]=1,[0x22]=1,[0x25]=1,[0x26]=1,[0x27]=1,[0x34]=1,[0x35]=1,[0x36]=1,[0x51]=5,[0x53]=1,
        [0x54]=1,[0x60]=1,[0xa0]=3,[0xa1]=1,[0xc0]=8,[0xc3]=1,[0xc4]=1,
        [0xc5]=1,[0xc6]=1,[0xc7]=1,[0xc8]=1,[0xc9]=1,[0xca]=1,[0xde]=4
    };
    for (unsigned op = 0; op < 256; ++op) {
        endpoint->transfers = 0;
        int status = control_property_fixture(op, true, true, true, gControl.token, lengths[op] ? lengths[op] : 1);
        CHECK(lengths[op] ? (status == 0 && (op == 0x30 ? endpoint->transfers == 1 : endpoint->transfers >= 3)) : (status != 0 && !endpoint->transfers),
              "only enumerated reads reach the endpoint");
    }
}

static void check_control_transfer(uint8_t op, bool read, uint16_t value, uint16_t index,
                                   const uint8_t *data, size_t size, bool allowed)
{
    unsigned before = endpoint->transfers;
    int status = control_payload_fixture(op, read, true, true, gControl.token, size, value, index, data);
    CHECK(allowed ? status == 0 && endpoint->transfers > before : status != 0 && endpoint->transfers == before,
          "control-only handler enforces headphone and insert bounds before USB");
}

static int headphone_edit_get(void)
{
    xpc_object_t m = test_restore_command("getProperty");
    xpc_dictionary_set_bool(m, "controlOnly", true);
    xpc_dictionary_set_bool(m, "headphoneEdit", true);
    xpc_dictionary_set_uint64(m, "controlOnlyToken", gControl.token);
    xpc_dictionary_set_uint64(m, "bRequest", 0x54);
    xpc_dictionary_set_uint64(m, "wValue", 0);
    xpc_dictionary_set_uint64(m, "wIndex", 0);
    xpc_dictionary_set_uint64(m, "dataLength", 1);
    return send_pair_message(m);
}

static void test_hd_headphone_edit_transfers(void)
{
    endpoint->headphones = 0x36;
    for (unsigned hp = 0; hp < 2; ++hp) {
        check_control_transfer(0x54, true, 0, 0, NULL, 1, true);
        endpoint->transfers = 0;
        CHECK(headphone_edit_get() == 0, "one assignment GET for an edit after verified recall");
        uint8_t packed = hp ? 0x77 : 0x37;
        uint8_t dest = 224 + hp * 2;
        check_control_transfer(0x54, false, 0, 0, &packed, 1, true);
        check_control_transfer(0x31, false, 0, 0, (uint8_t[]){dest, 14}, 2, true);
        check_control_transfer(0x31, false, 0, 0, (uint8_t[]){dest + 1, 15}, 2, true);
        CHECK(endpoint->transfers == 4 && endpoint->trace[0].read && endpoint->trace[0].request == 0x54 &&
              !endpoint->trace[1].read && endpoint->trace[1].request == 0x54 && endpoint->headphones == packed &&
              endpoint->trace[2].request == 0x31 && endpoint->trace[3].request == 0x31 &&
              endpoint->routes[dest] == 14 && endpoint->routes[dest + 1] == 15,
              "exactly GET, packed SET, left route, right route on EP0");
    }
    check_control_transfer(0x53, true, 0, 0, NULL, 1, true); // different register, byte zero
    endpoint->headphones = 0;
    unsigned before = endpoint->transfers;
    CHECK(headphone_edit_get() != 0 && endpoint->transfers == before + 1,
          "ambiguous single read refuses the edit until a verified refresh");

    check_control_transfer(0x54, true, 0, 0, NULL, 1, true);
    before = endpoint->transfers;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) { return r->bRequest == 0x30 ? EndTimeout : EndNormal; };
    CHECK(control_address_fixture(0x30, true, true, true, gControl.token, 64, 0, 0) == -1 &&
          endpoint->transfers == before + 1, "meter transfer timed out after verified headphone recall");
    endpointFault = NULL;
    CHECK(headphone_edit_get() == -1 && endpoint->transfers == before + 1,
          "failed transfer invalidates headphone edit before USB");
}

static void test_control_headphones_and_inserts(bool hd)
{
    for (uint8_t dest = 224; dest <= 227; ++dest) {
        uint8_t route[] = {dest, 14 + (dest & 1)};
        check_control_transfer(0x31, false, 0, 0, route, 2, hd);
        if (hd) {
            CHECK(endpoint->routes[dest] == route[1], "headphone crosspoint receives exact pair");
            unsigned before = endpoint->transfers;
            CHECK(control_payload_fixture(0x31, false, false, true, gControl.token, 2, 0, 0, route) != 0 &&
                  control_payload_fixture(0x31, false, true, true, gControl.token ^ 1, 2, 0, 0, route) != 0 &&
                  control_payload_fixture(0x31, false, true, false, gControl.token, 2, 0, 0, route) != 0 &&
                  endpoint->transfers == before, "flag, live token and signed sender required");
        }
    }
    uint8_t route[] = {224, 0};
    check_control_transfer(0x31, false, 1, 0, route, 2, false);
    check_control_transfer(0x31, false, 0, 1, route, 2, false);
    check_control_transfer(0x31, false, 0, 0, route, 1, false);
    check_control_transfer(0x31, false, 0, 0, (uint8_t[]){32, 0}, 2, false);
    check_control_transfer(0x31, false, 0, 0, (uint8_t[]){224, 32}, 2, false);
    check_control_transfer(0x31, false, 0, 0, (uint8_t[]){224, 1}, 2, false);
    check_control_transfer(0x31, false, 0, 0, (uint8_t[]){225, 0}, 2, false);
    check_control_transfer(0x31, false, 0, 0, (uint8_t[]){227, 31}, 2, false); // slot 2 is Mic Pre
    check_control_transfer(0x54, false, 0, 0, (uint8_t[]){0x71}, 1, hd);
    for (uint8_t op = 0xc8; op <= 0xc9; ++op) {
        uint8_t data = op == 0xc8 ? 128 : 1;
        check_control_transfer(op, true, 0, 7, NULL, 1, true);
        check_control_transfer(op, false, 0, 7, &data, 1, true);
        check_control_transfer(op, true, 0, 7, NULL, 1, true);
        size_t length = 0;
        const uint8_t *reply = xpc_dictionary_get_data(testVolumeState, "data", &length);
        CHECK(reply && length == 1 && reply[0] == data, "read back the stored insert mask or return");
        uint8_t *reg = op == 0xc8 ? endpoint->inserts : endpoint->returns;
        reg[7] = 3;
        CHECK(control_address_fixture(op, true, true, true, gControl.token, 1, 0, 7) != 0,
              "malformed insert replies are not published");
        reg[7] = data;
        check_control_transfer(op, false, 0, 8, &data, 1, false);
        check_control_transfer(op, true, 0, 8, NULL, 1, false);
        check_control_transfer(op, false, 1, 0, &data, 1, false);
        check_control_transfer(op, false, 0, 0, (uint8_t[]){3}, 1, false);
    }
    endpoint->cards[1] = 3;
    report_control_cards();
    check_control_transfer(0x31, false, 0, 0, (uint8_t[]){227, 31}, 2, hd);
    for (uint8_t op = 0xc8; op <= 0xc9; ++op) {
        check_control_transfer(op, true, 0, 0, NULL, 1, false);
        check_control_transfer(op, false, 0, 0, route, 1, false);
    }
    endpoint->cards[1] = 1;
    report_control_cards();
}

static void test_control_format(void)
{
    uint8_t valid[] = {0, 2, 6, 8, 9, 10};
    const bool known = gSpeakerModeKnown, line = gSpeakerLineMode;
    const uint32_t monitor = gMonitorOutput;
    for (unsigned i = 0; i < sizeof valid; ++i) {
        // A USB Audio mode update would set known and change this opposite state.
        gSpeakerModeKnown = false;
        gSpeakerLineMode = valid[i] != 0;
        unsigned before = endpoint->transfers;
        check_control_transfer(0x25, false, 0, 0, &valid[i], 1, true);
        CHECK(endpoint->transfers == before + 1 && endpoint->trace[before].request == 0x25 &&
              endpoint->trace[before].bytes[0] == valid[i] && !endpoint->trace[before].read,
              "speaker mode forwards exactly the chosen byte");
        CHECK(!gSpeakerModeKnown && gSpeakerLineMode == (valid[i] != 0) && gMonitorOutput == monitor,
              "control-only writes do not update USB Audio speaker mode or volume-key target");
    }
    gSpeakerModeKnown = known;
    gSpeakerLineMode = line;
    check_control_transfer(0x25, true, 0, 0, NULL, 1, true);
    const uint8_t invalid[] = {1, 3, 4, 5, 7, 11, 255};
    for (unsigned i = 0; i < sizeof invalid; ++i)
        check_control_transfer(0x25, false, 0, 0, &invalid[i], 1, false);
    check_control_transfer(0x25, false, 0, 1, valid, 1, false);
    check_control_transfer(0x25, false, 1, 0, valid, 1, false);
    check_control_transfer(0x25, false, 0, 0, valid, 2, false);
}

static void test_control_speaker_clears(void)
{
    const uint8_t off[] = {0, 0};
    const uint8_t ops[] = {0xe8, 0xe7, 0x27};
    bool savedMute = gSpeakerMuted, savedCachedMute = gCachedMuted;
    gSpeakerMuted = gCachedMuted = true;
    for (size_t i = 0; i < sizeof ops; ++i) {
        uint8_t op = ops[i];
        uint16_t index = op == 0x27 ? 0 : 2;
        check_control_transfer(op, true, 0, index, NULL, 1, true);
        unsigned before = endpoint->transfers;
        check_control_transfer(op, false, 0, index, off, 1, true);
        RestoreTransfer t = endpoint->trace[before];
        CHECK(endpoint->transfers == before + 1 && !t.read && t.request == op && t.index == index &&
              endpoint->values[before] == 0 && t.length == 1 && t.bytes[0] == 0,
              "each clear reaches the speaker register exactly once with byte 00");
        CHECK(gSpeakerMuted && gCachedMuted, "control-only clear preserves USB Audio mute bookkeeping");
        check_control_transfer(op, false, 0, index, (uint8_t[]){1}, 1, true);
        check_control_transfer(op, false, 0, index, (uint8_t[]){255}, 1, false);
        check_control_transfer(op, false, 0, index, off, 2, false);
        check_control_transfer(op, false, 1, index, off, 1, false);
        for (uint16_t wrong = 0; wrong <= 3; ++wrong) {
            if (wrong == index || (op != 0x27 && wrong < 3)) continue;
            check_control_transfer(op, false, 0, wrong, off, 1, false);
            check_control_transfer(op, true, 0, wrong, NULL, 1, false);
        }
        before = endpoint->transfers;
        CHECK(control_payload_fixture(op, false, false, true, gControl.token, 1, 0, index, off) != 0 &&
              control_payload_fixture(op, false, true, true, 0, 1, 0, index, off) != 0 &&
              control_payload_fixture(op, false, true, true, gControl.token ^ 1, 1, 0, index, off) != 0 &&
              control_payload_fixture(op, false, true, false, gControl.token, 1, 0, index, off) != 0 &&
              endpoint->transfers == before, "each clear requires the flag, current token and signed sender");
    }
    gSpeakerMuted = savedMute;
    gCachedMuted = savedCachedMute;
    check_control_transfer(0x26, true, 0, 0, NULL, 1, true);
    check_control_transfer(0x26, true, 0, 1, NULL, 1, false);
    check_control_transfer(0x26, false, 0, 0, off, 1, true);
}

static void test_control_monitor_and_meters(void)
{
    uint8_t bytes[65] = {1};
    const struct { uint8_t op, lastIndex, max, length; bool readOnly, writeOnly; } rules[] = {
        {0x23, 1, 64, 1, false, false}, {0x24, 1, 1, 1, false, false},
        {0x26, 0, 64, 1, false, false}, {0x27, 0, 1, 1, false, false},
        {0xe7, 2, 1, 1, false, false}, {0xe8, 2, 1, 1, false, false},
        {0xe9, 0, 7, 1, false, false}, {0x30, 1, 0, 64, true, false},
        {0x13, 0, 1, 1, false, true}
    };
    for (size_t r = 0; r < sizeof rules / sizeof *rules; ++r) {
        uint8_t op = rules[r].op, max = rules[r].max, len = rules[r].length;
        for (int read = 0; read <= 1; ++read) {
            bool allowed = read ? !rules[r].writeOnly : !rules[r].readOnly;
            for (int index = 0; index <= rules[r].lastIndex; ++index) {
                endpoint->transfers = 0;
                bytes[0] = max;
                check_control_transfer(op, read, 0, index, bytes, len, allowed);
                if (!allowed) continue;
                check_control_transfer(op, read, 1, index, bytes, len, false);
                check_control_transfer(op, read, 0, index, bytes, len + 1, false);
                check_control_transfer(op, read, 0, rules[r].lastIndex + 1, bytes, len, false);
                unsigned before = endpoint->transfers;
                CHECK(control_payload_fixture(op, read, false, true, gControl.token, len, 0, index, bytes) != 0 &&
                      control_payload_fixture(op, read, true, true, 0, len, 0, index, bytes) != 0 &&
                      control_payload_fixture(op, read, true, false, gControl.token, len, 0, index, bytes) != 0 &&
                      endpoint->transfers == before, "monitor and meter requests require flag, token and signature");
                uint16_t savedPID = gControl.pid;
                gControl.pid = 0x10;
                check_control_transfer(op, read, 0, index, bytes, len, false);
                gControl.pid = savedPID;
                if (!read) {
                    endpointFault = ^EndpointResult(IOUSBDevRequest *r) { return EndShort; };
                    CHECK(control_payload_fixture(op, false, true, true, gControl.token, len, 0, index, bytes) != 0,
                          "a short monitor write is reported as failed");
                    endpointFault = NULL;
                    bytes[0] = max + 1;
                    check_control_transfer(op, false, 0, index, bytes, len, false);
                    bytes[0] = 0;
                    check_control_transfer(op, false, 0, index, bytes, len, op != 0xe9 && op != 0x13);
                }
            }
        }
    }
}

static void test_control_logs(void)
{
    FILE *log = tmpfile();
    int saved = dup(STDERR_FILENO);
    assert(log && saved >= 0 && dup2(fileno(log), STDERR_FILENO) >= 0);
    scriptedUSBMissing = true;
    reconcile_control_only_usb(&gControl, false);
    scriptedUSBMissing = false;
    uint64_t previousTime = scriptedNowNs;
    scriptedNowNs = 100 * NSEC_PER_SEC;
    controlBootEnd = scriptedNowNs + 3400 * NSEC_PER_MSEC;
    reconcile_control_only_usb(&gControl, false);
    controlBootEnd = 0;
    report_control_cards();
    long before = ftell(log);
    report_control_cards();
    CHECK(before == ftell(log), "routine card refreshes stay quiet");
    check_control_transfer(0x20, false, 0x8000, 2, (uint8_t[]){1, 127}, 2, true);
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) { return r->bRequest == 0x25 ? EndTimeout : EndNormal; };
    CHECK(control_payload_fixture(0x25, false, true, true, gControl.token, 1, 0, 0, (uint8_t[]){2}) != 0,
          "failed forwarded write returns failure");
    endpointFault = NULL;
    check_control_transfer(0xe8, false, 0, 2, (uint8_t[]){0}, 1, true);
    check_control_transfer(0xe7, false, 0, 2, (uint8_t[]){0}, 1, true);
    check_control_transfer(0x27, false, 0, 0, (uint8_t[]){0}, 1, true);
    check_control_transfer(0x27, false, 0, 0, (uint8_t[]){2}, 1, false);
    assert(dup2(saved, STDERR_FILENO) >= 0);
    close(saved);
    scriptedNowNs = previousTime;
    rewind(log);
    char buf[8192] = {0};
    size_t count = fread(buf, 1, sizeof(buf)-1, log);
    CHECK(count < sizeof(buf)-1 && strstr(buf, "Control-only unit: Pro Tools HD, PID 0x0F: first read answered after 3400 ms") &&
          strstr(buf, "identity available, firmware 1.6.72") &&
          strstr(buf, "card in slot 1 = 3") && strstr(buf, "card in slot 2 = 1") &&
          strstr(buf, "Control-only unit: detached PID 0x0F"), "attachment, cards and detach logged");
    CHECK(strstr(buf, "WRITE 0x20 index 2 wValue 0x8000 bytes [01 7F] OK") &&
          strstr(buf, "WRITE 0x25 index 0 wValue 0x0000 bytes [02] FAILED") &&
          strstr(buf, "WRITE 0xE8 index 2 wValue 0x0000 bytes [00] OK") &&
          strstr(buf, "WRITE 0xE7 index 2 wValue 0x0000 bytes [00] OK") &&
          strstr(buf, "WRITE 0x27 index 0 wValue 0x0000 bytes [00] OK") &&
          strstr(buf, "refused setProperty 0x27: command, address or payload outside allowlist"),
          "write log carries bytes and result and refusal log gives the reason");
    fclose(log);
}

static void test_control_only_lifecycle_and_handlers(void)
{
    const uint16_t pids[] = {0x0F, 0x09, 0x0E, 0x08};
    const char *modes[] = {"proToolsHD", "proToolsHD", "standalone", "standalone"};
    scriptedUSBEnvironment = true;
    scriptedAudioDevice = kAudioObjectUnknown;
    scriptedUSBMissing = false;
    scriptedProductID = 0;
    RestoreEndpoint lifecycleEndpoint = {.unit = 42};
    scriptedRegistryID = 12345;
    endpoint = &lifecycleEndpoint;
    open_test_peer();
    MaestroAudioShm *savedRing = gAudioRing;
    gAudioRing = calloc(1, sizeof *gAudioRing);
    assert(gAudioRing);

    useFixtureRequirement = true;
    open_pair_client();
    controlFirmwareFixture = true;
    /* The real attach path opens each control-only PID and returns before any
       configure, audio, clock, routing, or restore transfer. */
    for (size_t i = 0; i < sizeof pids / sizeof pids[0]; ++i) {
        close_usb_device();
        scriptedProductID = pids[i];
        scriptedOpens = scriptedCloses = 0;
        init_usb_hardware();
        CHECK(gControl.dev && gControl.pid == pids[i] && scriptedOpens == 1,
              "control-only PID opens on the endpoint without entering audio setup");
        CHECK(!gUSBDev, "audio handle remains closed");
        CHECK(gRefusalCount == 0, "a fresh control-only attach has no refused requests");
        xpc_object_t version = test_restore_command("helperVersion");
        send_pair_message(version);
        CHECK(xpc_dictionary_get_bool(testVolumeState, "controlOnly") &&
              xpc_dictionary_get_bool(testVolumeState, "controlOnlyHeadphonesAndInserts") &&
              xpc_dictionary_get_bool(testVolumeState, "controlOnlyMainOutputFormat") &&
              xpc_dictionary_get_bool(testVolumeState, "controlOnlyMainOutputClears") &&
              xpc_dictionary_get_bool(testVolumeState, "controlOnlyMonitor") &&
              xpc_dictionary_get_bool(testVolumeState, "controlOnlyMeters") &&
              xpc_dictionary_get_uint64(testVolumeState, "controlOnlyProductID") == pids[i] &&
              strcmp(xpc_dictionary_get_string(testVolumeState, "controlOnlyMode"), modes[i]) == 0,
              "helper reports the control-only mode and PID");
        CHECK(xpc_dictionary_get_uint64(testVolumeState, "controlOnlyIdentity") == 42 &&
              strcmp(xpc_dictionary_get_string(testVolumeState, "controlOnlyFirmware"), "1.6.72") == 0,
              "helper reports identity and firmware from verified reads");
        unsigned opensBeforeUnknownPick = scriptedOpens;
        xpc_object_t unknownPick = test_restore_command("selectControlOnlyUnit");
        xpc_dictionary_set_uint64(unknownPick, "registryID", UINT64_MAX);
        CHECK(send_pair_message(unknownPick) != 0 && scriptedOpens == opensBeforeUnknownPick && gControl.token,
              "an unknown control-only registry ID is refused without changing the attachment");
        unsigned starts = scriptedAudioStarts;
        scriptedAudioDevice = 254; // A stale HAL device must not make this AIM playable.
        reconcile_audio_binding();
        start_audio_output(gAudioRing);
        CHECK(maestro_shm_device_absent(gAudioRing) && !gOutputUnit && scriptedAudioStarts == starts,
              "plugin sees an absent audio device and no AudioUnit starts");
        scriptedAudioDevice = kAudioObjectUnknown;
        set_power_lock(true);
        set_power_lock(false);
        send_test_event(test_restore_command("getWriteShadow"));
        CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == HELPER_STATUS_UNIT_NOT_OPEN,
              "older apps see no open audio unit");
        reconcile_audio_binding();
        scriptedUSBMissing = true;
        reconcile_audio_binding();
        CHECK(!gControl.dev && !gUSBDev && !gOutputUnit, "unplug retires the non-audio handle");
        for (unsigned t = 0; t < lifecycleEndpoint.transfers; ++t)
            CHECK(lifecycleEndpoint.trace[t].read, "attach, wake, polling and unplug only read");
        scriptedUSBMissing = false;
    }
    close_usb_device();
    free(gAudioRing);
    gAudioRing = savedRing;
    scriptedProductID = 0x0f;
    for (uint16_t other = 0x10; other <= 0x12; ++other) {
        scriptedSecondProductID = other;
        CHECK(!reconcile_control_only_usb(&gControl, false) && !gControl.dev && !gUSBDev,
              "an enumerated audio PID wins without opening a control handle");
    }
    scriptedSecondProductID = 0;

    /* Drive the real XPC handlers through a signed fixture endpoint. */
    endpoint = &(RestoreEndpoint){.cards = {3,1}};
    scriptedProductID = 0x0F;
    init_usb_hardware();
    endpoint->transfers = 0;
    useFixtureRequirement = true;
    report_control_cards();
    endpoint->transfers = 0;
    const uint8_t allowed[] = {0x10, 0x11, 0x12, 0x20, 0x21, 0x22,
                               0x34, 0x35, 0x36, 0x53, 0x54, 0xC8, 0xC9, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xCA};
    for (size_t i = 0; i < sizeof allowed; ++i) {
        CHECK(send_control_property(allowed[i], false, true, true) == 0 &&
              endpoint->transfers == i + 1,
              "a signed allowlisted control-only write reaches the endpoint");
    }
    const uint8_t denied[] = {0x03, 0x04, 0x30, 0x31, 0x50, 0x51, 0x52, 0x81,
                              0xb0, 0xb1, 0xb2, 0xb3, 0xc2, 0xdd};
    for (size_t i = 0; i < sizeof denied; ++i)
        CHECK(send_control_property(denied[i], false, true, true) == -1 && endpoint->transfers == sizeof allowed,
              "forbidden command refused before transfer");
    CHECK(send_control_property(0xDD, true, true, true) == -1 && endpoint->transfers == sizeof allowed,
          "a preference-lock read is refused without a USB transfer");
    CHECK(send_control_property(0x20, false, false, true) == -1 && endpoint->transfers == sizeof allowed,
          "a request without the explicit control-only flag is refused");
    CHECK(send_control_property(0xa0, true, false, true) != 0 && endpoint->transfers == sizeof allowed,
          "unflagged reads do not reach the control-only endpoint");
    CHECK(control_property_fixture(0x20, false, true, true, gControl.token, 1) == -1 &&
          control_property_fixture(0x53, false, true, true, gControl.token ^ 1, 1) == -1 &&
          endpoint->transfers == sizeof allowed, "malformed and stale edits never transfer");
    useFixtureRequirement = false;
    CHECK(send_control_property(0xa0, true, true, false) != 0 && endpoint->transfers == sizeof allowed,
          "unsigned reads do not reach the control-only endpoint");
    CHECK(send_control_property(0x20, false, true, false) == -1 && endpoint->transfers == sizeof allowed,
          "an unsigned control-only request is refused without a USB transfer");
    useFixtureRequirement = true;
    CHECK(send_control_property(0xA0, true, true, true) == 0 && endpoint->transfers == sizeof allowed + 3,
          "verified firmware read returns after a distinct intervening reply");
    // Identity and firmware start with 01. Status starts with 00, so remove
    // that decoy to require comparison beyond the common leading byte.
    endpoint->unit = 0x0102030405060708ULL;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) { return r->bRequest == 0xde ? EndTimeout : EndNormal; };
    CHECK(send_control_property(0xa0, true, true, true) == 0, "matching first decoy byte does not discard real firmware");
    endpointFault = NULL;
    echoControlCommand = 0x53;
    CHECK(send_control_property(0x53, true, true, true) == -1,
          "an unanswered register echo must not become a displayed setting");
    echoControlCommand = 0;
    scriptedProductID = 0x08;
    reconcile_audio_binding();
    report_control_cards();
    test_control_format();
    test_control_speaker_clears();
    test_control_monitor_and_meters();
    check_control_transfer(0x28, true, 0, 1, NULL, 12, true); // Standalone's clock, as HD's
    check_control_transfer(0x28, true, 0, 0, NULL, 12, false);
    test_control_headphones_and_inserts(false);
    unsigned before = endpoint->transfers;
    CHECK(send_control_property(0x53, false, true, true) == -1 && endpoint->transfers == before,
          "Standalone refuses the HD star-clock command");
    send_pair_message(test_restore_command("helperVersion"));
    xpc_object_t one = xpc_array_get_value(xpc_dictionary_get_array(testVolumeState, "controlOnlyUnits"), 0);
    CHECK(gControl.refusals && xpc_dictionary_get_uint64(one, "controlOnlyRefusedRequests") == gControl.refusals,
          "singleton refusals are attributed to the live session");
    useFixtureRequirement = false;
    send_pair_message(test_restore_command("helperVersion"));
    CHECK(xpc_dictionary_get_count(testVolumeState) == 3 &&
          xpc_dictionary_get_value(testVolumeState, "helperVersion") &&
          xpc_dictionary_get_value(testVolumeState, "followFrontPanel") &&
          xpc_dictionary_get_value(testVolumeState, "monitorOutput"), "unsigned version reply has only legacy fields");
    useFixtureRequirement = true;
    send_pair_message(test_restore_command("helperVersion"));
    xpc_object_t refused = xpc_dictionary_get_dictionary(testVolumeState, "controlOnlyRefusals");
    CHECK(refused && xpc_dictionary_get_uint64(refused, "setProperty 0x53") == 2 &&
          xpc_dictionary_get_uint64(refused, "getProperty 0xA0") == 2,
          "refused commands survive attachment changes and appear in diagnostics");
    scriptedProductID = 0x0f;
    reconcile_audio_binding();

    report_control_cards();
    test_control_format();
    test_control_speaker_clears();
    test_control_monitor_and_meters();
    endpoint->unit = 42;
    test_control_logs();
    test_hd_headphone_edit_transfers();
    test_control_headphones_and_inserts(true);
    test_control_addresses();
    test_control_fpga_versions();
    endpoint->transfers = 0;
    CHECK(control_address_fixture(0x28, true, true, true, gControl.token, 12, 0, 1) == 0 &&
          endpoint->transfers == 2 && endpoint->trace[0].read && endpoint->trace[0].request == 0xa0 &&
          endpoint->trace[1].read && endpoint->trace[1].request == 0x28,
          "HD reads parameter updates at the original clock status address");
    size_t clockLength = 0;
    const uint8_t *clockData = xpc_dictionary_get_data(testVolumeState, "data", &clockLength);
    CHECK(clockData && clockLength == 12 &&
          memcmp(clockData, (uint8_t[]){0,0,0xbb,0x80,0,1,0,0,0,20,0,0}, 12) == 0,
          "clock status returns the unit's 48 kHz internal clock and external lock byte");
    echoControlCommand = 0x28;
    CHECK(control_address_fixture(0x28, true, true, true, gControl.token, 12, 0, 1) != 0 &&
          endpoint->transfers == 4, "a clock update that echoes the decoy is rejected without consuming it twice");
    echoControlCommand = 0;
    unsigned afterClock = endpoint->transfers;
    uint8_t packet[12] = {0};
    CHECK(control_payload_fixture(0x28, false, true, true, gControl.token, 12, 0, 1, packet) != 0 &&
          control_address_fixture(0x28, true, true, true, gControl.token, 12, 0, 0) != 0 &&
          control_address_fixture(0x28, true, true, true, gControl.token, 12, 1, 1) != 0 &&
          control_address_fixture(0x28, true, true, true, gControl.token, 11, 0, 1) != 0 &&
          endpoint->transfers == afterClock, "clock updates require exact read shape");
    endpoint->cards[1] = 0;
    report_control_cards();
    unsigned noPreamp = endpoint->transfers;
    CHECK(send_control_property(0xc3, false, true, true) != 0 && endpoint->transfers == noPreamp,
          "a line input without the preamp module refuses mic commands");
    controlFirmwareFixture = false;
    xpc_connection_cancel(pairClient);
    xpc_connection_cancel(pairListener);
    xpc_release(pairClient);
    xpc_release(pairListener);
    xpc_connection_cancel(secondAppClient);
    xpc_release(secondAppClient);
    drain_fixture_peers();
    endpoint = NULL;
    scriptedProductID = SYMPH_IO_PID;
    gHeadphones = (HeadphoneBlock){0};
    gHasReceivedVolume = false;
    gFollowFrontPanel = false;
    restoreScript = legacy;
    restoreLength = sizeof legacy / sizeof *legacy;
    restorePosition = 0;
    strictRestoreScript = true;
    init_usb_hardware();
    CHECK(!gControl.dev && gUSBDev && restorePosition == restoreLength,
          "HD to audio runs the unmodified full configure oracle");
    strictRestoreScript = false;
    endpoint = &lifecycleEndpoint;
    lifecycleEndpoint.transfers = 0;
    scriptedProductID = 0x0f;
    gHeadphoneMuteRestorePending[0] = true;
    gConfigurePairMask = 3;
    enroll_restore_peer(true);
    CHECK(app_requested_restore_hold(), "the outgoing audio app holds the unlock");
    gUnlockOwed = true;
    reconcile_audio_binding();
    CHECK(!gUSBDev && gControl.dev && !gHeadphoneMuteRestorePending[0] && !gConfigurePairMask &&
          !gUnlockOwed && app_requested_restore_hold(), "HD clears only the departed unit obligation");
    for (unsigned t = 0; t < lifecycleEndpoint.transfers; ++t)
        CHECK(lifecycleEndpoint.trace[t].read, "audio to HD never writes");
    endpoint = NULL;
    restorePosition = 0;
    restoreLength = sizeof legacy / sizeof *legacy - 1;
    strictRestoreScript = true;
    scriptedProductID = SYMPH_IO_PID;
    init_usb_hardware();
    CHECK(restorePosition == restoreLength && gUnlockOwed, "returning audio consumes the enrolled power-cycle trace");
    strictRestoreScript = false;
    clear_owed_unlock("test ended", false);
    close_usb_device();
    scriptedUSBMissing = true;
    reconcile_audio_binding();
    endpoint = NULL;
    close_test_peer();
    scriptedUSBMissing = false;
    scriptedProductID = 0;
    scriptedUSBEnvironment = false;
    scriptedAudioDevice = kAudioObjectUnknown;
    useFixtureRequirement = false;
}

static const ScriptedApogeeEntry hd2A = {0x0f, 0x1000, 101, false};
static const ScriptedApogeeEntry hd2B = {0x0e, 0x2000, 102, false};
static RestoreEndpoint hd2Endpoint;

static void hd2_tick(void)
{
    dispatch_sync(gQueue, ^{
        scriptedNowNs += 2 * NSEC_PER_SEC;
        reconcile_audio_binding();
    });
}

static void hd2_bus(unsigned count)
{
    scriptedApogee[0] = hd2A;
    scriptedApogee[1] = hd2B;
    scriptedApogeeCount = count;
}

static int hd2_pick(uint64_t id)
{
    xpc_object_t request = test_restore_command("selectControlOnlyUnit");
    xpc_dictionary_set_uint64(request, "registryID", id);
    return send_pair_message(request);
}

static xpc_object_t hd2_status(void)
{
    send_pair_message(test_restore_command("helperVersion"));
    return testVolumeState;
}

static void hd2_drain(void)
{
    // A receipt precedes the dispatch. Cross the same serial peer first,
    // then wait for the switch block on the USB queue.
    hd2_status();
    dispatch_sync(gQueue, ^{});
}

static void hd2_switch(uint64_t id)
{
    CHECK(hd2_pick(id) == 0, "known Symphony pick acknowledged");
    hd2_drain();
}

static void hd2_one_unit_same_requests(void)
{
    hd2Trace = true;
    scriptedUSBEnvironment = true;
    scriptedProductID = 0x0f;
    scriptedRegistryID = 101;
    scriptedNowNs = 500 * NSEC_PER_SEC;
    controlFirmwareFixture = true;
    endpoint = &(RestoreEndpoint){.unit = 42, .cards = {3, 7}};
    init_usb_hardware();
    for (int tick = 1; tick <= 5; ++tick) {
        scriptedNowNs += 2 * NSEC_PER_SEC;
        scriptedUSBMissing = tick == 3;
        if (tick == 4) scriptedRegistryID = 103;
        reconcile_audio_binding();
    }
    hd2Trace = false;
    // origin/dev 2345afde, scripted_control_timed: second, bmRequestType,
    // bRequest, wValue, wIndex, wLength, noDataTimeout, completionTimeout.
    static const char expected[] =
        "500 c0 a1 0 0 1 30000 30000\n"
        "500 c0 c0 0 0 8 30000 30000\n"
        "500 c0 a0 0 0 3 30000 30000\n"
        "500 c0 c0 0 0 8 30000 30000\n"
        "500 c0 a0 0 0 3 30000 30000\n"
        "500 c0 c0 0 0 8 30000 30000\n"
        "500 c0 a0 0 0 3 30000 30000\n"
        "508 c0 a1 0 0 1 30000 30000\n"
        "508 c0 c0 0 0 8 30000 30000\n"
        "508 c0 a0 0 0 3 30000 30000\n"
        "508 c0 c0 0 0 8 30000 30000\n"
        "508 c0 a0 0 0 3 30000 30000\n"
        "508 c0 c0 0 0 8 30000 30000\n"
        "508 c0 a0 0 0 3 30000 30000\n";
    CHECK(!strcmp(hd2Requests, expected), "hd2 1: complete one-unit request trace matches origin/dev");
    CHECK(hd2Counts[101].opens == 1 && hd2Counts[101].closes == 1 && hd2Counts[101].transfers == 7 &&
          hd2Counts[103].opens == 1 && hd2Counts[103].transfers == 7, "hd2 1: one open per enumeration");
    endpoint = &hd2Endpoint;
    scriptedProductID = 0;
}

static void hd2_second_arrival_does_not_switch(void)
{
    hd2_bus(1);
    scriptedApogee[0] = hd2B;
    hd2_tick();
    uint64_t token = gControl.token;
    hd2_bus(2);
    hd2_tick();
    CHECK(token && token == gControl.token && !hd2Counts[102].closes && !hd2Counts[101].opens &&
          !hd2Counts[101].transfers, "hd2 2: higher-priority arrival leaves the open unit alone");
}

static void hd2_default_stable_across_ticks(void)
{
    hd2_bus(2);
    scriptedApogee[0] = hd2B;
    scriptedApogee[1] = hd2A;
    hd2_tick();
    uint64_t token = gControl.token;
    hd2_bus(2);
    hd2_tick();
    scriptedApogee[0] = hd2B;
    scriptedApogee[1] = hd2A;
    hd2_tick();
    CHECK(token && token == gControl.token && hd2Counts[101].opens == 1 && !hd2Counts[102].opens,
          "hd2 3: PID priority and attachment survive reverse enumeration");
}

static void hd2_pick_and_pick_back(void)
{
    hd2_bus(2);
    scriptedApogee[1].pid = hd2A.pid;
    hd2_tick();
    uint64_t a = gControl.token;
    hd2_switch(102);
    uint64_t b = gControl.token;
    hd2_switch(101);
    CHECK(!strcmp(hd2Events, "+101 -101 +102 -102 +101 ") && hd2Counts[102].transfers == 7 &&
          hd2Counts[101].transfers == 14, "hd2 4: same-PID switches close the old handle before each open");
    CHECK(a && b && gControl.token && a != b && b != gControl.token && a != gControl.token,
          "hd2 4: all three attachments have distinct live tokens");
}

static void hd2_pick_current_no_reopen(void)
{
    hd2_bus(2);
    hd2_tick();
    uint64_t token = gControl.token;
    hd2_switch(101);
    CHECK(xpc_dictionary_get_uint64(hd2_status(), "controlOnlySelectedRegistryID") == 101 &&
          token == gControl.token && !strcmp(hd2Events, "+101 ") && hd2Counts[101].transfers == 7,
          "hd2 5: picking current records the preference without opening again");
}

static void hd2_pick_refused(void)
{
    hd2_bus(2);
    hd2_tick();
    uint64_t token = gControl.token;
    CHECK(hd2_pick(999) == -1 && hd2_pick(0) == -1, "hd2 6: unknown and zero IDs refused");
    xpc_object_t unsignedPick = test_restore_command("selectControlOnlyUnit");
    xpc_dictionary_set_uint64(unsignedPick, "registryID", 102);
    send_test_event(unsignedPick); // No XPC sender audit token.
    CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == -1, "hd2 6: unsigned sender refused");
    useFixtureRequirement = false;
    CHECK(hd2_pick(102) == -1, "hd2 6: unauthorized sender refused");
    useFixtureRequirement = true;
    scriptedApogee[2] = (ScriptedApogeeEntry){0x10, 0x3000, 104, false};
    scriptedApogeeCount = 3;
    CHECK(hd2_pick(102) == -1, "hd2 6: USB Audio blocks selection");
    hd2_drain();
    CHECK(token == gControl.token && !strcmp(hd2Events, "+101 ") &&
          !xpc_dictionary_get_value(testVolumeState, "controlOnlySelectedRegistryID"),
          "hd2 6: refusals change neither attachment nor preference");
}

static void hd2_chosen_removed_other_opens_then_returns(void)
{
    hd2_bus(2);
    hd2_tick();
    hd2_switch(102);
    scriptedApogeeCount = 1;
    hd2_tick();
    CHECK(gControl.token && hd2Counts[101].opens == 2 && hd2Counts[102].closes == 1 &&
          !xpc_dictionary_get_value(hd2_status(), "controlOnlySelectedRegistryID"),
          "hd2 7: absent choice hidden while fallback opens");
    scriptedApogee[1].registry = 103;
    scriptedApogeeCount = 2;
    hd2_tick();
    CHECK(hd2Counts[103].opens == 1 && hd2Counts[103].transfers == 7 && hd2Counts[101].closes == 2 &&
          xpc_dictionary_get_uint64(hd2_status(), "controlOnlySelectedRegistryID") == 103,
          "hd2 7: returning location wins with its new registry ID");
}

static void hd2_old_token_refused_nothing_sent(void)
{
    hd2_bus(2);
    hd2_tick();
    uint64_t stale = gControl.token;
    hd2_switch(102);
    unsigned before = hd2Counts[102].transfers;
    CHECK(control_property_fixture(0x23, true, true, true, stale, 1) == -1,
          "hd2 8: stale level read refused");
    CHECK(control_property_fixture(0x23, false, true, true, stale, 1) == -1,
          "hd2 8: stale level write refused");
    CHECK(control_property_fixture(0x30, true, true, true, stale, 64) == -1,
          "hd2 8: stale meter read refused");
    CHECK(before == 7 && hd2Counts[102].transfers == before && hd2Counts[101].transfers == 7,
          "hd2 8: stale read, write and meters send no transfers");
}

static void hd2_open_failure_then_pick_other(void)
{
    hd2_bus(2);
    hd2_tick();
    scriptedOpenUnavailable = true;
    hd2_switch(102);
    CHECK(!gControl.token && hd2Counts[102].opens == 1 && !hd2Counts[102].transfers,
          "hd2 9: failed open sends nothing");
    scriptedOpenUnavailable = false;
    hd2_switch(101);
    CHECK(gControl.token && hd2Counts[101].opens == 2 && hd2Counts[102].opens == 1,
          "hd2 9: pick away from failed open without waiting for a tick");
}

static void hd2_first_read_unanswered_then_pick_other(void)
{
    hd2_bus(2);
    hd2_tick();
    hd2ReadEnded = false;
    hd2Reading = dispatch_semaphore_create(0);
    hd2Release = dispatch_semaphore_create(0);
    CHECK(hd2_pick(102) == 0, "hd2 10: pick the slow unit");
    CHECK(!dispatch_semaphore_wait(hd2Reading, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
          "hd2 10: the first read started");
    CHECK(hd2_pick(101) == 0 && !hd2ReadEnded, "hd2 10: second receipt arrives before blocked read ends");
    dispatch_semaphore_signal(hd2Release);
    hd2_drain();
    CHECK(hd2ReadEnded && hd2Counts[102].transfers == 1 && hd2Counts[102].closes == 1 &&
          hd2Counts[101].opens == 2 && gControl.token, "hd2 10: unanswered unit closes and the other reopens");
    dispatch_release(hd2Reading);
    dispatch_release(hd2Release);
    hd2Reading = hd2Release = NULL;
}

static void hd2_latest_pick_wins(void)
{
    hd2_bus(2);
    hd2_tick();
    dispatch_suspend(gQueue);
    unsigned before = scriptedApogeeListings;
    CHECK(!hd2_pick(102) && !hd2_pick(101), "hd2 11: both picks received while queue occupied");
    hd2_status();
    dispatch_resume(gQueue);
    dispatch_sync(gQueue, ^{});
    CHECK(!strcmp(hd2Events, "+101 ") && scriptedApogeeListings == before + 3 &&
          xpc_dictionary_get_uint64(testVolumeState, "controlOnlySelectedRegistryID") == 101,
          "hd2 11: superseded switch does no work, including no rediscovery");
    dispatch_suspend(gQueue);
    CHECK(!hd2_pick(102), "hd2 11: next choice accepted");
    hd2_status();
    scriptedApogeeCount = 1;
    dispatch_resume(gQueue);
    dispatch_sync(gQueue, ^{});
    CHECK(!strcmp(hd2Events, "+101 ") && !hd2Counts[102].transfers && scriptedApogeeListings == before + 6,
          "hd2 11: queued switch takes a fresh listing after removal");
    hd2_bus(2);
    scriptedVanishedRegistry = 102;
    unsigned matches = scriptedProductListings;
    hd2_tick();
    CHECK(!strcmp(hd2Events, "+101 ") && gControl.token && scriptedProductListings == matches + 1,
          "hd2 11: disappearance during matching waits for next tick without trying a fallback");
    scriptedVanishedRegistry = 0;
    hd2_tick();
    CHECK(hd2Counts[102].opens == 1 && gControl.token, "hd2 11: fresh tick finds choice");
}

static void hd2_audio_unit_arrives_closes_control(void)
{
    hd2_bus(1);
    hd2_tick();
    scriptedApogee[1] = (ScriptedApogeeEntry){0x10, 0x2000, 102, false};
    scriptedApogeeCount = 2;
    hd2_tick();
    CHECK(hd2Counts[101].closes == 1 && !gControl.dev && !gControl.token && !hd2Counts[102].transfers,
          "hd2 12a: USB Audio arrival closes control without an app question");
}

static void hd2_audio_leaves_opens_control(void)
{
    hd2_bus(2);
    scriptedApogee[1].pid = 0x12;
    hd2_tick();
    CHECK(!hd2Counts[101].opens, "hd2 12b: no control open while audio present");
    scriptedApogeeCount = 1;
    hd2_tick();
    CHECK(gControl.token && hd2Counts[101].opens == 1 && hd2Counts[101].transfers == 7,
          "hd2 12b: control opens when audio leaves without an app question");
}

static void hd2_jam_not_listed(void)
{
    hd2_bus(2);
    // Actual Jam descriptor (2026-12-28), then exercise the other legacy collision.
    scriptedJamDevice.registry = 102;
    scriptedJamDevice.vendor = 0x0c60;
    scriptedJamDevice.name = CFSTR("Jam");
    scriptedJamDevice.bcdDevice = 261;
    for (int pid = 0x09; pid >= 0x08; --pid) {
        scriptedApogee[1].pid = (uint16_t)pid;
        hd2_tick();
        xpc_object_t list = xpc_dictionary_get_array(hd2_status(), "controlOnlyUnits");
        CHECK(list && xpc_array_get_count(list) == 1 &&
              xpc_dictionary_get_uint64(xpc_array_get_value(list, 0), "registryID") == 101,
              "hd2 13: JAM is absent from the picker for both legacy PIDs");
        CHECK(hd2_pick(102) == -1 && !hd2Counts[102].opens, "hd2 13: JAM cannot be picked");
    }
    scriptedJamDevice.registry = 0;
}

static void hd2_mode_change_one_unit(void)
{
    hd2_bus(1);
    hd2_tick();
    uint64_t token = gControl.token;
    hd2_switch(101);
    scriptedApogee[0] = (ScriptedApogeeEntry){0x08, hd2A.location, 103, false};
    hd2_tick();
    xpc_object_t reply = hd2_status();
    const char *mode = xpc_dictionary_get_string(reply, "controlOnlyMode");
    CHECK(mode && !strcmp(mode, "standalone") && gControl.token && token != gControl.token &&
          !strcmp(hd2Events, "+101 -101 +103 ") && xpc_dictionary_get_uint64(reply, "controlOnlySelectedRegistryID") == 103,
          "hd2 14: same location changes HD to Standalone with a fresh token");
}

static void hd2_listing_failure_keeps_unit(void)
{
    hd2_bus(1);
    hd2_tick();
    uint64_t token = gControl.token;
    keptLength = 0;
    for (unsigned episode = 1; episode <= 2; ++episode) {
        scriptedListingFails = true;
        hd2_tick();
        hd2_tick();
        xpc_object_t list = xpc_dictionary_get_array(hd2_status(), "controlOnlyUnits");
        CHECK(list && xpc_array_get_count(list) == 1 && token && token == gControl.token &&
              !strcmp(hd2Events, "+101 "), "hd2 15: enumeration failure keeps open handle, token and list");
        CHECK(occurrences(keptLog, "registry could not be read") == episode,
              "hd2 15: registry failure logged once per episode");
        scriptedListingFails = false;
        hd2_tick();
        for (unsigned i = 1; i < 6; ++i)
            scriptedApogee[i] = (ScriptedApogeeEntry){0x0e, 0x2000 + i, 101 + i, false};
        scriptedApogeeCount = 6;
        hd2_tick();
        hd2_status();
        hd2_tick();
        CHECK(occurrences(keptLog, "list limited to 4") == episode, "hd2 15: list limit logged once per episode");
        scriptedApogeeCount = 1;
        hd2_tick();
    }
}

static void hd2_listing_failure_keeps_choice(void)
{
    // A was the last successfully enumerated unit. B arrives after that tick,
    // then the choice is accepted while the reconcile queue is held. The next
    // helperVersion reply must expose the stale one-unit snapshot explicitly
    // instead of authorizing the app to bind it as a fresh result.
    hd2_bus(1);
    hd2_tick();
    scriptedApogee[1] = hd2B;
    scriptedApogeeCount = 2;
    dispatch_suspend(gQueue);
    CHECK(hd2_pick(102) == 0, "hd2 17: choice accepted while the new unit is queued");
    scriptedListingFails = true;
    xpc_object_t reply = hd2_status();
    xpc_object_t list = xpc_dictionary_get_array(reply, "controlOnlyUnits");
    CHECK(list && xpc_array_get_count(list) == 1 &&
          xpc_dictionary_get_uint64(reply, "controlOnlyCurrentRegistryID") == 101 &&
          !xpc_dictionary_get_value(reply, "controlOnlySelectedRegistryID") &&
          xpc_dictionary_get_bool(reply, "controlOnlyListingFailed"),
          "hd2 17: failed listing marks the stale snapshot and omits the absent choice");
    dispatch_resume(gQueue);
    hd2_drain();
    scriptedListingFails = false;
    hd2_tick();
    reply = hd2_status();
    CHECK(xpc_dictionary_get_uint64(reply, "controlOnlyCurrentRegistryID") == 102 &&
          xpc_dictionary_get_uint64(reply, "controlOnlySelectedRegistryID") == 102,
          "hd2 17: fresh listing opens the accepted unit after the stale reply");
    pthread_mutex_lock(&gControlStatusLock);
    gControlChoice = (ControlOnlyUnit){0};
    pthread_mutex_unlock(&gControlStatusLock);
    scriptedListingFails = true;
    reply = hd2_status();
    CHECK(!xpc_dictionary_get_value(reply, "controlOnlySelectedRegistryID") &&
          xpc_dictionary_get_bool(reply, "controlOnlyListingFailed"),
          "hd2 17: failed listing without a choice still omits the selected field");
    scriptedListingFails = false;
}

static void hd2_check_status(uint64_t current, uint64_t selected, const char *message)
{
    xpc_object_t reply = hd2_status();
    xpc_object_t list = xpc_dictionary_get_array(reply, "controlOnlyUnits");
    bool ok = list && xpc_array_get_count(list) == 2 &&
        xpc_dictionary_get_uint64(reply, "controlOnlyCurrentRegistryID") == current &&
        !!xpc_dictionary_get_uint64(reply, "controlOnlyToken") == !!current &&
        xpc_dictionary_get_uint64(reply, "controlOnlySelectedRegistryID") == selected &&
        !!xpc_dictionary_get_value(reply, "controlOnlySelectedRegistryID") == !!selected;
    for (unsigned i = 0; ok && i < 2; ++i) {
        xpc_object_t unit = xpc_array_get_value(list, i);
        ok = xpc_dictionary_get_uint64(unit, "registryID") == 101 + i &&
             xpc_dictionary_get_uint64(unit, "locationID") == scriptedApogee[i].location &&
             xpc_dictionary_get_uint64(unit, "productID") == scriptedApogee[i].pid &&
             xpc_dictionary_get_bool(unit, "current") == (current == 101 + i);
    }
    CHECK(ok, message);
}

static void hd2_status_reply(void)
{
    hd2_bus(2);
    hd2_tick();
    hd2_check_status(101, 0, "hd2 16: list and current before a choice");
    dispatch_suspend(gQueue);
    CHECK(!hd2_pick(102), "hd2 16: pick accepted");
    hd2_check_status(101, 102, "hd2 16: new choice visible before old unit closes");
    scriptedOpenUnavailable = true;
    dispatch_resume(gQueue);
    dispatch_sync(gQueue, ^{});
    hd2_check_status(0, 102, "hd2 16: attempted unit is selected but not current");
    scriptedOpenUnavailable = false;
    hd2_tick();
    hd2_check_status(102, 102, "hd2 16: current and selected after attachment");
}

static void arm_hold(unsigned id, int op)
{
    FixtureDevice *d = &devices[id];
    d->entered = dispatch_semaphore_create(0);
    d->resume = dispatch_semaphore_create(0);
    d->hold = op;
}

static void await_hold(unsigned id)
{
    assert(!dispatch_semaphore_wait(devices[id].entered, fixture_deadline()));
}

static void finish_hold(unsigned id)
{
    dispatch_release(devices[id].entered);
    dispatch_release(devices[id].resume);
    devices[id].entered = devices[id].resume = NULL;
}

/* Also compiled against 1.0.9. The power/termination event arrives during
   the first GET but must run after it, just like any other gQueue work. */
static void serial_first_read(bool sleep)
{
    hd2_bus(1);
    unsigned acks = sleepAcks, exits = helperExits;
    arm_hold(101, 0xa1);
    dispatch_async(gQueue, ^{ first_usb_pass(); });
    await_hold(101);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(gQueue, ^{
        CHECK(gControl.token && hd2Counts[101].transfers == 7, "first read and metadata precede power/stop");
        if (sleep) power_callback(NULL, 0, kIOMessageSystemWillSleep, NULL);
        else stop_helper("fixture");
        dispatch_semaphore_signal(done);
    });
    CHECK(dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0, "singleton event waits on gQueue");
    dispatch_semaphore_signal(devices[101].resume);
    assert(!dispatch_semaphore_wait(done, fixture_deadline()));
    CHECK(sleepAcks == acks + sleep && helperExits == exits + !sleep && gControl.token &&
          !hd2Counts[101].closes && !devices[101].owner, "original sleep acknowledgement or exit with handle intact");
    if (sleep) dispatch_sync(gQueue, ^{ power_callback(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); });
    helperExits = exits;  /* this simulated termination belongs only to this case */
    dispatch_release(done);
    finish_hold(101);
}

static void serial_schedule(void)
{
    dispatch_sync(gQueue, ^{
        scriptedUSBMissing = true;
        first_usb_pass();
        captureReconcile = true;
        start_reconcile_timer();
        captureReconcile = false;
        assert(scheduledReconcile && scheduledTimer == gReconcileTimer);
        scriptedUSBMissing = false;
        hd2_bus(1);
        scriptedNowNs += 5 * NSEC_PER_SEC;
        scheduledReconcile();
        scriptedNowNs += 2 * NSEC_PER_SEC;
        scheduledReconcile();
        CHECK(gControl.token && hd2Counts[101].transfers == 7 && !devices[101].owner &&
              devices[101].opened == 505 * NSEC_PER_SEC, "first scheduled pass opens synchronously, next is idle");
        dispatch_source_cancel(gReconcileTimer);
        dispatch_release(gReconcileTimer);
        scheduledTimer = gReconcileTimer = NULL;
        Block_release(scheduledReconcile);
        scheduledReconcile = NULL;
    });
}

static void serial_sleep(void) { serial_first_read(true); }
static void serial_stop(void) { serial_first_read(false); }

/* Only the test thread waits. These fences also cover close acknowledgements
   and the fresh listing they may schedule. Never fence the blocked side. */
static void fixture_fence(dispatch_queue_t queue, const char *why)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(queue, ^{ dispatch_semaphore_signal(done); });
    if (dispatch_semaphore_wait(done, fixture_deadline())) {
        fprintf(stderr, "FAIL: %s did not progress within 2 s\n", why);
        abort();
    }
    dispatch_release(done);
}

static ControlOnlySession *fixture_slot(unsigned id)
{
    return gControl.registryID == id ? &gControl : gSecond.registryID == id ? &gSecond : NULL;
}

static void fence_unit(unsigned id)
{
    __block dispatch_queue_t queue = NULL;
    dispatch_async(gQueue, ^{
        ControlOnlySession *s = fixture_slot(id);
        queue = s && s->worker ? s->worker : gQueue;
        dispatch_retain(queue);
    });
    fixture_fence(gQueue, "gQueue");
    fixture_fence(queue, "independent USB queue");
    dispatch_release(queue);
}

static void fence_all(void)
{
    for (int pass = 0; pass < 2; ++pass) {
        dispatch_queue_t storage[2], *owners = storage;
        dispatch_async(gQueue, ^{
            for (int i = 0; i < 2; ++i) {
                owners[i] = controlSlots[i]->worker;
                if (owners[i]) dispatch_retain(owners[i]);
            }
        });
        fixture_fence(gQueue, "gQueue");
        for (int i = 0; i < 2; ++i) if (owners[i]) {
            fixture_fence(owners[i], "worker");
            dispatch_release(owners[i]);
        }
    }
    fixture_fence(gQueue, "close acknowledgement");
}

static xpc_object_t pair_message(uint64_t a, uint64_t b)
{
    xpc_object_t message = test_restore_command("openControlOnlyPair");
    xpc_object_t ids = xpc_array_create(NULL, 0);
    xpc_array_set_uint64(ids, XPC_ARRAY_APPEND, a);
    xpc_array_set_uint64(ids, XPC_ARRAY_APPEND, b);
    xpc_dictionary_set_value(message, "registryIDs", ids);
    xpc_release(ids);
    return message;
}

static void ask_pair(void)
{
    CHECK(!send_pair_message(pair_message(scriptedApogee[0].registry, scriptedApogee[1].registry)),
          "signed opt-in for the exact two units");
    hd2_status(); /* receipt precedes submission, cross the same peer */
    fixture_fence(gQueue, "pair reconciliation");
}

static void pair_pass(void)
{
    dispatch_async(gQueue, ^{ reconcile_audio_binding(); });
    fixture_fence(gQueue, "discovery");
}

static uint64_t fixture_token(unsigned id)
{
    pthread_mutex_lock(&gControlStatusLock);
    ControlOnlySession *s = fixture_slot(id);
    uint64_t token = s ? s->token : 0;
    pthread_mutex_unlock(&gControlStatusLock);
    return token;
}

/* Real ad-hoc signed fixture peers. Separate replies let a second client
   exercise the other unit even while the first one is stalled. */
typedef struct { dispatch_semaphore_t done; xpc_object_t reply; } PendingReply;

static void fixture_send(PendingReply *p, xpc_connection_t client, xpc_object_t msg)
{
    p->done = dispatch_semaphore_create(0);
    xpc_dictionary_set_value(msg, "testReply", NULL);
    send_fixture_message(client, msg, NULL, ^(xpc_object_t r) {
        p->reply = xpc_retain(r);
        dispatch_semaphore_signal(p->done);
    });
    xpc_release(msg);
}

static xpc_object_t fixture_reply(PendingReply *p)
{
    assert(!dispatch_semaphore_wait(p->done, fixture_deadline()));
    assert(xpc_get_type(p->reply) == XPC_TYPE_DICTIONARY);
    dispatch_release(p->done);
    return p->reply;
}

static xpc_object_t fixture_request(uint64_t token, uint8_t op, unsigned index, int byte)
{
    xpc_object_t m = test_restore_command(byte < 0 ? "getProperty" : "setProperty");
    xpc_dictionary_set_bool(m, "controlOnly", true);
    pthread_mutex_lock(&gControlStatusLock);
    uint64_t id = token && token == gSecond.token ? gSecond.registryID : gControl.registryID;
    pthread_mutex_unlock(&gControlStatusLock);
    xpc_dictionary_set_uint64(m, "registryID", id);
    xpc_dictionary_set_uint64(m, "sessionToken", token);
    xpc_dictionary_set_uint64(m, "bRequest", op);
    xpc_dictionary_set_uint64(m, "wValue", 0);
    xpc_dictionary_set_uint64(m, "wIndex", index);
    if (byte < 0) xpc_dictionary_set_uint64(m, "dataLength", op == 0x30 ? 64 : op == 0x28 ? 12 : 1);
    else xpc_dictionary_set_data(m, "data", &(uint8_t){byte}, 1);
    return m;
}

static int fixture_result(PendingReply *p, int meter)
{
    xpc_object_t r = fixture_reply(p);
    assert(xpc_dictionary_get_value(r, "status"));
    int status = (int)xpc_dictionary_get_int64(r, "status");
    if (meter >= 0) {
        size_t n = 0;
        const uint8_t *data = xpc_dictionary_get_data(r, "data", &n);
        CHECK(!status && n == 64 && data && data[0] == meter, "meter bytes came from the requested endpoint");
    } else if (status) CHECK(!xpc_dictionary_get_value(r, "data"), "failed or retired read publishes no bytes");
    xpc_release(r);
    return status;
}

static int fixture_command(xpc_object_t m, int meter)
{
    PendingReply p;
    fixture_send(&p, secondAppClient, m);
    return fixture_result(&p, meter);
}

static void prove_progress(unsigned id)
{
    PendingReply p;
    fixture_send(&p, secondAppClient, test_restore_command("helperVersion"));
    xpc_object_t r = fixture_reply(&p);
    CHECK(xpc_dictionary_get_uint64(r, "helperVersion") == 18 &&
          xpc_array_get_count(xpc_dictionary_get_array(r, "controlOnlyUnits")) == 2,
          "v17 status available during a hold");
    xpc_release(r);
    fence_unit(id);
    uint64_t token = fixture_token(id);
    assert(token);
    FixtureDevice *d = &devices[id];
    unsigned before = d->unit.transfers;
    CHECK(!fixture_command(fixture_request(token, 0x23, 0, id - 80), -1), "other unit edits while peer held");
    CHECK(!fixture_command(fixture_request(token, 0x30, 1, -1), id), "other unit meters while peer held");
    CHECK(d->unit.transfers == before + 2 && d->unit.hpLevel[0] == id - 80 &&
          d->unit.trace[before].request == 0x23 && d->unit.trace[before + 1].request == 0x30,
          "only that handle received the edit and the single meter sample");
}

static void begin_pair(void)
{
    scriptedNowNs = 500 * NSEC_PER_SEC;
    hd2_bus(2);
    scriptedApogee[1].pid = hd2A.pid;
    gPairActive = false;
    gPairPeers = 0;
    gPairConfirmed = false;
    gKeepSurvivor = false;
    gControlChoiceGeneration = 0;
    gControlChoice = (ControlOnlyUnit){0};
    keptLog[0] = 0;
    keptLength = 0;
    hd2Events[0] = 0;
    memset(hd2Counts, 0, sizeof hd2Counts);
    for (unsigned id = 101; id <= 107; ++id) {
        FixtureDevice *d = &devices[id];
        memset(d, 0, sizeof *d);
        d->unit.unit = id;
        d->unit.cards[0] = id == 101 ? 3 : 6;
        d->unit.cards[1] = id == 101 ? 1 : 0;
        d->unit.meter = id;
        d->unit.headphones = id;
    }
}

static void end_pair(void)
{
    dispatch_async(gQueue, ^{
        scriptedApogeeCount = 0;
        scriptedVanishedRegistry = 0;
        reconcile_control_only_usb(&gControl, false);
    });
    fence_all();
    CHECK(!control_reserved() && !gControl.worker && !gSecond.worker && !gUSBDev &&
          !scriptedEntriesOpen && !scriptedIteratorsOpen, "drained both slots and every retained service");
    for (unsigned id = 101; id <= 107; ++id) {
        CHECK(!devices[id].live && devices[id].successful == hd2Counts[id].closes &&
              devices[id].releases == hd2Counts[id].opens, "one close per successful open and release per interface");
    }
}

static void test_independence(void)
{
    const int holds[] = {0, 0xa1, 0xc0, 0x23, 0x28, 0x30};
    for (unsigned stalled = 101; stalled <= 102; ++stalled)
    for (unsigned later = 0; later < 2; ++later)
    for (unsigned i = 0; i < sizeof holds / sizeof *holds; ++i) {
        begin_pair();
        unsigned freeID = 203 - stalled;
        if (later) scriptedVanishedRegistry = freeID;
        int op = holds[i];
        PendingReply pending;
        if (i < 3) {
            arm_hold(stalled, op);
            ask_pair();
        } else {
            ask_pair();
            fence_all();
            scriptedNowNs += 30 * NSEC_PER_SEC;
            arm_hold(stalled, op);
            fixture_send(&pending, pairClient, fixture_request(fixture_token(stalled), op, op == 0x28, -1));
        }
        await_hold(stalled);
        if (later) {
            fixture_fence(gQueue, "initial exact matches");
            CHECK(!hd2Counts[freeID].opens, "second service missing from initial exact match");
            scriptedApogee[freeID-101].pid = 0;
            pair_pass();
            CHECK(gControlUnitCount == 1, "only the stalled worker remains");
            scriptedApogee[freeID-101].pid = 0x0f;
            scriptedVanishedRegistry = 0;
            ask_pair();
        }
        for (int tick = 0; tick < 3; ++tick) pair_pass();
        CHECK(control_reserved() && !gUSBDev, "audio excluded through open and transfer");
        prove_progress(freeID);
        CHECK(devices[stalled].owner && devices[freeID].owner &&
              devices[stalled].owner != devices[freeID].owner, "different worker per handle");
        PendingReply queued;
        const bool readyHold = i >= 3;
        if (readyHold) {
            fixture_send(&queued, secondAppClient, fixture_request(fixture_token(stalled), 0x23, 0, 45));
            CHECK(dispatch_semaphore_wait(queued.done, DISPATCH_TIME_NOW) != 0,
                  "an edit waits behind the held operation");
        }
        dispatch_semaphore_signal(devices[stalled].resume);
        if (i >= 3) CHECK(!fixture_result(&pending, op == 0x30 ? (int)stalled : -1), "held command completes");
        if (readyHold) CHECK(!fixture_result(&queued, -1), "the queued edit runs after the held operation");
        fence_all();
        finish_hold(stalled);
        CHECK(fixture_token(101) && fixture_token(102) && fixture_token(101) != fixture_token(102) &&
              devices[stalled].unit.hpLevelWrites == (readyHold ? 1u : 0u) && hd2Counts[stalled].opens == 1,
              "queued edit, duplicate open and token collision checks pass");
        if (op == 0x28) {
            RestoreEndpoint *u = &devices[stalled].unit;
            bool primer = false;
            for (unsigned t = 1; t < u->transfers; ++t)
                if (u->trace[t - 1].request == 0xa0 && u->trace[t].request == 0x28) primer = true;
            CHECK(primer,
                  "panel event has a local firmware primer");
        }
        end_pair();
    }
}

static void test_control_request_queue(void)
{
    begin_pair();
    ask_pair();
    fence_all();
    scriptedNowNs += 30 * NSEC_PER_SEC;
    const uint64_t token = fixture_token(101);
    arm_hold(101, 0x30);
    PendingReply held;
    fixture_send(&held, pairClient, fixture_request(token, 0x30, 0, -1));
    await_hold(101);
    PendingReply ordered[4];
    fixture_send(&ordered[0], secondAppClient, fixture_request(token, 0x23, 0, 41));
    fixture_send(&ordered[1], secondAppClient, fixture_request(token, 0x23, 0, 42));
    fixture_send(&ordered[2], secondAppClient, fixture_request(token, 0x23, 0, 43));
    fixture_send(&ordered[3], secondAppClient, fixture_request(token, 0x30, 0, -1));
    for (unsigned i = 0; i < 4; ++i)
        CHECK(dispatch_semaphore_wait(ordered[i].done, DISPATCH_TIME_NOW) != 0,
              "several requests wait in order behind a meter read");
    const unsigned before = devices[101].unit.transfers;
    dispatch_semaphore_signal(devices[101].resume);
    CHECK(!fixture_result(&held, 101), "the held meter read completes");
    for (unsigned i = 0; i < 4; ++i) CHECK(!fixture_result(&ordered[i], -1), "queued request completes");
    fence_all();
    CHECK(devices[101].unit.transfers == before + 5 &&
          devices[101].unit.trace[before].request == 0x30 && devices[101].unit.trace[before].read &&
          devices[101].unit.trace[before + 1].request == 0x23 && !devices[101].unit.trace[before + 1].read &&
          devices[101].unit.trace[before + 2].request == 0x23 && !devices[101].unit.trace[before + 2].read &&
          devices[101].unit.trace[before + 3].request == 0x23 && !devices[101].unit.trace[before + 3].read &&
          devices[101].unit.trace[before + 4].request == 0x30 && devices[101].unit.trace[before + 4].read,
          "queued edits and settings read reach only that unit in order");

    arm_hold(101, 0x30);
    PendingReply heldAgain;
    fixture_send(&heldAgain, pairClient, fixture_request(token, 0x30, 0, -1));
    await_hold(101);
    PendingReply full[CONTROL_WAITING_LIMIT];
    for (unsigned i = 0; i < CONTROL_WAITING_LIMIT - 1; ++i)
        fixture_send(&full[i], secondAppClient, fixture_request(token, 0x23, 0, i % 64));
    PendingReply refused;
    fixture_send(&refused, secondAppClient, fixture_request(token, 0x23, 0, 63));
    CHECK(fixture_result(&refused, -1) != 0, "the fixed waiting bound refuses the next request");
    dispatch_semaphore_signal(devices[101].resume);
    CHECK(!fixture_result(&heldAgain, 101), "the bound test held read completes");
    for (unsigned i = 0; i < CONTROL_WAITING_LIMIT - 1; ++i)
        CHECK(!fixture_result(&full[i], -1), "requests below the bound complete");
    fence_all();
    end_pair();
}

static void test_retire_during_boot(void)
{
    const int holds[] = {0, 0xa1, 0xc0};
    for (unsigned i = 0; i < 3; ++i) {
        begin_pair();
        arm_hold(101, holds[i]);
        ask_pair();
        await_hold(101);
        uint64_t old = fixture_token(101);
        fence_unit(102);
        uint64_t b = fixture_token(102);
        unsigned submitted = hd2Counts[101].transfers;
        scriptedApogee[0].registry = 103;
        pair_pass();
        CHECK(!fixture_token(101) && !hd2Counts[101].closes && !hd2Counts[103].opens,
              "replacement cannot reuse the held boot slot");
        prove_progress(102);
        ask_pair();
        PendingReply queued[3];
        for (unsigned q = 0; q < 3; ++q)
            fixture_send(&queued[q], secondAppClient, fixture_request(old, 0x23, 0, 20 + q));
        dispatch_semaphore_signal(devices[101].resume);
        fence_all();
        finish_hold(101);
        CHECK(!fixture_token(101) && fixture_token(103) && fixture_token(102) == b &&
              hd2Counts[101].closes == 1 && hd2Counts[101].transfers == submitted &&
              hd2Counts[103].transfers == 7 && fixture_slot(103)->identity == 103,
              "late open, slot or identity cannot publish or send another packet");
        for (unsigned q = 0; q < 3; ++q)
            CHECK(fixture_result(&queued[q], -1) != 0, "retirement discards every admitted request");
        end_pair();
    }
}

static void test_pair_binding(void)
{
    begin_pair();
    scriptedApogee[0].noLocation = scriptedApogee[1].noLocation = true;
    scriptedApogee[2] = scriptedApogee[0];
    scriptedApogeeCount = 3;
    ask_pair();
    fence_all();
    uint64_t a = fixture_token(101), b = fixture_token(102);
    CHECK(a && b && a != b && gControl.identity == 101 && gSecond.identity == 102 &&
          gControlUnitCount == 2, "unknown locations remain distinct, duplicate registry is ignored");
    scriptedApogee[0] = scriptedApogee[1];
    scriptedApogee[1] = scriptedApogee[2];
    pair_pass();
    fence_all();
    scriptedListingFails = true;
    pair_pass();
    fence_all();
    scriptedListingFails = false;
    scriptedVanishedRegistry = 101;
    pair_pass();
    fence_all();
    scriptedVanishedRegistry = 0;
    scriptedAudioDevice = 249;
    g_transport_query = mock_transport_query;
    mock_transport = kAudioDeviceTransportTypePCI;
    devices_changed_callback(0, 0, NULL, NULL);
    fence_all();
    CHECK(fixture_token(101) == a && fixture_token(102) == b &&
          hd2Counts[101].opens == 1 && hd2Counts[102].opens == 1 && !gOutputUnit && !gUSBDev,
          "reorder, stale listing, missing service and PCI arrival preserve the pair");
    g_transport_query = query_device_transport;
    scriptedAudioDevice = kAudioObjectUnknown;
    for (unsigned slot = 0; slot < 2; ++slot) {
        CHECK(!fixture_command(fixture_request(a, 0xa1, slot, -1), -1) &&
              !fixture_command(fixture_request(b, 0xa1, slot, -1), -1), "each slot verified on its own endpoint");
    }
    unsigned before = devices[102].unit.transfers;
    CHECK(!fixture_command(fixture_request(a, 0xc3, 1, 20), -1) &&
          fixture_command(fixture_request(b, 0xc3, 1, 20), -1) && devices[102].unit.transfers == before,
          "only the preamp unit allows a gain edit");
    CHECK(!fixture_command(fixture_request(a, 0x54, 0, -1), -1), "verified headphone read");
    xpc_object_t edit = fixture_request(b, 0x54, 0, -1);
    xpc_dictionary_set_bool(edit, "headphoneEdit", true);
    CHECK(fixture_command(edit, -1) && devices[102].unit.transfers == before, "verification cannot authorize the peer");
    CHECK(!fixture_command(fixture_request(b, 0x23, 0, 101 % 64), -1), "peer write independent of edit history");
    edit = fixture_request(a, 0x54, 0, -1);
    xpc_dictionary_set_bool(edit, "headphoneEdit", true);
    CHECK(!fixture_command(edit, -1), "verified edit history survives other unit's write");
    end_pair();
}

static void test_pair_retry(void)
{
    begin_pair();
    devices[101].failOpen = true;
    devices[102].noMetadata = true;
    ask_pair();
    fence_all();
    uint64_t b = fixture_token(102);
    xpc_object_t status = hd2_status();
    xpc_object_t retry = xpc_array_get_value(xpc_dictionary_get_array(status, "controlOnlyUnits"), 0);
    CHECK(!strcmp(xpc_dictionary_get_string(retry, "state"), "retry") &&
          !xpc_dictionary_get_uint64(retry, "sessionToken"), "retry state has no token");
    CHECK(!fixture_token(101) && b && !hd2Counts[101].transfers && !gSecond.identity &&
          !gSecond.firmware[0] && control_reserved(), "open failure sends nothing, peer awaits metadata only");
    devices[101].failOpen = false;
    devices[101].silent = true;
    devices[102].noMetadata = false;
    unsigned metadata = hd2Counts[102].transfers;
    scriptedNowNs += 2 * NSEC_PER_SEC - 1;
    dispatch_async(gQueue, ^{ reconcile_control_only_usb(&gControl, false); });
    fence_all();
    CHECK(hd2Counts[101].opens == 1 && hd2Counts[102].transfers == metadata, "early event cannot retry");
    ++scriptedNowNs;
    const unsigned seconds[] = {2, 4, 8, 15, 15};
    for (unsigned i = 0; i < 5; ++i) {
        pair_pass();
        fence_all();
        CHECK(gControl.retrySeconds == seconds[i] && hd2Counts[101].transfers == i+1 &&
              hd2Counts[101].closes == i+1 && fixture_token(102) == b && gSecond.identity == 102 &&
              *gSecond.firmware && hd2Counts[102].opens == 1, "independent retries, metadata and close");
        prove_progress(102);
        scriptedNowNs += seconds[i] * NSEC_PER_SEC - 1;
        pair_pass();
        fence_all();
        CHECK(hd2Counts[101].transfers == i+1, "patient retry never early");
        ++scriptedNowNs;
    }
    CHECK(strstr(keptLog, "Symphony 1 · HD · PID 0x0F") && strstr(keptLog, "PID 0x0F: first read failed"),
          "pair retry log names its slot");
    devices[101].silent = false;
    pair_pass();
    fence_all();
    prove_progress(101);  /* still patient */
    prove_progress(102);  /* already settled */
    end_pair();
}

static void test_pair_failed_requests(void)
{
    begin_pair();
    ask_pair();
    fence_all();
    const uint64_t token = fixture_token(101);
    ControlOnlySession *session = fixture_slot(101);
    watchedOwner = session->worker;
    CHECK(!fixture_command(fixture_request(token, 0xa1, 0, -1), -1) && !watchedOwner,
          "observed the first card request enqueue on its worker");
    CHECK(!fixture_command(fixture_request(token, 0xa1, 1, -1), -1) &&
          session->cards[0] == 3 && session->cards[1] == 1, "verify both cards before failure");
    const uint8_t card0 = session->cards[0], card1 = session->cards[1];
    IOUSBDeviceInterface245 **handle = session->dev;
    unsigned transfers = devices[101].unit.transfers;

    devices[101].silent = true;
    CHECK(fixture_command(fixture_request(token, 0xa1, 0, -1), -1) != 0,
          "a stalled register read fails by itself");
    devices[101].silent = false;
    CHECK(fixture_token(101) == token && session->dev == handle && session->cards[0] == UINT8_MAX &&
          session->cards[1] == card1 && hd2Counts[101].transfers == transfers + 1,
          "a stalled card read invalidates only slot zero without refresh traffic");
    CHECK(!fixture_command(fixture_request(token, 0x30, 0, -1), 101),
          "the next request works after a stalled read");

    CHECK(!fixture_command(fixture_request(token, 0xa1, 0, -1), -1) && session->cards[0] == card0,
          "reverify slot zero before timing out slot one");
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        return (r->bmRequestType & 0x80) ? EndTimeout : EndNormal;
    };
    transfers = devices[101].unit.transfers;
    CHECK(fixture_command(fixture_request(token, 0xa1, 1, -1), -1) != 0,
          "a timed-out register read fails by itself");
    endpointFault = NULL;
    CHECK(fixture_token(101) == token && session->dev == handle && session->cards[0] == card0 &&
          session->cards[1] == UINT8_MAX && devices[101].unit.transfers == transfers + 1,
          "a timed-out card read invalidates only slot one without refresh traffic");
    CHECK(!fixture_command(fixture_request(token, 0xa1, 1, -1), -1) && session->cards[1] == card1,
          "reverify slot one before the failed write");
    CHECK(!fixture_command(fixture_request(token, 0x30, 0, -1), 101),
          "the next request works after a timed-out read");

    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        return (r->bmRequestType & 0x80) ? EndNormal : EndShort;
    };
    transfers = devices[101].unit.transfers;
    CHECK(fixture_command(fixture_request(token, 0x23, 0, 44), -1) != 0,
          "a failed write fails by itself");
    endpointFault = NULL;
    CHECK(fixture_token(101) == token && session->dev == handle && session->cards[0] == card0 &&
          session->cards[1] == card1 && devices[101].unit.transfers == transfers + 1,
          "a failed write keeps the token, cards and handle without refresh traffic");
    CHECK(!fixture_command(fixture_request(token, 0x30, 0, -1), 101),
          "the next request works after a failed write");
    end_pair();
}

static void test_pair_retirement(void)
{
    enum { Loss, Replug, Mode, Sleep, Audio, Stop };
    for (int event = Loss; event <= Stop; ++event) {
        begin_pair();
        ask_pair();
        fence_all();
        uint64_t old = fixture_token(101), other = fixture_token(102);
        unsigned acks = sleepAcks, exits = helperExits;
        CHECK(!fixture_command(fixture_request(old, 0x54, 0, -1), -1), "prime the old attachment");
        ControlOnlySession *original = fixture_slot(101);
        PendingReply pending;
        arm_hold(101, 0x23);
        fixture_send(&pending, pairClient, fixture_request(old, 0x23, 0, -1));
        await_hold(101);
        unsigned inFlight = hd2Counts[101].transfers;
        dispatch_async(gQueue, ^{
            switch (event) {
            case Sleep: power_callback(NULL, 0, kIOMessageSystemWillSleep, NULL); return;
            case Stop: stop_helper("fixture"); return;
            case Audio:
                for (unsigned i = 2; i < 6; ++i)
                    scriptedApogee[i] = (ScriptedApogeeEntry){0x0f, 0x3000+i, 101+i, false};
                scriptedApogee[6] = (ScriptedApogeeEntry){0x10, 0x5000, 107, false};
                scriptedApogeeCount = 7;
                break;
            case Loss: scriptedApogee[0].pid = 0; break;
            case Replug: scriptedApogee[0].registry = 103; break;
            case Mode: scriptedApogee[0].pid = 0x0e; break;
            }
            reconcile_audio_binding();
        });
        fixture_fence(gQueue, "retirement");
        CHECK(!fixture_token(101) && control_reserved() && !hd2Counts[101].closes &&
              !gUSBDev && helperExits == exits, "withdrawal before drain and no premature audio or exit");
        CHECK(fixture_command(fixture_request(old, 0x23, 0, 10), -1), "revoked token cannot enqueue a write");
        if (event >= Sleep) {
            CHECK(!fixture_token(102) && sleepAcks == acks + (event == Sleep), "both withdrawn before completion");
            if (event == Sleep) pair_pass();
        } else {
            fence_unit(102);
            CHECK(fixture_token(102) == other && hd2Counts[102].opens == 1 &&
                  !fixture_command(fixture_request(other, 0x30, 0, -1), 102), "survivor remains responsive");
        }
        if (event == Replug || event == Mode) ask_pair();
        if (event == Audio) {
            /* The wildcard walk found audio beyond the four-unit cap.
               Make that exact service available before the delayed ack. */
            dispatch_sync(gQueue, ^{
                scriptedApogeeCount = 0;
                scriptedProductID = 0x10;
                scriptedRegistryID = 107;
                devices[107].unit.startup = 2;
                CHECK(open_usb_device() != 0 && !gUSBDev, "even direct audio open waits for both acknowledgements");
            });
        }
        dispatch_semaphore_signal(devices[101].resume);
        CHECK(fixture_result(&pending, -1) != 0, "drop late success and its data");
        fence_all();
        finish_hold(101);
        /* Loss leaves this slot vacant. Even if the outer request gate
           suppresses its reply, the late 0x23 must not overwrite history. */
        if (event == Loss)
            CHECK(!original->pid && original->lastReplyWasHP && original->lastReplyByte == 101,
                  "retired transfer must not consume the late reply");
        CHECK(hd2Counts[101].closes == 1 && hd2Counts[101].transfers == inFlight + (event == Mode ? 7 : 0),
              "one close, no echo continuation on the old handle");
        if (event == Sleep) {
            CHECK(!control_reserved() && !fixture_token(101), "no reopening during sleep");
            dispatch_async(gQueue, ^{ power_callback(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); });
            fence_all();
            CHECK(fixture_token(102) && fixture_token(102) != other, "wake relists both");
        }
        if (event == Replug || event == Mode || event == Sleep) {
            unsigned id = event == Replug ? 103 : 101;
            unsigned before = hd2Counts[id].transfers;
            xpc_object_t stale = fixture_request(old, 0x23, 0, 32);
            xpc_dictionary_set_uint64(stale, "registryID", id);
            CHECK(fixture_command(stale, -1) && hd2Counts[id].transfers == before, "pre-replug token refused");
            ControlOnlySession *s = fixture_slot(id);
            CHECK(s && fixture_token(id) && fixture_token(id) != old && s->identity == id &&
                  s->pid == (event == Mode ? 0x0e : 0x0f) && !s->hpVerified &&
                  s->cards[0] == UINT8_MAX && s->cards[1] == UINT8_MAX, "replacement resets binding and history");
        }
        if (event == Audio) {
            CHECK(!control_reserved() && hd2Counts[102].closes == 1 && !hd2Counts[103].opens &&
                  hd2Counts[107].opens == 1 && gUSBDev == &devices[107].handle && devices[107].unit.transfers > 10,
                  "only the audio endpoint is configured, after both closes");
            dispatch_sync(gQueue, ^{
                clear_owed_unlock("fixture", false);
                close_usb_device();
                scriptedProductID = 0;
            });
        }
        if (event == Stop) {
            CHECK(helperExits == exits + 1 && !control_reserved(), "bounded exit after both acknowledgements");
            dispatch_sync(gQueue, ^{ helperExits = exits; gPairStopping = false; });
        }
        end_pair();
    }
}

static void test_retry_alone(void)
{
    for (unsigned id = 101; id <= 102; id++) {
        begin_pair();
        devices[id].silent = true;
        ask_pair();
        fence_all();
        unsigned queues = workersCreated, exits = helperExits;
        scriptedApogee[0] = scriptedApogee[id-101];
        scriptedApogeeCount = 1;
        pair_pass();
        fence_all();
        CHECK(hd2Counts[id].opens == 1 && control_reserved(), "singleton retry preserves backoff and reservation");
        devices[id].silent = false;
        scriptedNowNs += 2 * NSEC_PER_SEC;
        pair_pass();
        fence_all();
        uint64_t token = fixture_token(id);
        CHECK(token && !devices[id].owner && workersCreated == queues, "failed worker retries alone on gQueue");
        dispatch_async(gQueue, ^{
            power_callback(NULL, 0, kIOMessageSystemWillSleep, NULL);
            power_callback(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
            stop_helper("fixture");
        });
        fence_all();
        CHECK(fixture_token(id) == token && helperExits == exits + 1 && hd2Counts[id].closes == 1,
              "a new synchronous open keeps singleton power and stop semantics in either slot");
        helperExits = exits;
        end_pair();
    }
}

/* A singleton keeps the 1.0.9 first-pass timing. Two listed units get one
   non-timer pass for the app's pair request, then the first timer tick opens
   the default unit when no app asks. */
static void test_pair_first_pass_grace(void)
{
    begin_pair();
    hd2_bus(1);
    dispatch_sync(gQueue, ^{ first_usb_pass(); });
    fence_all();
    CHECK(hd2Counts[101].opens == 1 && fixture_token(101),
          "one listed unit opens on the first pass without a grace delay");
    end_pair();

    begin_pair();
    dispatch_sync(gQueue, ^{ reconcile_control_only_usb(&gControl, false); });
    fence_all();
    CHECK(!hd2Counts[101].opens && !hd2Counts[102].opens,
          "two listed units wait through the first non-timer pass");
    hd2_tick();
    CHECK(hd2Counts[101].opens == 1 && !hd2Counts[102].opens,
          "the first timer tick opens one unit when the app never asks");
    end_pair();
}

static void test_mixed_owners(void)
{
    for (int fail = 0; fail <= 1; ++fail) {
        begin_pair();
        scriptedApogeeCount = 1;
        unsigned before = workersCreated;
        devices[101].silent = fail;
        arm_hold(101, 0xa1);
        dispatch_async(gQueue, ^{ first_usb_pass(); });
        await_hold(101);
        CHECK(workersCreated == before && !devices[101].owner, "listed alone boots synchronously");
        hd2_bus(2);
        CHECK(!send_pair_message(pair_message(101, 102)), "receipt while gQueue is held in the first read");
        hd2_status();
        dispatch_semaphore_signal(devices[101].resume);
        fence_all();
        devices[101].silent = false;
        scriptedNowNs += 2 * NSEC_PER_SEC;
        pair_pass();
        fence_all();
        finish_hold(101);
        CHECK(workersCreated == before + 1 + fail && !!devices[101].owner == !!fail &&
              devices[102].owner && hd2Counts[101].opens == 1u + fail, "only a new open chooses a new queue");
        prove_progress(102);
        prove_progress(101);
        end_pair();
    }
}

static xpc_object_t status_row(xpc_object_t status, unsigned id)
{
    xpc_object_t rows = xpc_dictionary_get_array(status, "controlOnlyUnits");
    for (unsigned i = 0; i < xpc_array_get_count(rows); ++i) {
        xpc_object_t row = xpc_array_get_value(rows, i);
        if (xpc_dictionary_get_uint64(row, "registryID") == id) return row;
    }
    abort();
}

static void test_pair_receipt(void)
{
    begin_pair();
    /* No control reservation. Even partial addresses must bypass the
       generic audio handler. Its mock would see every forwarded request. */
    uint64_t total = gRefusalCount;
    for (unsigned i = 0; i < 3; ++i) {
        xpc_object_t m = test_restore_command("getProperty");
        xpc_dictionary_set_uint64(m, "bRequest", 0x23);
        xpc_dictionary_set_uint64(m, "dataLength", 1);
        const char *fields[] = {"registryID", "sessionToken", "registryIDs"};
        xpc_dictionary_set_uint64(m, fields[i], 123);
        CHECK(fixture_command(m, -1) && gRefusalCount == total + i + 1,
              "partial addresses are control refusals even without a reservation");
    }
    useFixtureRequirement = false;
    CHECK(fixture_command(pair_message(101, 102), -1), "unsigned peer cannot request a pair");
    useFixtureRequirement = true;
    CHECK(fixture_command(pair_message(101, 101), -1) && fixture_command(pair_message(0, 102), -1) &&
          fixture_command(pair_message(101, 103), -1), "duplicate, zero and absent IDs refused");
    xpc_object_t bad = pair_message(101, 102);
    xpc_array_set_int64(xpc_dictionary_get_array(bad, "registryIDs"), 1, 102);
    CHECK(fixture_command(bad, -1), "IDs must be unsigned");
    bad = pair_message(101, 102);
    xpc_array_set_uint64(xpc_dictionary_get_array(bad, "registryIDs"), XPC_ARRAY_APPEND, 103);
    CHECK(fixture_command(bad, -1), "exactly two IDs required");
    scriptedListingFails = true;
    CHECK(fixture_command(pair_message(101, 102), -1), "failed walk cannot authorize");
    scriptedListingFails = false;
    scriptedApogee[2] = (ScriptedApogeeEntry){0x0f, 0x3000, 103, false};
    scriptedApogeeCount = 3;
    CHECK(fixture_command(pair_message(101, 102), -1), "three eligible units cannot authorize");
    scriptedApogee[2].pid = 0x10;
    CHECK(fixture_command(pair_message(101, 102), -1) &&
          xpc_dictionary_get_bool(hd2_status(), "controlOnlyAudioPresent"), "audio vetoes request");
    scriptedApogeeCount = 2;
    fence_all();
    CHECK(!hd2Events[0], "no refused pair request opened anything");
    xpc_endpoint_t address = xpc_endpoint_create(pairListener);
    xpc_connection_t transient = xpc_connection_create_from_endpoint(address);
    xpc_release(address);
    xpc_connection_set_event_handler(transient, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(transient);
    dispatch_suspend(gQueue);
    CHECK(!send_from_client(transient, pair_message(101, 102)), "receipt independent of blocked discovery");
    xpc_connection_cancel(transient);
    assert(!dispatch_semaphore_wait(peerGone, fixture_deadline()));
    xpc_release(transient);
    dispatch_resume(gQueue);
    fence_all();
    CHECK(!hd2Events[0], "client death before discovery invalidates pending request");
    dispatch_suspend(gQueue);
    CHECK(!send_pair_message(pair_message(102, 101)) &&
          !xpc_dictionary_get_bool(hd2_status(), "controlOnlyPairActive"), "receipt precedes fresh confirmation");
    scriptedApogee[1].registry = 103;
    dispatch_resume(gQueue);
    fence_all();
    CHECK(!xpc_dictionary_get_bool(hd2_status(), "controlOnlyPairActive") &&
          !hd2Events[0] && !gPairPeers, "in-flight change discards the receipt before any open");
    end_pair();
}

static void test_pair_wire(void)
{
    begin_pair();
    capture_log();
    ask_pair();
    fence_all();
    const uint64_t a = fixture_token(101), b = fixture_token(102);
    xpc_object_t reply = hd2_status(), row = status_row(reply, 102);
    CHECK(xpc_dictionary_get_bool(reply, "controlOnlyPairSupported") &&
          xpc_dictionary_get_bool(reply, "controlOnlyPairActive") &&
          !strcmp(xpc_dictionary_get_string(row, "state"), "ready") &&
          xpc_dictionary_get_uint64(row, "sessionToken") == b &&
          xpc_dictionary_get_uint64(row, "identity") == 102 &&
          xpc_dictionary_get_string(row, "firmware") &&
          xpc_dictionary_get_bool(row, "controlOnlyMeters") &&
          xpc_dictionary_get_uint64(row, "attachment") != xpc_dictionary_get_uint64(status_row(reply, 101), "attachment"),
          "signed status carries each live binding and its features");
    scriptedApogee[1].pid = 0x0e;
    reply = hd2_status();
    CHECK(!xpc_dictionary_get_uint64(status_row(reply, 102), "sessionToken") &&
          !xpc_dictionary_get_bool(reply, "controlOnlyPairActive"), "changed PID never advertises an old token");
    scriptedApogee[1].pid = 0x0f;
    scriptedListingFails = true;
    CHECK(!xpc_dictionary_get_uint64(status_row(hd2_status(), 101), "sessionToken"), "cached list cannot grant access");
    scriptedListingFails = false;
    for (unsigned n = 0; n < 10; ++n) {
        hd2_switch(n % 2 ? 101 : 102);
        CHECK(xpc_dictionary_get_uint64(testVolumeState, "controlOnlyToken") == (n % 2 ? a : b) &&
              xpc_dictionary_get_uint64(testVolumeState, "controlOnlyCurrentRegistryID") == (n % 2 ? 101 : 102),
              "legacy A to B to A exposes the unit's own token");
    }
    fence_all();
    CHECK(hd2Counts[101].transfers == 7 && hd2Counts[102].transfers == 7 &&
          hd2Counts[101].opens == 1 && hd2Counts[102].opens == 1 &&
          !hd2Counts[101].closes && !hd2Counts[102].closes, "ten Settings switches send nothing");
    CHECK(!control_payload_fixture(0x23, false, true, true, b, 1, 0, 0, (uint8_t[]){31}) &&
          devices[102].unit.hpLevel[0] == 31, "overlapping legacy client can reach only its own token");
    const unsigned before = hd2Counts[101].transfers + hd2Counts[102].transfers;
    sTrace = 1;
    for (unsigned i = 0; i < 11; ++i) {
        xpc_object_t m = fixture_request(b, 0x23, 0, 32);
        switch (i) {
        case 0: xpc_dictionary_set_uint64(m, "sessionToken", a); break;
        case 1: xpc_dictionary_set_value(m, "sessionToken", NULL); break;
        case 2: xpc_dictionary_set_value(m, "registryID", NULL); break;
        case 3: xpc_dictionary_set_uint64(m, "controlOnlyToken", b); break;
        case 4: xpc_dictionary_set_value(m, "controlOnly", NULL); break;
        case 5: xpc_dictionary_set_int64(m, "registryID", 102); break;
        case 6: xpc_dictionary_set_uint64(m, "registryID", 999); break;
        case 7: xpc_dictionary_set_uint64(m, "dataLength", 1); break;
        case 8: xpc_dictionary_set_uint64(m, "headphoneEdit", 1); break;
        case 9: xpc_dictionary_set_uint64(m, "registryIDs", 101); break;
        default: useFixtureRequirement = false; break;
        }
        xpc_dictionary_set_string(m, "serial", "PRIVATE-USB-0001");
        const bool admission = i < 6 || i >= 9;
        if (admission) watchedOwner = gSecond.worker;
        CHECK(fixture_command(m, -1), "partial, crossed, malformed or unsigned scoped write refused");
        CHECK(!admission || watchedOwner, "bad address or authority never reaches the worker queue");
        watchedOwner = NULL;
        useFixtureRequirement = true;
    }
    sTrace = 0;
    CHECK(before == hd2Counts[101].transfers + hd2Counts[102].transfers &&
          xpc_dictionary_get_uint64(status_row(hd2_status(), 102), "controlOnlyRefusedRequests") == 10 &&
          !gControl.refusals, "zero packets, refusals attributed by address, unknown ID unassigned");
    xpc_object_t m = fixture_request(a, 0x23, 0, -1);
    xpc_dictionary_set_data(m, "data", &(uint8_t){1}, 1);
    CHECK(fixture_command(m, -1) && before == hd2Counts[101].transfers + hd2Counts[102].transfers,
          "scoped read cannot carry a write payload");
    PendingReply held;
    arm_hold(101, 0x23);
    fixture_send(&held, secondAppClient, fixture_request(a, 0x23, 0, 35));
    await_hold(101);
    scriptedApogee[0].location = 0x3000;
    pair_pass();
    dispatch_semaphore_signal(devices[101].resume);
    CHECK(!fixture_result(&held, -1), "late write completes on its original handle");
    finish_hold(101);
    fence_all();
    CHECK(!fixture_command(fixture_request(b, 0x23, 0, 33), -1), "edit after port renumbering");
    devices[101].silent = true;
    CHECK(fixture_command(fixture_request(a, 0x23, 0, 34), -1), "failed edit on other unit");
    const char *log = captured_log();
    char token[32];
    snprintf(token, sizeof token, "%llu", b);
    CHECK(occurrences(log, "numbering changed") == 2 &&
          strstr(log, "Symphony 2 · HD · PID 0x0F · attachment") &&
          strstr(log, "Symphony 1 · HD · PID 0x0F · attachment") && !strstr(log, "identity 0x") &&
          !strstr(log, token) && !strstr(log, "PRIVATE-USB") && !strstr(log, "sessionToken"),
          "slot, mode and PID present without raw identities or message bodies");
    for (const char *line = log; *line; ) {
        size_t n = strcspn(line, "\n");
        const char *unit = strstr(line, "Control-only");
        if (unit && unit < line + n) {
            const char *tag = strstr(line, "Symphony ");
            CHECK(tag && tag < unit, "every control line tagged while two listed");
            if (strstr(unit, "WRITE") == unit + 13) {
                const char *second = strstr(unit, "bytes [1F]");
                const char *failure = strstr(unit, "bytes [22]");
                bool slot2 = (second && second < line+n) || (failure && failure < line+n);
                CHECK(tag && tag[9] == (slot2 ? '2' : '1'), "late and renumbered edits retain physical labels");
            }
        }
        line += n + (line[n] != 0);
    }
    hd2_switch(101);
    scriptedApogee[0].pid = 0x0e;
    pair_pass();
    fence_all();
    CHECK(!fixture_token(101) && fixture_token(102) == b && hd2Counts[101].opens == 1 &&
          !xpc_dictionary_get_bool(hd2_status(), "controlOnlyPairActive"),
          "selected PID change awaits authorization without replacing the survivor");
    end_pair();
}

/* The XPC invalidation event is common to cancellation and client death. */
static void test_pair_disconnect(void)
{
    begin_pair();
    ask_pair();
    ask_pair();
    fence_all();
    CHECK(!fixture_command(pair_message(102, 101), -1), "second peer subscribes");
    hd2_switch(102);
    uint64_t token = fixture_token(102);
    xpc_connection_cancel(pairClient);
    assert(!dispatch_semaphore_wait(peerGone, fixture_deadline()));
    fence_all();
    pthread_mutex_lock(&gControlStatusLock);
    unsigned peers = gPairPeers;
    pthread_mutex_unlock(&gControlStatusLock);
    CHECK(fixture_token(101) && fixture_token(102) == token && peers == 1, "one peer still interested");
    xpc_connection_cancel(secondAppClient);
    drain_fixture_peers();
    fence_all();
    CHECK(!gPairPeers && !fixture_token(101) && fixture_token(102) == token &&
          hd2Counts[101].closes == 1 && !hd2Counts[102].closes, "last disconnect keeps current only");
    end_pair();
}

/* Between a change on the bus and the helper's next pass. */
static void test_status_before_reconcile(void)
{
    begin_pair();
    ask_pair();
    fence_all();
    const uint64_t tokenB = fixture_token(102);
    CHECK(fixture_token(101) && tokenB, "both units open");
    scriptedApogee[0].pid = 0;
    xpc_object_t reply = hd2_status();
    CHECK(xpc_dictionary_get_uint64(reply, "controlOnlyToken") == tokenB &&
          xpc_dictionary_get_uint64(status_row(reply, 102), "sessionToken") == tokenB,
          "the unit that stays is the current one as soon as the other is unlisted");
    scriptedApogee[0].pid = 0x0f;
    hd2_switch(102);
    CHECK(!fixture_command(fixture_request(tokenB, 0xa1, 0, -1), -1), "card read before USB Audio");
    scriptedApogee[0].pid = 0x10;
    reply = hd2_status();
    CHECK(xpc_dictionary_get_bool(reply, "controlOnlyAudioPresent"), "USB Audio seen");
    xpc_object_t route = fixture_request(tokenB, 0x31, 0, 0);
    xpc_dictionary_set_value(route, "sessionToken", NULL);
    xpc_dictionary_set_value(route, "registryID", NULL);
    xpc_dictionary_set_uint64(route, "controlOnlyToken", tokenB);
    const uint8_t bytes[] = {224, 4};
    xpc_dictionary_set_data(route, "data", bytes, 2);
    const unsigned before = hd2Counts[102].transfers;
    const int refused = fixture_command(route, -1);
    CHECK(refused && hd2Counts[102].transfers == before, "no HD route write once a unit is in USB Audio mode");
    end_pair();
}

static void test_trace_withholds(void)
{
    static const char *const keys[] = {"sessionToken", "controlOnlyToken", "registryID", "registryIDs"};
    for (unsigned i = 0; i < 4; ++i) {
        xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
        CHECK(!trace_withheld(msg), "an ordinary message may be traced");
        xpc_dictionary_set_uint64(msg, keys[i], 7);
        CHECK(trace_withheld(msg), "a message naming a unit is not traced");
        xpc_release(msg);
    }
}

static void test_pair_workers(void)
{
    scriptedUSBEnvironment = useFixtureRequirement = controlFirmwareFixture = true;
    independentFixtures = hd2Recording = true;
    open_test_peer();
    peerGone = dispatch_semaphore_create(0);
    open_pair_client();
    test_pair_receipt();
    test_pair_wire();
    test_independence();
    test_control_request_queue();
    test_retire_during_boot();
    test_pair_binding();
    test_pair_retry();
    test_pair_failed_requests();
    test_pair_retirement();
    test_mixed_owners();
    test_pair_first_pass_grace();
    test_status_before_reconcile();
    test_trace_withholds();
    test_retry_alone();
    test_pair_disconnect();
    dispatch_release(peerGone);
    peerGone = NULL;
    xpc_connection_cancel(pairListener);
    xpc_release(pairClient);
    xpc_release(secondAppClient);
    xpc_release(pairListener);
    close_test_peer();
    independentFixtures = hd2Recording = useFixtureRequirement = controlFirmwareFixture = false;
    end_control_discovery_test();
}

static void test_hd2(void)
{
    void (*cases[])(void) = {
        hd2_one_unit_same_requests, hd2_second_arrival_does_not_switch, hd2_default_stable_across_ticks,
        hd2_pick_and_pick_back, hd2_pick_current_no_reopen, hd2_pick_refused,
        hd2_chosen_removed_other_opens_then_returns, hd2_old_token_refused_nothing_sent,
        hd2_open_failure_then_pick_other, hd2_first_read_unanswered_then_pick_other, hd2_latest_pick_wins,
        hd2_audio_unit_arrives_closes_control, hd2_audio_leaves_opens_control, hd2_jam_not_listed,
        hd2_mode_change_one_unit, hd2_listing_failure_keeps_unit, hd2_listing_failure_keeps_choice,
        hd2_status_reply, serial_schedule, serial_sleep, serial_stop
    };
    scriptedUSBEnvironment = useFixtureRequirement = controlFirmwareFixture = true;
    hd2Recording = true;
    open_test_peer();
    open_pair_client();
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; ++i) {
        scriptedNowNs = 500 * NSEC_PER_SEC;
        hd2Events[0] = hd2Requests[0] = 0;
        memset(hd2Counts, 0, sizeof hd2Counts);
        hd2Endpoint = (RestoreEndpoint){.unit = 42, .cards = {3, 7}};
        endpoint = &hd2Endpoint;
        for (unsigned id = 101; id <= 104; ++id) devices[id].unit = hd2Endpoint;
        pthread_mutex_lock(&gControlStatusLock);
        gControlChoice = (ControlOnlyUnit){0};
        pthread_mutex_unlock(&gControlStatusLock);
        cases[i]();
        scriptedApogeeCount = scriptedProductID = 0;
        hd2_tick();
        CHECK(!workersCreated, "v16 and singleton cases create no worker or asynchronous drain");
        CHECK(!scriptedEntriesOpen && !scriptedIteratorsOpen, "hd2: every registry object released");
    }
    xpc_connection_cancel(pairClient);
    xpc_connection_cancel(secondAppClient);
    xpc_connection_cancel(pairListener);
    xpc_release(pairClient);
    xpc_release(secondAppClient);
    xpc_release(pairListener);
    close_test_peer();
    hd2Recording = useFixtureRequirement = controlFirmwareFixture = false;
    pthread_mutex_lock(&gControlStatusLock);
    gControlChoice = (ControlOnlyUnit){0};
    pthread_mutex_unlock(&gControlStatusLock);
    end_control_discovery_test();
}

/* A Symphony macOS has not configured yet is not opened: the exclusive open
   would stop macOS configuring it (start with the Mac, tester 2026-12-19). */
static void test_unconfigured_symphony_not_opened(void)
{
    scriptedAudioDevice = 249;
    scriptedRegistryID = 31;
    scriptedOpens = scriptedCloses = 0;
    gUSBDev = NULL;
    scriptedUnconfigured = true;
    const size_t kept = keptLength;
    CHECK(open_usb_device() != 0 && scriptedOpens == 0 && !gUSBDev,
          "a Symphony without a USB configuration is not opened");
    CHECK(strstr(keptLog + kept, "has not finished setting it up") != NULL, "the wait is in the kept log");
    const size_t once = keptLength;
    CHECK(open_usb_device() != 0 && keptLength == once, "the wait is logged once per enumeration");
    scriptedUnconfigured = false;
    CHECK(open_usb_device() == 0 && scriptedOpens == 1 && gUSBDev,
          "once macOS has configured it, it opens");
    close_usb_device();
    scriptedAudioDevice = kAudioObjectUnknown;
    scriptedRegistryID = 0;
}

/* A device list that stopped updating in this process hid Maestro USB until the
   helper was restarted by hand (2026-12-23). */
static void stale_ticks(unsigned n)
{
    while (n--) { scriptedNowNs += 2 * NSEC_PER_SEC; reconcile_audio_binding(); }
}

static void stale_list_begin(void)
{
    scriptedAudioDevice = 249;
    scriptedRegistryID = 31;
    scriptedSymphonyUnlisted = true;
    scriptedDeadEntry = scriptedUSBMissing = scriptedUnconfigured = false;
    scriptedListError = noErr;
    gPowerLockRequested = gLockedForPower = false;
    gUnlockOwed = false;
    gStaleListTicks = helperExits = 0;
    gDeviceListWasSound = false;
    scriptedNowNs = 100000 * NSEC_PER_SEC;
    gHelperStartNs = scriptedNowNs;
    stale_ticks(40);                /* a sound list without the Symphony in it */
    CHECK(helperExits == 0 && gDeviceListWasSound, "a sound list without the Symphony never restarts the helper");
}

static void test_stale_device_list_restarts_helper(void)
{
    MaestroAudioShm *savedRing = gAudioRing;
    const uint64_t savedStart = gHelperStartNs;
    gAudioRing = calloc(1, sizeof *gAudioRing);
    assert(gAudioRing);
    gOutputUnit = NULL;
    gUSBDev = NULL;
    CHECK(helperExits == 0, "no earlier test restarted the helper");

    stale_list_begin();
    const size_t kept = keptLength;
    scriptedDeadEntry = true;
    stale_ticks(9);
    CHECK(helperExits == 0, "nine checks are not enough");
    stale_ticks(1);
    CHECK(helperExits == 1, "the tenth restarts the helper");
    CHECK(occurrences(keptLog + kept, "device list is out of date") == 1, "the reason is in the kept log, once");

    stale_list_begin();
    scriptedListError = kAudioHardwareNotRunningError;
    stale_ticks(10);
    CHECK(helperExits == 1, "a list that cannot be read at all restarts it too");

    stale_list_begin();
    for (int i = 0; i < 5; ++i) {
        scriptedDeadEntry = true;  stale_ticks(9);
        scriptedDeadEntry = false; stale_ticks(1);
    }
    CHECK(helperExits == 0, "one sound look starts the count again");

    stale_list_begin();
    scriptedDeadEntry = scriptedUSBMissing = true;
    stale_ticks(100);
    CHECK(helperExits == 0, "no unit on the bus: nothing to restart for");
    scriptedUSBMissing = false; scriptedUnconfigured = true;
    stale_ticks(100);
    CHECK(helperExits == 0, "a unit macOS has not set up yet is waited for");
    scriptedUnconfigured = false;
    stale_ticks(9);
    CHECK(helperExits == 0, "a unit that is back gets the full wait");
    stale_ticks(1);
    CHECK(helperExits == 1, "and then the helper restarts");

    stale_list_begin();
    scriptedDeadEntry = true;
    gLockedForPower = true;
    stale_ticks(100);
    gLockedForPower = false; gPowerLockRequested = true;
    stale_ticks(100);
    gPowerLockRequested = false;
    CHECK(helperExits == 0, "never while the unit is locked for sleep");
    /* An AudioUnit whose device has gone keeps rendering to the default output. */
    for (int i = 0; i < 10; ++i) {
        atomic_fetch_add_explicit(&gRenderCallbacks, 1, memory_order_relaxed);
        stale_ticks(1);
    }
    CHECK(helperExits == 1, "callbacks still running do not hold the restart back");

    /* A new process that meets the same fault stays up: no restart loop. */
    stale_list_begin();
    gDeviceListWasSound = false;
    scriptedDeadEntry = true;
    stale_ticks(1000);
    CHECK(helperExits == 0, "a helper that never read a sound list does not restart");

    stale_list_begin();
    gHelperStartNs = scriptedNowNs;
    scriptedDeadEntry = true;
    stale_ticks(29);
    CHECK(helperExits == 0, "not in the first minute");
    stale_ticks(1);
    CHECK(helperExits == 1, "after a minute it may");

    /* The Symphony found although another entry is dead: nothing to repair. */
    stale_list_begin();
    scriptedDeadEntry = true;
    stale_ticks(5);
    restart_if_device_list_is_stale(249);
    CHECK(gStaleListTicks == 0, "a found Symphony clears the count");

    gUnlockOwed = true; gUnlockReleaseAsked = false; gUnlockSettleUntilNs = UINT64_MAX;
    static const RestoreTransfer unlock[] = { UNLOCK };
    restoreScript = unlock; restoreLength = 1; restorePosition = 0;
    helperExits = 0;
    stop_helper("helper restarting");
    CHECK(restorePosition == 1 && !gUnlockOwed && helperExits == 1,
          "an owed unlock is sent before the helper stops");
    gUnlockOwed = gUnlockReleaseAsked = false;

    scriptedDeadEntry = scriptedSymphonyUnlisted = false;
    scriptedListError = noErr;
    scriptedAudioDevice = kAudioObjectUnknown;
    scriptedRegistryID = scriptedNowNs = 0;
    gStaleListTicks = helperExits = 0;
    gDeviceListFault = noErr;
    gHelperStartNs = savedStart;
    free(gAudioRing);
    gAudioRing = savedRing;
}

/* A unit that starts and never renders is rebuilt, with backoff and a cap;
   one that renders is left alone (88.2/96 kHz rate switch, 2026-12-18). */
static void test_silent_start_rebuild(void)
{
    MaestroAudioShm *savedRing = gAudioRing;
    gAudioRing = calloc(1, sizeof *gAudioRing);
    assert(gAudioRing);
    scriptedAudioDevice = 249;
    scriptedNowNs = 1000 * NSEC_PER_SEC;
    scriptedAudioStops = scriptedAudioStarts = 0;
    gOutputUnit = NULL;
    gSilentStartRebuilds = 0;
    gQueue = dispatch_queue_create("maestro.silent-start-test", DISPATCH_QUEUE_SERIAL);
    dispatch_sync(gQueue, ^{
        start_audio_output(gAudioRing);
        CHECK(gOutputUnit && scriptedAudioStarts == 1, "scripted unit starts");
        scriptedNowNs += 900 * NSEC_PER_MSEC;
        render_monitor_tick();
        CHECK(scriptedAudioStarts == 1, "a just-started unit gets a second to render");
        scriptedNowNs += 200 * NSEC_PER_MSEC;
        render_monitor_tick();
        CHECK(scriptedAudioStops == 1 && scriptedAudioStarts == 2 && gOutputUnit,
              "a started unit with no render callback is rebuilt");
        scriptedNowNs += 1500 * NSEC_PER_MSEC;
        render_monitor_tick();
        CHECK(scriptedAudioStarts == 2, "the second wait is longer");
        atomic_fetch_add_explicit(&gRenderCallbacks, 1, memory_order_relaxed);
        for (int i = 0; i < 20; ++i) { scriptedNowNs += NSEC_PER_SEC; render_monitor_tick(); }
        CHECK(scriptedAudioStarts == 2 && gSilentStartRebuilds == 0,
              "a unit that renders is left alone and the count clears");

        /* Never renders: three rebuilds, then it stops trying. */
        stop_audio_output();
        start_audio_output(gAudioRing);
        const unsigned starts = scriptedAudioStarts;
        for (int i = 0; i < 60; ++i) { scriptedNowNs += 500 * NSEC_PER_MSEC; render_monitor_tick(); }
        CHECK(scriptedAudioStarts == starts + SILENT_START_MAX_REBUILDS,
              "rebuilds of a unit that never renders are capped");
        CHECK(strstr(keptLog, "No audio callbacks") != NULL, "each rebuild is in the kept log");
        /* A later rate change starts afresh and is watched again. */
        stop_audio_output();
        start_audio_output(gAudioRing);
        const unsigned later = scriptedAudioStarts;
        scriptedNowNs += 1100 * NSEC_PER_MSEC;
        render_monitor_tick();
        CHECK(scriptedAudioStarts == later + 1, "a start after the cap is watched again");

        /* A watchdog rebuild that fails, finished later by reconcile, still
           counts toward the cap. */
        stop_audio_output();
        start_audio_output(gAudioRing);
        CHECK(gSilentStartRebuilds == 0, "a fresh start clears the count");
        scriptedNowNs += 1100 * NSEC_PER_MSEC;
        scriptedRateUnreadable = true;
        render_monitor_tick();
        CHECK(!gOutputUnit && gSilentStartRebuilds == 1, "the rebuild could not read the rate");
        scriptedRateUnreadable = false;
        start_audio_output(gAudioRing);
        CHECK(gOutputUnit && gSilentStartRebuilds == 1 && !gSilentStartRebuilding,
              "the start that completes a failed rebuild keeps the count");

        /* Asleep: the device stops on purpose, so no rebuild. */
        stop_audio_output();
        start_audio_output(gAudioRing);
        const unsigned asleep = scriptedAudioStarts;
        gPowerLockRequested = true;
        for (int i = 0; i < 20; ++i) { scriptedNowNs += NSEC_PER_SEC; render_monitor_tick(); }
        CHECK(scriptedAudioStarts == asleep, "no rebuild while the Mac goes to sleep");
        gPowerLockRequested = false;
        unregister_rate_listener();
        stop_audio_output();
    });
    dispatch_release(gQueue);
    gQueue = NULL;
    gSilentStartRebuilds = 0;
    gBoundDeviceID = kAudioObjectUnknown;
    scriptedAudioDevice = kAudioObjectUnknown;
    scriptedNowNs = 0;
    free(gAudioRing);
    gAudioRing = savedRing;
}

int main(void)
{
    test_protected_pairs();
    check_write_shadow();
    check_digital_write_held();
    check_reset_output_once();
    test_control_only_boot_and_matching();
    test_control_only_discovery_shape();
    test_control_only_hold_after_first_answer();
    test_control_open_retry_next_tick();
    test_control_open_failure_logged_once();
    test_control_discovery_kept_log();
    test_log_cap_keeps_current_start();
    test_log_cap_requires_verified_stderr();
    /* Sleep, stop and audio takeover can flush pending volume state. */
    char controlDir[] = "/tmp/maestro-control-tests-XXXXXX";
    assert(mkdtemp(controlDir));
    gVolumeStateDirectory = controlDir;
    test_control_only_lifecycle_and_handlers();
    test_hd2();
    test_pair_workers();
    int dir = open_volume_state_directory();
    assert(dir >= 0);
    unlinkat(dir, VOLUME_STATE_NAME, 0);
    close(dir);
    assert(!rmdir(controlDir));
    gVolumeStateDirectory = VOLUME_STATE_DIR;
    test_latency_defaults_scale_with_rate();
    test_power_actions();
    test_startup_volume_window();
    test_background_front_panel_follow();
    test_peer_classification();
    test_configure_unlock_hold();
    test_scripted_front_panel_read();
    test_scripted_follow_tick();
    test_followed_unmute_survives_connect_mute();
    check_monitor_output();
    test_headphone_restore_and_persistence();
    check_direct_route_table();
    check_mixer_param_payload();
    check_optical_format_gate();
    check_digital_settings();
    check_reconfigure_holdoff();
    check_transport_filter();
    test_recovery_transient_no_reset();
    test_recovery_mode_change_hands_over();
    test_recovery_rebind();
    test_silent_start_rebuild();
    test_unconfigured_symphony_not_opened();
    test_stale_device_list_restarts_helper();
    /* As started: the software stage is out of the path (no mixer on USB 1-2
       feeds an output until Maestro says so), and all 16 channels pass. */
    CHECK(gSwReturnSoftwareProcessing == 0, "the software stage starts out of the path");
    check_render(0, 1.f, 1.f);
    check_render(1, 1.f, 1.f);
    /* Out of the path, neither a level nor a mute left in the helper acts:
       a direct output is never attenuated or silenced by Software Return. */
    gSwReturnGainL = 0.5f;
    gSwReturnGainR = 0.25f;
    gSwReturnMuted = 1;
    check_render(0, 1.f, 1.f);
    check_render(1, 1.f, 1.f);
    /* In the path, the mute silences channels 1-2 only and their meters. */
    gSwReturnSoftwareProcessing = 1;
    check_render(0, 0.f, 0.f);
    check_render(1, 0.f, 0.f);
    gSwReturnMuted = 0;
    /* The separate render gains must not alter channels 3-16 or collapse the
       pair back to one value. There is no balance: nothing but these scales
       channels 1-2. */
    check_render(0, 0.5f, 0.25f);
    check_render(1, 0.5f, 0.25f);
    gSwReturnGainL = gSwReturnGainR = 1.0f;
    check_render(0, 1.f, 1.f);
    check_render(1, 1.f, 1.f);
    gSwReturnSoftwareProcessing = 0;
    /* After an unplug the old handle answers "no device" while the unit that
       came back is published: that handle must be replaced, not the unit
       declared wedged or off the bus (2026-11-17 23:44). */
    CHECK(handle_is_from_before_replug(kIOReturnNoDevice, true),
          "a no-device answer with the unit published is a leftover handle");
    CHECK(!handle_is_from_before_replug(kIOReturnNoDevice, false),
          "a no-device answer with the unit gone is a unit off the bus");
    CHECK(!handle_is_from_before_replug(kIOReturnNotResponding, true),
          "a unit that does not answer on a live handle is still treated as wedged");
    CHECK(!handle_is_from_before_replug(kIOReturnSuccess, true),
          "a live handle is kept");
    printf("Proxy stereo render tests: %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures != 0;
}

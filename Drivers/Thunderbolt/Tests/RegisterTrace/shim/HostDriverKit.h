// HostDriverKit.h — host-side stand-ins for the DriverKit, PCIDriverKit and
// AudioDriverKit types SymphonyThunderbridge.cpp uses.
//
// Purpose: compile the REAL driver source on the host and run its Start /
// StartDevice / Stop paths against a simulated card, recording every register
// access in order (see RegisterTrace.cpp and Drivers/Thunderbolt/run-tests.sh).
// Nothing here is shipped; none of it models the frameworks beyond what the
// driver calls. Hardware accesses go to HostBackend, which records them.
#pragma once

#include <Block.h>
#include <IOKit/IOReturn.h>
#include <mach/kern_return.h>

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <time.h>
#include <vector>

// ── Backend: the simulated card + trace recorder (implemented by the test) ──
struct HostBackend {
    virtual ~HostBackend() = default;
    std::vector<uint64_t> wakeDeadlines;
    virtual void     ConfigRead32(uint64_t off, uint32_t *v) = 0;
    virtual void     ConfigRead16(uint64_t off, uint16_t *v) = 0;
    virtual void     ConfigWrite16(uint64_t off, uint16_t v) = 0;
    virtual void     MemRead32(uint8_t mi, uint64_t off, uint32_t *v) = 0;
    virtual void     MemWrite32(uint8_t mi, uint64_t off, uint32_t v) = 0;
    virtual void     Sleep(uint64_t ms) = 0;
    virtual void     DelayMicroseconds(uint64_t us) = 0;
    // Host-side resource events that are not register accesses but that the
    // port-2 work must not change either (DMA allocations, stream formats…).
    virtual void     HostEvent(const std::string &what) = 0;
    virtual uint64_t NextDMAAddress(uint64_t size) = 0;
    // Personality properties the driver may read at Start (name → value).
    std::map<std::string, uint64_t> personalityNumbers;
    std::map<std::string, std::string> personalityStrings;
};
extern HostBackend *gHostBackend;
struct HostRecoveryTrace {
    HostRecoveryTrace() { gHostBackend->HostEvent("converter-recovery-begin"); }
    ~HostRecoveryTrace() { gHostBackend->HostEvent("converter-recovery-end"); }
};
#define SYMPHONY_TRACE_RECOVERY HostRecoveryTrace recoveryTrace

void HostLog(const char *fmt, ...);
#define OS_LOG_DEFAULT 0
#define OS_LOG_TYPE_DEFAULT 0
#define os_log(log, fmt, ...) HostLog(fmt, ##__VA_ARGS__)

static inline void IOSleep(uint64_t ms) { gHostBackend->Sleep(ms); }
// The host trace records millisecond sleeps. Microsecond polling is deliberate
// timing parity with the original driver and must not add trace events.
static inline void IODelay(uint64_t us) { gHostBackend->DelayMicroseconds(us); }

// The MicPre HAL Mic arm delay reads this clock; a test steps it forward
// instead of sleeping (see SYMPHONY_MICPRE_NOW_NS in the driver).
// The start-up output hold (SYMPHONY_STARTUP_OUTPUT_HOLD_NS): 0 for the
// recorded scenarios, set by the checks that test the hold.
extern uint64_t gHostStartupOutputHoldNs;
#define SYMPHONY_STARTUP_OUTPUT_HOLD_NS() gHostStartupOutputHoldNs
extern uint64_t gHostPortSearchNs;
extern bool gHostTimedSearch;
// The driver's gated BAR read calls this (SYMPHONY_TEST_READ_GATE): phase 0
// before it looks at the endpoint-loss latch, 1 after it answered all-ones
// for a latched loss without touching the card.
extern void (*gHostReadGateHook)(int phase);
#define SYMPHONY_TEST_READ_GATE(phase) do { if (gHostReadGateHook) gHostReadGateHook(phase); } while (0)
inline uint64_t HostClockNow(clockid_t clock) {
    return gHostTimedSearch && clock == CLOCK_MONOTONIC_RAW ? gHostPortSearchNs : clock_gettime_nsec_np(clock);
}
#define clock_gettime_nsec_np(clock) HostClockNow(clock)
#define SYMPHONY_PORT_SEARCH_NOW_NS() gHostPortSearchNs
extern uint64_t gHostMicPreClockOffsetNs;
#define SYMPHONY_MICPRE_NOW_NS() (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + gHostMicPreClockOffsetNs)

// IOLock: the host test is single-threaded; count the holds so a test can see
// an unbalanced lock.
struct IOLock { int held = 0; };
static inline IOLock *IOLockAlloc() { return new IOLock; }
static inline void IOLockFree(IOLock *l) { delete l; }
extern int gHostLocksHeld;
static inline void IOLockLock(IOLock *l) { l->held++; gHostLocksHeld++; }
static inline void IOLockUnlock(IOLock *l) { l->held--; gHostLocksHeld--; }

// ── libkern ─────────────────────────────────────────────────────────────────
class OSObject {
public:
    virtual ~OSObject() = default;
    virtual bool init() { return true; }
    virtual void free() {}
    void retain() { refs_++; }
    void release() { if (--refs_ == 0) { free(); delete this; } }
private:
    int refs_ = 1;
};

#define OSDynamicCast(type, inst) dynamic_cast<type *>(inst)
#define OSTypeAlloc(type) (new type)
#define OSSafeReleaseNULL(inst) do { if (nullptr != (inst)) { (inst)->release(); (inst) = nullptr; } } while (0)
#define IONewZero(type, count) (static_cast<type *>(calloc((count), sizeof(type))))
#define IOSafeDeleteNULL(ptr, type, count) do { if (ptr) { ::free(ptr); (ptr) = nullptr; } } while (0)
#define IODelete(ptr, type, count) ::free(ptr)

struct OSNoRetainTag {};
static constexpr OSNoRetainTag OSNoRetain{};
struct OSRetainTag {};
static constexpr OSRetainTag OSRetain{};

template <typename T>
class OSSharedPtr {
public:
    OSSharedPtr() = default;
    OSSharedPtr(T *p, OSNoRetainTag) : p_(p) {}
    OSSharedPtr(T *p, OSRetainTag) : p_(p) { if (p_) p_->retain(); }
    OSSharedPtr(const OSSharedPtr &o) : p_(o.p_) { if (p_) p_->retain(); }
    template <typename U>
    OSSharedPtr(const OSSharedPtr<U> &o) : p_(o.get()) { if (p_) p_->retain(); }
    OSSharedPtr &operator=(const OSSharedPtr &o) {
        if (o.p_) o.p_->retain();
        if (p_) p_->release();
        p_ = o.p_;
        return *this;
    }
    ~OSSharedPtr() { if (p_) p_->release(); }
    T *get() const { return p_; }
    T *detach() { T *p = p_; p_ = nullptr; return p; }
    T *operator->() const { return p_; }
    explicit operator bool() const { return p_ != nullptr; }
private:
    T *p_ = nullptr;
};

class OSString : public OSObject {
public:
    static OSString *withCString(const char *s) { auto *o = new OSString; o->s_ = s; return o; }
    const char *getCStringNoCopy() const { return s_.c_str(); }
private:
    std::string s_;
};

class OSNumber : public OSObject {
public:
    static OSNumber *withNumber(uint64_t v, uint32_t) { auto *o = new OSNumber; o->v_ = v; return o; }
    uint32_t unsigned32BitValue() const { return (uint32_t)v_; }
    uint64_t unsigned64BitValue() const { return v_; }
private:
    uint64_t v_ = 0;
};

class OSDictionary : public OSObject {
public:
    ~OSDictionary() override { for (auto &kv : m_) kv.second->release(); }
    void set(const std::string &k, OSObject *o) { m_[k] = o; }
    OSObject *getObject(const char *key) const {
        auto it = m_.find(key);
        return it == m_.end() ? nullptr : it->second;
    }
private:
    std::map<std::string, OSObject *> m_;
};

class OSAction : public OSObject {};
typedef OSObject OSContainer;

// ── Dispatch ────────────────────────────────────────────────────────────────
// DispatchSync runs inline (after anything already queued on that queue, as a
// serial queue would). DispatchAsync and Cancel completions are deferred until
// the test calls HostPump(), which keeps the order deterministic.
typedef void (^HostBlock)(void);
void HostDefer(std::deque<HostBlock> *queue, HostBlock b);
void HostDrain(std::deque<HostBlock> *queue);
void HostPump();
extern std::deque<HostBlock> gHostCompletions;
extern bool gHostDispatchSyncDrain;

class IODispatchQueue : public OSObject {
public:
    static kern_return_t Create(const char *, uint64_t, uint64_t, IODispatchQueue **out) {
        *out = new IODispatchQueue;
        return kIOReturnSuccess;
    }
    void DispatchSync(HostBlock b) { if (gHostDispatchSyncDrain) HostDrain(&pending); b(); }
    void DispatchAsync(HostBlock b) { HostDefer(&pending, b); }
    std::deque<HostBlock> pending;
};

static constexpr uint64_t kIOTimerClockMonotonicRaw = 1;

class IOTimerDispatchSource : public OSObject {
public:
    static kern_return_t Create(IODispatchQueue *, IOTimerDispatchSource **out) {
        *out = new IOTimerDispatchSource;
        return kIOReturnSuccess;
    }
    kern_return_t SetHandler(OSAction *) { return kIOReturnSuccess; }
    kern_return_t WakeAtTime(uint64_t, uint64_t deadline, uint64_t) {
        gHostBackend->wakeDeadlines.push_back(deadline);
        return kIOReturnSuccess;
    }
    kern_return_t Cancel(HostBlock b) { HostDefer(&gHostCompletions, b); return kIOReturnSuccess; }
};

// ── IOService ───────────────────────────────────────────────────────────────
struct SuperDispatchTag {};
static constexpr SuperDispatchTag SUPERDISPATCH{};
static constexpr const char *kIOServiceDefaultQueueName = "Default";
static constexpr uint32_t kIOServicePowerCapabilityOff = 0x00000000;
static constexpr uint32_t kIOServicePowerCapabilityOn  = 0x00000002;

class IOUserClient;

extern int gHostTerminateCalls;

class IOService : public OSObject {
public:
    kern_return_t Start(IOService *, SuperDispatchTag) { return kIOReturnSuccess; }
    kern_return_t Stop(IOService *, SuperDispatchTag) { return kIOReturnSuccess; }
    kern_return_t SetPowerState(uint32_t, SuperDispatchTag) { return kIOReturnSuccess; }
    kern_return_t NewUserClient(uint32_t, IOUserClient **, SuperDispatchTag) { return kIOReturnUnsupported; }
    kern_return_t RegisterService() { return kIOReturnSuccess; }
    // Termination is asynchronous in DriverKit: it only records the request
    // here; the test runs Stop() afterwards, as the kernel would.
    kern_return_t Terminate(uint64_t) { gHostTerminateCalls++; return kIOReturnSuccess; }
    kern_return_t CopyDispatchQueue(const char *, IODispatchQueue **out) {
        *out = new IODispatchQueue;
        return kIOReturnSuccess;
    }
    kern_return_t Create(IOService *, const char *, IOService **out) { *out = nullptr; return kIOReturnUnsupported; }
    // The service's own properties, which include its matched personality.
    kern_return_t CopyProperties(OSDictionary **out) {
        auto *d = new OSDictionary;
        for (auto &kv : gHostBackend->personalityNumbers)
            d->set(kv.first, OSNumber::withNumber(kv.second, 64));
        for (auto &kv : gHostBackend->personalityStrings)
            d->set(kv.first, OSString::withCString(kv.second.c_str()));
        *out = d;
        return kIOReturnSuccess;
    }
};

// ── IOUserClient, as far as SymphonyUserClient.cpp uses it ──────────────────
// Built with TRACE_HAVE_USERCLIENT (run-tests.sh), so the real ExternalMethod
// runs in the harness. The size checks model the DriverKit SDK's description
// of IOUserClient::ExternalMethod with a null function: every check passing
// returns kIOReturnNoCompletion, a mismatch kIOReturnBadArgument.
class OSData : public OSObject {
public:
    static OSData *withBytes(const void *bytes, size_t length) {
        auto *d = new OSData;
        d->bytes_.assign((const uint8_t *)bytes, (const uint8_t *)bytes + length);
        return d;
    }
    size_t getLength() const { return bytes_.size(); }
    const void *getBytesNoCopy() const { return bytes_.data(); }
private:
    std::vector<uint8_t> bytes_;
};
#ifndef kIOReturnNoCompletion
#define kIOReturnNoCompletion ((kern_return_t)0xe00002e3)
#endif
static constexpr uint32_t kIOUserClientVariableStructureSize = 0xffffffffu;
struct IOUserClientMethodArguments {
    uint64_t        selector = 0;
    void           *completion = nullptr;
    const uint64_t *scalarInput = nullptr;
    uint32_t        scalarInputCount = 0;
    OSData         *structureInput = nullptr;
    uint64_t       *scalarOutput = nullptr;
    uint32_t        scalarOutputCount = 0;
    OSData         *structureOutput = nullptr;
    uint64_t        structureOutputMaximumSize = 0;
};
struct IOUserClientMethodDispatch {
    void    *function;
    bool     checkCompletionExists;
    uint32_t checkScalarInputCount;
    uint32_t checkStructureInputSize;
    uint32_t checkScalarOutputCount;
    uint32_t checkStructureOutputSize;
};
class IOUserClient : public IOService {
public:
    kern_return_t ExternalMethod(uint64_t, IOUserClientMethodArguments *a, const IOUserClientMethodDispatch *d,
                                 OSObject *, void *) {
        if (!a || !d) return kIOReturnBadArgument;
        if (d->checkScalarInputCount != kIOUserClientVariableStructureSize && d->checkScalarInputCount != a->scalarInputCount)
            return kIOReturnBadArgument;
        const size_t in = a->structureInput ? a->structureInput->getLength() : 0;
        if (d->checkStructureInputSize != kIOUserClientVariableStructureSize && d->checkStructureInputSize != in)
            return kIOReturnBadArgument;
        if (d->checkScalarOutputCount != kIOUserClientVariableStructureSize && d->checkScalarOutputCount != a->scalarOutputCount)
            return kIOReturnBadArgument;
        if (d->checkStructureOutputSize != kIOUserClientVariableStructureSize &&
            d->checkStructureOutputSize != a->structureOutputMaximumSize)
            return kIOReturnBadArgument;
        return d->function ? kIOReturnSuccess : kIOReturnNoCompletion;
    }
};

// ── Memory / DMA ────────────────────────────────────────────────────────────
static constexpr uint64_t kIOMemoryDirectionIn    = 1;
static constexpr uint64_t kIOMemoryDirectionOut   = 2;
static constexpr uint64_t kIOMemoryDirectionInOut = 3;
static constexpr uint64_t kIOMemoryMapCacheModeInhibit = 0x100;

class IOMemoryMap : public OSObject {
public:
    explicit IOMemoryMap(void *a) : a_(a) {}
    uint64_t GetAddress() const { return (uint64_t)(uintptr_t)a_; }
private:
    void *a_;
};

class IOMemoryDescriptor : public OSObject {
public:
    ~IOMemoryDescriptor() override { ::free(mem_); }
    kern_return_t CreateMapping(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, IOMemoryMap **out) {
        *out = new IOMemoryMap(mem_);
        return kIOReturnSuccess;
    }
    void *mem_ = nullptr;
    uint64_t size_ = 0;
};

class IOBufferMemoryDescriptor;
void HostNoteBuffer(IOBufferMemoryDescriptor *b);
// Every buffer that exists now (dext 143: a test can see when one is freed).
void HostBufferBorn(IOBufferMemoryDescriptor *b);
void HostBufferDied(IOBufferMemoryDescriptor *b);

class IOBufferMemoryDescriptor : public IOMemoryDescriptor {
public:
    ~IOBufferMemoryDescriptor() override { HostBufferDied(this); }
    static kern_return_t Create(uint64_t, uint64_t capacity, uint64_t, IOBufferMemoryDescriptor **out) {
        auto *b = new IOBufferMemoryDescriptor;
        b->mem_ = calloc(1, capacity);
        b->size_ = capacity;
        char buf[64];
        snprintf(buf, sizeof(buf), "buffer-create size=%llu", (unsigned long long)capacity);
        gHostBackend->HostEvent(buf);
        *out = b;
        HostNoteBuffer(b);
        HostBufferBorn(b);
        return kIOReturnSuccess;
    }
    kern_return_t SetLength(uint64_t) { return kIOReturnSuccess; }
};

struct IODMACommandSpecification { uint64_t options; uint64_t maxAddressBits; };
struct IOAddressSegment { uint64_t address; uint64_t length; };
static constexpr uint64_t kIODMACommandSpecificationNoOptions = 0;
static constexpr uint64_t kIODMACommandCreateNoOptions = 0;
static constexpr uint64_t kIODMACommandPrepareForDMANoOptions = 0;
static constexpr uint64_t kIODMACommandCompleteDMANoOptions = 0;
static constexpr uint64_t kIODMACommandPerformOperationOptionZero = 3;

class IODMACommand : public OSObject {
public:
    static kern_return_t Create(IOService *, uint64_t, const IODMACommandSpecification *, IODMACommand **out) {
        *out = new IODMACommand;
        return kIOReturnSuccess;
    }
    kern_return_t PrepareForDMA(uint64_t, IOMemoryDescriptor *mem, uint64_t, uint64_t,
                                uint64_t *flags, uint32_t *segCount, IOAddressSegment *segs) {
        addr_ = gHostBackend->NextDMAAddress(mem->size_);
        size_ = mem->size_;
        mem_ = mem;
        *flags = 0;
        *segCount = 1;
        segs[0].address = addr_;
        segs[0].length = size_;
        char buf[96];
        snprintf(buf, sizeof(buf), "dma-prepare size=%llu addr=0x%08llx",
                 (unsigned long long)size_, (unsigned long long)addr_);
        gHostBackend->HostEvent(buf);
        return kIOReturnSuccess;
    }
    kern_return_t CompleteDMA(uint64_t) {
        char buf[64];
        snprintf(buf, sizeof(buf), "dma-complete addr=0x%08llx", (unsigned long long)addr_);
        gHostBackend->HostEvent(buf);
        return kIOReturnSuccess;
    }
    kern_return_t PerformOperation(uint64_t op, uint64_t offset, uint64_t length, uint64_t, IOMemoryDescriptor *) {
        // The zero operation really zeroes (no trace line), so a test can see it.
        if (op == kIODMACommandPerformOperationOptionZero && mem_ && mem_->mem_ && offset + length <= mem_->size_)
            memset((char *)mem_->mem_ + offset, 0, length);
        return kIOReturnSuccess;
    }
private:
    uint64_t addr_ = 0, size_ = 0;
    IOMemoryDescriptor *mem_ = nullptr;
};

// ── PCI ─────────────────────────────────────────────────────────────────────
class IOPCIDevice : public IOService {
public:
    kern_return_t Open(IOService *, uint64_t) { gHostBackend->HostEvent("pci-open"); return kIOReturnSuccess; }
    void Close(IOService *, uint64_t) { gHostBackend->HostEvent("pci-close"); }
    void ConfigurationRead32(uint64_t off, uint32_t *v) { gHostBackend->ConfigRead32(off, v); }
    void ConfigurationRead16(uint64_t off, uint16_t *v) { gHostBackend->ConfigRead16(off, v); }
    void ConfigurationWrite16(uint64_t off, uint16_t v) { gHostBackend->ConfigWrite16(off, v); }
    kern_return_t GetBARInfo(uint8_t, uint8_t *memoryIndex, uint64_t *barSize, uint8_t *barType) {
        *memoryIndex = 0;
        *barSize = 0x400000;
        *barType = 0;
        return kIOReturnSuccess;
    }
    void MemoryRead32(uint8_t mi, uint64_t off, uint32_t *v) { gHostBackend->MemRead32(mi, off, v); }
    void MemoryWrite32(uint8_t mi, uint64_t off, uint32_t v) { gHostBackend->MemWrite32(mi, off, v); }
};

class IOInterruptDispatchSource : public OSObject {
public:
    static kern_return_t Create(IOService *, uint32_t index, IODispatchQueue *, IOInterruptDispatchSource **out) {
        char buf[48];
        snprintf(buf, sizeof(buf), "interrupt-source index=%u", index);
        gHostBackend->HostEvent(buf);
        *out = new IOInterruptDispatchSource;
        return kIOReturnSuccess;
    }
    // A query of the provider's interrupt description (dext 127 logs it). It
    // touches no card register and records no event, so traces are unchanged.
    // Index 0 answers PCI messaged, as on the hardware; others are absent.
    static kern_return_t GetInterruptType(IOService *, uint32_t index, uint64_t *type) {
        if (index != 0) return kIOReturnNoInterrupt;
        *type = 0x00010000;  // kIOInterruptTypePCIMessaged
        return kIOReturnSuccess;
    }
    kern_return_t SetHandler(OSAction *) { return kIOReturnSuccess; }
    kern_return_t SetEnableWithCompletion(bool on, HostBlock) {
        gHostBackend->HostEvent(on ? "interrupt-enable" : "interrupt-disable");
        return kIOReturnSuccess;
    }
    kern_return_t Cancel(HostBlock b) {
        gHostBackend->HostEvent("interrupt-cancel");
        HostDefer(&gHostCompletions, b);
        return kIOReturnSuccess;
    }
};

// ── AudioDriverKit ──────────────────────────────────────────────────────────
typedef uint32_t IOUserAudioObjectID;
typedef uint32_t IOUserAudioObjectPropertyElement;
typedef uint32_t IOUserAudioSelectorValue;
static constexpr IOUserAudioObjectPropertyElement IOUserAudioObjectPropertyElementMain = 0;
enum class IOUserAudioStartStopFlags : uint64_t { None = 0 };
enum class IOUserAudioObjectPropertyScope : uint32_t { Global, Input, Output };
enum class IOUserAudioClassID : uint32_t {
    VolumeControl, MuteControl, ClockSourceControl, DataSourceControl, PhantomPowerControl,
    PhaseInvertControl, HighPassFilterControl, SelectorControl, LineLevelControl
};
enum class IOUserAudioTransportType : uint32_t { Thunderbolt };
enum class IOUserAudioStreamDirection : uint32_t { Output, Input };
enum class IOUserAudioStreamTerminalType : uint32_t { Line };
enum class IOUserAudioFormatID : uint32_t { LinearPCM };
enum IOUserAudioFormatFlags : uint32_t { IOUserAudioFormatFlagsNone = 0 };
enum IOUserAudioIOOperation : uint32_t { IOUserAudioIOOperationBeginRead, IOUserAudioIOOperationWriteEnd };
enum class IOUserAudioCustomPropertyDataType : uint32_t { None, Dictionary };

struct IOUserAudioStreamBasicDescription {
    double mSampleRate;
    IOUserAudioFormatID mFormatID;
    IOUserAudioFormatFlags mFormatFlags;
    uint32_t mBytesPerPacket;
    uint32_t mFramesPerPacket;
    uint32_t mBytesPerFrame;
    uint32_t mChannelsPerFrame;
    uint32_t mBitsPerChannel;
    uint32_t mReserved;
};
struct IOUserAudioLevelControlRange { float mMinimum; float mMaximum; };
struct IOUserAudioSelectorValueDescription { IOUserAudioSelectorValue mValue; OSSharedPtr<OSString> mName; };
struct IOUserAudioObjectPropertyAddress {
    uint32_t mSelector;
    IOUserAudioObjectPropertyScope mScope;
    IOUserAudioObjectPropertyElement mElement;
};

class IOUserAudioObject : public OSObject {};
class IOUserAudioDriver;
class IOUserAudioDevice;
class IOUserAudioLevelControl;
class IOUserAudioBooleanControl;

// What the driver published, so the test can play the part of Core Audio
// (change the sample rate, move the volume control).
class IOUserAudioStream;
class IOUserAudioSelectorControl;
class IOBufferMemoryDescriptor;
struct HostAudioRegistry {
    IOUserAudioDevice *device = nullptr;
    IOUserAudioLevelControl *volume = nullptr;
    IOUserAudioBooleanControl *mute = nullptr;
    std::vector<IOUserAudioLevelControl *> micGains;
    std::vector<IOUserAudioBooleanControl *> phantoms;
    // MicPre DAW controls, in creation order (host input 0, 1, ...).
    std::vector<IOUserAudioBooleanControl *> micPrePhases;
    std::vector<IOUserAudioSelectorControl *> micPreHighPasses;
    std::vector<IOUserAudioSelectorControl *> micPreInputTypes;
    // Two-port experiment (none of these produce trace lines):
    IOUserAudioStream *inStream = nullptr, *outStream = nullptr;
    std::vector<IOUserAudioSelectorControl *> portSources;   // input, output
    std::vector<IOBufferMemoryDescriptor *> buffers;         // every buffer, in creation order
    void *ioHandler = nullptr;                               // the IOOperationHandler block
    uint64_t lastConfigChangeAction = 0;
    uint32_t configChangeRequests = 0;
    // VBus (dext 143): every stream on the device, in the order added (the
    // two hardware streams first), and what was removed.
    std::vector<IOUserAudioStream *> deviceStreams;
    uint32_t streamsRemoved = 0;
    uint32_t streamsRemovedUnderLock = 0;   // RemoveStream calls made while an IOLock was held
    int failAddStreamAfter = -1;         // >= 0: that many AddStream calls succeed, then one fails
};
extern HostAudioRegistry gHostAudio;

class IOUserAudioControl : public IOUserAudioObject {};

class IOUserAudioLevelControl : public IOUserAudioControl {
public:
    static OSSharedPtr<IOUserAudioLevelControl> Create(IOUserAudioDriver *d, bool settable, float db,
            IOUserAudioLevelControlRange range, IOUserAudioObjectPropertyElement e,
            IOUserAudioObjectPropertyScope s, IOUserAudioClassID c) {
        auto *o = new IOUserAudioLevelControl;
        o->init(d, settable, db, range, e, s, c);
        gHostAudio.volume = o;
        return OSSharedPtr<IOUserAudioLevelControl>(o, OSNoRetain);
    }
    using OSObject::init;
    virtual bool init(IOUserAudioDriver *, bool, float db, IOUserAudioLevelControlRange range,
                      IOUserAudioObjectPropertyElement, IOUserAudioObjectPropertyScope, IOUserAudioClassID) {
        db_ = db;
        range_ = range;
        return true;
    }
    float GetDecibelValue() const { return db_; }
    kern_return_t SetDecibelValue(float db) { db_ = db; ++valuePublications; return kIOReturnSuccess; }
    virtual kern_return_t HandleChangeDecibelValue(float db) { return SetDecibelValue(db); }
    virtual kern_return_t HandleChangeScalarValue(float scalar) { return SetDecibelValue(_GetDecibelFromScalarValue(scalar)); }
    float _GetDecibelFromScalarValue(float scalar) { return range_.mMinimum + scalar * (range_.mMaximum - range_.mMinimum); }
    uint32_t valuePublications = 0;
    IOUserAudioLevelControlRange range_{};
private:
    float db_ = 0;
};

class IOUserAudioBooleanControl : public IOUserAudioControl {
public:
    static OSSharedPtr<IOUserAudioBooleanControl> Create(IOUserAudioDriver *d, bool settable, bool v,
            IOUserAudioObjectPropertyElement e, IOUserAudioObjectPropertyScope s, IOUserAudioClassID c) {
        auto *o = new IOUserAudioBooleanControl;
        o->init(d, settable, v, e, s, c);
        gHostAudio.mute = o;
        return OSSharedPtr<IOUserAudioBooleanControl>(o, OSNoRetain);
    }
    using OSObject::init;
    virtual bool init(IOUserAudioDriver *, bool, bool v, IOUserAudioObjectPropertyElement,
                      IOUserAudioObjectPropertyScope, IOUserAudioClassID c) {
        v_ = v;
        classID = c;
        return true;
    }
    IOUserAudioClassID classID{};
    bool GetControlValue() const { return v_; }
    kern_return_t SetControlValue(bool v) { v_ = v; ++valuePublications; return kIOReturnSuccess; }
    virtual kern_return_t HandleChangeControlValue(bool v) { return SetControlValue(v); }
    uint32_t valuePublications = 0;
private:
    bool v_ = false;
};

class IOUserAudioSelectorControl : public IOUserAudioControl {
public:
    using OSObject::init;
    virtual bool init(IOUserAudioDriver *, bool, IOUserAudioObjectPropertyElement,
                      IOUserAudioObjectPropertyScope, IOUserAudioClassID c) { classID = c; return true; }
    IOUserAudioClassID classID{};
    // Appends, like AudioDriverKit: a rename that forgets to remove the old
    // entries shows up as four.
    kern_return_t AddControlValueDescriptions(const IOUserAudioSelectorValueDescription *d, size_t n) {
        adds++;
        for (size_t i = 0; i < n; i++) {
            values.push_back(d[i].mValue);
            names.push_back(d[i].mName.get()->getCStringNoCopy());
        }
        return kIOReturnSuccess;
    }
    kern_return_t RemoveControlValueDescriptions(const IOUserAudioSelectorValueDescription *d, size_t n) {
        removes++;
        for (size_t i = 0; i < n; i++)
            for (size_t j = 0; j < values.size(); j++)
                if (values[j] == d[i].mValue) {
                    values.erase(values.begin() + j);
                    names.erase(names.begin() + j);
                    break;
                }
        return kIOReturnSuccess;
    }
    size_t GetControlValueDescriptions(IOUserAudioSelectorValueDescription *out, size_t n) {
        size_t k = 0;
        for (; k < n && k < values.size(); k++) {
            out[k].mValue = values[k];
            out[k].mName = OSSharedPtr<OSString>(OSString::withCString(names[k].c_str()), OSNoRetain);
        }
        return k;
    }
    size_t GetCurrentSelectedValues(IOUserAudioSelectorValue *out, size_t n) {
        if (!n) return 0;
        out[0] = selected;
        return 1;
    }
    kern_return_t SetCurrentSelectedValues(const IOUserAudioSelectorValue *v, size_t n) {
        if (n) selected = v[0];
        sets++;
        return kIOReturnSuccess;
    }
    virtual kern_return_t HandleChangeSelectedValues(const IOUserAudioSelectorValue *v, size_t n) {
        return SetCurrentSelectedValues(v, n);
    }
    // Host-test state (no trace lines).
    IOUserAudioSelectorValue selected = 0;
    uint32_t sets = 0;
    uint32_t adds = 0, removes = 0;   // description add/remove calls (a rename is one of each)
    std::vector<IOUserAudioSelectorValue> values;
    std::vector<std::string> names;
};

class IOUserAudioCustomProperty : public IOUserAudioObject {
public:
    static OSSharedPtr<IOUserAudioCustomProperty> Create(IOUserAudioDriver *, IOUserAudioObjectPropertyAddress, bool,
            IOUserAudioCustomPropertyDataType, IOUserAudioCustomPropertyDataType) {
        return OSSharedPtr<IOUserAudioCustomProperty>(new IOUserAudioCustomProperty, OSNoRetain);
    }
};

class IOUserAudioStream : public IOUserAudioObject {
public:
    static OSSharedPtr<IOUserAudioStream> Create(IOUserAudioDriver *, IOUserAudioStreamDirection dir, IOMemoryDescriptor *mem) {
        auto *s = new IOUserAudioStream;
        s->input_ = (dir == IOUserAudioStreamDirection::Input);
        char buf[80];
        snprintf(buf, sizeof(buf), "stream-create dir=%s buffer=%llu", s->input_ ? "in" : "out",
                 (unsigned long long)mem->size_);
        gHostBackend->HostEvent(buf);
        // The first stream of each direction is the hardware stream; later
        // ones (VBus) are found through gHostAudio.deviceStreams.
        IOUserAudioStream *&slot = s->input_ ? gHostAudio.inStream : gHostAudio.outStream;
        if (!slot) slot = s;
        s->memory = mem;
        return OSSharedPtr<IOUserAudioStream>(s, OSNoRetain);
    }
    kern_return_t SetAvailableStreamFormats(const IOUserAudioStreamBasicDescription *f, size_t n) {
        formatCount = (uint32_t)n;
        for (size_t i = 0; i < n; i++) {
            char buf[128];
            snprintf(buf, sizeof(buf), "stream-format dir=%s rate=%.0f channels=%u bytesPerFrame=%u bits=%u",
                     input_ ? "in" : "out", f[i].mSampleRate, f[i].mChannelsPerFrame,
                     f[i].mBytesPerFrame, f[i].mBitsPerChannel);
            gHostBackend->HostEvent(buf);
        }
        return kIOReturnSuccess;
    }
    kern_return_t SetCurrentStreamFormat(const IOUserAudioStreamBasicDescription *f) {
        current = *f;
        return kIOReturnSuccess;
    }
    kern_return_t SetIOMemoryDescriptor(IOMemoryDescriptor *mem) {
        memory = mem;
        char buf[80];
        snprintf(buf, sizeof(buf), "stream-buffer dir=%s buffer=%llu", input_ ? "in" : "out",
                 (unsigned long long)mem->size_);
        gHostBackend->HostEvent(buf);
        return kIOReturnSuccess;
    }
    // Host-test state (no trace lines).
    IOUserAudioStreamBasicDescription current = {};
    IOMemoryDescriptor *memory = nullptr;
    kern_return_t SetTerminalType(IOUserAudioStreamTerminalType) { return kIOReturnSuccess; }
    kern_return_t SetName(OSString *n) { name = n ? n->getCStringNoCopy() : ""; return kIOReturnSuccess; }
    std::string name;
    uint32_t startingChannel = 0;
    uint32_t formatCount = 0;
    bool isInput() const { return input_; }
    kern_return_t SetStartingChannel(uint32_t ch) {
        startingChannel = ch;
        char buf[64];
        snprintf(buf, sizeof(buf), "stream-starting-channel dir=%s ch=%u", input_ ? "in" : "out", ch);
        gHostBackend->HostEvent(buf);
        return kIOReturnSuccess;
    }
private:
    bool input_ = false;
};

typedef kern_return_t (^IOOperationHandler)(IOUserAudioObjectID, IOUserAudioIOOperation, uint32_t, uint64_t, uint64_t);

class IOUserAudioDevice : public IOUserAudioObject {
public:
    using OSObject::init;
    virtual bool init(IOUserAudioDriver *, bool, OSString *, OSString *, OSString *, uint32_t) {
        gHostAudio.device = this;
        return true;
    }
    kern_return_t SetAvailableSampleRates(const double *, size_t) { return kIOReturnSuccess; }
    kern_return_t SetSampleRate(double r) { rate_ = r; return kIOReturnSuccess; }
    double GetSampleRate() const { return rate_; }
    kern_return_t SetTransportType(IOUserAudioTransportType) { return kIOReturnSuccess; }
    kern_return_t SetCanBeDefaultInputDevice(bool) { return kIOReturnSuccess; }
    kern_return_t SetCanBeDefaultOutputDevice(bool) { return kIOReturnSuccess; }
    kern_return_t SetCanBeDefaultSystemOutputDevice(bool) { return kIOReturnSuccess; }
    kern_return_t SetInputSafetyOffset(uint32_t v) { inSafety_ = v; return kIOReturnSuccess; }
    kern_return_t SetOutputSafetyOffset(uint32_t v) { outSafety_ = v; return kIOReturnSuccess; }
    kern_return_t SetInputLatency(uint32_t v) { inLatency_ = v; return kIOReturnSuccess; }
    kern_return_t SetOutputLatency(uint32_t v) { outLatency_ = v; return kIOReturnSuccess; }
    uint32_t GetInputSafetyOffset() const { return inSafety_; }
    uint32_t GetOutputSafetyOffset() const { return outSafety_; }
    uint32_t GetInputLatency() const { return inLatency_; }
    uint32_t GetOutputLatency() const { return outLatency_; }
    kern_return_t SetPreferredChannelsForStereo(uint32_t, uint32_t) { return kIOReturnSuccess; }
    kern_return_t AddStream(IOUserAudioStream *st) {
        if (gHostAudio.failAddStreamAfter >= 0 && gHostAudio.failAddStreamAfter-- == 0) return kIOReturnError;
        gHostBackend->HostEvent("device-add-stream");
        st->retain();   // "The stream's reference count will be incremented"
        gHostAudio.deviceStreams.push_back(st);
        return kIOReturnSuccess;
    }
    kern_return_t RemoveStream(IOUserAudioStream *st) {
        if (gHostLocksHeld > 0) gHostAudio.streamsRemovedUnderLock++;
        for (size_t i = 0; i < gHostAudio.deviceStreams.size(); i++) {
            if (gHostAudio.deviceStreams[i] != st) continue;
            gHostAudio.deviceStreams.erase(gHostAudio.deviceStreams.begin() + (long)i);
            gHostAudio.streamsRemoved++;
            st->release();
            return kIOReturnSuccess;
        }
        return kIOReturnSuccess;
    }
    kern_return_t AddControl(IOUserAudioControl *) { return kIOReturnSuccess; }
    kern_return_t RemoveControl(IOUserAudioControl *) { return kIOReturnSuccess; }
    kern_return_t AddCustomProperty(IOUserAudioCustomProperty *) { return kIOReturnSuccess; }
    kern_return_t RemoveCustomProperty(IOUserAudioCustomProperty *) { return kIOReturnSuccess; }
    kern_return_t SetIOOperationHandler(IOOperationHandler h) {
        gHostAudio.ioHandler = (void *)Block_copy(h);
        return kIOReturnSuccess;
    }
    kern_return_t SetName(OSString *) { return kIOReturnSuccess; }
    // Per-channel names (option-card parity): recorded so a trace pins which
    // host channels get which name, and when. A null name removes it.
    kern_return_t SetElementName(uint32_t element, IOUserAudioObjectPropertyScope scope, OSString *name) {
        char buf[96];
        snprintf(buf, sizeof(buf), "element-name dir=%s ch=%u name=%s",
                 scope == IOUserAudioObjectPropertyScope::Input ? "in"
                 : scope == IOUserAudioObjectPropertyScope::Output ? "out" : "global",
                 element, name ? name->getCStringNoCopy() : "(none)");
        gHostBackend->HostEvent(buf);
        return kIOReturnSuccess;
    }
    kern_return_t UpdateCurrentZeroTimestamp(uint64_t, uint64_t) { return kIOReturnSuccess; }
    kern_return_t RequestDeviceConfigurationChange(uint64_t action, OSObject *) {
        gHostAudio.lastConfigChangeAction = action;
        gHostAudio.configChangeRequests++;
        gHostBackend->HostEvent("device-config-change-request");
        return kIOReturnSuccess;
    }
private:
    double rate_ = 0;
    uint32_t inSafety_ = 0, outSafety_ = 0, inLatency_ = 0, outLatency_ = 0;
};

class IOUserAudioDriver : public IOService {
public:
    virtual kern_return_t StartDevice(IOUserAudioObjectID, IOUserAudioStartStopFlags) { return kIOReturnSuccess; }
    virtual kern_return_t StopDevice(IOUserAudioObjectID, IOUserAudioStartStopFlags) { return kIOReturnSuccess; }
    kern_return_t AddObject(IOUserAudioObject *) { gHostBackend->HostEvent("driver-add-device"); return kIOReturnSuccess; }
    kern_return_t RemoveObject(IOUserAudioObject *) { return kIOReturnSuccess; }
    kern_return_t SetTransportType(IOUserAudioTransportType) { return kIOReturnSuccess; }
};

// ── The driver's own generated classes (normally produced by iig) ───────────
class SymphonyThunderbridge;

class SymphonyAudioDevice : public IOUserAudioDevice {
public:
    void SetPortModeDriver(SymphonyThunderbridge *d) { portModeDriver = d; }
    SymphonyThunderbridge *portModeDriver = nullptr;
};
#ifdef TRACE_HAVE_USERCLIENT
// Source/SymphonyUserClient.cpp is compiled into the harness.
struct SymphonyUserClient_IVars;
class SymphonyUserClient : public IOUserClient {
public:
    using super = IOUserClient;
    bool init() override;
    void free() override;
    kern_return_t ExternalMethod(uint64_t selector, IOUserClientMethodArguments *arguments,
                                 const IOUserClientMethodDispatch *dispatch, OSObject *target, void *reference);
    void SetDriver(SymphonyThunderbridge *driver);
    SymphonyUserClient_IVars *ivars = nullptr;
};
#else
class SymphonyUserClient : public IOUserClient {
public:
    void SetDriver(SymphonyThunderbridge *) {}
};
#endif
class SymphonyClockSelectorControl : public IOUserAudioSelectorControl {
public:
    void SetDriver(SymphonyThunderbridge *) {}
};
class SymphonyOpticalControl : public IOUserAudioSelectorControl {
public:
    void SetDriver(SymphonyThunderbridge *) {}
    void SetBoard(uint32_t) {}
};
class SymphonyPortSourceControl : public IOUserAudioSelectorControl {
public:
    SymphonyPortSourceControl() { gHostAudio.portSources.push_back(this); }
    void SetDriver(SymphonyThunderbridge *) {}
};
class SymphonyPhantomControl : public IOUserAudioBooleanControl {
public:
    SymphonyPhantomControl() { gHostAudio.phantoms.push_back(this); }
    void SetDriver(SymphonyThunderbridge *) {}
    void SetChannel(uint32_t) {}
};
// The MicPre DAW controls: the real Source/*.cpp is compiled when present.
struct SymphonyPhaseControl_IVars;
class SymphonyPhaseControl : public IOUserAudioBooleanControl {
    using super = IOUserAudioBooleanControl;
    SymphonyPhaseControl_IVars *ivars = nullptr;
public:
    SymphonyPhaseControl() { gHostAudio.micPrePhases.push_back(this); }
    bool init(IOUserAudioDriver *, bool, bool, IOUserAudioObjectPropertyElement,
              IOUserAudioObjectPropertyScope, IOUserAudioClassID) override;
    void free() override;
    kern_return_t HandleChangeControlValue(bool) override;
    void SetDriver(SymphonyThunderbridge *);
    void SetChannel(uint32_t);
};
struct SymphonyHighPassControl_IVars;
class SymphonyHighPassControl : public IOUserAudioSelectorControl {
    using super = IOUserAudioSelectorControl;
    SymphonyHighPassControl_IVars *ivars = nullptr;
public:
    SymphonyHighPassControl() { gHostAudio.micPreHighPasses.push_back(this); }
    bool init(IOUserAudioDriver *, bool, IOUserAudioObjectPropertyElement,
              IOUserAudioObjectPropertyScope, IOUserAudioClassID) override;
    void free() override;
    kern_return_t HandleChangeSelectedValues(const IOUserAudioSelectorValue *, size_t) override;
    void SetDriver(SymphonyThunderbridge *);
    void SetChannel(uint32_t);
};
struct SymphonyInputTypeControl_IVars;
class SymphonyInputTypeControl : public IOUserAudioSelectorControl {
    using super = IOUserAudioSelectorControl;
    SymphonyInputTypeControl_IVars *ivars = nullptr;
public:
    SymphonyInputTypeControl() { gHostAudio.micPreInputTypes.push_back(this); }
    bool init(IOUserAudioDriver *, bool, IOUserAudioObjectPropertyElement,
              IOUserAudioObjectPropertyScope, IOUserAudioClassID) override;
    void free() override;
    kern_return_t HandleChangeSelectedValues(const IOUserAudioSelectorValue *, size_t) override;
    void SetDriver(SymphonyThunderbridge *);
    void SetChannel(uint32_t);
};
struct SymphonyMicGainControl_IVars;
class SymphonyMicGainControl : public IOUserAudioLevelControl {
    using super = IOUserAudioLevelControl;
    SymphonyMicGainControl_IVars *ivars = nullptr;
public:
    SymphonyMicGainControl() { gHostAudio.micGains.push_back(this); }
    bool init(IOUserAudioDriver *, bool, float, IOUserAudioLevelControlRange,
              IOUserAudioObjectPropertyElement, IOUserAudioObjectPropertyScope, IOUserAudioClassID) override;
    void free() override;
    kern_return_t HandleChangeDecibelValue(float) override;
#ifdef TRACE_HAVE_MIC_GAIN_SCALAR
    kern_return_t HandleChangeScalarValue(float) override;
#endif
    void SetDriver(SymphonyThunderbridge *);
    void SetChannel(uint32_t);
};

/*
 * MaestroVolumeProxy — XPC bridge + audio forwarder for sandboxed AudioServerPlugin.
 *
 * The AudioServerPlugin runs in com.apple.audio.Core-Audio-Driver-Service.helper,
 * a sandboxed process that:
 *   - Cannot open UNIX domain sockets in /var/run/  (blocked)
 *   - Cannot run HAL AudioUnits targeting other devices (circular coreaudiod dependency)
 *   - CAN use XPC/Mach IPC  (explicitly allowed by sandbox)
 *
 * This daemon (running outside the sandbox) does three things:
 *   1. Accepts XPC connections from the ASP
 *   2. Forwards volume/mute → Apogee daemon UNIX socket (hardware control)
 *   3. Handles audio forwarding: allocates shared memory, sends it to the ASP,
 *      then reads audio out of that shared ring buffer via a HAL output AudioUnit
 *      targeting the real USB Symphony IO device.
 *
 * XPC protocol (ASP → proxy):
 *   { "command": "setAttenuation",    "attenuation": <uint64> }   0–64 dB
 *   { "command": "setMute",           "muted":       <bool>   }
 *   { "command": "requestAudioShmem"                           }   → proxy replies
 *
 * XPC protocol (proxy → ASP reply):
 *   { "command": "audioShmem", "shmem": <xpc_shmem> }
 *   { "command": "volumeState", "attenuation": <uint64>, "muted": <bool> }
 *
 * Audio shared memory (MaestroAudioShm — see Drivers/Shared/MaestroAudioShm.h):
 *   A clock anchor we publish from the render callback, plus a buffer INDEXED BY
 *   HARDWARE SAMPLE TIME rather than a head/tail FIFO. The plugin slaves its
 *   virtual clock to our anchor and writes each buffer at the slot its own
 *   timestamp maps to, so the added latency is a constant we choose.
 *
 * Install: /usr/local/bin/MaestroVolumeProxy  (see install.sh)
 * LaunchDaemon: com.danielraffel.Maestro.volumeproxy.plist
 */

#include <xpc/xpc.h>
#include <os/log.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <time.h>
#include <sys/stat.h>
#include <string.h>
#include <stdint.h>
#include <inttypes.h>
#include <ctype.h>
#include <fcntl.h>
#include <dirent.h>
#include <mach/mach_time.h>

#include "MaestroAudioShm.h"
#include "USBProtectionAuthority.h"
#include <stdlib.h>
#include <signal.h>
#include <errno.h>
#include <stdatomic.h>
#include <pthread.h>
#include <stdio.h>
#include <math.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <CoreAudio/CoreAudio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/IOMessage.h>

/* Logging macros: write to both os_log AND stderr (→ /tmp/MaestroVolumeProxy.log).
   os_log alone doesn't appear in the log file because LaunchDaemons redirect
   stdout/stderr to the file, but os_log uses a separate logging subsystem.

   Every stderr line carries a wall-clock timestamp. os_log supplies its own, but
   the file is the copy anyone actually reads, and without a timestamp it cannot
   answer the only question that matters during a glitch report: WHEN. A 437 MB
   untimestamped log was unable to date a run of five AudioUnit rebuilds against
   anything the user did (2026-09-12) -- the events were all there and all
   useless. Timestamps are cheap; being unable to correlate is not. */

/* Wall-clock stamp for one log line, as "HH:MM:SS.mmm".
 *
 * Called from the realtime render thread (the render heartbeat below), so the
 * seconds field -- the only part that needs localtime_r, which takes a lock and
 * may touch the timezone file -- is computed once per second and reused. The
 * per-call work is then a clock_gettime and three digits of arithmetic. The
 * buffer is thread-local because the render thread and the daemon queue both
 * log, and a shared one would interleave halves of two stamps.
 */
static inline const char *log_stamp(void) {
    static _Thread_local char  buf[20];
    static _Thread_local time_t cachedSec = 0;
    static _Thread_local char  cachedHMS[9] = "00:00:00";
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    if (ts.tv_sec != cachedSec) {
        struct tm tmv;
        localtime_r(&ts.tv_sec, &tmv);
        strftime(cachedHMS, sizeof(cachedHMS), "%H:%M:%S", &tmv);
        cachedSec = ts.tv_sec;
    }
    snprintf(buf, sizeof(buf), "%s.%03d", cachedHMS, (int)(ts.tv_nsec / 1000000));
    return buf;
}

#define LOG(fmt, ...) do { \
    os_log_info(sLog, fmt, ##__VA_ARGS__); \
    fprintf(stderr, "%s [proxy] " fmt "\n", log_stamp(), ##__VA_ARGS__); \
    fflush(stderr); \
} while (0)

/* Lines a report must still hold hours later. os_log_info lines leave the
   system log within minutes; the default level is stored. The text is built
   here so that a string argument is not redacted there. */
#ifndef KEPT_LOG_LINE
#define KEPT_LOG_LINE(text) os_log(sLog, "%{public}s", text)
#endif
#define LOG_KEEP(fmt, ...) do { \
    char keptLine[512]; \
    snprintf(keptLine, sizeof keptLine, fmt, ##__VA_ARGS__); \
    KEPT_LOG_LINE(keptLine); \
    fprintf(stderr, "%s [proxy] %s\n", log_stamp(), keptLine); \
    fflush(stderr); \
} while (0)

/* Verbose gate for recurring/periodic diagnostics (e.g. the per-render heartbeat).
   On when the MAESTRO_PROXY_DEBUG environment variable is set (any value), off
   otherwise. The launch plist (com.danielraffel.Maestro.volumeproxy.plist) sets
   it to 1 for the beta, so beta helpers log these lines; drop it there for a
   release. Read once at startup in main(); never touched from the real-time
   audio render thread. */
static int sVerbose = 0;

/* Latency tuning: the IO buffer this process asks of the USB device, and the
   slack and floor of the ring delay D (maestro_shm_compute_delay_tuned). Zero
   means the built-in default. Set by "setLatencyTuning"; read when the audio
   output starts. */
static uint32_t gTuneBufferFrames = 0;
static uint32_t gTuneJitterMargin = 0;
static uint32_t gTuneMinDelay     = 0;
/* The defaults since 0.9.23: a 32-frame IO buffer on the USB device, slack 50
   and floor 64, so D = 2*32 + 14 - 64 + 50 = 64 frames (1.3 ms at 48 kHz).
   Measured with a DAW-like player at a 32-frame buffer and every core busy
   (Tools/latency-sweep.swift --player, 2026-11-22): no late write, worst
   headroom 106 frames at D = 64; with afplay's large buffer, 293. Measured on a Symphony I/O over USB at 48 kHz
   (2026-11-22, Tools/latency-sweep.swift): no late write and at least 417
   frames of headroom with every core busy; 64/64/64 also held (350). The
   reported latency of "Maestro USB" goes from 39.0 ms to 20.3 ms. Before:
   the device's own 512-frame buffer, 256 slack, 512 floor. */
#define DEFAULT_IO_BUFFER_FRAMES 32u
#define DEFAULT_JITTER_MARGIN    50u
#define DEFAULT_MIN_DELAY        64u
/* The defaults were measured at 48 kHz. Above it they are scaled with the
   rate, so the IO cycle, the slack and the floor keep the same time (64
   frames at 48 kHz, 128 at 96, 256 at 192: 1.3 ms at each). Values set
   with setLatencyTuning are used as given. */
static uint32_t default_scaled_for_rate(uint32_t frames48k, double rate)
{
    if (!(rate > 48000.0)) return frames48k;
    return (uint32_t)((double)frames48k * rate / 48000.0 + 0.5);
}
/* Worst headroom (frames the plugin had written beyond what we read) since the
   output last started or the tuning changed; negative = audio was read before
   it was written, i.e. a dropout. Written on the render thread only. */
static _Atomic int64_t gWorstHeadroom = INT64_MAX;

/* Second, louder tier: per-XPC-message tracing, off unless MAESTRO_PROXY_TRACE
 * is set. Read once at startup in main().
 *
 * Two gates rather than one because the two kinds of diagnostic differ by nearly
 * three orders of magnitude in rate, and lumping them together makes the useful
 * one unaffordable:
 *
 *   sVerbose (MAESTRO_PROXY_DEBUG)  the render heartbeat, ~1 line / 10 s.
 *                                   A health check. SHIPS ON, in the launchd
 *                                   plist, and should -- it is what identifies a
 *                                   starved ring, and it is how the AudioUnit
 *                                   rebuild storm of 2026-09-12 was read back.
 *
 *   sTrace   (MAESTRO_PROXY_TRACE)  one line per incoming XPC message, ~60 Hz
 *                                   for as long as the app's window is open.
 *                                   A trace. Ships OFF.
 *
 * Gating the 60 Hz sites behind MAESTRO_PROXY_DEBUG was therefore not a fix at
 * all: the plist sets that variable, so the firehose kept flowing on every
 * install. Errors use neither gate -- a failure that only appears when someone
 * thought to set an environment variable beforehand is a failure nobody sees.
 */
static int sTrace = 0;
#define LOG_V(fmt, ...) do { if (sTrace) { LOG(fmt, ##__VA_ARGS__); } } while (0)

#define LOG_ERR(fmt, ...) do { \
    os_log_error(sLog, fmt, ##__VA_ARGS__); \
    fprintf(stderr, "%s [proxy] ERROR: " fmt "\n", log_stamp(), ##__VA_ARGS__); \
    fflush(stderr); \
} while (0)

/* ── Constants ─────────────────────────────────────────────────────────── */

#define SOCKET_PATH  "/var/run/com.apogee.symphonyIOUSBDaemon/Socket"
#define MAGIC        0x4D4C4E4Bu  /* "MLNK" little-endian */
#define MAX_PACKET   4096u

/* MaestroLink object types */
#define OBJ_RESPONSE         2u
#define OBJ_REGISTRATION     3u
#define OBJ_GET_PROPERTY     4u
#define OBJ_SET_PROPERTY     5u
#define OBJ_PROP_CHANGED     6u

/* MaestroLink message types */
#define MSG_REGISTRATION     0x01u
#define MSG_SET_PROPERTY     0x03u
#define MSG_GET_PROPERTY     0x05u

/* Priority levels */
#define PRI_REGISTER         4u
#define PRI_SET              2u

/* Apogee property selectors (FourCC) */
#define PROP_OUTPUT_LEVEL    0x41456C33u  /* 'AEl3' */
#define PROP_OUTPUT_MUTE     0x41456D33u  /* 'AEm3' */

/* USB Symphony IO CoreAudio UID */
#define USB_DEVICE_UID \
    "AppleUSBAudioEngine:Apogee:Symphony I/O : USB Audio:2100000:1,2"

static const char kDeviceUID[] =
    "AppleUSBAudioEngine:Apogee:Symphony I/O : USB Audio:2100000:1,2";
static const char kBundleID[]  = "com.danielraffel.Maestro.volumeproxy";

/* ── Direct USB hardware control ───────────────────────────────────────── */
/*
 * On macOS 26, the Apogee daemon can't detect USB devices because usbaudiod
 * replaces AppleUSBAudio.kext and no AppleUSBAudioStream IOKit nodes exist.
 * We bypass the daemon entirely and send USB vendor EP0 commands directly.
 *
 * The Symphony IO has an FPGA routing matrix that must be configured before
 * audio reaches the DAC.  Without setAudioRoute() calls, USB audio frames
 * arrive at the XMOS controller but have no path to the DAC outputs.
 */

#define APOGEE_VID      0x0C60u
#define SYMPH_IO_PID    16u

/* Vendor command codes (from SymphonyIOVendorSpecific.h) */
#define VCMD_HEADPHONE_VOL   0x23u   /* nValue = headphone index (0 = HP1, 1 = HP2); 1 byte, attenuation in dB */
#define VCMD_HEADPHONE_MUTE  0x24u   /* nValue = headphone index; 1 byte, 0 = unmuted, 1 = muted */
#define VCMD_SPEAKER_MODE    0x25u
#define VCMD_SPEAKER_VOL     0x26u
#define VCMD_SPEAKER_MUTE    0x27u
#define VCMD_AUDIO_ROUTING   0x31u
#define VCMD_OPTICAL_FORMAT  0x34u   /* ADAT/SMUX (0) vs SPDIF (1) per IOBoard */
#define VCMD_CLOCK_MODE      0x50u
#define VCMD_RESET_ROUTING   0xC2u   /* ResetToDefaultRouting */
#define VCMD_PREF_LOAD_LOCK  0xDDu   /* PreferenceLoadLock — XMOS mute handshake */

/* Routing enums (from SymphonyIORouting.h / SymphonyIOMainFPGA.h) */
#define ROUTE_SRC_USB(n)     (0xC0u + (n))  /* eSymphonyIORoutingSource_FromP2Pch0..15 */
#define ROUTE_DST_IO0(ch)    (0x20u + (ch)) /* IOBoard0 ch0..15 (Line 1-8, ADAT 1-8); ch0/1 = DAC L/R */
#define ROUTE_DST_IO1(ch)    (0x30u + (ch)) /* IOBoard1 ch0..15 (ADAT 9-24) */
#define ROUTE_SRC_NONE       0xECu   /* Digital silence (null route) */
#define ROUTE_DST_HP(n)      (0xE0u + (n))  /* Headphone 1 L/R (224/225), Headphone 2 L/R (226/227) */
#define ROUTE_SRC_IS_MIXER(s) ((s) >= 0x40u && (s) < 0x80u) /* Mixer 1 out 64/65, Mixer 2 out 96/97 */

/* What Maestro asks with the "helperVersion" XPC command. 2: every configure
   leaves every audible destination (both I/O boards and both headphones) on a
   direct source, and no mixer strip is muted or unmuted by the helper. 3: the
   "setMonitorOutput" command (which output the volume and mute of
   "Maestro USB" move). 4: keeps both headphones for one USB unit, restores
   them under PreferenceLoadLock, and binds headphone observations and
   connect mutes to its instance and configure. 5: the optional background
   front-panel follow setting and poll. 6: app-owned configure unlock.
   7: signed publication of mixer-fed stereo pairs. 8: control-only USB.
   9: signed restore-plan storage. 10–11: earlier replay protocols.
   12: deferred replay after unlock and settle. 13: preserves held routes
   and digital format across app restores and reports replay gate failures.
   14: signed HD clients can read the clock source in parameter updates.
   16: signed clients can list and choose a control-only unit.
   17: signed peers can request two independently addressed units.
   18: signed control-only clients can read FPGA versions.
   A helper from before the version command does not answer it at all. */
#define MAESTRO_HELPER_VERSION 18u

/* The "getProperty" status for "no unit is open" (XPCDeviceConnection
   helperStatusUnitNotOpen). Any other failure is -1. */
#define HELPER_STATUS_UNIT_NOT_OPEN (-2)
/* The front-panel follow poll has already recorded this headphone as
   unmuted since the last app seed.  The connect-time safety mute must not
   undo that newer observation. */
#define HELPER_STATUS_FOLLOW_UNMUTED (-6)

/* ── Which output the volume and mute of "Maestro USB" move ─────────────── */
/* The original's "Audio Output" choice for the keyboard volume
   (eSymphonyIO_MonitorOutput, og_source/symphonymk1/ext/SymphonyIO/generic/
   Products/SymphonyIO/SymphonyIOVendorSpecific.h:977-982): Speakers by default
   (og_source/symphonymk1/ext/maestrolink/Software/SymphonyIO.cpp:131). A
   volume set went to the chosen output's attenuation and a mute to its mute
   (SymphonyIO.cpp:2239-2276, :2345-2395); with Speakers chosen and the speaker
   mode Off (Line) the volume set was ignored (:2345-2351) and the mute still
   set the speaker mute. */
#define MONITOR_OUTPUT_SPEAKERS 1u
#define MONITOR_OUTPUT_HP1      2u
#define MONITOR_OUTPUT_HP2      3u

typedef struct {
    bool     send;      /* false: the key does nothing */
    uint8_t  request;   /* vendor command */
    uint32_t nValue;    /* headphone index for 0x23/0x24, else 0 */
} MonitorKeyWrite;

static bool monitor_output_valid(uint32_t output)
{
    return output >= MONITOR_OUTPUT_SPEAKERS && output <= MONITOR_OUTPUT_HP2;
}

/* What a volume key (mute = false) or the mute key (mute = true) writes. */
static MonitorKeyWrite monitor_key_write(uint32_t output, bool lineMode, bool mute)
{
    MonitorKeyWrite w = { false, 0, 0 };
    if (output == MONITOR_OUTPUT_HP1 || output == MONITOR_OUTPUT_HP2) {
        w.send = true;
        w.request = (uint8_t)(mute ? VCMD_HEADPHONE_MUTE : VCMD_HEADPHONE_VOL);
        w.nValue = output - MONITOR_OUTPUT_HP1;
    } else if (mute || !lineMode) {
        /* In Line mode the volume set is ignored (SymphonyIO.cpp:2345-2351);
           the mute is still the speaker's (:2239-2251 has no mode check). */
        w.send = true;
        w.request = (uint8_t)(mute ? VCMD_SPEAKER_MUTE : VCMD_SPEAKER_VOL);
    }
    return w;
}

/* What a configure or a recovery writes to put the kept level and mute back
   on the chosen output. The speakers get theirs in Line mode too, as every
   configure wrote it before there was a choice. */
static MonitorKeyWrite monitor_restore_write(uint32_t output, bool mute)
{
    return monitor_key_write(output, false, mute);
}


/* The default table for configure: each audible destination from a USB
   playback channel, none from a mixer.
     IOBoard0 ch0-15 and IOBoard1 ch0-15 <- USB 1-16 (see step 4 / 4b below);
     Headphone 1 and 2 <- USB 1-2, the firmware's own power-on default
     (og_source/symphonymk1/ext/SymphonyIO/Software/XMOS/SymphonyIO/src/XMOS/
     XCore/Core3/MainFPGAThread/SymphonyIOAudioRouteManager/
     SymphonyIOAudioRouteManager.cpp:389-397: "Software output 1&2 to
     headphone1 & headphone2").
   The unit keeps its routing until it is power-cycled, so a headphone an
   earlier Maestro pointed at a mixer would otherwise stay there while Maestro
   writes that mixer's strips. Maestro writes the saved headphone source after
   this, once the mixer it follows (if any) is set. */
#define DIRECT_ROUTE_COUNT 36u
static unsigned direct_route_table(uint8_t table[DIRECT_ROUTE_COUNT][2])
{
    unsigned n = 0;
    for (unsigned ch = 0; ch <= 15; ch++, n++) {
        table[n][0] = (uint8_t)ROUTE_DST_IO0(ch); table[n][1] = (uint8_t)ROUTE_SRC_USB(ch);
    }
    for (unsigned ch = 0; ch <= 15; ch++, n++) {
        table[n][0] = (uint8_t)ROUTE_DST_IO1(ch); table[n][1] = (uint8_t)ROUTE_SRC_USB(ch);
    }
    for (unsigned ch = 0; ch <= 3; ch++, n++) {
        table[n][0] = (uint8_t)ROUTE_DST_HP(ch); table[n][1] = (uint8_t)ROUTE_SRC_USB(ch & 1u);
    }
    return n;
}
static IOUSBDeviceInterface245 **gUSBDev = NULL;
static uint64_t gUSBRegistryID;  /* Enumeration opened by gUSBDev; 0 = unknown. */

typedef struct {
    /* This EP0 handle is never installed as gUSBDev. The audio recovery,
       configure, volume, power and timer paths cannot transfer to it. */
    IOUSBDeviceInterface245 **dev;
    uint64_t registryID;
    _Atomic uint16_t pid;
    uint64_t identity, token;
    char firmware[16];
    uint8_t cards[2]; /* verified slot reads for this enumeration */
    struct { bool attempted, valid; uint8_t bytes[3]; } fpga[3];
    uint64_t openedNs, retryAt, metadataRetryAt;
    unsigned retrySeconds;
    /* Discovery log state for one control-only enumeration (registry entry). */
    unsigned openFailures, readAttempts;
    bool openFailureLogged, openLogged, openRecoveryLogged;
    bool failureLogged;
    unsigned slowLogged;
    bool hpVerified, lastReplyWasHP;
    int lastReplyByte, lastWriteByte;
    /* A NULL owner means the original synchronous gQueue path. A worker
       keeps this storage (including PID and registry ID) until close ack.
       Retirement invalidates that entire generation, including queued work. */
    dispatch_queue_t worker;
    _Atomic bool retiring;
    unsigned admitted; /* worker operations queued or running, under the status lock */
    uint64_t refusals, attachment;
    unsigned logSlot; /* physical order, retained through detach */
    _Atomic bool retrying;
} ControlOnlySession;
static ControlOnlySession gControl = { .lastReplyByte = -1, .lastWriteByte = -1 };

static ControlOnlySession gSecond;
static ControlOnlySession *const controlSlots[] = { &gControl, &gSecond };
static _Atomic bool gPairActive;  /* includes retry and drain, even without a token */
static bool gPairSleeping, gPairStopping, gResumeAudio;  /* gQueue */
static _Atomic bool gControlAudioPresent;

static bool pair_active(void)
{
    return gPairActive;
}

static bool control_retiring(const ControlOnlySession *session)
{
    return session->retiring;
}

static bool control_reserved(void)
{
    return pair_active() || gControl.pid;
}

typedef struct {
    uint64_t registryID;
    uint32_t locationID;
    uint16_t productID;
} ControlOnlyUnit;
#define CONTROL_ONLY_UNIT_LIMIT 4u
#define CONTROL_WAITING_LIMIT 32u
static ControlOnlyUnit gControlUnits[CONTROL_ONLY_UNIT_LIMIT];
static unsigned gControlUnitCount;
/* Protected by gControlStatusLock. Peer generations count only interest
   in this exact set. gPairActive separately covers workers still draining. */
static ControlOnlyUnit gPairUnits[2];
static _Atomic uint64_t gPairGeneration;
static uint64_t gAttachment, gCurrentID;
static unsigned gPairPeers;
static bool gPairConfirmed, gKeepSurvivor;
/* Peer queues record choices under gControlStatusLock. gQueue owns
   discovery. A new enumeration at the chosen USB location inherits the choice. */
static ControlOnlyUnit gControlChoice;
static uint64_t gControlChoiceGeneration;
static uint64_t gHelperStartNs;  /* 0 until main has logged the start line */
static unsigned gRegistryLineMinute;  /* last minute after start considered */
static pthread_mutex_t gControlStatusLock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t gRefusalCount;
static xpc_object_t gRefusals; /* counts by command and opcode since launch */
static bool reconcile_control_only_usb(ControlOnlySession *session, bool periodicTick);
static void repeat_registry_line_while_absent(void);

static os_log_t sLog;

/* ── Volume/mute state cache ──────────────────────────────────────────── */
/* Cached so we can restore correct levels after USB recovery instead of
   falling back to configure_fpga_routing()'s hardcoded 20dB default.
   Persisted to disk so state survives proxy restarts. */
static uint8_t  gCachedAttenuation = 20;  /* safe default: -20 dB */
static bool     gCachedMuted       = false;
static bool     gHasReceivedVolume = false; /* true after first ASP setAttenuation */
typedef struct {
    uint8_t attenuation;
    bool levelKnown;
    bool muted;
    bool muteKnown;
    bool followLevelChanged;
    bool followMuteChanged;
} HeadphoneState;

typedef struct {
    uint64_t identity;  /* 0 means none */
    HeadphoneState outputs[2];
} HeadphoneBlock;

static HeadphoneBlock gHeadphones;
static uint64_t gUnitIdentity; /* believed identity of the open USB handle */
static uint8_t gReadinessReply, gIdentityResetReply;
static bool gHeadphoneRestoreReady; /* 0xDB has left WaitForInit on this configure */
static uint8_t gHeadphoneLevelVerified[2];
static uint8_t gHeadphoneMuteVerified[2];
static bool gHeadphoneLevelRestorePending[2];
static bool gHeadphoneMuteRestorePending[2];
static bool gHeadphoneLevelChanged[2];
static bool gHeadphoneMuteChanged[2];
static bool gVolumeStateDirty;
static bool gVolumeSaveScheduled;
static uint64_t gHelperInstance;
static uint64_t gConfigureCount, gOpenedAtNs;
static AudioObjectID gReplayAudioDevice;
static const char *gReplayState = "none", *gReplayReason;
static bool gReplayActive, gConfigureTableComplete;
static uint64_t gReplayDue;
static unsigned gReplayRemainingMs;
static void stop_replay(const char *reason)
{
    if (!gReplayActive) return;
    gReplayActive = false;
    gReplayReason = reason;
    gReplayState = "stopped";
    LOG("Restore plan stopped: %s",reason);
}
static xpc_connection_t gAudioPluginPeer; /* retained only for the current audio ring client */
extern dispatch_queue_t gQueue;
/* The output the cached level and mute belong to (MONITOR_OUTPUT_*), set by
   Maestro with "setMonitorOutput", and whether the speaker mode Maestro last
   wrote is Off (Line). Both are kept with the volume. */
static uint32_t gMonitorOutput     = MONITOR_OUTPUT_SPEAKERS;
static bool     gSpeakerLineMode   = false;
/* The speaker's own level and mute are global as in 0.9.35. Kept apart
   while a headphone is the
   chosen output: they stay the first two numbers of the state file, which is
   all an older helper reads (and writes to the speakers), and they are what
   a configure puts back on the speakers. gHasSpeakerLevel: they were set by a
   key, by Maestro, or read from a file; not the built-in 20 dB. */
static uint8_t  gSpeakerAttenuation = 20;
static bool     gSpeakerMuted       = false;
static bool     gHasSpeakerLevel    = false;
static bool     gHasSpeakerMute     = false;
/* After "setMonitorOutput" the Mac's volume control still holds the level of
   the output chosen before, until Maestro has set it to the new output's.
   Until then (or until the wait runs out) a volume set louder than the new
   output's own level, or an unmute, is not kept and not sent: a key pressed
   in that moment would otherwise carry the old output's level to the new one. */
#define SLIDER_WAIT_NS (3ull * NSEC_PER_SEC)
static uint64_t gVolumeWaitUntilNs = 0;
static uint64_t gMuteWaitUntilNs   = 0;
/* The start-up guard is separate from the three-second output handoff wait.
   Apogee's first-set protection (SymphonyIO.cpp:1160-1163, :2310-2339)
   expires on its timer and must not be closed by the plug-in's echo. */
static uint64_t gStartupVolumeWaitUntilNs = 0;
static uint64_t gStartupMuteWaitUntilNs   = 0;
/* Optional background front-panel follow. These values are owned by the
   helper's single state file and all access happens on gQueue. */
static bool gFollowFrontPanel = false;
static bool gFollowFrontPanelEverEnabled = false;
static uint64_t gFollowPollBackoffUntilNs = 0;
static uint64_t gFollowPollBackoffNs = NSEC_PER_SEC;
static _Atomic(uint64_t) gLastAppCommandNs = 0;
static uint64_t gFollowHelperStartNs = 0;
static _Atomic(bool) gFollowFrontPanelReply = false;
static dispatch_source_t gFollowFrontPanelTimer = NULL;
static xpc_connection_t *gAppPeers = NULL;
static size_t gAppPeerCount = 0;
static size_t gAppPeerCapacity = 0;
static bool gAppPeerOverflow = false;
typedef struct {
    xpc_connection_t peer;
    bool appOnlySeen;
    bool pluginHandshakeSeen;
    bool plugin;
    bool holdUnlockForRestore;
} PeerRecord;
static PeerRecord *gPeerRecords = NULL;
static size_t gPeerRecordCount = 0;
static size_t gPeerRecordCapacity = 0;
static bool gHeadphoneLevelFollowChanged[2];
static bool gHeadphoneMuteFollowChanged[2];
static bool gSpeakerModeKnown = false;
static bool gLockedForPower = false;
static bool gPowerLockRequested;
static unsigned gPowerLockGeneration;
/* gQueue owns the obligation and its timer. A handle may come and go. */
static bool gUnlockOwed;
static uint64_t gUnlockDueNs;
static bool gUnlockReleaseAsked;
static dispatch_source_t gUnlockTimer;
/* Until when an unlock owed by configure waits for audio to start, even with
   no enrolled app. 0 when no such wait is running. */
static uint64_t gUnlockSettleUntilNs;
#define RESTORE_UNLOCK_DEADLINE_NS (8ull * NSEC_PER_SEC)
/* 2026-12-20: three times (two units, 0.9.58 and 0.9.59) a unit that had just
   come up in USB Audio mode was unlocked by configure, audio started about
   90 ms later, and Maestro's first clock read (0x51) 70-320 ms after that
   got 0xE00002ED; endpoint 0 never answered again until the unit was
   switched off and on. Each time Maestro connected about half a second
   before configure's unlock and its restore enrollment arrived too late.
   When the enrollment was in time the unit stayed locked while audio
   started, a read 1 ms after the start was answered, and the unlock 8 s
   later was harmless. So a slow configure never unlocks a unit just before
   its audio starts: the unlock waits until audio has run this long, and an
   app that enrolls meanwhile gets the usual restore hold. */
#define START_UNLOCK_SETTLE_NS (2ull * NSEC_PER_SEC)
/* Configure normally takes about 0.2 s; at the three failures it took 3.5 s. */
#define START_SLOW_CONFIGURE_NS (1ull * NSEC_PER_SEC)
#define RESTORE_UNLOCK_TICK_NS NSEC_PER_SEC

static void service_owed_unlock(void);

static void clear_owed_unlock(const char *reason, bool released)
{
    if (!gUnlockOwed) return;
    if (released) {
        const uint64_t held = clock_gettime_nsec_np(CLOCK_MONOTONIC) -
                              (gUnlockDueNs - RESTORE_UNLOCK_DEADLINE_NS);
        LOG("Restore unlock hold released (%s), held %llu ms", reason,
            (unsigned long long)(held / NSEC_PER_MSEC));
    }
    gUnlockOwed = false;
    gUnlockDueNs = 0;
    gUnlockSettleUntilNs = 0;
    gUnlockReleaseAsked = false;
    if (gUnlockTimer) {
        dispatch_source_cancel(gUnlockTimer);
        dispatch_release(gUnlockTimer);
    }
    gUnlockTimer = NULL;
}

/* What the app is told: a release it asked for counts as done while only
   the start settle (START_UNLOCK_SETTLE_NS) still delays the write. */
static bool unlock_owed_to_app(void)
{
    return gUnlockOwed && !(gUnlockReleaseAsked &&
                            clock_gettime_nsec_np(CLOCK_MONOTONIC) < gUnlockSettleUntilNs);
}

static bool app_requested_restore_hold(void)
{
    for (size_t i = 0; i < gPeerRecordCount; i++)
        if (!gPeerRecords[i].plugin && gPeerRecords[i].holdUnlockForRestore) return true;
    return false;
}

static void reset_follow_unit_state(void)
{
    memset(gHeadphoneLevelFollowChanged, 0, sizeof gHeadphoneLevelFollowChanged);
    memset(gHeadphoneMuteFollowChanged, 0, sizeof gHeadphoneMuteFollowChanged);
    /* The 0.9.36 helper retained the speaker mode across configure and close.
       Follow mode needs a fresh live read, so only that mode forgets it at a
       unit boundary. */
    if (gFollowFrontPanel) {
        gSpeakerModeKnown = false;
        /* Keep the last known/persisted mode while the fresh read is unknown.
           Volume-key writes use this value until the live mode settles. */
    }
    gFollowPollBackoffUntilNs = 0;
    gFollowPollBackoffNs = NSEC_PER_SEC;
}

static void clear_followed_change_flags(void)
{
    memset(gHeadphoneLevelFollowChanged, 0, sizeof gHeadphoneLevelFollowChanged);
    memset(gHeadphoneMuteFollowChanged, 0, sizeof gHeadphoneMuteFollowChanged);
    for (unsigned i = 0; i < 2; i++) {
        gHeadphones.outputs[i].followLevelChanged = false;
        gHeadphones.outputs[i].followMuteChanged = false;
    }
}

/* Whether a volume (or mute) set is taken. `value` and `expected` are an
   attenuation (more is quieter) or a mute (1 is muted). `waitUntil` is 0 when
   nothing is waited for; a set equal to the chosen output's own value, or the
   wait running out, ends the wait. While waiting, a change towards quiet
   (more attenuation, mute on) is still taken: it cannot make the output
   louder than it was, and a mute the user sees as on is never dropped. Only
   louder and unmute are refused. */
static bool slider_set_admitted(uint64_t nowNs, uint64_t *waitUntil, unsigned value, unsigned expected)
{
    if (*waitUntil == 0) return true;
    if (nowNs >= *waitUntil || value == expected) { *waitUntil = 0; return true; }
    return value > expected;
}

/* A refused louder start-up restore must put the ASP's virtual control back
   on the helper's kept level. */
static bool startup_volume_refusal_should_report(uint64_t nowNs, unsigned value)
{
    /* The start-up guard ends only when its timer expires. In particular, the
       plug-in's volumeState echo must not close it before a second restore. */
    if (gStartupVolumeWaitUntilNs == 0) return false;
    if (nowNs >= gStartupVolumeWaitUntilNs) {
        gStartupVolumeWaitUntilNs = 0;
        return false;
    }
    return value < gCachedAttenuation;
}

static bool startup_mute_refusal_should_report(uint64_t nowNs, bool muted)
{
    if (gStartupMuteWaitUntilNs == 0) return false;
    if (nowNs >= gStartupMuteWaitUntilNs) {
        gStartupMuteWaitUntilNs = 0;
        return false;
    }
    return !muted && gCachedMuted;
}

static void report_volume_state(xpc_connection_t peer, bool level, bool mute)
{
    if (!peer || (!level && !mute)) return;
    xpc_object_t state = xpc_dictionary_create(NULL, NULL, 0);
    if (!state) return;
    xpc_dictionary_set_string(state, "command", "volumeState");
    if (level) xpc_dictionary_set_uint64(state, "attenuation", gCachedAttenuation);
    if (mute) xpc_dictionary_set_bool(state, "muted", gCachedMuted);
    xpc_connection_send_message(peer, state);
    xpc_release(state);
}

/* After the helper puts its kept level on the unit (start-up, a replug, a
   recovery) and when the audio plug-in connects, coreaudiod may set the
   Mac's volume control from a value it saved earlier, possibly louder. The
   original dropped the first volume set after start-up in USB mode
   (SymphonyIO.cpp:1160-1163, :2310-2339). For a few seconds only a change
   towards quiet is taken, as the card driver does in its settle window. */
#define STARTUP_WAIT_NS (5ull * NSEC_PER_SEC)
static void arm_startup_volume_window(uint64_t nowNs)
{
    const uint64_t until = nowNs + STARTUP_WAIT_NS;
    if (gStartupVolumeWaitUntilNs < until) gStartupVolumeWaitUntilNs = until;
    if (gStartupMuteWaitUntilNs < until)   gStartupMuteWaitUntilNs = until;
}

/* The cached level belongs to the speakers while they are the chosen output. */
static void note_target_level(void)
{
    if (gMonitorOutput != MONITOR_OUTPUT_SPEAKERS) return;
    gSpeakerAttenuation = gCachedAttenuation;
    gSpeakerMuted = gCachedMuted;
    gHasSpeakerLevel = gHasReceivedVolume;
}

/* A speaker level or mute Maestro wrote through the helper (0x26 / 0x27, one
   byte). Returns true when the kept speaker state changed. */
static bool note_speaker_level(uint8_t bRequest, uint32_t nValue, const uint8_t *data, uint16_t len)
{
    if (nValue != 0 || !data || len < 1) return false;
    /* With the speakers chosen for the keys, the kept level IS the speakers':
       what restore_cached_volume() replays after a recovery and what
       save_volume_state() copies back over gSpeakerAttenuation. Maestro's
       write is the level the unit now plays, so it replaces whatever the Mac's
       control last set (which could be louder, 2026-11: a linear USB volume
       mirror set -36 dB after Maestro set -52). In Line mode the keys leave
       the speakers alone and the kept level is left as it was. */
    const bool speakersChosen = gMonitorOutput == MONITOR_OUTPUT_SPEAKERS && !gSpeakerLineMode;
    if (bRequest == VCMD_SPEAKER_VOL && data[0] <= 64) {
        bool changed = !(gHasSpeakerLevel && gSpeakerAttenuation == data[0]);
        if (speakersChosen && (!gHasReceivedVolume || gCachedAttenuation != data[0])) {
            gCachedAttenuation = data[0];
            gHasReceivedVolume = true;
            changed = true;
        }
        gSpeakerAttenuation = data[0];
        gHasSpeakerLevel = true;
        return changed;
    }
    if (bRequest == VCMD_SPEAKER_MUTE) {
        const bool muted = data[0] != 0;
        bool changed = gSpeakerMuted != muted;
        if (speakersChosen && gCachedMuted != muted) {
            gCachedMuted = muted;
            changed = true;
        }
        gSpeakerMuted = muted;
        gHasSpeakerMute = true;
        return changed;
    }
    return false;
}

/*
 * Where the volume survives a reboot.
 *
 * This used to be /var/run/maestro-volume-state, and /var/run does not survive a
 * reboot -- macOS 26 clears it at boot. Measured on this Mac rather than assumed:
 * with kern.boottime at 15:03:27, `ls -laT /var/run` showed every single entry
 * created at or after 15:03:27. So the file was always absent on the first launch
 * of a session, gHasReceivedVolume was false, and configure_fpga_routing()
 * programmed its hardcoded 20 dB unmuted default over whatever the user had set.
 * Every reboot silently reset the volume.
 *
 * /Library/Application Support is durable, root-writable, and the Apple-blessed
 * home for exactly this. The old path is still read once at startup so a proxy
 * upgrade mid-session does not lose the volume the user set ten seconds ago.
 */
#define VOLUME_STATE_DIR  "/Library/Application Support/Maestro"
#define VOLUME_STATE_NAME "volume-state"
#define VOLUME_STATE_LEGACY_PATH "/var/run/maestro-volume-state"
static const char *gVolumeStateDirectory = VOLUME_STATE_DIR;

/* What the state file holds. */
typedef struct {
    unsigned speakerAttenuation;  /* 0-64 */
    bool     speakerMuted;
    bool     speakerKnown;        /* false: the two above are the built-in default */
    unsigned output;              /* MONITOR_OUTPUT_* */
    bool     line;                /* the speaker mode is Line */
    unsigned targetAttenuation;   /* the chosen output's level and mute */
    bool     targetMuted;
    HeadphoneBlock headphones;
    bool     followFrontPanel;
    bool     followFrontPanelEverEnabled;
    bool     speakerModeKnown;
    bool     speakerMuteKnown;
} VolumeState;

/* One line. The first two numbers are ALWAYS the speaker's attenuation and
   mute: a helper before version 3 reads only those and writes them to the
   speakers, so a headphone's level must never be there (a downgrade would
   put it on the speakers). Then, from version 3: the chosen output, whether
   the speaker mode is Line, the chosen output's attenuation and mute, and
   whether the speaker numbers are a level anyone set. The tagged headphone
   suffix carries an identity and the level, level-known, user mute and
   mute-known fields for each output. Follow-enabled files append the global
   option, an ever-enabled marker, the known speaker-mode bit, and the
   independent speaker-mute-known bit. Old files omit those suffixes. */
static int format_volume_state(char *buf, size_t size, const VolumeState *st)
{
    char identity[32] = "none";
    if (st->headphones.identity)
        snprintf(identity, sizeof identity, "%" PRIu64, st->headphones.identity);
    const HeadphoneState *hp = st->headphones.outputs;
    /* Never for a helper whose option was never on: its file is the 0.9.36
       line, byte for byte. */
    const bool appendFollow = st->followFrontPanel || st->followFrontPanelEverEnabled;
    const int base = snprintf(buf, size, "%u %d %u %d %u %d %d headphones %s %u %d %d %d %u %d %d %d",
                    st->speakerAttenuation, st->speakerMuted,
                    st->output, st->line ? 1 : 0, st->targetAttenuation, st->targetMuted ? 1 : 0,
                    st->speakerKnown ? 1 : 0, identity,
                    (unsigned)hp[0].attenuation, hp[0].levelKnown, hp[0].muted, hp[0].muteKnown,
                    (unsigned)hp[1].attenuation, hp[1].levelKnown, hp[1].muted, hp[1].muteKnown);
    if (base < 0 || (size_t)base >= size) return base;
    if (!appendFollow) return base + snprintf(buf + base, size - (size_t)base, "\n");
    /* The last two: a headphone's user mute was changed by a followed
       front-panel observation since Maestro last seeded it. Kept on disk so
       a helper or Mac restart before Maestro opens does not lose it. */
    return base + snprintf(buf + base, size - (size_t)base, " %d %d %d %d %d %d\n",
                           st->followFrontPanel ? 1 : 0,
                           st->followFrontPanelEverEnabled ? 1 : 0,
                           st->speakerModeKnown ? 1 : 0,
                           st->speakerMuteKnown ? 1 : 0,
                           hp[0].followMuteChanged ? 1 : 0,
                           hp[1].followMuteChanged ? 1 : 0);
}

static size_t state_token(const char **text, const char **token)
{
    while (isspace((unsigned char)**text)) ++*text;
    *token = *text;
    while (**text && !isspace((unsigned char)**text)) ++*text;
    return (size_t)(*text - *token);
}

/* UINTMAX_MAX can itself be a valid identity, so invalid and absent tokens
   must be reported separately from the parsed number. */
static bool state_uint(const char **text, uint64_t limit, uint64_t *value)
{
    const char *token;
    size_t length = state_token(text, &token);
    if (length == 0 || !isdigit((unsigned char)*token)) return false;
    errno = 0;
    char *end;
    uintmax_t number = strtoumax(token, &end, 10);
    if (errno != 0 || end != *text || number > limit) return false;
    *value = (uint64_t)number;
    return true;
}

/* A file from an older helper has only the first two numbers: the output is
   then the speakers. A headphone without its own level is not taken either.
   Returns false for a line without a usable speaker attenuation and mute. */
static bool parse_volume_state(const char *text, VolumeState *st)
{
    uint64_t a, m, o, l = 0, t = 0, tm = 0, known = 0;
    if (!state_uint(&text, 64, &a) || !state_uint(&text, 1, &m)) return false;
    bool chosen = state_uint(&text, MONITOR_OUTPUT_HP2, &o) && monitor_output_valid((uint32_t)o);
    state_uint(&text, 1, &l);
    const bool targetLevel = state_uint(&text, 64, &t);
    const bool targetMute = state_uint(&text, 1, &tm);
    const char *afterKnown = text, *knownToken;
    const bool hasKnown = state_token(&afterKnown, &knownToken) != 0;
    const bool validKnown = state_uint(&text, 1, &known);
    *st = (VolumeState){0};
    st->speakerAttenuation = (unsigned)a;
    st->speakerMuted = m != 0;
    st->speakerKnown = !hasKnown || (validKnown && known != 0);
    /* A choice that cannot be read is the speakers, not in Line mode. */
    if (chosen && o != MONITOR_OUTPUT_SPEAKERS && (!targetLevel || !targetMute)) chosen = false;
    st->output = chosen ? (unsigned)o : MONITOR_OUTPUT_SPEAKERS;
    st->line = chosen && l != 0;
    const bool headphone = st->output != MONITOR_OUTPUT_SPEAKERS;
    st->targetAttenuation = headphone ? (unsigned)t : (unsigned)a;
    st->targetMuted = headphone ? tm != 0 : m != 0;
    st->speakerMuteKnown = st->speakerKnown;

    const char *tag;
    if (state_token(&text, &tag) != 10 || memcmp(tag, "headphones", 10) != 0)
        return true;
    const char *identityToken;
    const size_t identityLength = state_token(&text, &identityToken);
    bool identityValid = false;
    if (identityLength == 4 && memcmp(identityToken, "none", 4) == 0) {
        identityValid = false;
    } else {
        const char *identityText = identityToken;
        uint64_t identity = 0;
        if (!state_uint(&identityText, UINT64_MAX, &identity) || identity == 0) return true;
        identityValid = true;
        st->headphones.identity = identity;
    }
    for (unsigned i = 0; i < 2; i++) {
        uint64_t level = 0, levelKnown = 0, mute = 0, muteKnown = 0;
        const bool validLevel = state_uint(&text, 64, &level);
        state_uint(&text, 1, &levelKnown);
        const bool validMute = state_uint(&text, 1, &mute);
        state_uint(&text, 1, &muteKnown);
        st->headphones.outputs[i] = (HeadphoneState){
            .attenuation = (uint8_t)level, .levelKnown = validLevel && levelKnown,
            .muted = mute != 0, .muteKnown = validMute && muteKnown
        };
    }
    if (!identityValid) st->headphones.identity = 0;
    /* The follow suffix (helper 5): six 0/1 fields. 0.9.36 files have none.
       Fields are applied only when the first four are all present and
       valid; the two per-headphone flags are optional. Anything after the
       known fields belongs to a newer helper and is ignored. */
    uint64_t tail[6];
    size_t tailCount = 0;
    while (tailCount < sizeof tail / sizeof tail[0]) {
        const char *probe = text;
        uint64_t value = 0;
        if (!state_uint(&probe, 1, &value)) break;
        text = probe;
        tail[tailCount++] = value;
    }
    if (tailCount >= 4) {
        st->followFrontPanel = tail[0] != 0;
        st->followFrontPanelEverEnabled = tail[1] != 0;
        st->speakerModeKnown = tail[2] != 0;
        st->speakerMuteKnown = tail[3] != 0;
        if (tailCount == 6) {
            st->headphones.outputs[0].followMuteChanged = tail[4] != 0;
            st->headphones.outputs[1].followMuteChanged = tail[5] != 0;
        }
    }
    return true;
}

/* A speaker mode write Maestro sent through the helper (0x25, one byte, 0 =
   Off, the mode the Output page calls Line). Returns true when the kept
   state changed. */
static bool note_speaker_mode(uint8_t bRequest, uint32_t nValue, const uint8_t *data, uint16_t len)
{
    if (bRequest != VCMD_SPEAKER_MODE || nValue != 0 || !data || len < 1) return false;
    const bool line = data[0] == 0;
    if (line == gSpeakerLineMode && gSpeakerModeKnown) return false;
    gSpeakerLineMode = line;
    gSpeakerModeKnown = true;
    return true;
}

static int open_volume_state_directory(void)
{
    int dir = open(gVolumeStateDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir < 0) return -1;
    struct stat info;
    if (fstat(dir, &info) != 0 || info.st_uid != geteuid() || (info.st_mode & 022) != 0) {
        close(dir);
        errno = EACCES;
        return -1;
    }
    return dir;
}

/* A reader sees either the previous file or the complete new one. */
static bool replace_state_file(const char *name, const char *text, size_t length, int (^attributes)(int))
{
    if (mkdir(gVolumeStateDirectory, 0755) != 0 && errno != EEXIST) return false;
    int dir = open_volume_state_directory();
    if (dir < 0) return false;
    char temp[64];
    snprintf(temp, sizeof temp, ".%s.%ld.%08x", name, (long)getpid(), arc4random());
    int fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    int error = fd < 0 ? errno : 0;
    if (fd >= 0) {
        while (length > 0) {
            ssize_t n = write(fd, text, length);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) {
                error = n == 0 ? EIO : errno;
                break;
            }
            text += n;
            length -= (size_t)n;
        }
        if (!error && attributes && attributes(fd) != 0) error = errno ? errno : EIO;
        if (!error && fsync(fd) != 0) error = errno;
        if (close(fd) != 0 && !error) error = errno;
        if (!error && renameat(dir, temp, dir, name) != 0) error = errno;
        if (error) unlinkat(dir, temp, 0);
    }
    close(dir);
    errno = error;
    return error == 0;
}

#include "USBProtectionStore.h"

static bool save_volume_state(void)
{
    char text[160];
    note_target_level();
    const VolumeState st = { gSpeakerAttenuation, gSpeakerMuted, gHasSpeakerLevel, gMonitorOutput,
                             gSpeakerLineMode, gCachedAttenuation, gCachedMuted, gHeadphones,
                             gFollowFrontPanel, gFollowFrontPanelEverEnabled,
                             gSpeakerModeKnown, gHasSpeakerMute };
    int length = format_volume_state(text, sizeof text, &st);
    bool formatted = length >= 0 && (size_t)length < sizeof text;
    if (!formatted) errno = EOVERFLOW;
    gVolumeStateDirty = !formatted || !replace_state_file(VOLUME_STATE_NAME, text, (size_t)length, NULL);
    if (gVolumeStateDirty)
        LOG_ERR("Could not save volume state in %s: %s", gVolumeStateDirectory, strerror(errno));
    return !gVolumeStateDirty;
}

static void flush_volume_state(void)
{
    if (gVolumeStateDirty) save_volume_state();
}

/* Keep the latest level in memory immediately. One disk write per burst;
   boundary flushes and subsequent changes can retry a dirty record. */
static void schedule_volume_save(void)
{
    if (gVolumeSaveScheduled || !gQueue) return;
    gVolumeSaveScheduled = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), gQueue, ^{
        gVolumeSaveScheduled = false;
        flush_volume_state();
    });
}

/* A known unit replaces the previous unit's headphone block. Speaker state
   continues to use the single global record. */
static void select_headphone_block(uint64_t identity)
{
    if (gHeadphones.identity == identity) return;
    gHeadphones = (HeadphoneBlock){ .identity = identity };
    gVolumeStateDirty = true;
}

static void keep_headphone_state(unsigned index, bool hasLevel, uint8_t level, bool hasMute, bool muted)
{
    select_headphone_block(gUnitIdentity);
    HeadphoneState *hp = &gHeadphones.outputs[index];
    if (hasLevel && (!hp->levelKnown || hp->attenuation != level)) {
        hp->attenuation = level;
        hp->levelKnown = true;
        gVolumeStateDirty = true;
    }
    if (hasMute && (!hp->muteKnown || hp->muted != muted)) {
        hp->muted = muted;
        hp->muteKnown = true;
        gVolumeStateDirty = true;
    }
}

/* With an open handle but no believed identity, the previous block could
   describe this very unit. Once a value may have changed we cannot restore
   the old value or claim it as verified. Forget only the fields involved. */
static void forget_unidentified_headphone(unsigned index, bool level, bool mute)
{
    if (!gUSBDev || gUnitIdentity) return;
    HeadphoneState *saved = &gHeadphones.outputs[index];
    bool forgot = (level && saved->levelKnown) || (mute && saved->muteKnown);
    if (level) {
        saved->levelKnown = false;
        gHeadphoneLevelVerified[index] = false;
        gHeadphoneLevelRestorePending[index] = false;
    }
    if (mute) {
        saved->muteKnown = false;
        gHeadphoneMuteVerified[index] = false;
        gHeadphoneMuteRestorePending[index] = false;
    }
    if (forgot) {
        gVolumeStateDirty = true;
        flush_volume_state();
    }
}

/* Successful writes through setProperty or the Mac's volume control. */
static bool note_headphone_write(uint8_t request, uint32_t index, const uint8_t *data, uint16_t length)
{
    if (!gUnitIdentity || index > 1 || !data || length != 1) return false;
    if (request == VCMD_HEADPHONE_VOL && data[0] <= 64) {
        keep_headphone_state(index, true, data[0], false, false);
        gHeadphoneLevelRestorePending[index] = false;
        gHeadphoneLevelChanged[index] = true;
        if (gHeadphoneLevelFollowChanged[index] || gHeadphones.outputs[index].followLevelChanged) {
            gHeadphoneLevelFollowChanged[index] = false;
            gHeadphones.outputs[index].followLevelChanged = false;
            gVolumeStateDirty = true;
        }
    } else if (request == VCMD_HEADPHONE_MUTE && data[0] <= 1) {
        keep_headphone_state(index, false, 0, true, data[0] != 0);
        gHeadphoneMuteRestorePending[index] = false;
        gHeadphoneMuteChanged[index] = true;
        if (gHeadphoneMuteFollowChanged[index] || gHeadphones.outputs[index].followMuteChanged) {
            gHeadphoneMuteFollowChanged[index] = false;
            gHeadphones.outputs[index].followMuteChanged = false;
            gVolumeStateDirty = true;
        }
    } else return false;
    return gVolumeStateDirty;
}

/* A connect seed may be older than a passing write or front-panel change
   on this configure. It may also describe a value whose restore is pending.
   Report the latter separately so Maestro can reapply a pending mute. */
static int observe_headphone_state(unsigned index, bool hasLevel, uint8_t level,
                                   bool hasMute, bool muted, bool seed, bool followed)
{
    select_headphone_block(gUnitIdentity);
    const HeadphoneState *saved = &gHeadphones.outputs[index];
    bool changedLevel = seed && hasLevel && (gHeadphoneLevelChanged[index] || gHeadphoneLevelFollowChanged[index]);
    bool changedMute = seed && hasMute && (gHeadphoneMuteChanged[index] || gHeadphoneMuteFollowChanged[index]);
    bool pendingLevel = seed && hasLevel && gHeadphoneLevelRestorePending[index] && level < saved->attenuation;
    bool pendingMute = seed && hasMute && gHeadphoneMuteRestorePending[index] && saved->muted && !muted;
    const bool blockedFollowLevel = followed && hasLevel && gHeadphoneLevelRestorePending[index] &&
                                    level < saved->attenuation;
    const bool blockedFollowMute = followed && hasMute && gHeadphoneMuteRestorePending[index] &&
                                   saved->muted && !muted;
    bool keepLevel = changedLevel || pendingLevel || blockedFollowLevel;
    bool keepMute = changedMute || pendingMute || blockedFollowMute;
    keep_headphone_state(index, hasLevel && !keepLevel, level, hasMute && !keepMute, muted);
    if (hasLevel && !keepLevel) gHeadphoneLevelRestorePending[index] = false;
    if (hasMute && !keepMute) gHeadphoneMuteRestorePending[index] = false;
    if (seed) {
        const bool oldFollowLevel = gHeadphones.outputs[index].followLevelChanged;
        const bool oldFollowMute = gHeadphones.outputs[index].followMuteChanged;
        if (hasLevel) gHeadphoneLevelFollowChanged[index] = false;
        if (hasMute) gHeadphoneMuteFollowChanged[index] = false;
        if (hasLevel) gHeadphones.outputs[index].followLevelChanged = false;
        if (hasMute) gHeadphones.outputs[index].followMuteChanged = false;
        if ((hasLevel && oldFollowLevel) || (hasMute && oldFollowMute)) gVolumeStateDirty = true;
    } else if (followed) {
        if (hasLevel && !blockedFollowLevel) {
            gHeadphoneLevelFollowChanged[index] = true;
            gHeadphones.outputs[index].followLevelChanged = true;
        }
        if (hasMute && !blockedFollowMute) {
            gHeadphoneMuteFollowChanged[index] = true;
            gHeadphones.outputs[index].followMuteChanged = true;
        }
    } else {
        if (hasLevel) {
            gHeadphoneLevelChanged[index] = true;
            if (gHeadphoneLevelFollowChanged[index] || gHeadphones.outputs[index].followLevelChanged) {
                gHeadphoneLevelFollowChanged[index] = false;
                gHeadphones.outputs[index].followLevelChanged = false;
                gVolumeStateDirty = true;
            }
        }
        if (hasMute) {
            gHeadphoneMuteChanged[index] = true;
            if (gHeadphoneMuteFollowChanged[index] || gHeadphones.outputs[index].followMuteChanged) {
                gHeadphoneMuteFollowChanged[index] = false;
                gHeadphones.outputs[index].followMuteChanged = false;
                gVolumeStateDirty = true;
            }
        }
    }
    if (pendingLevel || pendingMute || blockedFollowLevel || blockedFollowMute) return -4;
    if (changedLevel || changedMute) return -5;
    return 0;
}

typedef struct {
    uint64_t identity, instance, configures;
} HeadphoneConfiguration;

static bool headphone_configuration_matches(HeadphoneConfiguration configuration)
{
    return gUSBDev && gUnitIdentity && configuration.identity == gUnitIdentity &&
           configuration.instance == gHelperInstance && configuration.configures == gConfigureCount;
}

/* Observations belong to one open configuration and only touch disk and
   memory. An identical note retries a dirty record after a failed save. */
static int note_headphone_state(HeadphoneConfiguration configuration, uint64_t index,
                                bool hasLevel, uint64_t level, bool hasMute, bool muted, bool seed)
{
    if (index > 1 || (!hasLevel && !hasMute) || (hasLevel && level > 64)) return -1;
    if (!headphone_configuration_matches(configuration)) {
        forget_unidentified_headphone((unsigned)index, hasLevel, hasMute);
        return -2;
    }
    int status = observe_headphone_state((unsigned)index, hasLevel, (uint8_t)level, hasMute, muted, seed, false);
    if (gVolumeStateDirty && !save_volume_state()) return -3;
    return status;
}

/* Read one state file. Returns true if it had a usable pair. */
static bool read_volume_state_file(int dir, const char *path)
{
    int fd = openat(dir, path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat info;
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) ||
        info.st_uid != geteuid() || (info.st_mode & 022) != 0) {
        close(fd);
        return false;
    }
    FILE *f = fdopen(fd, "r");
    if (!f) {
        close(fd);
        return false;
    }
    VolumeState st;
    char text[256];
    bool ok = fgets(text, sizeof text, f) != NULL &&
        (strchr(text, '\n') || feof(f)) && parse_volume_state(text, &st);
    fclose(f);
    if (!ok) return false;
    gSpeakerAttenuation = (uint8_t)st.speakerAttenuation;
    gSpeakerMuted = st.speakerMuted;
    gHasSpeakerLevel = st.speakerKnown;
    gHasSpeakerMute = st.speakerMuteKnown;
    gMonitorOutput = st.output;
    gSpeakerLineMode = st.line;
    gSpeakerModeKnown = st.speakerModeKnown;
    gCachedAttenuation = (uint8_t)st.targetAttenuation;
    gCachedMuted = st.targetMuted;
    gHasReceivedVolume = st.output != MONITOR_OUTPUT_SPEAKERS || st.speakerKnown;
    gHeadphones = st.headphones;
    gFollowFrontPanel = st.followFrontPanel;
    gFollowFrontPanelEverEnabled = st.followFrontPanelEverEnabled;
    atomic_store_explicit(&gFollowFrontPanelReply, gFollowFrontPanel, memory_order_release);
    gVolumeStateDirty = false;
    LOG("Loaded persisted volume state from %s: speaker %udB atten mute=%d, output=%u (%udB atten mute=%d), line=%d",
        path, st.speakerAttenuation, (int)st.speakerMuted, st.output, st.targetAttenuation,
        (int)st.targetMuted, (int)st.line);
    return true;
}

/* Remove abandoned siblings without following links outside the verified
   state directory. Only the helper creates files with this prefix. */
static void remove_stale_volume_state_files(int dir)
{
    int scan = dup(dir);
    if (scan < 0) return;
    DIR *entries = fdopendir(scan);
    if (!entries) {
        close(scan);
        return;
    }
    struct dirent *entry;
    while ((entry = readdir(entries)) != NULL) {
        if (strncmp(entry->d_name, ".volume-state.", sizeof ".volume-state." - 1) == 0 &&
            unlinkat(dir, entry->d_name, 0) != 0 && errno != ENOENT) {
            LOG_ERR("Could not remove stale volume-state temporary file: %s", strerror(errno));
        }
    }
    closedir(entries);
}

/* Load persisted volume/mute from disk on startup. */
static void load_volume_state(void)
{
    int dir = open_volume_state_directory();
    if (dir >= 0) {
        remove_stale_volume_state_files(dir);
        bool loaded = read_volume_state_file(dir, VOLUME_STATE_NAME);
        close(dir);
        if (loaded) return;
    }
    /* Pre-move file, still present for the rest of this boot. Adopt it and write
       it forward so this is the last boot that needs the fallback. */
    if (read_volume_state_file(AT_FDCWD, VOLUME_STATE_LEGACY_PATH)) {
        if (save_volume_state()) unlink(VOLUME_STATE_LEGACY_PATH);
    }
}

/* ── Per-board digital settings (optical format, S/PDIF Coax) ─────────── */
/*
 * Apogee's daemon kept each board's optical format, S/PDIF Coax Replaces and
 * Mirrors in its settings and applied them when the unit connected in the USB
 * mode (og_source/maestrolink/Software/SymphonyIO_IOBoard.cpp:527-566,
 * OpticalIn_SymphonyIO_Stream.cpp:387-437; SymphonyIO.cpp:1396-1412: in the
 * USB mode the computer, not the unit, holds them). The firmware starts at
 * ADAT/SMUX, Replaces Off, Mirrors Analog 1-2 (SymphonyIOStateData.cpp:127-151).
 * The proxy used to force ADAT/SMUX on both boards at every start, which threw
 * away a user's S/PDIF choice at each power cycle. It now remembers the last
 * value the app wrote for each board (0x34 / 0x35 / 0x36) and puts it back.
 *
 * Only on the type of card it was written to. Replaces and Mirrors are pair
 * numbers within one card's channels (SymphonyIOVendorSpecific.h:936-948):
 * 6 is Optical 3-4 on an 8x8 and Analog 11-12 on a 16x16. After a card swap,
 * or the 8x8 AES/OPT's DIG I/O switch moving, the remembered values are not
 * sent and the card keeps the firmware's defaults until the app writes again.
 */
#define DIGITAL_STATE_PATH VOLUME_STATE_DIR "/digital-settings"
static const char *gDigitalStatePath = DIGITAL_STATE_PATH;
/* [command 0x34, 0x35, 0x36][board]; -1 = never written. */
static int gSavedDigital[3][2] = { { -1, -1 }, { -1, -1 }, { -1, -1 } };
/* SymphonyIOOptionBoardType (0xA1) of the card each board's values were
   written to; -1 = not known. */
static int gSavedDigitalBoardType[2] = { -1, -1 };

/* Whether a board's remembered values go back on the card fitted now. */
static bool digital_replay_allowed(int savedType, int currentType)
{
    return savedType >= 0 && currentType == savedType;
}

/* Whether a board has anything remembered that differs from what the firmware
   and this proxy set anyway (ADAT/SMUX, nothing for Replaces and Mirrors). The
   board's type is read only then, so a unit that never had these set sees no
   extra control transfer. */
static bool digital_has_replay(uint32_t board)
{
    return board < 2 && (gSavedDigital[0][board] == 1 || gSavedDigital[1][board] >= 0
                         || gSavedDigital[2][board] >= 0);
}

static int digital_setting_index(uint8_t bRequest)
{
    switch (bRequest) {
    case 0x34: return 0;   /* OpticalFormat: 0 ADAT/SMUX, 1 S/PDIF */
    case 0x35: return 1;   /* SPDIFCoaxReplaceInput: 0 Off, 1-8 */
    case 0x36: return 2;   /* SPDIFCoaxMirrorOutput: 1-8 */
    default:   return -1;
    }
}

/* Record a successful vendor write. `boardType` is the type of the card on
   that board now (0xA1), -1 when it could not be read. Returns true when
   something remembered changed. */
static bool note_digital_write(uint8_t bRequest, uint32_t nValue, const uint8_t *data, uint16_t len,
                               int boardType)
{
    int idx = digital_setting_index(bRequest);
    if (idx < 0 || nValue > 1 || !data || len < 1) return false;
    int v = data[0];
    bool valid = (idx == 0) ? v <= 1 : (idx == 1) ? v <= 8 : (v >= 1 && v <= 8);
    if (!valid) return false;
    bool changed = false;
    if (gSavedDigitalBoardType[nValue] != boardType) {
        /* A different card (or one whose type is not known): what was
           remembered belonged to the other one. */
        for (int i = 0; i < 3; i++) gSavedDigital[i][nValue] = -1;
        gSavedDigitalBoardType[nValue] = boardType;
        changed = true;
    }
    if (gSavedDigital[idx][nValue] != v) {
        gSavedDigital[idx][nValue] = v;
        changed = true;
    }
    return changed;
}

static void save_digital_state(void)
{
    mkdir(VOLUME_STATE_DIR, 0755);
    FILE *f = fopen(gDigitalStatePath, "w");
    if (!f) {
        LOG("Could not save digital settings to %s: %s", gDigitalStatePath, strerror(errno));
        return;
    }
    fprintf(f, "%d %d %d %d %d %d %d %d\n", gSavedDigital[0][0], gSavedDigital[0][1],
            gSavedDigital[1][0], gSavedDigital[1][1], gSavedDigital[2][0], gSavedDigital[2][1],
            gSavedDigitalBoardType[0], gSavedDigitalBoardType[1]);
    fclose(f);
}

static void load_digital_state(void)
{
    FILE *f = fopen(gDigitalStatePath, "r");
    if (!f) return;
    int v[8];
    /* All eight or nothing: values without the card types they belong to are
       never replayed, so a short or damaged file is the same as no file. */
    if (fscanf(f, "%d %d %d %d %d %d %d %d", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5],
               &v[6], &v[7]) == 8) {
        for (int i = 0; i < 6; i++) {
            int idx = i / 2, board = i % 2;
            bool valid = v[i] == -1 ||
                ((idx == 0) ? (v[i] >= 0 && v[i] <= 1) : (idx == 1) ? (v[i] >= 0 && v[i] <= 8)
                                                                   : (v[i] >= 1 && v[i] <= 8));
            gSavedDigital[idx][board] = valid ? v[i] : -1;
        }
        for (int board = 0; board < 2; board++) {
            int type = v[6 + board];   /* SymphonyIOOptionBoardType 1-7 */
            gSavedDigitalBoardType[board] = (type >= 1 && type <= 7) ? type : -1;
        }
        LOG("Loaded digital settings: optical %d/%d, replaces %d/%d, mirrors %d/%d, card types %d/%d",
            gSavedDigital[0][0], gSavedDigital[0][1], gSavedDigital[1][0],
            gSavedDigital[1][1], gSavedDigital[2][0], gSavedDigital[2][1],
            gSavedDigitalBoardType[0], gSavedDigitalBoardType[1]);
    }
    fclose(f);
}

/* ── Audio shared buffer ────────────────────────────────────────────────── */
/*
 * Layout, semantics and the rationale for the v2 timeline-indexed design live
 * in Drivers/Shared/MaestroAudioShm.h, which the AudioServerPlugin compiles
 * too. Do not restate the layout here — that duplication is exactly what let
 * the old head/tail FIFO drift out of sync with reality.
 *
 * Our two jobs on this side:
 *   1. Publish the hardware clock anchor from the render callback, so the
 *      plugin can slave its virtual clock to the Symphony's crystal.
 *   2. Read audio from the slot our own timestamp names, and zero it behind us.
 */

/* Nominal sample rate of the real USB device, sampled when the AU is created. */
static double   gHwNominalRate = 48000.0;
/* Bumped every time the output AU is created: each one restarts the device
   sample-time origin, and the plugin must re-anchor when it changes. Starts at
   0, which the plugin reads as "never published". */
static uint32_t gClockGeneration = 0;
/* Whether a resetAudioOutput asked for while the output was at generation
   `asked` still has anything to do now, at `now`. Not when the output has
   been created again since (a recovery or a device-id rebind that ran while
   the request waited on gQueue): that output is already the fresh one, and
   stopping it again is one more audible drop. 1142: a reset that arrived
   during a USB recovery stopped and restarted the output 24 ms after the
   recovery had started it. */
static bool reset_output_still_needed(uint32_t asked, uint32_t now)
{
    return asked == now;
}

/* Device we have a nominal-rate listener registered on, or kAudioObjectUnknown. */
static AudioObjectID gRateListenerDev = kAudioObjectUnknown;
/* The device our AudioUnit is actually bound to. CoreAudio reassigns device IDs
   on re-enumeration, so "the Symphony" is not a stable identity -- we must
   notice when the ID behind it changes and rebind. */
static AudioObjectID gBoundDeviceID = kAudioObjectUnknown;
static void register_rate_listener(AudioObjectID devID);
static void unregister_rate_listener(void);

/* ── Audio output (HAL AudioUnit → USB Symphony IO) ────────────────────── */

static MaestroAudioShm* gAudioRing = NULL;
static AudioUnit     gOutputUnit = NULL;
/* Set only by the render thread, consumed by the serial queue. */
/* 0: nothing asked; 1: the render callback saw a producer stall and asks
   for an AudioUnit rebuild; 2: render_monitor_tick is doing it. */
static _Atomic int gProducerRecoveryPending = 0;
static uint64_t gLastProducerRecoveryHost = 0;
static uint64_t gLastRecoveryProducerWriteHost = 0;

/* The render callback runs on the device's real-time IO thread with a 32-frame
   (0.67 ms) budget. Nothing there may log, allocate, lock, flush a file or
   call into dispatch/XPC: LOG() is os_log plus fprintf and fflush on a log
   file, and on 2026-11-23 Core Audio skipped about two IO cycles a minute on
   this thread for running over its budget, each one an audible cut-out.
   So the callback only stores numbers here; render_monitor_tick (a timer on
   gQueue) writes the "render #" line and runs the stall recovery.
   Tools: MaestroVolumeProxyTests.c checks the callback's source for calls
   that must not be there. */
static _Atomic uint64_t gRenderStatCount = 0;
static _Atomic uint32_t gRenderStatFrames = 0;
static _Atomic int64_t  gRenderStatDepth = 0;
static _Atomic int64_t  gRenderStatMinHeadroom = 0;
static _Atomic uint32_t gRenderStatDelay = 0;
static _Atomic uint32_t gRenderStatLate = 0;
static _Atomic uint64_t gRenderStatRateBits = 0;   /* double rateScalar, as bits */
static _Atomic uint32_t gRenderStatGen = 0;
static _Atomic uint64_t gRenderStatDataCallbacks = 0;
static _Atomic uint64_t gRenderStatSeq = 0;        /* bumped after each snapshot */

/* Every render callback, verbose or not. A started AudioUnit that never calls
   back is silence with nothing else to show for it: after a switch to 88.2 or
   96 kHz the rebuild the rate listener makes can land while the USB device is
   still reconfiguring, report running=1, and then never render (seen
   2026-12-18 at 01:11:54 and 01:13:06; a second rebuild five seconds later
   played). render_monitor_tick watches for that and rebuilds again. */
static _Atomic uint64_t gRenderCallbacks = 0;
static uint64_t gAudioStartedNs = 0;           /* 0 while no unit is started */
static uint64_t gRenderCallbacksAtStart = 0;
/* Rebuilds of a unit that never rendered, cleared once one renders or when
   something other than this watchdog starts the unit. gSilentStartRebuilding
   stays set until a start succeeds, so a watchdog rebuild that fails and is
   then completed by reconcile still counts toward the cap. */
static unsigned gSilentStartRebuilds = 0;
static bool gSilentStartRebuilding = false;
enum { SILENT_START_MAX_REBUILDS = 3 };

/* How long a started unit may go without a render before it is rebuilt: 1 s,
   then 2 s and 4 s, because a rebuild too soon can land in the same
   reconfiguration. */
static uint64_t silent_start_grace_ns(unsigned rebuildsSoFar)
{
    return (uint64_t)NSEC_PER_SEC << (rebuildsSoFar < 2 ? rebuildsSoFar : 2);
}

/* Whether a started unit that has not rendered since it started should be
   rebuilt now. */
static bool silent_start_needs_rebuild(uint64_t startedNs, uint64_t nowNs,
                                       uint64_t rendersSinceStart, unsigned rebuildsSoFar)
{
    return startedNs && rendersSinceStart == 0 && rebuildsSoFar < SILENT_START_MAX_REBUILDS &&
           nowNs - startedNs >= silent_start_grace_ns(rebuildsSoFar);
}
static void start_audio_output(MaestroAudioShm* shm);
static void stop_audio_output(void);

static double host_ticks_per_second(void)
{
    static double cached = 0.0;
    if (cached == 0.0) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        cached = ((double)tb.numer / (double)tb.denom) * 1e9;
    }
    return cached;
}

/* Software return peak meters — measured in the render callback.
   Peak values (linear 0..1) are reset on each read via XPC. */
static float gSwReturnPeakL = 0.0f;
static float gSwReturnPeakR = 0.0f;
/* Per-USB-channel playback peaks for ch3-16 (index 2..15), same lifecycle as
   the L/R pair above. The FPGA routes USB ch n straight to IOBoard outputs, so
   these ARE the output levels for those channels. Needed because the firmware
   returns no output-group TDM meter data over USB EP0 (measured 2026-09-10:
   the 0x30 wValue=1 reply past byte 12 is XMOS stack residue -- see the
   METERDUMP "ECHO" flag below). */
static float gSwPeak[MAESTRO_SHM_CHANNELS];

/* Software mute for USB channels 1-2 rendered by this helper ("Maestro USB").
   It silences everything USB 1-2 feeds, a direct output included, so Maestro
   turns it on only while a mixer that takes USB 1-2 as its Software Return is
   routed to an output and every such mixer is muted (the rule lives in the
   app, USBHelperSoftwareReturn). With the default routing, where no mixer
   feeds an output, it stays off: Apogee's Software Return mute was the mixer's
   strip 32 and never touched a direct output
   (og_source/maestrolink/Software/SymphonyIOMixer.cpp:287-452). We zero
   ch 1-2 in the render callback when muted. Toggled via XPC command. */
static atomic_int gSwReturnMuted = 0;

/* Software gain for USB channels 1-2. The app now keeps this at unity: the
   unit's mixer owns the SW Return fader (0xB0). We scale samples in the
   render callback only if asked. Linear gain factor (1.0 = unity / 0dB).
   Range: 0.0 (-inf dB) to ~2.0 (+6dB). Set via XPC "setSwReturnLevel". */
static _Atomic float gSwReturnGain = 1.0f;
/* Independent L/R gains used when the stereo-link control is off. */
static _Atomic float gSwReturnGainL = 1.0f;
static _Atomic float gSwReturnGainR = 1.0f;

/* There is no Software Return balance: the original's Software Return had a
   stereo fader, solo and mute and no pan
   (og_source/maestrolink/Software/SymphonyIOMixer.cpp:262-290 pans input
   channels only), so channels 1-2 always pass centred.

   Whether the software gain/mute stage above is in the path at all. Maestro
   turns it on only while a mixer that takes USB 1-2 as its Software Return is
   routed to an output; off, channels 1-2 pass untouched like 3-16. Off until
   the app says otherwise, which is the default routing's state. */
static atomic_int gSwReturnSoftwareProcessing = 0;

/* The one-byte value of a mixer write, for the setProperty log line: the
   fader (0xB0) or pan (0xB1) byte as sent, or 0/1 for solo (0xB2) and mute
   (0xB3). -1 for every other request or an empty payload. EP0 "OK" alone does
   not say what a fader move or a click asked for. */
static int mixer_param_payload(uint8_t bReq, const uint8_t *data, uint32_t len)
{
    if (bReq < 0xB0 || bReq > 0xB3 || !data || len < 1) return -1;
    return (bReq == 0xB2 || bReq == 0xB3) ? (data[0] ? 1 : 0) : (int)data[0];
}

/* Render callback: called on the USB device's IO thread.
   Pulls interleaved 16-channel Float32 from the shared ring buffer.
   Channels 1-2 get the software gain/mute stage while Maestro has it on (a
   mixer on USB 1-2 feeds an output); otherwise they pass at unity.
   Channels 3-16 always pass through at unity. */
static OSStatus render_callback(
    void*                       inRefCon,
    AudioUnitRenderActionFlags* ioActionFlags,
    const AudioTimeStamp*       inTimeStamp,
    UInt32                      inBusNumber,
    UInt32                      inNumberFrames,
    AudioBufferList*            ioData)
{
    (void)ioActionFlags; (void)inBusNumber;

    MaestroAudioShm* shm = (MaestroAudioShm*)inRefCon;
    const uint32_t nChannels = MAESTRO_SHM_CHANNELS;
    const uint32_t totalBytes = inNumberFrames * nChannels * sizeof(float);

    /* This timestamp is the entire contract with the plugin: it says where to
       read, and it is the line the plugin slaves its virtual clock to. Publish
       it FIRST, ahead of any early return, so the plugin keeps its lock even on
       cycles we cannot service. */
    const int stampOK = (inTimeStamp->mFlags & kAudioTimeStampSampleTimeValid)
                     && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid);

    static uint64_t sRenderCount  = 0;
    static uint64_t sNonZeroCount = 0;   /* cycles where the plugin had written */
    static int64_t  sPrevLastWrite = 0;
    ++sRenderCount;
    atomic_fetch_add_explicit(&gRenderCallbacks, 1, memory_order_relaxed);

    if (shm && stampOK) {
        const double rateScalar = (inTimeStamp->mFlags & kAudioTimeStampRateScalarValid)
                                ? inTimeStamp->mRateScalar : 1.0;
        __atomic_store_n(&shm->readFrames, inNumberFrames, __ATOMIC_RELAXED);
        maestro_shm_publish_clock(shm, inTimeStamp->mSampleTime, inTimeStamp->mHostTime,
                                  rateScalar, gHwNominalRate, gClockGeneration);

        const int64_t lw = __atomic_load_n(&shm->lastWriteFrame, __ATOMIC_RELAXED);
        if (lw != sPrevLastWrite) { sNonZeroCount++; sPrevLastWrite = lw; }

        const uint64_t now = mach_absolute_time();
        const double hostHz = host_ticks_per_second();
        const int stalled = maestro_shm_producer_stalled(shm, now, hostHz);
        const int cooldown = gLastProducerRecoveryHost != 0 &&
            ((double)(now - gLastProducerRecoveryHost) / hostHz) < 2.0;
        /* A recovery itself must not become a reset loop while an app is
           paused but CoreAudio leaves I/O active. Require a new producer
           callback after each recovery before arming the next one. */
        const int newProducerActivity = maestro_shm_producer_activity_changed(
            shm, gLastRecoveryProducerWriteHost);
        int idle = 0;
        if (stalled && newProducerActivity && !cooldown &&
            atomic_compare_exchange_strong_explicit(&gProducerRecoveryPending, &idle, 1,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            /* Asked here, done by render_monitor_tick on gQueue (no dispatch,
               no log on this thread). */
            gLastProducerRecoveryHost = now;
            gLastRecoveryProducerWriteHost =
                __atomic_load_n(&shm->producerLastHostTime, __ATOMIC_ACQUIRE);
        }
    }

    /* Periodic logging: ~1/s for the first 30 s, then every ~10 s.
       `depth` is the effective buffer depth — the plugin's write head minus our
       read point. Under the old head/tail FIFO this wandered across the entire
       32768-frame ring (0-683 ms, pegging full for over an hour at a stretch).
       It should now sit flat at ~delayFrames. If it drifts, the clock lock is
       NOT holding and that is the first thing to look at. */
    /* Track the WORST headroom over the interval, not the instantaneous depth.
       headroom = plugin's write head minus the last frame we needed this cycle.
       If it ever goes negative we read frames before they were written, which is
       precisely the failure D exists to prevent -- and the symptom is not
       silence but audio from a previous lap. `depth` alone hides this, because a
       late write still leaves a plausible-looking non-zero depth. */
    /* Reset across a hardware timeline restart. The plugin's write position is
       measured against the OLD timeline until it re-anchors, so carrying the
       tracker across the discontinuity reports an alarming number (-5956951 was
       observed on a replug) that describes nothing real. */
    static int64_t sMinHeadroom = INT64_MAX;
    static uint32_t sHeadroomGen = 0;
    if (sHeadroomGen != gClockGeneration) {
        sHeadroomGen = gClockGeneration;
        sMinHeadroom = INT64_MAX;
    }
    if (shm && stampOK) {
        const int64_t readEnd = (int64_t)llrint(inTimeStamp->mSampleTime) + (int64_t)inNumberFrames;
        const int64_t head    = __atomic_load_n(&shm->lastWriteFrame, __ATOMIC_RELAXED) - readEnd;
        if (head < sMinHeadroom) sMinHeadroom = head;
        /* Only while the plugin is writing: with nothing playing the write
           head stands still and the headroom means nothing. */
        if (head > -(int64_t)MAESTRO_SHM_RING_FRAMES / 4
            && head < atomic_load_explicit(&gWorstHeadroom, memory_order_relaxed))
            atomic_store_explicit(&gWorstHeadroom, head, memory_order_relaxed);
    }

    /* 94 render cycles is one second at 48 kHz and proportionally less above it
       -- a cadence in cycles, not seconds, now that the rate can be anything. */
    uint64_t interval = (sRenderCount <= 94u * 30u) ? 94u : 940u;
    if (sVerbose && sRenderCount % interval == 0) {
        const int64_t readFrame = stampOK ? (int64_t)llrint(inTimeStamp->mSampleTime) : 0;
        const int64_t lastWrite = shm ? __atomic_load_n(&shm->lastWriteFrame, __ATOMIC_RELAXED) : 0;
        double rs = (stampOK && (inTimeStamp->mFlags & kAudioTimeStampRateScalarValid))
                  ? inTimeStamp->mRateScalar : 0.0;
        uint64_t rsBits; memcpy(&rsBits, &rs, sizeof rsBits);
        /* Published for render_monitor_tick, which logs it. */
        atomic_store_explicit(&gRenderStatCount, sRenderCount, memory_order_relaxed);
        atomic_store_explicit(&gRenderStatFrames, inNumberFrames, memory_order_relaxed);
        atomic_store_explicit(&gRenderStatDepth, lastWrite - readFrame, memory_order_relaxed);
        atomic_store_explicit(&gRenderStatMinHeadroom,
                              sMinHeadroom == INT64_MAX ? -1 : sMinHeadroom, memory_order_relaxed);
        atomic_store_explicit(&gRenderStatDelay,
                              shm ? __atomic_load_n(&shm->delayFrames, __ATOMIC_RELAXED) : 0u,
                              memory_order_relaxed);
        atomic_store_explicit(&gRenderStatLate,
                              shm ? __atomic_load_n(&shm->lateWrites, __ATOMIC_RELAXED) : 0u,
                              memory_order_relaxed);
        atomic_store_explicit(&gRenderStatRateBits, rsBits, memory_order_relaxed);
        atomic_store_explicit(&gRenderStatGen, gClockGeneration, memory_order_relaxed);
        atomic_store_explicit(&gRenderStatDataCallbacks, sNonZeroCount, memory_order_relaxed);
        atomic_fetch_add_explicit(&gRenderStatSeq, 1, memory_order_release);
        sMinHeadroom = INT64_MAX;
    }

    /* No shmem, no usable position on the timeline, or an implausible request
       (16ch x 1024 frames x 4 bytes = 65536). Emit silence rather than guess a
       slot and splice unrelated audio into the output. */
    if (!shm || !stampOK || totalBytes > 65536u) {
        for (UInt32 i = 0; i < ioData->mNumberBuffers; i++)
            memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
        return noErr;
    }

    const int64_t readFrame = (int64_t)llrint(inTimeStamp->mSampleTime);

    if (ioData->mNumberBuffers == 1) {
        /* Interleaved output: read the slot our timestamp names */
        maestro_shm_read_at(shm, readFrame, ioData->mBuffers[0].mData, inNumberFrames);
        ioData->mBuffers[0].mDataByteSize = totalBytes;
        float* samp = (float*)ioData->mBuffers[0].mData;
        /* Software gain on channels 1-2 only, and only while processing is
           on. Channels 3-16 pass through at unity. */
        float gainL = atomic_load_explicit(&gSwReturnGainL, memory_order_relaxed);
        float gainR = atomic_load_explicit(&gSwReturnGainR, memory_order_relaxed);
        if (atomic_load_explicit(&gSwReturnSoftwareProcessing, memory_order_relaxed)) {
            for (UInt32 f = 0; f < inNumberFrames; f++) {
                samp[f * nChannels + 0] *= gainL;  /* USB ch1 */
                samp[f * nChannels + 1] *= gainR;  /* USB ch2 */
            }
        }
        /* Peak detection on ch1-2 post-gain so meters reflect actual output */
        float pkL = gSwReturnPeakL, pkR = gSwReturnPeakR;
        for (UInt32 f = 0; f < inNumberFrames; f++) {
            float aL = fabsf(samp[f * nChannels + 0]);
            float aR = fabsf(samp[f * nChannels + 1]);
            if (aL > pkL) pkL = aL;
            if (aR > pkR) pkR = aR;
        }
        gSwReturnPeakL = pkL;
        gSwReturnPeakR = pkR;
        /* Per-channel peaks for ch3-16 (direct IOBoard routes, unity). */
        for (UInt32 ch = 2; ch < nChannels; ch++) {
            float pk = gSwPeak[ch];
            for (UInt32 f = 0; f < inNumberFrames; f++) {
                float a = fabsf(samp[f * nChannels + ch]);
                if (a > pk) pk = a;
            }
            gSwPeak[ch] = pk;
        }
        /* Software mute zeros ch1-2 only, while processing is on. */
        if (atomic_load_explicit(&gSwReturnMuted, memory_order_relaxed)
            && atomic_load_explicit(&gSwReturnSoftwareProcessing, memory_order_relaxed)) {
            for (UInt32 f = 0; f < inNumberFrames; f++) {
                samp[f * nChannels + 0] = 0.0f;
                samp[f * nChannels + 1] = 0.0f;
            }
            gSwReturnPeakL = 0.0f;
            gSwReturnPeakR = 0.0f;
        }
    } else {
        /* Non-interleaved output: pop interleaved 16ch, then deinterleave */
        float tmp[16384]; /* 1024 frames × 16 ch max */
        uint32_t maxFrames = inNumberFrames < 1024u ? inNumberFrames : 1024u;
        maestro_shm_read_at(shm, readFrame, tmp, maxFrames);
        /* Software gain on ch1-2 only, while processing is on */
        float gainL = atomic_load_explicit(&gSwReturnGainL, memory_order_relaxed);
        float gainR = atomic_load_explicit(&gSwReturnGainR, memory_order_relaxed);
        if (atomic_load_explicit(&gSwReturnSoftwareProcessing, memory_order_relaxed)) {
            for (UInt32 f = 0; f < maxFrames; f++) {
                tmp[f * nChannels + 0] *= gainL;
                tmp[f * nChannels + 1] *= gainR;
            }
        }
        float pkL = gSwReturnPeakL, pkR = gSwReturnPeakR;
        for (UInt32 ch = 0; ch < ioData->mNumberBuffers && ch < nChannels; ch++) {
            float* dst = (float*)ioData->mBuffers[ch].mData;
            for (UInt32 f = 0; f < maxFrames; f++) {
                dst[f] = tmp[f * nChannels + ch];
            }
            if (ch == 0) {
                for (UInt32 f = 0; f < maxFrames; f++) {
                    float a = fabsf(dst[f]);
                    if (a > pkL) pkL = a;
                }
            } else if (ch == 1) {
                for (UInt32 f = 0; f < maxFrames; f++) {
                    float a = fabsf(dst[f]);
                    if (a > pkR) pkR = a;
                }
            } else {
                float pk = gSwPeak[ch];
                for (UInt32 f = 0; f < maxFrames; f++) {
                    float a = fabsf(dst[f]);
                    if (a > pk) pk = a;
                }
                gSwPeak[ch] = pk;
            }
            ioData->mBuffers[ch].mDataByteSize = maxFrames * sizeof(float);
        }
        /* Zero any extra buffers beyond our channel count */
        for (UInt32 ch = nChannels; ch < ioData->mNumberBuffers; ch++) {
            memset(ioData->mBuffers[ch].mData, 0, ioData->mBuffers[ch].mDataByteSize);
        }
        gSwReturnPeakL = pkL;
        gSwReturnPeakR = pkR;
        /* Software mute ch1-2 */
        if (atomic_load_explicit(&gSwReturnMuted, memory_order_relaxed)
            && atomic_load_explicit(&gSwReturnSoftwareProcessing, memory_order_relaxed)) {
            for (UInt32 ch = 0; ch < ioData->mNumberBuffers && ch < 2; ch++)
                memset(ioData->mBuffers[ch].mData, 0, ioData->mBuffers[ch].mDataByteSize);
            gSwReturnPeakL = 0.0f;
            gSwReturnPeakR = 0.0f;
        }
    }
    return noErr;
}

typedef bool (*MaestroTransportQuery)(AudioObjectID device, UInt32 *transportType);

static bool query_device_transport(AudioObjectID device, UInt32 *transportType);
static MaestroTransportQuery g_transport_query = query_device_transport;

static bool query_device_transport(AudioObjectID device, UInt32 *transportType)
{
    if (!transportType) return false;
    AudioObjectPropertyAddress prop = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = sizeof(*transportType);
    return AudioObjectGetPropertyData(device, &prop, 0, NULL, &size, transportType) == noErr &&
           size == sizeof(*transportType);
}

static bool device_is_usb(AudioObjectID device)
{
    UInt32 transportType = 0;
    return g_transport_query(device, &transportType) &&
           transportType == kAudioDeviceTransportTypeUSB;
}

/* Find the USB Symphony IO CoreAudio device by UID (exact match). */
static AudioObjectID find_usb_device_by_uid(void)
{
    CFStringRef uid = CFStringCreateWithCString(
        NULL, USB_DEVICE_UID, kCFStringEncodingUTF8);
    AudioObjectID devID = kAudioObjectUnknown;
    AudioValueTranslation xlat = { &uid, sizeof(uid), &devID, sizeof(devID) };
    UInt32 xsz = sizeof(xlat);
    AudioObjectPropertyAddress prop = {
        kAudioHardwarePropertyDeviceForUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &prop, 0, NULL, &xsz, &xlat);
    CFRelease(uid);
    return devID != kAudioObjectUnknown && device_is_usb(devID)
        ? devID : kAudioObjectUnknown;
}

/* What the last look through Core Audio's device list met: noErr when every
   listed device could be read, otherwise the first failure. A list this process
   has stopped receiving updates for still reads as a success; it shows only in
   the entries for devices that have since gone (see restart_if_device_list_is_stale). */
static OSStatus gDeviceListFault = noErr;
/* Whether this process has ever read the list, as far as the Symphony or to its
   end, without a failure. */
static bool gDeviceListWasSound = false;

/* Fallback: find by device name containing "Symphony I/O" but not "Maestro"
   (our virtual device is "Symphony I/O : Maestro"). Handles UID changes across
   reboots or USB topology changes. */
static AudioObjectID find_usb_device_by_name(void)
{
    AudioObjectPropertyAddress devsProp = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 dataSize = 0;
    OSStatus err = AudioObjectGetPropertyDataSize(
        kAudioObjectSystemObject, &devsProp, 0, NULL, &dataSize);
    if (err != noErr || dataSize == 0) {
        gDeviceListFault = err != noErr ? err : kAudioHardwareUnspecifiedError;
        return kAudioObjectUnknown;
    }

    AudioObjectID *devices = (AudioObjectID *)malloc(dataSize);
    if (!devices) return kAudioObjectUnknown;

    err = AudioObjectGetPropertyData(
        kAudioObjectSystemObject, &devsProp, 0, NULL, &dataSize, devices);
    if (err != noErr) { gDeviceListFault = err; free(devices); return kAudioObjectUnknown; }
    /* The list can shrink between the two calls. */
    const UInt32 count = dataSize / sizeof(AudioObjectID);
    gDeviceListFault = noErr;

    AudioObjectPropertyAddress nameProp = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectID found = kAudioObjectUnknown;
    for (UInt32 i = 0; i < count; i++) {
        CFStringRef name = NULL;
        UInt32 nameSize = sizeof(name);
        err = AudioObjectGetPropertyData(devices[i], &nameProp, 0, NULL, &nameSize, &name);
        if (err != noErr || !name) {
            if (gDeviceListFault == noErr)
                gDeviceListFault = err != noErr ? err : kAudioHardwareUnspecifiedError;
            continue;
        }

        /* Match "Symphony I/O" but exclude our virtual device ("Maestro") and
           require the actual USB transport. A ThunderBridge can share the name. */
        if (CFStringFind(name, CFSTR("Symphony I/O"), 0).location != kCFNotFound &&
            CFStringFind(name, CFSTR("Maestro"), 0).location == kCFNotFound &&
            device_is_usb(devices[i])) {
            found = devices[i];
            CFRelease(name);
            break;
        }
        CFRelease(name);
    }
    free(devices);
    if (gDeviceListFault == noErr) gDeviceListWasSound = true;
    return found;
}

/* Find USB Symphony IO — tries exact UID first, then name-based fallback. */
/// Resolve the real Symphony's CoreAudio device, port-independently.
///
/// NAME FIRST, deliberately. USB_DEVICE_UID embeds a USB *location ID* -- the
/// physical port the device happened to be plugged into on one particular Mac
/// (2100000 here). Move the cable and it becomes something else entirely
/// (1130000), and on anyone else's machine it never matches at all. Preferring
/// it meant the primary path was effectively dead code everywhere except one
/// port on one Mac, and when it went stale the AudioUnit silently bound to
/// whatever device CoreAudio defaulted to -- audio came out the Mac's built-in
/// speakers with everything else looking healthy.
///
/// The name match has no such dependency and already excludes our own virtual
/// device. The UID is kept only as a fallback for the case where the name has
/// been changed but the device sits on the original port.
///
/// NEVER cache the result across a device-list change: IDs are reassigned on
/// re-enumeration, and a stale ID is exactly the failure above.
static AudioObjectID find_usb_device(void)
{
    AudioObjectID devID = find_usb_device_by_name();
    if (devID != kAudioObjectUnknown) return devID;
    return find_usb_device_by_uid();
}

/* Create and start a HAL output AudioUnit targeting the USB device. */
static void start_audio_output(MaestroAudioShm* shm)
{
    if (control_reserved()) return;
    AudioObjectID devID = find_usb_device();
    if (devID == kAudioObjectUnknown) {
        LOG("start_audio_output: USB device not yet available — listener will retry");
        return;
    }
    LOG("start_audio_output: USB device ID=%u", devID);
    gBoundDeviceID = devID;

    AudioComponentDescription desc = {
        .componentType         = kAudioUnitType_Output,
        .componentSubType      = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags        = 0,
        .componentFlagsMask    = 0
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) { LOG_ERR("HAL output AudioComponent not found"); return; }

    OSStatus err = AudioComponentInstanceNew(comp, &gOutputUnit);
    if (err) { LOG_ERR("AudioComponentInstanceNew %d", (int)err); return; }

    /* Enable output bus 0, disable input capture */
    UInt32 one = 1, zero = 0;
    AudioUnitSetProperty(gOutputUnit, kAudioOutputUnitProperty_EnableIO,
                         kAudioUnitScope_Output, 0, &one,  sizeof(one));
    AudioUnitSetProperty(gOutputUnit, kAudioOutputUnitProperty_EnableIO,
                         kAudioUnitScope_Input,  1, &zero, sizeof(zero));

    /* Target USB device */
    err = AudioUnitSetProperty(gOutputUnit, kAudioOutputUnitProperty_CurrentDevice,
                               kAudioUnitScope_Global, 0, &devID, sizeof(devID));
    if (err) {
        LOG_ERR("Set CurrentDevice failed %d", (int)err);
        AudioComponentInstanceDispose(gOutputUnit); gOutputUnit = NULL; return;
    }

    /* Read the device's real nominal rate FIRST: everything below is derived from
       it. This used to run after a block that forced the device to 48 kHz,
       because the plugin was a 48 kHz-only device and the shared ring is indexed
       in HARDWARE frames -- one of our frames has to be one of the device's
       slots. The plugin now follows the rate instead (see MAESTRO_SHM_VERSION 4),
       so there is nothing left to coerce, and forcing the rate here would fight
       the very picker in Maestro that sets it.

       Nothing is programmed into the hardware here. The rate over USB belongs to
       UAC2 -- Apogee's own daemon sent no rate command in USB Audio mode, it just
       set m_fDisableRateCheck (og_source/maestrolink/Software/SymphonyIO.cpp:
       1897-1902) -- so this is purely a read. No optical/ADAT state is touched:
       only init_usb_hardware/configure_fpga_routing program the optical format
       and the IOBoard crosspoints, and the rate path never calls either. */
    {
        Float64 devRate = 0.0;
        UInt32  sz      = (UInt32)sizeof(devRate);
        AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyNominalSampleRate,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(devID, &addr, 0, NULL, &sz, &devRate) != noErr
            || !(devRate > 0.0)) {
            /* Do NOT guess. Under v3 a wrong guess was harmless because the rate
               was pinned anyway; now it is published, and the plugin believes it.
               Guessing 48000 on a 96 kHz device would bind AUHAL at 48 k (so it
               resamples), tell the plugin the hardware is at 48 k (so it follows
               to the wrong rate), and then advance hwSampleTime at 96 k against a
               48 k slope -- which trips the discontinuity guard every tick
               (Drivers/Shared/MaestroClockSlave.h:170-176) and re-anchors forever.
               Leaving with no AudioUnit is the better failure: the reconcile timer
               retries every 2 s, and until then the plugin sees a stale anchor and
               flywheels, which is the case it is built for. */
            /* Tear the AudioUnit down on the way out. gOutputUnit is already
               non-NULL and already bound to the right device, and reconcile only
               starts audio when gOutputUnit is NULL -- so leaving it behind would
               convince reconcile that everything is fine while nothing was ever
               started, and the rate listener below never gets registered either.
               Silent until a replug, which is worse than the guess this replaced. */
            LOG_ERR("Could not read device nominal rate — not starting audio, "
                    "reconcile will retry");
            AudioComponentInstanceDispose(gOutputUnit);
            gOutputUnit    = NULL;
            gBoundDeviceID = kAudioObjectUnknown;
            return;
        }
        gHwNominalRate = devRate;
    }

    /* Interleaved Float32 16-channel on the input bus (what our callback provides),
       at the DEVICE's rate -- not a pinned 48 kHz. Matching it is what makes AUHAL
       pass frames through instead of resampling, and pass-through is the premise of
       the slot indexing: the ring is named in hardware frames, so one frame in must
       be one slot. 16 channels match the USB device's 16 output channels and the
       ASP's stream format. */
    AudioStreamBasicDescription fmt = {
        .mSampleRate       = gHwNominalRate,
        .mFormatID         = kAudioFormatLinearPCM,
        .mFormatFlags      = kAudioFormatFlagsNativeFloatPacked,
        .mBitsPerChannel   = 32,
        .mChannelsPerFrame = 16,
        .mBytesPerFrame    = 16 * (UInt32)sizeof(float),
        .mFramesPerPacket  = 1,
        .mBytesPerPacket   = 16 * (UInt32)sizeof(float)
    };
    err = AudioUnitSetProperty(gOutputUnit, kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));
    if (err) {
        LOG_ERR("Set client StreamFormat at %.0f Hz failed %d — AUHAL will resample "
                "and the slot indexing will not hold", gHwNominalRate, (int)err);
    }

    /* Compute the presentation delay D from this device's actual geometry.
       A fixed constant cannot be correct: D must cover 2*N_proxy + S_usb minus
       what the plugin guarantees to have written, and N_proxy/S_usb belong to
       the USB device and are only visible from this process. See the derivation
       in MaestroAudioShm.h. */
    {
        UInt32 bufFrames = 512, safety = 0, sz;
        AudioObjectPropertyAddress a = {
            kAudioDevicePropertyBufferFrameSize,
            kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain
        };
        /* This process's IO buffer on the USB device: the IO buffer size is
           kept per process, so other apps playing to the device keep theirs.
           A smaller buffer is what lets D (the latency this bridge adds) be
           smaller, since D must cover two of our buffers. */
        {
            AudioValueRange range = { 0, 0 };
            AudioObjectPropertyAddress r = {
                kAudioDevicePropertyBufferFrameSizeRange,
                kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            UInt32 rsz = (UInt32)sizeof(range);
            UInt32 want = gTuneBufferFrames ? gTuneBufferFrames : default_scaled_for_rate(DEFAULT_IO_BUFFER_FRAMES, gHwNominalRate);
            if (AudioObjectGetPropertyData(devID, &r, 0, NULL, &rsz, &range) == noErr && range.mMaximum > 0) {
                if (want < (UInt32)range.mMinimum) want = (UInt32)range.mMinimum;
                if (want > (UInt32)range.mMaximum) want = (UInt32)range.mMaximum;
            }
            AudioObjectPropertyAddress g = a;
            g.mScope = kAudioObjectPropertyScopeGlobal;
            OSStatus serr = AudioObjectSetPropertyData(devID, &g, 0, NULL, (UInt32)sizeof(want), &want);
            if (serr) LOG_ERR("Set IO buffer %u frames failed %d", want, (int)serr);
        }
        sz = (UInt32)sizeof(bufFrames);
        if (AudioObjectGetPropertyData(devID, &a, 0, NULL, &sz, &bufFrames) != noErr || !bufFrames)
            bufFrames = 512;
        a.mSelector = kAudioDevicePropertySafetyOffset;
        sz = (UInt32)sizeof(safety);
        if (AudioObjectGetPropertyData(devID, &a, 0, NULL, &sz, &safety) != noErr)
            safety = 0;

        uint32_t D = maestro_shm_compute_delay_tuned(bufFrames, safety,
            gTuneJitterMargin ? gTuneJitterMargin : default_scaled_for_rate(DEFAULT_JITTER_MARGIN, gHwNominalRate),
            gTuneMinDelay ? gTuneMinDelay : default_scaled_for_rate(DEFAULT_MIN_DELAY, gHwNominalRate));
        if (D >= MAESTRO_SHM_RING_FRAMES / 2)
            LOG_ERR("D clamped at %u — device buffer %u is too large for the ring", D, bufFrames);
        if (shm) {
            /* Order matters. Bump the generation and park a deliberately stale
               anchor BEFORE clearing, so the plugin stops writing immediately.
               Otherwise it is still anchored to the OLD mapping (we are well
               inside the 250 ms staleness window) and keeps depositing buffers
               at old-mapping slots into the ring we just wiped -- which the new
               sweep then plays. hwHostTime = 0 fails the staleness check, so the
               plugin flywheels until the first real publish. */
            __atomic_add_fetch(&gClockGeneration, 1u, __ATOMIC_RELEASE);
            maestro_shm_publish_clock(shm, 0.0, 0, 1.0, gHwNominalRate, gClockGeneration);

            __atomic_store_n(&shm->delayFrames, D, __ATOMIC_RELEASE);
            memset(shm->buf, 0, MAESTRO_SHM_RING_BYTES);
            __atomic_store_n(&shm->lateWrites, 0u, __ATOMIC_RELAXED);
        }
        atomic_store_explicit(&gWorstHeadroom, INT64_MAX, memory_order_relaxed);
        LOG("Presentation delay D=%u frames (%.1f ms) from device buffer=%u safety=%u margin=%u floor=%u",
            D, (double)D * 1000.0 / gHwNominalRate, bufFrames, safety, gTuneJitterMargin, gTuneMinDelay);
    }

    /* Watch for a nominal-rate change. gHwNominalRate is sampled once, here, and
       the plugin's slot arithmetic only holds while our rate matches its own --
       so a rate change we do not notice means permanent silence, not a glitch. */
    register_rate_listener(devID);

    LOG("Audio clock generation %u (device nominal rate %.1f Hz)",
        gClockGeneration, gHwNominalRate);

    /* Render callback reads the slot named by the hardware timestamp */
    AURenderCallbackStruct cb = { render_callback, shm };
    AudioUnitSetProperty(gOutputUnit, kAudioUnitProperty_SetRenderCallback,
                         kAudioUnitScope_Input, 0, &cb, sizeof(cb));

    err = AudioUnitInitialize(gOutputUnit);
    if (err) {
        LOG_ERR("AudioUnitInitialize %d", (int)err);
        AudioComponentInstanceDispose(gOutputUnit); gOutputUnit = NULL; return;
    }

    gRenderCallbacksAtStart = atomic_load_explicit(&gRenderCallbacks, memory_order_relaxed);
    err = AudioOutputUnitStart(gOutputUnit);
    if (err) {
        LOG_ERR("AudioOutputUnitStart %d", (int)err);
        AudioComponentInstanceDispose(gOutputUnit); gOutputUnit = NULL; return;
    }
    gAudioStartedNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    /* The start settle counts from the audio start itself, which can come
       seconds after configure (Core Audio restarting, 2026-12-20). */
    if (gUnlockOwed && gUnlockSettleUntilNs && gAudioStartedNs + START_UNLOCK_SETTLE_NS > gUnlockSettleUntilNs)
        gUnlockSettleUntilNs = gAudioStartedNs + START_UNLOCK_SETTLE_NS;
    if (!gSilentStartRebuilding) gSilentStartRebuilds = 0;
    gSilentStartRebuilding = false;

    /* Check if the USB device is actually streaming */
    UInt32 isRunning = 0;
    UInt32 runSz = sizeof(isRunning);
    AudioObjectPropertyAddress runProp = {
        kAudioDevicePropertyDeviceIsRunning,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(devID, &runProp, 0, NULL, &runSz, &isRunning);

    LOG("Audio output STARTED → USB device %u (interleaved 16ch f32 %.0f Hz, running=%u)",
        devID, gHwNominalRate, isRunning);
}

/* Stop and dispose the HAL output AudioUnit.

   Says nothing about WHY, because this function cannot know and four of its five
   callers are not a removal: a sample-rate change rebuilding the unit, the device
   id changing, the reconcile timer's rebuild, and resetAudioOutput over XPC all
   come through here, and every caller already logs its own reason on the line
   before. Claiming "USB device removed or unavailable" on a routine rate change
   sent whoever read this log looking for a cable fault. */
static void stop_audio_output(void)
{
    if (!gOutputUnit) return;
    AudioOutputUnitStop(gOutputUnit);
    AudioComponentInstanceDispose(gOutputUnit);
    gOutputUnit = NULL;
    gAudioStartedNs = 0;
    LOG("Audio output STOPPED");
}

/* The USB device's nominal sample rate changed under us.
   Tear the AudioUnit down and rebuild it: that re-reads gHwNominalRate, bumps
   the clock generation so the plugin re-anchors instead of extrapolating across
   the discontinuity, recomputes D, and clears the ring. Doing nothing here
   leaves a stale rate, which the plugin correctly refuses to map -- silence
   until something else happens to restart us. */
static OSStatus rate_changed_callback(
    AudioObjectID                     inObjectID,
    UInt32                            inNumberAddresses,
    const AudioObjectPropertyAddress* inAddresses,
    void*                             inClientData)
{
    (void)inObjectID; (void)inNumberAddresses; (void)inAddresses; (void)inClientData;
    dispatch_async(gQueue, ^{
        if (!gOutputUnit || !gAudioRing) return;
        LOG("USB device nominal rate changed — rebuilding AudioUnit");
        stop_audio_output();
        start_audio_output(gAudioRing);
    });
    return noErr;
}

static void register_rate_listener(AudioObjectID devID)
{
    if (gRateListenerDev == devID) return;
    unregister_rate_listener();

    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectAddPropertyListener(devID, &addr, rate_changed_callback, NULL) == noErr) {
        gRateListenerDev = devID;
        LOG("Registered nominal-rate listener on device %u", devID);
    } else {
        LOG_ERR("Could not register nominal-rate listener on device %u", devID);
    }
}

static void unregister_rate_listener(void)
{
    if (gRateListenerDev == kAudioObjectUnknown) return;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectRemovePropertyListener(gRateListenerDev, &addr, rate_changed_callback, NULL);
    gRateListenerDev = kAudioObjectUnknown;
}

/* ── Device binding reconciliation ──────────────────────────────────────── */
/*
 * CoreAudio device IDs are NOT durable. They are reassigned on every
 * re-enumeration -- replug, port change, coreaudiod restart -- and our
 * AudioUnit holds whichever id it was given at creation. When that id goes
 * stale, AudioUnitSetProperty(CurrentDevice) has long since succeeded and
 * nothing reports an error: CoreAudio simply falls back to the system default
 * output. Audio then plays out of the Mac's speakers while every bridge metric
 * (minHeadroom, depth, late, data_cb) stays perfectly healthy, because the
 * bridge IS healthy -- it is faithfully delivering to the wrong device.
 *
 * Worse, it can appear to work: if the user's default output happens to be our
 * own virtual device, the audio loops back round and reaches the hardware
 * anyway. Observed exactly that on the dev unit -- bound to id 571, which did
 * not exist, while the Symphony was 390.
 *
 * The device-list listener is necessary but not sufficient: it did not fire for
 * every transition, and a listener that must fire is a single point of failure.
 * So we also RECONCILE: periodically ask what the AudioUnit is actually
 * attached to and compare it against a freshly resolved Symphony. This is
 * self-healing regardless of which notifications arrive.
 */
/// Allocate the shared audio buffer. Idempotent.
///
/// Called unconditionally at startup rather than only when the plugin asks.
/// On-demand allocation made a live proxy that had never been asked for a
/// buffer permanently unable to play: every path that starts the AudioUnit is
/// gated on gAudioRing, so no ring meant no audio, forever, with the hardware
/// present and initialised. That is reachable whenever the plugin's request
/// does not arrive -- a dead XPC connection, or simply a proxy that outlived
/// the request. Owning a ring costs 2 MB and removes the whole class.
static int ensure_audio_ring(void)
{
    if (gAudioRing) return 1;

    mach_vm_address_t addr = 0;
    kern_return_t kr = mach_vm_allocate(
        mach_task_self(), &addr, sizeof(MaestroAudioShm), VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) {
        LOG_ERR("mach_vm_allocate failed %d", kr);
        return 0;
    }
    gAudioRing = (MaestroAudioShm*)addr;
    memset(gAudioRing, 0, sizeof(MaestroAudioShm));
    if (control_reserved()) maestro_shm_set_presence(gAudioRing, MAESTRO_DEVICE_ABSENT);
    gAudioRing->magic         = MAESTRO_SHM_MAGIC;
    gAudioRing->version       = MAESTRO_SHM_VERSION;
    gAudioRing->ringFrames    = MAESTRO_SHM_RING_FRAMES;
    gAudioRing->bytesPerFrame = MAESTRO_SHM_BYTES_PER_FRAME;
    gAudioRing->delayFrames   = MAESTRO_SHM_MIN_DELAY_FRAMES;
    LOG("Audio shmem allocated at %p (%zu bytes)", (void*)gAudioRing, sizeof(MaestroAudioShm));
    return 1;
}

static dispatch_source_t gReconcileTimer = NULL;
static int      sMismatchTicks  = 0;
static uint64_t sLastRebindHost = 0;

static double host_ticks_to_sec(uint64_t ticks)
{
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)ticks * (double)tb.numer / (double)tb.denom / 1e9;
}
static void init_usb_hardware(void);
static void close_usb_device(void);
static int ensure_audio_ring(void);
static void restart_if_device_list_is_stale(AudioObjectID symphony);

static void reconcile_audio_binding(void)
{
    const bool controlOnly = reconcile_control_only_usb(&gControl, true);
    repeat_registry_line_while_absent();
    if (controlOnly) {
        maestro_shm_set_presence(gAudioRing, MAESTRO_DEVICE_ABSENT);
        return;
    }
    if (!gAudioRing) return;                 /* nothing to play into yet */

    AudioObjectID want = find_usb_device();

    /* Say whether the hardware is there, every tick, whatever else we decide.
       This is the plugin's only way to know: it talks to us, not to IOKit, and a
       virtual device that stays selectable with the Symphony unplugged is a
       device the user can pick and then hear nothing from. Published before the
       early return below, because "absent" is exactly the case that returns. */
    maestro_shm_set_presence(gAudioRing,
        want == kAudioObjectUnknown ? MAESTRO_DEVICE_ABSENT : MAESTRO_DEVICE_PRESENT);

    restart_if_device_list_is_stale(want);
    if (want == kAudioObjectUnknown) return; /* absent; listener stops us */

    if (!gOutputUnit) {
        LOG("reconcile: device %u present but no AudioUnit — starting", want);
        /* Only touch USB/FPGA if we genuinely have no control handle. Rebinding
           an AudioUnit is a CoreAudio concern and must NOT rewrite routing --
           init_usb_hardware reprograms the optical format and the IOBoard
           crosspoints, and doing that on a timer would disturb ADAT. */
        if (!gUSBDev) init_usb_hardware();
        start_audio_output(gAudioRing);
        return;
    }

    /* Ask the AudioUnit itself rather than trusting what we set. */
    AudioObjectID have = kAudioObjectUnknown;
    UInt32 sz = (UInt32)sizeof(have);
    if (AudioUnitGetProperty(gOutputUnit, kAudioOutputUnitProperty_CurrentDevice,
                             kAudioUnitScope_Global, 0, &have, &sz) != noErr)
        return;

    if (have == want) { sMismatchTicks = 0; return; }

    /* Debounce. Device ids churn in bursts during re-enumeration, and acting on
       the first disagreement would rebind repeatedly mid-storm. Require the
       mismatch to persist, and rate-limit rebinds. */
    if (++sMismatchTicks < 2) return;

    const uint64_t now = mach_absolute_time();
    if (sLastRebindHost && host_ticks_to_sec(now - sLastRebindHost) < 10.0) return;
    sLastRebindHost = now;
    sMismatchTicks  = 0;

    LOG("reconcile: AudioUnit bound to %u but Symphony is %u — rebinding",
        have, want);
    /* Rebuild the AudioUnit ONLY. Deliberately does not call close_usb_device /
       init_usb_hardware: the USB control handle is independent of the CoreAudio
       binding, and re-running hardware init would reprogram the optical format
       and IOBoard crosspoints. Rewriting ADAT routing from a timer is exactly
       the kind of collateral damage a recovery path must not cause. */
    unregister_rate_listener();
    stop_audio_output();
    start_audio_output(gAudioRing);
}

/* gQueue, every 100 ms: what the render callback published (see
   gRenderStatSeq) is logged here, and a producer stall it saw is put right
   here, so the audio thread itself never logs or dispatches. */
static void render_monitor_tick(void)
{
    static uint64_t sLoggedSeq = 0;
    const uint64_t seq = atomic_load_explicit(&gRenderStatSeq, memory_order_acquire);
    if (seq != sLoggedSeq) {
        sLoggedSeq = seq;
        uint64_t rsBits = atomic_load_explicit(&gRenderStatRateBits, memory_order_relaxed);
        double rs; memcpy(&rs, &rsBits, sizeof rs);
        LOG("render #%llu: frames=%u depth=%lld minHeadroom=%lld D=%u late=%u rateScalar=%.9f gen=%u data_cb=%llu",
            (unsigned long long)atomic_load_explicit(&gRenderStatCount, memory_order_relaxed),
            atomic_load_explicit(&gRenderStatFrames, memory_order_relaxed),
            (long long)atomic_load_explicit(&gRenderStatDepth, memory_order_relaxed),
            (long long)atomic_load_explicit(&gRenderStatMinHeadroom, memory_order_relaxed),
            atomic_load_explicit(&gRenderStatDelay, memory_order_relaxed),
            atomic_load_explicit(&gRenderStatLate, memory_order_relaxed),
            rs, atomic_load_explicit(&gRenderStatGen, memory_order_relaxed),
            (unsigned long long)atomic_load_explicit(&gRenderStatDataCallbacks, memory_order_relaxed));
    }
    int asked = 1;
    if (atomic_compare_exchange_strong_explicit(&gProducerRecoveryPending, &asked, 2,
                                                memory_order_acq_rel, memory_order_relaxed)) {
        LOG("producer stall detected while I/O active — rebuilding AudioUnit");
        if (gOutputUnit && gAudioRing) {
            stop_audio_output();
            start_audio_output(gAudioRing);
        }
        atomic_store_explicit(&gProducerRecoveryPending, 0, memory_order_release);
    }

    if (!gOutputUnit || !gAudioRing || !gAudioStartedNs) return;
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    /* Around sleep the device stops on purpose: start the wait again. */
    if (gPowerLockRequested || gLockedForPower) { gAudioStartedNs = nowNs; return; }
    const uint64_t renders =
        atomic_load_explicit(&gRenderCallbacks, memory_order_relaxed) - gRenderCallbacksAtStart;
    if (renders) {
        if (gSilentStartRebuilds)
            LOG_KEEP("Audio callbacks resumed after %u rebuild(s)", gSilentStartRebuilds);
        gSilentStartRebuilds = 0;
        return;
    }
    if (!silent_start_needs_rebuild(gAudioStartedNs, nowNs, renders, gSilentStartRebuilds)) return;
    const unsigned attempt = ++gSilentStartRebuilds;
    LOG_KEEP("No audio callbacks %llu ms after starting at %.0f Hz — rebuilding AudioUnit (%u of %u)",
             (unsigned long long)((nowNs - gAudioStartedNs) / NSEC_PER_MSEC), gHwNominalRate,
             attempt, (unsigned)SILENT_START_MAX_REBUILDS);
    gSilentStartRebuilding = true;
    stop_audio_output();
    start_audio_output(gAudioRing);
    if (attempt == SILENT_START_MAX_REBUILDS)
        LOG_KEEP("Last rebuild for a unit that does not render; Maestro USB stays silent until the "
                 "rate, the device or the helper changes");
}

static dispatch_source_t gRenderMonitorTimer = NULL;

static void start_render_monitor_timer(void)
{
    if (gRenderMonitorTimer) return;
    gRenderMonitorTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    if (!gRenderMonitorTimer) return;
    dispatch_source_set_timer(gRenderMonitorTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              100 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gRenderMonitorTimer, ^{ render_monitor_tick(); });
    dispatch_resume(gRenderMonitorTimer);
}

static void start_reconcile_timer(void)
{
    if (gReconcileTimer) return;
    gReconcileTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    if (!gReconcileTimer) return;
    dispatch_source_set_timer(gReconcileTimer,
        dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
        2 * NSEC_PER_SEC, (uint64_t)(500 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(gReconcileTimer, ^{ reconcile_audio_binding(); });
    dispatch_resume(gReconcileTimer);
    LOG("Device binding reconciliation active (every 2s)");
}

/* ── Direct USB hardware access ────────────────────────────────────────── */

/* Send a vendor control request to the Symphony IO USB device.
   bmRequestType = 0x40 (vendor, host-to-device) for writes.
   bRequest = vendor command code (0x25, 0x26, 0x27, 0x31, 0x50, etc.).
   nValue is split: wValue = nValue >> 16, wIndex = nValue & 0xFFFF. */
/* Forward declarations for USB recovery */
static int open_usb_device(void);
static void close_usb_device(void);
static void shadow_reset(void);
enum { USB_CONFIGURE_SUPERSEDED = -2 };
static int configure_fpga_routing(void);
static int usb_vendor_read(uint8_t bRequest, uint16_t wValue, uint16_t wIndex,
                           void *outBuf, uint16_t len);
static void restore_cached_volume(void);
static int usb_vendor_read(uint8_t bRequest, uint16_t wValue, uint16_t wIndex, void *outBuf, uint16_t len);
static int set_hw_volume(uint32_t output, uint8_t attenuation);
static int set_hw_mute(uint32_t output, bool muted);

/* Check if an IOReturn code indicates a stale/dead USB handle */
static int is_stale_handle_error(IOReturn kr)
{
    return kr == kIOReturnNotResponding  /* 0xE00002ED */
        || kr == kIOReturnNoDevice       /* 0xE00002C0 */
        || kr == kIOReturnAborted        /* 0xE00002EB */
        || kr == (IOReturn)0xE00002D8;   /* kIOReturnTimeout */
}

/* ── 0x30 meter-read backoff ──────────────────────────────────────────────────
   The app polls TDM meters at ~12 reads/s. When EP0 starts failing, continuing
   to poll it at that rate helps nobody: it cannot succeed, it floods the log,
   and every failed transfer carries a 1s usb_vendor_read timeout that stalls the
   serial gQueue -- so volume, mute and routing commands queue up behind reads
   that are already known to be failing.

   So after a failed 0x30, stop issuing 0x30 transfers for a short window and
   fail the reads outright instead. Deliberately NOT answered from a cache: a
   cached payload with status 0 tells the app a transfer succeeded when none
   happened, which is exactly the lie removed in 6586c7b. A meter read that
   cannot run must report that it could not run.

   This is a politeness fix, not the wedge fix. The wedge was a malformed request
   (bank/group in wValue instead of wIndex) and is fixed in 95668ac; see
   Docs/Learnings.md 2026-09-11 (resolved). */
#define METER_BACKOFF_SEC 2.0
static uint64_t gMeterBackoffSince = 0;   /* mach_absolute_time; 0 = not backing off */

static int meter_is_backed_off(void)
{
    if (!gMeterBackoffSince) return 0;
    if (host_ticks_to_sec(mach_absolute_time() - gMeterBackoffSince) < METER_BACKOFF_SEC)
        return 1;
    gMeterBackoffSince = 0;
    return 0;
}

/* Saying "the USB device is not open" at the rate a client asks is not logging,
   it is a denial of service against the log.

   MEASURED 2026-09-13: with the Symphony powered off for four minutes, the app's
   meter loop kept asking at 20 Hz and this one line was written 4,647 times,
   burying the presence and reconnect lines that actually explain what happened.
   The client-side half of this is a 1 Hz backoff in the app's meter loop, but the
   proxy must not depend on every client being well behaved -- the log has to stay
   readable no matter who is asking.

   So: say it once when the refusals start, then at most once every
   GETPROP_QUIET_SEC with a count of what was swallowed, and say it once more when
   reads start working again. No refusal is hidden, only the repetition is.

   Called only from the getProperty handler's dispatch_async onto gQueue, which is
   serial, so the counters need no synchronisation. */
#define GETPROP_QUIET_SEC 5.0
static uint64_t gGetPropDeniedLast = 0;   /* mach ticks of the last line printed */
static uint32_t gGetPropDeniedSince = 0;  /* refusals swallowed since that line */

static void note_getproperty_denied(void)
{
    const uint64_t now = mach_absolute_time();
    if (gGetPropDeniedLast &&
        host_ticks_to_sec(now - gGetPropDeniedLast) < GETPROP_QUIET_SEC) {
        gGetPropDeniedSince++;
        return;
    }
    if (gGetPropDeniedSince) {
        LOG_ERR("getProperty: USB device not open (and %u more since the last line)",
                gGetPropDeniedSince);
    } else {
        LOG_ERR("getProperty: USB device not open");
    }
    gGetPropDeniedSince = 0;
    gGetPropDeniedLast = now;
}

/* One read got through. Close the books on the quiet period so the next outage
   announces itself immediately instead of inheriting this one's timestamp. */
static void note_getproperty_succeeded(void)
{
    if (!gGetPropDeniedLast) return;
    LOG("getProperty: USB device answering again%s",
        gGetPropDeniedSince ? " (refusals in between were not all logged)" : "");
    gGetPropDeniedLast = 0;
    gGetPropDeniedSince = 0;
}

/* Rate-limit recovery: don't attempt more than once per 10 seconds */
static time_t gLastRecoveryAttempt = 0;
/* When the open handle was last fully configured, so the same enumeration is not
   configured twice.

   A power cycle with Maestro open is seen by two observers. The app's meter
   polling hits the dead handle first and try_recover_usb() reopens and
   configures the unit the moment it is back on the bus. Up to a second later
   CoreAudio publishes the audio device and devices_changed_callback() calls
   init_usb_hardware(), which used to run the whole sequence again: preference
   lock back ON, clock source, some seventy routing and mixer writes, unlock --
   on a unit that had just been unlocked and was about to start streaming.

   Seen 2026-11-13, twice out of two: 11:58:42 then 11:58:43 (3,392 late frames
   and audible clicking afterwards), and 12:02:26.27 then 12:02:26.47 (control
   endpoint wedged six seconds later). Two reconnects that same session with
   Maestro closed -- one observer, one init -- were clean. That is a small
   sample and other things differed, so it is a correlation, not a proven
   cause; but the second pass does nothing the first did not.

   Cleared whenever the handle closes, so a new enumeration is always
   configured. */
static uint64_t gConfiguredAtNs = 0;   /* CLOCK_MONOTONIC; 0 = this handle is unconfigured */
#define MAESTRO_RECONFIGURE_HOLDOFF_NS (5ull * 1000000000ull)

static int configured_recently(uint64_t nowNs, uint64_t configuredAtNs)
{
    return configuredAtNs != 0 && nowNs >= configuredAtNs
        && nowNs - configuredAtNs < MAESTRO_RECONFIGURE_HOLDOFF_NS;
}

/* Re-entrancy guard: configure_fpga_routing() calls usb_vendor_write() which
   can fail and call try_recover_usb() again — must prevent that loop. */
static int gRecoveryInProgress = 0;
static int gRecoveryFailures  = 0;   /* consecutive failed recoveries */
static int gRecoveryDisarmed  = 0;   /* set after MAX_RECOVERY_FAILURES; stops thrash */
#define MAX_RECOVERY_FAILURES 3

static IOReturn usb_timed_request(IOUSBDevRequest *req)
{
    IOUSBDevRequestTO timed = {
        .bmRequestType = req->bmRequestType, .bRequest = req->bRequest,
        .wValue = req->wValue, .wIndex = req->wIndex, .wLength = req->wLength,
        .pData = req->pData, .noDataTimeout = 150, .completionTimeout = 150
    };
    IOReturn result = (*gUSBDev)->DeviceRequestTO(gUSBDev, &timed);
    req->wLenDone = timed.wLenDone;
    return result;
}

static IOReturn usb_control_request(IOUSBDevRequest *req)
{
    /* As 0.9.39, also while an unlock is owed: only the owed unlock write
       itself is timed (service_owed_unlock). */
    return (*gUSBDev)->DeviceRequest(gUSBDev, req);
}

/* Does endpoint 0 actually answer?

   This is the ONLY way to tell a recovered device from a wedged one, and skipping
   it is what made recovery thrash. The failure this proxy actually sees is a
   DEVICE-SIDE EP0 wedge, not an invalid host handle: at both 2026-09-11 failures
   ResetDevice() returned kIOReturnSuccess while the very next transfer still
   returned 0xE00002ED. The IOService and the port were alive; the unit was not
   answering. open_usb_device() cannot detect that — it only does
   IOServiceGetMatchingService on VID/PID plus USBDeviceOpen/OpenSeize, so it
   SUCCEEDS against a wedged unit, and recovery would then report success and fire
   configure_fpga_routing() (~10 EP0 writes) plus restore_cached_volume() at a
   device answering nothing, every cooldown period, forever.

   0x26 (speaker volume) is the probe because the device demonstrably answers it
   when healthy — 5 successful `getProperty cmd=0x26` reads in the reference log —
   while both wedges failed it. One probe read is strictly less EP0 traffic than
   the dozen blind writes it gates. */
static IOReturn ep0_probe(void)
{
    if (!gUSBDev) return kIOReturnNotOpen;
    uint8_t test = 0;
    IOUSBDevRequest req = {
        .bmRequestType = USBmakebmRequestType(kUSBIn, kUSBVendor, kUSBDevice),
        .bRequest = VCMD_SPEAKER_VOL, .wValue = 0, .wIndex = 0,
        .wLength = 1, .pData = &test, .wLenDone = 0
    };
    IOReturn kr = usb_control_request(&req);
    if (kr != kIOReturnSuccess)
        LOG("EP0 liveness probe (0x%02X) failed: 0x%08X", VCMD_SPEAKER_VOL, kr);
    return kr;
}

static int ep0_is_live(void) { return ep0_probe() == kIOReturnSuccess; }

/* Whether the open handle is left over from before an unplug or power cycle.
   open_usb_device() keeps an existing handle, so after a replug the handle can
   still point at the device instance that was destroyed. Asking it anything
   then answers "no device" (0xE00002C0) while the unit that came back is on
   the bus and published. That is not a wedged unit and not a unit that is off
   the bus: close the handle and open the device that is there.
   Seen 2026-11-17 23:44 (diagnostics capture): the replugged unit was treated
   as wedged, hardware init was skipped (no routing, XMOS left locked: meters
   but no sound), and recovery then waited for an arrival that had already
   happened. */
static bool handle_is_from_before_replug(IOReturn kr, bool unitPublished)
{
    return kr == kIOReturnNoDevice && unitPublished;
}

/* Try to recover a stale USB handle by closing and reopening the device.
   Returns 0 on success (device reopened + FPGA reconfigured + volume restored).
   Strategy:
     1. Wait half a second and ask the unit once (no port reset: see Step 1)
     2. Close and retry open with increasing backoff delays

   DO NOT re-add an unconditional USBDeviceReEnumerate() escalation here. It reads
   like a harmless "software unplug/replug", but on a Symphony IO MKI it is a
   one-way door: the unit leaves the USB bus and does NOT come back, so the only
   remaining recovery is a physical Apogee power cycle. That cost two power cycles
   while a front-panel meter write (0x10) was wrongly blamed for the departure —
   the write had succeeded; a 0x30 meter read timed out with
   kIOUSBTransactionTimeout (0xE0004051), the follow-on 0xE00002ED was classified
   as a dead handle, and this function pushed the device off the bus.
   The authority for this is Apple's, not Apogee's. IOUSBLib.h:1459-1480 says
   USBDeviceReEnumerate "will send a terminate message to all clients ... emulating
   an unplug" and "should be used by clients wishing to take advantage of the Device
   Firmware Update Class specification" — i.e. it is a DFU tool by design.
   IOUSBLib.h:1200-1216 confirms ResetDevice "will not reenumerate the device".
   Since 2026-12-20 recovery does not call ResetDevice either (see Step 1).

   Do NOT cite og_source for this, and do not repeat the earlier claim that every
   USBDeviceReEnumerate in og_source is a DFU path — that is false.
   og_source/generic/USB/ApoUSB.cpp:1009-1015 is ApoUSB::ResetDevice(), a
   general-purpose helper whose body is ResetDevice() followed immediately by
   USBDeviceReEnumerate(...,0), and it is reached from a NON-DFU path at
   og_source/generic/USB/ApoUSB.cpp:325-329 ("Reopen and reset the device for
   normal use"). Apogee's generic reset was exactly the pattern removed here.
   Likewise ApoUSB.cpp:1369 is a case label in ApoUSB::PrintUSBErr(), an error-code
   to string table that ApoUSB.cpp never calls — it is not evidence of any policy
   toward kIOUSBTransactionTimeout. (Note og_source has 8 copies of ApoUSB.cpp at
   two different line offsets, so cite the full path, never a bare filename.)
   Full write-up: Docs/Learnings.md 2026-09-11 (night).

   To opt back in for a deliberate experiment, launchd gives this daemon only the
   EnvironmentVariables in its plist, so `launchctl setenv` will NOT work (that
   writes the GUI domain). Add the variable to
   /Library/LaunchDaemons/com.danielraffel.Maestro.volumeproxy.plist and
   `sudo launchctl kickstart -k system/com.danielraffel.Maestro.volumeproxy`. */
/* Recovery must not configure a unit that is still starting up.

   When the Symphony is power-cycled with Maestro open, the app's meter polling
   hits the dead handle and lands here. The old code then retried the open until
   the unit was back on the bus and immediately sent the whole configuration --
   preference lock, clock source, routing, mixer, unlock -- half a second to
   three quarters of a second BEFORE macOS had finished bringing up the unit's
   audio interface (2026-11-13: configured 11:58:42.48, device published
   11:58:43.23; configured 12:18:21.28, published 12:18:21.94). Those reconnects
   were followed by digital clicking that lasted until a USB replug. With Maestro
   closed nothing polls, recovery never runs, and the unit is configured once by
   the "USB device appeared" path after macOS has published it; every one of
   those reconnects was clean.

   So: if CoreAudio does not currently list the audio device, the unit is off the
   bus or still coming up. Close the control handle, send nothing, and let the
   device-list listener do the single configuration at the right time. This is
   not a failed recovery and does not count toward disarming. It also means
   recovery no longer blocks gQueue for seconds waiting for a unit to boot. */
static int defer_to_device_listener(const char *why)
{
    LOG("USB recovery: %s — closing the control handle and waiting for the "
        "audio device to appear (nothing is sent to a unit that is starting up)", why);
    close_usb_device();
    gRecoveryInProgress = 0;
    return -1;
}

/* Service a due unlock before recovery can occupy gQueue. Skip a sleep
   that would cross the deadline and let the normal USB paths retry later. */
static bool recovery_can_wait(uint64_t waitNs)
{
    /* Recovery runs exactly as in 0.9.39. An owed unlock is attempted at its
       entry and before each of its sleeps (longest 5 s), so a release that
       falls due while recovery holds this queue waits at most one sleep. */
    (void)waitNs;
    service_owed_unlock();
    return true;
}

static bool usb_enumeration_matches_open_handle(void);
static bool usb_audio_unit_in_registry(void);
static int try_recover_usb(bool mayBeTransient)
{
    if (!recovery_can_wait(0)) return -1;

    /* Prevent re-entrant recovery from writes inside configure_fpga_routing() */
    if (gRecoveryInProgress) return -1;

    /* Give up permanently after repeated failures. Without this the 10s cooldown
       is the ONLY brake, and a device-side wedge means a real USB port reset plus
       a dozen EP0 writes at a unit that answers nothing, every 10s, forever — on
       the same serial gQueue that serves the volume/mute XPC path. Fail-fast is
       correct here: the fix for a wedged unit is Tools/unwedge.sh or a power
       cycle, neither of which this daemon can do. */
    if (gRecoveryDisarmed) return -1;

    /* Rate limit — avoid thrashing if USB is truly gone */
    time_t now = time(NULL);
    if (now - gLastRecoveryAttempt < 10) {
        LOG("USB recovery skipped — last attempt %lds ago (cooldown 10s)",
            (long)(now - gLastRecoveryAttempt));
        return -1;
    }
    gLastRecoveryAttempt = now;
    gRecoveryInProgress = 1;

    LOG("USB handle stale — attempting recovery...");

    if (find_usb_device() == kAudioObjectUnknown)
        return defer_to_device_listener("the audio device is not present");

    /* Step 1: a pause and one look, NOT a port reset.
       No Symphony controller in Apogee's original resets the unit when a
       transfer fails (the generic ApoUSB resets are a firmware-update path,
       ApoUSB.cpp:1240, and the Apogee ONE's wake path, ApoUSB.cpp:328 from
       ONEDeviceController.cpp:2137). 2026-12-20 (tester diagnostics, 0.9.58): one clock read failed
       with a bus transaction error 0.3 s after audio started on a unit that had
       been on for 5.6 s; the ResetDevice here aborted its three audio streams,
       and the unit never answered again until it was switched off and on (and
       a unit left like that is not found when the Mac restarts). No log has
       ever shown the reset bring a unit back. So: wait, ask once, and if the
       unit answers, carry on with what it already holds -- nothing was reset,
       so nothing is configured again. */
    if (gUSBDev) {
        /* mayBeTransient: the transfer failed without the bus saying the unit
           is gone (not "no device"). Otherwise the look below only tells a
           handle from before a replug from a unit that is off the bus. */
        /* Never delay a sleep or shutdown: no pause while the power lock is
           being written (set_power_lock: "one try, never delay the Mac"). */
        if (mayBeTransient && !gPowerLockRequested) {
            if (!recovery_can_wait(500 * NSEC_PER_MSEC)) {
                gRecoveryInProgress = 0;
                return -1;
            }
            usleep(500000);
        }
        IOReturn kr = ep0_probe();
        /* Only the enumeration this handle opened: an answer from anything
           else goes through the reopen below, which configures what is there. */
        if (mayBeTransient && kr == kIOReturnSuccess && usb_enumeration_matches_open_handle()) {
            LOG("USB recovery: the unit answers again after a pause — no reset, nothing to restore");
            gRecoveryFailures  = 0;
            gRecoveryInProgress = 0;
            return 0;
        }
        /* The handle saying "no device" while Core Audio lists the unit: the
           handle is from before a replug and the listener will not fire again;
           one reopen tells that apart from Core Audio lagging an unplug. */
        if (kr == kIOReturnNoDevice) {
            if (handle_is_from_before_replug(kr, find_usb_device() != kAudioObjectUnknown)) {
                close_usb_device();
                if (open_usb_device() == 0 && ep0_is_live()) {
                    LOG("USB recovery: the handle was from before a replug — reopened the unit that is here");
                    if (configure_fpga_routing() != USB_CONFIGURE_SUPERSEDED) restore_cached_volume();
                    gRecoveryFailures  = 0;
                    gRecoveryInProgress = 0;
                    return 0;
                }
            }
            return defer_to_device_listener("the unit is off the bus");
        }
        LOG("USB recovery: %s; reopening the handle (no port reset)",
            kr == kIOReturnSuccess ? "reopening to configure what is there" : "the unit still does not answer");
    }

    /* Step 2: NOT a re-enumerate. See the header comment — on this device
       USBDeviceReEnumerate() is unrecoverable without a physical power cycle, so
       it is opt-in only. A genuinely stale handle is cleared by close + reopen
       below, which leaves the unit on the bus either way. */
    /* Exact "1" match, not truthiness: a bare getenv() test makes
       MAESTRO_ALLOW_USB_REENUMERATE=0 ENABLE re-enumeration, which is the
       opposite of what anyone setting it to 0 intends. Matches the Swift gate in
       Apps/Maestro/MaestroDevice/SymphonyIOPropertyMapper.swift:57-58. */
    const char *reenum = getenv("MAESTRO_ALLOW_USB_REENUMERATE");
    if (gUSBDev && reenum && strcmp(reenum, "1") == 0) {
        LOG("MAESTRO_ALLOW_USB_REENUMERATE set — forcing re-enumeration.");
        LOG("  WARNING: the Symphony typically does NOT return from this; expect");
        LOG("  to power-cycle the Apogee to get it back.");
        IOReturn kr = (*gUSBDev)->USBDeviceReEnumerate(gUSBDev, 0);
        LOG("USBDeviceReEnumerate: 0x%08X (%s)", kr,
            kr == kIOReturnSuccess ? "OK — device will re-enumerate" : "failed");
    }

    close_usb_device();

    /* Step 3: Retry open with increasing delays (a unit that is coming back needs time) */
    int delays_ms[] = { 1000, 2000, 3000, 4000, 5000 };
    for (int i = 0; i < 5; i++) {
        /* The USB Audio unit is no longer in the registry, which does not lag
           the bus as Core Audio can: it left the bus,
           or changed mode (to Pro Tools HD, control-only). Hand over now
           instead of looking for the old mode for up to 15 s: the listener
           and the control-only path take it from here. 2026-12-20 (tester
           diagnostics): 12 s spent looking for USB Audio after the unit had
           re-enumerated as Pro Tools HD. */
        if (!usb_audio_unit_in_registry())
            return defer_to_device_listener("the unit left USB Audio (unplugged, or another mode)");
        if (!recovery_can_wait((uint64_t)delays_ms[i] * NSEC_PER_MSEC)) {
            gRecoveryInProgress = 0;
            return -1;
        }
        usleep(delays_ms[i] * 1000);
        if (open_usb_device() == 0) {
            /* Reopening proves nothing on its own — see ep0_is_live(). Only
               reconfigure a device that is actually answering. */
            if (ep0_is_live()) {
                /* Back on the bus and answering, but if macOS has not published
                   the audio device yet the unit is mid start-up (a reset
                   re-enumerates it too). Leave the configuration to the
                   listener. */
                if (find_usb_device() == kAudioObjectUnknown) {
                    gRecoveryFailures = 0;
                    return defer_to_device_listener(
                        "the unit answers but its audio device is not published yet");
                }
                if (configure_fpga_routing() != USB_CONFIGURE_SUPERSEDED) restore_cached_volume();
                gRecoveryFailures  = 0;
                gRecoveryInProgress = 0;
                LOG("USB recovery succeeded on attempt %d (reopen, EP0 answers)", i + 1);
                return 0;
            }
            LOG("USB recovery attempt %d: reopened but EP0 does not answer "
                "(device-side wedge, not a stale handle) — not reconfiguring", i + 1);
            close_usb_device();
            continue;
        }
        LOG("USB recovery attempt %d failed, retrying...", i + 1);
    }
    gRecoveryInProgress = 0;
    if (++gRecoveryFailures >= MAX_RECOVERY_FAILURES) {
        gRecoveryDisarmed = 1;
        LOG_ERR("USB recovery failed %d times consecutively — DISARMING recovery.",
                gRecoveryFailures);
        LOG_ERR("  The unit is wedged device-side; more EP0 traffic cannot fix it.");
        LOG_ERR("  Unplug and replug the Apogee's USB cable to force a real");
        LOG_ERR("  re-enumeration; power-cycle the unit only if that fails. Then");
        LOG_ERR("  restart this daemon (sudo Tools/deploy-proxy.sh --no-build).");
        LOG_ERR("  (Tools/unwedge.sh is for the ThunderBridge dext, not this USB path.)");
    } else {
        LOG_ERR("USB recovery failed after 5 attempts (%d/%d before disarming)",
                gRecoveryFailures, MAX_RECOVERY_FAILURES);
    }
    return -1;
}

/* ── What the unit holds (the write shadow) ────────────────────────────── */
/* What this helper has written to the unit it has open, and the unit took:
   the routing table (0x31, destination -> source) and the digital format
   settings (0x34 OpticalFormat, 0x35/0x36 S/PDIF Coax Replaces/Mirrors, per
   board). Every write to the unit goes through usb_vendor_write, configure's
   and Maestro's alike, and nothing else changes these on the unit while it
   stays enumerated, so after configure_fpga_routing this is the direct table.
   Forgotten whenever the handle closes (an unplug, a power cycle, a reset):
   unknown then, until written again.

   Maestro asks for it ("getWriteShadow") at the start of its connect
   restore and skips a route or a digital setting the unit already holds.
   0.9.25 rewrote every saved route, both headphones and the optical format
   while USB audio was playing, about 3 s after a replug, and the owner heard
   the audio stop briefly; with Maestro closed (configure alone, before the
   stream starts) it did not. */
#define SHADOW_DIGITAL_FIRST 0x34
#define SHADOW_DIGITAL_COUNT 3
static int16_t gRouteShadow[256];                       /* -1: unknown */
static int16_t gDigitalShadow[SHADOW_DIGITAL_COUNT][2]; /* -1: unknown */

/* How many times configure_fpga_routing has started on any unit since this
   helper started. Every configure puts every output and both headphones back
   on the direct table, also the ones Maestro never hears about (a stale
   handle reopened by try_recover_usb, where its reads never answer
   "no unit"). Sent with getWriteShadow; Maestro restores the saved routing
   when it changes. gQueue only. */

static void shadow_reset(void)
{
    for (unsigned i = 0; i < 256; i++) gRouteShadow[i] = -1;
    for (unsigned c = 0; c < SHADOW_DIGITAL_COUNT; c++) gDigitalShadow[c][0] = gDigitalShadow[c][1] = -1;
}

/* A write reached the unit (ok) or did not: what it now holds. */
static void shadow_note_write(uint8_t bRequest, uint32_t nValue, const uint8_t *data, uint16_t len, int ok)
{
    if (bRequest == 0x31 && data) {
        for (uint16_t i = 0; i + 1 < len; i += 2)
            gRouteShadow[data[i]] = ok ? (int16_t)data[i + 1] : -1;
    } else if (bRequest >= SHADOW_DIGITAL_FIRST && bRequest < SHADOW_DIGITAL_FIRST + SHADOW_DIGITAL_COUNT
               && nValue <= 1 && data && len >= 1) {
        gDigitalShadow[bRequest - SHADOW_DIGITAL_FIRST][nValue] = ok ? (int16_t)data[0] : -1;
    }
}

enum { USB_WRITE_NORMAL = -1, USB_WRITE_REPLAY = -2, USB_WRITE_CONFIGURE = -3 };

static int usb_vendor_write_raw(uint8_t bRequest, uint32_t nValue, void *data, uint16_t len,
                                int configurePair, bool *complete);

static int usb_vendor_write(uint8_t bRequest, uint32_t nValue,
                            void *data, uint16_t len)
{
    bool hpLevel = bRequest == VCMD_HEADPHONE_VOL;
    bool hpMute = bRequest == VCMD_HEADPHONE_MUTE;
    bool headphone = nValue <= 1 && (hpLevel || hpMute);
    if (headphone) forget_unidentified_headphone(nValue, hpLevel, hpMute);
    const int err = usb_vendor_write_raw(bRequest, nValue, data, len, USB_WRITE_NORMAL, NULL);
    if (headphone) forget_unidentified_headphone(nValue, hpLevel, hpMute);
    shadow_note_write(bRequest, nValue, (const uint8_t *)data, len, err == 0);
    /* Configure writes use usb_vendor_write_raw directly.  A successful
       0x31 write through this wrapper therefore comes from Maestro's app
       path and consumes protection for either channel of the pair. */
    if (!err && bRequest == VCMD_AUDIO_ROUTING && data) {
        const uint8_t *route = data;
        for (uint16_t i = 0; i + 1 < len; i += 2) {
            unsigned destination = route[i];
            unsigned bit = silenced_channel_bit(destination);
            if (bit < 36) {
                gSilencedChannels &= ~(1ull << bit);
                refresh_silenced_pairs();
            }
        }
    }
    return err;
}

/* Whether the unit already holds a digital format write (0x34 OpticalFormat,
   0x35/0x36 S/PDIF Coax, board 0 or 1): this helper wrote that value since
   it opened the unit and the unit took it. Unknown is not held. */
static bool shadow_holds_digital(uint8_t bRequest, uint32_t nValue, const uint8_t *data, uint16_t len)
{
    if (bRequest < SHADOW_DIGITAL_FIRST || bRequest >= SHADOW_DIGITAL_FIRST + SHADOW_DIGITAL_COUNT
        || nValue > 1 || !data || len != 1)
        return false;
    const int16_t held = gDigitalShadow[bRequest - SHADOW_DIGITAL_FIRST][nValue];
    return held >= 0 && held == data[0];
}

/* Maestro's setProperty write: a digital format setting the unit already
   holds is not sent again (*held set) and counts as written. Maestro 1142
   wrote both boards' optical format at every connect, just after this
   helper's configure had set the same values, while USB audio played. */
static int set_property_write(uint8_t bRequest, uint32_t nValue, void *data, uint16_t len, bool *held)
{
    *held = shadow_holds_digital(bRequest, nValue, (const uint8_t *)data, len);
    if (*held) return 0;
    return usb_vendor_write(bRequest, nValue, data, len);
}

/* App protocol opcodes with defined effects. Only a firmware routing reset
   or an unknown operation invalidates routes wholesale. Digital format is
   tracked per write until the handle closes or the port resets. */
static bool invalidates_route_shadow(uint8_t command)
{
    switch (command) {
    case 0x03: case 0x04:                                  // clock
    case 0x10: case 0x11: case 0x12: case 0x13:            // meters
    case 0x20: case 0x21: case 0x22: case VCMD_SPEAKER_MODE:
    case 0x30: case VCMD_AUDIO_ROUTING: case 0x32: case 0x33:
    case VCMD_OPTICAL_FORMAT: case 0x35: case 0x36:
    case VCMD_CLOCK_MODE: case 0x51: case 0x52: case 0x53: case 0x54:
    case 0x60: case 0x81: case 0x82: case 0x83: case 0x84:
    case 0x91: case 0x92: case 0x93: case 0x94:
    case 0xa0: case 0xa1: case 0xa6:                      // unit and boards
    case 0xb0: case 0xb1: case 0xb2: case 0xb3:            // mixer
    case 0xc0: case 0xc3: case 0xc4: case 0xc5: case 0xc6:
    case 0xc7: case 0xc8: case 0xc9: case 0xca:            // preamp
    case 0xdb: case 0xde: case 0xe7: case 0xe8: case 0xe9:
    case 0xf1: case 0xf2: case 0xf3: case 0xfe: case 0xff:
        return false;
    case VCMD_RESET_ROUTING:
    default:
        return true;
    }
}

static bool prepare_app_write(ProtectedRow target, uint8_t command, const uint8_t *data, uint16_t length)
{
    if (!discard_for_write(command)) return true;
    bool reset = invalidates_route_shadow(command);
    discard_plans(identified_row(target) ? target.identity : 0,"app write",reset);
    /* Any app write that discards a plan may have changed what the replay
       left on the unit (an older app's restore begins by silencing the
       mixer-fed pairs). The unit no longer provably holds the applied plan,
       so the next app launch must restore in full. */
    gAppliedConfigure = 0;
    if (reset) memset(gRouteShadow,-1,sizeof gRouteShadow);
    return command != VCMD_AUDIO_ROUTING || observe_routes(target,data,length,false);
}

static int usb_vendor_write_raw(uint8_t bRequest, uint32_t nValue,
                                void *data, uint16_t len, int configurePair, bool *complete)
{
    if (complete && !gUSBDev) *complete = false;
    if (!gUSBDev) return -1;

    IOUSBDevRequest req;
    req.bmRequestType = USBmakebmRequestType(kUSBOut, kUSBVendor, kUSBDevice);
    req.bRequest      = bRequest;
    req.wValue        = (uint16_t)(nValue >> 16);
    req.wIndex        = (uint16_t)(nValue & 0xFFFF);
    req.wLength       = len;
    req.pData         = data;
    req.wLenDone      = 0;

    const uint64_t configure = gConfigureCount;
    if (configurePair >= 0) {
        gAppliedConfigure = 0;
        if (gConfigurePairMask & (1u << configurePair)) ((uint8_t *)data)[1] = ROUTE_SRC_NONE;
    }
    ProtectedRow target = open_plan_key();
    bool identified = identified_row(target);
    if (configurePair == USB_WRITE_NORMAL && !prepare_app_write(target,bRequest,data,len)) return -1;
    IOReturn kr = usb_control_request(&req);
    if (configurePair != USB_WRITE_REPLAY && kr != kIOReturnSuccess && is_stale_handle_error(kr)) {
        LOG_ERR("USB vendor write cmd=0x%02X failed: 0x%08X (stale handle)", bRequest, kr);
        if (try_recover_usb(kr != kIOReturnNoDevice) == 0) {
            if (configurePair != USB_WRITE_NORMAL && configure != gConfigureCount) return -1;
            if (configurePair == USB_WRITE_NORMAL) {
                if (!identified || !identified_row(open_plan_key()) || !same_pair_key(target,open_plan_key())) return -1;
                if (!prepare_app_write(target,bRequest,data,len)) return -1;
            }
            req.wLenDone = 0;
            kr = usb_control_request(&req);
        }
    }
    const bool full = kr == kIOReturnSuccess && req.wLenDone == len;
    if (full && configurePair == USB_WRITE_NORMAL && bRequest == VCMD_AUDIO_ROUTING) observe_routes(target,data,len,true);
    if (complete) *complete &= full;
    if (configurePair == USB_WRITE_CONFIGURE) shadow_note_write(bRequest,nValue,data,len,kr == kIOReturnSuccess);
    if (kr == kIOReturnSuccess && (configurePair != USB_WRITE_REPLAY || full)) {
        if (bRequest == VCMD_PREF_LOAD_LOCK && nValue == 0 && len == 1 && *(uint8_t *)data == 0)
            clear_owed_unlock("unlock write", true);
        return 0;
    }

    LOG_ERR("USB vendor write cmd=0x%02X failed: 0x%08X", bRequest, kr);
    return -1;
}

/* Legacy IDs collide with other products, including JAM. Use the same
   names for the picker and for the service we actually open. */
static CFStringRef control_product_name(uint32_t product)
{
    if (product == 0x09) return CFSTR("Symphony I/O : Pro Tools HD");
    if (product == 0x08) return CFSTR("Symphony I/O : Standalone");
    return NULL;
}

/* Match the same Symphony IO service for opening and enumeration checks. */
static CFMutableDictionaryRef usb_matching_pid(uint16_t product)
{
    /* Match IOUSBHostDevice by vendor + product ID */
    CFMutableDictionaryRef matchDict = IOServiceMatching("IOUSBHostDevice");
    if (!matchDict) {
        /* Fallback to legacy class name */
        matchDict = IOServiceMatching(kIOUSBDeviceClassName);
    }
    if (!matchDict) return NULL;

    CFNumberRef vid = CFNumberCreate(NULL, kCFNumberIntType,
                                     &(int){APOGEE_VID});
    CFNumberRef pid = CFNumberCreate(NULL, kCFNumberIntType,
                                     &(int){product});
    CFDictionarySetValue(matchDict, CFSTR(kUSBVendorID),  vid);
    CFDictionarySetValue(matchDict, CFSTR(kUSBProductID), pid);
    const void *name = control_product_name(product);
    if (name) {
        const void *key = CFSTR("USB Product Name");
        CFDictionaryRef properties = CFDictionaryCreate(NULL, &key, &name, 1,
                                      &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(matchDict, CFSTR(kIOPropertyMatchKey), properties);
        CFRelease(properties);
    }
    CFRelease(vid);
    CFRelease(pid);
    return matchDict;
}

static CFMutableDictionaryRef usb_device_matching(void)
{
    return usb_matching_pid(SYMPH_IO_PID);
}

static uint64_t usb_registry_entry_id(io_service_t svc)
{
    uint64_t id = 0;
    return IORegistryEntryGetRegistryEntryID(svc, &id) == kIOReturnSuccess ? id : 0;
}

/* quiet: the caller has already logged a failed open of this enumeration. */
typedef struct { unsigned slot, pid; uint64_t attachment; } ControlLabel;

static ControlLabel control_label(const ControlOnlySession *s)
{
    if (!s) return (ControlLabel){0};
    pthread_mutex_lock(&gControlStatusLock);
    ControlLabel label = {s->logSlot, s->pid, s->attachment};
    pthread_mutex_unlock(&gControlStatusLock);
    return label;
}

#define UNIT_LOG(log, label, fmt, ...) do { \
    ControlLabel tag = (label); \
    if (tag.slot) log("Symphony %u · %s · PID 0x%02X · attachment %llu: " fmt, \
        tag.slot, (tag.pid == 0x0f || tag.pid == 0x09) ? "HD" : "Standalone", \
        tag.pid, tag.attachment, ##__VA_ARGS__); \
    else log(fmt, ##__VA_ARGS__); \
} while (0)

static IOUSBDeviceInterface245 **open_ep0(io_service_t svc, bool seize, bool quiet, const bool *unlockOwed, ControlOnlySession *session)
{
    /* Create plugin interface → USB device interface */
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn kr = IOCreatePlugInInterfaceForService(
        svc, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID,
        &plugin, &score);
    IOObjectRelease(svc);

    if (kr != kIOReturnSuccess || !plugin) {
        if (!*unlockOwed && !quiet) UNIT_LOG(LOG_ERR, control_label(session), "IOCreatePlugInInterface failed: 0x%08X", kr);
        return NULL;
    }

    IOUSBDeviceInterface245 **dev = NULL;
    HRESULT hr = (*plugin)->QueryInterface(
        plugin,
        CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID245),
        (LPVOID *)&dev);
    IODestroyPlugInInterface(plugin);

    if (hr != S_OK || !dev) {
        if (!*unlockOwed && !quiet) UNIT_LOG(LOG_ERR, control_label(session), "QueryInterface for USB device failed");
        return NULL;
    }

    /* Open the device (non-exclusive — we only need EP0 vendor requests) */
    kr = (*dev)->USBDeviceOpen(dev);
    if (seize && kr == kIOReturnExclusiveAccess) {
        /* Another process has exclusive access — seize it (we're root) */
        kr = (*dev)->USBDeviceOpenSeize(dev);
    }
    if (kr != kIOReturnSuccess) {
        if (!*unlockOwed && !quiet) UNIT_LOG(LOG_ERR, control_label(session), "USBDeviceOpen failed: 0x%08X", kr);
        (*dev)->Release(dev);
        return NULL;
    }

    return dev;
}

static bool registry_number(io_registry_entry_t entry, CFStringRef key, uint32_t *value);

/* Whether macOS has finished setting the Symphony up: its USB driver selects
   a configuration (the registry's kUSBCurrentConfiguration), and only then do
   the audio interfaces and "Symphony I/O : USB Audio" exist.

   USBDeviceOpen is an exclusive open of the device. Opened before that point,
   macOS cannot select the configuration, so the audio device never appears
   and Maestro shows the Symphony as disconnected until it is switched off and
   on. That is what a start with the Mac happens to do: this helper starts with
   the Mac and finds the Symphony mid-way through its enumeration (tester's
   diagnostics, 0.9.54, 2026-12-19: opened at 09:06:38.92, enumerated at
   09:06:39.22, no kUSBCurrentConfiguration two minutes later; after an off and
   on, configuration 1 and connected). A Symphony switched on later was never
   affected: then the helper opens it when its audio device appears, which is
   after the configuration. So the helper waits for the configuration before it
   opens the device; the device-list listener opens it once the audio device
   appears. */
static bool usb_device_configured(io_service_t svc)
{
    uint32_t configuration = 0;
    return registry_number(svc, CFSTR("kUSBCurrentConfiguration"), &configuration) && configuration != 0;
}

/* Open the Symphony IO USB device by VID/PID.  Returns 0 on success. */
static int open_usb_device(void)
{
    if (pair_active()) return -1;  /* includes asynchronous close */
    if (gUSBDev) return 0;  /* already open */

    CFMutableDictionaryRef matchDict = usb_device_matching();
    if (!matchDict) {
        if (!gUnlockOwed) LOG_ERR("IOServiceMatching failed");
        return -1;
    }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, matchDict);
    /* matchDict consumed by IOServiceGetMatchingService */
    if (!svc) {
        if (!gUnlockOwed) LOG("USB device not found (VID=0x%04X PID=%u)", APOGEE_VID, SYMPH_IO_PID);
        return -1;
    }

    const uint64_t registryID = usb_registry_entry_id(svc);
    if (!usb_device_configured(svc)) {
        static uint64_t sLoggedRegistryID = UINT64_MAX;
        if (sLoggedRegistryID != registryID && !gUnlockOwed)
            LOG_KEEP("Symphony on USB: macOS has not finished setting it up; opening it once its audio device appears");
        sLoggedRegistryID = registryID;
        IOObjectRelease(svc);
        return -1;
    }
    IOUSBDeviceInterface245 **dev = open_ep0(svc, true, false, &gUnlockOwed, NULL);
    if (!dev) return -1;
    gReplayAudioDevice = find_usb_device();
    gOpenedAtNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    gUSBDev = dev;
    gUSBRegistryID = registryID;
    if (!gUnlockOwed) LOG("USB device opened (VID=0x%04X PID=%u)", APOGEE_VID, SYMPH_IO_PID);
    return 0;
}

static void close_usb_device(void)
{
    stop_replay("unit closed");
    gAppliedConfigure = 0;
    gConfigurePairMask = gSilencedPairs = 0;
    gSilencedChannels = 0;
    gEmptyCardConfirmAt = 0;
    gUnitIdentity = 0;
    reset_follow_unit_state();
    gHeadphoneRestoreReady = false;
    memset(gHeadphoneLevelRestorePending, 0, sizeof gHeadphoneLevelRestorePending);
    memset(gHeadphoneMuteRestorePending, 0, sizeof gHeadphoneMuteRestorePending);
    gConfiguredAtNs = 0;   /* whatever is opened next is a new enumeration */
    gUSBRegistryID = 0;
    shadow_reset();        /* and what it holds is not known */
    if (!gUSBDev) return;
    (*gUSBDev)->USBDeviceClose(gUSBDev);
    (*gUSBDev)->Release(gUSBDev);
    gUSBDev = NULL;
    if (!gUnlockOwed) LOG("USB device closed");
}

enum { ControlRequestMS = 150, ControlBootMS = 30000 };

/* A unit that has just powered on can hold a request for seconds, and not
   only its first: in Pro Tools HD mode the first read was answered in 1 ms
   and a request 0.4 s and 1.5 s later was held past 150 ms (two reports,
   2026-12-17). Cutting a held request short left the control endpoint
   refusing every request until the Mac restarted, so Maestro stayed connected
   with empty Input and Output pages. For this long after opening the unit,
   every request therefore gets the patient deadline. The original set no
   short deadline at all. Evidence: og_source/symphonymk1/ext/maestro2/
   generic/USB/ApoUSB.cpp:580 (DeviceRequest). */
#define CONTROL_GRACE_NS (30 * NSEC_PER_SEC)

static bool control_transfer(ControlOnlySession *session, bool read, uint8_t command, uint16_t value, uint16_t index,
                             void *data, uint16_t length, uint32_t timeoutMS)
{
    if (!session->dev) return false;
    const uint64_t began = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    const bool settling = began - session->openedNs < CONTROL_GRACE_NS;
    const bool firstRead = timeoutMS == ControlBootMS;   /* logs its own outcome */
    if (settling && timeoutMS < ControlBootMS) timeoutMS = ControlBootMS;
    IOUSBDevRequestTO req = {
        .bmRequestType = USBmakebmRequestType(read ? kUSBIn : kUSBOut, kUSBVendor, kUSBDevice),
        .bRequest = command, .wValue = value, .wIndex = index, .wLength = length,
        .pData = data, .noDataTimeout = timeoutMS, .completionTimeout = timeoutMS
    };
    /* A write that reports success with fewer bytes than sent did not land:
       a sequence such as "clear Dim, clear Mute, change format" must stop there. */
    /* A slow reply belongs to the slot shown when it was submitted. */
    const ControlLabel label = session->worker ? control_label(session) :
        (ControlLabel){session->logSlot, session->pid, session->attachment};
    if (control_retiring(session)) return false;
    const IOReturn result = (*session->dev)->DeviceRequestTO(session->dev, &req);
    if (control_retiring(session)) return false;  /* do not consume a late completion */
    bool ok = result == kIOReturnSuccess && req.wLenDone == length;
    const uint64_t tookMS = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - began) / NSEC_PER_MSEC;
    const uint64_t sinceOpenMS = (began - session->openedNs) / NSEC_PER_MSEC;
    if (firstRead) {
    } else if (!ok && !session->failureLogged) {
        /* Once per attachment: the report then names the request that failed first. */
        session->failureLogged = true;
        UNIT_LOG(LOG_KEEP, label, "Control-only request 0x%02X index %u failed (0x%08X) after %llu ms, %llu ms after opening; "
                 "later failures on this connection are not logged", command, index, result, tookMS, sinceOpenMS);
    } else if (ok && settling && tookMS >= 100 && session->slowLogged < 8) {
        ++session->slowLogged;
        UNIT_LOG(LOG_KEEP, label, "Control-only request 0x%02X index %u answered after %llu ms, %llu ms after opening",
                 command, index, tookMS, sinceOpenMS);
    }
    if (read || !ok) {
        session->lastReplyWasHP = false;
        session->lastReplyByte = ok && length ? *(uint8_t *)data : -1;
        session->lastWriteByte = -1;
    } else {
        session->lastWriteByte = length ? *(uint8_t *)data : -1;
    }
    return ok;
}

/* XMOS can return the previous transfer's bytes for an unsupported GET.
   Prove this address overwrites that buffer, on the handle's serial queue. The
   comparison reads are existing, read-only main-board/status registers. */
static bool control_read(ControlOnlySession *session, uint8_t command, uint16_t value, uint16_t index,
                         uint8_t *bytes, size_t length)
{
    uint8_t again[8], other[8];
    const struct { uint8_t op, length; } probes[] = {{0xa0, 3}, {0xc0, 8}, {0xde, 4}};
    if (!length || length > sizeof again ||
        !control_transfer(session, true, command, value, index, bytes, length, ControlRequestMS)) return false;
    for (size_t i = 0; i < sizeof probes / sizeof *probes; ++i) {
        if (probes[i].op == command) continue;
        size_t commonLength = length < probes[i].length ? length : probes[i].length;
        if (control_transfer(session, true, probes[i].op, 0, 0, other, probes[i].length, ControlRequestMS) &&
            memcmp(other, bytes, commonLength) != 0)
            return control_transfer(session, true, command, value, index, again, length, ControlRequestMS) &&
                   memcmp(bytes, again, length) == 0;
    }
    return false;
}

static unsigned control_bcd(uint8_t byte)
{
    return 10 * (byte >> 4) + (byte & 15);
}

static void refresh_control_metadata(ControlOnlySession *session)
{
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if ((session->identity && *session->firmware) || now < session->metadataRetryAt) return;
    uint8_t uid[8], fw[3];
    uint64_t identity = 0;
    if (!session->identity && control_read(session, 0xc0, 0, 0, uid, sizeof uid))
        for (unsigned i = 0; i < sizeof uid; ++i) identity = (identity << 8) | uid[i];
    bool firmware = !*session->firmware && control_read(session, 0xa0, 0, 0, fw, sizeof fw);
    pthread_mutex_lock(&gControlStatusLock);
    if (control_retiring(session)) {
        pthread_mutex_unlock(&gControlStatusLock);
        return;
    }
    /* A worker can be revoked immediately after unlock. gQueue remains
       the sole writer on the synchronous path. */
    const bool worker = session->worker != NULL;
    const bool first = worker && !session->token;
    if (identity) session->identity = identity;
    if (firmware) snprintf(session->firmware, sizeof session->firmware, "%u.%u.%u",
                           control_bcd(fw[0]), control_bcd(fw[1]), control_bcd(fw[2]));
    pthread_mutex_unlock(&gControlStatusLock);
    if ((worker ? first : !session->token) || identity || firmware) {
        UNIT_LOG(LOG, control_label(session), "Control-only unit: identity %s, firmware %s", session->identity ? "available" : "unavailable",
            *session->firmware ? session->firmware : "unavailable");
    }
    session->metadataRetryAt = now + 2 * NSEC_PER_SEC;
}

static void close_control_device(ControlOnlySession *session)
{
    if (!session->dev) return;
    (*session->dev)->USBDeviceClose(session->dev);
    (*session->dev)->Release(session->dev);
    session->dev = NULL;
}

static bool registry_number(io_registry_entry_t entry, CFStringRef key, uint32_t *value)
{
    CFTypeRef property = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!property) return false;
    int64_t number = 0;
    bool ok = CFGetTypeID(property) == CFNumberGetTypeID() &&
              CFNumberGetValue((CFNumberRef)property, kCFNumberSInt64Type, &number) &&
              number >= INT32_MIN && number <= UINT32_MAX;
    if (ok) *value = (uint32_t)number;
    CFRelease(property);
    return ok;
}

/* Both the periodic log and live discovery use the same wildcard match.
   A failed enumeration is not an empty bus. Report each outage once. */
static bool apogee_iterator(io_iterator_t *iterator)
{
    static _Atomic bool failed;
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match) match = IOServiceMatching(kIOUSBDeviceClassName);
    if (!match) return false;
    CFNumberRef vid = CFNumberCreate(NULL, kCFNumberIntType, &(int){APOGEE_VID});
    if (!vid) { CFRelease(match); return false; }
    CFDictionarySetValue(match, CFSTR(kUSBVendorID), vid);
    CFDictionarySetValue(match, CFSTR(kUSBProductID), CFSTR("*"));
    CFRelease(vid);
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, iterator);
    if (!atomic_exchange(&failed, kr != kIOReturnSuccess) && kr != kIOReturnSuccess)
        LOG_KEEP("Apogee USB registry could not be read: 0x%08X", kr);
    return kr == kIOReturnSuccess;
}

static int control_priority(uint32_t pid)
{
    switch (pid) {
        case 0x0f: return 0;
        case 0x09: return 1;
        case 0x0e: return 2;
        case 0x08: return 3;
        default: return -1;
    }
}

static bool control_name_matches(io_object_t entry, uint32_t pid)
{
    CFStringRef expected = control_product_name(pid);
    if (!expected) return true;
    CFTypeRef name = IORegistryEntryCreateCFProperty(entry, CFSTR("USB Product Name"), NULL, 0);
    bool matches = name && CFEqual(name, expected);
    if (name) CFRelease(name);
    return matches;
}

/* Listing never opens a service. Keep scanning beyond the cap for USB Audio. */
static bool discover_control_only_units(ControlOnlyUnit *units, unsigned *unitCount,
                                       bool *audioPresent)
{
    static _Atomic bool limited;
    bool overflow = false;
    *unitCount = 0;
    *audioPresent = false;
    io_iterator_t iterator = 0;
    if (!apogee_iterator(&iterator)) return false;
    io_object_t entry;
    while (iterator && (entry = IOIteratorNext(iterator))) {
        uint32_t pid = 0, location = 0;
        uint64_t registry = 0;
        bool hasPID = registry_number(entry, CFSTR(kUSBProductID), &pid);
        bool hasLocation = registry_number(entry, CFSTR("locationID"), &location);
        bool hasRegistry = IORegistryEntryGetRegistryEntryID(entry, &registry) == kIOReturnSuccess;
        if (hasPID && pid >= SYMPH_IO_PID && pid <= 0x12) *audioPresent = true;
        if (hasPID && hasRegistry && registry && control_priority(pid) >= 0 && control_name_matches(entry, pid)) {
            bool duplicate = false;
            for (unsigned i = 0; i < *unitCount; ++i) {
                if (units[i].registryID == registry ||
                    (hasLocation && location && units[i].locationID == location)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) {
                if (*unitCount == CONTROL_ONLY_UNIT_LIMIT) overflow = true;
                else units[(*unitCount)++] = (ControlOnlyUnit){ registry, hasLocation ? location : 0, (uint16_t)pid };
            }
        }
        IOObjectRelease(entry);
    }
    if (iterator) IOObjectRelease(iterator);
    if (!atomic_exchange(&limited, overflow) && overflow)
        LOG_KEEP("Control-only unit list limited to %u entries", CONTROL_ONLY_UNIT_LIMIT);
    for (unsigned i = 1; i < *unitCount; ++i) {
        ControlOnlyUnit value = units[i];
        unsigned j = i;
        while (j) {
            const ControlOnlyUnit previous = units[j - 1];
            const int valueOrder = control_priority(value.productID);
            const int previousOrder = control_priority(previous.productID);
            bool before = valueOrder < previousOrder;
            if (valueOrder == previousOrder) {
                if (value.locationID && previous.locationID) before = value.locationID < previous.locationID;
                else if (value.locationID && !previous.locationID) before = true;
                else if (!value.locationID && !previous.locationID) before = value.registryID < previous.registryID;
            }
            if (!before) break;
            units[j] = previous;
            --j;
        }
        units[j] = value;
    }
    atomic_store_explicit(&gControlAudioPresent, *audioPresent, memory_order_release);
    return true;
}

/* Caller holds gControlStatusLock. A missing location can only identify
   this enumeration, never an unrelated unit with an unknown location. */
static bool control_choice_matches(ControlOnlyUnit unit)
{
    return gControlChoice.locationID ? unit.locationID == gControlChoice.locationID
                                     : unit.registryID == gControlChoice.registryID;
}

/* Under the status lock. A mode change is a different binding even when
   the registry ID survives. Discovery order is not part of the binding. */
static bool matches_pair(const ControlOnlyUnit *units, unsigned count)
{
    if (!gPairPeers || count != 2) return false;
    unsigned first = units[0].registryID == gPairUnits[0].registryID ? 0 : 1;
    for (unsigned i = 0; i < 2; ++i)
        if (units[i].registryID != gPairUnits[first ^ i].registryID ||
            units[i].productID != gPairUnits[first ^ i].productID) return false;
    return true;
}

static unsigned control_slot(const ControlOnlyUnit *units, unsigned count, ControlOnlyUnit unit)
{
    if (count < 2) return 0;
    unsigned slot = 1;
    for (unsigned i = 0; i < count; ++i) {
        uint32_t location = units[i].locationID;
        if (location == unit.locationID ? units[i].registryID < unit.registryID :
            location && (!unit.locationID || location < unit.locationID)) ++slot;
    }
    return slot;
}

/* Find the service for a particular registry entry. A direct match is kept as
   the fast path for the one-unit case and a full iterator handles two units
   sharing a product ID. */
static io_service_t control_service_for(const ControlOnlyUnit *unit)
{
    if (!unit) return 0;
    CFMutableDictionaryRef match = usb_matching_pid(unit->productID);
    io_service_t direct = match ? IOServiceGetMatchingService(kIOMainPortDefault, match) : 0;
    if (direct) {
        if (usb_registry_entry_id(direct) == unit->registryID) return direct;
        IOObjectRelease(direct);
    }
    match = usb_matching_pid(unit->productID);
    io_iterator_t iterator = 0;
    if (!match || IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) != kIOReturnSuccess) return 0;
    io_service_t result = 0, entry;
    while (iterator && (entry = IOIteratorNext(iterator))) {
        if (usb_registry_entry_id(entry) == unit->registryID) { result = entry; break; }
        IOObjectRelease(entry);
    }
    if (iterator) IOObjectRelease(iterator);
    return result;
}

/* One kept line naming every Apogee USB device macOS has enumerated, whatever
   its product. Reads the local IORegistry only: no device is opened and
   nothing is sent. The iterator and each
   entry are released before returning. */
static void log_apogee_usb_registry(bool onlyWithoutAudioUnit)
{
    io_iterator_t iterator = 0;
    if (!apogee_iterator(&iterator)) return;
    char *line = NULL;
    size_t length = 0;
    FILE *listing = open_memstream(&line, &length);
    if (!listing) {
        if (iterator) IOObjectRelease(iterator);
        LOG_KEEP("Apogee USB registry listing unavailable");
        return;
    }
    unsigned count = 0;
    bool audio = false;
    io_object_t entry;
    /* With nothing matching, macOS reports success and no iterator. */
    while (iterator && (entry = IOIteratorNext(iterator))) {
        uint32_t pid = 0, location = 0;
        bool hasPID = registry_number(entry, CFSTR(kUSBProductID), &pid);
        bool hasLocation = registry_number(entry, CFSTR("locationID"), &location);
        IOObjectRelease(entry);
        if (hasPID && pid >= SYMPH_IO_PID && pid <= 0x12) audio = true;
        char device[48], where[16] = "unknown";
        if (hasLocation) snprintf(where, sizeof where, "0x%08X", location);
        if (hasPID) snprintf(device, sizeof device, "PID 0x%02X location %s", pid, where);
        else snprintf(device, sizeof device, "PID unknown location %s", where);
        fprintf(listing, "%s%s", count ? ", " : "Apogee USB devices in the registry: ", device);
        ++count;
    }
    if (iterator) IOObjectRelease(iterator);
    if (!count) fputs("no Apogee USB device in the registry", listing);
    if (fclose(listing) == 0 && !(onlyWithoutAudioUnit && audio)) {
        KEPT_LOG_LINE(line);
        fprintf(stderr, "%s [proxy] %s\n", log_stamp(), line);
        fflush(stderr);
    }
    free(line);
}

/* While neither a control-only nor a USB Audio unit is present, repeat the
   registry line on the first reconcile tick of each of the ten minutes after
   start, then never again. */
static void repeat_registry_line_while_absent(void)
{
    enum { Minutes = 10 };
    if (!gHelperStartNs || gRegistryLineMinute >= Minutes) return;
    const uint64_t minute = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - gHelperStartNs) / (60 * NSEC_PER_SEC);
    if (minute <= gRegistryLineMinute) return;
    gRegistryLineMinute = minute > Minutes ? Minutes : (unsigned)minute;
    if (minute > Minutes || control_reserved() || gUSBDev) return;
    log_apogee_usb_registry(true);
}

static void leave_audio_for_control(void)
{
    if (gOutputUnit) { unregister_rate_listener(); stop_audio_output(); }
    if (gUSBDev) close_usb_device();
    clear_owed_unlock("audio enumeration ended", false);
}

static uint64_t control_backoff(ControlOnlySession *session)
{
    if (!session->retrySeconds) session->retrySeconds = 2;
    else if (session->retrySeconds < 8) session->retrySeconds *= 2;
    else session->retrySeconds = 15;
    const uint64_t failed = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    session->retryAt = failed + session->retrySeconds * NSEC_PER_SEC;
    return failed;
}

/* Under gControlStatusLock. The other slot may finish its first read
   concurrently. Never publish a token after retirement was requested. */
static void publish_control_token(ControlOnlySession *session)
{
    if (control_retiring(session)) return;
    const ControlOnlySession *other = session == &gControl ? &gSecond : &gControl;
    memset(session->fpga, 0, sizeof session->fpga);
    do { arc4random_buf(&session->token, sizeof session->token); }
    while (!session->token || (pair_active() && session->token == other->token));
}

static bool open_control(ControlOnlySession *session, io_service_t svc, uint16_t pid, const bool *unlockOwed)
{
    const ControlLabel label = control_label(session);
    session->retrying = false;
    session->dev = open_ep0(svc, false, session->openFailureLogged, unlockOwed, session);
    if (control_retiring(session)) return true;
    if (!session->dev) {
        // IOKit can publish the registry entry before its user client opens.
        // Registry callbacks may coincide with an open failure. The periodic
        // 2 s reconcile tick can retry it immediately, regardless of timer jitter.
        session->retryAt = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 2 * NSEC_PER_SEC;
        session->retrying = true;
        ++session->openFailures;
        if (!session->openFailureLogged) {
            session->openFailureLogged = true;
            UNIT_LOG(LOG_KEEP, label, "Control-only PID 0x%02X: open failed, nothing sent; "
                         "trying again every 2 s, not logged again until it opens", pid);
        }
        return true;
    }
    if (!session->openRecoveryLogged && session->openFailures) {
        session->openRecoveryLogged = true;
        UNIT_LOG(LOG_KEEP, label, "Control-only PID 0x%02X: opened after %u failed attempts", pid, session->openFailures);
    } else if (!session->openLogged) {
        UNIT_LOG(LOG_KEEP, label, "Control-only PID 0x%02X: opened", pid);
    }
    session->openLogged = true;
    session->openFailures = 0;
    session->openedNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint8_t card;
    UNIT_LOG(LOG_KEEP, label, "Control-only PID 0x%02X: first read sent (attempt %u), waiting up to 30 s",
             pid, ++session->readAttempts);
    const uint64_t started = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    // Same packet as the audio path's first slot read. DeviceRequest has
    // a platform default no-data deadline; explicitly allow 30 seconds here.
    if (!control_transfer(session, true, 0xa1, 0, 0, &card, 1, ControlBootMS)) {
        close_control_device(session);
        if (control_retiring(session)) return true;
        const uint64_t failed = control_backoff(session);
        session->retrying = true;
        UNIT_LOG(LOG_KEEP, label, "Control-only PID 0x%02X: first read failed after %llu ms, retry in %u s", pid,
                     (failed - started) / NSEC_PER_MSEC, session->retrySeconds);
        return true;
    }
    if (pair_active()) session->retrySeconds = 0;
    UNIT_LOG(LOG_KEEP, label, "Control-only unit: %s, PID 0x%02X: first read answered after %llu ms",
        (pid == 0x0f || pid == 0x09) ? "Pro Tools HD" : "Standalone", pid,
        (clock_gettime_nsec_np(CLOCK_MONOTONIC) - started) / NSEC_PER_MSEC);
    refresh_control_metadata(session);
    pthread_mutex_lock(&gControlStatusLock);
    publish_control_token(session);
    pthread_mutex_unlock(&gControlStatusLock);
    return true;
}

#ifndef HELPER_EXIT
#define HELPER_EXIT() _exit(0)
#endif

/* gQueue owns membership. A slot is its own generation: registry, PID
   and queue cannot change until the last block on that queue acknowledges
   close. No work can be admitted past the token withdrawal. */
static void drain_control(ControlOnlySession *session)
{
    if (!session->worker) {
        close_control_device(session);
        pthread_mutex_lock(&gControlStatusLock);
        session->registryID = session->pid = 0;
        session->retiring = false;
        pthread_mutex_unlock(&gControlStatusLock);
        return;
    }
    dispatch_async(session->worker, ^{
        close_control_device(session);
        dispatch_async(gQueue, ^{
            dispatch_queue_t owner = session->worker;
            pthread_mutex_lock(&gControlStatusLock);
            session->worker = NULL;
            session->registryID = session->pid = 0;
            session->retiring = false;
            gPairActive = gControl.worker || gSecond.pid;
            pthread_mutex_unlock(&gControlStatusLock);
            dispatch_release(owner);
            if (gPairStopping) {
                if (!gPairActive) HELPER_EXIT();
            } else if (!gPairSleeping) {
                /* Never reuse an old listing after a delayed close. */
                if (gResumeAudio && !gPairActive) init_usb_hardware();
                else reconcile_control_only_usb(&gControl, false);
            }
        });
    });
}

static void retire_controls(bool first, bool second)
{
    bool retire[2] = { first, second };
    pthread_mutex_lock(&gControlStatusLock);
    for (unsigned i = 0; i < 2; ++i) {
        ControlOnlySession *s = controlSlots[i];
        retire[i] = retire[i] && s->pid && !s->retiring;
        if (retire[i]) {
            s->token = 0;
            s->retiring = true;
        }
    }
    pthread_mutex_unlock(&gControlStatusLock);
    for (unsigned i = 0; i < 2; ++i) if (retire[i]) drain_control(controlSlots[i]);
}

static void service_control_slot(ControlOnlySession *session, io_service_t svc, bool periodicTick,
                                 bool unlockOwed)
{
    if (control_retiring(session)) { IOObjectRelease(svc); return; }
    if (session->dev) {
        IOObjectRelease(svc);
        refresh_control_metadata(session);
    } else if (!(periodicTick && session->openFailures) &&
               clock_gettime_nsec_np(CLOCK_MONOTONIC) < session->retryAt) {
        IOObjectRelease(svc);
    } else {
        session->hpVerified = session->lastReplyWasHP = false;
        session->lastReplyByte = session->lastWriteByte = -1;
        memset(session->cards, 0xff, sizeof session->cards);
        open_control(session, svc, session->pid, &unlockOwed);
    }
}

/* Fresh discovery and service resolution belong to gQueue. Only enqueue
   one operation per slot, so a hung boot cannot accumulate timer work. */
static bool reconcile_pair(const ControlOnlyUnit *units, unsigned count, bool audio, bool tick)
{
    gResumeAudio = audio;
    if (!gPairActive) {
        gPairActive = true;
        leave_audio_for_control();
    }
    bool used[CONTROL_ONLY_UNIT_LIMIT] = {0};
    const ControlOnlyUnit *matches[2] = {0};
    for (unsigned i = 0; i < 2; ++i) {
        ControlOnlySession *s = controlSlots[i];
        if (!s->pid) continue;
        for (unsigned j = 0; j < count; ++j) {
            if (units[j].registryID != s->registryID || units[j].productID != s->pid) continue;
            used[j] = true;
            if (!s->retiring) matches[i] = &units[j];
            break;
        }
    }
    for (unsigned i = 0; i < 2; ++i) {
        ControlOnlySession *s = controlSlots[i];
        if (matches[i]) continue;
        pthread_mutex_lock(&gControlStatusLock);
        const bool wasReady = s->token != 0;
        pthread_mutex_unlock(&gControlStatusLock);
        if (wasReady)
            UNIT_LOG(LOG_KEEP, control_label(s), "Control-only unit: detached PID 0x%02X", (unsigned)s->pid);
    }
    retire_controls(!matches[0], !matches[1]);
    /* Back on the legacy picker, wait for close before opening a
       different target. A surviving handle stays on its original owner. */
    if (count == 1 && !matches[0] && !matches[1] && (gControl.retiring || gSecond.retiring)) return true;
    /* Give both survivors priority over any newcomers. Never open a
       replacement of the same registry entry while its old PID drains. */
    ControlOnlySession *sync = NULL;
    io_service_t syncService = 0;
    for (unsigned i = 0; i < 2; ++i) {
        ControlOnlySession *s = controlSlots[i];
        if (s->retiring) continue;
        const ControlOnlyUnit *unit = matches[i];
        if (!unit) {
            for (unsigned j = 0; j < count; ++j) {
                if (used[j] || units[j].registryID == controlSlots[1-i]->registryID) continue;
                used[j] = true;
                unit = &units[j];
                break;
            }
        }
        if (!unit) continue;
        io_service_t svc = control_service_for(unit);
        if (!svc) continue;
        const bool seen = !s->pid;
        pthread_mutex_lock(&gControlStatusLock);
        if (s->admitted || (s->token && s->identity && *s->firmware) ||
            (count == 2 && (!gPairConfirmed || !matches_pair(units, count)))) {
            pthread_mutex_unlock(&gControlStatusLock);
            IOObjectRelease(svc);
            continue;
        }
        if (!s->pid) {
            s->pid = unit->productID;
            s->registryID = unit->registryID;
            s->identity = s->refusals = 0;
            s->attachment = ++gAttachment;
            s->retrying = false;
            s->logSlot = control_slot(gControlUnits, gControlUnitCount, *unit);
            s->firmware[0] = 0;
            s->retryAt = s->metadataRetryAt = s->retrySeconds = 0;
            s->openFailures = s->readAttempts = s->slowLogged = 0;
            s->openFailureLogged = s->openLogged = s->openRecoveryLogged = s->failureLogged = false;
        }
        /* An unsuccessful attempt has no handle. Choose again on retry
           from this listing, retaining the enumeration's backoff. */
        if (!s->dev && count >= 2 && !s->worker)
            s->worker = dispatch_queue_create("com.danielraffel.Maestro.control", DISPATCH_QUEUE_SERIAL);
        if (!s->dev && count == 1 && s->worker) {
            dispatch_release(s->worker);
            s->worker = NULL;
        }
        s->admitted = s->worker != NULL;
        pthread_mutex_unlock(&gControlStatusLock);
        if (seen)
            UNIT_LOG(LOG_KEEP, control_label(s), "Control-only PID 0x%02X: seen %llu s after helper start",
                     (unsigned)unit->productID,
                     (clock_gettime_nsec_np(CLOCK_MONOTONIC) - gHelperStartNs) / NSEC_PER_SEC);
        if (!s->worker) {
            sync = s;
            syncService = svc;
            continue;
        }
        const bool owed = gUnlockOwed;
        dispatch_async(s->worker, ^{
            service_control_slot(s, svc, tick, owed);
            pthread_mutex_lock(&gControlStatusLock);
            if (s->admitted) --s->admitted;
            pthread_mutex_unlock(&gControlStatusLock);
        });
    }
    if (sync) service_control_slot(sync, syncService, tick, gUnlockOwed);
    gPairActive = gControl.worker || gSecond.pid;
    return control_reserved() || count;
}

/* Only the four non-audio PIDs in ApogeeUSBProductID.h are new matches.
   The existing audio path still matches exactly 0x10. */
static bool reconcile_control_only_usb(ControlOnlySession *session, bool periodicTick)
{
    io_service_t svc = 0;
    uint16_t pid = 0;
    bool audioPresent = false;
    ControlOnlyUnit discovered[CONTROL_ONLY_UNIT_LIMIT] = {0};
    unsigned discoveredCount = 0;
    if (gPairSleeping || gPairStopping) return true;
    const uint64_t pairGeneration = gPairGeneration;
    if (!discover_control_only_units(discovered, &discoveredCount, &audioPresent))
        return pair_active() || session->dev != NULL;
    ControlOnlyUnit selected = {0};
    pthread_mutex_lock(&gControlStatusLock);
    const uint64_t generation = gControlChoiceGeneration;
    gControlUnitCount = discoveredCount;
    memcpy(gControlUnits, discovered, sizeof discovered);
    if (!audioPresent && discoveredCount) {
        selected = discovered[0];
        for (unsigned i = 0; i < discoveredCount; ++i) {
            ControlOnlyUnit unit = discovered[i];
            if (control_choice_matches(unit)) { selected = unit; break; }
            if (unit.registryID == session->registryID) selected = unit;
        }
    }
    if (pairGeneration != gPairGeneration && !audioPresent) {
        pthread_mutex_unlock(&gControlStatusLock);
        return true; /* superseded during the walk */
    }
    gPairConfirmed = !audioPresent && matches_pair(discovered, discoveredCount);
    const bool both = gPairConfirmed;
    if (!gPairActive && !both && !gPairPeers && discoveredCount == 2 && !session->pid &&
        !audioPresent && !periodicTick && !generation) {
        /* The first non-timer pass gives Maestro a short chance to opt in to
           both units. The first reconcile timer remains the bounded fallback
           for a helper with no app peer. */
        pthread_mutex_unlock(&gControlStatusLock);
        return true;
    }
    if (!both && gPairPeers) {
        gKeepSurvivor = true;
        gPairPeers = 0;
        if (!gPairActive && !audioPresent && discoveredCount >= 2) {
            /* The requested set changed before its first pass. This
               receipt must not open even the default replacement. */
            gKeepSurvivor = false;
            pthread_mutex_unlock(&gControlStatusLock);
            return true;
        }
    }
    ControlOnlyUnit survivor = {0};
    ControlLabel remap[2] = {0};
    for (unsigned i = 0; i < discoveredCount; ++i) {
        ControlOnlyUnit u = discovered[i];
        for (unsigned j = 0; j < 2; ++j) {
            ControlOnlySession *s = controlSlots[j];
            if (s->retiring || s->registryID != u.registryID || s->pid != u.productID) continue;
            const unsigned slot = control_slot(discovered, discoveredCount, u);
            if (slot && slot != s->logSlot) remap[j] = (ControlLabel){slot, s->pid, s->attachment};
            s->logSlot = slot;
            if (!survivor.registryID || u.registryID == gCurrentID) survivor = u;
        }
    }
    /* A replacement needs fresh consent. Preserve the other live handle
       even if the replacement inherited the remembered port. */
    if (both || !survivor.registryID || audioPresent) gKeepSurvivor = false;
    if (gKeepSurvivor) selected = survivor;
    if (both || gPairActive) gCurrentID = selected.registryID;
    pthread_mutex_unlock(&gControlStatusLock);
    for (unsigned j = 0; j < 2; ++j)
        if (remap[j].slot) UNIT_LOG(LOG_KEEP, remap[j], "Control-only unit: numbering changed");
    if (gPairActive || both) {
        if (gPowerLockRequested) return true;
        return reconcile_pair(both ? discovered : &selected, both ? 2 : !!selected.registryID,
                              audioPresent, periodicTick);
    }
    if (selected.registryID) {
        svc = control_service_for(&selected);
        if (!svc) return session->dev != NULL; // Bus changed mid-pass. Retry next tick.
        pid = selected.productID;
    }
    uint64_t registry = svc ? usb_registry_entry_id(svc) : 0;
    if (svc && registry && pid == session->pid && registry == session->registryID) {
        if (session->dev) {
            IOObjectRelease(svc);
            refresh_control_metadata(session);
            return true;
        }
        if (!(periodicTick && session->openFailures) && clock_gettime_nsec_np(CLOCK_MONOTONIC) < session->retryAt) {
            IOObjectRelease(svc);
            return true;
        }
    } else {
        session->retrySeconds = 0;
        session->retryAt = session->metadataRetryAt = 0;
        session->openFailures = session->readAttempts = 0;
        session->openFailureLogged = session->openLogged = session->openRecoveryLogged = false;
        session->failureLogged = false;
        session->slowLogged = 0;
    }
    if (session->token) UNIT_LOG(LOG_KEEP, control_label(session), "Control-only unit: detached PID 0x%02X", (unsigned)session->pid);
    const bool seen = pid && (pid != session->pid || registry != session->registryID);
    if (seen) {
        ControlLabel label = {control_slot(discovered, discoveredCount, selected), pid, gAttachment + 1};
        UNIT_LOG(LOG_KEEP, label, "Control-only PID 0x%02X: seen %llu s after helper start", pid,
                 (clock_gettime_nsec_np(CLOCK_MONOTONIC) - gHelperStartNs) / NSEC_PER_SEC);
    }
    if (session->pid || pid) {
        pthread_mutex_lock(&gControlStatusLock);
        if (pid && generation != gControlChoiceGeneration) {
            pthread_mutex_unlock(&gControlStatusLock);
            IOObjectRelease(svc);
            return true;
        }
        if (seen || !pid) {
            session->attachment = pid ? ++gAttachment : 0;
            session->refusals = 0;
            session->logSlot = control_slot(discovered, discoveredCount, selected);
        }
        gCurrentID = registry;
        session->registryID = registry;
        session->pid = pid;
        session->token = session->identity = 0;
        session->firmware[0] = 0;
        pthread_mutex_unlock(&gControlStatusLock);
        session->hpVerified = false;
        session->lastReplyByte = session->lastWriteByte = -1;
        memset(session->cards, 0xff, sizeof session->cards);
    }
    close_control_device(session);
    if (!svc) return false;
    leave_audio_for_control();
    // Restore enrollment belongs to the live peer. Its old unlock was
    // retired above, and a later USB Audio configure consults that peer again.
    if (!registry) { IOObjectRelease(svc); return true; }
    return open_control(session, svc, pid, &gUnlockOwed);
}

typedef struct {
    uint8_t command;
    uint16_t index;
    uint16_t length;
} HeadphoneRead;

#define HEADPHONE_TRANSFER_TIMEOUT_MS 150

/* The restore must finish even when EP0 stops replying. These requests
   neither recover a handle nor use the unbounded default control timeout. */
static int headphone_transfer(bool read, HeadphoneRead request, uint8_t *bytes)
{
    if (!gUSBDev) return -1;
    IOUSBDevRequestTO usb = {
        .bmRequestType = USBmakebmRequestType(read ? kUSBIn : kUSBOut, kUSBVendor, kUSBDevice),
        .bRequest = request.command, .wIndex = request.index, .wLength = request.length,
        .pData = bytes, .noDataTimeout = HEADPHONE_TRANSFER_TIMEOUT_MS,
        .completionTimeout = HEADPHONE_TRANSFER_TIMEOUT_MS
    };
    IOReturn result = (*gUSBDev)->DeviceRequestTO(gUSBDev, &usb);
    return result == kIOReturnSuccess ? (read ? (int)usb.wLenDone : 0) : -1;
}

static bool headphone_read(HeadphoneRead read, uint8_t *data)
{
    return headphone_transfer(true, read, data) == read.length;
}

typedef struct {
    uint8_t selection;
    uint8_t attenuation;
    uint8_t muteAll;
} FrontPanelPoll;

static bool parse_front_panel_poll(const uint8_t *data, size_t len, FrontPanelPoll *out)
{
    if (!data || len < 12 || !out) return false;
    const uint32_t rate = ((uint32_t)data[0] << 24) | ((uint32_t)data[1] << 16)
                        | ((uint32_t)data[2] << 8) | data[3];
    if (rate < 32000 || rate > 200000 || data[4] > 1 || data[7] > 2 ||
        data[8] > 11 || data[10] > 1 || data[11] > 1 ||
        data[9] > (data[8] == 2 ? 64 : 127)) return false;
    out->selection = data[8];
    out->attenuation = data[8] == 2 ? data[9] : (data[9] > 64 ? 64 : data[9]);
    out->muteAll = data[7];
    return true;
}

/* The firmware's clear-on-read 0x28 pulse must be consumed exactly once. A
   0xDB readiness read is the only decoy, and this path never calls recovery or
   configure. */
static bool read_front_panel_poll(uint8_t *data, uint16_t length)
{
    if (!data || length != 12) return false;
    uint8_t decoy = 0;
    if (!headphone_read((HeadphoneRead){0xDB, 0, 1}, &decoy) || decoy == 0 || decoy > 4)
        return false;
    if (headphone_read((HeadphoneRead){0x28, 1, length}, data) == false)
        return false;
    return memcmp(data, &decoy, 1) != 0;
}

static bool headphone_read_believed(HeadphoneRead read, uint8_t *data);

static void follow_note_selected_cache(unsigned index, bool levelChanged, bool muteChanged)
{
    if (gMonitorOutput == MONITOR_OUTPUT_SPEAKERS && index == 2) {
        if (levelChanged) { gCachedAttenuation = gSpeakerAttenuation; gHasReceivedVolume = true; }
        if (muteChanged) { gCachedMuted = gSpeakerMuted; gHasReceivedVolume = true; }
    } else if (index < 2 && gMonitorOutput == MONITOR_OUTPUT_HP1 + index) {
        if (levelChanged) gCachedAttenuation = gHeadphones.outputs[index].attenuation;
        if (muteChanged) gCachedMuted = gHeadphones.outputs[index].muted;
    }
}

/* Apply a believed poll as notes only. No hardware write is reachable from
   this function. */
static bool apply_follow_front_panel_poll(const FrontPanelPoll *poll)
{
    if (!poll) return false;
    const bool headphonesBelongToUnit = gUnitIdentity != 0 && gHeadphones.identity == gUnitIdentity;
    bool changed = false;
    bool selectedLevelChanged = false;
    bool selectedMuteChanged = false;
    if (poll->attenuation <= 64) {
        if (poll->selection <= 1 && headphonesBelongToUnit) {
            HeadphoneState *hp = &gHeadphones.outputs[poll->selection];
            if (!hp->levelKnown || hp->attenuation != poll->attenuation) {
                const int status = observe_headphone_state(poll->selection, true, poll->attenuation,
                                                           false, false, false, true);
                if (status != -4) changed = true;
                if (status != -4 && gMonitorOutput == MONITOR_OUTPUT_HP1 + poll->selection)
                    selectedLevelChanged = true;
            }
        } else if (poll->selection == 2 && gSpeakerModeKnown && !gSpeakerLineMode &&
                   (!gHasSpeakerLevel || gSpeakerAttenuation != poll->attenuation)) {
            gSpeakerAttenuation = poll->attenuation;
            gHasSpeakerLevel = true;
            changed = true;
            if (gMonitorOutput == MONITOR_OUTPUT_SPEAKERS) selectedLevelChanged = true;
        }
    }
    if (poll->muteAll != 0) {
        const bool muted = poll->muteAll == 2;
        for (unsigned i = 0; i < 2 && headphonesBelongToUnit; i++) {
            HeadphoneState *hp = &gHeadphones.outputs[i];
            if (!hp->levelKnown || hp->attenuation == 64) continue;
            if (!hp->muteKnown || hp->muted != muted) {
                const int status = observe_headphone_state(i, false, 0, true, muted, false, true);
                if (status != -4) changed = true;
                if (status != -4 && gMonitorOutput == MONITOR_OUTPUT_HP1 + i) selectedMuteChanged = true;
            }
        }
        if (gSpeakerModeKnown && !gSpeakerLineMode && gHasSpeakerLevel && gSpeakerAttenuation != 64 &&
            gSpeakerMuted != muted) {
            gSpeakerMuted = muted;
            gHasSpeakerMute = true;
            changed = true;
            if (gMonitorOutput == MONITOR_OUTPUT_SPEAKERS) selectedMuteChanged = true;
        }
    }
    if (!changed) return false;
    const unsigned selectedOutput = gMonitorOutput == MONITOR_OUTPUT_SPEAKERS
        ? 2u : (unsigned)(gMonitorOutput - MONITOR_OUTPUT_HP1);
    follow_note_selected_cache(selectedOutput, selectedLevelChanged, selectedMuteChanged);
    gVolumeStateDirty = true;
    schedule_volume_save();
    report_volume_state(gAudioPluginPeer, selectedLevelChanged, selectedMuteChanged);
    return true;
}

#define FRONT_PANEL_FOLLOW_INTERVAL_NS (1ull * NSEC_PER_SEC)
#define FRONT_PANEL_FOLLOW_CONFIGURE_HOLDOFF_NS (2ull * NSEC_PER_SEC)
#define FRONT_PANEL_FOLLOW_APP_QUIET_NS (3ull * NSEC_PER_SEC)

static bool follow_window_active(uint64_t nowNs, uint64_t *deadline)
{
    if (!*deadline) return false;
    if (nowNs >= *deadline) { *deadline = 0; return false; }
    return true;
}

static bool follow_front_panel_tick_allowed(uint64_t nowNs)
{
    const uint64_t lastAppCommandNs = atomic_load_explicit(&gLastAppCommandNs, memory_order_acquire);
    if (!gFollowFrontPanel || !gUSBDev || !gUnitIdentity || gLockedForPower ||
        (gAppPeerCount != 0 || gAppPeerOverflow) ||
        (lastAppCommandNs && nowNs >= lastAppCommandNs &&
         nowNs - lastAppCommandNs < FRONT_PANEL_FOLLOW_APP_QUIET_NS) ||
        (gFollowHelperStartNs && nowNs < gFollowHelperStartNs + 10ull * NSEC_PER_SEC) ||
        !gConfiguredAtNs || nowNs < gConfiguredAtNs + FRONT_PANEL_FOLLOW_CONFIGURE_HOLDOFF_NS)
        return false;
    if (follow_window_active(nowNs, &gStartupVolumeWaitUntilNs) ||
        follow_window_active(nowNs, &gStartupMuteWaitUntilNs) ||
        follow_window_active(nowNs, &gVolumeWaitUntilNs) ||
        follow_window_active(nowNs, &gMuteWaitUntilNs)) return false;
    return true;
}

/* 0 not yet, 1 answering, 2 failing: only for the log lines below. */
static int gFollowPollState;

static void follow_front_panel_tick(void)
{
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (!follow_front_panel_tick_allowed(nowNs)) return;
    if (gFollowPollBackoffUntilNs && nowNs < gFollowPollBackoffUntilNs) return;
    bool speakerModeForTick = gSpeakerModeKnown;
    if (!speakerModeForTick) {
        uint8_t mode = 0;
        speakerModeForTick = headphone_read_believed((HeadphoneRead){VCMD_SPEAKER_MODE, 0, 1}, &mode) &&
            (mode == 0 || mode == 2 || mode == 6 || mode == 8 || mode == 9 || mode == 10);
        if (speakerModeForTick) note_speaker_mode(VCMD_SPEAKER_MODE, 0, &mode, 1);
    }
    uint8_t bytes[12];
    FrontPanelPoll poll;
    if (!read_front_panel_poll(bytes, sizeof bytes) || !parse_front_panel_poll(bytes, sizeof bytes, &poll)) {
        /* Logged once per run of failures, so a report shows whether the
           front panel could be read at all. */
        if (gFollowPollState != 2) LOG("Front panel follow: the Symphony did not answer the check; trying again with longer pauses");
        gFollowPollState = 2;
        gFollowPollBackoffUntilNs = nowNs + gFollowPollBackoffNs;
        if (gFollowPollBackoffNs < 8 * NSEC_PER_SEC) gFollowPollBackoffNs *= 2;
        return;
    }
    if (gFollowPollState != 1) LOG("Front panel follow: checking the Symphony about once a second (speaker format %s)",
                                   speakerModeForTick ? (gSpeakerLineMode ? "Line" : "known") : "not read yet");
    gFollowPollState = 1;
    if (poll.muteAll) LOG("Front panel follow: mute button pressed on the Symphony (%s)", poll.muteAll == 2 ? "mute" : "unmute");
    gFollowPollBackoffNs = NSEC_PER_SEC;
    gFollowPollBackoffUntilNs = 0;
    if (!speakerModeForTick) {
        /* A failed mode read suppresses only speaker notes for this tick. */
        const bool line = gSpeakerLineMode;
        const bool known = gSpeakerModeKnown;
        gSpeakerModeKnown = true;
        gSpeakerLineMode = true;
        apply_follow_front_panel_poll(&poll);
        gSpeakerLineMode = line;
        gSpeakerModeKnown = known;
    } else {
        apply_follow_front_panel_poll(&poll);
    }
}

static void stop_follow_front_panel_timer(void)
{
    if (!gFollowFrontPanelTimer) return;
    dispatch_source_cancel(gFollowFrontPanelTimer);
    dispatch_release(gFollowFrontPanelTimer);
    gFollowFrontPanelTimer = NULL;
}

static void start_follow_front_panel_timer(void)
{
    if (!gFollowFrontPanel || gFollowFrontPanelTimer || !gQueue) return;
    gFollowFrontPanelTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    if (!gFollowFrontPanelTimer) return;
    dispatch_source_set_timer(gFollowFrontPanelTimer,
                              dispatch_time(DISPATCH_TIME_NOW, FRONT_PANEL_FOLLOW_INTERVAL_NS),
                              FRONT_PANEL_FOLLOW_INTERVAL_NS, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gFollowFrontPanelTimer, ^{ follow_front_panel_tick(); });
    dispatch_resume(gFollowFrontPanelTimer);
}

static bool set_follow_front_panel(bool enabled)
{
    const bool old = gFollowFrontPanel;
    const bool oldEverEnabled = gFollowFrontPanelEverEnabled;
    bool oldLevelFlags[2], oldMuteFlags[2];
    bool oldPersistedLevelFlags[2], oldPersistedMuteFlags[2];
    memcpy(oldLevelFlags, gHeadphoneLevelFollowChanged, sizeof oldLevelFlags);
    memcpy(oldMuteFlags, gHeadphoneMuteFollowChanged, sizeof oldMuteFlags);
    for (unsigned i = 0; i < 2; i++) {
        oldPersistedLevelFlags[i] = gHeadphones.outputs[i].followLevelChanged;
        oldPersistedMuteFlags[i] = gHeadphones.outputs[i].followMuteChanged;
    }
    gFollowFrontPanel = enabled;
    if (enabled) gFollowFrontPanelEverEnabled = true;
    /* What was known of the speaker mode while the option was off may be
       another unit's: the first tick reads this unit's own. */
    if (enabled && !old) gSpeakerModeKnown = false;
    if (!enabled) clear_followed_change_flags();
    if (!save_volume_state()) {
        gFollowFrontPanel = old;
        gFollowFrontPanelEverEnabled = oldEverEnabled;
        memcpy(gHeadphoneLevelFollowChanged, oldLevelFlags, sizeof oldLevelFlags);
        memcpy(gHeadphoneMuteFollowChanged, oldMuteFlags, sizeof oldMuteFlags);
        for (unsigned i = 0; i < 2; i++) {
            gHeadphones.outputs[i].followLevelChanged = oldPersistedLevelFlags[i];
            gHeadphones.outputs[i].followMuteChanged = oldPersistedMuteFlags[i];
        }
        atomic_store_explicit(&gFollowFrontPanelReply, old, memory_order_release);
        if (old) start_follow_front_panel_timer(); else stop_follow_front_panel_timer();
        return false;
    }
    atomic_store_explicit(&gFollowFrontPanelReply, enabled, memory_order_release);
    if (enabled) start_follow_front_panel_timer(); else stop_follow_front_panel_timer();
    return true;
}

static bool wait_for_headphone_restore_until(uint64_t deadline)
{
    /* 0xDB = WaitForInit (0) until the firmware is ready. Evidence: og_source/
       symphonymk1/ext/SymphonyIO/Software/XMOS/SymphonyIO/src/generic/Products/
       SymphonyIO/SymphonyIOVendorSpecific.h:640. A missing reply uses the same
       deadline. Allow 1.35 s to start the last request, plus its 150 ms
       timeout, for a 1.5 s readiness budget (40 ms between attempts). */
    if (clock_gettime_nsec_np(CLOCK_MONOTONIC) >= deadline) return false;
    do {
        uint8_t reset;
        if (headphone_read((HeadphoneRead){0xDB, 0, 1}, &reset) && reset >= 1 && reset <= 4) {
            gReadinessReply = reset;
            return true;
        }
        if (clock_gettime_nsec_np(CLOCK_MONOTONIC) + 40 * NSEC_PER_MSEC >= deadline) break;
        usleep(40 * 1000);
    } while (clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline);
    LOG("Headphone restore: unit readiness wait expired");
    return false;
}

static bool wait_for_headphone_restore(void)
{
    return wait_for_headphone_restore_until(clock_gettime_nsec_np(CLOCK_MONOTONIC) +
                                            (1500 - HEADPHONE_TRANSFER_TIMEOUT_MS) * NSEC_PER_MSEC);
}

/* XMOS shares the EP0 reply buffer between commands. As in Maestro's
   trustedRead, require a distinct intervening reply and a repeated answer.
   Compare the common reply length: MK1 masks the identity's upper word so
   its first byte is always zero (og_source/.../SymphonyIOMainFPGA.cpp:457).
   For single-byte reads this still compares just the first byte. One proof
   uses at most five transfers (750 ms). */
static bool headphone_read_believed(HeadphoneRead read, uint8_t *data)
{
    static const HeadphoneRead decoys[] = {{0xDB, 0, 1}, {0xA0, 5, 3}, {0xDE, 0, 4}};
    if (!headphone_read(read, data)) return false;
    for (unsigned i = gHeadphoneRestoreReady ? 0 : 1; i < sizeof decoys / sizeof decoys[0]; i++) {
        uint8_t decoy[4], again[8];
        size_t commonLength = read.length < decoys[i].length ? read.length : decoys[i].length;
        bool answered = headphone_read(decoys[i], decoy);
        if (read.command == 0xc0 && decoys[i].command == 0xdb)
            gIdentityResetReply = answered ? decoy[0] : 0;
        if (answered && memcmp(data, decoy, commonLength) != 0)
            return headphone_read(read, again) && memcmp(data, again, read.length) == 0;
    }
    return false;
}

static uint64_t read_headphone_unit_identity(void)
{
    /* Same main-board FPGA ID as SymphonyIdentityReader. Evidence: og_source/
       symphonymk1/ext/SymphonyIO/Software/XMOS/SymphonyIO/src/Bulldog/MAL/
       MainController/SymphonyIOMainController.cpp:589-630 (0xC0, big endian). */
    uint8_t bytes[8];
    if (!headphone_read_believed((HeadphoneRead){0xC0, 0, sizeof bytes}, bytes)) return 0;
    uint64_t identity = 0;
    for (unsigned i = 0; i < sizeof bytes; i++)
        identity = (identity << 8) | bytes[i];
    return identity;
}

static bool read_headphone_level(unsigned index, uint8_t *level)
{
    return headphone_read_believed((HeadphoneRead){VCMD_HEADPHONE_VOL, index, 1}, level) && *level <= 64;
}

static bool read_headphone_mute(unsigned index, bool *muted)
{
    /* Evidence: og_source/symphonymk1/ext/SymphonyIO/Software/XMOS/SymphonyIO/src/
       XMOS/XCore/Core3/MainFPGAThread/SymphonyIOCore3MainController/
       SymphonyIOCore3MainController.cpp:1647-1668 returns the mask including
       minimum-volume mute. Bulldog/Shared/SymphonyIOEventProperties.h:402-406
       defines bit 0 as user mute and bit 1 as minimum-volume mute. */
    uint8_t mask;
    if (!headphone_read_believed((HeadphoneRead){VCMD_HEADPHONE_MUTE, index, 1}, &mask) || mask > 3)
        return false;
    *muted = (mask & 1) != 0;
    return true;
}

/* The firmware acknowledges USB OUT after forwarding to the receiving
   core (og_source/symphonymk1/ext/SymphonyIO/Software/XMOS/SymphonyIO/src/
   XMOS/USB/SymphonyIOVendorSpecifics.xc:23-29).
   Confirm before dropping the lock. Start at most three proofs within a
   100 ms retry window, plus at most 20 ms sleep and 750 ms for the last
   proof (870 ms total). */
static bool confirm_headphone_write(uint8_t command, unsigned index, uint8_t expected)
{
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 100 * NSEC_PER_MSEC;
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        if (command == VCMD_HEADPHONE_VOL) {
            uint8_t actual;
            if (read_headphone_level(index, &actual) && actual == expected) return true;
        } else {
            bool actual;
            if (read_headphone_mute(index, &actual) && actual == (expected != 0)) return true;
        }
        if (attempt == 2 || clock_gettime_nsec_np(CLOCK_MONOTONIC) >= deadline) break;
        usleep(20 * 1000);
    }
    return false;
}

static int mute_headphone_at_connect(HeadphoneConfiguration configuration, uint64_t index)
{
    if (index > 1) return -1;
    /* The legacy mute rule can target an unidentified handle. The instance
       and count still bind the write to that exact open configuration. */
    if (!gUSBDev || configuration.identity != gUnitIdentity ||
        configuration.instance != gHelperInstance || configuration.configures != gConfigureCount) return -2;
    if (gFollowFrontPanel && gHeadphones.identity == gUnitIdentity &&
        gHeadphones.outputs[index].muteKnown && !gHeadphones.outputs[index].muted &&
        gHeadphones.outputs[index].followMuteChanged) {
        LOG("Headphone %u connect mute refused: follow poll recorded a newer unmuted front-panel state",
            (unsigned)index + 1);
        return HELPER_STATUS_FOLLOW_UNMUTED;
    }
    uint8_t on = 1;
    if (headphone_transfer(false, (HeadphoneRead){VCMD_HEADPHONE_MUTE, (uint16_t)index, 1}, &on)) return -1;
    if (!gUnitIdentity) forget_unidentified_headphone((unsigned)index, false, true);
    if (!confirm_headphone_write(VCMD_HEADPHONE_MUTE, (unsigned)index, on)) return -1;
    if (gUnitIdentity && note_headphone_write(VCMD_HEADPHONE_MUTE, (unsigned)index, &on, 1))
        flush_volume_state();
    return 0;
}

/* A connect read can adopt an unmute, but must never issue one. Reconcile
   the selected Mac control through the same no-echo message as configure. */
static int sync_headphone_mute_at_connect(HeadphoneConfiguration configuration, uint64_t index, bool muted)
{
    if (index > 1) return -1;
    if (!headphone_configuration_matches(configuration) || gMonitorOutput != MONITOR_OUTPUT_HP1 + index)
        return -2;
    if (gCachedMuted != muted) {
        gCachedMuted = muted;
        gVolumeStateDirty = true;
        flush_volume_state();
    }
    report_volume_state(gAudioPluginPeer, false, true);
    return 0;
}

static void configure_headphones(bool locked, bool readEarly, uint64_t readinessDeadline)
{
    /* At most 10.83 s under transfer timeouts for this part of configure:
       readiness (1.5 s), identity plus six value proofs (7 x 750 ms),
       four writes (4 x 150 ms) and four confirmations (4 x 870 ms).
       The surrounding legacy routing and lock/unlock are unchanged. */
    /* A readiness wait already spent before the card reads (a stored row)
       and expired is not repeated: the rest runs as version 6 did. */
    if (!readEarly && !(readinessDeadline && !gHeadphoneRestoreReady)) {
        gHeadphoneRestoreReady = locked && (readinessDeadline ?
            wait_for_headphone_restore_until(readinessDeadline) : wait_for_headphone_restore());
    }
    /* Read the speaker mode only after the readiness wait.  Once 0xDB has
       answered, it is a usable decoy for the believed 0x25 read. */
    if (gFollowFrontPanel && gHeadphoneRestoreReady) {
        uint8_t mode = 0;
        if (headphone_read_believed((HeadphoneRead){VCMD_SPEAKER_MODE, 0, 1}, &mode) &&
            (mode == 0 || mode == 2 || mode == 6 || mode == 8 || mode == 9 || mode == 10)) {
            note_speaker_mode(VCMD_SPEAKER_MODE, 0, &mode, 1);
            LOG("SpeakerMode read during configure: %u (%s)", mode,
                gSpeakerLineMode ? "Line" : "non-Line");
        } else {
            LOG("SpeakerMode read during configure: unknown");
        }
    }
    if (!readEarly) gUnitIdentity = locked ? read_headphone_unit_identity() : 0;
    const bool restore = gUnitIdentity && gHeadphones.identity == gUnitIdentity;
    if (gUnitIdentity) select_headphone_block(gUnitIdentity);

    for (unsigned i = 0; i < 2; i++) {
        const HeadphoneState *saved = &gHeadphones.outputs[i];
        uint8_t level = 0;
        bool muted = false;
        bool levelWritten = false, muteWritten = false;
        bool levelOK = restore && saved->levelKnown && read_headphone_level(i, &level);
        if (levelOK && saved->attenuation > level) {
            level = saved->attenuation;
            levelWritten = headphone_transfer(false, (HeadphoneRead){VCMD_HEADPHONE_VOL, i, 1}, &level) == 0;
            levelOK = levelWritten && confirm_headphone_write(VCMD_HEADPHONE_VOL, i, level);
        }
        bool muteOK = restore && saved->muteKnown && read_headphone_mute(i, &muted);
        if (restore && saved->muteKnown && saved->muted && (!muteOK || !muted)) {
            uint8_t on = 1;
            muteWritten = headphone_transfer(false, (HeadphoneRead){VCMD_HEADPHONE_MUTE, i, 1}, &on) == 0;
            bool confirmed = muteWritten && confirm_headphone_write(VCMD_HEADPHONE_MUTE, i, on);
            /* A one-way precaution on an unreadable unit remains unverified. */
            muteOK = muteOK && confirmed;
            muted = true;
        }
        /* Configure verifies what the unit has and can reapply the saved
           value. Only an observation or a passing write changes saved
           intent. A unit already quieter or muted keeps its live state. */
        gHeadphoneLevelVerified[i] = levelOK;
        gHeadphoneMuteVerified[i] = muteOK;
        gHeadphoneLevelRestorePending[i] = restore && saved->levelKnown && !levelOK;
        gHeadphoneMuteRestorePending[i] = restore && saved->muteKnown && !muteOK;

        /* Volume Keys prefers the latest believed read. A verified restore
           still gives us a live value if that read fails. The saved
           headphone record is independent of this cache. */
        if (gMonitorOutput == MONITOR_OUTPUT_HP1 + i) {
            uint8_t chosenLevel;
            bool chosenMute;
            bool levelRead = read_headphone_level(i, &chosenLevel);
            if (levelRead || levelOK) {
                gCachedAttenuation = levelRead ? chosenLevel : level;
                gHasReceivedVolume = true;
                gVolumeStateDirty = true;
            }
            bool muteRead = read_headphone_mute(i, &chosenMute);
            if (muteRead || muteOK) {
                gCachedMuted = muteRead ? chosenMute : muted;
                gVolumeStateDirty = true;
            }
        }
        char levelStatus[48] = "not verified", muteStatus[48] = "not verified";
        if (!levelOK && levelWritten) snprintf(levelStatus, sizeof levelStatus, "write acknowledged, not verified");
        if (!muteOK && muteWritten) snprintf(muteStatus, sizeof muteStatus, "write acknowledged, not verified");
        if (levelOK) snprintf(levelStatus, sizeof levelStatus, "%u dB attenuation%s",
                              (unsigned)level, levelWritten ? " written" : " verified");
        if (muteOK) snprintf(muteStatus, sizeof muteStatus, "%s%s",
                             muted ? "muted" : "unmuted", muteWritten ? " written" : " verified");
        LOG("Headphone %u configure: level %s, user mute %s", i + 1, levelStatus, muteStatus);
    }
}

/* Bring the unit up for USB playback. The original's ApplySettingsToHardware
   (og_source/maestrolink/Software/SymphonyIO.cpp:4660-4708) wrote the saved
   settings under one PreferenceLoadLock; this helper holds none of the
   user's settings, so it writes only what audio needs and leaves the rest to
   Maestro, which restores the saved state after every connect and recovery:
     1. PreferenceLoadLock(true)  — mute XMOS while configuring
     2. Speaker volume/mute (the cached values; the speaker MODE is the
        user's setting and is not touched here)
     3. Clock source → Internal/Master (the USB mode's only clock)
     4. Routing: every USB playback channel straight to the matching output,
        no mixer routed to any output (the original's default)
     5. PreferenceLoadLock(false) — unlock XMOS, audio can flow
   The PreferenceLoadLock handshake is CRITICAL — without step 5 the XMOS
   stays muted and no audio reaches the DAC even though USB frames arrive. */
/* Whether bring-up sends the default OpticalFormat (0x34) to a slot, given its
   OptionBoardType (0xA1) or -1 when the read failed. Only a slot that reads as
   AnalogAES (2) is skipped. Mirrors the dext's BootSendsOpticalFormat. */
static bool proxy_boot_sends_optical_format(int boardType)
{
    return boardType != 2;
}

/* The option board fitted on a slot (OptionBoardType 0xA1, board in wIndex),
   -1 when the read fails. */
static int usb_vendor_read_raw(uint8_t bRequest, uint16_t wValue, uint16_t wIndex,
                               void *outBuf, uint16_t len, uint64_t configure);

static int read_card_type(uint32_t board, uint64_t configure)
{
    uint8_t type = 0;
    if (usb_vendor_read_raw(0xA1, 0, (uint16_t)board, &type, 1, configure) != 1) return -1;
    return type <= 7 ? type : -1;
}

/* A single zero can be residue or a fitted card still starting up. Both
   slots share the same separation. Each confirmation has a bounded timeout. */
static void confirm_empty_cards(int cards[2], uint64_t confirmAt, uint64_t lastStart)
{
    for (unsigned b = 0; b < 2; ++b) {
        if (cards[b] != 0) continue;
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now < confirmAt && confirmAt <= lastStart)
            usleep((useconds_t)((confirmAt - now + 999) / 1000));
        now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        uint8_t type;
        if (now < confirmAt || now > lastStart ||
            !headphone_read((HeadphoneRead){0xA1, b, 1}, &type) || type != 0)
            cards[b] = -1;
    }
}

static int current_board_type(uint32_t board)
{
    int type = read_card_type(board,0);
    return type > 0 ? type : -1;
}

static void power_unlock_retry(unsigned generation);
static int try_recover_usb(bool mayBeTransient);
/* Consecutive failed owed-unlock writes on a handle that stayed open. */
static unsigned gUnlockFailedOnOpenHandle;

static void service_owed_unlock(void)
{
    if (!gUnlockOwed || gLockedForPower) return;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    /* Nothing, not even the app's release, unlocks before audio has run
       (START_UNLOCK_SETTLE_NS); a release asked meanwhile is sent after. */
    if (now < gUnlockSettleUntilNs) return;
    const char *reason = gUnlockReleaseAsked ? "app request" :
                         !app_requested_restore_hold() ?
                             (gUnlockSettleUntilNs ? "audio started" : "last enrolled peer left") :
                         now >= gUnlockDueNs ? "deadline" : NULL;
    if (!reason) return;

    /* A release-only open must not consume the listener's normal bring-up of
       a newly enumerated unit. Restore the closed handle state after the write. */
    const bool temporary = !gUSBDev;
    const bool opened = !temporary || open_usb_device() == 0;
    uint8_t unlock = 0;
    IOUSBDevRequest req = {
        .bmRequestType = USBmakebmRequestType(kUSBOut, kUSBVendor, kUSBDevice),
        .bRequest = VCMD_PREF_LOAD_LOCK, .wLength = 1, .pData = &unlock
    };
    const bool released = opened && usb_timed_request(&req) == kIOReturnSuccess;
    if (temporary && opened) close_usb_device();
    if (released) {
        clear_owed_unlock(reason, true);
    } else {
        /* A handle that stays open but dead (a stale handle with no app
           traffic to trigger recovery, e.g. Maestro hung): after three
           failed attempts run the normal recovery, which reopens and
           configures; that configure then ends with the unlock. */
        if (!temporary && !gRecoveryInProgress && ++gUnlockFailedOnOpenHandle >= 3) {
            gUnlockFailedOnOpenHandle = 0;
            try_recover_usb(false);   /* three failures: reopen and configure */
            if (!gUnlockOwed) return;
        }
        static uint64_t nextFailureLogNs;
        if (now >= nextFailureLogNs) {
            LOG_ERR("Restore unlock hold release failed (%s, %s); still owed",
                    reason, opened ? "USB unlock write failed" : "no USB handle");
            nextFailureLogNs = now + 5 * NSEC_PER_SEC;
        }
    }
}

static void digest_hex(const uint8_t *digest, char hex[65])
{
    for (unsigned i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) snprintf(hex+2*i, 3, "%02x", digest[i]);
}

/* The XPC peer validates and hashes its immutable payload before entering
   the device queue. A rejected proposal has no image. Only the final
   revision/attachment check and the durable commit can change a row. */
typedef struct {
    CachedPlan plan;
    bool supplied;
} PlanProposal;

static PlanProposal prepare_plan(xpc_object_t msg, ProtectedRow row)
{
    PlanProposal proposal = {0};
    proposal.supplied = xpc_dictionary_get_value(msg, "restorePlan") || xpc_dictionary_get_value(msg, "restoreDigest");
    if (!proposal.supplied) return proposal;
    size_t length = 0, digestLength = 0;
    const void *bytes = xpc_dictionary_get_data(msg, "restorePlan", &length);
    const void *digest = xpc_dictionary_get_data(msg, "restoreDigest", &digestLength);
    PlanImage *image = &proposal.plan.image;
    if (!bytes || !digest || digestLength != sizeof image->digest ||
        !valid_plan_records(bytes, length, row, &proposal.plan.summary)) return proposal;
    CC_SHA256(bytes, (CC_LONG)length, image->digest);
    if (memcmp(image->digest, digest, digestLength)) return proposal;
    image->version = 1;
    image->row = row;
    memcpy(image->bytes, bytes, length);
    CC_SHA256(image, offsetof(PlanImage, checksum), image->checksum);
    proposal.plan.length = plan_header_size() + length;
    return proposal;
}

static void record_applied_plan(const CachedPlan *plan)
{
    gAppliedConfigure = gConfigureCount;
    memcpy(gAppliedDigest, plan->image.digest, sizeof gAppliedDigest);
    gReplayState = "applied";
    gReplayReason = NULL;
    gSilencedChannels &= ~plan->summary.outputChannels;
    refresh_silenced_pairs();
}

static void record_app_held_plan(const CachedPlan *plan)
{
    record_applied_plan(plan);
    char hex[65];
    digest_hex(gAppliedDigest, hex);
    LOG("Restore plan %.8s held by the unit: reported by Maestro in configure %llu",
        hex, (unsigned long long)gConfigureCount);
}

static int publish_plan_row(xpc_object_t msg, ProtectedRow row, bool attached, bool intersect,
                            const PlanProposal *proposal)
{
    xpc_object_t base = xpc_dictionary_get_value(msg, "baseRevision");
    PlanRowState *state = plan_row(row);
    if (proposal->supplied && !base) return -4;
    if (base && (xpc_get_type(base) != XPC_TYPE_UINT64 || xpc_uint64_get_value(base) != state->revision)) return -4;
    if (proposal->supplied && (!attached || intersect)) return -1;
    /* Older peers express a signed clear by omitting intersect on a zero mask. */
    bool narrow = intersect || (!row.mask && !proposal->supplied && base && !xpc_dictionary_get_value(msg,"intersect"));
    if ((!attached || narrow) && (!base || !narrow)) return -1;
    if (attached && !narrow) row.mask |= gOpenProtectedMask | state->additionalMask;
    const CachedPlan *plan = proposal->plan.length && proposal->plan.image.row.mask == row.mask ? &proposal->plan : NULL;
    const CachedPlan *old = cached_plan(row);
    // Check before publication can stop an active replay.
    bool held = plan && gConfigureTableComplete && !gReplayActive && xpc_dictionary_get_bool(msg, "unitHoldsPlan");
    if (plan && old && !memcmp(&plan->image, &old->image, plan_header_size())) {
        if (held) record_app_held_plan(old);
        return 0;
    }
    if (same_pair_key(row,open_plan_key())) {
        stop_replay("publication");
        gAppliedConfigure = 0;
    }
    ++state->revision;
    __block int status;
    __block uint32_t effective;
    uint32_t remove = narrow && !intersect ? PROTECTED_MASK : 0;
    dispatch_sync(protected_file_queue(), ^{
        status = save_protected_pairs(row,attached,intersect,remove,plan,&effective);
    });
    if (status == -1) {
        LOG("Restore plan not published: %s",narrow ? "mask narrowing refused or save failed" : "storage failed");
        if (attached && !narrow) {
            set_additional_mask(state,state->additionalMask | row.mask);
            gOpenProtectedMask |= row.mask;
            discard_plans(row.identity,"storage failed",true);
        }
        return -1;
    }
    if (same_pair_key(row,open_plan_key())) {
        uint32_t added = effective & ~gOpenProtectedMask;
        for (unsigned i = 0; i < 18; ++i)
            if (added & (1u << i)) state->directChannels &= ~(3ull << (2*i));
        gOpenProtectedMask = effective;
    }
    set_additional_mask(state,0);
    if (proposal->supplied && !plan) status = -3;
    if (!status && plan) {
        char hex[65];
        digest_hex(plan->image.digest, hex);
        LOG("Restore plan %.8s stored: %u writes, mask 0x%x",hex,plan->summary.writes,row.mask);
        if (held) record_app_held_plan(plan);
    } else LOG("Restore plan not published: %s",status ? "admission refused" : "mask only");
    return status;
}

static bool usb_enumeration_matches_open_handle(void);

#ifndef REPLAY_AFTER
/* A strict one-shot timer. dispatch_after on this daemon fired about 30 ms
   late per call (hardware, 2026-12-08: 367 writes took 14.4 s where the gaps
   add up to about 4 s), because the system coalesces a background daemon's
   timers. The gaps themselves are the app's: 5 ms and 25 ms. */
static void replay_after_strict(uint64_t delay, dispatch_block_t block)
{
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, gQueue);
    if (!timer) {   // never seen; fall back to the ordinary timer rather than lose the step
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), gQueue, block);
        return;
    }
    dispatch_block_t work = Block_copy(block);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(timer, ^{
        dispatch_source_cancel(timer);
        work();
    });
    dispatch_source_set_cancel_handler(timer, ^{
        Block_release(work);
        dispatch_release(timer);
    });
    dispatch_resume(timer);
}
#define REPLAY_AFTER(delay, block) replay_after_strict((delay),(block))
#endif
/* Only this configure can own a continuation. Re-look up its row on each
   turn: a publication can move a cached image to another slot. */
static void replay_step(uint64_t configure, size_t offset, uint64_t start, unsigned writes, unsigned held)
{
    if (!gReplayActive || configure != gConfigureCount) return;
    CachedPlan *plan = cached_plan(open_plan_key());
    if (!gUSBDev || !plan || app_requested_restore_hold() || gPowerLockRequested) {
        stop_replay("unit or enrollment changed");
        return;
    }
    if (!offset) {
        AudioObjectID device = find_usb_device();
        if (device == kAudioObjectUnknown || !usb_enumeration_matches_open_handle()) {
            stop_replay("unit gone");
            return;
        }
        start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (device != gReplayAudioDevice) {
            gReplayAudioDevice = device;
            gReplayDue = start + 3*NSEC_PER_SEC;
            REPLAY_AFTER(3*NSEC_PER_SEC, ^{ replay_step(configure,0,0,0,0); });
            return;
        }
    }
    gReplayState = "running";
    size_t end = plan->length-plan_header_size();
    while (offset < end) {
        uint8_t *r = plan->image.bytes+offset;
        unsigned gap = replay_gap_ms(r[0]);
        offset += 6+r[5];
        gReplayRemainingMs -= gap+3;
        if (r[0] == VCMD_AUDIO_ROUTING && r[5] == 2 && plan_output_channel(r[6]) >= 0 &&
            gRouteShadow[r[6]] == r[7]) {
            ++held;
            continue;
        }
        uint32_t address = ((uint32_t)(r[1] | r[2]<<8) << 16) | r[3] | r[4]<<8;
        int err = usb_vendor_write_raw(r[0],address,r+6,r[5],USB_WRITE_REPLAY,NULL);
        shadow_note_write(r[0],address,r+6,r[5],!err);
        if (err) { stop_replay("write failed"); return; }
        if (note_speaker_mode(r[0],address,r+6,r[5])) gVolumeStateDirty = true;
        ++writes;
        if (offset < end) {
            REPLAY_AFTER(gap*NSEC_PER_MSEC, ^{ replay_step(configure,offset,start,writes,held); });
            return;
        }
    }
    gReplayActive = false;
    record_applied_plan(plan);
    char hex[65];
    digest_hex(gAppliedDigest,hex);
    LOG("Restore plan %s applied in configure %llu: %u writes, %u already held in %llu ms",hex,
        (unsigned long long)configure,writes,held,(clock_gettime_nsec_np(CLOCK_MONOTONIC)-start)/NSEC_PER_MSEC);
}

static int configure_fpga_routing(void)
{
    if (!gUSBDev) {
        service_owed_unlock();
        return -1;
    }
    flush_volume_state();
    stop_replay("new configure");
    gReplayState = "none";
    gReplayReason = NULL;
    const uint64_t configure = ++gConfigureCount;
    gConfigureTableComplete = false;
    // A delayed report from before this configure cannot describe its table.
    uint64_t allIdentities = 0;
    if (gPlanRows) CFDictionaryApplyFunction(gPlanRows, advance_revision, &allIdentities);
    gAppliedConfigure = 0;
    gReadinessReply = gIdentityResetReply = 0;
    gOpenProtectedMask = 0;
    bool speakerOK = true;
    gConfigurePairMask = gSilencedPairs = 0;
    gSilencedChannels = 0;
    gEmptyCardConfirmAt = 0;
    gUnitIdentity = 0;
    reset_follow_unit_state();
    gHeadphoneRestoreReady = false;
    memset(gHeadphoneLevelVerified, 0, sizeof gHeadphoneLevelVerified);
    memset(gHeadphoneMuteVerified, 0, sizeof gHeadphoneMuteVerified);
    memset(gHeadphoneLevelChanged, 0, sizeof gHeadphoneLevelChanged);
    memset(gHeadphoneMuteChanged, 0, sizeof gHeadphoneMuteChanged);

    int err;

    /* ── Step 1: Lock/mute XMOS while we configure ─────────────────────── */
    const uint64_t configureStartedNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint8_t lock = 1;
    bool lockComplete = true;
    err = usb_vendor_write_raw(VCMD_PREF_LOAD_LOCK, 0, &lock, 1, USB_WRITE_CONFIGURE, &lockComplete);
    if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
    const bool locked = err == 0;
    LOG("PreferenceLoadLock(true): %s", err ? "FAILED" : "OK");

    /* ── Step 2: Speaker volume and mute ───────────────────────────────── */
    /* The speaker output mode (0x25) is not written here. It used to be
       forced to stereo on every configure, which undid the user's choice
       (Output page, Speaker mode) on each connect and recovery. It is one of
       the settings the Mac owns: Maestro writes the saved one back after
       every connect and recovery, as the original did first thing in
       ApplySettingsToHardware (og_source/maestrolink/Software/SymphonyIO.cpp:4669),
       and a unit nobody set a mode for keeps its own. */

    /* Set volume and mute using cached state if available, otherwise safe defaults.
       This avoids a momentary jump to the hardcoded 20dB before restore_cached_volume()
       overwrites it — the hardware hears only one volume value. */
    uint8_t vol = gHasReceivedVolume ? gCachedAttenuation : 20;
    uint8_t muteVal = gHasReceivedVolume ? (gCachedMuted ? 1 : 0) : 0;
    const bool speakers = gMonitorOutput == MONITOR_OUTPUT_SPEAKERS;
    const bool useCache = speakers && !gFollowFrontPanel;
    const char *source = useCache ? (gHasReceivedVolume ? "cached" : "default") : speakers ? "known" : "kept";
    if (useCache || gHasSpeakerLevel) {
        uint8_t level = useCache ? vol : gSpeakerAttenuation;
        err = usb_vendor_write_raw(VCMD_SPEAKER_VOL, 0, &level, 1, USB_WRITE_CONFIGURE, &speakerOK);
        if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
        LOG("SpeakerVolume(%ddB atten [%s]): %s",level,source,err ? "FAILED" : "OK");
    }
    // With follow off, the kept speaker level/mute are one saved pair.
    if (useCache || (gFollowFrontPanel ? gHasSpeakerMute : gHasSpeakerLevel)) {
        uint8_t muted = useCache ? muteVal : gSpeakerMuted;
        if (speakers) muteVal = muted;
        err = usb_vendor_write_raw(VCMD_SPEAKER_MUTE, 0, &muted, 1, USB_WRITE_CONFIGURE, &speakerOK);
        if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
        LOG("SpeakerMute(%s [%s]): %s",muted ? "muted" : "unmuted",source,err ? "FAILED" : "OK");
    }

    /* ── Step 3: Clock source → Internal, Master mode ──────────────────── */
    /* Over USB the clock is always Internal: Apogee's user guide says of
       Clock Source "Only available in Symphony & Standalone AIMs ... USB AIM
       is always Internal", and Maestro offers only Internal over USB
       (ClockSourceMenu.usb). So this is not a user setting being overridden,
       and a source saved under ThunderBridge must never be applied here.
       ClockMode command 0x50, payload 4 bytes — [source, master, loopSync, boardClockSrc]
       Source enum (1-based): 1=Internal, 2=WordClock, 3=LoopSync, 4=IOBoard1, 5=IOBoard2
       Master flag: 0=Slave, 1=Master
       LoopSync: 0=off, 1=on
       boardClockSrc: 0=SPDIFCoax, 1=Optical1-2, etc. */
    uint8_t clock_data[4] = { 0x01, 0x01, 0x00, 0x00 };  /* Internal, Master, no LoopSync */
    err = usb_vendor_write_raw(VCMD_CLOCK_MODE, 0, clock_data, 4, USB_WRITE_CONFIGURE, NULL);
    if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
    LOG("ClockSource(Internal, Master): %s", err ? "FAILED" : "OK");

    /* ── Step 3a: Set optical format to ADAT/SMUX on both IOBoards ───── */
    /* OpticalFormat command 0x34: configures IOBoard Analog FPGA register 0x24
       ("Option Major Mode") which controls the ADAT transmitter/receiver.
       Without this, the ADAT optical port doesn't generate frames.
       nValue = board index (0 or 1), pData[0] = 0 for ADAT/SMUX, 1 for SPDIF.
       Board-agnostic: harmless if board doesn't exist.
       Evidence: og_source SymphonyIOControl.cpp:1301-1320 setOpticalIsSPDIF(),
       SymphonyIOAnalogFPGA.cpp:82-99 writes FPGA register 0x24. */
    /* The format is the one last chosen for each board (ADAT/SMUX, 0, until
       one is), and the remembered S/PDIF Coax Replaces / Mirrors go back too;
       see "Per-board digital settings" above. */
    ProtectedFile savedPairs = load_protected_pairs(NULL);
    bool readEarly = locked && (savedPairs.count || gVolatileMaskCount) && configure == gConfigureCount && gUSBDev;
    int cards[2];
    uint64_t confirmAt = 0;
    {
        for (uint32_t b = 0; b < 2; b++) {
            /* Remembered values go back only on the type of card they were
               written to; see "Per-board digital settings". */
            bool replay = false;
            /* Read once: the type decides both the replay and whether the
               optical format goes out at all. */
            cards[b] = read_card_type(b,configure);
            if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
            if (cards[b] == 0) confirmAt = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 100 * NSEC_PER_MSEC;
            int type = cards[b] > 0 ? cards[b] : -1;
            if (digital_has_replay(b)) {
                replay = digital_replay_allowed(gSavedDigitalBoardType[b], type);
                if (!replay)
                    LOG("Digital settings board%u not replayed: card type %d, remembered for %d",
                        b, type, gSavedDigitalBoardType[b]);
            }
            uint8_t format = (replay && gSavedDigital[0][b] == 1) ? 1 : 0;
            /* An AES card (8x8 AES, type 2) has no optical format: Apogee's
               software never sent one (SymphonyIO_IOBoard.cpp:940-981) and the
               firmware ignores it (SymphonyIOAudioManager.cpp:257-290). Same
               rule as the ThunderBridge driver's BootSendsOpticalFormat: skip
               only a slot that positively reads as AES; a failed read keeps
               the old behaviour. */
            if (proxy_boot_sends_optical_format(type)) {
                int e = usb_vendor_write_raw(VCMD_OPTICAL_FORMAT, b, &format, 1, USB_WRITE_CONFIGURE, NULL);
                if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
                LOG("OpticalFormat board%u = %s: %s", b, format ? "SPDIF" : "ADAT/SMUX",
                    e ? "FAILED" : "OK");
            } else {
                LOG("OpticalFormat board%u: not sent (AES card has no optical port)", b);
            }
            for (int idx = 1; replay && idx <= 2; idx++) {
                if (gSavedDigital[idx][b] < 0) continue;
                uint8_t value = (uint8_t)gSavedDigital[idx][b];
                int err = usb_vendor_write_raw(idx == 1 ? 0x35 : 0x36, b, &value, 1, USB_WRITE_CONFIGURE, NULL);
                if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
                LOG("S/PDIF Coax %s board%u = %u: %s", idx == 1 ? "Replaces" : "Mirrors",
                    b, value, err ? "FAILED" : "OK");
            }
        }
    }

    /* With no rows, preserve the v6 transfer sequence exactly. Otherwise
       spend its single readiness wait here, AFTER the card reads above and
       never before them. A Symphony that has just been switched on holds its
       first request for seconds (3.4 s measured, 2026-12-08) and answers it;
       the short-timeout readiness polls sent in that window instead left its
       control endpoint dead until the next power-cycle. */
    uint64_t lastCardStart = clock_gettime_nsec_np(CLOCK_MONOTONIC) +
        (1500 - HEADPHONE_TRANSFER_TIMEOUT_MS) * NSEC_PER_MSEC;
    if (readEarly) gHeadphoneRestoreReady = wait_for_headphone_restore();

    bool tableComplete = true, tableOK = true;
    /* ── Step 4: Default routes, with silence for saved mixer-fed pairs ── */
    /* USB ch0-15 straight to IOBoard0 ch0-15, Line 1/2 included, and no
       mixer routed to any output. This is the original's default: its reset
       routes every hardware output from a USB playback channel and no mixer
       output anywhere (og_source/maestrolink/Software/
       SymphonyIOUSBAudioRoutingController.cpp:623-712), and the firmware powers
       on the same way (SymphonyIOAudioRouteManager.cpp:226-439). Line 1/2 used
       to be sent through Mixer 1 here (USB → Mixer0 → DAC), with the mixer's
       hardware inputs then muted to hide them; that was ours, not Apogee's.
       A mixer reaches an output only when the user routes it there in Output
       Routing, and Maestro writes those saved routes (and each mixer's
       Software Return source) after this runs, on connect and on recovery.
       Each route sent individually (2 bytes) matching the original daemon's
       ResetOutputRouting() pattern.
       Evidence: og_source SymphonyIORouting.h IOBoard0Ch0=0x20 .. Ch15=0x2F */
    {
        uint8_t table[DIRECT_ROUTE_COUNT][2];
        if (configure == gConfigureCount) {
            if (readEarly && confirmAt) confirm_empty_cards(cards, confirmAt, lastCardStart);
            // With no saved rows keep the v6 configure trace. The first signed
            // enrollment can confirm its empty slots once the samples are apart.
            gEmptyCardConfirmAt = readEarly ? 0 : confirmAt;
            memcpy(gConfigureCards, cards, sizeof cards);
            if (readEarly && gHeadphoneRestoreReady) {
                gUnitIdentity = read_headphone_unit_identity();
                gConfigurePairMask = protected_mask(&savedPairs, gUnitIdentity, cards);
                ProtectedRow row = {gUnitIdentity, {cards[0], cards[1]}, 0};
                if (row.identity) gConfigurePairMask |= plan_row(row)->additionalMask;
                gOpenProtectedMask = gConfigurePairMask;
            }
        }
        unsigned count = direct_route_table(table);
        int ok[3] = {0, 0, 0}, fail[3] = {0, 0, 0};
        for (unsigned i = 0; i < count; i++) {
            int group = i < 16 ? 0 : i < 32 ? 1 : 2;
            int rerr = usb_vendor_write_raw(VCMD_AUDIO_ROUTING, 0, table[i], 2, (int)(i / 2), &tableComplete);
            if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
            shadow_note_write(VCMD_AUDIO_ROUTING, 0, table[i], 2, rerr == 0);
            if (configure == gConfigureCount && table[i][1] == ROUTE_SRC_NONE) {
                unsigned bit = silenced_channel_bit(table[i][0]);
                if (bit < 36) gSilencedChannels |= 1ull << bit;
            }
            if (rerr) fail[group]++; else ok[group]++;
        }
        tableOK = !fail[0] && !fail[1] && !fail[2];
        if (configure == gConfigureCount) refresh_silenced_pairs();
        LOG("IOBoard0 routes: %d OK, %d failed", ok[0], fail[0]);
        /* Step 4b: the same USB channels feed IOBoard1 ch0-15 (ADAT 9-24);
           the FPGA crosspoint allows several destinations per source, as the
           original's two-X-per-row pattern
           (og_source SymphonyIOUSBAudioRoutingController.cpp:681-689).
           Harmless if the slot is empty. */
        LOG("IOBoard1 routes: %d OK, %d failed", ok[1], fail[1]);
        /* Step 4c: both headphones direct (USB 1-2), never left on a mixer. */
        LOG("Headphone routes: %d OK, %d failed", ok[2], fail[2]);
    }

    /* No mixer strip is muted here. All 32 hardware inputs of Mixer 1 used to
       be muted (or unmuted) on every configure for the removed Input
       Monitoring setting; a strip now only ever holds what Maestro shows for
       it, and Maestro restores both mixers after every connect and recovery. */

    /* NOTE: SW Return meter taps (destinations 0xB0-0xB3) cannot be set via
       command 0x31 — the firmware only accepts audio routing destinations
       (0x20+) through this command. Meter tap routing requires direct FPGA
       register writes via XLink, which the legacy daemon did but we cannot
       replicate over USB vendor EP0. SW Return meters will remain inactive
       until a different approach is found (e.g., reading mixer input levels
       from a different TDM group, or implementing XLink register access). */

    /* A recovery during the existing speaker/routing steps can supersede
       this configure. Only the configure that owns the lock may restore. */
    uint8_t earlyReadiness = gReadinessReply, earlyIdentityReset = gIdentityResetReply;
    uint64_t earlyIdentity = gUnitIdentity;
    uint8_t beforeHeadphoneLevel = gCachedAttenuation;
    bool beforeHeadphoneMute = gCachedMuted;
    if (configure == gConfigureCount) {
        configure_headphones(locked && gUSBDev,
                             readEarly && gHeadphoneRestoreReady && gUnitIdentity,
                             readEarly ? lastCardStart : 0);
        if (gMonitorOutput != MONITOR_OUTPUT_SPEAKERS) {
            vol = gCachedAttenuation;
            muteVal = gCachedMuted ? 1 : 0;
        }
    }

    if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
    bool unlockComplete = true;
    /* ── Step 5: Unlock XMOS — audio can now flow ──────────────────────── */
    const bool restoreRequested = app_requested_restore_hold();
    const bool powerOwnsLock = restoreRequested && gPowerLockRequested;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    /* Preserve the deadline of a hold already owed on entry. */
    const bool restoreHold = restoreRequested && !powerOwnsLock && gUSBDev &&
                             (gUnlockOwed ? now < gUnlockDueNs : locked && configure == gConfigureCount);
    /* A slow configure (a unit just switched on holds its first request for
       seconds) ends as Maestro connects and starts reading; audio for this
       unit starts right after it. Hold the unlock through that start (see
       START_UNLOCK_SETTLE_NS). A configure of normal length is over well
       before the app's first read and keeps the unlock here. */
    const bool settleHold = !restoreHold && !restoreRequested && !gPowerLockRequested && gUSBDev &&
                            locked && configure == gConfigureCount && !gAudioStartedNs &&
                            now - configureStartedNs >= START_SLOW_CONFIGURE_NS;
    const bool hold = restoreHold || settleHold;
    if (powerOwnsLock) {
        gLockedForPower = true;
        err = 0;  /* the wake path owns this lock */
    } else if (hold) {
        err = 0;
    } else {
        uint8_t unlock = 0;
        err = usb_vendor_write_raw(VCMD_PREF_LOAD_LOCK, 0, &unlock, 1, USB_WRITE_CONFIGURE, &unlockComplete);
        if (configure != gConfigureCount) return USB_CONFIGURE_SUPERSEDED;
        LOG("PreferenceLoadLock(false): %s — XMOS %s",
            err ? "FAILED" : "OK",
            err ? "STILL MUTED" : "UNLOCKED, audio should flow");
    }

    LOG("Hardware init complete — %s, vol=%ddB, clock=Internal/Master, protected pairs=0x%05x",
        muteVal ? "muted" : "unmuted", vol, gConfigurePairMask);
    if (configure == gConfigureCount) {
        if (err && !gUnlockOwed) {
            gLockedForPower = true;
            power_unlock_retry(++gPowerLockGeneration);
        } else if (!err) {
            if (!powerOwnsLock) gLockedForPower = false;
            if (gMonitorOutput != MONITOR_OUTPUT_SPEAKERS) {
                report_volume_state(gAudioPluginPeer, beforeHeadphoneLevel != gCachedAttenuation,
                                    beforeHeadphoneMute != gCachedMuted);
            }
        }
    }
    /* A held unit is configured and can be reused by the HAL listener. */
    gConfiguredAtNs = err ? 0 : clock_gettime_nsec_np(CLOCK_MONOTONIC);
    flush_volume_state();
    if (hold) {
        if (settleHold) {
            const uint64_t settle = clock_gettime_nsec_np(CLOCK_MONOTONIC) + START_UNLOCK_SETTLE_NS;
            if (settle > gUnlockSettleUntilNs) gUnlockSettleUntilNs = settle;
        }
        if (!gUnlockOwed) {
            gUnlockOwed = true;
            gUnlockFailedOnOpenHandle = 0;
            gUnlockDueNs = clock_gettime_nsec_np(CLOCK_MONOTONIC) + RESTORE_UNLOCK_DEADLINE_NS;
            gUnlockTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
            if (gUnlockTimer) {
                dispatch_source_set_timer(gUnlockTimer, dispatch_time(DISPATCH_TIME_NOW, RESTORE_UNLOCK_TICK_NS),
                                          RESTORE_UNLOCK_TICK_NS, 0);
                dispatch_source_set_event_handler(gUnlockTimer, ^{ service_owed_unlock(); });
                dispatch_resume(gUnlockTimer);
            }
            if (settleHold) LOG("Start unlock hold armed (unlock once audio has run 2 s)");
            else LOG("Restore unlock hold armed (8 s deadline)");
        }
        /* Without its timer nothing would service the hold: release now. */
        gUnlockReleaseAsked = gUnlockTimer == NULL;
        if (!gUnlockTimer) gUnlockSettleUntilNs = 0;
    }
    service_owed_unlock();
    CachedPlan *plan = cached_plan(open_plan_key());
    if (configure != gConfigureCount) return err;
    gConfigureTableComplete = tableOK && tableComplete;
    const char *gate = NULL;
    if (restoreRequested) gate = "app enrolled";
    else if (gPowerLockRequested) gate = "power lock";
    else if (!lockComplete) gate = "lock";
    else if (err || !unlockComplete) gate = "unlock";
    else if (!speakerOK) gate = "speaker protection";
    else if (!tableOK) gate = "route table write";
    else if (!tableComplete) gate = "route table length";
    else if (gReadinessReply != 2 || (readEarly && earlyReadiness != 2)) gate = "readiness";
    else if (!plan || !identified_row(open_plan_key()) || (readEarly && !earlyIdentity)) gate = "identity or cards";
    else if (gIdentityResetReply != 2 || (readEarly && earlyIdentityReset != 2)) gate = "identity readiness";
    else if (!gHeadphoneLevelVerified[0]) gate = "headphone 1 level";
    else if (!gHeadphoneMuteVerified[0]) gate = "headphone 1 mute";
    else if (!gHeadphoneLevelVerified[1]) gate = "headphone 2 level";
    else if (!gHeadphoneMuteVerified[1]) gate = "headphone 2 mute";
    else if (!gPlanCacheComplete) gate = "plan cache incomplete";
    else if (plan->image.row.mask != gOpenProtectedMask) gate = "protected mask";
    if (gate) {
        // An inconclusive identity/card read can itself be the first veto.
        for (unsigned i = 0; i < PLAN_SLOTS; ++i) {
            if (!gPlans[i].length) continue;
            LOG("Restore plan not replayed: %s",gate);
            break;
        }
    } else {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        /* Three seconds after the unlock, not after the handle opened: a unit
           that has just been switched on holds its first request for seconds,
           so counting from the open would start the replay the moment it
           first answers. The app's restore never arrives that early. */
        gReplayDue = (settleHold ? gUnlockSettleUntilNs : now) + 3*NSEC_PER_SEC;
        if (gReplayDue < gOpenedAtNs + 3*NSEC_PER_SEC) gReplayDue = gOpenedAtNs + 3*NSEC_PER_SEC;
        uint64_t delay = gReplayDue > now ? gReplayDue-now : 0;
        gReplayRemainingMs = plan->summary.estimateMs;
        gReplayActive = true;
        gReplayState = "pending";
        char hex[65];
        digest_hex(plan->image.digest,hex);
        LOG("Restore plan %.8s scheduled: start in %llu ms",hex,delay/NSEC_PER_MSEC);
        REPLAY_AFTER(delay, ^{ replay_step(configure,0,0,0,0); });
    }
    return err;
}

/* Restore cached volume/mute state after FPGA reconfiguration.
   configure_fpga_routing() always writes hardcoded defaults (20dB, unmuted).
   If we've received volume commands from the ASP, overwrite with cached state
   so hardware matches what the ASP expects — prevents loud volume jumps. */
static void restore_cached_volume(void)
{
    arm_startup_volume_window(clock_gettime_nsec_np(CLOCK_MONOTONIC));
    /* Only the speakers: headphone restore runs inside the configure lock. */
    if (gHasReceivedVolume && gMonitorOutput == MONITOR_OUTPUT_SPEAKERS) {
        set_hw_volume(gMonitorOutput, gCachedAttenuation);
        set_hw_mute(gMonitorOutput, gCachedMuted);
        LOG("Restored cached volume: %udB atten, mute=%d",
            gCachedAttenuation, (int)gCachedMuted);
    }
    /* else: first boot, keep configure_fpga_routing() defaults (20dB, unmuted) */
}

/* Send a vendor control read request to the Symphony IO USB device.
   bmRequestType = 0xC0 (vendor, device-to-host) for reads.
   Returns bytes read, or -1 on error.  Data written to `outBuf`. */
static int usb_vendor_read_raw(uint8_t bRequest, uint16_t wValue, uint16_t wIndex,
                               void *outBuf, uint16_t len, uint64_t configure)
{
    if (!gUSBDev) return -1;

    IOUSBDevRequest req;
    req.bmRequestType = USBmakebmRequestType(kUSBIn, kUSBVendor, kUSBDevice);
    req.bRequest      = bRequest;
    req.wValue        = wValue;
    req.wIndex        = wIndex;
    req.wLength       = len;
    req.pData         = outBuf;
    req.wLenDone      = 0;

    IOReturn kr = usb_control_request(&req);
    if (kr == kIOReturnSuccess) return (int)req.wLenDone;

    if (is_stale_handle_error(kr)) {
        LOG_ERR("USB vendor read cmd=0x%02X failed: 0x%08X (stale handle)", bRequest, kr);
        if (try_recover_usb(kr != kIOReturnNoDevice) == 0) {
            if (configure && configure != gConfigureCount) return -1;
            /* Retry the read on the new handle */
            req.wLenDone = 0;
            kr = usb_control_request(&req);
            if (kr == kIOReturnSuccess) return (int)req.wLenDone;
        }
    }

    LOG_ERR("USB vendor read cmd=0x%02X failed: 0x%08X", bRequest, kr);
    return -1;
}

static int usb_vendor_read(uint8_t bRequest, uint16_t wValue, uint16_t wIndex,
                           void *outBuf, uint16_t len)
{
    return usb_vendor_read_raw(bRequest, wValue, wIndex, outBuf, len, 0);
}

/* Set the chosen output's level directly via USB (the speakers, or a
   headphone; see monitor_restore_write).
   attenuation: 0 = 0dB (full), 64 = -64dB (silent). */
static int set_hw_volume(uint32_t output, uint8_t attenuation)
{
    if (attenuation > 64) attenuation = 64;
    MonitorKeyWrite w = monitor_restore_write(output, false);
    return usb_vendor_write(w.request, w.nValue, &attenuation, 1);
}

/* Set the chosen output's mute directly via USB. */
static int set_hw_mute(uint32_t output, bool muted)
{
    uint8_t val = muted ? 1 : 0;
    MonitorKeyWrite w = monitor_restore_write(output, true);
    return usb_vendor_write(w.request, w.nValue, &val, 1);
}

/* Open USB device and configure FPGA routing.
   Called when USB device appears (from CoreAudio device listener). */
static void init_usb_hardware(void)
{
    if (reconcile_control_only_usb(&gControl, false)) return;
    if (open_usb_device() != 0) return;

    IOReturn probe = ep0_probe();
    if (handle_is_from_before_replug(probe, find_usb_device() != kAudioObjectUnknown)) {
        LOG("EP0 probe went to the device from before the replug — reopening the one that appeared");
        close_usb_device();
        if (open_usb_device() != 0) return;
        probe = ep0_probe();
    }

    /* open_usb_device() SUCCEEDS against a wedged unit -- it only does
       IOServiceGetMatchingService on VID/PID plus USBDeviceOpen, and a
       device-side EP0 wedge leaves the IOService and the port perfectly alive.
       So "opened" is not evidence of anything.  Ask EP0 directly.

       Getting this wrong cost a live thrash loop: clearing the recovery counters
       on open alone pinned gRecoveryFailures at 1/3 forever, because this
       function runs on every reconcile, so the disarm could never fire and the
       proxy retried a dead unit every ~15s indefinitely. */
    if (probe != kIOReturnSuccess) {
        LOG_ERR("USB device opened but EP0 does not answer — skipping hardware init.");
        LOG_ERR("  Not re-arming recovery and not sending 30 doomed EP0 writes.");
        LOG_ERR("  The unit is wedged device-side. Unplug and replug its USB cable");
        LOG_ERR("  (forces a real re-enumeration); power-cycle the Apogee only if that");
        LOG_ERR("  fails. Then: sudo Tools/deploy-proxy.sh --no-build");
        return;
    }

    /* EP0 answers, so this is a genuinely healthy unit -- a fresh enumeration
       after a replug or power cycle is exactly the event that invalidates an
       earlier "this unit is wedged" conclusion.  Re-arm recovery here, or the
       first real wedge disables it for the daemon's whole lifetime, including
       after the power cycle that fixed the hardware. */
    gRecoveryFailures = 0;
    gRecoveryDisarmed = 0;
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (configured_recently(nowNs, gConfiguredAtNs)) {
        LOG("Hardware already configured %llu ms ago on this handle (USB recovery) — not repeating",
            (unsigned long long)((nowNs - gConfiguredAtNs) / 1000000ull));
        return;
    }
    if (configure_fpga_routing() != USB_CONFIGURE_SUPERSEDED) restore_cached_volume();
}

/* ── CoreAudio device list listener ────────────────────────────────────── */
/*
 * Replaces the old retry timer with an event-driven approach.  Instead of
 * polling 15×2s and then giving up, we permanently listen for device list
 * changes on the system AudioObject.  This handles:
 *   - USB replug at any time (not just a 30s window at startup)
 *   - Sleep/wake cycles where USB re-enumerates
 *   - coreaudiod restarts
 */

dispatch_queue_t gQueue;  /* serial queue for all daemon + audio work */
static int gListenerRegistered = 0;

/* Whether a Symphony in USB Audio mode is on the bus now. */
static bool usb_audio_unit_in_registry(void)
{
    CFMutableDictionaryRef match = usb_device_matching();
    if (!match) return true;   /* unknown: keep looking, as before */
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!svc) return false;
    IOObjectRelease(svc);
    return true;
}

/* Whether a Symphony in USB Audio mode is on the bus and macOS has finished
   setting it up, so Core Audio should be listing it. Unknown is no. */
static bool configured_usb_audio_unit_in_registry(void)
{
    CFMutableDictionaryRef match = usb_device_matching();
    io_service_t svc = match ? IOServiceGetMatchingService(kIOMainPortDefault, match) : 0;
    if (!svc) return false;
    const bool configured = usb_device_configured(svc);
    IOObjectRelease(svc);
    return configured;
}


/* Leave the hardware alone on daemon replacement, but finish any deferred
   volume-state write before launchd starts the next instance. On gQueue. */
static void stop_helper(const char *reason)
{
    if (pair_active() && (gControl.worker || gSecond.worker)) {
        if (gPairStopping) return;
        gPairStopping = true;
        retire_controls(true, true);
    }
    stop_replay(reason);
    /* Never exit with a unit left muted by an unlock this helper owes. */
    /* One bounded attempt; never a recovery on the way out. */
    if (gUnlockOwed) {
        gUnlockReleaseAsked = true; gUnlockFailedOnOpenHandle = 0; gUnlockSettleUntilNs = 0;
        service_owed_unlock();
    }
    flush_volume_state();
    if (gPairStopping) {
        /* Give an already submitted patient transfer its full deadline,
           but never let a stuck USB stack prevent process replacement. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 31 * NSEC_PER_SEC), gQueue, ^{
            if (gPairStopping && gPairActive) HELPER_EXIT();
        });
        return;
    }
    HELPER_EXIT();
}

enum { STALE_LIST_TICKS = 10, STALE_LIST_MIN_UPTIME_S = 60 };
static unsigned gStaleListTicks;

/* Core Audio can stop updating the device list it keeps inside this process.
   On 2026-12-23 a Symphony left USB at night; hours later it was back, every
   other program saw it, and this helper still held the old list: the entry for
   the unit that had gone failed on every look, the one that had come back was
   not there, and "Maestro USB" stayed hidden until the helper was restarted.
   The list call itself reports success, so the sign is an entry that cannot be
   read. Nothing in this process renews that list; a new process gets a new one,
   and launchd starts it (KeepAlive).

   Only when it has gone on for ten ticks (about 20 s; ticks, not time, because
   the clock runs through sleep) with a Symphony on the bus that Core Audio
   should be listing, and never while the unit is locked for sleep. Render
   callbacks are no reason to wait: with its device gone the AudioUnit goes on
   against the Mac's default output, and the plug-in has been told "absent".
   A helper that never read a sound list does not restart, so a fault
   that a new process does not cure cannot become a loop that keeps setting the
   unit up again. */
static void restart_if_device_list_is_stale(AudioObjectID symphony)
{
    if (symphony != kAudioObjectUnknown || gDeviceListFault == noErr || !gDeviceListWasSound ||
        gPowerLockRequested || gLockedForPower || gRecoveryInProgress ||
        !configured_usb_audio_unit_in_registry()) {
        gStaleListTicks = 0;
        return;
    }
    if (gStaleListTicks < STALE_LIST_TICKS) ++gStaleListTicks;
    if (gStaleListTicks < STALE_LIST_TICKS ||
        clock_gettime_nsec_np(CLOCK_MONOTONIC) - gHelperStartNs < STALE_LIST_MIN_UPTIME_S * NSEC_PER_SEC) return;
    LOG_KEEP("Core Audio's device list is out of date in this helper (error %d for %u checks) and the "
             "Symphony on USB is not in it — restarting the helper", (int)gDeviceListFault, gStaleListTicks);
    gStaleListTicks = 0;
    stop_helper("helper restarting");
}

static bool usb_enumeration_matches_open_handle(void)
{
    if (!gUSBDev || !gUSBRegistryID) return false;
    CFMutableDictionaryRef match = usb_device_matching();
    if (!match) return false;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!svc) return false;
    uint64_t id = usb_registry_entry_id(svc);
    IOObjectRelease(svc);
    return id == gUSBRegistryID;
}

static bool can_reuse_recent_usb_configuration(void)
{
    if (!configured_recently(clock_gettime_nsec_np(CLOCK_MONOTONIC), gConfiguredAtNs))
        return false;
    /* A headphone level or mute that configure could not put back is still
       owed: the second configure is its retry, as in 0.9.37. */
    for (unsigned i = 0; i < 2; ++i)
        if (gHeadphoneLevelRestorePending[i] || gHeadphoneMuteRestorePending[i]) return false;
    /* EP0 can briefly fail while HAL publishes the new device ID. One retry
       keeps the added wait on this queue small; after that the 0.9.37 path. */
    for (unsigned attempt = 0; attempt <= 1; ++attempt) {
        if (attempt) usleep(100000);
        if (!usb_enumeration_matches_open_handle()) return false;
        if (ep0_is_live()) return usb_enumeration_matches_open_handle();
    }
    return false;
}

static OSStatus devices_changed_callback(
    AudioObjectID                inObjectID,
    UInt32                       inNumberAddresses,
    const AudioObjectPropertyAddress* inAddresses,
    void*                        inClientData)
{
    (void)inObjectID; (void)inNumberAddresses; (void)inAddresses; (void)inClientData;

    dispatch_async(gQueue, ^{
        AudioObjectID devID = find_usb_device();

        if (reconcile_control_only_usb(&gControl, false)) {
            maestro_shm_set_presence(gAudioRing, MAESTRO_DEVICE_ABSENT);
            return;
        }

        if (gReplayActive && devID == kAudioObjectUnknown) stop_replay("unit gone");
        /* Tell the plugin immediately. The 2s reconcile tick would get there on
           its own, but this callback is the moment the hardware actually left,
           and the gap between the two is a window where the user can still pick
           a device that is not there. */
        maestro_shm_set_presence(gAudioRing,
            devID == kAudioObjectUnknown ? MAESTRO_DEVICE_ABSENT : MAESTRO_DEVICE_PRESENT);

        /* The Symphony is present but under a DIFFERENT id than the one our
           AudioUnit is bound to. This happens on a replug or a port change: the
           device never "disappears" from our point of view, it is simply
           reassigned, so neither the appeared nor the disappeared branch below
           fires and we stay bound to an id that no longer resolves. CoreAudio
           then falls back to the default output and audio comes out of the Mac's
           speakers while every bridge metric still looks healthy. Rebind. */
        if (devID != kAudioObjectUnknown && gOutputUnit
            && gBoundDeviceID != kAudioObjectUnknown && devID != gBoundDeviceID) {
            LOG("USB device id changed %u -> %u — rebinding audio output",
                gBoundDeviceID, devID);
            unregister_rate_listener();
            stop_audio_output();
            if (!can_reuse_recent_usb_configuration()) {
                close_usb_device();
                init_usb_hardware();
            } else {
                LOG("Same Symphony, configured moments ago and answering: keeping its configuration");
            }
            if (gAudioRing) start_audio_output(gAudioRing);
            return;
        }

        if (devID != kAudioObjectUnknown && !gOutputUnit && gAudioRing) {
            /* USB device appeared and we have shmem — init hardware + start audio */
            LOG("USB device appeared (ID=%u), initializing hardware", devID);
            init_usb_hardware();
            start_audio_output(gAudioRing);
        } else if (devID != kAudioObjectUnknown && !gUSBDev) {
            /* USB device appeared but no USB handle yet — open and configure */
            LOG("USB device appeared (ID=%u), opening USB for hardware control", devID);
            init_usb_hardware();
        } else if (devID == kAudioObjectUnknown && (gOutputUnit || (gUnlockOwed && gUSBDev))) {
            /* USB device disappeared — stop audio and close USB.
               Ring buffer stays allocated so ASP side keeps writing
               (data is silently dropped until the device returns). */
            LOG("USB device disappeared, stopping audio output");
            unregister_rate_listener();
            stop_audio_output();
            gBoundDeviceID = kAudioObjectUnknown;
            close_usb_device();
        }
    });
    return noErr;
}

static void register_device_listener(void)
{
    if (gListenerRegistered) return;

    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus err = AudioObjectAddPropertyListener(
        kAudioObjectSystemObject, &addr, devices_changed_callback, NULL);
    if (err == noErr) {
        gListenerRegistered = 1;
        LOG("Registered CoreAudio device list listener");
    } else {
        LOG_ERR("AudioObjectAddPropertyListener failed: %d", (int)err);
    }
}

/* Allocate shared memory, send it to ASP via XPC, start audio output.
   Must be called on gQueue (serial) so gAudioRing is set atomically. */
static void setup_audio_shmem(xpc_connection_t peer)
{
    if (gAudioPluginPeer != peer) {
        if (gAudioPluginPeer) xpc_release(gAudioPluginPeer);
        gAudioPluginPeer = peer;
        xpc_retain(peer);
    }
    dispatch_async(gQueue, ^{ arm_startup_volume_window(clock_gettime_nsec_np(CLOCK_MONOTONIC)); });
    LOG("setup_audio_shmem: called (gAudioRing=%p, gOutputUnit=%p)",
        (void*)gAudioRing, (void*)gOutputUnit);

    /* Already set up — resend the shmem object to this peer */
    if (gAudioRing) {
        xpc_object_t shm = xpc_shmem_create(gAudioRing, sizeof(MaestroAudioShm));
        if (shm) {
            xpc_object_t reply = xpc_dictionary_create(NULL, NULL, 0);
            xpc_dictionary_set_string(reply, "command", "audioShmem");
            xpc_dictionary_set_value(reply, "shmem", shm);
            xpc_dictionary_set_uint64(reply, "attenuation", gCachedAttenuation);
            xpc_dictionary_set_bool(reply, "muted", gCachedMuted);
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
            xpc_release(shm);
            LOG("Resent existing audio shmem to reconnecting ASP");
        }
        /* Defer AudioUnit start to avoid coreaudiod deadlock (same reason as below) */
        if (!gOutputUnit) {
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                gQueue,
                ^{
                    if (!gOutputUnit && gAudioRing) {
                        LOG("Deferred audio start (resend path)");
                        start_audio_output(gAudioRing);
                    }
                });
        }
        return;
    }

    if (!ensure_audio_ring()) return;
    /* mach_vm_allocate hands back zeroed pages, so the audio buffer and the
       clock slot both start clean. Fill in the contract the plugin validates;
       clockGen stays 0 until the render callback first publishes, which is how
       the plugin knows the hardware clock is not live yet. */
    memset(gAudioRing, 0, sizeof(MaestroAudioShm));
    if (control_reserved()) maestro_shm_set_presence(gAudioRing, MAESTRO_DEVICE_ABSENT);
    gAudioRing->magic         = MAESTRO_SHM_MAGIC;
    gAudioRing->version       = MAESTRO_SHM_VERSION;
    gAudioRing->ringFrames    = MAESTRO_SHM_RING_FRAMES;
    gAudioRing->bytesPerFrame = MAESTRO_SHM_BYTES_PER_FRAME;
    /* Provisional. The real value needs the USB device's buffer size and safety
       offset, which are only known once we have the device -- start_audio_output
       computes it and overwrites this before the plugin can act on it. */
    gAudioRing->delayFrames   = MAESTRO_SHM_MIN_DELAY_FRAMES;
    LOG("Audio shmem allocated at %p (%zu bytes)", (void*)gAudioRing, sizeof(MaestroAudioShm));

    /* Create XPC shmem object and send to ASP */
    xpc_object_t shm = xpc_shmem_create(gAudioRing, sizeof(MaestroAudioShm));
    if (!shm) {
        LOG_ERR("xpc_shmem_create failed");
        return;
    }
    xpc_object_t reply = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(reply, "command", "audioShmem");
    xpc_dictionary_set_value(reply, "shmem", shm);
    xpc_dictionary_set_uint64(reply, "attenuation", gCachedAttenuation);
    xpc_dictionary_set_bool(reply, "muted", gCachedMuted);
    xpc_connection_send_message(peer, reply);
    xpc_release(reply);
    xpc_release(shm);

    LOG("Audio shmem sent to ASP (shm=%p, v%u, ring=%u frames, D=%u frames)",
        (void*)gAudioRing, gAudioRing->version,
        gAudioRing->ringFrames, gAudioRing->delayFrames);

    /* Start a periodic shmem diagnostic to verify sharing works */
    dispatch_source_t timer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    dispatch_source_set_timer(timer,
        dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
        5 * NSEC_PER_SEC, NSEC_PER_SEC);
    __block int diagCount = 0;
    dispatch_source_set_event_handler(timer, ^{
        if (gAudioRing && diagCount < 10) {
            LOG("SHMEM DIAG #%d: shm=%p clockGen=%u lastWrite=%lld rateScalar=%.9f",
                diagCount, (void*)gAudioRing,
                __atomic_load_n(&gAudioRing->clockGen, __ATOMIC_RELAXED),
                (long long)__atomic_load_n(&gAudioRing->lastWriteFrame, __ATOMIC_RELAXED),
                gAudioRing->rateScalar);
            diagCount++;
        }
    });
    dispatch_resume(timer);

    /* Ensure device listener is registered so we catch USB plug/unplug */
    register_device_listener();

    /* Ensure USB hardware is initialized (FPGA routing configured) */
    if (!gUSBDev) init_usb_hardware();

    /* IMPORTANT: Do NOT start the AudioUnit synchronously here.
       This function runs during the ASP's XPC "requestAudioShmem" handler.
       Creating a HAL AudioUnit calls back into coreaudiod, but coreaudiod is
       still loading our ASP — circular IPC → deadlock.
       Delay by 3s so the ASP finishes initializing in coreaudiod first. */
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
        gQueue,
        ^{
            if (!gOutputUnit && gAudioRing) {
                LOG("Deferred audio start: creating AudioUnit (ASP should be ready)");
                start_audio_output(gAudioRing);
            }
        });
}

/* ── MaestroLink helpers ────────────────────────────────────────────────── */

typedef struct {
    int      fd;
    uint32_t msgCounter;
    uint32_t deviceControllerID;
    int      connected;
} DaemonConn;

static void write_le32(uint8_t *buf, uint32_t v) {
    buf[0] = (uint8_t)(v);
    buf[1] = (uint8_t)(v >> 8);
    buf[2] = (uint8_t)(v >> 16);
    buf[3] = (uint8_t)(v >> 24);
}

static uint32_t read_le32(const uint8_t *buf) {
    return (uint32_t)buf[0]
         | ((uint32_t)buf[1] << 8)
         | ((uint32_t)buf[2] << 16)
         | ((uint32_t)buf[3] << 24);
}

/* Send all bytes, handling partial writes. Returns 0 on success. */
static int send_all(int fd, const uint8_t *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, data + sent, len - sent);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

/* Read one framed message (8-byte header + payload). Caller frees result.
   timeout_sec: socket receive timeout. Legacy uses 10s for registration, 1s for ops. */
static uint8_t *read_message(int fd, uint32_t *out_size, int timeout_sec) {
    uint8_t hdr[8];
    struct timeval tv = { .tv_sec = timeout_sec, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    size_t got = 0;
    while (got < 8) {
        ssize_t n = read(fd, hdr + got, 8 - got);
        if (n <= 0) return NULL;
        got += (size_t)n;
    }

    uint32_t magic = read_le32(hdr);
    uint32_t psize = read_le32(hdr + 4);
    if (magic != MAGIC || psize == 0 || psize > 65536) return NULL;

    uint8_t *buf = malloc(8 + psize);
    if (!buf) return NULL;
    memcpy(buf, hdr, 8);

    size_t read_got = 0;
    while (read_got < psize) {
        ssize_t n = read(fd, buf + 8 + read_got, psize - read_got);
        if (n <= 0) { free(buf); return NULL; }
        read_got += (size_t)n;
    }
    *out_size = 8 + psize;
    return buf;
}

/* Skip PropertyChanged notifications, return first Response message. */
static uint8_t *read_response(int fd, uint32_t *out_size, int timeout_sec) {
    for (int i = 0; i < 16; i++) {
        uint8_t *msg = read_message(fd, out_size, timeout_sec);
        if (!msg) return NULL;
        /* objectType is at offset 8+4 = 12 */
        if (*out_size >= 16) {
            uint32_t obj_type = read_le32(msg + 12);
            if (obj_type == OBJ_RESPONSE)    return msg;
            if (obj_type == OBJ_PROP_CHANGED) { free(msg); continue; }
        }
        free(msg);
    }
    return NULL;
}

/* Connect and register with the Apogee daemon. Returns 0 on success. */
static int daemon_connect(DaemonConn *c) {
    if (c->connected) return 0;

    c->fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (c->fd < 0) {
        LOG_ERR("socket() failed: %d", errno);
        return -1;
    }

    signal(SIGPIPE, SIG_IGN);

    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, SOCKET_PATH, sizeof(addr.sun_path));

    if (connect(c->fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        LOG_ERR("connect() to daemon failed: %d", errno);
        close(c->fd);
        c->fd = -1;
        return -1;
    }

    /* Build registration frame */
    size_t uid_len    = strlen(kDeviceUID) + 1;
    size_t bundle_len = strlen(kBundleID)  + 1;
    size_t payload    = 12 + 16 + 12 + uid_len + bundle_len;
    uint8_t *frame    = calloc(1, 8 + payload);
    if (!frame) { close(c->fd); c->fd = -1; return -1; }

    uint8_t *p = frame;
    /* Frame header */
    write_le32(p,   MAGIC);           p += 4;
    write_le32(p,   (uint32_t)payload); p += 4;
    /* Transportable (12 bytes) */
    write_le32(p,   (uint32_t)payload); p += 4;
    write_le32(p,   OBJ_REGISTRATION);  p += 4;
    *p++ = 0x4C;                                  /* byteOrder 'L' */
    p += 3;                                       /* padding */
    /* MessageContent (16 bytes) */
    write_le32(p, ++c->msgCounter);   p += 4;
    write_le32(p, PRI_REGISTER);      p += 4;
    write_le32(p, (uint32_t)getpid());p += 4;
    *p++ = MSG_REGISTRATION;                      /* msgType */
    p += 3;                                       /* padding */
    /* RegistrationContent (12 bytes) */
    write_le32(p, 0);                 p += 4;
    write_le32(p, (uint32_t)uid_len); p += 4;
    write_le32(p, (uint32_t)bundle_len); p += 4;
    /* Strings */
    memcpy(p, kDeviceUID,  uid_len);    p += uid_len;
    memcpy(p, kBundleID,   bundle_len);

    int err = send_all(c->fd, frame, 8 + payload);
    free(frame);
    if (err < 0) {
        LOG_ERR("send registration failed");
        close(c->fd); c->fd = -1; return -1;
    }

    /* Read registration response — legacy uses 10× timeout for registration
       because the daemon may take several seconds to initialize USB devices. */
    uint32_t rsize = 0;
    uint8_t *resp = read_response(c->fd, &rsize, 10);
    if (!resp) {
        LOG_ERR("no registration response (10s timeout)");
        close(c->fd); c->fd = -1; return -1;
    }

    if (rsize >= 48 + 4) {
        uint32_t ret_status = read_le32(resp + 36);
        uint32_t data_size  = read_le32(resp + 44);
        if (ret_status == 0 && data_size >= 4)
            c->deviceControllerID = read_le32(resp + 48);
    }
    free(resp);

    c->connected = 1;
    LOG("Connected to daemon (devCtrlID=%u)", c->deviceControllerID);
    return 0;
}

/* Set a UInt32 property on the Apogee daemon. Returns 0 on success. */
static int daemon_set_uint32(DaemonConn *c, uint32_t prop_id,
                              uint32_t channel, int is_input,
                              uint32_t value)
{
    if (!c->connected && daemon_connect(c) < 0) return -1;

#define SET_PROP_PAYLOAD (12 + 16 + 28 + 4)
    const size_t payload = SET_PROP_PAYLOAD;
    uint8_t frame[8 + SET_PROP_PAYLOAD];
    memset(frame, 0, sizeof(frame));
    uint8_t *p = frame;

    write_le32(p, MAGIC);             p += 4;
    write_le32(p, (uint32_t)payload); p += 4;
    write_le32(p, (uint32_t)payload); p += 4;
    write_le32(p, OBJ_SET_PROPERTY);  p += 4;
    *p++ = 0x4C; p += 3;
    write_le32(p, ++c->msgCounter);           p += 4;
    write_le32(p, PRI_SET);                   p += 4;
    write_le32(p, (uint32_t)getpid());        p += 4;
    *p++ = MSG_SET_PROPERTY; p += 3;
    write_le32(p, c->deviceControllerID);     p += 4;
    write_le32(p, 0);                         p += 4;
    write_le32(p, prop_id);                   p += 4;
    write_le32(p, channel);                   p += 4;
    write_le32(p, 0);                         p += 4;
    write_le32(p, 4);                         p += 4;
    *p++ = (uint8_t)(is_input ? 1 : 0); p += 3;
    write_le32(p, value); p += 4;

    if (send_all(c->fd, frame, sizeof(frame)) < 0) {
        LOG_ERR("send SetProperty failed, marking disconnected");
        close(c->fd); c->fd = -1; c->connected = 0;
        return -1;
    }

    uint32_t rsize = 0;
    uint8_t *resp = read_response(c->fd, &rsize, 2);
    if (!resp) {
        LOG_ERR("no SetProperty response");
        close(c->fd); c->fd = -1; c->connected = 0;
        return -1;
    }
    uint32_t status = (rsize >= 40) ? read_le32(resp + 36) : 1;
    free(resp);

    if (status != 0) {
        LOG_ERR("SetProperty 0x%08X status=%u", prop_id, status);
        return -1;
    }
    return 0;
}

/* ── XPC service ────────────────────────────────────────────────────────── */

static DaemonConn gDaemon = { .fd = -1 };

/* Legacy control handoff: these values describe the Mac's current
   controls. They have no unit identity or believed user-mute mask. */
static void select_monitor_output(uint32_t output, uint8_t attenuation, bool muted)
{
    gMonitorOutput = output;
    gCachedAttenuation = attenuation;
    gCachedMuted = muted;
    gHasReceivedVolume = true;
    note_target_level();
    if (output == MONITOR_OUTPUT_SPEAKERS) gHasSpeakerMute = true;
    /* Until the Mac's control holds this output's values. */
    gVolumeWaitUntilNs = gMuteWaitUntilNs = clock_gettime_nsec_np(CLOCK_MONOTONIC) + SLIDER_WAIT_NS;
    save_volume_state();
}

static bool plugin_command(const char *cmd)
{
    if (!cmd) return false;
    /* Only these four commands are emitted by the AudioServerPlugin. A peer
       becomes the plugin only after its requestAudioShmem handshake and only
       if it has never sent anything else. */
    static const char *plugin[] = {
        "setAttenuation", "setMute", "setHardwareRate", "requestAudioShmem"
    };
    for (unsigned i = 0; i < sizeof plugin / sizeof plugin[0]; i++)
        if (strcmp(cmd, plugin[i]) == 0) return true;
    return false;
}

static void app_peer_add(xpc_connection_t peer)
{
    const bool wasEmpty = gAppPeerCount == 0;
    for (size_t i = 0; i < gAppPeerCount; i++) if (gAppPeers[i] == peer) return;
    if (gAppPeerCount == gAppPeerCapacity) {
        size_t capacity = gAppPeerCapacity ? gAppPeerCapacity * 2 : 4;
        xpc_connection_t *peers = realloc(gAppPeers, capacity * sizeof(*peers));
        if (!peers) {
            /* Allocation failure is fail-closed for polling. */
            gAppPeerOverflow = true;
            return;
        }
        gAppPeers = peers;
        gAppPeerCapacity = capacity;
    }
    xpc_retain(peer);
    gAppPeers[gAppPeerCount++] = peer;
    if (wasEmpty) {
        /* Anything the poll saw before an app connected is older than the
           app's first read.  Keep writes and app notes, which use the separate
           changed arrays, intact. */
        memset(gHeadphoneLevelFollowChanged, 0, sizeof gHeadphoneLevelFollowChanged);
        memset(gHeadphoneMuteFollowChanged, 0, sizeof gHeadphoneMuteFollowChanged);
    }
}

static void app_peer_remove(xpc_connection_t peer);

static PeerRecord *peer_record_find(xpc_connection_t peer)
{
    for (size_t i = 0; i < gPeerRecordCount; i++)
        if (gPeerRecords[i].peer == peer) return &gPeerRecords[i];
    return NULL;
}

static void peer_record_add(xpc_connection_t peer)
{
    if (peer_record_find(peer)) return;
    if (gPeerRecordCount == gPeerRecordCapacity) {
        size_t capacity = gPeerRecordCapacity ? gPeerRecordCapacity * 2 : 4;
        PeerRecord *records = realloc(gPeerRecords, capacity * sizeof(*records));
        if (!records) {
            gAppPeerOverflow = true;
            return;
        }
        gPeerRecords = records;
        gPeerRecordCapacity = capacity;
    }
    xpc_retain(peer);
    gPeerRecords[gPeerRecordCount++] = (PeerRecord){ .peer = peer };
    app_peer_add(peer); /* unknown peers are app peers until proven plugin */
}

static void peer_record_remove(xpc_connection_t peer)
{
    for (size_t i = 0; i < gPeerRecordCount; i++) {
        if (gPeerRecords[i].peer != peer) continue;
        bool held = gPeerRecords[i].holdUnlockForRestore;
        app_peer_remove(peer);
        xpc_release(gPeerRecords[i].peer);
        gPeerRecords[i] = gPeerRecords[--gPeerRecordCount];
        if (held && !app_requested_restore_hold()) service_owed_unlock();
        return;
    }
}

static void peer_mark_command(xpc_connection_t peer, bool isPluginCommand, bool isShmemRequest)
{
    PeerRecord *record = peer_record_find(peer);
    if (!record) {
        peer_record_add(peer);
        record = peer_record_find(peer);
    }
    if (!record) return;
    if (isShmemRequest) record->pluginHandshakeSeen = true;
    if (!isPluginCommand) {
        record->appOnlySeen = true;
        record->plugin = false;
        app_peer_add(peer);
    } else if (record->pluginHandshakeSeen && !record->appOnlySeen && !record->plugin) {
        record->plugin = true;
        app_peer_remove(peer);
    }
}

static void app_peer_remove(xpc_connection_t peer)
{
    for (size_t i = 0; i < gAppPeerCount; i++) {
        if (gAppPeers[i] != peer) continue;
        xpc_release(gAppPeers[i]);
        gAppPeers[i] = gAppPeers[--gAppPeerCount];
        return;
    }
}

static void mark_peer_command(xpc_connection_t peer, bool isPluginCommand, bool isShmemRequest)
{
    if (!gQueue) return;
    xpc_retain(peer);
    dispatch_async(gQueue, ^{
        peer_mark_command(peer, isPluginCommand, isShmemRequest);
        xpc_release(peer);
    });
}

static bool control_insert_value(uint8_t op, uint8_t byte)
{
    return op == 0xc8 ? (byte & (byte - 1)) == 0 : byte <= 1;
}

/* SymphonyIOControl.cpp (og_source), in the common Symphony I/O
   controller used by HD and Standalone: meter banks/holds 48-135,
   soft limit and reference levels 535-788, headphones 826-856,
   optical/coax 1301-1458, MicPre 1605-1786 and 1862-1887.
   HD alone uses inverse Loop Sync (SymphonyIO.cpp:1863-1874). */
static bool control_command_allowed(const ControlOnlySession *session, uint8_t op, bool read, uint16_t pid,
                                    uint16_t value, uint16_t index, size_t length,
                                    const uint8_t *payload)
{
    if (pid != 0x0f && pid != 0x09 && pid != 0x0e && pid != 0x08) return false;
    /* USB Audio owns the unit as soon as discovery sees it.  Do not let a
       stale control-only token write an HD crosspoint during that handoff. */
    if (atomic_load_explicit(&gControlAudioPresent, memory_order_acquire) && op == 0x31 && !read)
        return false;
    size_t expected = 1;
    switch (op) {
    case 0x28: expected = 12; break;
    case 0x30: expected = 64; break;
    case 0x20: case 0x31: expected = 2; break;
    case 0x51: expected = 5; break;
    case 0xa0: expected = 3; break;
    case 0xc0: expected = 8; break;
    case 0xde: expected = 4; break;
    }
    if (length != expected) return false;
    uint8_t byte = read ? 0 : payload[0];
    bool global = value == 0 && index == 0;
    // Channel counts in DeviceDescriptor.IOCardType, in wire-enum order.
    static const uint8_t inputs[] = {0, 0, 8, 8, 16, 0, 16, 2};
    static const uint8_t outputs[] = {0, 0, 8, 8, 0, 16, 16, 6};
    bool known = session->cards[0] < sizeof inputs && session->cards[1] < sizeof inputs;
    unsigned inputCount = known ? inputs[session->cards[0]] + inputs[session->cards[1]] : 0;
    unsigned outputCount = known ? outputs[session->cards[0]] + outputs[session->cards[1]] : 0;
    bool channel = !value && index < inputCount;
    bool input = (value & 0x8000) != 0;
    bool analog = (value == 0 || value == 0x8000) && index < (input ? inputCount : outputCount);
    bool board = !value && index < 2;
    unsigned card = board ? session->cards[index] : UINT8_MAX;
    bool coax = card >= 2 && card <= 7;
    bool optical = card == 3 || card == 4 || card == 5 || card == 7;
    bool preampChannel = known && session->cards[1] == 1 && index < 8 && index < inputs[session->cards[0]];
    bool preamp = !value && preampChannel;
    bool hd = pid == 0x0f || pid == 0x09;
    bool insert = !value && index < 8 && session->cards[1] == 1;
    switch (op) {
    case 0x10: return !read && board && byte <= 15;
    case 0x11: return !read && global && byte <= 2;
    case 0x12: return !read && global && byte <= 3;
    case 0x20: {
        uint16_t type = read ? value & 0x7fff : byte;
        if (!read && !analog) return false;
        if (index >= (input ? inputCount : outputCount)) return false;
        if (!input && type != 1 && type != 2) return false;
        if (type > 4 || (type >= 3 && !preampChannel) || (type == 4 && index >= 4)) return false;
        if (read) return true;
        if (payload[1] == 127) return true;
        if (byte == 0) return payload[1] <= 50;
        return byte <= 2 && (int8_t)payload[1] >= -20 && (int8_t)payload[1] <= 20;
    }
    case 0x25: return global && (read || byte == 0 || byte == 2 || byte == 6 ||
                                 byte == 8 || byte == 9 || byte == 10);
    case 0x13: return !read && global && byte == 1;
    case 0x23: return board && byte <= 64;
    case 0x24: return board && byte <= 1;
    case 0x26: return global && byte <= 64;
    case 0x27: return global && byte <= 1;
    case 0xe7: case 0xe8: return !value && index <= 2 && byte <= 1;
    case 0xe9: return global && (read || (byte >= 1 && byte <= 7));
    // The original took the clock from this in every mode (SymphonyIO.cpp:6456-6471).
    case 0x28: return read && !value && index == 1;
    case 0x30: return read && board;
    case 0x21: return analog && byte <= 5;
    case 0x22: return channel && byte <= 4;
    case 0x34: return optical && byte <= 1;
    case 0x35: return coax && byte <= 8;
    case 0x36: return coax && (read || (byte >= 1 && byte <= 8));
    case 0x31: {
        if (read || !hd || !global || byte < 224 || byte > 227) return false;
        uint8_t source = payload[1];
        if (source >= 32 || (source & 1) != (byte & 1)) return false;
        // Each converter card (IDs 2..7) exposes 16 output channels in its
        // XLink bank; an empty slot or the delegate-only Mic Pre exposes none.
        uint8_t sourceCard = session->cards[source / 16];
        return sourceCard >= 2 && sourceCard <= 7;
    }
    case 0x53: return global && byte <= 1 && hd;
    case 0x54: return global && (read || hd);
    case 0xc8: case 0xc9: return insert && control_insert_value(op, byte);
    case 0xc3: return preamp && byte <= 85;
    case 0xc4: return preamp && index < 4 && byte <= 65;
    case 0xc5: case 0xc6: case 0xca: return preamp && byte <= 1;
    case 0xc7: return preamp && byte <= 8;
    case 0xa0:
        if (!read || value || index > 3) return false;
        if (index <= 1) return true; // overall firmware and main FPGA
        card = session->cards[index - 2];
        return card >= 2 && card < sizeof inputs;
    case 0x51: case 0xc0: case 0xde: return read && global;
    case 0x60: return read && analog;
    case 0xa1: return read && board;
    default: return false;
    }
}

static void control_features(xpc_object_t reply)
{
    xpc_dictionary_set_bool(reply, "controlOnlyHeadphonesAndInserts", true);
    xpc_dictionary_set_bool(reply, "controlOnlyMainOutputFormat", true);
    xpc_dictionary_set_bool(reply, "controlOnlyMainOutputClears", true);
    xpc_dictionary_set_bool(reply, "controlOnlyMonitor", true);
    xpc_dictionary_set_bool(reply, "controlOnlyMeters", true);
}

static void control_status_reply(xpc_object_t reply, const ControlOnlyUnit *listed, unsigned listedCount, bool audio)
{
    pthread_mutex_lock(&gControlStatusLock);
    const ControlOnlySession *session = NULL;
    /* During the one-unit survivor window gCurrentID can still name the unit
       that just left.  The only listed ready row is the authoritative current
       attachment.  With the original two-row listing, retain the old choice
       logic byte-for-byte. */
    if (listed && listedCount == 1 && !audio) {
        for (unsigned i = 0; i < 2; ++i) {
            const ControlOnlySession *candidate = controlSlots[i];
            if (!candidate->retiring && candidate->token &&
                candidate->registryID == listed[0].registryID &&
                candidate->pid == listed[0].productID) {
                session = candidate;
                break;
            }
        }
    }
    if (!session) session = gCurrentID && gSecond.registryID == gCurrentID ? &gSecond : &gControl;
    uint16_t pid = session->token && !session->retiring && session->registryID == gCurrentID ? session->pid : 0;
    if (listed && listedCount == 1 && session->registryID == listed[0].registryID &&
        session->pid == listed[0].productID && session->token && !session->retiring) {
        pid = session->pid;
    }
    xpc_dictionary_set_bool(reply, "controlOnlyFPGAVersions", true);
    xpc_dictionary_set_bool(reply, "controlOnlyPairSupported", true);
    xpc_dictionary_set_bool(reply, "controlOnlyPairActive",
                            listed && !audio && gPairConfirmed && matches_pair(listed, listedCount));
    xpc_dictionary_set_bool(reply, "controlOnlyAudioPresent", audio);
    if (pid) {
        control_features(reply);
        xpc_dictionary_set_uint64(reply, "controlOnlyProductID", pid);
        xpc_dictionary_set_string(reply, "controlOnlyMode", pid == 0x0f || pid == 0x09 ? "proToolsHD" : "standalone");
        xpc_dictionary_set_uint64(reply, "controlOnlyToken", session->token);
        if (session->identity) xpc_dictionary_set_uint64(reply, "controlOnlyIdentity", session->identity);
        if (*session->firmware) xpc_dictionary_set_string(reply, "controlOnlyFirmware", session->firmware);
    }
    xpc_dictionary_set_bool(reply, "controlOnly", pid != 0);
    xpc_object_t units = xpc_array_create(NULL, 0);
    const ControlOnlyUnit *source = listed ? listed : gControlUnits;
    const unsigned count = listed ? listedCount : gControlUnitCount;
    for (unsigned i = 0; i < count; ++i) {
        xpc_object_t unit = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_uint64(unit, "registryID", source[i].registryID);
        xpc_dictionary_set_uint64(unit, "productID", source[i].productID);
        xpc_dictionary_set_uint64(unit, "locationID", source[i].locationID);
        const ControlOnlySession *s = NULL;
        for (unsigned j = 0; j < 2; ++j) {
            const ControlOnlySession *candidate = controlSlots[j];
            if (!candidate->retiring && candidate->registryID == source[i].registryID &&
                candidate->pid == source[i].productID) s = candidate;
        }
        const bool ready = listed && !audio && s && s->token;
        xpc_dictionary_set_bool(unit, "current", pid && source[i].registryID == session->registryID);
        xpc_dictionary_set_string(unit, "state", ready ? "ready" : !s || !listed || audio ? "listed" :
                                  s->retrying ? "retry" : "opening");
        xpc_dictionary_set_uint64(unit, "attachment", s ? s->attachment : 0);
        xpc_dictionary_set_uint64(unit, "sessionToken", ready ? s->token : 0);
        xpc_dictionary_set_uint64(unit, "controlOnlyRefusedRequests", s ? s->refusals : 0);
        control_features(unit);
        if (ready && s->identity) xpc_dictionary_set_uint64(unit, "identity", s->identity);
        if (ready && *s->firmware) xpc_dictionary_set_string(unit, "firmware", s->firmware);
        /* A failed discovery uses gControlUnits, the last good list. Keep
           reporting the remembered choice against that list so a pending app
           switch does not look like a fallback to the old unit. With no choice
           gControlChoice is zero and this field remains omitted. */
        if (control_choice_matches(source[i]))
            xpc_dictionary_set_uint64(reply, "controlOnlySelectedRegistryID", source[i].registryID);
        xpc_dictionary_set_string(unit, "mode", source[i].productID == 0x0f || source[i].productID == 0x09
                                  ? "proToolsHD" : "standalone");
        xpc_array_append_value(units, unit);
        xpc_release(unit);
    }
    xpc_dictionary_set_value(reply, "controlOnlyUnits", units);
    xpc_release(units);
    if (pid) xpc_dictionary_set_uint64(reply, "controlOnlyCurrentRegistryID", session->registryID);
    xpc_dictionary_set_uint64(reply, "controlOnlyRefusedRequests", gRefusalCount);
    if (gRefusals) {
        xpc_object_t copy = xpc_copy(gRefusals);
        xpc_dictionary_set_value(reply, "controlOnlyRefusals", copy);
        xpc_release(copy);
    }
    pthread_mutex_unlock(&gControlStatusLock);
}

static bool has_uint64(xpc_object_t message, const char *key)
{
    xpc_object_t field = xpc_dictionary_get_value(message, key);
    return field && xpc_get_type(field) == XPC_TYPE_UINT64;
}

static void record_control_refusal(ControlOnlySession *session, ControlLabel label, const char *cmd, bool read, bool write,
                                   uint64_t op, const char *refusal)
{
    char key[96];
    if (read || write) snprintf(key, sizeof key, "%s 0x%02llX", cmd, op);
    else snprintf(key, sizeof key, "%.64s", cmd);
    if (!session) LOG("Unassigned refusal: %s", refusal);
    else UNIT_LOG(LOG, label, "Control-only refused %s: %s", read || write ? key : "unsupported command", refusal);
    pthread_mutex_lock(&gControlStatusLock);
    ++gRefusalCount;
    if (session && session->attachment == label.attachment) ++session->refusals;
    if (!gRefusals) gRefusals = xpc_dictionary_create(NULL, NULL, 0);
    if (!xpc_dictionary_get_value(gRefusals, key) && xpc_dictionary_get_count(gRefusals) >= 600)
        strcpy(key, "other requests");
    xpc_dictionary_set_uint64(gRefusals, key, 1 + xpc_dictionary_get_uint64(gRefusals, key));
    pthread_mutex_unlock(&gControlStatusLock);
}

static void handle_control_request(ControlOnlySession *session, xpc_connection_t peer, xpc_object_t msg, bool flagged)
{
    const bool signedApp = flagged && signed_maestro_message(msg);
    xpc_retain(peer);
    xpc_retain(msg);
    const bool scoped = xpc_dictionary_get_value(msg, "sessionToken") || xpc_dictionary_get_value(msg, "registryID");
    const uint64_t requested = xpc_dictionary_get_uint64(msg, scoped ? "sessionToken" : "controlOnlyToken");
    const uint64_t registry = xpc_dictionary_get_uint64(msg, "registryID");
    /* A crossed token is charged to its addressed row. Never fall back
       to generic USB or to the other unit. Capture the generation before
       enqueue, under the same lock as retirement. */
    pthread_mutex_lock(&gControlStatusLock);
    if (registry ? registry == gSecond.registryID : requested && requested == gSecond.token) session = &gSecond;
    const bool known = registry ? registry == session->registryID :
        !pair_active() || (requested && requested == session->token);
    const ControlLabel label = known ? (ControlLabel){session->logSlot, session->pid, session->attachment} :
                                     (ControlLabel){0};
    dispatch_queue_t owner = session->worker;
    const bool stale = !requested || requested != session->token || session->retiring;
    const bool full = owner && session->admitted >= CONTROL_WAITING_LIMIT;
    if (xpc_dictionary_get_value(msg, "registryIDs") ||
        (scoped && (!flagged || !signedApp || !registry || !known || stale || xpc_dictionary_get_value(msg, "controlOnlyToken"))) ||
        (owner && (stale || full))) {
        pthread_mutex_unlock(&gControlStatusLock);
        const char *cmd = xpc_dictionary_get_string(msg, "command");
        record_control_refusal(known ? session : NULL, label, cmd, !strcmp(cmd, "getProperty"), !strcmp(cmd, "setProperty"),
                               xpc_dictionary_get_uint64(msg, "bRequest"), !flagged ? "missing control-only flag" : !signedApp ? "unsigned peer" :
                               full ? "too many waiting requests" : "stale attachment");
        xpc_object_t reply = xpc_dictionary_create_reply(msg);
        if (reply) {
            xpc_dictionary_set_int64(reply, "status", -1);
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        }
        xpc_release(msg);
        xpc_release(peer);
        return;
    }
    if (owner) ++session->admitted;
    dispatch_async(owner ?: gQueue, ^{
        const char *cmd = xpc_dictionary_get_string(msg, "command");
        bool read = strcmp(cmd, "getProperty") == 0;
        bool write = strcmp(cmd, "setProperty") == 0;
        uint64_t op = xpc_dictionary_get_uint64(msg, "bRequest");
        uint64_t value = xpc_dictionary_get_uint64(msg, "wValue");
        uint64_t index = xpc_dictionary_get_uint64(msg, "wIndex");
        size_t length = 0;
        uint8_t bytes[64];
        const void *payload = xpc_dictionary_get_data(msg, "data", &length);
        if (read) length = xpc_dictionary_get_uint64(msg, "dataLength");
        bool hpEdit = xpc_dictionary_get_bool(msg, "headphoneEdit");
        /* An old gQueue message may precede promotion of a failed open. */
        const bool wrongQueue = !owner && session->worker;
        const bool onWorker = owner != NULL;
        bool singleHPRead = !wrongQueue && read && op == 0x54 && (session->pid == 0x0f || session->pid == 0x09) &&
            session->hpVerified && session->lastReplyByte >= 0;
        const char *refusal = NULL;
        if (!flagged) refusal = "missing control-only flag";
        else if (!signedApp) refusal = "unsigned peer";
        else if (wrongQueue || !session->dev || (onWorker ? control_retiring(session) : !session->token))
            refusal = "unit not ready";
        else if ((!onWorker && requested != session->token) ||
                 (scoped && (registry != session->registryID || label.attachment != session->attachment)))
            refusal = "stale attachment";
        else if (!read && !write) refusal = "unsupported command";
        else if (scoped && ((read && xpc_dictionary_get_value(msg, "data")) || (write && xpc_dictionary_get_value(msg, "dataLength")) ||
                 (xpc_dictionary_get_value(msg, "headphoneEdit") &&
                  xpc_get_type(xpc_dictionary_get_value(msg, "headphoneEdit")) != XPC_TYPE_BOOL)))
            refusal = "malformed request";
        else if (hpEdit && !singleHPRead) refusal = "headphone edit read unavailable";
        else if (!has_uint64(msg, "bRequest") || !has_uint64(msg, "wValue") || !has_uint64(msg, "wIndex") ||
                 op > UINT8_MAX || value > UINT16_MAX || index > UINT16_MAX ||
                 !length || length > sizeof bytes || (write && !payload)) refusal = "malformed request";
        else if (!control_command_allowed(session, op, read, session->pid, value, index, length, payload))
            refusal = "command, address or payload outside allowlist";
        bool ok = false;
        if (!refusal) {
            if (write) memcpy(bytes, payload, length);
            if (hpEdit) {
                // This enumeration has already answered a verified 0x54. Keep
                // the edit to one GET. An indistinguishable echo of a different
                // register is a failed edit; the app then does a verified refresh.
                int previous = session->lastReplyByte, previousWrite = session->lastWriteByte;
                bool wasHP = session->lastReplyWasHP;
                ok = control_transfer(session, true, op, value, index, bytes, length, ControlRequestMS) &&
                     (bytes[0] != previous || wasHP) && bytes[0] != previousWrite;
            } else if (read && op == 0xa0 && index) {
                // One GET per FPGA per token, even across app restarts. Prime
                // with the existing identity probe, never another version:
                // firmware and multiple FPGAs may return identical bytes.
                // Compare all three bytes and fail closed on an ambiguous echo.
                // The component is wIndex, as the original sent it over USB
                // (SimpleControlProtocolUSB.cpp:56-57, SymphonyIOControl.cpp:1120-1142).
                unsigned slot = index - 1;
                if (!session->fpga[slot].attempted) {
                    uint8_t uid[8];
                    session->fpga[slot].attempted = true;
                    session->fpga[slot].valid =
                        control_transfer(session, true, 0xc0, 0, 0, uid, sizeof uid, ControlRequestMS) &&
                        control_transfer(session, true, op, 0, index, bytes, length, ControlRequestMS) &&
                        memcmp(bytes, uid, length) != 0;
                    if (session->fpga[slot].valid) memcpy(session->fpga[slot].bytes, bytes, length);
                }
                ok = session->fpga[slot].valid;
                if (ok) memcpy(bytes, session->fpga[slot].bytes, length);
            } else if (read && op == 0x28) {
                // This register clears panel events on read. Prime EP0 with the
                // firmware version so an echo cannot pass as a clock update.
                uint8_t firmware[3];
                ok = control_transfer(session, true, 0xa0, 0, 0, firmware, sizeof firmware, ControlRequestMS) &&
                     control_transfer(session, true, op, value, index, bytes, length, ControlRequestMS) &&
                     memcmp(bytes, firmware, sizeof firmware) != 0;
            } else if (read && op == 0x30) {
                // Live samples change between reads. Never run the static-register echo probe here.
                ok = control_transfer(session, true, op, value, index, bytes, length, ControlRequestMS);
            } else {
                ok = read ? control_read(session, op, value, index, bytes, length)
                          : control_transfer(session, false, op, value, index, bytes, length, ControlRequestMS);
            }
            if (read && op == 0x54) session->lastReplyWasHP = session->hpVerified = ok;
            if (ok && read && (op == 0xc8 || op == 0xc9)) ok = control_insert_value(op, bytes[0]);
            if (write) {
                char hex[3 * sizeof bytes];
                for (size_t i = 0; i < length; ++i)
                    snprintf(hex + 3 * i, sizeof hex - 3 * i, "%02X%s", bytes[i], i + 1 < length ? " " : "");
                UNIT_LOG(LOG, label, "Control-only WRITE 0x%02llX index %llu wValue 0x%04llX bytes [%s] %s",
                    op, index, value, hex, ok ? "OK" : "FAILED");
            }
            if (read && op == 0xa1) {
                uint8_t previous = session->cards[index];
                session->cards[index] = ok ? bytes[0] : UINT8_MAX;
                if (ok && previous != bytes[0])
                    UNIT_LOG(LOG, label, "Control-only unit: card in slot %llu = %u", index + 1, bytes[0]);
            }
        } else {
            record_control_refusal(known ? session : NULL, label, cmd, read, write, op, refusal);
        }
        if (onWorker) {
            pthread_mutex_lock(&gControlStatusLock);
            if (control_retiring(session)) ok = false;
            if (session->admitted) --session->admitted;
            pthread_mutex_unlock(&gControlStatusLock);
        }
        xpc_object_t reply = xpc_dictionary_create_reply(msg);
        if (reply) {
            xpc_dictionary_set_int64(reply, "status", ok ? 0 : read && !flagged ? HELPER_STATUS_UNIT_NOT_OPEN : -1);
            if (ok && read) xpc_dictionary_set_data(reply, "data", bytes, length);
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        }
        xpc_release(msg);
        xpc_release(peer);
    });
    pthread_mutex_unlock(&gControlStatusLock);
}

/* The connection's serial event handler owns its interest. Receipt only
   schedules discovery. No USB work or waiting for gQueue on this peer. */
static void open_control_pair(xpc_connection_t peer, xpc_object_t msg, uint64_t *interest)
{
    xpc_object_t ids = xpc_dictionary_get_array(msg, "registryIDs");
    ControlOnlyUnit units[CONTROL_ONLY_UNIT_LIMIT];
    unsigned count = 0;
    bool audio = false;
    uint64_t generation = 0;
    if (ids && xpc_array_get_count(ids) == 2 && signed_maestro_message(msg) &&
        discover_control_only_units(units, &count, &audio) && !audio && count == 2) {
        uint64_t a = xpc_array_get_uint64(ids, 0), b = xpc_array_get_uint64(ids, 1);
        if ((a == units[0].registryID && b == units[1].registryID) ||
            (a == units[1].registryID && b == units[0].registryID)) {
            pthread_mutex_lock(&gControlStatusLock);
            if (!matches_pair(units, count)) {
                memcpy(gPairUnits, units, sizeof gPairUnits);
                ++gPairGeneration;
                gPairPeers = 0;
                gPairConfirmed = false;
            }
            generation = gPairGeneration;
            if (*interest != generation) ++gPairPeers;
            *interest = generation;
            pthread_mutex_unlock(&gControlStatusLock);
        }
    }
    xpc_object_t reply = xpc_dictionary_create_reply(msg);
    if (reply) {
        xpc_dictionary_set_int64(reply, "status", generation ? 0 : -1);
        xpc_connection_send_message(peer, reply);
        xpc_release(reply);
    }
    if (generation) dispatch_async(gQueue, ^{
        pthread_mutex_lock(&gControlStatusLock);
        bool latest = gPairPeers && generation == gPairGeneration;
        pthread_mutex_unlock(&gControlStatusLock);
        if (latest) reconcile_control_only_usb(&gControl, false);
    });
}

/* The optional raw trace never prints a unit's token, registry ID or serial. */
static bool trace_withheld(xpc_object_t msg)
{
    static const char *const keys[] = {
        "controlOnly", "sessionToken", "controlOnlyToken",
        "registryID", "registryIDs", "serial", "controlOnlyIdentity"
    };
    if (xpc_get_type(msg) != XPC_TYPE_DICTIONARY) return false;
    for (size_t i = 0; i < sizeof keys / sizeof keys[0]; ++i)
        if (xpc_dictionary_get_value(msg, keys[i])) return true;
    return false;
}

static void handle_peer(xpc_connection_t peer) {
    __block uint64_t interest = 0;
    LOG("New XPC peer connected");
    xpc_retain(peer);
    dispatch_async(gQueue, ^{
        peer_record_add(peer);
        xpc_release(peer);
    });
    xpc_connection_set_event_handler(peer, ^(xpc_object_t msg) {
        if (xpc_get_type(msg) == XPC_TYPE_ERROR) {
            LOG("XPC peer disconnected");
            pthread_mutex_lock(&gControlStatusLock);
            const bool last = interest && interest == gPairGeneration && gPairPeers && !--gPairPeers;
            if (last) {
                gPairConfirmed = false;
                ++gPairGeneration;
            }
            interest = 0;
            pthread_mutex_unlock(&gControlStatusLock);
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                if (gAudioPluginPeer == peer) {
                    xpc_release(gAudioPluginPeer);
                    gAudioPluginPeer = NULL;
                }
                if (last && gPairActive) {
                    pthread_mutex_lock(&gControlStatusLock);
                    const bool retire = !gPairPeers;
                    const bool keepSecond = gSecond.registryID == gCurrentID;
                    pthread_mutex_unlock(&gControlStatusLock);
                    if (retire) retire_controls(keepSecond, !keepSecond);
                }
                peer_record_remove(peer);
                xpc_release(peer);
            });
            return;
        }

        /* Raw diagnostic — every non-error event, trace tier only.
           xpc_copy_description allocates and formats the entire dictionary, and
           its output is multi-line, so an always-on copy of this was ~95% of the
           log file by volume at metering rate. */
        if (sTrace && !trace_withheld(msg)) {
            char *desc = xpc_copy_description(msg);
            LOG("XPC raw event: type=%s desc=%.200s",
                xpc_get_type(msg) == XPC_TYPE_DICTIONARY ? "dict" : "other",
                desc ? desc : "(null)");
            if (desc) free(desc);
        }

        if (xpc_get_type(msg) != XPC_TYPE_DICTIONARY) return;

        const char *cmd = xpc_dictionary_get_string(msg, "command");
        if (!cmd) return;

        const bool flagged = xpc_dictionary_get_bool(msg, "controlOnly");
        const bool selection = !strcmp(cmd, "selectControlOnlyUnit");
        if (!strcmp(cmd, "openControlOnlyPair") && !flagged &&
            !xpc_dictionary_get_value(msg, "registryID") && !xpc_dictionary_get_value(msg, "sessionToken") &&
            !xpc_dictionary_get_value(msg, "controlOnlyToken")) {
            open_control_pair(peer, msg, &interest);
            return;
        }
        if (flagged || xpc_dictionary_get_value(msg, "sessionToken") || xpc_dictionary_get_value(msg, "registryIDs") ||
            (!selection && xpc_dictionary_get_value(msg, "registryID")) ||
            (control_reserved() && strcmp(cmd, "helperVersion") && strcmp(cmd, "selectControlOnlyUnit") && strcmp(cmd, "getWriteShadow") && strcmp(cmd, "discardPlan") &&
                        strcmp(cmd, "requestAudioShmem"))) {
            handle_control_request(&gControl, peer, msg, flagged);
            return;
        }
        const bool isPluginCommand = plugin_command(cmd);
        const bool isShmemRequest = strcmp(cmd, "requestAudioShmem") == 0;
        if (!isPluginCommand) {
            /* This is the tick's immediate, lock-free app-traffic gate. It
               must happen before any queue hop or retain. */
            atomic_store_explicit(&gLastAppCommandNs,
                                  clock_gettime_nsec_np(CLOCK_MONOTONIC),
                                  memory_order_release);
        }
        /* With follow disabled, steady-state plug-in traffic needs no queue
           hop. The handshake is still recorded so the peer can be removed
           from the fail-closed app set. */
        if (isShmemRequest ||
            atomic_load_explicit(&gFollowFrontPanelReply, memory_order_acquire))
            mark_peer_command(peer, isPluginCommand, isShmemRequest);

        LOG_V("XPC command: %s", cmd);

        if (strcmp(cmd, "setAttenuation") == 0) {
            uint32_t att = (uint32_t)xpc_dictionary_get_uint64(msg, "attenuation");
            if (att > 64) att = 64;

            /* Reply immediately — fire-and-forget silently dropped on macOS 26. */
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                if (control_reserved()) { xpc_release(peer); return; }
                /* Speakers chosen in Line mode: the set is ignored, as the
                   original did (SymphonyIO.cpp:2345-2351). Nothing is kept
                   either, so the speaker level is what it was. */
                uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                if (startup_volume_refusal_should_report(nowNs, att) ||
                    (gVolumeWaitUntilNs != 0 &&
                     !slider_set_admitted(nowNs, &gVolumeWaitUntilNs, att, gCachedAttenuation))) {
                    LOG("setAttenuation %u ignored: the Mac's volume has not been given output %u's level yet",
                        att, gMonitorOutput);
                    report_volume_state(peer, true, true);
                    xpc_release(peer);
                    return;
                }
                MonitorKeyWrite w = monitor_key_write(gMonitorOutput, gSpeakerLineMode, false);
                if (!w.send) {
                    LOG("setAttenuation %u ignored: Speaker is the output and the speaker mode is Line", att);
                    xpc_release(peer);
                    return;
                }
                /* Cache before writing — used by restore_cached_volume() after recovery */
                gCachedAttenuation = (uint8_t)att;
                gHasReceivedVolume = true;
                const bool headphone = gMonitorOutput != MONITOR_OUTPUT_SPEAKERS;
                note_target_level();
                gVolumeStateDirty = true;
                schedule_volume_save();
                if (gUSBDev) {
                    int err = set_hw_volume(gMonitorOutput, (uint8_t)att);
                    uint8_t level = (uint8_t)att;
                    if (headphone && !err) {
                        gCachedAttenuation = level;
                        gHasReceivedVolume = true;
                        note_headphone_write(w.request, w.nValue, &level, 1);
                    }
                    LOG("setAttenuation %u → USB direct (output %u)", att, gMonitorOutput);
                } else if (gMonitorOutput == MONITOR_OUTPUT_SPEAKERS) {
                    /* Fallback to daemon if USB not open */
                    daemon_set_uint32(&gDaemon, PROP_OUTPUT_LEVEL, 0, 0, att);
                    LOG("setAttenuation %u → daemon (fallback)", att);
                }
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "setMute") == 0) {
            bool muted = xpc_dictionary_get_bool(msg, "muted");

            /* Reply immediately — fire-and-forget silently dropped on macOS 26. */
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                if (control_reserved()) { xpc_release(peer); return; }
                if (startup_mute_refusal_should_report(nowNs, muted) ||
                    (gMuteWaitUntilNs != 0 &&
                     !slider_set_admitted(nowNs, &gMuteWaitUntilNs,
                                          muted ? 1u : 0u, gCachedMuted ? 1u : 0u))) {
                    LOG("setMute %d ignored: the Mac's mute has not been given output %u's yet",
                        (int)muted, gMonitorOutput);
                    report_volume_state(peer, true, true);
                    xpc_release(peer);
                    return;
                }
                MonitorKeyWrite w = monitor_key_write(gMonitorOutput, gSpeakerLineMode, true);
                if (!w.send) {
                    LOG("setMute %d ignored: Speaker is the output and the speaker mode is Line", (int)muted);
                    xpc_release(peer);
                    return;
                }
                /* Cache before writing — used by restore_cached_volume() after recovery */
                gCachedMuted = muted;
                const bool headphone = gMonitorOutput != MONITOR_OUTPUT_SPEAKERS;
                if (!headphone) gHasSpeakerMute = true;
                if (!headphone) save_volume_state();
                if (gUSBDev) {
                    int err = set_hw_mute(gMonitorOutput, muted);
                    uint8_t mute = muted ? 1 : 0;
                    if (headphone && !err) {
                        gCachedMuted = muted;
                        note_headphone_write(w.request, w.nValue, &mute, 1);
                    }
                    LOG("setMute %d → USB direct (output %u)", (int)muted, gMonitorOutput);
                } else if (gMonitorOutput == MONITOR_OUTPUT_SPEAKERS) {
                    daemon_set_uint32(&gDaemon, PROP_OUTPUT_MUTE, 0, 0, muted ? 1 : 0);
                    LOG("setMute %d → daemon (fallback)", (int)muted);
                }
                if (headphone) save_volume_state();
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "setMonitorOutput") == 0) {
            /* Maestro's "Audio Output" choice: which output the volume and
               mute of "Maestro USB" move from now on, with that output's
               current level and mute (read from the unit by Maestro), which
               become the kept ones. Nothing is written to the unit.
               XPC dict: { command, output (1 speakers, 2 HP1, 3 HP2),
               attenuation (0-64), muted }. Refused without all three. */
            uint64_t output = xpc_dictionary_get_uint64(msg, "output");
            uint64_t att = xpc_dictionary_get_uint64(msg, "attenuation");
            bool muted = xpc_dictionary_get_bool(msg, "muted");
            xpc_object_t levelValue = xpc_dictionary_get_value(msg, "attenuation");
            xpc_object_t muteValue = xpc_dictionary_get_value(msg, "muted");
            bool complete = levelValue && xpc_get_type(levelValue) == XPC_TYPE_UINT64 &&
                            muteValue && xpc_get_type(muteValue) == XPC_TYPE_BOOL &&
                            output <= MONITOR_OUTPUT_HP2 && monitor_output_valid((uint32_t)output) && att <= 64;
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                if (complete) {
                    select_monitor_output((uint32_t)output, (uint8_t)att, muted);
                    LOG("setMonitorOutput %u (level %udB atten, mute=%d)", gMonitorOutput,
                        gCachedAttenuation, (int)gCachedMuted);
                } else {
                    LOG_ERR("setMonitorOutput refused: output=%llu attenuation=%llu", output, att);
                }
                if (reply) {
                    xpc_dictionary_set_int64(reply, "status", complete ? 0 : -1);
                    xpc_connection_send_message(peer, reply);
                    xpc_release(reply);
                }
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "setProperty") == 0) {
            /* Generic USB vendor write — the Swift side owns property→USB mapping.
               XPC dict: { command, bRequest, wValue, wIndex, data } */
            uint8_t bReq  = (uint8_t)xpc_dictionary_get_uint64(msg, "bRequest");
            uint16_t wVal = (uint16_t)xpc_dictionary_get_uint64(msg, "wValue");
            uint16_t wIdx = (uint16_t)xpc_dictionary_get_uint64(msg, "wIndex");

            size_t dataLen = 0;
            const void *dataPtr = xpc_dictionary_get_data(msg, "data", &dataLen);
            /* Copy data for async block (XPC message may be released) */
            uint8_t *dataCopy = NULL;
            uint16_t copyLen = 0;
            if (dataPtr && dataLen > 0 && dataLen <= 64) {
                dataCopy = malloc(dataLen);
                if (dataCopy) {
                    memcpy(dataCopy, dataPtr, dataLen);
                    copyLen = (uint16_t)dataLen;
                }
            }

            /* S5: reply AFTER the write completes with the real result, so a failed
               USB vendor write surfaces as a non-zero status the Swift side throws on
               (matching the request-reply model getProperty already uses). */
            xpc_object_t setReply = xpc_dictionary_create_reply(msg);

            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                const PeerRecord *record = peer_record_find(peer);
                const bool restoreUnlock = gUnlockOwed &&
                    ((record && record->holdUnlockForRestore) ||
                     clock_gettime_nsec_np(CLOCK_MONOTONIC) < gUnlockSettleUntilNs) &&
                    bReq == VCMD_PREF_LOAD_LOCK && !wVal && !wIdx && copyLen == 1 && dataCopy[0] == 0;
                if (!gUSBDev && !restoreUnlock) {
                    LOG_ERR("setProperty: USB device not open");
                    if (setReply) {
                        xpc_dictionary_set_int64(setReply, "status", -1);
                        xpc_connection_send_message(peer, setReply);
                        xpc_release(setReply);
                    }
                    free(dataCopy);
                    xpc_release(peer);
                    return;
                }
                /* NOTHING takes the preference load lock on a per-command basis.
                   We used to; it was wrong twice over, for 0x10 and for 0x50.

                   In the legacy stack 0xDD is not a per-write mutex at all -- it is a
                   coarse "this device is not ready, do not load preferences" lifecycle
                   flag. Every caller confirms it: set on sleep, shutdown and restart,
                   cleared on wake (SymphonyIOSymphonyPeripheralDevice.cpp:260,279,298,320
                   and the identical block in SymphonyIOUSBAudioDeviceController.cpp:
                   233,253,273,295), and taken ONCE around a whole
                   ApplySettingsToHardware() batch, released once via SetPeripheralReady()
                   (SymphonyIO.cpp:4708, body :4712-4733).

                   Two further callers exist and neither weakens that, but both were
                   described wrongly here before, so state them exactly:
                     - SymphonyIO.cpp:1142 sets the lock for a firmware version mismatch,
                       but it is dead code: the whole block :1104-:1152 is inside
                       "#if 0 // Version mis-match handling". It never runs.
                     - SymphonyIO.cpp:6329-6337 (GetChangesFromHW) is a READER, not a
                       setter: it reads the lock, usleep(200000)s and returns early so it
                       does not poll hardware mid-batch. It is inside
                       "#ifndef DAEMON_IS_SYMPHONYIOUSB", i.e. excluded from the USB
                       daemon build this proxy replaces.
                   So: no live caller takes the lock per command.

                   0x10 (frontPanelMeterShow) is not in this set. Apogee's
                   runtime path for a meter-source change sends ONE bare 0x10 and takes
                   no lock at all (og_source/maestrolink/Software/SymphonyIO.cpp:2578-2628,
                   the kmAEstroPropertyMetersShowInput handler). Their 0xDD is a coarse
                   batch gate, taken once around a whole ApplySettingsToHardware() run and
                   released once via SetPeripheralReady() -- which reads the lock back and
                   retries 10x/5ms because it can fail (SymphonyIO.cpp:4708, :4712-4733).
                   Wrapping each meter write turned one EP0 transfer into three plus an
                   XMOS mute/unmute cycle, fired blind with both 0xDD results ignored, and
                   a 0x30 meter read timed out immediately afterwards in both hardware
                   failures. The positive claim -- that changing which bank the front-panel
                   LEDs display needs no FPGA reconfigure and no output mute -- is NOT
                   established by our logs; what is established is that Apogee did not
                   take the lock for it, which is the only reason we stopped doing so.
                   See Docs/Learnings.md 2026-09-11 (night).

                   0x50 (clockMode) is not in it either. Note the claim is NOT that only
                   one path emits 0x50 -- setClockMode has at least seven callers
                   (SymphonyIO_IOBoard.cpp:68, OpticalIn_SymphonyIO_Stream.cpp:121,
                   AESIn_SymphonyIO_Stream.cpp:83, DA16AESIn_SymphonyIO_Stream.cpp:57,
                   DA16OpticalIn_SymphonyIO_Stream.cpp:41, five sites inside
                   SymphonyIO::SetClockSource itself (SymphonyIO.cpp:4764,4766,4777,4783,
                   4788, reached from reconfigClock at :4741), and SymphonyIO.cpp:4691 in
                   ApplySettingsToHardware, which IS under the coarse batch lock). The
                   claim is narrower and holds: no path asserts the lock FOR a 0x50.
                   setClockMode itself does NOT set it -- it READS
                   it (SymphonyIOControl.cpp:960-961), sends one bare 0x50
                   (SendRequest(true, SymphonyIOCommands_ClockMode, ...), :1012-1017), then
                   polls getPreferenceLoadLock up to 10x/1000us until the lock returns to
                   the value it had BEFORE the write, failing the call if it never settles
                   (:1019-1035). The firmware perturbs the lock while applying a clock
                   change; the daemon waits for it to come back. It is a settle BARRIER the
                   daemon observes, not a mute the daemon asserts -- so clamping it around
                   our own 0x50 inverted the mechanism.

                   TODO: implement that read-back barrier after a 0x50. Deliberately not
                   done here: it adds EP0 reads, and an EP0 read timing out
                   (0xE0004051 on 0x30) is the unexplained failure we are still chasing.
                   Adding more EP0 reads before understanding that would be backwards.
                   The accepted cost of deferring, stated plainly: legacy returns -1 from
                   setClockMode when the lock never settles within 10x1000us, so the
                   firmware genuinely can fail to apply a clock change. We do not check,
                   so a clock change can report status 0 to the app without having been
                   applied. Symptom to expect: the UI shows the new clock source while the
                   hardware stays on the old one. */
                /* Reconstruct nValue from wValue/wIndex for usb_vendor_write */
                uint32_t nValue = ((uint32_t)wVal << 16) | (uint32_t)wIdx;
                bool held = false;
                int err = restoreUnlock ? 0 : set_property_write(bReq, nValue, dataCopy, copyLen, &held);
                int mixerVal = mixer_param_payload(bReq, dataCopy, copyLen);
                if (restoreUnlock)
                    LOG("setProperty: deferred a 0xDD=0 while the unlock is held");
                else if (held)
                    LOG("setProperty cmd=0x%02X wVal=%u wIdx=%u len=%u: the unit already holds it, not sent",
                        bReq, wVal, wIdx, copyLen);
                else if (mixerVal >= 0)
                    LOG("setProperty cmd=0x%02X wVal=%u wIdx=%u len=%u val=%d: %s",
                        bReq, wVal, wIdx, copyLen, mixerVal, err ? "FAILED" : "OK");
                else
                    LOG("setProperty cmd=0x%02X wVal=%u wIdx=%u len=%u: %s",
                        bReq, wVal, wIdx, copyLen, err ? "FAILED" : "OK");
                /* The speaker mode decides whether the speakers can be moved
                   by the keys (Off, i.e. Line: they cannot). */
                if (!err) {
                    bool changed = note_speaker_mode(bReq, nValue, dataCopy, copyLen) ||
                        note_speaker_level(bReq, nValue, dataCopy, copyLen) ||
                        note_headphone_write(bReq, nValue, dataCopy, copyLen);
                    if (changed) {
                        gVolumeStateDirty = true;
                        if (bReq == VCMD_SPEAKER_VOL || bReq == VCMD_HEADPHONE_VOL) schedule_volume_save();
                        else flush_volume_state();
                    } else if (bReq == VCMD_SPEAKER_MUTE || bReq == VCMD_HEADPHONE_MUTE) {
                        flush_volume_state();
                    }
                }
                if (!err && digital_setting_index(bReq) >= 0 && nValue <= 1 &&
                    note_digital_write(bReq, nValue, dataCopy, copyLen,
                                       current_board_type(nValue)))
                    save_digital_state();
                if (setReply) {
                    xpc_dictionary_set_int64(setReply, "status", err ? -1 : 0);
                    xpc_connection_send_message(peer, setReply);
                    xpc_release(setReply);
                }
                free(dataCopy);
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "getProperty") == 0) {
            /* Generic USB vendor read — request-reply.
               XPC dict: { command, bRequest, wValue, wIndex, dataLength }
               Reply: { status, data } */
            uint8_t bReq  = (uint8_t)xpc_dictionary_get_uint64(msg, "bRequest");
            uint16_t wVal = (uint16_t)xpc_dictionary_get_uint64(msg, "wValue");
            uint16_t wIdx = (uint16_t)xpc_dictionary_get_uint64(msg, "wIndex");
            uint16_t dLen = (uint16_t)xpc_dictionary_get_uint64(msg, "dataLength");
            if (dLen > 64) dLen = 64;

            /* Need to send reply — retain connection info from the message */
            xpc_object_t replyMsg = xpc_dictionary_create_reply(msg);
            if (!replyMsg) {
                LOG_ERR("getProperty: cannot create reply (fire-and-forget message?)");
                return;
            }

            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                if (!gUSBDev) {
                    /* Not -1: the app tells "no unit open" (a real loss, the
                       restore follows when it is back) from a read that failed
                       once (no restore). An older app treats any non-zero
                       status as a failed read, as before. */
                    xpc_dictionary_set_int64(replyMsg, "status", HELPER_STATUS_UNIT_NOT_OPEN);
                    xpc_connection_send_message(peer, replyMsg);
                    xpc_release(replyMsg);
                    note_getproperty_denied();
                    xpc_release(peer);
                    return;
                }
                note_getproperty_succeeded();

                /* Meter reads only: skip the transfer while backed off, and say so.
                   Other commands (volume, clock, routing) still go through --
                   they are user-initiated and rare, and the caller needs a real
                   answer even on a sick bus. */
                if (bReq == 0x30 && meter_is_backed_off()) {
                    xpc_dictionary_set_int64(replyMsg, "status", -1);
                    xpc_connection_send_message(peer, replyMsg);
                    xpc_release(replyMsg);
                    xpc_release(peer);
                    return;
                }

                uint8_t buf[64];
                memset(buf, 0, sizeof(buf));
                int bytesRead = usb_vendor_read(bReq, wVal, wIdx, buf, dLen);

                if (bytesRead < 0) {
                    xpc_dictionary_set_int64(replyMsg, "status", -1);
                    LOG_ERR("getProperty cmd=0x%02X wVal=%u wIdx=%u: FAILED", bReq, wVal, wIdx);
                    if (bReq == 0x30 && !gMeterBackoffSince) {
                        gMeterBackoffSince = mach_absolute_time();
                        LOG("0x30 read failed — pausing meter polling for %.1fs",
                            METER_BACKOFF_SEC);
                    }
                } else {
                    /* One good read clears the backoff immediately; there is no
                       reason to keep meters dark once EP0 is answering again. */
                    if (bReq == 0x30) gMeterBackoffSince = 0;
                    xpc_dictionary_set_int64(replyMsg, "status", 0);
                    xpc_dictionary_set_data(replyMsg, "data", buf, (size_t)bytesRead);

                    /* TDM meter payload dump, throttled. Prints index=value for
                       every word above the silence threshold (0x40); 14-bit
                       level, bit 15 is the over flag.

                       ECHO flag (measured 2026-09-10): the XMOS EP0 handler
                       answers from an uninitialised stack buffer and always
                       ships the host's full wLength, however few bytes the Core3
                       supplied (SymphonyIOVendorSpecifics.xc:15,60,109-113).
                       When bytes 32-39 of the reply are this very request's
                       setup packet {C0 30 wValue 00 00 40 00} the payload is
                       stack residue, not meter data -- every read command on
                       the dev unit returns the same bytes at 12-31. The app
                       detects the same fingerprint and stops trusting the
                       output/mixer groups. Correct behaviour in this log is
                       values that CHANGE between dumps and no ECHO tag. */
                    if (sVerbose && bReq == 0x30) {   /* SymphonyIOCommands_TDMMeterData */
                        static uint64_t sDumpCount = 0;
                        if (++sDumpCount % 40 == 0) {
                            char line[512]; int n = 0;
                            for (int w = 0; w * 2 + 1 < bytesRead && n < (int)sizeof(line) - 24; w++) {
                                uint16_t raw = (uint16_t)buf[w * 2] | ((uint16_t)buf[w * 2 + 1] << 8);
                                uint16_t lvl = raw & 0x3FFF;
                                if (lvl > 0x40)
                                    n += snprintf(line + n, sizeof(line) - n, "[%d]=%u%s ",
                                                  w, lvl, (raw & 0x8000) ? "!" : "");
                            }
                            bool echo = bytesRead >= 40
                                     && buf[32] == 0xC0 && buf[33] == 0x30
                                     && buf[34] == (uint8_t)(wVal & 0xFF)
                                     && buf[35] == (uint8_t)(wVal >> 8)
                                     && buf[36] == 0 && buf[37] == 0
                                     && buf[38] == (uint8_t)(dLen & 0xFF)
                                     && buf[39] == (uint8_t)(dLen >> 8);
                            LOG("METERDUMP grp=%u: %s%s", wVal, n ? line : "(all silent)",
                                echo ? " [ECHO: bytes 32-39 are this request's setup packet -- "
                                       "XMOS EP0 stack residue, firmware returned no meter data]" : "");
                        }
                    }

                    LOG_V("getProperty cmd=0x%02X wVal=%u wIdx=%u → %d bytes",
                          bReq, wVal, wIdx, bytesRead);
                }

                xpc_connection_send_message(peer, replyMsg);
                xpc_release(replyMsg);
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "getSoftwareMeterLevels") == 0) {
            /* Return peak levels measured in the render callback, then reset.
               Response: "levels"   = 8 bytes = 2 × float32 (L, R), linear 0..1
                         "levels16" = MAESTRO_SHM_CHANNELS × float32, one per USB
                                      playback channel ([0]/[1] == L/R). */
            float peaks[2] = { gSwReturnPeakL, gSwReturnPeakR };
            float peaks16[MAESTRO_SHM_CHANNELS];
            peaks16[0] = gSwReturnPeakL;
            peaks16[1] = gSwReturnPeakR;
            for (unsigned ch = 2; ch < MAESTRO_SHM_CHANNELS; ch++) {
                peaks16[ch] = gSwPeak[ch];
                gSwPeak[ch] = 0.0f;
            }
            gSwReturnPeakL = 0.0f;
            gSwReturnPeakR = 0.0f;
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_data(reply, "levels", peaks, sizeof(peaks));
                xpc_dictionary_set_data(reply, "levels16", peaks16, sizeof(peaks16));
                xpc_connection_send_message(peer, reply);
            }
        } else if (strcmp(cmd, "noteHeadphoneState") == 0 || strcmp(cmd, "muteHeadphoneAtConnect") == 0 ||
                   strcmp(cmd, "syncHeadphoneMuteAtConnect") == 0) {
            bool writeMute = strcmp(cmd, "muteHeadphoneAtConnect") == 0;
            bool syncMute = strcmp(cmd, "syncHeadphoneMuteAtConnect") == 0;
            xpc_object_t idx = xpc_dictionary_get_value(msg, "index");
            xpc_object_t id = xpc_dictionary_get_value(msg, "unitIdentity");
            xpc_object_t instance = xpc_dictionary_get_value(msg, "helperInstance");
            xpc_object_t count = xpc_dictionary_get_value(msg, "configures");
            xpc_object_t att = xpc_dictionary_get_value(msg, "attenuation");
            xpc_object_t mute = xpc_dictionary_get_value(msg, "muted");
            xpc_object_t seedValue = xpc_dictionary_get_value(msg, "connectSeed");
            bool hasLevel = att != NULL, hasMute = mute != NULL;
            bool valid = idx && xpc_get_type(idx) == XPC_TYPE_UINT64 &&
                         id && xpc_get_type(id) == XPC_TYPE_UINT64 &&
                         instance && xpc_get_type(instance) == XPC_TYPE_UINT64 &&
                         count && xpc_get_type(count) == XPC_TYPE_UINT64 &&
                         (!hasLevel || xpc_get_type(att) == XPC_TYPE_UINT64) &&
                         (hasMute ? xpc_get_type(mute) == XPC_TYPE_BOOL : !syncMute) &&
                         (!seedValue || xpc_get_type(seedValue) == XPC_TYPE_BOOL);
            HeadphoneConfiguration configuration = {0};
            if (valid) configuration = (HeadphoneConfiguration){
                xpc_uint64_get_value(id), xpc_uint64_get_value(instance), xpc_uint64_get_value(count)
            };
            uint64_t index = valid ? xpc_uint64_get_value(idx) : 0;
            uint64_t level = valid && hasLevel ? xpc_uint64_get_value(att) : 0;
            bool muted = valid && hasMute && xpc_bool_get_value(mute);
            bool seed = valid && seedValue && xpc_bool_get_value(seedValue);
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (!reply) return;
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                int status = -1;
                if (valid) {
                    if (writeMute) status = mute_headphone_at_connect(configuration, index);
                    else if (syncMute) status = sync_headphone_mute_at_connect(configuration, index, muted);
                    else status = note_headphone_state(configuration, index, hasLevel, level, hasMute, muted, seed);
                }
                xpc_dictionary_set_int64(reply, "status", status);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "getWriteShadow") == 0) {
            /* What the unit holds of what this helper wrote (see shadow_reset).
               Reply: { status, routes (256 bytes, the source per destination),
               routesKnown (256 bytes, 1 where known), digital (6 bytes,
               0x34/0x35/0x36 x board 0/1), digitalKnown (6 bytes),
               configures (uint64, gConfigureCount) }. status -2 while no
               unit is open. */
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (!reply) return;
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                uint8_t routes[256], routesKnown[256], digital[6], digitalKnown[6];
                for (unsigned i = 0; i < 256; i++) {
                    routesKnown[i] = gRouteShadow[i] >= 0;
                    routes[i] = gRouteShadow[i] >= 0 ? (uint8_t)gRouteShadow[i] : 0;
                }
                for (unsigned c = 0; c < SHADOW_DIGITAL_COUNT; c++)
                    for (unsigned b = 0; b < 2; b++) {
                        digitalKnown[c * 2 + b] = gDigitalShadow[c][b] >= 0;
                        digital[c * 2 + b] = gDigitalShadow[c][b] >= 0 ? (uint8_t)gDigitalShadow[c][b] : 0;
                    }
                xpc_dictionary_set_int64(reply, "status", gUSBDev ? 0 : HELPER_STATUS_UNIT_NOT_OPEN);
                xpc_dictionary_set_data(reply, "routes", routes, sizeof routes);
                xpc_dictionary_set_data(reply, "routesKnown", routesKnown, sizeof routesKnown);
                xpc_dictionary_set_data(reply, "digital", digital, sizeof digital);
                xpc_dictionary_set_data(reply, "digitalKnown", digitalKnown, sizeof digitalKnown);
                xpc_dictionary_set_uint64(reply, "configures", gConfigureCount);
                xpc_dictionary_set_bool(reply, "supportsUnitHoldsPlan", true);
                xpc_dictionary_set_uint64(reply, "silencedPairs", gSilencedPairs);
                const char *replay = !gAppliedConfigure && !strcmp(gReplayState,"applied") ? "none" : gReplayState;
                xpc_dictionary_set_string(reply,"replayState",replay);
                if (gReplayReason) xpc_dictionary_set_string(reply,"replayReason",gReplayReason);
                if (gReplayActive) {
                    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                    xpc_dictionary_set_uint64(reply,"replayRemainingMs",gReplayRemainingMs +
                        (gReplayDue > now ? (gReplayDue-now)/NSEC_PER_MSEC : 0));
                }
                if (gUSBDev && gUnitIdentity)
                    xpc_dictionary_set_uint64(reply,"planRevision",plan_row(open_plan_key())->revision);
                if (gUSBDev && gAppliedConfigure && gAppliedConfigure == gConfigureCount) {
                    uint8_t cards[] = {gConfigureCards[0], gConfigureCards[1]};
                    xpc_dictionary_set_data(reply, "appliedPlanDigest", gAppliedDigest, sizeof gAppliedDigest);
                    xpc_dictionary_set_data(reply, "appliedPlanCards", cards, sizeof cards);
                    xpc_dictionary_set_uint64(reply, "appliedPlanConfigure", gAppliedConfigure);
                }
                xpc_dictionary_set_uint64(reply, "helperInstance", gHelperInstance);
                xpc_dictionary_set_bool(reply, "unlockOwed", unlock_owed_to_app());
                if (gUnitIdentity) xpc_dictionary_set_uint64(reply, "headphoneUnitIdentity", gUnitIdentity);
                xpc_dictionary_set_data(reply, "headphoneLevelVerified", gHeadphoneLevelVerified,
                                        sizeof gHeadphoneLevelVerified);
                xpc_dictionary_set_data(reply, "headphoneMuteVerified", gHeadphoneMuteVerified,
                                        sizeof gHeadphoneMuteVerified);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
                xpc_release(peer);
            });

        } else if (!strcmp(cmd, "restoreSkipped")) {
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (!reply) return;
            size_t n = 0;
            const void *digest = xpc_dictionary_get_data(msg, "digest", &n);
            uint64_t configure = xpc_dictionary_get_uint64(msg, "configures");
            bool authorized = digest && n == sizeof gAppliedDigest && signed_maestro_message(msg);
            xpc_retain(msg);
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                bool matches = authorized && configure && configure == gAppliedConfigure &&
                               !memcmp(digest, gAppliedDigest, n);
                if (matches) {
                    char hex[65];
                    digest_hex(digest, hex);
                    LOG("USB restore skipped: helper applied plan %s in configure %llu", hex, (unsigned long long)configure);
                }
                xpc_dictionary_set_int64(reply, "status", matches ? 0 : -1);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
                xpc_release(msg);
                xpc_release(peer);
            });
        } else if (!strcmp(cmd, "setProtectedPairs") || !strcmp(cmd, "discardPlan")) {
            bool discard = !strcmp(cmd,"discardPlan");
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (!reply) return;
            uint64_t values[4] = {0};
            const char *fields[] = {"identity","card0","card1","mask"};
            bool valid = signed_maestro_message(msg);
            for (unsigned i = 0; valid && i < (discard ? 3u : 4u); ++i) {
                xpc_object_t v = xpc_dictionary_get_value(msg,fields[i]);
                valid = v && xpc_get_type(v) == XPC_TYPE_UINT64;
                if (valid) values[i] = xpc_uint64_get_value(v);
            }
            ProtectedRow row = {values[0],{values[1],values[2]},values[3]};
            valid = valid && (discard || row.identity) && values[1] <= 7 && values[2] <= 7 &&
                    values[3] <= PROTECTED_MASK && fitted_pair_mask(row);
            xpc_object_t iv = xpc_dictionary_get_value(msg,"intersect");
            valid = valid && (!iv || xpc_get_type(iv) == XPC_TYPE_BOOL);
            bool intersect = iv && xpc_dictionary_get_bool(msg,"intersect");
            PlanProposal proposal = valid && !discard ? prepare_plan(msg, row) : (PlanProposal){0};
            xpc_retain(msg);
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                int status = -1;
                if (valid && discard) {
                    status = discard_plans(row.identity,"saved state changed",true) ? 0 : -1;
                } else if (valid) {
                    bool attached = gUSBDev && gHeadphoneRestoreReady && row.identity == gUnitIdentity &&
                                    usb_enumeration_matches_open_handle();
                    if (attached && gEmptyCardConfirmAt) {
                        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                        if (now < gEmptyCardConfirmAt) attached = false;
                        else {
                            confirm_empty_cards(gConfigureCards,gEmptyCardConfirmAt,
                                                now + HEADPHONE_TRANSFER_TIMEOUT_MS*NSEC_PER_MSEC);
                            gEmptyCardConfirmAt = 0;
                        }
                    }
                    attached = attached && same_pair_key(row,open_plan_key());
                    status = publish_plan_row(msg, row, attached, intersect, &proposal);
                }
                xpc_dictionary_set_int64(reply,"status",status);
                xpc_connection_send_message(peer,reply);
                xpc_release(reply);
                xpc_release(msg);
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "selectControlOnlyUnit") == 0) {
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            uint64_t requested = xpc_dictionary_get_uint64(msg, "registryID");
            ControlOnlyUnit listed[CONTROL_ONLY_UNIT_LIMIT];
            unsigned count = 0;
            bool audio = false, accepted = false, current = false;
            uint64_t generation = 0;
            /* Never wait behind the 30 s first read for the receipt. */
            if (requested && signed_maestro_message(msg) &&
                discover_control_only_units(listed, &count, &audio) && !audio) {
                for (unsigned i = 0; i < count; ++i) {
                    if (listed[i].registryID != requested) continue;
                    pthread_mutex_lock(&gControlStatusLock);
                    gKeepSurvivor = false;
                    gControlChoice = listed[i];
                    generation = ++gControlChoiceGeneration;
                    const bool active = gPairConfirmed && matches_pair(listed, count);
                    if (active) gCurrentID = requested;
                    ControlOnlySession *target = gSecond.registryID == requested ? &gSecond : &gControl;
                    current = active || (target->registryID == requested && target->token);
                    ControlLabel label = {control_slot(listed, count, listed[i]), listed[i].productID,
                                          target->registryID == requested ? target->attachment : 0};
                    pthread_mutex_unlock(&gControlStatusLock);
                    accepted = true;
                    UNIT_LOG(LOG_KEEP, label, "Control-only unit: chose PID 0x%02X at USB location 0x%08X, %u listed%s",
                             (unsigned)listed[i].productID, listed[i].locationID, count,
                             current ? ", already open" : "");
                    break;
                }
            }
            if (!accepted) LOG("Control-only unit: choice refused, %u listed%s", count, audio ? ", USB Audio unit present" : "");
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", accepted ? 0 : -1);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
            if (accepted && !current) dispatch_async(gQueue, ^{
                pthread_mutex_lock(&gControlStatusLock);
                bool latest = generation == gControlChoiceGeneration;
                pthread_mutex_unlock(&gControlStatusLock);
                if (latest) reconcile_control_only_usb(&gControl, false); // Fresh listing, never the peer's.
            });
        } else if (strcmp(cmd, "helperVersion") == 0) {
            /* This probe must remain independent of gQueue.  Configure and
               recovery can occupy it for seconds, while the app gives this
               compatibility question only a short deadline.  App-peer
               classification was queued above before any command block. */
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                if (signed_maestro_message(msg)) {
                    ControlOnlyUnit listed[CONTROL_ONLY_UNIT_LIMIT] = {0};
                    unsigned listedCount = 0;
                    bool audioPresent = false;
                    const bool listedOK = discover_control_only_units(listed, &listedCount, &audioPresent);
                    control_status_reply(reply, listedOK ? listed : NULL, listedCount, audioPresent);
                    xpc_dictionary_set_bool(reply, "controlOnlyListingFailed", !listedOK);
                }
                xpc_dictionary_set_uint64(reply, "helperVersion", MAESTRO_HELPER_VERSION);
                xpc_dictionary_set_uint64(reply, "monitorOutput", gMonitorOutput);
                xpc_dictionary_set_bool(reply, "followFrontPanel",
                                        atomic_load_explicit(&gFollowFrontPanelReply, memory_order_acquire));
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
        } else if (strcmp(cmd, "holdUnlockForRestore") == 0 || strcmp(cmd, "releaseUnlockAfterRestore") == 0) {
            const bool requestHold = strcmp(cmd, "holdUnlockForRestore") == 0;
            xpc_object_t value = xpc_dictionary_get_value(msg, "enabled");
            const bool valid = value && xpc_get_type(value) == XPC_TYPE_BOOL;
            const bool enabled = valid && xpc_bool_get_value(value);
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (!reply) return;
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                PeerRecord *record = peer_record_find(peer);
                int status = 0;
                if (requestHold && valid && record && !record->plugin) {
                    const bool wasHeld = record->holdUnlockForRestore;
                    if (enabled) stop_replay("app enrolled");
                    record->holdUnlockForRestore = enabled;
                    if (wasHeld && !enabled && !app_requested_restore_hold())
                        service_owed_unlock();
                } else if (!requestHold && record && !record->plugin) {
                    if (gUnlockOwed) gUnlockReleaseAsked = true;
                    service_owed_unlock();
                } else {
                    status = -1;
                }
                xpc_dictionary_set_int64(reply, "status", status);
                xpc_dictionary_set_bool(reply, "unlockOwed", unlock_owed_to_app());
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
                xpc_release(peer);
            });
        } else if (strcmp(cmd, "setFollowFrontPanel") == 0) {
            xpc_object_t enabledValue = xpc_dictionary_get_value(msg, "enabled");
            const bool valid = enabledValue && xpc_get_type(enabledValue) == XPC_TYPE_BOOL;
            const bool enabled = valid && xpc_bool_get_value(enabledValue);
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_retain(peer);
                dispatch_async(gQueue, ^{
                    const bool saved = valid && set_follow_front_panel(enabled);
                    xpc_dictionary_set_int64(reply, "status", saved ? 0 : -1);
                    xpc_dictionary_set_bool(reply, "enabled", gFollowFrontPanel);
                    xpc_connection_send_message(peer, reply);
                    xpc_release(reply);
                    xpc_release(peer);
                });
            }
        } else if (strcmp(cmd, "setMixerParam") == 0) {
            /* Dedicated mixer parameter command — bypasses generic setProperty.
               Covers fader (0xB0), pan (0xB1), solo (0xB2), mute (0xB3).
               nValue = (mixer << 16) | channel, data = 1 byte. */
            uint8_t usbCmd   = (uint8_t)xpc_dictionary_get_uint64(msg, "usbCmd");
            uint16_t mixer   = (uint16_t)xpc_dictionary_get_uint64(msg, "mixer");
            uint16_t channel = (uint16_t)xpc_dictionary_get_uint64(msg, "channel");
            uint8_t value    = (uint8_t)xpc_dictionary_get_uint64(msg, "value");

            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                uint32_t nValue = ((uint32_t)mixer << 16) | (uint32_t)channel;
                uint8_t val = value;
                int err = usb_vendor_write(usbCmd, nValue, &val, 1);
                LOG("setMixerParam cmd=0x%02X mixer=%u ch=%u val=%u: %s",
                    usbCmd, mixer, channel, value, err ? "FAILED" : "OK");
                if (reply) {
                    xpc_dictionary_set_int64(reply,"status",err ? -1 : 0);
                    xpc_connection_send_message(peer,reply);
                    xpc_release(reply);
                }
                xpc_release(peer);
            });

        } else if (strcmp(cmd, "setSwReturnMute") == 0) {
            /* Software mute — zeros ch1-2 of the "Maestro USB" render while
               software processing is on. Maestro decides when: only while a
               mixer on USB 1-2 feeds an output (see gSwReturnMuted). */
            int muted = (int)xpc_dictionary_get_int64(msg, "muted");
            atomic_store_explicit(&gSwReturnMuted, muted, memory_order_relaxed);
            LOG("SW Return software mute: %s", muted ? "MUTED" : "unmuted");

            /* Reply — fire-and-forget silently dropped on macOS 26. */
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
        } else if (strcmp(cmd, "setSwReturnLevel") == 0) {
            /* Software level for USB channels 1-2, applied only while software
               processing is on. Maestro keeps it at 0 dB: the unit's mixer owns
               the Software Return fader (0xB0, strip 32).
               Input: dB value (double). -48 to +6 range, or <= -96 for silence. */
            double dB = xpc_dictionary_get_double(msg, "dB");
            float gain;
            if (dB <= -96.0) {
                gain = 0.0f;
            } else {
                gain = powf(10.0f, (float)dB / 20.0f);
            }
            atomic_store_explicit(&gSwReturnGain, gain, memory_order_relaxed);
            atomic_store_explicit(&gSwReturnGainL, gain, memory_order_relaxed);
            atomic_store_explicit(&gSwReturnGainR, gain, memory_order_relaxed);
            LOG("SW Return software level: %.1f dB → gain %.4f", dB, gain);

            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

        } else if (strcmp(cmd, "setSwReturnChannelLevel") == 0) {
            int channel = xpc_dictionary_get_int64(msg, "channel") == 0 ? 0 : 1;
            double dB = xpc_dictionary_get_double(msg, "dB");
            float gain = dB <= -96.0 ? 0.0f : powf(10.0f, (float)dB / 20.0f);
            if (channel == 0) {
                atomic_store_explicit(&gSwReturnGainL, gain, memory_order_relaxed);
            } else {
                atomic_store_explicit(&gSwReturnGainR, gain, memory_order_relaxed);
            }
            LOG("SW Return independent level ch%d: %.1f dB -> gain %.4f", channel + 1, dB, gain);
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

        } else if (strcmp(cmd, "setSwReturnProcessing") == 0) {
            /* Whether the software gain/mute stage processes USB 1-2: on only
               while a mixer on USB 1-2 feeds an output (the app's rule). */
            int enabled = xpc_dictionary_get_int64(msg, "enabled") != 0;
            atomic_store_explicit(&gSwReturnSoftwareProcessing, enabled, memory_order_relaxed);
            LOG("SW Return software processing: %s", enabled ? "enabled" : "disabled");

            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

        } else if (strcmp(cmd, "setLatencyTuning") == 0) {
            /* Measurement aid: the IO buffer, slack and floor the ring delay is
               computed from (0 = default), then the output is rebuilt with them.
               Clamped so no value can lap the ring. Not saved: a helper restart
               goes back to the defaults. */
            uint64_t buf = xpc_dictionary_get_uint64(msg, "bufferFrames");
            uint64_t margin = xpc_dictionary_get_uint64(msg, "jitterMargin");
            uint64_t floor = xpc_dictionary_get_uint64(msg, "minDelay");
            gTuneBufferFrames = buf > 4096 ? 4096 : (uint32_t)buf;
            gTuneJitterMargin = margin > 4096 ? 4096 : (uint32_t)margin;
            gTuneMinDelay     = floor > 8192 ? 8192 : (uint32_t)floor;
            LOG("setLatencyTuning: buffer=%u margin=%u floor=%u", gTuneBufferFrames, gTuneJitterMargin, gTuneMinDelay);
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
            dispatch_async(gQueue, ^{
                stop_audio_output();
                if (gAudioRing) start_audio_output(gAudioRing);
            });
        } else if (strcmp(cmd, "getLatencyStats") == 0) {
            /* Measurement aid: the ring delay now, dropouts (late writes) and
               the worst headroom since the output started or was retuned. */
            MaestroAudioShm* shm = gAudioRing;
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_uint64(reply, "delayFrames", shm ? __atomic_load_n(&shm->delayFrames, __ATOMIC_RELAXED) : 0);
                xpc_dictionary_set_uint64(reply, "lateWrites", shm ? __atomic_load_n(&shm->lateWrites, __ATOMIC_RELAXED) : 0);
                int64_t worst = atomic_load_explicit(&gWorstHeadroom, memory_order_relaxed);
                xpc_dictionary_set_int64(reply, "worstHeadroom", worst == INT64_MAX ? 0 : worst);
                xpc_dictionary_set_bool(reply, "headroomSeen", worst != INT64_MAX);
                xpc_dictionary_set_double(reply, "rate", gHwNominalRate);
                xpc_dictionary_set_uint64(reply, "bufferFrames", gTuneBufferFrames);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
        } else if (strcmp(cmd, "resetAudioOutput") == 0) {
            /* Tear down and recreate the HAL AudioUnit targeting the USB device.
               Fixes stale AudioUnit sessions after FPGA reconfiguration commands
               that disrupt the audio chain without requiring a Mac reboot. */
            LOG("resetAudioOutput: asked for");

            /* Reply immediately — fire-and-forget silently dropped on macOS 26. */
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

            const uint32_t askedGeneration = __atomic_load_n(&gClockGeneration, __ATOMIC_ACQUIRE);
            dispatch_async(gQueue, ^{
                if (!reset_output_still_needed(askedGeneration, gClockGeneration)) {
                    LOG("resetAudioOutput: the output was already rebuilt since it was asked for — not restarted");
                    return;
                }
                LOG("resetAudioOutput: tearing down AudioUnit...");
                stop_audio_output();
                if (gAudioRing) {
                    LOG("resetAudioOutput: recreating AudioUnit...");
                    start_audio_output(gAudioRing);
                } else {
                    LOG("resetAudioOutput: no ring buffer — skipping recreate");
                }
            });
        } else if (strcmp(cmd, "setHardwareRate") == 0) {
            /* Move the REAL USB device's sample rate.
             *
             * The virtual device cannot change its own rate: slots in the shared
             * ring are named in hardware frames, so the hardware has to move
             * first and the virtual device follows. That is correct, and it is
             * also why the Format popup in Audio MIDI Setup did nothing when it
             * was pointed at Maestro USB -- the plugin refused, and had no way to
             * pass the request on to anything that could say yes.
             *
             * This is that way. We are already the process that owns the HAL
             * AudioUnit on the real device, so we can set its rate directly. The
             * nominal-rate listener then fires, the AudioUnit is rebuilt at the
             * new rate, the new rate is published in shared memory, and the
             * plugin follows it -- the same path a rate change made on
             * "Symphony I/O (USB Audio)" already takes.
             */
            double rate = xpc_dictionary_get_double(msg, "rate");

            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            if (reply) {
                xpc_dictionary_set_int64(reply, "status", 0);
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }

            dispatch_async(gQueue, ^{
                /* A rate outside anything this hardware runs is a bug upstream,
                   not a request to honour: setting one would strand the virtual
                   device at a rate it can never match. */
                if (!(rate >= 44100.0 && rate <= 192000.0)) {
                    LOG_ERR("setHardwareRate: refusing %.0f Hz — outside the range "
                            "this hardware runs", rate);
                    return;
                }
                AudioObjectID devID = find_usb_device();
                if (devID == kAudioObjectUnknown) {
                    LOG_ERR("setHardwareRate: USB device not available — cannot set %.0f Hz",
                            rate);
                    return;
                }
                if (fabs(rate - gHwNominalRate) < 1.0) {
                    LOG("setHardwareRate: already at %.0f Hz — nothing to do", rate);
                    return;
                }
                AudioObjectPropertyAddress addr = {
                    kAudioDevicePropertyNominalSampleRate,
                    kAudioObjectPropertyScopeGlobal,
                    kAudioObjectPropertyElementMain
                };
                Float64 want = (Float64)rate;
                OSStatus err = AudioObjectSetPropertyData(devID, &addr, 0, NULL,
                                                          sizeof(want), &want);
                if (err != noErr) {
                    LOG_ERR("setHardwareRate: device %u refused %.0f Hz (err %d)",
                            devID, rate, (int)err);
                    return;
                }
                LOG("setHardwareRate: asked device %u to move %.0f Hz -> %.0f Hz",
                    devID, gHwNominalRate, rate);
                /* Deliberately not touching gHwNominalRate here. The listener
                   rebuilds the AudioUnit and re-reads the device, so the rate we
                   publish is the one the hardware actually reached, not the one
                   we asked for. */
            });

        } else if (strcmp(cmd, "requestAudioShmem") == 0) {
            /* ASP is asking for the shared audio ring buffer.
               We allocate it (once), send it back, and start the HAL AudioUnit. */
            xpc_retain(peer);
            dispatch_async(gQueue, ^{
                setup_audio_shmem(peer);
                xpc_release(peer);
            });
        }
    });
    xpc_connection_resume(peer);
}

/* Hard ceiling on /tmp/MaestroVolumeProxy.log, enforced by the proxy itself.
 *
 * launchd points both StandardOutPath and StandardErrorPath at one file and
 * never rotates it, and this daemon runs from boot to shutdown with KeepAlive,
 * so the file only ever grows. It reached 437 MB on the development machine
 * (2026-09-12) at roughly 1 MB/min. Nobody is going to notice that, which is
 * exactly why it has to bound itself rather than rely on being tailed.
 *
 * Truncation rather than rotation because launchd owns the descriptor: it opened
 * this path once at spawn and will not reopen it, so renaming the file would
 * leave every subsequent line going to an unlinked inode and the visible log
 * permanently empty. ftruncate keeps writing to the same descriptor. The lseek
 * afterwards is belt-and-braces for the case where launchd did not pass
 * O_APPEND -- with O_APPEND each write already seeks to the (now zero) end, and
 * without it the offset would stay high and leave a multi-hundred-MB sparse
 * hole that looks exactly like the problem being fixed.
 *
 * Runs on gQueue, never on the render thread: it stats a file.
 */
#define LOG_SIZE_CAP_BYTES   (64ull * 1024ull * 1024ull)
#define LOG_SIZE_CHECK_SECS  60ull

static dispatch_source_t sLogCapTimer;
static bool sLogCapDisabled;

static off_t gHelperLogStart = -1;

static bool truncate_helper_log(int output, const char *path)
{
    // launchd opened stderr write-only. Reopen the same regular file for a
    // bounded read of our startup lines before truncating the original fd.
    enum { PrefixLimit = 128 * 1024 };
    char *prefix = NULL;
    size_t keep = 0;
    int input = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    struct stat in, out;
    const char *reason = NULL;
    bool verified = false;
    if (input < 0) {
        reason = "expected log path could not be opened without following symlinks";
    } else if (fstat(input, &in) != 0 || !S_ISREG(in.st_mode)) {
        reason = "expected log path is not a regular file";
    } else if (fstat(output, &out) != 0 || !S_ISREG(out.st_mode)) {
        reason = "stderr is not a regular file";
    } else if (in.st_dev != out.st_dev || in.st_ino != out.st_ino) {
        reason = "stderr is a different file from the expected log";
    } else {
        verified = true;
    }
    if (verified && gHelperLogStart >= 0 && (prefix = malloc(PrefixLimit))) {
        ssize_t n = pread(input, prefix, PrefixLimit, gHelperLogStart);
        unsigned lines = 0;
        for (ssize_t i = 0; i < n; ++i) {
            if (prefix[i] == '\n') {
                keep = (size_t)i + 1;
                if (++lines == 100) break;
            }
        }
    }
    if (input >= 0) close(input);
    if (!verified) {
        LOG_KEEP("helper log cap disabled: %s", reason ?: "log identity could not be verified");
        free(prefix);
        return false;
    }
    bool ok = ftruncate(output, 0) == 0 && lseek(output, 0, SEEK_SET) >= 0;
    if (ok) {
        gHelperLogStart = keep ? 0 : -1;
        for (size_t written = 0; written < keep;) {
            ssize_t n = write(output, prefix + written, keep - written);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { ok = false; break; }
            written += (size_t)n;
        }
    }
    free(prefix);
    return ok;
}

static void start_log_cap_timer(void) {
    sLogCapTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    if (!sLogCapTimer) {
        LOG_ERR("Could not create the log size timer — the log will grow unbounded");
        return;
    }
    dispatch_source_set_timer(sLogCapTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LOG_SIZE_CHECK_SECS * NSEC_PER_SEC)),
                              LOG_SIZE_CHECK_SECS * NSEC_PER_SEC,
                              10ull * NSEC_PER_SEC);
    dispatch_source_set_event_handler(sLogCapTimer, ^{
        if (sLogCapDisabled) return;
        struct stat st;
        if (fstat(fileno(stderr), &st) != 0) return;
        if (!S_ISREG(st.st_mode)) return;          /* piped or to a tty: not ours to trim */
        if ((unsigned long long)st.st_size < LOG_SIZE_CAP_BYTES) return;
        fflush(stderr);
        if (!truncate_helper_log(fileno(stderr), "/tmp/MaestroVolumeProxy.log")) {
            sLogCapDisabled = true;
            LOG_ERR("Log hit %llu MB but could not be truncated: %s",
                    (unsigned long long)(st.st_size / (1024 * 1024)), strerror(errno));
            return;
        }
        /* Mark the gap between the startup excerpt and subsequent events. */
        LOG("Log reached %llu MB and was truncated (cap %llu MB) — intervening history omitted",
            (unsigned long long)(st.st_size / (1024 * 1024)),
            (unsigned long long)(LOG_SIZE_CAP_BYTES / (1024 * 1024)));
    });
    dispatch_resume(sLogCapTimer);
}

/* ── Sleep, shutdown and restart (A3 / J7) ───────────────────────────────
   As the original's root daemon did (og main.cpp:161-182;
   SymphonyIOUSBAudioDeviceController.cpp:219-301): before the Mac sleeps,
   shuts down or restarts, the unit is locked (PreferenceLoadLock = 1, which
   mutes it) so it makes no noise as USB goes away; when the Mac has woken, it
   is unlocked. A re-enumeration at wake also unlocks (init_usb_hardware). No
   lock on SIGTERM: an update restarts this helper and must leave audio on. */
typedef enum { POWER_NONE, POWER_LOCK, POWER_UNLOCK } PowerAction;

static PowerAction power_action(natural_t message)
{
    switch (message) {
    case kIOMessageSystemWillSleep:
    case kIOMessageSystemWillPowerOff:
    case kIOMessageSystemWillRestart:
        return POWER_LOCK;
    case kIOMessageSystemHasPoweredOn:
        return POWER_UNLOCK;
    default:
        return POWER_NONE;
    }
}

static io_connect_t gPowerRoot = MACH_PORT_NULL;
/* True from the moment a lock is attempted until an unlock succeeds. A lock
   that reached the unit but returned an error (USB going down) still counts,
   so the unlock at wake is always tried. */
/* Bumped by every lock or unlock request, so a pending unlock retry from an
   earlier wake never unlocks a later sleep's lock. */

/* Whether the unit may still be locked after a lock (lock true) or unlock
   attempt that returned err. */
static bool power_lock_held_after(bool lock, int err)
{
    return lock || err != 0;
}

static void set_power_lock(bool lock)
{
    /* Only when the power lock really takes the unit over. With no handle
       nothing is locked here, and the owed unlock is still sent after wake. */
    if (lock) stop_replay("sleep");
    if (lock && gUSBDev) clear_owed_unlock("power lock took over", false);
    gPowerLockGeneration++;
    gPowerLockRequested = true;  /* recovery during this transfer must not arm a restore hold */
    if (!gUSBDev) {
        gPowerLockRequested = lock;
        gLockedForPower = false;
        return;
    }
    uint8_t value = lock ? 1 : 0;
    int err = -1;
    for (int attempt = 0; attempt < 3 && err != 0; attempt++) {
        err = usb_vendor_write(VCMD_PREF_LOAD_LOCK, 0, &value, 1);
        if (err && !lock) usleep(200 * 1000);
        if (lock) break;   /* going to sleep: one try, never delay the Mac */
    }
    gLockedForPower = power_lock_held_after(lock, err);
    gPowerLockRequested = lock;
    LOG("Power: PreferenceLoadLock(%s) %s", lock ? "true" : "false", err ? "FAILED" : "OK");
    if (!lock && err) power_unlock_retry(gPowerLockGeneration);
}

/* An unlock that failed is tried again every five seconds until it succeeds,
   the unit goes away, or the Mac locks it again for another sleep. */
static void power_unlock_retry(unsigned generation)
{
    if (!gQueue) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), gQueue, ^{
        if (generation != gPowerLockGeneration || !gLockedForPower) return;
        LOG("Power: retrying the unlock after wake");
        set_power_lock(false);
    });
}

static void power_callback(void *refcon, io_service_t service, natural_t message, void *argument)
{
    (void)refcon; (void)service;
    const PowerAction action = power_action(message);
    if (action == POWER_LOCK) {
        if (pair_active() && (gControl.worker || gSecond.worker)) {
            gPairSleeping = true;
            retire_controls(true, true);
        }
        flush_volume_state();
        set_power_lock(true);
    }
    /* A shutdown or restart that does not happen (cancelled after this
       message) must not leave the unit muted: unlock if the Mac is still up
       a minute later. */
    if (message == kIOMessageSystemWillPowerOff || message == kIOMessageSystemWillRestart) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), gQueue, ^{
            if (gLockedForPower) { LOG("Power: still running a minute after shutdown/restart was announced; unlocking"); set_power_lock(false); }
            else gPowerLockRequested = false;
            if (gPairSleeping) {
                gPairSleeping = false;
                init_usb_hardware();
            }
        });
    }
    else if (action == POWER_UNLOCK) {
        if (gLockedForPower) set_power_lock(false);
        else gPowerLockRequested = false;
        if (gPairSleeping) {
            gPairSleeping = false;
            init_usb_hardware();
        }
    }
    if (message == kIOMessageCanSystemSleep || message == kIOMessageSystemWillSleep)
        IOAllowPowerChange(gPowerRoot, (long)argument);
}

static void register_power_notifications(void)
{
    static IONotificationPortRef port = NULL;
    io_object_t notifier = 0;
    gPowerRoot = IORegisterForSystemPower(NULL, &port, power_callback, &notifier);
    if (gPowerRoot == MACH_PORT_NULL) { LOG_ERR("Power: IORegisterForSystemPower failed"); return; }
    IONotificationPortSetDispatchQueue(port, gQueue);
    LOG("Power: watching sleep, shutdown and restart");
}

static void log_helper_start(void)
{
    gHelperStartNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    gRegistryLineMinute = 0;
    pthread_mutex_lock(&gControlStatusLock);
    gControlUnitCount = 0;
    gControlChoice = (ControlOnlyUnit){0};
    gControlChoiceGeneration = 0;
    gControl.registryID = 0;
    pthread_mutex_unlock(&gControlStatusLock);
    struct stat st;
    gHelperLogStart = fstat(fileno(stderr), &st) == 0 && S_ISREG(st.st_mode) ? st.st_size : -1;
    time_t now = time(NULL);
    struct tm local;
    localtime_r(&now, &local);
    char stamp[48];
    strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M:%S %z", &local);
    LOG_KEEP("MaestroVolumeProxy starting (pid %d, helper version %u) at %s", getpid(), MAESTRO_HELPER_VERSION, stamp);
}

/* The first look at USB after start, on gQueue: say what macOS has
   enumerated, then run the usual discovery. */
static void first_usb_pass(void)
{
    log_apogee_usb_registry(false);
    init_usb_hardware();
}

int main(void) {
    sLog  = os_log_create("com.danielraffel.Maestro.volumeproxy", "main");
    shadow_reset();   /* nothing is known about the unit yet */
    sVerbose = (getenv("MAESTRO_PROXY_DEBUG") != NULL) ? 1 : 0;
    sTrace   = (getenv("MAESTRO_PROXY_TRACE") != NULL) ? 1 : 0;
    gQueue = dispatch_queue_create("com.danielraffel.Maestro.volumeproxy.daemon",
                                   DISPATCH_QUEUE_SERIAL);

    log_helper_start();

    do {
        arc4random_buf(&gHelperInstance, sizeof gHelperInstance);
    } while (!gHelperInstance);

    /* Load persisted volume/mute state from previous run (survives proxy restarts) */
    load_volume_state();
    load_digital_state();
    dispatch_sync(protected_file_queue(), ^{ load_saved_plans(); });
    gFollowHelperStartNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (gFollowFrontPanel) start_follow_front_panel_timer();

    /* An update replaces this helper: see stop_helper. */
    signal(SIGTERM, SIG_IGN);
    dispatch_source_t termination = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, gQueue);
    dispatch_source_set_event_handler(termination, ^{ stop_helper("helper stopping"); });
    dispatch_resume(termination);

    /* Open USB device directly and configure FPGA routing.
       This bypasses the Apogee daemon which can't detect devices on macOS 26. */
    dispatch_async(gQueue, ^{ first_usb_pass(); });

    /* Also try daemon connection as fallback (may not work on macOS 26) */
    dispatch_async(gQueue, ^{ if (!control_reserved()) daemon_connect(&gDaemon); });

    /* Register CoreAudio device listener — handles USB plug/unplug/sleep/wake */
    dispatch_async(gQueue, ^{
        ensure_audio_ring();
        register_device_listener();
        start_reconcile_timer();
        start_render_monitor_timer();
        start_log_cap_timer();
    });

    xpc_connection_t listener = xpc_connection_create_mach_service(
        "com.danielraffel.Maestro.volumeproxy",
        NULL,
        XPC_CONNECTION_MACH_SERVICE_LISTENER);

    if (!listener) {
        LOG_ERR("Failed to create XPC listener — not running as LaunchDaemon?");
        return 1;
    }

    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) == XPC_TYPE_CONNECTION) {
            handle_peer((xpc_connection_t)peer);
        }
    });
    xpc_connection_resume(listener);

    register_power_notifications();

    LOG("Listening on com.danielraffel.Maestro.volumeproxy");
    dispatch_main();
    return 0;
}

#pragma once
#include <CommonCrypto/CommonDigest.h>

#define PROTECTED_MASK ((1u << 18) - 1)
#ifndef PROTECTED_UID
#define PROTECTED_UID 0
#endif
#define PROTECTED_FILE "protected-pairs"

/* Fixed little-endian disk format on macOS. No uninitialized padding. */
typedef struct __attribute__((packed)) {
    uint64_t identity;
    uint8_t cards[2];
    uint32_t mask;
} ProtectedRow;
typedef struct __attribute__((packed)) {
    uint8_t version, count;
    ProtectedRow rows[16];
    uint8_t checksum[CC_SHA256_DIGEST_LENGTH];
} ProtectedFile;

#include "USBRestorePlan.h"

static int gConfigureCards[2];
static uint32_t gConfigurePairMask, gSilencedPairs;
/* One bit per output channel. Pair reporting is derived from this mask so a
   failed write on one side remains outstanding for the retry. */
static uint64_t gSilencedChannels;
static _Atomic unsigned gProtectedCloseCount;

static unsigned silenced_channel_bit(unsigned destination)
{
    if (destination >= 32 && destination < 64) return destination - 32;
    if (destination >= 224 && destination < 228) return 32 + destination - 224;
    return UINT_MAX;
}

static void refresh_silenced_pairs(void)
{
    gSilencedPairs = 0;
    for (unsigned pair = 0; pair < 18; ++pair) {
        const unsigned left = pair < 16 ? pair * 2 : 32 + (pair - 16) * 2;
        if ((gSilencedChannels & (1ull << left)) || (gSilencedChannels & (1ull << (left + 1))))
            gSilencedPairs |= 1u << pair;
    }
}
static uint64_t gEmptyCardConfirmAt;


static dispatch_queue_t protected_file_queue(void)
{
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("maestro.protected-pairs", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static bool same_pair_key(ProtectedRow a, ProtectedRow b)
{
    return a.identity == b.identity && !memcmp(a.cards, b.cards, sizeof a.cards);
}

/* DeviceDescriptor.IOCardType: physical output pairs contributed by each
   fitted card. Empty and 8MicPre slots have no outputs of their own. */
static bool fitted_pair_mask(ProtectedRow row)
{
    static const unsigned pairs[] = {
#include "USBCardOutputPairs.inc"
    };
    uint32_t allowed = 3u << 16;
    for (unsigned slot = 0; slot < 2; ++slot) {
        if (row.cards[slot] >= sizeof pairs / sizeof *pairs) return false;
        allowed |= ((1u << pairs[row.cards[slot]]) - 1) << (8 * slot);
    }
    return !(row.mask & ~allowed);
}

static ssize_t read_pair_bytes(int fd, void *bytes, size_t length)
{
    ssize_t n;
    do { n = read(fd, bytes, length); } while (n < 0 && errno == EINTR);
    return n;
}

static bool valid_pair_file(ProtectedFile file)
{
    const ProtectedRow zero = {0};
    if (file.version != 1 || file.count > 16) return false;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(&file, offsetof(ProtectedFile, checksum), digest);
    if (memcmp(digest, file.checksum, sizeof digest)) return false;
    for (unsigned i = 0; i < 16; ++i) {
        ProtectedRow row = file.rows[i];
        if (i >= file.count) {
            if (memcmp(&row, &zero, sizeof row)) return false;
            continue;
        }
        if (!row.identity || !row.mask || !fitted_pair_mask(row)) return false;
        for (unsigned j = 0; j < i; ++j)
            if (same_pair_key(row, file.rows[j])) return false;
    }
    return true;
}

static int open_protected_inode(bool *readError, struct stat *st)
{
    int dir = open_volume_state_directory();
    if (dir < 0) {
        if (readError) *readError = errno != ENOENT;
        return -1;
    }
    int fd = openat(dir, PROTECTED_FILE, O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_RDONLY);
    bool missing = fd < 0 && errno == ENOENT;
    bool symlink = fd < 0 && errno == ELOOP;
    close(dir);
    if (fd < 0) {
        /* A symlink is hostile metadata, equivalent to no rows. */
        if (readError) *readError = !missing && !symlink;
        return -1;
    }
    if (fstat(fd, st) || !S_ISREG(st->st_mode) || st->st_uid != PROTECTED_UID ||
        st->st_nlink != 1 || (st->st_mode & 07777) != 0600) {
        if (close(fd) == 0) gProtectedCloseCount++;
        if (readError) *readError = false;
        return -1;
    }
    return fd;
}

/* Configure discards an invalid image. A valid-file read error is preserved
   by writers so a transient I/O failure cannot erase the last good rows. */
static ProtectedFile load_protected_pairs_fd(bool *readError, int *retainedFD)
{
    ProtectedFile empty = {0}, file;
    if (retainedFD) *retainedFD = -1;
    if (readError) *readError = true;
    struct stat st;
    int fd = open_protected_inode(readError, &st);
    if (fd < 0) return empty;
    bool correctSize = st.st_size == sizeof file;
    ssize_t n = correctSize ? read_pair_bytes(fd, &file, sizeof file) : 0;
    uint8_t extra;
    ssize_t tail = n == sizeof file ? read_pair_bytes(fd, &extra, 1) : 0;
    bool readFailed = n < 0 || tail < 0;
    bool valid = !readFailed && correctSize && n == sizeof file && tail == 0 && valid_pair_file(file);
    if (valid && retainedFD) {
        *retainedFD = fd;
    } else {
        if (close(fd) != 0) return empty;
        gProtectedCloseCount++;
    }
    if (readError) *readError = readFailed;
    if (!valid) return empty;
    return file;
}

static ProtectedFile load_protected_pairs(bool *readError)
{
    return load_protected_pairs_fd(readError, NULL);
}

static uint32_t protected_mask(const ProtectedFile *file, uint64_t identity, const int cards[2])
{
    for (unsigned i = 0; i < file->count; ++i) {
        ProtectedRow row = file->rows[i];
        if (row.identity == identity && row.cards[0] == cards[0] && row.cards[1] == cards[1])
            return row.mask;
    }
    return 0;
}

typedef struct { PlanImage image; size_t length; PlanSummary summary; } CachedPlan;
/* Startup finishes before opening USB. Subsequent transactions start on
   gQueue and synchronously commit on the serial file queue. No file job
   waits for gQueue. A configure sees one committed image throughout. */
static CachedPlan gPlans[PLAN_SLOTS], gNextPlans[PLAN_SLOTS];
static uint64_t gAppliedConfigure;
static uint8_t gAppliedDigest[CC_SHA256_DIGEST_LENGTH];
static uint32_t gOpenProtectedMask;
static bool gPlanCacheComplete;

static CachedPlan *cached_plan(ProtectedRow row)
{
    for (unsigned i = 0; i < PLAN_SLOTS; ++i)
        if (gPlans[i].length && same_pair_key(gPlans[i].image.row,row)) return &gPlans[i];
    return NULL;
}

static bool remove_slot(int fd, unsigned i)
{
    char name[64];
    plan_attribute(i,name);
    return !fremovexattr(fd,name,0) || errno == ENOATTR || !fsetxattr(fd,name,"",0,0,0);
}

static void load_saved_plans(void)
{
    memset(gPlans, 0, sizeof gPlans);
    int fd;
    bool readError;
    ProtectedFile file = load_protected_pairs_fd(&readError, &fd);
    gPlanCacheComplete = !readError;
    if (fd < 0) {
        struct stat st;
        fd = open_protected_inode(NULL,&st);
        if (fd < 0) return;
        // No readable index to bind these attributes to a mask.
        for (unsigned i = 0; i < PLAN_SLOTS; ++i) if (!remove_slot(fd,i)) gPlanCacheComplete = false;
        if (fsync(fd)) gPlanCacheComplete = false;
        close(fd);
        return;
    }
    for (unsigned i = 0; i < PLAN_SLOTS; ++i) {
        CachedPlan *slot = &gPlans[i];
        ssize_t n = read_slot_plan(fd,i,&slot->image,&slot->summary);

        ProtectedRow row = slot->image.row;
        int cards[] = {row.cards[0],row.cards[1]};
        if (n > 0 && row.identity && fitted_pair_mask(row) &&
            protected_mask(&file,row.identity,cards) == row.mask) slot->length = n;
        else if (n) {
            gPlanCacheComplete = false;
            if (!remove_slot(fd,i) || fsync(fd)) LOG_ERR("Could not remove unreadable restore plan slot %u",i);
        }
    }
    close(fd);
}

static int copy_plans(int oldFD, int fd, const ProtectedFile *rows, ProtectedRow replaced,
                      const CachedPlan *plan)
{
    unsigned dest = 0;
    memset(gNextPlans,0,sizeof gNextPlans);
    for (unsigned j = 0; oldFD >= 0 && j < PLAN_SLOTS; ++j) {
        const CachedPlan *old = &gPlans[j];
        if (!old->length || same_pair_key(old->image.row, replaced)) continue;
        ProtectedRow row = old->image.row;
        int cards[] = {row.cards[0], row.cards[1]};
        if (protected_mask(rows, row.identity, cards) != row.mask) continue;
        if (plan && dest == PLAN_SLOTS - 1) continue;
        if (put_slot_plan(fd, dest, &old->image, old->length)) return -1;
        gNextPlans[dest++] = *old;
    }
    if (plan) {
        if (put_slot_plan(fd, dest, &plan->image, plan->length)) return -1;
        gNextPlans[dest] = *plan;
    }
    return 0;
}

typedef struct { uint64_t revision; uint32_t additionalMask; uint64_t directChannels; } PlanRowState;
static CFMutableDictionaryRef gPlanRows;
static unsigned gVolatileMaskCount;

/* gQueue owns revisions and volatile protection. A random initial revision
   also makes a delayed request from before a daemon restart stale. */
static PlanRowState *plan_row(ProtectedRow row)
{
    CFDataRef key = CFDataCreate(NULL,(const UInt8 *)&row,offsetof(ProtectedRow,mask));
    if (!gPlanRows) gPlanRows = CFDictionaryCreateMutable(NULL,0,&kCFTypeDictionaryKeyCallBacks,
                                                           &kCFTypeDictionaryValueCallBacks);
    CFMutableDataRef value = (CFMutableDataRef)CFDictionaryGetValue(gPlanRows,key);
    if (!value) {
        PlanRowState initial = {0};
        do { arc4random_buf(&initial.revision,sizeof initial.revision); } while (!initial.revision);
        value = CFDataCreateMutable(NULL,sizeof initial);
        CFDataAppendBytes(value,(const UInt8 *)&initial,sizeof initial);
        CFDictionarySetValue(gPlanRows,key,value);
        CFRelease(value);
    }
    CFRelease(key);
    return (PlanRowState *)CFDataGetMutableBytePtr(value);
}

/* Read, merge and commit the mask on one inode. Only the caller's
   positively observed or explicitly revision-checked channels can retire. */
static int save_protected_pairs(ProtectedRow row, bool attached, bool intersect, uint32_t remove,
                                const CachedPlan *plan, uint32_t *effective)
{
    if (geteuid() != PROTECTED_UID) return -1;
    bool readError;
    int oldFD;
    ProtectedFile file = load_protected_pairs_fd(&readError, &oldFD);
    int status = -1;
    if (readError) goto done;
    unsigned i = 0;
    while (i < file.count && !same_pair_key(row,file.rows[i])) ++i;
    bool exists = i < file.count;
    uint32_t previous = exists ? file.rows[i].mask : 0;
    if (intersect) row.mask &= previous;
    else row.mask = (row.mask | previous) & ~remove;
    if ((!attached || intersect) && (!exists || row.mask == previous || (row.mask & ~previous))) goto done;
    bool refused = plan && plan->image.row.mask != row.mask;
    if (refused) plan = NULL;
    if (!exists && !row.mask && !plan && !cached_plan(row) && gPlanCacheComplete) {
        *effective = 0;
        status = 0;
        goto done;
    }
    ProtectedRow evicted = {0};
    /* The on-disk index is the row's sequence number (0 = least recently
       written). Renumber on write so it never wraps or changes file format. */
    if (exists || (row.mask && file.count == 16)) {
        if (!exists) { i = 0; evicted = file.rows[0]; }
        --file.count;
        memmove(file.rows + i, file.rows + i + 1, (file.count - i) * sizeof row);
        file.rows[file.count] = (ProtectedRow){0};
    }
    if (row.mask) file.rows[file.count++] = row;
    file.version = 1;
    CC_SHA256(&file, offsetof(ProtectedFile, checksum), file.checksum);
    bool ok = replace_state_file(PROTECTED_FILE, (const char *)&file, sizeof file, ^int(int fd) {
        return copy_plans(oldFD, fd, &file, row, plan);
    });
    if (ok) {
        if (evicted.identity) ++plan_row(evicted)->revision;
        for (unsigned j = 0; j < PLAN_SLOTS; ++j) {
            if (!gPlans[j].length || same_pair_key(gPlans[j].image.row,row)) continue;
            bool retained = false;
            for (unsigned k = 0; k < PLAN_SLOTS; ++k)
                if (gNextPlans[k].length && same_pair_key(gPlans[j].image.row,gNextPlans[k].image.row)) retained = true;
            if (!retained) ++plan_row(gPlans[j].image.row)->revision;
        }
        memcpy(gPlans,gNextPlans,sizeof gPlans);
        gPlanCacheComplete = true;
        *effective = row.mask;
        status = refused ? -3 : 0;
    }
done:
    if (oldFD >= 0) close(oldFD);
    return status;
}

static void set_additional_mask(PlanRowState *state, uint32_t mask)
{
    if (state->additionalMask && !mask) --gVolatileMaskCount;
    if (!state->additionalMask && mask) ++gVolatileMaskCount;
    state->additionalMask = mask;
}

static ProtectedRow open_plan_key(void)
{
    return (ProtectedRow){gUnitIdentity,{gConfigureCards[0],gConfigureCards[1]},0};
}

/* Zero identity selects every row. Bump pending publishers even when no
   plan has reached disk yet. A failed durable removal forces a full sweep
   on the next discard, including slots missing from the startup cache. */
static void advance_revision(const void *key, const void *value, void *context)
{
    uint64_t identity = *(uint64_t *)context, candidate;
    memcpy(&candidate,CFDataGetBytePtr((CFDataRef)key),sizeof candidate);
    if (!identity || candidate == identity)
        ++((PlanRowState *)CFDataGetMutableBytePtr((CFMutableDataRef)value))->revision;
}

static void stop_replay(const char *reason);
static bool discard_plans(uint64_t identity, const char *reason, bool clearApplied)
{
    if (!gPlanCacheComplete) identity = 0;
    if (gPlanRows) CFDictionaryApplyFunction(gPlanRows,advance_revision,&identity);
    if (!identity || identity == gUnitIdentity) {
        stop_replay(reason);
        if (clearApplied) gAppliedConfigure = 0;
    }
    unsigned slots = gPlanCacheComplete ? 0 : (1u << PLAN_SLOTS)-1;
    for (unsigned i = 0; i < PLAN_SLOTS; ++i) {
        if (gPlans[i].length && (!identity || gPlans[i].image.row.identity == identity)) {
            slots |= 1u << i;
            gPlans[i].length = 0;
        }
    }
    if (!slots) return true;
    __block bool ok = true;
    dispatch_sync(protected_file_queue(), ^{
        bool failed = false;
        struct stat st;
        int fd = open_protected_inode(&failed,&st);
        if (fd < 0) { ok = !failed; return; }
        for (unsigned i = 0; i < PLAN_SLOTS; ++i)
            if ((slots & (1u << i)) && !remove_slot(fd,i)) ok = false;
        if (fsync(fd)) ok = false;
        if (close(fd)) ok = false;
    });
    gPlanCacheComplete = ok;
    LOG("Restore plan discarded: %s%s",reason,ok ? "" : " (disk removal failed)");
    return ok;
}

static bool identified_row(ProtectedRow row)
{
    return row.identity && row.cards[0] <= 7 && row.cards[1] <= 7 && !gEmptyCardConfirmAt;
}

static bool discard_for_write(uint8_t cmd)
{
    return !(cmd == VCMD_SPEAKER_VOL || cmd == VCMD_SPEAKER_MUTE ||
             cmd == VCMD_HEADPHONE_VOL || cmd == VCMD_HEADPHONE_MUTE || cmd == VCMD_PREF_LOAD_LOCK);
}

/* Grow before submission. Only a full successful direct-source OUT counts as
   evidence to retire one side. A mixer submission resets both observations. */
static bool observe_routes(ProtectedRow row, const uint8_t *data, size_t len, bool completed)
{
    if (!data) return true;
    if (!identified_row(row)) return true; // Forward normally on this handle; no row can be updated.
    uint32_t mask = gOpenProtectedMask;
    PlanRowState *state = plan_row(row);
    for (size_t i = 0; i+1 < len; i += 2) {
        int ch = plan_output_channel(data[i]);
        if (ch < 0) continue;
        uint32_t bit = 1u << (ch/2);
        uint64_t both = 3ull << (ch & ~1);
        unsigned source = data[i+1];
        // XLink, I/O boards, P2P and the four auxiliary sources are direct.
        // Silence (0xEC), clear (0xFF) and reserved addresses provide no evidence.
        bool direct = source < 64 || (source >= 192 && source < 224) || (source >= 232 && source < 236);
        if (mixer_source(source)) {
            state->directChannels &= ~both;
            row.mask = bit;
            if (fitted_pair_mask(row)) mask |= bit;
        } else if (completed && direct && (mask & bit)) {
            state->directChannels |= 1ull << ch;
            if ((state->directChannels & both) == both) mask &= ~bit;
        }
    }
    if (mask == gOpenProtectedMask) return true;
    row.mask = mask;
    __block uint32_t effective;
    uint32_t remove = gOpenProtectedMask & ~mask;
    __block bool ok;
    dispatch_sync(protected_file_queue(), ^{
        ok = save_protected_pairs(row,true,false,remove,NULL,&effective) == 0;
    });
    if (ok) gOpenProtectedMask = effective;
    else if (!completed) gOpenProtectedMask |= mask;
    set_additional_mask(state,ok ? 0 : gOpenProtectedMask);
    return ok || completed;
}

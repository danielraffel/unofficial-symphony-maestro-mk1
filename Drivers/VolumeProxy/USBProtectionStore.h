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

static int gConfigureCards[2];
static uint32_t gConfigurePairMask, gSilencedPairs;
/* One bit per output channel. Pair reporting is derived from this mask so a
   failed write on one side remains outstanding for the retry. */
static uint64_t gSilencedChannels;
static unsigned gProtectedCloseCount;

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

/* Configure discards an invalid image. A valid-file read error is preserved
   by writers so a transient I/O failure cannot erase the last good rows. */
static ProtectedFile load_protected_pairs(bool *readError)
{
    ProtectedFile empty = {0}, file;
    if (readError) *readError = true;
    int dir = open_volume_state_directory();
    if (dir < 0) {
        if (readError) *readError = errno != ENOENT;
        return empty;
    }
    int fd = openat(dir, PROTECTED_FILE, O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_RDONLY);
    bool missing = fd < 0 && errno == ENOENT;
    bool symlink = fd < 0 && errno == ELOOP;
    close(dir);
    if (fd < 0) {
        /* A symlink is hostile metadata, equivalent to no rows. */
        if (readError) *readError = !missing && !symlink;
        return empty;
    }
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != PROTECTED_UID ||
        st.st_nlink != 1 || (st.st_mode & 07777) != 0600) {
        if (close(fd) == 0) gProtectedCloseCount++;
        if (readError) *readError = false;
        return empty;
    }
    bool correctSize = st.st_size == sizeof file;
    ssize_t n = correctSize ? read_pair_bytes(fd, &file, sizeof file) : 0;
    uint8_t extra;
    ssize_t tail = n == sizeof file ? read_pair_bytes(fd, &extra, 1) : 0;
    bool readFailed = n < 0 || tail < 0;
    int closeError = close(fd);
    if (closeError == 0) gProtectedCloseCount++;
    if (readFailed || closeError) return empty;
    if (readError) *readError = false;
    if (!correctSize || tail != 0 || file.version != 1 || file.count > 16) return empty;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(&file, offsetof(ProtectedFile, checksum), digest);
    if (memcmp(digest, file.checksum, sizeof digest)) return empty;
    for (unsigned i = 0; i < 16; ++i) {
        ProtectedRow row = file.rows[i];
        if (i >= file.count) {
            if (memcmp(&row, &empty.rows[i], sizeof row)) return empty;
            continue;
        }
        if (!row.identity || !row.mask || !fitted_pair_mask(row)) return empty;
        for (unsigned j = 0; j < i; ++j)
            if (same_pair_key(row, file.rows[j])) return empty;
    }
    return file;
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

/* Only the serial file queue writes. Configure can read the old or new
   file without waiting for a publication to finish syncing. */
static bool save_protected_pairs(ProtectedRow row, bool attached, bool intersect)
{
    if (geteuid() != PROTECTED_UID) return false;
    bool readError;
    ProtectedFile file = load_protected_pairs(&readError);
    if (readError) return false;
    unsigned i = 0;
    while (i < file.count && !same_pair_key(row, file.rows[i])) ++i;
    bool exists = i < file.count;
    if (intersect) {
        if (!exists) return false;
        row.mask &= file.rows[i].mask;
        attached = false;
    }
    if (!attached && (!exists || row.mask == file.rows[i].mask || (row.mask & ~file.rows[i].mask)))
        return false;
    if (!exists && !row.mask) return true;
    /* The on-disk index is the row's sequence number (0 = least recently
       written). Renumber on write so it never wraps or changes file format. */
    if (exists || file.count == 16) {
        if (!exists) i = 0;
        --file.count;
        memmove(file.rows + i, file.rows + i + 1, (file.count - i) * sizeof row);
        file.rows[file.count] = (ProtectedRow){0};
    }
    if (row.mask) file.rows[file.count++] = row;
    file.version = 1;
    CC_SHA256(&file, offsetof(ProtectedFile, checksum), file.checksum);
    return replace_state_file(PROTECTED_FILE, (const char *)&file, sizeof file);
}

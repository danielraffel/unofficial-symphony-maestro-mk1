#pragma once
#include <sys/xattr.h>

#define PLAN_RECORD_LIMIT 512
#define PLAN_BYTE_LIMIT (PLAN_RECORD_LIMIT * 10)
#define PLAN_SLOTS 16

/* All multibyte fields use the little-endian encoding of the existing row.
   Each optional attribute is part of the same inode as the v7 pair mask. */
typedef struct __attribute__((packed)) {
    uint8_t version;
    ProtectedRow row;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    uint8_t checksum[CC_SHA256_DIGEST_LENGTH];
    uint8_t bytes[PLAN_BYTE_LIMIT];
} PlanImage;

static int plan_output_channel(unsigned dst)
{
    if (dst >= 32 && dst < 64) return (int)dst - 32;
    if (dst >= 224 && dst < 228) return (int)dst - 224 + 32;
    return -1;
}

static unsigned boot_source(unsigned channel)
{
    return 192 + (channel < 32 ? channel % 16 : channel % 2);
}

static bool mixer_source(unsigned source)
{
    return source == 64 || source == 65 || source == 96 || source == 97;
}

static unsigned replay_gap_ms(uint8_t op)
{
    return op >= 0xb0 && op <= 0xb3 ? 5 : 25;
}

typedef struct { unsigned writes, estimateMs; uint64_t outputChannels; } PlanSummary;

/* Validate the wire addresses before indexing any local table. The same
   pass runs on receipt and on the bytes read back at helper startup. */
static bool valid_plan_records(const uint8_t *bytes, size_t size, ProtectedRow row, PlanSummary *summary)
{
    static const uint8_t analogIn[] = {0,0,8,8,16,0,16,2};
    static const uint8_t analogOut[] = {0,0,8,8,0,16,16,6};
    static const uint8_t inputs[] = {0,0,16,16,16,16,16,12};
    unsigned a = row.cards[0], b = row.cards[1];
    if (!size || size > PLAN_BYTE_LIMIT || a > 7 || b > 7 || a == 1 || b == 1 ||
        !(a || b)) return false;
    unsigned strips = inputs[a] + inputs[b], count = 0;
    bool audible = false;
    uint8_t coefficients[2][34] = {{0}};
    unsigned returns = 0;
    PlanSummary result = {0};
    uint64_t routed = 0;
    for (size_t at = 0; at < size;) {
        if (++count > PLAN_RECORD_LIMIT || size-at < 7) return false;
        const uint8_t *r = bytes + at, *data = r+6;
        unsigned op = r[0], value = r[1] | r[2]<<8, index = r[3] | r[4]<<8, len = r[5];
        if (len > size-at-6 || len == 0) return false;
        result.estimateMs += replay_gap_ms(op) + 3;
        if (op == 0x31) {
            if (value || index || (len != 2 && len != 4)) return false;
            unsigned dst = data[0], src = data[1];
            bool host = src >= 192 && src < 208;
            /* The app restores 0xEC. The distinct 0xFF clear command
               can leave a USB output holding its last sample. */
            bool silence = src == 236;
            bool mixer = mixer_source(src);
            if (len == 4) {
                if ((dst != 228 && dst != 230) || !host || src%2 ||
                    data[2] != dst+1 || data[3] != src+1 || audible) return false;
                returns |= 1u << ((dst-228)/2);
            } else if (dst >= 192 && dst < 208) {
                if (!silence && !(src >= 32 && src < 64 &&
                    (src-32)%16 < inputs[src < 48 ? a : b])) return false;
            } else {
                int channel = plan_output_channel(dst);
                if (channel < 0 || (dst < 64 && !(dst < 48 ? a : b))) return false;
                result.outputChannels |= 1ull << channel;
                bool protected = (row.mask >> (channel/2)) & 1u;
                if (routed & (1ull << channel)) return false;
                if (mixer && protected && src%2 == dst%2) {
                    audible = true;
                    routed |= 1ull << channel;
                } else if (protected || src != boot_source(channel)) return false;
            }
        } else if (op >= 0xb0 && op <= 0xb3) {
            if (len != 1 || audible || value < 1 || value > 2 ||
                (index >= strips && index != 32 && index != 33) ||
                (index == 33 && op != 0xb0) || (index == 32 && op == 0xb1)) return false;
            if (data[0] > (op == 0xb0 ? 54 : op == 0xb1 ? 128 : 1)) return false;
            coefficients[value-1][index] |= 1u << (op-0xb0);
        } else {
            if (len != (op == 0x20 ? 2 : 1)) return false;
            unsigned byte = data[0];
            switch (op) {
            case 0x20: case 0x21:
                if (audible || (value && value != 0x8000) ||
                    index >= (value ? analogIn[a]+analogIn[b] : analogOut[a]+analogOut[b]) ||
                    byte > (op == 0x20 ? 2 : 5)) return false;
                break;
            case 0x22:
                if (audible || value || index >= analogIn[a]+analogIn[b] || byte > 4) return false;
                break;
            case 0xe7: case 0xe8:
                if (audible || value || index > 2 || byte > 1) return false;
                break;
            case 0x10:
                if (value || index > 1 || byte > 15) return false;
                break;
            case 0x11: case 0x12:
                if (value || index || byte > (op == 0x11 ? 2 : 3)) return false;
                break;
            case 0x54: /* Two stored selectors. Only 0x31 connects the headphones. */
                if (value || index) return false;
                break;
            case 0x25: case 0xe9:
                if (audible || value || index) return false;
                if (op == 0x25 && byte != 0 && byte != 2 && byte != 6 &&
                    byte != 8 && byte != 9 && byte != 10) return false;
                if (op == 0xe9 && byte > 7) return false;
                break;
            default: return false;
            }
        }
        at += 6 + len;
    }
    for (unsigned m = 0; m < 2; ++m) {
        for (unsigned i = 0; i < strips; ++i)
            if (coefficients[m][i] != 15) return false;
        if (coefficients[m][32] != 13 || coefficients[m][33] != 1) return false;
    }
    for (unsigned pair = 0; pair < 18; ++pair)
        if ((row.mask & (1u << pair)) && ((routed >> (2*pair)) & 3) != 3) return false;
    result.writes = count;
    if (summary) *summary = result;
    return returns == 3;
}

static size_t plan_header_size(void) { return offsetof(PlanImage, bytes); }

static bool valid_plan_image(PlanImage *image, size_t length, PlanSummary *summary)
{
    if (length <= plan_header_size() || length > sizeof *image || image->version != 1 ||
        !valid_plan_records(image->bytes, length - plan_header_size(), image->row, summary)) return false;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(image->bytes, (CC_LONG)(length - plan_header_size()), digest);
    if (memcmp(image->digest, digest, sizeof digest)) return false;
    CC_SHA256(image, offsetof(PlanImage, checksum), digest);
    return !memcmp(image->checksum, digest, sizeof digest);
}

static void plan_attribute(unsigned i, char name[64])
{
    snprintf(name, 64, "com.danielraffel.maestro.restore.%u", i);
}

/* fgetxattr never allocates a buffer based on file contents. A malformed,
   short or oversize image is absent. The mask has its own v7 checksum. */
static ssize_t read_slot_plan(int fd, unsigned i, PlanImage *image, PlanSummary *summary)
{
    char name[64];
    plan_attribute(i, name);
    ssize_t len = fgetxattr(fd, name, image, sizeof *image, 0, 0);
    if (len < 0) return errno == ENOATTR || errno == ENOTSUP ? 0 : -1;
    if (!len) return 0;
    if (!valid_plan_image(image, (size_t)len, summary)) return -1;
    return len;
}

static int put_slot_plan(int fd, unsigned i, const PlanImage *image, size_t length)
{
    char name[64];
    plan_attribute(i, name);
    return fsetxattr(fd, name, image, length, 0, 0);
}

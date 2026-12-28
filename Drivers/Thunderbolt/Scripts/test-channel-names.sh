#!/bin/bash
# Host test for SymphonyChannelNames.h: the per-channel names the driver
# publishes to Core Audio. The table matches the app's CardLayout tests
# (ChannelNamingTests), which pin the same names to Apogee's daemon.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/../Source" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/test.cpp" <<'CPP'
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "SymphonyChannelNames.h"

static int failures = 0;

static void expectName(const SymphonyNamingState &s, bool in, unsigned board, unsigned ch,
                       const char *want, int line)
{
    char got[32];
    SymphonyBoardChannelName(s, in, board, ch, got, sizeof(got));
    if (strcmp(got, want) != 0) {
        fprintf(stderr, "line %d: board %u ch %u %s: got \"%s\", want \"%s\"\n",
                line, board, ch, in ? "in" : "out", got, want);
        failures++;
    }
}
#define NAME(s, in, b, c, want) expectName(s, in, b, c, want, __LINE__)

static SymphonyNamingState state(uint8_t t0, uint8_t t1, uint32_t rate = 0,
                                 bool spdif0 = false, bool spdif1 = false,
                                 uint8_t cx0 = 0, uint8_t cx1 = 0);
static SymphonyNamingState state(uint8_t t0, uint8_t t1, uint32_t rate,
                                 bool spdif0, bool spdif1, uint8_t cx0, uint8_t cx1)
{
    SymphonyNamingState s = {};
    s.boardType[0] = t0; s.boardType[1] = t1;
    s.boardKnown[0] = s.boardKnown[1] = true;   // both slots' types were read
    s.opticalIsSPDIF[0] = spdif0; s.opticalIsSPDIF[1] = spdif1;
    s.coaxReplace[0] = cx0; s.coaxReplace[1] = cx1;
    s.sampleRate = rate;
    return s;
}

// Host OUTPUT names, every channel: "-" where the driver publishes none.
static void dumpOutputs(const SymphonyNamingState &s)
{
    printf("layout %u %u %u %u %u %c %u\n", s.boardType[0], s.boardType[1], s.sampleRate,
           s.opticalIsSPDIF[0] ? 1u : 0u, s.opticalIsSPDIF[1] ? 1u : 0u,
           SymphonyPrefixLetter(s.prefix), s.boardKnown[0] ? 1u : 0u);
    for (unsigned n = 0; n < 32; n++) {
        char buf[32];
        if (!SymphonyHostOutputName(s, n, buf, sizeof(buf))) strcpy(buf, "-");
        printf("%u %s\n", n + 1, buf);
    }
}

static int expectOutputs(const SymphonyNamingState &s, unsigned first, unsigned last,
                         const char *kind, unsigned number, int line)
{
    // Mac outputs first..last (1-based) named "<kind> number", number counting
    // up; kind "A N.A." / "N.A." with number 0 for a run of N.A.
    int bad = 0;
    for (unsigned n = first; n <= last; n++) {
        char want[32], got[32];
        if (number) snprintf(want, sizeof(want), "%s %u", kind, number + (n - first));
        else snprintf(want, sizeof(want), "%s", kind);
        if (!SymphonyHostOutputName(s, n - 1, got, sizeof(got))) strcpy(got, "(none)");
        if (strcmp(got, want) != 0) {
            fprintf(stderr, "line %d: Mac output %u: got \"%s\", want \"%s\"\n", line, n, got, want);
            bad++;
        }
    }
    failures += bad;
    return bad;
}
#define OUTS(s, first, last, kind, number) expectOutputs(s, first, last, kind, number, __LINE__)

static SymphonyNamingState state(uint8_t t0, uint8_t t1, uint32_t rate,
                                 bool spdif0, bool spdif1, uint8_t cx0, uint8_t cx1);

// The layouts output-channel-names.txt pins for the app's cross-check
// (OutputChannelNameParityTests): slot types, rate, S/PDIF per slot, prefix,
// both slots read.
static void dumpOutputLayouts()
{
    struct L { uint8_t t0, t1; uint32_t rate; bool sp0, sp1; uint8_t prefix; bool known; } ls[] = {
        { kSIOOptionBoard_Optical,   kSIOOptionBoard_AnalogAD16, 48000,  true,  false, 'A', true },  // Daniel's rig
        { kSIOOptionBoard_Optical,   kSIOOptionBoard_AnalogAD16, 96000,  false, false, 'A', true },
        { kSIOOptionBoard_Optical,   kSIOOptionBoard_AnalogAD16, 192000, true,  false, 'A', true },
        { kSIOOptionBoard_AnalogAES, kSIOOptionBoard_AnalogAD16, 48000,  false, false, 'C', true },  // AES position
        { kSIOOptionBoard_Optical,   kSIOOptionBoard_Optical,    48000,  false, false, 'A', true },  // 8x8 + 8x8
        { kSIOOptionBoard_None,      kSIOOptionBoard_Optical,    44100,  false, false, 'A', true },  // empty slot 1
        { kSIOOptionBoard_TwoBySix,  kSIOOptionBoard_None,       96000,  false, false, 'A', true },
        { kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_MicPre8, 48000,  false, false, 'B', true },
        { kSIOOptionBoard_AnalogDA16, kSIOOptionBoard_AnalogAD16, 48000, true,  true,  'A', true },
        { kSIOOptionBoard_None,      kSIOOptionBoard_None,       48000,  false, false, 'A', false }, // unread
    };
    for (const auto &l : ls) {
        auto s = state(l.t0, l.t1, l.rate, l.sp0, l.sp1, 0, 0);
        s.prefix = l.prefix;
        s.boardKnown[0] = s.boardKnown[1] = l.known;
        dumpOutputs(s);
    }
}

// ── dext 150: the analog-first host channel order ──────────────────────────
// The slot values host-channel-order.txt covers: every type this code knows,
// a value it does not (9) and a slot whose type was never read ("u").
struct SlotCase { const char *token; uint8_t type; bool known; };
static const SlotCase kSlotCases[] = {
    { "0", kSIOOptionBoard_None, true },      { "1", kSIOOptionBoard_MicPre8, true },
    { "2", kSIOOptionBoard_AnalogAES, true }, { "3", kSIOOptionBoard_Optical, true },
    { "4", kSIOOptionBoard_AnalogAD16, true },{ "5", kSIOOptionBoard_AnalogDA16, true },
    { "6", kSIOOptionBoard_AnalogADDA16, true }, { "7", kSIOOptionBoard_TwoBySix, true },
    { "9", 9, true },                         { "u", kSIOOptionBoard_None, false },
};

// An independent walk of the same rule, as the app's USB default table
// (SymphonyIODefaultRouting.inputRoutes/outputRoutes) does it: analog of both
// boards, then digital of both, a running host counter, each board's own
// channel offset.
static unsigned referenceOrder(const uint8_t t[2], bool isInput, unsigned board[32], unsigned ch[32])
{
    unsigned n = 0, offset[2] = { 0, 0 };
    const SymphonyBoardLayout b[2] = { SymphonyBoardChannels(t[0], isInput), SymphonyBoardChannels(t[1], isInput) };
    const unsigned analog[2] = { b[0].analog, b[1].analog };
    const unsigned digital[2] = { (unsigned)(b[0].aes + b[0].optical), (unsigned)(b[1].aes + b[1].optical) };
    for (int pass = 0; pass < 2; pass++)
        for (unsigned x = 0; x < 2; x++)
            for (unsigned i = 0; i < (pass ? digital[x] : analog[x]); i++) {
                board[n] = x; ch[n] = offset[x]++; n++;
            }
    return n;
}

static void checkOrderTables()
{
    for (const auto &a : kSlotCases) for (const auto &b : kSlotCases) {
        const uint8_t t[2] = { a.type, b.type };
        const bool k[2] = { a.known, b.known };
        const bool applies = a.known && b.known && a.type <= 7 && b.type <= 7;
        assert(SymphonyAnalogFirstApplies(t, k) == applies);
        if (!applies) continue;
        for (int dir = 0; dir < 2; dir++) {
            unsigned rb[32], rc[32];
            const unsigned count = referenceOrder(t, dir == 0, rb, rc);
            assert(count <= 32);
            for (unsigned n = 0; n < 32; n++) {
                if (dir == 0) {
                    const uint8_t want = n < count ? (uint8_t)(32 + rb[n] * 16 + rc[n]) : kSymphonyRoutingSourceNone;
                    assert(SymphonyCaptureSource(t, k, n) == want);
                } else {
                    unsigned ob = 0, oc = 0;
                    assert(SymphonyHostOutputBoardChannel(t, k, n, &ob, &oc) == (n < count));
                    if (n < count) {
                        assert(ob == rb[n] && oc == rc[n]);
                        assert(SymphonyPlaybackSource(t, k, ob, oc) == n);   // board output <- XLink n
                    }
                }
            }
            if (dir == 1)   // every board output not in the order plays None
                for (unsigned x = 0; x < 2; x++) for (unsigned c = 0; c < 16; c++) {
                    bool used = false;
                    for (unsigned n = 0; n < count; n++) used |= rb[n] == x && rc[n] == c;
                    if (!used) assert(SymphonyPlaybackSource(t, k, x, c) == kSymphonyRoutingSourceNone);
                }
        }
    }
}

// host-channel-order.txt: for every slot 1 x slot 2 case, the capture table
// (source byte of host input 1-32), the playback table (source byte of board
// output byte 32-63: board 0 outputs 0-15, then board 1's), and the input and
// output names at 48 kHz, ADAT, no Coax Replaces, prefix "A" ("-": none).
static void dumpOrder()
{
    printf("# host-channel-order.txt: generated by Drivers/Thunderbolt/Scripts/test-channel-names.sh\n");
    printf("# from SymphonyChannelNames.h (dext 150, analog first). Slot tokens: SymphonyIOOptionBoardType,\n");
    printf("# 9 = a value the code does not know, u = type not read. Do not edit by hand.\n");
    for (const auto &a : kSlotCases) for (const auto &b : kSlotCases) {
        const uint8_t t[2] = { a.type, b.type };
        const bool k[2] = { a.known, b.known };
        printf("pair %s %s\n", a.token, b.token);
        printf("capture");
        for (unsigned n = 0; n < 32; n++) printf(" %u", SymphonyCaptureSource(t, k, n));
        printf("\nplayback");
        for (unsigned x = 0; x < 2; x++) for (unsigned c = 0; c < 16; c++) printf(" %u", SymphonyPlaybackSource(t, k, x, c));
        printf("\n");
        SymphonyNamingState s = {};
        s.boardType[0] = t[0]; s.boardType[1] = t[1];
        s.boardKnown[0] = k[0]; s.boardKnown[1] = k[1];
        s.sampleRate = 48000; s.prefix = 'A';
        char name[32];
        for (unsigned n = 0; n < 32; n++) {
            if (!SymphonyHostInputName(s, SymphonyCaptureSource(t, k, n), name, sizeof(name))) strcpy(name, "-");
            printf("in %u %s\n", n + 1, name);
        }
        for (unsigned n = 0; n < 32; n++) {
            if (!SymphonyHostOutputName(s, n, name, sizeof(name))) strcpy(name, "-");
            printf("out %u %s\n", n + 1, name);
        }
    }
}

// The owner's rule (2026-11-23): names must read naturally in the new order.
// For every pair of known cards, both directions, unit A's and unit B's
// prefix: at 48 kHz on ADAT with no Coax Replaces, each kind (Line, AES,
// ADAT) numbers 1, 2, 3 ... in host order with no gap, no name repeats, no
// board channel is "N.A.", and a bare "N.A." appears only after the last real
// channel. At the other states (SMUX, 176.4k+, S/PDIF, Coax Replaces) names
// may be "N.A." by design and numbers may jump; there they must still be
// unique, and every reversal and jump is printed ("odd names") for review,
// except the jumps Coax Replaces makes by renaming a pair (by design).
static int oddNameLines = 0;
static void checkNameSequence(const SymphonyNamingState &s, bool isInput, bool strict, bool reportGaps,
                              const char *label)
{
    const bool k[2] = { true, true };
    SymphonyBoardChannelRef order[32];
    const unsigned count = SymphonyHostChannelOrder(s.boardType, isInput, order);
    char names[32][32];
    for (unsigned n = 0; n < 32; n++) {
        bool ok = isInput ? SymphonyHostInputName(s, SymphonyCaptureSource(s.boardType, k, n), names[n], sizeof(names[n]))
                          : SymphonyHostOutputName(s, n, names[n], sizeof(names[n]));
        assert(ok);   // both slots read: every host channel has a name
    }
    const char prefix = SymphonyPrefixLetter(s.prefix);
    struct Kind { char kind[16]; unsigned last; } kinds[8] = {};
    unsigned nKinds = 0;
    char odd[256] = "";
    for (unsigned n = 0; n < 32; n++) {
        const char *name = names[n];
        const bool bare = !strcmp(name, kSymphonyChannelNotApplicable);
        if (n >= count) {   // no board channel behind it
            if (!bare) { fprintf(stderr, "%s %s %u: \"%s\" past the unit's channels\n", label, isInput ? "in" : "out", n + 1, name); failures++; }
            continue;
        }
        if (bare || name[0] != prefix || name[1] != ' ') {
            fprintf(stderr, "%s %s %u: \"%s\" is not a prefixed board channel\n", label, isInput ? "in" : "out", n + 1, name);
            failures++; continue;
        }
        const char *rest = name + 2;
        if (!strcmp(rest, kSymphonyChannelNotApplicable)) {
            if (strict) { fprintf(stderr, "%s %s %u: \"%s\" at 48 kHz ADAT\n", label, isInput ? "in" : "out", n + 1, name); failures++; }
            continue;
        }
        for (unsigned m = 0; m < n; m++)
            if (!strcmp(names[m], name)) {
                fprintf(stderr, "%s %s: \"%s\" on host channels %u and %u\n", label, isInput ? "in" : "out", name, m + 1, n + 1);
                failures++;
            }
        const char *space = strrchr(rest, ' ');
        assert(space);
        char kind[16];
        snprintf(kind, sizeof(kind), "%.*s", (int)(space - rest), rest);
        const unsigned number = (unsigned)atoi(space + 1);
        unsigned i = 0;
        while (i < nKinds && strcmp(kinds[i].kind, kind)) i++;
        if (i == nKinds) { snprintf(kinds[i].kind, sizeof(kinds[i].kind), "%s", kind); kinds[i].last = 0; nKinds++; }
        if (number != kinds[i].last + 1) {
            if (strict) {
                fprintf(stderr, "%s %s %u: \"%s\" after %s %u\n", label, isInput ? "in" : "out", n + 1, name, kind, kinds[i].last);
                failures++;
            } else if ((number <= kinds[i].last || reportGaps) && strlen(odd) < sizeof(odd) - 48) {
                snprintf(odd + strlen(odd), sizeof(odd) - strlen(odd), " %u:%s (%s)", n + 1, rest,
                         number <= kinds[i].last ? "out of order" : "gap");
            }
        }
        kinds[i].last = number;
    }
    if (odd[0]) {
        if (getenv("CHANNEL_NAMES_VERBOSE")) printf("odd names: %s %s:%s\n", label, isInput ? "in" : "out", odd);
        oddNameLines++;
    }
}

static void checkNamesReadNaturally()
{
    static const char *const typeName[8] = { "empty", "8MicPre", "8x8 AES", "8x8 OPT", "A16 IP", "A16 OP", "16x16", "2x6" };
    struct V { const char *what; uint32_t rate; bool spdif; uint8_t cx0, cx1; bool strict, gaps; } variants[] = {
        { "48k ADAT",        48000,  false, 0, 0, true,  true  },
        { "unknown rate",    0,      false, 0, 0, true,  true  },
        { "96k SMUX",        96000,  false, 0, 0, false, true  },
        { "192k",            192000, false, 0, 0, false, true  },
        { "48k S/PDIF",      48000,  true,  0, 0, false, true  },
        { "coax 5 / coax 1", 48000,  false, 5, 1, false, false },
    };
    for (const auto &v : variants)
        for (uint8_t t0 = 0; t0 <= 7; t0++) for (uint8_t t1 = 0; t1 <= 7; t1++)
            for (uint8_t prefix = 'A'; prefix <= 'B'; prefix++) {
                auto s = state(t0, t1, v.rate, v.spdif, v.spdif, v.cx0, v.cx1);
                s.prefix = prefix;
                char label[96];
                snprintf(label, sizeof(label), "%s %s + %s (%c)", v.what, typeName[t0], typeName[t1], prefix);
                checkNameSequence(s, true, v.strict, v.gaps, label);
                checkNameSequence(s, false, v.strict, v.gaps, label);
            }
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "--dump-outputs")) { dumpOutputLayouts(); return 0; }
    if (argc > 1 && !strcmp(argv[1], "--dump-order")) { dumpOrder(); return 0; }
    // 8x8 Optical: Line 1-8 then ADAT / SMUX / N.A. by rate.
    auto opt48 = state(kSIOOptionBoard_Optical, kSIOOptionBoard_None, 48000);
    NAME(opt48, true, 0, 0, "Line 1");
    NAME(opt48, true, 0, 8, "ADAT 1");
    NAME(opt48, false, 0, 15, "ADAT 8");
    auto opt96 = state(kSIOOptionBoard_Optical, kSIOOptionBoard_None, 96000);
    NAME(opt96, true, 0, 15, "SMUX 8");
    auto opt192 = state(kSIOOptionBoard_Optical, kSIOOptionBoard_None, 192000);
    NAME(opt192, true, 0, 8, "N.A.");
    NAME(opt192, true, 0, 7, "Line 8");
    // Unknown rate names as 44.1/48 kHz.
    NAME(state(kSIOOptionBoard_Optical, 0), true, 0, 8, "ADAT 1");

    // S/PDIF format.
    auto optSPDIF = state(kSIOOptionBoard_Optical, 0, 44100, true);
    NAME(optSPDIF, true, 0, 8, "SPDIF Opt 1");
    NAME(optSPDIF, true, 0, 9, "SPDIF Opt 2");
    NAME(optSPDIF, true, 0, 10, "N.A.");
    NAME(state(kSIOOptionBoard_Optical, 0, 176400, true), true, 0, 8, "N.A.");
    // A16 OP inputs: channels 1-2 and 9-10 of the 16.
    auto da16 = state(kSIOOptionBoard_AnalogDA16, 0, 48000, true);
    NAME(da16, true, 0, 0, "SPDIF Opt 1");
    NAME(da16, true, 0, 8, "SPDIF Opt 3");
    NAME(da16, true, 0, 9, "SPDIF Opt 4");
    NAME(da16, true, 0, 2, "N.A.");
    NAME(da16, false, 0, 0, "Line 1");
    // A16 IP outputs: only the first pair (outputs test against all 16).
    auto ad16 = state(kSIOOptionBoard_AnalogAD16, 0, 48000, true);
    NAME(ad16, false, 0, 1, "SPDIF Opt 2");
    NAME(ad16, false, 0, 8, "N.A.");
    NAME(ad16, true, 0, 15, "Line 16");

    // 2x6: one optical port, so four SMUX channels at 96k; AES at every rate.
    auto twoBySix96 = state(kSIOOptionBoard_TwoBySix, 0, 96000);
    NAME(twoBySix96, true, 0, 1, "Line 2");
    NAME(twoBySix96, true, 0, 2, "AES 1");
    NAME(twoBySix96, true, 0, 4, "SMUX 1");
    NAME(twoBySix96, true, 0, 7, "SMUX 4");
    NAME(twoBySix96, true, 0, 8, "N.A.");
    NAME(twoBySix96, false, 0, 6, "AES 1");
    NAME(state(kSIOOptionBoard_TwoBySix, 0, 192000), false, 0, 7, "AES 2");
    NAME(state(kSIOOptionBoard_TwoBySix, 0, 48000), true, 0, 12, "N.A.");   // past the 12 inputs

    // Slot 2 numbers on from slot 1, per kind.
    auto twoOpt = state(kSIOOptionBoard_Optical, kSIOOptionBoard_Optical, 48000);
    NAME(twoOpt, true, 1, 0, "Line 9");
    NAME(twoOpt, true, 1, 8, "ADAT 9");
    NAME(state(kSIOOptionBoard_Optical, kSIOOptionBoard_Optical, 48000, false, true),
         true, 1, 8, "SPDIF Opt 3");
    // Owner's unit: combo (AES position) + A16 IP.
    auto owner = state(kSIOOptionBoard_AnalogAES, kSIOOptionBoard_AnalogAD16, 48000);
    NAME(owner, true, 0, 8, "AES 1");
    NAME(owner, true, 1, 0, "Line 9");
    NAME(owner, false, 1, 0, "ADAT 1");     // AES board has no optical outputs
    NAME(owner, false, 0, 15, "AES 8");

    // Coax Replaces renames the replaced input pair, never an output.
    auto cxAES = state(kSIOOptionBoard_AnalogAES, kSIOOptionBoard_AnalogAD16, 48000, false, false, 5, 1);
    NAME(cxAES, true, 0, 8, "SPDIF Cx 1");
    NAME(cxAES, true, 0, 9, "SPDIF Cx 2");
    NAME(cxAES, true, 0, 10, "AES 3");
    NAME(cxAES, false, 0, 8, "AES 1");
    NAME(cxAES, true, 1, 0, "SPDIF Cx 3");
    NAME(cxAES, true, 1, 1, "SPDIF Cx 4");
    NAME(state(kSIOOptionBoard_TwoBySix, 0, 48000, false, false, 3), true, 0, 4, "SPDIF Cx 1");

    // Empty slot and 8MicPre have no channels.
    NAME(state(kSIOOptionBoard_Optical, kSIOOptionBoard_MicPre8), true, 1, 0, "N.A.");
    char buf[32];
    assert(!SymphonyBoardChannelName(state(0, 0), true, 0, 0, buf, sizeof(buf)));

    // Host inputs follow the capture route: P2P n <- source byte.
    assert(SymphonyHostInputName(owner, 32 + 8, buf, sizeof(buf)) && !strcmp(buf, "A AES 1"));
    assert(SymphonyHostInputName(owner, 48 + 3, buf, sizeof(buf)) && !strcmp(buf, "A Line 12"));
    assert(SymphonyHostInputName(owner, kSymphonyRoutingSourceNone, buf, sizeof(buf)) && !strcmp(buf, "N.A."));
    assert(!SymphonyHostInputName(owner, 64, buf, sizeof(buf)));   // a mixer bus: no name of its own

    // The original named an unrouted or empty channel "N.A."
    // (SymphonyCardStream.cpp:219-236): a slot read as empty is that.
    auto single = state(kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_None, 48000);
    assert(SymphonyHostInputName(single, 32 + 15, buf, sizeof(buf)) && !strcmp(buf, "A Line 16"));
    assert(SymphonyHostInputName(single, 48, buf, sizeof(buf)) && !strcmp(buf, "N.A."));
    // A slot whose type was never read (no Symphony answering: the unit is
    // off, or an older converter is on the cable) gets no name at all, so
    // Core Audio keeps its own instead of 32 channels called "N.A.".
    auto unread = state(0, 0, 48000);
    unread.boardKnown[0] = unread.boardKnown[1] = false;
    for (unsigned src = 32; src < 64; src++) {
        strcpy(buf, "stale");
        assert(!SymphonyHostInputName(unread, (uint8_t)src, buf, sizeof(buf)) && buf[0] == 0);
    }
    // One slot read, the other not: only the read one is named.
    auto half = state(kSIOOptionBoard_Optical, 0, 48000);
    half.boardKnown[1] = false;
    assert(SymphonyHostInputName(half, 32, buf, sizeof(buf)) && !strcmp(buf, "A Line 1"));
    assert(!SymphonyHostInputName(half, 48, buf, sizeof(buf)));

    // Peripheral prefix (0x37): every real board channel starts with the
    // unit's letter, "A N.A." included; no channel behind it is bare "N.A.".
    // The user's unit: 8x8 on optical with S/PDIF in slot 1, A16 IP in slot 2.
    auto user = state(kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16, 48000, true);
    assert(SymphonyHostInputName(user, 32 + 8, buf, sizeof(buf)) && !strcmp(buf, "A SPDIF Opt 1"));
    assert(SymphonyHostInputName(user, 32 + 10, buf, sizeof(buf)) && !strcmp(buf, "A N.A."));
    assert(SymphonyHostInputName(user, 48 + 15, buf, sizeof(buf)) && !strcmp(buf, "A Line 24"));
    assert(SymphonyHostInputName(user, kSymphonyRoutingSourceNone, buf, sizeof(buf)) && !strcmp(buf, "N.A."));
    user.prefix = 'C';
    assert(SymphonyHostInputName(user, 32, buf, sizeof(buf)) && !strcmp(buf, "C Line 1"));
    assert(SymphonyHostInputName(single, 48, buf, sizeof(buf)) && !strcmp(buf, "N.A."));   // empty slot: no letter
    user.prefix = 0xFF;   // never assigned on the unit: the daemon's default
    assert(SymphonyHostInputName(user, 32, buf, sizeof(buf)) && !strcmp(buf, "A Line 1"));
    assert(SymphonyIsPrefixLetter('A') && SymphonyIsPrefixLetter('Z'));
    assert(!SymphonyIsPrefixLetter('a') && !SymphonyIsPrefixLetter('@') && !SymphonyIsPrefixLetter('['));
    assert(SymphonyPrefixLetter(0) == 'A' && SymphonyPrefixLetter('Q') == 'Q');

    // Host OUTPUTS keep fixed names from their position (SymphonyHostOutputName),
    // and since dext 150 position n is the n-th board output in host order:
    // every analog output of slot 1, then of slot 2, then slot 1's digital,
    // then slot 2's, with the prefix.
    {
        auto rig = state(kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16, 48000, true);
        OUTS(rig, 1, 8, "A Line", 1);
        OUTS(rig, 9, 10, "A SPDIF Opt", 1);
        OUTS(rig, 11, 16, "A N.A.", 0);
        OUTS(rig, 17, 32, "A ADAT", 9);    // an A16 IP has no analog outputs: unchanged
        rig.prefix = 'D';
        OUTS(rig, 1, 1, "D Line", 1);
        OUTS(rig, 11, 11, "D N.A.", 0);
        // AES position: AES 1-8 on 9-16; slot 2's ADAT numbers from 1.
        auto aes = state(kSIOOptionBoard_AnalogAES, kSIOOptionBoard_AnalogAD16, 48000);
        OUTS(aes, 9, 16, "A AES", 1);
        OUTS(aes, 17, 32, "A ADAT", 1);
        OUTS(state(kSIOOptionBoard_AnalogAES, kSIOOptionBoard_AnalogAD16, 192000), 9, 16, "A AES", 1);
        // 96k: SMUX on every optical output of two-port cards; 192k: N.A.
        auto smux = state(kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16, 96000);
        OUTS(smux, 9, 16, "A SMUX", 1);
        OUTS(smux, 17, 32, "A SMUX", 9);
        auto r192 = state(kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16, 192000, true);
        OUTS(r192, 1, 8, "A Line", 1);
        OUTS(r192, 9, 32, "A N.A.", 0);
        // S/PDIF outputs name only the stream's first pair (A16 IP: of 16).
        OUTS(state(kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16, 48000, false, true), 17, 18, "A SPDIF Opt", 3);   // numbered on from slot 1
        OUTS(state(kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16, 48000, false, true), 19, 32, "A N.A.", 0);
        // Two 8x8s: every Line first (dext 150), then slot 1's ADAT, then slot 2's.
        auto two = state(kSIOOptionBoard_Optical, kSIOOptionBoard_Optical, 48000);
        OUTS(two, 1, 16, "A Line", 1);
        OUTS(two, 17, 32, "A ADAT", 1);
        // Empty slot 1: slot 2's outputs from Mac output 1, the rest bare "N.A.".
        auto empty1 = state(kSIOOptionBoard_None, kSIOOptionBoard_Optical, 48000);
        OUTS(empty1, 1, 8, "A Line", 1);
        OUTS(empty1, 9, 16, "A ADAT", 1);
        OUTS(empty1, 17, 32, "N.A.", 0);
        OUTS(state(kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_MicPre8, 48000), 1, 16, "A Line", 1);
        OUTS(state(kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_MicPre8, 48000), 17, 32, "N.A.", 0);
        // 2x6 + 16x16: 2x6 Line 1-6, 16x16 Line 7-22, then the 2x6's AES and ADAT.
        auto twoBy = state(kSIOOptionBoard_TwoBySix, kSIOOptionBoard_AnalogADDA16, 48000);
        OUTS(twoBy, 1, 22, "A Line", 1);
        OUTS(twoBy, 23, 24, "A AES", 1);
        OUTS(twoBy, 25, 32, "A ADAT", 1);
        // Coax Replaces never renames an output.
        OUTS(state(kSIOOptionBoard_AnalogAES, 0, 48000, false, false, 5), 9, 16, "A AES", 1);
        // A slot whose type is unknown: the table, and so the names, stay by
        // position (slot 1 output n for 1-16, slot 2 output n-16 for 17-32),
        // and the unread slot's outputs, and anything past the 32, get no name.
        auto unreadOut = state(kSIOOptionBoard_Optical, kSIOOptionBoard_Optical, 48000);
        unreadOut.boardKnown[1] = false;
        OUTS(unreadOut, 1, 8, "A Line", 1);
        OUTS(unreadOut, 9, 16, "A ADAT", 1);
        for (unsigned n = 16; n < 33; n++) {
            strcpy(buf, "stale");
            assert(!SymphonyHostOutputName(unreadOut, n, buf, sizeof(buf)) && buf[0] == 0);
        }
        // A value this code does not know is treated as unread: by position.
        auto odd = state(kSIOOptionBoard_Optical, 9, 48000);
        OUTS(odd, 9, 16, "A ADAT", 1);
        OUTS(odd, 17, 32, "N.A.", 0);
        // The longest name fits the driver's 20-byte record.
        char longest[32];
        assert(SymphonyHostOutputName(state(kSIOOptionBoard_Optical, kSIOOptionBoard_Optical, 48000, true, true),
                                      16, longest, sizeof(longest)) && strlen(longest) < 20);
    }

    // Session Replaces / Mirrors go back only to the type of card they were
    // chosen for: the same wire value names another pair on another card.
    static_assert(ReplaysCoaxSettings(true, kSIOOptionBoard_Optical, kSIOOptionBoard_Optical), "same card");
    static_assert(!ReplaysCoaxSettings(true, kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_Optical), "card swapped");
    static_assert(!ReplaysCoaxSettings(true, kSIOOptionBoard_AnalogAES, kSIOOptionBoard_Optical), "DIG I/O switch moved");
    static_assert(!ReplaysCoaxSettings(false, kSIOOptionBoard_Optical, kSIOOptionBoard_Optical), "type not read");
    static_assert(!ReplaysCoaxSettings(true, kSIOOptionBoard_None, kSIOOptionBoard_None), "nothing set this session");

    // AudioRouting payloads: only P2P destinations are noted.
    uint8_t sources[32];
    for (int n = 0; n < 32; n++) sources[n] = (uint8_t)(32 + n);
    const uint8_t toOutputs[] = { 32, 0, 33, 1 };          // board outputs: ignored
    assert(!SymphonyNoteInputRoutes(sources, toOutputs, sizeof(toOutputs)));
    const uint8_t swap[] = { 0xC0, 33, 0xC1, 32, 0xC2, 34 }; // P2P 0/1 swapped, P2P 2 unchanged
    assert(SymphonyNoteInputRoutes(sources, swap, sizeof(swap)));
    assert(sources[0] == 33 && sources[1] == 32 && sources[2] == 34);
    const uint8_t odd[] = { 0xC3 };                       // a lone byte is not a pair
    assert(!SymphonyNoteInputRoutes(sources, odd, sizeof(odd)));

    // dext 172: record channel n is the unit's entry n on this link. Maestro's
    // 192 + n becomes n; every other destination stays, and so do the sources.
    for (unsigned d = 0; d < 256; d++)
        assert(SymphonyUnitRoutingDest((uint8_t)d) == (d >= 192 && d < 224 ? d - 192 : d));
    {
        const uint8_t in[] = { 192, 200, 223, 236, 191, 192, 224, 193, 48, 5, 7 };
        const uint8_t want[] = { 0, 200, 31, 236, 191, 192, 224, 193, 48, 5, 7 };
        uint8_t out[sizeof(in)];
        SymphonyUnitRoutingPayload(in, sizeof(in), out);
        assert(!memcmp(out, want, sizeof(want)));
        const uint8_t lone[] = { 192 };                   // not a pair: as it is
        SymphonyUnitRoutingPayload(lone, 1, out);
        assert(out[0] == 192);
    }

    // Capture table, analog first (SymphonyCaptureSource, dext 150): host
    // input n <- the n-th board input in host order, None past the unit's
    // real inputs. The order is checked against an independent walk for
    // every pair below (checkOrderTables); these are the spot checks.
    {
        const uint8_t t[2] = { kSIOOptionBoard_Optical, kSIOOptionBoard_AnalogAD16 };
        const bool k[2] = { true, true };
        // The owner's example: 8x8 OPT + A16 IP: Line 1-24, then ADAT 1-8.
        for (unsigned n = 0; n < 8; n++) assert(SymphonyCaptureSource(t, k, n) == 32 + n);
        for (unsigned n = 8; n < 24; n++) assert(SymphonyCaptureSource(t, k, n) == 48 + n - 8);
        for (unsigned n = 24; n < 32; n++) assert(SymphonyCaptureSource(t, k, n) == 32 + 8 + n - 24);
        auto rig = state(t[0], t[1], 48000);
        for (unsigned n = 0; n < 32; n++) {
            char want[24];
            if (n < 24) snprintf(want, sizeof(want), "A Line %u", n + 1);
            else snprintf(want, sizeof(want), "A ADAT %u", n - 24 + 1);
            assert(SymphonyHostInputName(rig, SymphonyCaptureSource(t, k, n), buf, sizeof(buf)) && !strcmp(buf, want));
        }
        // Empty slot 1, and an 8MicPre in it, contribute nothing: slot 2 from host input 1.
        const uint8_t e[2] = { kSIOOptionBoard_None, kSIOOptionBoard_AnalogADDA16 };
        for (unsigned n = 0; n < 16; n++) assert(SymphonyCaptureSource(e, k, n) == 48 + n);
        for (unsigned n = 16; n < 32; n++) assert(SymphonyCaptureSource(e, k, n) == kSymphonyRoutingSourceNone);
        const uint8_t m[2] = { kSIOOptionBoard_MicPre8, kSIOOptionBoard_Optical };
        assert(SymphonyCaptureSource(m, k, 0) == 48 && SymphonyCaptureSource(m, k, 8) == 56 &&
               SymphonyCaptureSource(m, k, 16) == kSymphonyRoutingSourceNone);
        // 2x6 + A16 IP: 2x6 Line 1-2, A16 Line 3-18, then the 2x6's AES 1-2 and ADAT 1-8.
        const uint8_t s[2] = { kSIOOptionBoard_TwoBySix, kSIOOptionBoard_AnalogAD16 };
        assert(SymphonyCaptureSource(s, k, 1) == 33 && SymphonyCaptureSource(s, k, 2) == 48 &&
               SymphonyCaptureSource(s, k, 17) == 63 && SymphonyCaptureSource(s, k, 18) == 34 &&
               SymphonyCaptureSource(s, k, 27) == 43 && SymphonyCaptureSource(s, k, 28) == kSymphonyRoutingSourceNone);
    }
    // A type unknown (not read, or a value this code does not know): the
    // card-by-card table builds up to 149 programmed, from slot 1's type.
    {
        struct { uint8_t type; bool known; unsigned base; } bases[] = {
            { kSIOOptionBoard_None,         false, 16 },   // not read: fixed 16 + 16
            { kSIOOptionBoard_None,         true,  16 },   // empty: kept at 16
            { kSIOOptionBoard_MicPre8,      true,  16 },
            { kSIOOptionBoard_AnalogAES,    true,  16 },
            { kSIOOptionBoard_Optical,      true,  16 },
            { kSIOOptionBoard_AnalogAD16,   true,  16 },
            { kSIOOptionBoard_AnalogDA16,   true,  16 },
            { kSIOOptionBoard_AnalogADDA16, true,  16 },
            { kSIOOptionBoard_TwoBySix,     true,  12 },
            { 9,                            true,  16 },   // unknown value: as not read
        };
        for (const auto &c : bases) {
            assert(SymphonyCardByCardSlot2InputBase(c.type, c.known && SymphonyBoardTypeRecognised(c.type)) == c.base);
            const uint8_t t[2] = { c.type, kSIOOptionBoard_Optical };
            const bool slot2Unread[2] = { c.known, false };
            for (unsigned n = 0; n < 32; n++) {
                const uint8_t want = n < c.base ? (uint8_t)(32 + n)
                                   : n < c.base + 16 ? (uint8_t)(48 + n - c.base)
                                   : kSymphonyRoutingSourceNone;
                assert(SymphonyCardByCardCaptureSource(c.type, c.known && SymphonyBoardTypeRecognised(c.type), n) == want);
                // Slot 2 unread: card by card whatever slot 1 is.
                assert(SymphonyCaptureSource(t, slot2Unread, n) == want);
                // Slot 1 unread or unknown: 16 + 16.
                const bool slot1Unread[2] = { false, true };
                assert(SymphonyCaptureSource(t, slot1Unread, n) == (n < 16 ? 32 + n : 48 + n - 16));
            }
        }
        // Playback by position while a type is unknown.
        const uint8_t t[2] = { kSIOOptionBoard_TwoBySix, kSIOOptionBoard_Optical };
        const bool half[2] = { true, false };
        for (unsigned b = 0; b < 2; b++)
            for (unsigned c = 0; c < 16; c++)
                assert(SymphonyPlaybackSource(t, half, b, c) == b * 16 + c);
        assert(!SymphonyAnalogFirstApplies(t, half));
        const uint8_t odd[2] = { kSIOOptionBoard_TwoBySix, 8 };
        const bool both[2] = { true, true };
        assert(!SymphonyAnalogFirstApplies(odd, both) && SymphonyPlaybackSource(odd, both, 1, 3) == 19);
    }

    // Register trace: the Symphony is off at Start, so the table goes out (or
    // is assumed) as 16 + 16; on link recovery the types are read (2x6 + A16
    // IP) and the table changes mid-session. The dext sends two 0x31 requests
    // of 16 [dest, src] pairs (step 19b-2); the unit keeps every destination
    // it is not sent, so all 32 must be in them.
    {
        uint8_t unit[32];                          // the Symphony's entries 0-31
        uint8_t tracked[32];                       // the dext's inputRouteSource
        auto configure = [&](uint8_t t0, uint8_t t1, bool k) {
            const uint8_t t[2] = { t0, t1 };
            const bool kk[2] = { k, k };
            for (int half = 0; half < 2; half++) {
                uint8_t payload[32];
                for (int n = 0; n < 16; n++) {
                    const unsigned host = (unsigned)(half * 16 + n);
                    payload[n * 2] = (uint8_t)(kSymphonyRoutingDestXLink0 + host);
                    payload[n * 2 + 1] = SymphonyCaptureSource(t, kk, host);
                }
                for (int i = 0; i < 32; i += 2) unit[payload[i] - kSymphonyRoutingDestXLink0] = payload[i + 1];
            }
            for (unsigned n = 0; n < 32; n++) tracked[n] = SymphonyCaptureSource(t, kk, n);
        };
        configure(kSIOOptionBoard_None, kSIOOptionBoard_None, false);    // Start, nothing read
        assert(unit[16] == 48 && unit[31] == 63);
        configure(kSIOOptionBoard_TwoBySix, kSIOOptionBoard_AnalogAD16, true); // link recovery, types read
        assert(!memcmp(unit, tracked, sizeof(unit)));
        assert(unit[1] == 33 && unit[2] == 48 && unit[17] == 63 && unit[27] == 43);
        for (int n = 28; n < 32; n++) assert(unit[n] == kSymphonyRoutingSourceNone);   // no stale 16 + 16 routes
        auto pack = state(kSIOOptionBoard_TwoBySix, kSIOOptionBoard_AnalogAD16, 48000);
        assert(SymphonyHostInputName(pack, tracked[2], buf, sizeof(buf)) && !strcmp(buf, "A Line 3"));
        assert(SymphonyHostInputName(pack, tracked[17], buf, sizeof(buf)) && !strcmp(buf, "A Line 18"));
        assert(SymphonyHostInputName(pack, tracked[18], buf, sizeof(buf)) && !strcmp(buf, "A AES 1"));
        assert(SymphonyHostInputName(pack, tracked[27], buf, sizeof(buf)) && !strcmp(buf, "A ADAT 8"));
        assert(SymphonyHostInputName(pack, tracked[28], buf, sizeof(buf)) && !strcmp(buf, "N.A."));
        // Back to two 8x8s (cards swapped while off): nothing left over.
        configure(kSIOOptionBoard_Optical, kSIOOptionBoard_Optical, true);
        assert(unit[8] == 48 && unit[16] == 40 && unit[24] == 56 && unit[31] == 63);
    }

    // The 8MicPre (slot 2) fronts slot 1's analog inputs 1-8 only
    // (SymphonyMicPreChannelForSource, ResolveMicPreRoute).
    {
        uint32_t c = 99;
        assert(SymphonyMicPreChannelForSource(32 + 3, kSIOOptionBoard_AnalogADDA16, true, 0, &c) && c == 3);
        assert(SymphonyMicPreChannelForSource(32 + 7, kSIOOptionBoard_Optical, true, 0, &c) && c == 7);
        assert(SymphonyMicPreChannelForSource(32 + 1, kSIOOptionBoard_TwoBySix, true, 0, &c) && c == 1);
        assert(!SymphonyMicPreChannelForSource(32 + 2, kSIOOptionBoard_TwoBySix, true, 0, &c));   // 2x6 AES 1
        assert(!SymphonyMicPreChannelForSource(32 + 0, kSIOOptionBoard_AnalogDA16, true, 0, &c));  // A16 OP optical
        assert(!SymphonyMicPreChannelForSource(32 + 0, kSIOOptionBoard_None, true, 0, &c));        // empty slot 1
        assert(!SymphonyMicPreChannelForSource(32 + 0, kSIOOptionBoard_MicPre8, true, 0, &c));
        assert(!SymphonyMicPreChannelForSource(48 + 0, kSIOOptionBoard_AnalogADDA16, true, 0, &c)); // slot 2's channel
        assert(!SymphonyMicPreChannelForSource(32 + 8, kSIOOptionBoard_AnalogADDA16, true, 0, &c)); // past MicPre 8
        assert(!SymphonyMicPreChannelForSource(kSymphonyRoutingSourceNone, kSIOOptionBoard_AnalogADDA16, true, 0, &c));
        assert(!SymphonyMicPreChannelForSource(32 + 1, kSIOOptionBoard_AnalogADDA16, true, 1, &c)); // Coax Replaces 1-2
        assert(SymphonyMicPreChannelForSource(32 + 5, 0, false, 0, &c) && c == 5);                  // slot 1 unread: as before
        assert(SymphonyMicPreChannelForSource(32 + 5, 9, true, 0, &c) && c == 5);                   // unknown value: as unread
        // With the 8MicPre fitted, host input n reaches MicPre n only where
        // the analog-first table puts slot 1's analog input n there.
        const bool k[2] = { true, true };
        struct { uint8_t slot1; int micPreOfHost[8]; } rigs[] = {
            { kSIOOptionBoard_AnalogADDA16, { 0, 1, 2, 3, 4, 5, 6, 7 } },
            { kSIOOptionBoard_Optical,      { 0, 1, 2, 3, 4, 5, 6, 7 } },
            { kSIOOptionBoard_TwoBySix,     { 0, 1, -1, -1, -1, -1, -1, -1 } },   // host 3-4 = AES 1-2
            { kSIOOptionBoard_AnalogDA16,   { -1, -1, -1, -1, -1, -1, -1, -1 } }, // digital only
            { kSIOOptionBoard_None,         { -1, -1, -1, -1, -1, -1, -1, -1 } },
        };
        for (const auto &r : rigs) {
            const uint8_t t[2] = { r.slot1, kSIOOptionBoard_MicPre8 };
            for (unsigned host = 0; host < 8; host++) {
                uint32_t ch = 99;
                const bool ok = SymphonyMicPreChannelForSource(SymphonyCaptureSource(t, k, host), r.slot1, true, 0, &ch);
                assert(ok == (r.micPreOfHost[host] >= 0));
                if (ok) assert((int)ch == r.micPreOfHost[host]);
            }
        }

        // A known MicPre type names the routed host input after the physical
        // preamp channel. Line and unknown wire values keep the analog-board
        // name, and coax replacement wins before MicPre naming.
        char buf[32];
        auto micPre = state(kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_MicPre8, 48000);
        micPre.prefix = 'C';
        micPre.micPreTypeKnown[0] = true;
        micPre.micPreType[0] = 3;
        assert(SymphonyHostInputName(micPre, 32, buf, sizeof(buf)) && !strcmp(buf, "C Mic 1"));
        micPre.micPreType[0] = 4;
        assert(SymphonyHostInputName(micPre, 32, buf, sizeof(buf)) && !strcmp(buf, "C Inst 1"));
        micPre.micPreType[0] = 1;
        assert(SymphonyHostInputName(micPre, 32, buf, sizeof(buf)) && !strcmp(buf, "C Line 1"));
        micPre.micPreType[0] = 9;
        assert(SymphonyHostInputName(micPre, 32, buf, sizeof(buf)) && !strcmp(buf, "C Line 1"));
        micPre.micPreTypeKnown[0] = false;
        assert(SymphonyHostInputName(micPre, 32, buf, sizeof(buf)) && !strcmp(buf, "C Line 1"));
        micPre.micPreTypeKnown[7] = true;
        micPre.micPreType[7] = 3;
        assert(SymphonyHostInputName(micPre, 39, buf, sizeof(buf)) && !strcmp(buf, "C Mic 8"));
        micPre.coaxReplace[0] = 1;
        assert(!SymphonyHostInputMicPreChannel(micPre, 32, nullptr));
        assert(SymphonyHostInputName(micPre, 32, buf, sizeof(buf)) && !strcmp(buf, "C SPDIF Cx 1"));
        micPre.coaxReplace[0] = 0;

        // The same pure rule is used for unit B's independently prefixed
        // naming state.
        auto unitB = state(kSIOOptionBoard_AnalogADDA16, kSIOOptionBoard_MicPre8, 48000);
        unitB.prefix = 'B';
        unitB.micPreTypeKnown[3] = true;
        unitB.micPreType[3] = 4;
        assert(SymphonyHostInputName(unitB, 35, buf, sizeof(buf)) && !strcmp(buf, "B Inst 4"));
    }

    checkOrderTables();
    checkNamesReadNaturally();
    // Expected: 2x6 SMUX in slot 1 (slot 2's SMUX numbers on from 9), A16 IP
    // S/PDIF outputs (slot 2's from 5), Coax Replaces across both slots.
    printf("names read naturally for every pair at 48 kHz ADAT; %d odd sequences at other states "
           "(CHANNEL_NAMES_VERBOSE=1 lists them)\n", oddNameLines);
    // Pinned, so a new odd sequence is a visible failure, not a quiet line.
    if (oddNameLines != 58) { fprintf(stderr, "odd name sequences: %d, expected 58\n", oddNameLines); failures++; }

    if (failures) { fprintf(stderr, "%d channel-name failures\n", failures); return 1; }
    return 0;
}
CPP

clang++ -std=c++17 -Wall -Wextra -Werror -I "$SOURCE_DIR" "$TMP_DIR/test.cpp" -o "$TMP_DIR/test"
"$TMP_DIR/test"

# The analog-first host channel order (dext 150) for every slot 1 x slot 2
# case, as the app's HostChannelOrderParityTests reads it: the app's
# ThunderBridge capture and playback tables and channel names must be these.
ORDER_FIXTURE="$SCRIPT_DIR/golden/host-channel-order.txt"
"$TMP_DIR/test" --dump-order > "$TMP_DIR/order.txt"
if [[ "${RECORD_CHANNEL_ORDER:-0}" == 1 ]]; then
    cp "$TMP_DIR/order.txt" "$ORDER_FIXTURE"
    "$TMP_DIR/test" --dump-outputs > "$SCRIPT_DIR/golden/output-channel-names.txt"
    echo "recorded $ORDER_FIXTURE and output-channel-names.txt"
fi
if ! diff -u "$ORDER_FIXTURE" "$TMP_DIR/order.txt" > "$TMP_DIR/order.diff"; then
    head -60 "$TMP_DIR/order.diff" >&2
    echo "FAIL: driver host channel order differs from $ORDER_FIXTURE (regenerate it with RECORD_CHANNEL_ORDER=1 only if the change is intended)" >&2
    exit 1
fi

# The output names, every channel of several layouts, as the app's
# OutputChannelNameParityTests reads them: the app's ThunderBridge Output
# Routing rows and output names must be these.
FIXTURE="$SCRIPT_DIR/golden/output-channel-names.txt"
"$TMP_DIR/test" --dump-outputs > "$TMP_DIR/outputs.txt"
if ! diff -u "$FIXTURE" "$TMP_DIR/outputs.txt"; then
    echo "FAIL: driver output names differ from $FIXTURE (regenerate it only if the change is intended)" >&2
    exit 1
fi

# The driver publishes them and republishes on the events that rename channels.
grep -q 'SetElementName(n + 1, IOUserAudioObjectPropertyScope::Input' "$SOURCE_DIR/SymphonyThunderbridge.cpp"
grep -q 'SetElementName(n + 1, IOUserAudioObjectPropertyScope::Output' "$SOURCE_DIR/SymphonyThunderbridge.cpp"
# The app names its ThunderBridge Output Routing rows the same way.
grep -q 'layout.thunderboltOutputPairName(pair: i' "$SCRIPT_DIR/../../../Apps/Maestro/MaestroApp/RoutingViews.swift"
for hook in 'hardware now at' 'RequestOpticalFormat: board=%u fmt=%u' 'namesChanged' 'kSIOCmd_SPDIFCoaxReplaceInput && value < 2' 'command == kSymphonyCmdPrefix && payload && payloadLen == 1' 's.prefix = __atomic_load_n(&ivars->namingPrefix'; do
    grep -q "$hook" "$SOURCE_DIR/SymphonyThunderbridge.cpp"
done
echo "ThunderBridge channel names: PASS"

# A link recovery re-sends this session's optical format, Replaces and
# Mirrors instead of resetting the optical ports to ADAT.
grep -q 'pendingOpticalFmt\[b\], __ATOMIC_ACQUIRE) ? 1 : 0' "$SOURCE_DIR/SymphonyThunderbridge.cpp"
grep -q 'kSIOCmd_SPDIFCoaxMirrorOutput, b, &mirror, 1, txSeq' "$SOURCE_DIR/SymphonyThunderbridge.cpp"
grep -q 'sessionCoaxMirror\[value\], payload\[0\]' "$SOURCE_DIR/SymphonyThunderbridge.cpp"
if grep -q 'adatMode' "$SOURCE_DIR/SymphonyThunderbridge.cpp"; then
    echo "FAIL: the link configuration still forces ADAT" >&2; exit 1
fi
# ... and Replaces / Mirrors only to the card type they were chosen for.
python3 - "$SOURCE_DIR/SymphonyThunderbridge.cpp" <<'PY'
import sys
from pathlib import Path
src = Path(sys.argv[1]).read_text()
boot = src[src.index("19b-0c. Set optical format"):src.index("19b-1. Playback routing")]
gate = boot.index("ReplaysCoaxSettings(slotTypeOK[b], slotType[b], setFor)")
assert gate < boot.index("kSIOCmd_SPDIFCoaxReplaceInput, b, &replace")
assert gate < boot.index("kSIOCmd_SPDIFCoaxMirrorOutput, b, &mirror")
assert src.count("NoteCoaxBoardType(ivars, value);") == 3   # 0x35 write, 0x36 write, 0x35 read
# A channel is renamed only when its name changes, and an unread slot is not named.
publish_start = src.index("static void PublishChannelNames")
publish = src[publish_start:src.index("static void ScheduleChannelNames", publish_start)]
# dext 150: both units are named from the types their tables were built from
# (channelOrderLatch, selector 17), never from a separate 0xA1 read, so names
# and tables cannot disagree (review M1).
import re
code = re.sub(r"//[^\n]*", "", publish)
assert "LatchedChannelOrder(ivars, 0, latchedType[0], latchedKnown[0]);" in code
assert "LatchedChannelOrder(ivars, 1, latchedType[1], latchedKnown[1]);" in code
assert "s.boardKnown[b] = latchedKnown[0][b];" in code and "s.boardType[b] = latchedType[0][b];" in code
assert "sB.boardKnown[b] = latchedKnown[1][b];" in code and "sB.boardType[b] = latchedType[1][b];" in code
assert "optionBoardType" not in code and "unitBBoardType" not in code and "unitBBoardValid" not in code
assert publish.index("strncmp(name, ivars->publishedInputName[n]") < publish.index("SetElementName(")
out = publish[publish.index("SymphonyHostOutputName(s, n"):]
# dext 131: the clean-up of names 33-64 from an earlier 64-channel session
# follows the output loop and clears both scopes; check only the output loop.
if "names 33-64 published for converters or unit B" in out:
    out = out[:out.index("names 33-64 published for converters or unit B")]
assert out.index("strncmp(name, ivars->publishedOutputName[n]") < out.index("SetElementName(")
assert "Scope::Output" in out and "Scope::Input" not in out
# The capture and playback tables are laid out from both slots' types read in
# the same link configuration (Start and link recovery both run
# ConfigureSymphonyLink), all 32 destinations each through
# SymphonyCaptureSource / SymphonyPlaybackSource (analog first, dext 150), and
# the tracked sources follow the table actually sent.
link = src[src.index("static bool ConfigureSymphonyLink"):src.index("// ── Status LED: link OK")]
read = link.index("kSIOCmd_OptionBoardType")
play = link.index("19b-1. Playback routing")
cap = link.index("19b-2. Capture")
assert read < play < cap
playback = link[play:cap]
assert "SymphonyPlaybackSource(slotType, slotTypeOK, board, (unsigned)n)" in playback
assert "routingSent = routingSent && ok;" in playback
assert "for (uint32_t board = 0; board < 2; board++)" in playback and "for (int n = 0; n < 16; n++)" in playback
assert "kSIOSrc_XLinkCh0 + n" not in playback and "kSIOSrc_XLinkCh0 + 16 + n" not in playback
capture = link[cap:link.index("19b-3. (dext 142) No mixer strip")]
assert "SymphonyCaptureSource(slotType, slotTypeOK, host)" in capture
# With a card never read nothing is sent: the unit keeps its own order.
assert "for (int half = 0; half < 2 && orderKnown; half++)" in capture and "for (int n = 0; n < 16; n++)" in capture
# dext 172: the unit's entries 0-31, never the USB ones, and no way round the
# translation: nothing else in the driver may build a 192+ destination, and the
# firmware's routing reset, which would wipe the table, is never sent.
assert "(uint8_t)(kSIODest_XLinkCh0 + host)" in capture
assert "kSIODest_P2PCh0 +" not in src and "kSymphonyRoutingDestP2P0 +" not in src
assert "SymphonyUnitRoutingPayload(payload, payloadLen, routeCopy);" in src
assert "SymphonyUnitRoutingDest((uint8_t)value)" in src
assert src.count("kSIOCmd_ResetDefaultRouting") == 1   # its definition
assert "kSIOSrc_IOBoard0Ch0 + n" not in capture and "kSIOSrc_IOBoard1Ch0 + n" not in capture
# The order and types are latched only when all four 0x31 sends went out
# (review m5); otherwise the previous latch stands, and the tracked sources
# follow whichever table is latched.
assert capture.count("routingSent = routingSent && ok;") == 1
latch = capture.index("LatchChannelOrder(ivars, 0, applied);")
assert capture.index("SendVendorRequest") < capture.index("routingSent = routingSent && ok;") < latch
assert "routingSent\n                ? PackChannelOrder(slotType, slotTypeOK)\n                : __atomic_load_n(&ivars->channelOrderLatch[0], __ATOMIC_ACQUIRE);" in capture
assert capture.index("ResetInputRouteSources(ivars, appliedType, appliedKnown);") < latch
assert "ResetInputRouteSources(ivars, slotType, slotTypeOK);" not in link
assert link.index("LatchedChannelOrder(ivars, 0, latchedType, latchedKnown);") < link.index("ResetInputRouteSources(ivars, latchedType, latchedKnown);") < read
# Unit B: the same rule from its own two board types, read first.
unitb = src[src.index("static void ConfigureUnitB"):]
unitb = unitb[:unitb.index("\n}\n")]
assert unitb.index("kSIOCmd_OptionBoardType") < unitb.index("SymphonyPlaybackSource(ivars->unitBBoardType, ivars->unitBBoardValid, board, (unsigned)n)")
assert "SymphonyCaptureSource(ivars->unitBBoardType, ivars->unitBBoardValid, host)" in unitb
assert "kSIOSrc_XLinkCh0 + n" not in unitb and "kSIOSrc_XLinkCh0 + 16 + n" not in unitb
# Unit B's latch: None from the start of a set-up and whenever unit B leaves,
# its types once the set-up succeeded with every routing send out.
assert unitb.count("routingSent = routingSent && ") == 2
assert unitb.index("LatchChannelOrder(ivars, 1, 0);") < unitb.index("kSIOCmd_OptionBoardType")
final = unitb.index("LatchChannelOrder(ivars, 1, PackChannelOrder(ivars->unitBBoardType, ivars->unitBBoardValid));")
assert unitb.index("ivars->unitBConfigured = unlocked && mandatoryOK;") < unitb.index("if (ivars->unitBConfigured && routingSent)") < final
leave = src[src.index("static void LeaveTwoUnit(SymphonyThunderbridge_IVars *ivars, bool touchHardware)\n{"):]
leave = leave[:leave.index("\n}\n")]
assert leave.index("ivars->unitBConfigured = false;") < leave.index("LatchChannelOrder(ivars, 1, 0);")
assert src.count("ivars->unitBConfigured = false;") == 2   # LeaveTwoUnit and ConfigureUnitB, both clear the latch
# MicPre routes resolve through the capture table and slot 1's analog inputs,
# the direct entry point (no HAL controls) included.
mic = src[src.index("static bool ResolveMicPreRoute"):]
mic = mic[:mic.index("\n}\n")]
assert mic.count("SymphonyMicPreChannelForSource(") == 2
assert "host < 8) return true;" not in mic
assert src.count("ConfigureSymphonyLink(ivars,") == 2
# The prefix is read where the board types are, at Start and on link recovery.
assert src.count("ReadNamingPrefix(ivars, ivars->runtimeTxSeq);") == 2
PY
echo "ThunderBridge session digital settings replay: PASS"

# Optical names follow Core Audio's nominal rate, not only the rate a stream
# start last programmed. A nominal-rate change with no IO start (coreaudiod
# restoring a saved 176.4 kHz at arrival, then 48 kHz set with nothing
# running) must rename the channels; before this, lastSampleRate stayed at the
# last StartDevice rate and every optical channel kept "N.A.".
python3 - "$SOURCE_DIR" <<'PY'
import re, sys
from pathlib import Path
d = Path(sys.argv[1])
src = (d / "SymphonyThunderbridge.cpp").read_text()
dev = (d / "SymphonyAudioDevice.cpp").read_text()
publish_start = src.index("static void PublishChannelNames")
publish = src[publish_start:src.index("static void ScheduleChannelNames", publish_start)]
assert "lastSampleRate" not in publish, "names must not follow the last StartDevice rate"
assert "s.sampleRate = __atomic_load_n(&ivars->namingSampleRate, __ATOMIC_ACQUIRE);" in publish
# Every nominal change the HAL makes reaches the driver, after the framework accepted it.
hcsr = dev[dev.index("SymphonyAudioDevice::HandleChangeSampleRate"):]
assert hcsr.index("super::HandleChangeSampleRate(in_sample_rate)") < hcsr.index("SymphonyNoteNominalSampleRate(this, in_sample_rate)")
note = src[src.index("void SymphonyNoteNominalSampleRate"):]
note = note[:note.index("\n}\n")]
assert "SymphonyNamingRateHz(rate)" in note and "ScheduleChannelNames(" in note
# The lifetime rules of the device -> driver table. The driver is retained
# while the table lock is held (Stop cannot unregister and free it in between),
# the lock covers only the table scan, the rename is queued after the unlock
# and before the release, and nothing here talks to Core Audio directly.
order = [note.index(s) for s in ("IOLockLock(lock)", "driver->retain();", "IOLockUnlock(lock)",
                                 "ScheduleChannelNames(", "driver->release();")]
assert order == sorted(order), "retain under the lock, schedule after unlock, release last"
assert note.count("IOLockLock(") == 1 and note.count("IOLockUnlock(") == 1
assert "SetElementName" not in note and "PublishChannelNames(" not in note and "DispatchSync" not in note
unreg = src[src.index("static void UnregisterNominalRateObserver"):src.index("void SymphonyNoteNominalSampleRate")]
assert "IOLockLock(lock)" in unreg and "o.driver == driver" in unreg
# Start names at the device's nominal rate and registers the hook; Stop
# unregisters it before anything is released; StartDevice keeps it in step.
start = src[src.index("kern_return_t IMPL(SymphonyThunderbridge, Start)"):src.index("start_success:")]
assert "RegisterNominalRateObserver(" in start
assert start.index("RegisterNominalRateObserver(") < start.index("PublishChannelNames(ivars);")
assert "namingSampleRate, SymphonyNamingRateHz(44100.0)" in start
stop = src[src.index("kern_return_t IMPL(SymphonyThunderbridge, Stop)"):]
stop = stop[:stop.index("// ── 9.")]
assert "UnregisterNominalRateObserver(this)" in stop
# The rate transaction StartDevice runs is ApplyRequestedSampleRate, defined just above it.
sd = src[src.index("static kern_return_t ApplyRequestedSampleRate("):src.index("kern_return_t SymphonyThunderbridge::StopDevice(")]
assert sd.index("static kern_return_t ApplyRequestedSampleRate(") < sd.index("kern_return_t SymphonyThunderbridge::StartDevice(")
assert sd.index("ivars->lastSampleRate = requestedRate;") < sd.index("namingSampleRate, SymphonyNamingRateHz(requestedRate)")
# ... and whatever the nominal rate is when IO starts, the names follow it.
sync = sd.index("SymphonyNamingRateHz(ivars->audioDevice->GetSampleRate())")
assert sd.index("hardware now at") < sync < sd.index("Clear stale zero timestamp")
PY
cat > "$TMP_DIR/rate.cpp" <<'CPP'
#include <cassert>
#include <cstring>
#include "SymphonyChannelNames.h"
int main() {
    assert(SymphonyNamingRateHz(48000.0) == 48000 && SymphonyNamingRateHz(176400.0) == 176400);
    assert(SymphonyNamingRateHz(44099.6) == 44100 && SymphonyNamingRateHz(0.0) == 0 && SymphonyNamingRateHz(-1.0) == 0);
    // The rig the bug was seen on, named at the 48 kHz Core Audio reports
    // after a 176.4 kHz session: 8x8 (S/PDIF) in slot 1, A16 in slot 2.
    SymphonyNamingState s = {};
    s.boardType[0] = kSIOOptionBoard_Optical; s.boardType[1] = kSIOOptionBoard_AnalogAD16;
    s.boardKnown[0] = s.boardKnown[1] = true; s.opticalIsSPDIF[0] = true; s.prefix = 'A';
    char b[32];
    s.sampleRate = SymphonyNamingRateHz(176400.0);
    assert(SymphonyHostInputName(s, kSymphonyRoutingSourceIOBoard0 + 8, b, sizeof(b)) && !strcmp(b, "A N.A."));
    s.sampleRate = SymphonyNamingRateHz(48000.0);
    assert(SymphonyHostInputName(s, kSymphonyRoutingSourceIOBoard0 + 8, b, sizeof(b)) && !strcmp(b, "A SPDIF Opt 1"));
    assert(SymphonyHostInputName(s, kSymphonyRoutingSourceIOBoard0 + 9, b, sizeof(b)) && !strcmp(b, "A SPDIF Opt 2"));
    assert(SymphonyHostInputName(s, kSymphonyRoutingSourceIOBoard0 + 10, b, sizeof(b)) && !strcmp(b, "A N.A."));
    assert(SymphonyHostOutputName(s, 8, b, sizeof(b)) && !strcmp(b, "A SPDIF Opt 1"));
    assert(SymphonyHostOutputName(s, 16, b, sizeof(b)) && !strcmp(b, "A ADAT 9"));
    assert(SymphonyHostOutputName(s, 31, b, sizeof(b)) && !strcmp(b, "A ADAT 24"));
    return 0;
}
CPP
clang++ -std=c++17 -Wall -Wextra -Werror -I "$SOURCE_DIR" "$TMP_DIR/rate.cpp" -o "$TMP_DIR/rate"
"$TMP_DIR/rate"
echo "ThunderBridge channel names follow the nominal rate: PASS"

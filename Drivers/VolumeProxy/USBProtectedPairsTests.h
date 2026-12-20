/* Each configure goes through the production USB open, configure and unlock
   with the scripted endpoint and clock. legacy[] is the shipping v6 trace. */
static RestoreEndpoint pairUnit;
static char pairPath[PATH_MAX];
static const uint32_t lineAndHP = 1 | (1 << 16);
static xpc_connection_t pairClient, secondAppClient, pairListener;

static void open_pair_client(void)
{
    dispatch_queue_t queue = dispatch_queue_create("maestro.test-sender", DISPATCH_QUEUE_SERIAL);
    pairListener = xpc_connection_create(NULL, queue);
    xpc_connection_set_event_handler(pairListener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        handle_peer(peer);
    });
    xpc_connection_resume(pairListener);
    xpc_endpoint_t address = xpc_endpoint_create(pairListener);
    assert(address);
    pairClient = xpc_connection_create_from_endpoint(address);
    secondAppClient = xpc_connection_create_from_endpoint(address);
    xpc_connection_set_event_handler(secondAppClient, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(secondAppClient);
    xpc_release(address);
    xpc_connection_set_event_handler(pairClient, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(pairClient);
    dispatch_release(queue);
}

static int send_from_client(xpc_connection_t client, xpc_object_t m)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int status = -99;
    xpc_dictionary_set_value(m, "testReply", NULL); // use the real reply port on these connections
    xpc_connection_send_message_with_reply(client, m, NULL, ^(xpc_object_t r) {
        if (xpc_get_type(r) == XPC_TYPE_DICTIONARY) {
            if (xpc_dictionary_get_value(r, "status")) status = (int)xpc_dictionary_get_int64(r, "status");
            /* Tests that inspect the reply (helperVersion, control-only fields) read it here. */
            if (testVolumeState) xpc_release(testVolumeState);
            testVolumeState = xpc_retain(r);
        }
        dispatch_semaphore_signal(done);
    });
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
    xpc_release(m);
    dispatch_release(done);
    return status;
}

static int send_pair_message(xpc_object_t m)
{
    return send_from_client(pairClient,m);
}

static xpc_object_t pair_request(uint64_t identity, unsigned card0, unsigned card1, uint64_t mask)
{
    xpc_object_t m = test_restore_command("setProtectedPairs");
    xpc_dictionary_set_uint64(m, "identity", identity);
    xpc_dictionary_set_uint64(m, "card0", card0);
    xpc_dictionary_set_uint64(m, "card1", card1);
    xpc_dictionary_set_uint64(m, "mask", mask);
    return m;
}

static int send_pairs(uint64_t identity, unsigned card0, unsigned card1, uint64_t mask)
{
    xpc_object_t m = pair_request(identity, card0, card1, mask);
    if (!mask) xpc_dictionary_set_uint64(m,"baseRevision",plan_row((ProtectedRow){identity,{card0,card1},0})->revision);
    return send_pair_message(m);
}

static int send_intersect_pairs(uint64_t identity, unsigned card0, unsigned card1, uint64_t mask)
{
    xpc_object_t m = pair_request(identity, card0, card1, mask);
    xpc_dictionary_set_uint64(m,"baseRevision",plan_row((ProtectedRow){identity,{card0,card1},0})->revision);
    xpc_dictionary_set_bool(m, "intersect", true);
    return send_pair_message(m);
}

static uint64_t pairConfigureEndedNs; /* before the start settle */
static void configure_pairs(uint64_t identity, unsigned a, unsigned b, unsigned startup)
{
    dispatch_sync(gQueue, ^{
        close_usb_device();
        pairUnit = (RestoreEndpoint){.unit = identity, .cards = {a,b}, .startup = startup};
        endpoint = &pairUnit;
        init_usb_hardware();
        pairConfigureEndedNs = scriptedNowNs;
        finish_start_settle();
    });
}

static void write_pair_fixture(const void *bytes, size_t size)
{
    int fd = open(pairPath, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    assert(fd >= 0 && write(fd, bytes, size) == (ssize_t)size && !close(fd));
}

static ProtectedFile read_pair_fixture(void)
{
    ProtectedFile file;
    int fd = open(pairPath, O_RDONLY | O_NOFOLLOW);
    assert(fd >= 0 && read(fd, &file, sizeof file) == sizeof file && !close(fd));
    return file;
}

static void check_same_file(const ProtectedFile *old)
{
    ProtectedFile current = read_pair_fixture();
    CHECK(!memcmp(old, &current, sizeof current), "previous file bytes intact");
}

static bool proof_read(RestoreTransfer t)
{
    return t.read && (t.request == 0xdb || t.request == 0xc0 || t.request == 0xa0 || t.request == 0xde);
}

/* Only the existing proof reads can move. Check their bytes and mutual
   order too. Every other read and write remains in its original position
   relative to the others. */
static void check_pair_trace(const RestoreTransfer *oracle, unsigned count, uint32_t mask, bool moved)
{
    CHECK(pairUnit.transfers == count, "T9 configure has the v6 transfer count");
    if (pairUnit.transfers != count) return;
    for (unsigned part = 0; part <= (unsigned)moved; ++part) {
        unsigned j = 0;
        for (unsigned i = 0; i < count; ++i) {
            RestoreTransfer expected = oracle[i];
            if (moved && proof_read(expected) != part) continue;
            while (moved && j < count && proof_read(pairUnit.trace[j]) != part) ++j;
            CHECK(j < count, "all v6 transfers accounted for");
            if (j == count) return;
            RestoreTransfer actual = pairUnit.trace[j++];
            if (!expected.read && expected.request == 0x31) {
                unsigned dest = expected.bytes[0];
                unsigned bit = dest >= 224 ? 16 + (dest-224)/2 : (dest-32)/2;
                if (mask & (1u << bit)) expected.bytes[1] = 0xec;
            }
            CHECK(expected.request == actual.request && expected.index == actual.index &&
                  expected.status == actual.status && expected.read == actual.read &&
                  expected.length == actual.length && !memcmp(expected.bytes, actual.bytes, expected.length),
                  "configure matches the v6 oracle with only the allowed substitutions");
        }
    }
}

static void check_unlock_pairs(RestoreEndpoint *unit, uint32_t mask)
{
    for (unsigned i = 0; i < 36; ++i) {
        unsigned dest = i < 32 ? 32+i : 224+i-32;
        unsigned direct = 192 + (i < 32 ? i%16 : i%2);
        bool protected = mask & (1u << (i/2));
        CHECK(unit->atUnlock[dest] == (protected ? 0xec : direct), "actual register at unlock");
        if (protected) CHECK(!unit->selectedDirect[dest], "never wrote direct on a protected destination");
    }
}

static void fresh_and_protected_configure(void)
{
    RestoreTransfer oracle[sizeof legacy / sizeof *legacy];
    memcpy(oracle, legacy, sizeof legacy);
    unsigned count = sizeof oracle / sizeof *oracle;
    for (unsigned i = 0; i < count; ++i)
        if (oracle[i].request == 0xa1) oracle[i].bytes[0] = oracle[i].index ? 1 : 6;
    for (unsigned empty = 0; empty < 2; ++empty) {
        if (empty) write_pair_fixture("", 0);
        configure_pairs(42,6,1,2);
        check_pair_trace(oracle, count, 0, false);
        CHECK(gDigitalShadow[0][0] == 0 && gDigitalShadow[0][1] == 0,
              "ordinary configure optical writes remain in the write shadow");
        CHECK(pairUnit.unlocks == 1, "immediate unlock without a row");
    }
    useFixtureRequirement = true;
    CHECK(send_pairs(42,6,1,lineAndHP) == 0, "attached signed fixture saves Line 1-2 and HP1");
    for (unsigned hold = 0; hold < 2; ++hold) {
        if (hold) enroll_restore_peer(true);
        configure_pairs(42,6,1,2);
        if (hold) {
            CHECK(!pairUnit.unlocks && pairUnit.locked && gUnlockOwed, "hold keeps the register image locked");
            scriptedNowNs = gUnlockDueNs;
            tick_owed_unlock();
            enroll_restore_peer(false);
        }
        CHECK(pairUnit.unlocks == 1 && !pairUnit.locked, "exactly one immediate or deadline unlock");
        check_pair_trace(oracle, count, lineAndHP, true);
        check_unlock_pairs(&pairUnit, lineAndHP);
        /* Hardware, 2026-12-08: a Symphony that has just been switched on
           holds its first request for seconds. Readiness and identity probes
           sent before the card reads left its control endpoint dead. With a
           row, everything up to and including the card reads and the optical
           writes is exactly the v6 prefix. */
        unsigned prefix = 0;
        while (prefix < count && !(oracle[prefix].request == 0x31 && !oracle[prefix].read)) ++prefix;
        bool samePrefix = prefix < count;
        for (unsigned i = 0; samePrefix && i < prefix; ++i)
            samePrefix = pairUnit.trace[i].request == oracle[i].request &&
                pairUnit.trace[i].read == oracle[i].read && pairUnit.trace[i].index == oracle[i].index;
        CHECK(samePrefix, "no probe precedes the v6 start-up prefix on a unit with a saved row");
    }
}

/* Vary the v6 oracle for the scripted replies. The last four reads in the
   original trace are its readiness wait and three-transfer identity proof. */
static unsigned v6_fault_oracle(RestoreTransfer result[160], unsigned scenario,
                                uint64_t id, uint8_t card0)
{
    unsigned n = 0;
    const unsigned count = sizeof legacy / sizeof *legacy;
    for (unsigned i = 0; i < count - 5; ++i) {
        RestoreTransfer t = legacy[i];
        if (scenario == 2 && t.request == 0xdd) t.status = kIOReturnTimeout;
        if (t.request == 0xa1) {
            if ((scenario == 5 || scenario == 6) && t.index == scenario - 5)
                t.status = kIOReturnTimeout;
            else
                t.bytes[0] = t.index ? 1 : card0;
        }
        result[n++] = t;
    }
    if (scenario != 2) {
        bool expired = scenario == 7;
        /* v6 polls at 0, 40, ..., 1320 ms in its 1350 ms start budget. */
        RestoreTransfer ready = READ_ONE(0xdb, 0, expired ? 0 : 2);
        for (unsigned i = 0; i < (expired ? 34u : 1u); ++i) result[n++] = ready;
        RestoreTransfer identity = IDENTITY(0, (uint8_t)id);
        if (scenario == 3) {
            identity.status = kIOReturnTimeout;
            memset(identity.bytes, 0, sizeof identity.bytes);
        }
        result[n++] = identity;
        if (scenario != 3) {
            result[n++] = expired ? (RestoreTransfer)VERSION(7) : ready;
            result[n++] = identity;
        }
    }
    result[n++] = (RestoreTransfer)UNLOCK;
    return n;
}

static void uncertain_configure_matches_v6(void)
{
    ProtectedFile saved = read_pair_fixture();
    for (unsigned scenario = 0; scenario < 8; ++scenario) {
        uint64_t id = scenario == 0 ? 43 : scenario == 4 ? 0 : 42;
        unsigned card = scenario == 1 ? 7 : 6, ready = scenario == 7 ? 0 : 2;
        endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            if ((scenario == 2 && r->bRequest == 0xdd && *(uint8_t *)r->pData) ||
                (scenario == 3 && r->bRequest == 0xc0) ||
                ((scenario == 5 || scenario == 6) && r->bRequest == 0xa1 && r->wIndex == scenario-5))
                return EndTimeout;
            return EndNormal;
        };
        unlink(pairPath);
        configure_pairs(id,card,1,ready);
        RestoreTransfer oracle[160];
        unsigned count = v6_fault_oracle(oracle, scenario, id, card);
        check_pair_trace(oracle, count, 0, false);
        write_pair_fixture(&saved, sizeof saved);
        configure_pairs(id,card,1,ready);
        if (scenario == 3 || scenario == 4) {
            // Failed early identity/readiness adds those exact probes; v6's
            // entire late sequence still runs, in place, before unlock.
            RestoreTransfer expected[160];
            unsigned n = 0, late = 0, identity = 0;
            while (oracle[late].request != 0xdb) ++late;
            identity = late;
            while (oracle[identity].request != 0xc0) ++identity;
            for (unsigned i = 0; i < count; ++i) {
                /* The readiness probes come after the card reads, never
                   before them (a unit that has just been switched on). */
                if (oracle[i].request == 0x31 && oracle[i].bytes[0] == 32) {
                    for (unsigned j = late; j < identity; ++j) expected[n++] = oracle[j];
                    for (unsigned j = identity; j < count - 1; ++j) expected[n++] = oracle[j];
                }
                expected[n++] = oracle[i];
            }
            check_pair_trace(expected, n, 0, false);
        } else {
            check_pair_trace(oracle, count, 0, true);
        }
        check_unlock_pairs(&pairUnit, 0);
    }
    endpointFault = NULL;
}

static void hostile_file_matches_v6(void)
{
    ProtectedFile valid = read_pair_fixture();
    assert(!unlink(pairPath));
    configure_pairs(42,6,1,2);
    RestoreEndpoint baseline = pairUnit;
    char target[PATH_MAX];
    snprintf(target, sizeof target, "%s/target", gVolumeStateDirectory);
    for (unsigned kind = 0; kind < 10; ++kind) {
        ProtectedFile file = valid;
        if (kind == 2) ++file.version;
        if (kind == 9) file.rows[0].mask |= 1u << 8; // No outputs on the Mic Pre.
        if (kind == 3) file.rows[0].mask |= 1u << 18;
        CC_SHA256(&file, offsetof(ProtectedFile, checksum), file.checksum);
        if (kind == 4) file.checksum[0] ^= 1;
        write_pair_fixture(&file, kind == 0 ? sizeof file - 1 : sizeof file);
        if (kind == 1) assert(!truncate(pairPath, sizeof file + 1));
        if (kind == 5) assert(!chmod(pairPath,0644));
        wrongOwner = kind == 6;
        if (kind == 7) { assert(!rename(pairPath,target)); assert(!symlink(target,pairPath)); }
        if (kind == 8) { assert(!unlink(pairPath)); assert(!mkfifo(pairPath,0600)); }
        struct stat before, after;
        assert(!lstat(pairPath,&before));
        configure_pairs(42,6,1,2);
        check_pair_trace(baseline.trace, baseline.transfers, 0, false);
        assert(!lstat(pairPath,&after));
        CHECK(before.st_ino == after.st_ino && before.st_mode == after.st_mode && before.st_size == after.st_size &&
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec, "configure leaves hostile file untouched");
        wrongOwner = false;
        unlink(pairPath);
        if (kind == 7) assert(!unlink(target));
    }
    write_pair_fixture(&valid, sizeof valid);
}

static void hostile_metadata_is_replaced_on_publish(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,2);
    CHECK(!chmod(pairPath, 0644), "make the protection file metadata hostile");
    struct stat oldStat, newStat;
    CHECK(!lstat(pairPath, &oldStat), "stat the hostile protection file");
    CHECK(send_pairs(42,6,1,lineAndHP) == 0,
          "a signed publish replaces a wrong-mode file instead of failing forever");
    CHECK(!lstat(pairPath, &newStat) && newStat.st_ino != oldStat.st_ino &&
          (newStat.st_mode & 07777) == 0600,
          "replacement restores an atomic root-owned 0600 file");
    write_pair_fixture(&before, sizeof before);
}

static void set_protected_pairs_authority(void)
{
    configure_pairs(42,6,1,2);
    ProtectedFile before = read_pair_fixture();
    useFixtureRequirement = false;
    send_test_event(pair_request(42,6,1,2)); /* No authenticated sender on a local dictionary. */
    dispatch_sync(protected_file_queue(), ^{});
    CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == -1, "missing sender signature refused");
    check_same_file(&before);
    CHECK(send_pairs(42,6,1,2) == -1, "production requirement rejects locally signed sender");
    useFixtureRequirement = true;
    CHECK(send_pairs(43,6,1,2) == -1 && send_pairs(42,3,1,2) == -1 &&
          send_pairs(42,6,0,2) == -1 && send_pairs(42,6,1,1ull << 40) == -1,
          "identity, either card mismatch or high mask bit refused");
    xpc_object_t incomplete = test_restore_command("setProtectedPairs");
    xpc_dictionary_set_uint64(incomplete, "identity", 42);
    xpc_dictionary_set_uint64(incomplete, "card0", 6);
    xpc_dictionary_set_uint64(incomplete, "card1", 1);
    CHECK(send_pair_message(incomplete) == -1, "omitting the mask cannot clear a row");
    CHECK(send_pairs(42,262,1,1) == -1, "a wide card field is not truncated");
    scriptedUSBMissing = true;
    CHECK(send_pairs(42,6,1,2) == -1, "stale open handle after unplug is refused");
    scriptedUSBMissing = false;
    ++scriptedRegistryID;
    CHECK(send_pairs(42,6,1,2) == -1, "replacement enumeration awaiting configure is refused");
    --scriptedRegistryID;
    close_usb_device();
    CHECK(send_pairs(42,6,1,2) == -1, "no unit cannot add bits");
    check_same_file(&before);
    configure_pairs(42,6,1,2);
    diskFull = true;
    CHECK(send_pairs(42,6,1,2) == -1, "ENOSPC replies failure");
    diskFull = false;
    check_same_file(&before);
    renameFails = true;
    CHECK(send_pairs(42,6,1,2) == -1, "rename failure replies failure");
    renameFails = false;
    check_same_file(&before);
    configure_pairs(43,3,0,2);
    CHECK(send_pairs(43,3,0,2) == 0, "second unit with empty slot can save its own row");
    configure_pairs(42,6,1,2);
    CHECK(send_pairs(42,6,1,0) == 0, "mask zero removes own row");
    configure_pairs(42,6,1,2);
    check_unlock_pairs(&pairUnit, 0);
    CHECK(send_pairs(42,6,1,lineAndHP) == 0, "recreate row for recovery");
    configure_pairs(43,3,0,2);
    check_unlock_pairs(&pairUnit, 2);
}

typedef struct { unsigned card0, card1; uint32_t mask; size_t size; uint8_t bytes[PLAN_BYTE_LIMIT+1]; } TestPlan;

static uint64_t test_revision(void)
{
    send_test_event(test_restore_command("getWriteShadow"));
    return xpc_dictionary_get_uint64(testVolumeState, "planRevision");
}

static xpc_object_t test_plan_request(TestPlan *plan, uint64_t base, bool badDigest)
{
    xpc_object_t message = pair_request(71,plan->card0,plan->card1,plan->mask);
    uint8_t digest[32];
    CC_SHA256(plan->bytes, (CC_LONG)plan->size, digest);
    if (badDigest) digest[0] ^= 1;
    xpc_dictionary_set_data(message, "restorePlan", plan->bytes, plan->size);
    xpc_dictionary_set_data(message, "restoreDigest", digest, sizeof digest);
    xpc_dictionary_set_uint64(message, "baseRevision", base ? base : test_revision());
    return message;
}

static int publish_test_plan(TestPlan *plan, uint64_t base, bool badDigest)
{
    return send_pair_message(test_plan_request(plan,base,badDigest));
}

static TestPlan test_plan(const char *scenario)
{
    FILE *f = fopen(getenv("MAESTRO_TEST_PLANS"), "r");
    assert(f);
    char name[32], hex[2*PLAN_BYTE_LIMIT+1];
    TestPlan plan = {0};
    while (fscanf(f, "%31s %u %u %x %10240s", name, &plan.card0, &plan.card1, &plan.mask, hex) == 5) {
        if (strcmp(name, scenario)) continue;
        plan.size = strlen(hex)/2;
        for (size_t i = 0; i < plan.size; ++i) {
            unsigned byte;
            assert(sscanf(hex+2*i, "%2x", &byte) == 1);
            plan.bytes[i] = byte;
        }
        break;
    }
    fclose(f);
    assert(plan.size);
    return plan;
}

static void tick_replay(void)
{
    dispatch_sync(gQueue, ^{
        if (!nextReplay) return;
        if (scriptedNowNs < replayDue) scriptedNowNs = replayDue;
        dispatch_block_t step = nextReplay;
        nextReplay = NULL;
        step();
        Block_release(step);
    });
}

static void finish_replay(void)
{
    for (unsigned i = 0; nextReplay && i <= PLAN_RECORD_LIMIT; ++i) tick_replay();
    CHECK(!nextReplay,"finite deferred work");
}

static bool reports_applied(const TestPlan *p)
{
    finish_replay();
    send_test_event(test_restore_command("getWriteShadow"));
    size_t length = 0;
    const void *bytes = xpc_dictionary_get_data(testVolumeState, "appliedPlanDigest", &length);
    if (!bytes) return false;
    uint8_t digest[32];
    CC_SHA256(p->bytes, (CC_LONG)p->size, digest);
    CHECK(length == 32 && !memcmp(bytes, digest, 32) &&
          xpc_dictionary_get_uint64(testVolumeState, "appliedPlanConfigure") == gConfigureCount &&
          xpc_dictionary_get_uint64(testVolumeState, "silencedPairs") == 0, "R1 digest in current configure");
    return true;
}

static void known_headphones(void)
{
    gHeadphones = (HeadphoneBlock){.identity=71, .outputs={
        {.levelKnown=true, .attenuation=32, .muteKnown=true},
        {.levelKnown=true, .attenuation=24, .muteKnown=true}}};
}

static void restart_plan_store(void)
{
    if (gPlanRows) CFDictionaryRemoveAllValues(gPlanRows);
    gVolatileMaskCount = 0;
    dispatch_sync(protected_file_queue(), ^{ load_saved_plans(); });
}

static void enroll_test_plan(TestPlan *p)
{
    known_headphones();
    configure_pairs(71,p->card0,p->card1,2);
    scriptedNowNs += 150*NSEC_PER_MSEC;
    CHECK(!publish_test_plan(p, 0, false), "R1 signed publication accepted");
}

static int app_property(uint8_t op, uint16_t value, uint16_t index, const uint8_t *bytes, size_t length)
{
    xpc_object_t msg = test_restore_command("setProperty");
    xpc_dictionary_set_uint64(msg,"bRequest",op);
    xpc_dictionary_set_uint64(msg,"wValue",value);
    xpc_dictionary_set_uint64(msg,"wIndex",index);
    xpc_dictionary_set_data(msg,"data",bytes,length);
    send_test_event(msg);
    return (int)xpc_dictionary_get_int64(testVolumeState,"status");
}

static void interrupted_silence_survives_restart(void)
{
    TestPlan p = test_plan("line-and-hp");
    for (unsigned legacy = 0; legacy <= 1; ++legacy) {
        for (unsigned clear = 0; clear <= 1; ++clear) {
            configure_pairs(71,3,0,2);
            scriptedNowNs += 150*NSEC_PER_MSEC;
            if (legacy) CHECK(!send_pairs(71,3,0,p.mask),"shipping mask-only publish");
            else CHECK(!publish_test_plan(&p,0,false),"plan-aware publish");
            for (unsigned ch = 0; ch < 2; ++ch)
                CHECK(!app_property(0x31,0,0,(uint8_t[]){32+ch,64+ch},2),"pair is mixer-fed");
            for (unsigned ch = 0; ch < 2; ++ch)
                CHECK(!app_property(0x31,0,0,(uint8_t[]){32+ch,clear ? 0xff : 0xec},2),"restore silences pair");
            close_usb_device();  // App stopped before the final mixer routes.
            restart_plan_store();
            configure_pairs(71,3,0,2);
            ProtectedFile saved = read_pair_fixture();
            CHECK(protected_mask(&saved,71,(int[]){3,0}) & 1,"interrupted silence retained durable pair");
            CHECK(pairUnit.unlocks && pairUnit.atUnlock[32] == 236 && pairUnit.atUnlock[33] == 236,
                  "interrupted silence retained both channels at closed-app unlock");
        }
    }
}

static void first_restore_on_unidentified_unit(void)
{
    TestPlan p = test_plan("line-and-hp");
    ProtectedFile saved = read_pair_fixture();
    for (unsigned fault = 0; fault < 4; ++fault) {
        unlink(pairPath);
        restart_plan_store();
        bool shipping = fault == 0;
        if (shipping) enroll_restore_peer(true);
        if (fault == 3) endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            return r->bRequest == 0xa1 && r->wIndex == 1 ? EndTimeout : EndNormal;
        };
        configure_pairs(fault == 2 ? 0 : 71,3,0,2);
        endpointFault = NULL;
        scriptedNowNs += 3*NSEC_PER_SEC;
        CHECK(!identified_row(open_plan_key()),"fresh row is unconfirmed");
        send_test_event(test_restore_command("getWriteShadow"));
        // With no saved row the table left these four crosspoints direct.
        // The live app silences them before replaying its saved strips.
        for (unsigned ch = 0; ch < 4; ++ch) {
            uint8_t destination = ch < 2 ? 32+ch : 224+ch-2;
            CHECK(!app_property(0x31,0,0,(uint8_t[]){destination,0xec},2),"live restore silences mixer outputs first");
        }
        bool complete = true;
        for (size_t at = 0; at < p.size; at += 6+p.bytes[at+5]) {
            const uint8_t *r = p.bytes+at;
            complete = !app_property(r[0],r[1] | r[2]<<8,r[3] | r[4]<<8,r+6,r[5]);
            CHECK(complete,"first unidentified restore completes each recorded write");
            if (!complete) break;
        }
        CHECK(pairUnit.routes[32] == 64 && pairUnit.routes[33] == 65 &&
              pairUnit.routes[224] == 64 && pairUnit.routes[225] == 65,
              "first unidentified restore reaches line and headphone mixer registers");
        CHECK(!gOpenProtectedMask && access(pairPath,F_OK) != 0,"unidentified restore cannot create a row");
        if (shipping) {
            send_restore_release();
            if (complete) CHECK(!send_pairs(71,3,0,p.mask),"shipping app publishes after first restore");
            enroll_restore_peer(false);
        }
    }
    write_pair_fixture(&saved,sizeof saved);
    restart_plan_store();
}

static void speaker_mode_preserves_digital_shadow(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(71,3,0,2);
    CHECK(reports_applied(&p),"seed applied plan");
    CHECK(!app_property(0x25,0,0,(uint8_t[]){2},1),"app speaker mode reached helper");
    unsigned transfers = pairUnit.transfers;
    __block bool held = false;
    dispatch_sync(gQueue, ^{ CHECK(!set_property_write(0x34,0,(uint8_t[]){0},1,&held),"optical write succeeds"); });
    CHECK(held && pairUnit.transfers == transfers,
          "unchanged configured optical format is held after speaker mode");
    CHECK(!cached_plan(open_plan_key()) && gRouteShadow[32] == 64 && !reports_applied(&p),
          "known write discards the stored plan and the applied evidence, and preserves the route shadow");
    /* An older app's restore silences the mixer-fed pair and is interrupted:
       with the helper and handle still alive, the next launch must not skip. */
    configure_pairs(71,3,0,2);
    CHECK(!app_property(0xc2,0,0,(uint8_t[]){1},1) && gRouteShadow[32] < 0 &&
          !reports_applied(&p) && gDigitalShadow[0][0] == 0,"routing reset clears routes and applied only");
}

/* No port reset any more (2026-12-20): a unit that answers after a pause
   keeps its handle and what it holds, so nothing is replayed to it. */
static void retained_handle_kept_after_pause(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(71,3,0,2);
    finish_replay();
    scriptedNowNs += 5*NSEC_PER_SEC;
    unsigned opens = scriptedOpens;
    unsigned resets = scriptedResets;
    gLastRecoveryAttempt = 0;
    gUSBRegistryID = scriptedRegistryID;
    unsigned first = pairUnit.transfers;
    dispatch_sync(gQueue, ^{ CHECK(!try_recover_usb(true),"a pause recovered the open handle"); });
    CHECK(reports_applied(&p) && scriptedOpens == opens && scriptedResets == resets &&
          pairUnit.transfers == first + 1,"retained handle is asked once and nothing is replayed");
}

static int report_test_plan(TestPlan *p, uint64_t base, bool badDigest)
{
    xpc_object_t m = test_plan_request(p, base, badDigest);
    xpc_dictionary_set_bool(m, "unitHoldsPlan", true);
    return send_pair_message(m);
}

static void app_reports_held_plan(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_restore_peer(true);
    enroll_test_plan(&p);
    CHECK(!reports_applied(&p), "legacy publication alone gives no evidence");
    uint64_t base = test_revision();
    CHECK(!report_test_plan(&p,base,false) && reports_applied(&p), "same stored plan accepted as held");
    uint8_t digest[32];
    CC_SHA256(p.bytes, (CC_LONG)p.size, digest);
    unsigned transfers = pairUnit.transfers;
    xpc_object_t skip = test_restore_command("restoreSkipped");
    xpc_dictionary_set_data(skip, "digest", digest, sizeof digest);
    xpc_dictionary_set_uint64(skip, "configures", gConfigureCount);
    CHECK(!send_from_client(secondAppClient,skip) && pairUnit.transfers == transfers,
          "second signed peer acknowledges the app-held plan without a transfer");
    uint8_t fader = 30, route[] = {32,64};
    CHECK(!app_property(0xb0,1,0,&fader,1) && !reports_applied(&p), "fader clears app evidence");
    CHECK(report_test_plan(&p,base,false) == -4 && !reports_applied(&p), "stale report cannot restore evidence");
    useFixtureRequirement = false;
    CHECK(report_test_plan(&p,0,false) == -1 && !reports_applied(&p), "unsigned report refused");
    useFixtureRequirement = true;
    xpc_object_t mask = pair_request(71,3,0,p.mask);
    xpc_dictionary_set_bool(mask, "unitHoldsPlan", true);
    xpc_dictionary_set_uint64(mask,"baseRevision",test_revision());
    CHECK(!send_pair_message(mask) && !reports_applied(&p), "mask does not attest to a plan");
    CHECK(report_test_plan(&p,0,true) == -3 && !reports_applied(&p), "refused report gives no evidence");
    CHECK(!report_test_plan(&p,0,false) && reports_applied(&p), "fresh publish attests after an edit");
    CHECK(!app_property(0x31,0,0,route,2) && !reports_applied(&p), "route clears app evidence");
    CHECK(!report_test_plan(&p,0,false) && reports_applied(&p), "fresh report after route");
    base = test_revision();
    configure_pairs(71,3,0,2);
    CHECK(!reports_applied(&p), "new configure forgets evidence while app enrolled");
    CHECK(report_test_plan(&p,base,false) == -4 && !reports_applied(&p), "pre-configure report is stale");
    enroll_restore_peer(false);
}

static void app_report_respects_configure_and_replay(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(71,3,0,2);
    for (unsigned step = 0; step < 2; ++step) {
        if (step) tick_replay();
        CHECK(!report_test_plan(&p,0,false), "identical publication accepted during replay");
        send_test_event(test_restore_command("getWriteShadow"));
        CHECK(!strcmp(xpc_dictionary_get_string(testVolumeState,"replayState"), step ? "running" : "pending") &&
              !xpc_dictionary_get_value(testVolumeState,"appliedPlanDigest"), "only the replay can finish its work");
    }
    finish_replay();
    enroll_restore_peer(true);
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        return r->bRequest == 0x31 && *(uint8_t *)r->pData == 32 ? EndShort : EndNormal;
    };
    configure_pairs(71,3,0,2);
    endpointFault = NULL;
    CHECK(!report_test_plan(&p,0,false) && !reports_applied(&p), "short route table cannot support a report");
    CHECK(!send_pairs(71,3,0,p.mask | 2), "add protection for Line 3-4");
    configure_pairs(71,3,0,2);
    CHECK(!send_intersect_pairs(71,3,0,p.mask), "narrow stored mask after configure");
    CHECK(!report_test_plan(&p,0,false), "publish plan routing Line 1-2 and headphones");
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(xpc_dictionary_get_value(testVolumeState,"appliedPlanDigest") &&
          xpc_dictionary_get_uint64(testVolumeState,"silencedPairs") == 2,
          "held report leaves unrouted Line 3-4 marked silent");
    uint64_t base = test_revision();
    close_usb_device();
    restart_plan_store();
    configure_pairs(71,3,0,2);
    CHECK(report_test_plan(&p,base,false) == -4 && !reports_applied(&p), "restart loses evidence and rejects old revision");
    enroll_restore_peer(false);
}

static void deferred_replay_and_invalidation(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(71,3,0,2);
    check_unlock_pairs(&pairUnit,p.mask);
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(!gAppliedConfigure, "configure returns unlocked before first replay record");
    const char *status = xpc_dictionary_get_string(testVolumeState,"replayState");
    CHECK(status && !strcmp(status,"pending"), "warm replug reports pending");
    dispatch_block_t obsolete = Block_copy(nextReplay);
    dispatch_sync(gQueue, ^{ configure_fpga_routing(); });
    unsigned configured = pairUnit.transfers;
    dispatch_sync(gQueue, obsolete);
    Block_release(obsolete);
    CHECK(pairUnit.transfers == configured && gReplayActive,"obsolete callback cannot write into new configure");
    uint8_t reset = 1;
    dispatch_sync(gQueue, ^{ usb_vendor_write(0xc2,0,(void *)&reset,1); });
    CHECK(!cached_plan(open_plan_key()) && !reports_applied(&p), "firmware reset discards pending or applied plan");
    CHECK(!publish_test_plan(&p,0,false), "reseed after reset");
    uint64_t old = test_revision();
    TestPlan bad = p;
    bad.mask |= 2;
    CHECK(publish_test_plan(&bad,old,true) == -3, "refusal commits grown mask");
    CHECK(publish_test_plan(&p,old,false) == -4, "older client cannot overwrite refusal");
    CHECK(!send_pairs(71,3,0,p.mask), "legacy mask accepted as union");
    configure_pairs(71,3,0,2);
    check_unlock_pairs(&pairUnit,bad.mask);
}

static void failed_first_plan_preserves_startup(void)
{
    ProtectedFile saved = read_pair_fixture();
    assert(!unlink(pairPath));
    TestPlan p = test_plan("both-mixers");
    configure_pairs(71,p.card0,p.card1,2);
    CHECK(!send_pairs(71,p.card0,p.card1,p.mask), "R2 mask-only control");
    configure_pairs(71,p.card0,p.card1,2);
    RestoreEndpoint baseline = pairUnit;
    configure_pairs(72,p.card0,p.card1,2);
    RestoreEndpoint other = pairUnit;
    assert(!unlink(pairPath));
    configure_pairs(71,p.card0,p.card1,2);
    diskFull = true;
    CHECK(publish_test_plan(&p,0,false) == -1, "R2 first save fails before disk enrollment");
    diskFull = false;
    configure_pairs(72,p.card0,p.card1,2);
    check_pair_trace(other.trace, other.transfers, 0, false);
    check_unlock_pairs(&pairUnit, 0);
    configure_pairs(71,p.card0,p.card1,2);
    check_pair_trace(baseline.trace, baseline.transfers, 0, false);
    check_unlock_pairs(&pairUnit, p.mask);
    CHECK(!reports_applied(&p), "R2 volatile mask follows exactly the existing saved-row startup trace");
    CHECK(!publish_test_plan(&p,0,false), "R2 successful retry enrolls the row");
    write_pair_fixture(&saved, sizeof saved);
}

/* Capture the daemon's actual diagnostic across the device queue turn. */
static bool logged_during(const char *expected, dispatch_block_t operation)
{
    FILE *capture = tmpfile();
    int original = dup(STDERR_FILENO);
    assert(capture && original >= 0 && dup2(fileno(capture),STDERR_FILENO) >= 0);
    operation();
    fflush(stderr);
    assert(dup2(original,STDERR_FILENO) >= 0);
    close(original);
    rewind(capture);
    char line[1024];
    bool match = false;
    while (fgets(line,sizeof line,capture)) {
        fputs(line,stderr);
        if (strstr(line,expected)) match = true;
    }
    fclose(capture);
    return match;
}

static void replay_recorded_states(void)
{
    const char *scenarios[] = {"line-and-hp", "both-mixers", "speaker-sets"};
    for (unsigned scenario = 0; scenario < 3; ++scenario) {
        TestPlan p = test_plan(scenarios[scenario]);
        configure_pairs(71,p.card0,p.card1,2);
        send_pairs(71,p.card0,p.card1,0);
        enroll_test_plan(&p);
        known_headphones();
        unsigned readsBefore = planAttributeReads;
        uint64_t wallStart = scriptedNowNs;
        configure_pairs(71,p.card0,p.card1,2);
        unsigned first = pairUnit.transfers;
        check_unlock_pairs(&pairUnit,p.mask);
        unsigned expectedHeld = 0, records = 0;
        for (size_t at = 0; at < p.size; at += 6+p.bytes[at+5]) {
            const uint8_t *r = p.bytes+at;
            ++records;
            if (r[0] == 0x31 && r[5] == 2 && plan_output_channel(r[6]) >= 0 &&
                pairUnit.atUnlock[r[6]] == r[7]) ++expectedHeld;
        }
        char counts[96];
        snprintf(counts,sizeof counts,": %u writes, %u already held in ",records-expectedHeld,expectedHeld);
        CHECK(logged_during(counts, ^{ finish_replay(); }),"applied log counts submitted and held records");
        uint64_t elapsed = scriptedNowNs - wallStart;
        CHECK(planAttributeReads == readsBefore, "configure performed zero plan attribute reads");
        CHECK(reports_applied(&p), "R1 production configure applied the app recording");
        uint8_t digest[32];
        CC_SHA256(p.bytes,(CC_LONG)p.size,digest);
        for (unsigned prior = 0; prior < 2; ++prior) {
            xpc_object_t skipped = test_restore_command("restoreSkipped");
            xpc_dictionary_set_data(skipped,"digest",digest,sizeof digest);
            xpc_dictionary_set_uint64(skipped,"configures",gConfigureCount-prior);
            CHECK(send_pair_message(skipped) == (prior ? -1 : 0),
                  "R5 signed skip acknowledgement belongs to this exact replay");
        }
        fprintf(stderr,"Recorded %s: %u writes, %u already held; scripted configure including replay %.3f ms\n",
                scenarios[scenario],records-expectedHeld,expectedHeld,(double)elapsed/NSEC_PER_MSEC);
        CHECK(first+records-expectedHeld == pairUnit.transfers && pairUnit.submittedAt[first] >= wallStart+3*NSEC_PER_SEC,
              "only the app records absent from the configure table go on the wire after settle");
        for (unsigned i = first; i < pairUnit.transfers; ++i) {
            RestoreTransfer t = pairUnit.trace[i];
            int channel = plan_output_channel(t.bytes[0]);
            if (t.request == 0x31 && channel >= 0)
                CHECK((p.mask >> (channel/2)) & 1,"no replay route to an unprotected output");
        }
        bool table = false, headphones = false;
        for (unsigned i = 0; i < first; ++i) {
            RestoreTransfer t = pairUnit.trace[i];
            if (!t.read && t.request == 0x31 && t.bytes[0] == 227) table = true;
            if (table && !t.read && t.request == 0x23 && t.bytes[0] == 32) headphones = true;
        }
        CHECK(table && pairUnit.trace[first-1].request == 0xdd &&
              !pairUnit.trace[first-1].bytes[0], "R1 after direct table, after unlock");
        CHECK(headphones && gHeadphoneLevelVerified[0], "R1 saved headphone attenuation completed before first plan write");
        for (size_t at = 0; at < p.size;) {
            const uint8_t *r = p.bytes+at;
            if (r[0] == 0x31) {
                for (unsigned i = 0; i < r[5]; i += 2)
                    CHECK(pairUnit.routes[r[6+i]] == r[7+i],"final route register equals app restore");
                if (r[5] == 2 && plan_output_channel(r[6]) >= 0 && pairUnit.atUnlock[r[6]] == r[7]) {
                    at += 6+r[5];
                    continue;
                }
            }
            RestoreTransfer t = pairUnit.trace[first++];
            CHECK(!t.read && !t.status && t.request == r[0] && pairUnit.values[first-1] == (r[1] | r[2]<<8) &&
                  t.index == (r[3] | r[4]<<8) && t.length == r[5] && !memcmp(r+6,t.bytes,r[5]),
                  "R1 every actual configure write equals the real AppState recording");
            at += 6+r[5];
            if (at < p.size) {
                unsigned gap = r[0] >= 0xb0 && r[0] <= 0xb3 ? 5 : 25;
                CHECK(pairUnit.submittedAt[first] - pairUnit.submittedAt[first-1] == gap*NSEC_PER_MSEC,
                      "each ordinary replay request waited for its inter-write gap");
            }
        }
    }
}

static void expect_silent_plan(TestPlan *p, RestoreEndpoint *baseline)
{
    configure_pairs(71,3,0,2);
    CHECK(!reports_applied(p), "R2/R4 no stale applied digest");
    check_pair_trace(baseline->trace, baseline->transfers, 0, false);
    check_unlock_pairs(&pairUnit, p->mask);
}

static void plan_publication_and_atomicity(void)
{
    TestPlan p = test_plan("line-and-hp");
    configure_pairs(71,3,0,2);
    scriptedNowNs += 150*NSEC_PER_MSEC;
    CHECK(!send_pairs(71,3,0,p.mask), "R2 mask-only baseline");
    configure_pairs(71,3,0,2);
    RestoreEndpoint baseline = pairUnit;
    TestPlan quieter = p;
    for (size_t at = 0; at < p.size; at += 6+p.bytes[at+5])
        if (p.bytes[at] == 0xb0 && p.bytes[at+3] == 32) quieter.bytes[at+6] = 28;
    for (unsigned fault = 0; fault < 5; ++fault) {
        CHECK(!publish_test_plan(&p,0,false), "seed louder plan");
        diskFull = fault == 0;
        renameFails = fault == 1 || fault >= 3;
        failPlanSync = fault == 2;
        failPlanRemove = fault >= 3;
        failPlanTruncate = fault == 4;
        CHECK(publish_test_plan(&quieter,0,false) == -1, "storage failed");
        diskFull = renameFails = failPlanSync = failPlanRemove = failPlanTruncate = false;
        expect_silent_plan(&p,&baseline);
        int fd = open(pairPath,O_RDONLY);
        PlanImage image;
        bool stored = false;
        for (unsigned slot = 0; slot < PLAN_SLOTS; ++slot)
            if (read_slot_plan(fd,slot,&image,NULL) > 0 && image.row.identity == 71 && image.row.cards[1] == 0) stored = true;
        close(fd);
        CHECK(stored == (fault == 4), "old plan removed or truncated except double disk failure");
    }
    CHECK(!publish_test_plan(&p,0,false), "seed plan for old app");
    uint64_t earlier = test_revision();
    CHECK(earlier != 0, "helper returns row revision");
    xpc_object_t mixer = test_restore_command("setMixerParam");
    xpc_dictionary_set_uint64(mixer,"usbCmd",0xb0);
    xpc_dictionary_set_uint64(mixer,"mixer",1);
    xpc_dictionary_set_uint64(mixer,"channel",32);
    xpc_dictionary_set_uint64(mixer,"value",28);
    useFixtureRequirement = false;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) { return r->bRequest == 0xb0 ? EndTimeout : EndNormal; };
    send_test_event(xpc_retain(mixer));
    CHECK(xpc_dictionary_get_int64(testVolumeState,"status") != 0,"dedicated mixer reply carries the physical failure");
    endpointFault = NULL;
    send_test_event(mixer);   // Old app quits immediately, no publication.
    dispatch_sync(gQueue, ^{});
    useFixtureRequirement = true;
    CHECK(test_revision() != earlier, "old app mixer write advanced revision");
    restart_plan_store();
    expect_silent_plan(&p,&baseline);
    earlier = test_revision();
    CHECK(!send_from_client(secondAppClient,test_plan_request(&quieter,0,false)), "second app published its plan");
    CHECK(publish_test_plan(&p,earlier,false) == -4, "delayed older app refused as stale");
    configure_pairs(71,3,0,2);
    CHECK(reports_applied(&quieter), "stale publication left newer plan intact");
    CHECK(!send_pairs(71,3,0,p.mask), "retain the mask while the first plan is being recorded");
    earlier = test_revision();
    configure_pairs(0,3,0,2);
    CHECK(!gUnitIdentity, "the intervening configure could not identify the unit");
    uint8_t quiet = 28;
    xpc_object_t edit = test_restore_command("setProperty");
    xpc_dictionary_set_uint64(edit,"bRequest",0xb0);
    xpc_dictionary_set_uint64(edit,"wValue",1);
    xpc_dictionary_set_uint64(edit,"wIndex",32);
    xpc_dictionary_set_data(edit,"data",&quiet,1);
    send_test_event(edit);
    configure_pairs(71,3,0,2);
    CHECK(publish_test_plan(&p,earlier,false) == -4,
          "unidentified hardware write invalidated the pending first publication");
    for (unsigned restart = 0; restart < 2; ++restart) {
        if (restart) CHECK(!send_intersect_pairs(71,3,0,p.mask), "clear extra pair for independent restart case");
        CHECK(!publish_test_plan(&p,0,false), "enroll before new mixer route");
        uint8_t route[] = {34,64,35,65};
        xpc_object_t m = test_restore_command("setProperty");
        xpc_dictionary_set_uint64(m,"bRequest",0x31);
        xpc_dictionary_set_data(m,"data",route,sizeof route);
        send_test_event(m);
        if (restart) restart_plan_store();
        configure_pairs(71,3,0,2);
        check_unlock_pairs(&pairUnit,p.mask | 2);
        CHECK(!reports_applied(&p), "new mixer pair protected before any publish");
    }
    TestPlan grown = p;
    grown.mask |= 4;
    CHECK(publish_test_plan(&grown,0,true) == -3, "bad plan distinct refusal");
    restart_plan_store();
    configure_pairs(71,3,0,2);
    check_unlock_pairs(&pairUnit,grown.mask | 2);
    CHECK(!send_intersect_pairs(71,3,0,p.mask), "current revision can narrow after refusal");
    CHECK(!publish_test_plan(&p,0,false), "reseed for unsigned discard");
    xpc_object_t discard = pair_request(71,3,0,0);
    xpc_dictionary_set_string(discard,"command","discardPlan");
    useFixtureRequirement = false;
    CHECK(send_pair_message(discard) == -1, "unsigned discard refused");
    useFixtureRequirement = true;
    configure_pairs(71,3,0,2);
    CHECK(reports_applied(&p), "unsigned discard preserved plan");
    // A discard reports a disk failure while retaining the process-local
    // inhibition. Retrying after the disk recovers must remove the old image.
    failPlanRemove = failPlanTruncate = true;
    discard = pair_request(71,3,0,0);
    xpc_dictionary_set_string(discard,"command","discardPlan");
    CHECK(send_pair_message(discard) == -1, "offline discard reports double disk failure");
    failPlanRemove = failPlanTruncate = false;
    configure_pairs(71,3,0,2);
    CHECK(!reports_applied(&p), "double failure inhibits this process");
    discard = pair_request(71,3,0,0);
    xpc_dictionary_set_string(discard,"command","discardPlan");
    CHECK(!send_pair_message(discard), "offline discard retries disk cleanup");
    restart_plan_store();
    configure_pairs(71,3,0,2);
    CHECK(!reports_applied(&p), "disk cleanup survives restart");
    CHECK(!publish_test_plan(&p,0,false), "resave after discard");
    configure_pairs(71,3,0,2);
    // No identical publish can clear an applied digest, advance its
    // revision or require a temporary inode.
    uint64_t sameBase = test_revision();
    diskFull = true;
    CHECK(!publish_test_plan(&p,sameBase,false), "identical recording needs no disk transaction");
    diskFull = false;
    CHECK(test_revision() == sameBase && reports_applied(&p), "unchanged publish preserves applied and revision");
    restart_plan_store();
    configure_pairs(71,3,0,2);
    CHECK(reports_applied(&p) && test_revision() != sameBase,
          "fresh process restores valid disk plan with a new revision");
    close_usb_device();
    discard = pair_request(71,3,0,0);
    xpc_dictionary_set_string(discard,"command","discardPlan");
    CHECK(!send_pair_message(discard), "signed disconnected discard accepted");
    restart_plan_store();
    configure_pairs(71,3,0,2);
    CHECK(!reports_applied(&p), "disconnected discard survives restart");
    check_unlock_pairs(&pairUnit,p.mask);
    /* These early writes leave the crosspoints/gates silent: a blanket
       rejection of selector or mask writes before the mixer would be wrong. */
    const uint8_t early[][7] = {
        {0x54,0,0,0,0,1,0x21}, {0xe9,0,0,0,0,1,0}, {0xe9,0,0,0,0,1,1}
    };
    for (unsigned i = 0; i < sizeof early / sizeof *early; ++i) {
        TestPlan safe = p;
        memmove(safe.bytes+7,safe.bytes,safe.size);
        memcpy(safe.bytes,early[i],7);
        safe.size += 7;
        CHECK(!publish_test_plan(&safe,0,false), "R4 early non-audible selector or set accepted");
        configure_pairs(71,3,0,2);
        CHECK(reports_applied(&safe), "R4 safe early selector passes both admissions");
    }
    useFixtureRequirement = false;
    CHECK(publish_test_plan(&p,0,false) == -1, "R2 unsigned plan refused");
    useFixtureRequirement = true;
    for (unsigned mutation = 0; mutation < 11; ++mutation) {

        TestPlan bad = p;
        if (mutation == 0) { bad.bytes[6] = 32; bad.bytes[7] = 64; }
        if (mutation == 1) bad.bytes[0] = 0xdd;
        if (mutation == 2) bad.bytes[1] = 255;
        if (mutation == 3) bad.size = PLAN_BYTE_LIMIT+1;
        if (mutation == 4) { bad.bytes[6] = 32; bad.bytes[7] = 192; }
        if (mutation >= 5 && mutation <= 7) {
            const uint8_t lateLevel[] = {(uint8_t)(mutation == 5 ? 0x25 : mutation == 6 ? 0xe9 : 0xe7),0,0,0,0,1,0};
            memcpy(bad.bytes+bad.size,lateLevel,sizeof lateLevel);
            bad.size += sizeof lateLevel;
        }
        if (mutation == 10) {
            uint8_t detour[] = {0x31,0,0,0,0,2,34,198, 0x31,0,0,0,0,2,34,194};
            memmove(bad.bytes+sizeof detour,bad.bytes,bad.size);
            memcpy(bad.bytes,detour,sizeof detour);
            bad.size += sizeof detour;
        }
        if (mutation == 9) bad.bytes[7] = 0xff;
        if (mutation == 8) {
            // Structurally framed and in order, but missing Mix 1 strip zero's fader.
            for (size_t at = 0; at < bad.size; at += 6+bad.bytes[at+5])
                if (bad.bytes[at] == 0xb0) {
                    memmove(bad.bytes+at,bad.bytes+at+7,bad.size-at-7); bad.size -= 7; break;
                }
        }
        CHECK(!publish_test_plan(&p,0,false), "R4 seed good plan");
        CHECK(publish_test_plan(&bad,0,false) == -3, "R4 reject malformed whole plan");
        expect_silent_plan(&p,&baseline);
        int fd = open(pairPath,O_RDWR);
        assert(fd >= 0);
        PlanImage image = {.version=1, .row={71,{3,0},p.mask}};
        memcpy(image.bytes,bad.bytes,bad.size > PLAN_BYTE_LIMIT ? PLAN_BYTE_LIMIT : bad.size);
        CC_SHA256(bad.bytes,(CC_LONG)bad.size,image.digest);
        CC_SHA256(&image,offsetof(PlanImage,checksum),image.checksum);
        /* Clear the volatile rejection by an ordinary mask-only publication:
           rejection on the next boot must come from the disk bytes. */
        close(fd);
        CHECK(!send_pairs(71,3,0,p.mask), "R4 mask-only reenrollment");
        fd = open(pairPath,O_RDWR);
        assert(fd >= 0);
        if (bad.size > PLAN_BYTE_LIMIT) {
            uint8_t oversize[sizeof image+1] = {0};
            memcpy(oversize,&image,sizeof image);
            char name[64]; plan_attribute(0,name);
            assert(!fsetxattr(fd,name,oversize,sizeof oversize,0,0));
        } else assert(!put_slot_plan(fd,0,&image,plan_header_size()+bad.size));
        close(fd);
        restart_plan_store();
        expect_silent_plan(&p,&baseline);
    }
}

static void replay_uncertainty_matches_mask_only(void)
{
    TestPlan p = test_plan("line-and-hp");
    ProtectedFile prior = read_pair_fixture();
    assert(!unlink(pairPath));
    restart_plan_store();
    /* Hashes from 0.9.44 (4bd03ed), with the same scripted endpoint. */
    static const char *golden[] = {
        "74cb6fad7695b01984f7237a9c173994b22f154f64b5376d995ae651df3089dc",
        "bc51db0d788a261402967d408e7cd71796075ac572b4421ff76c9fa3ac1d4e6c",
        "21eb13aa46368e8fc83b9bd6702781515642d70fdab818e0f067bd94c53a31dc",
        "32db48792ae18e72ad5efd3db59346654156a81884d279aaf8c2df429cebdc2c",
        "10f2d5b63865c192fb8ed08ae42e884a706b72eedb83f8da4583c75e4389c2f1",
        "e6e182a5959e79a8f1280538e67607b3eb5d07c8e88e48ed4e2db884593d34b5",
        "ba7c6d4f1a3bce0f892eaf5e9f6225c43465b62fa25f8ff4e23f7af81830e0c0",
        "afc339736ffcdae8b30c9a14004ac027546c79f4fa948be5ea63991348435159",
        "278dc891b45f7ae8b6ec17eaec68c3a06ecdac93be31096eb4443672b785f50e",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "90fc85bb4016755fe34159fdeb54a581d1531df77fa6cb25ce23378d8ffa9c46",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "241d550552aaba136a76b78f3c0ed89776b9c5a8778b8ea61357956f0521cd3c",
        "c903d903929ea7fb4639ebe07a7b334e739a0eb5163264172a24595f39df6484",
        "a048f0054d3251abbe58debfa70be0401ee6245e1b3787c67b7b2dedf8cd6029",
        "a838379485e38c4aea31e9aa6cf7c96733f351164db973cec60188d2d8afd9bb",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "88a813a739a4000da764780b1e3f97f0670f6f55a2f829648270f5444ce9b95f",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "9f5b3926243af0a002b10f6291e545643cf82f73613184de4f02df9c3dc71225",
        "3892de944397c87bf89be961a8b3e02b4927b231eaad1588f14d0fe41be066a2",
        "206e2b1c1c8df0156f40eae20e456ed5f45da1ea4086830c3588fb3cfc5bd9f2",
        "c76132c3adf5dee5446dd26be6cbcd2d5141b94b36764f7406a483c7e87574f2",
        "8274e1ba0dc09814b2a81b950497cc1781896e6e242e638d67694222e0e5fe9e",
        "95eff90240198535946e1f93249f17b7d6313b71565bcae3c1d9cd3ad900d912",
    };
    for (unsigned fault = 0; fault < sizeof golden / sizeof *golden; ++fault) {
        unsigned startup = fault < 4 ? (unsigned[]){0,1,3,4}[fault] : 2;
        uint64_t identity = fault == 4 ? 72 : 71;
        int secondary = fault == 5 ? 4 : 0;

        {
            configure_pairs(71,3,0,2);
            scriptedNowNs += 150*NSEC_PER_MSEC;
            CHECK(!publish_test_plan(&p,0,false), "seed recording");
            known_headphones();
            if (fault == 15) configure_pairs(72,3,0,2); // swaps out A's headphone evidence
            __block unsigned resets = 0;
            if (fault == 21) enroll_restore_peer(true);
            __block bool firstRead = true;
            endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
                if (fault == 20 && firstRead && r->bmRequestType == 0xc0) {
                    scriptedNowNs += 3400*NSEC_PER_MSEC;
                    firstRead = false;
                }
                if (fault == 17 && r->bRequest == 0xdd && !*(uint8_t *)r->pData) return EndShort;
                if (fault == 18 && r->bRequest == 0xdd && !*(uint8_t *)r->pData) return EndTimeout;
                if (fault == 10 && r->bRequest == 0xdd && *(uint8_t *)r->pData) return EndShort;
                if (fault == 11 && r->bRequest == VCMD_SPEAKER_VOL) return EndShort;
                if (fault == 12 && r->bRequest == VCMD_SPEAKER_MUTE) return EndShort;
                if (fault == 22 && r->bRequest == 0x23 && r->wIndex == 0) return EndTimeout;
                if (fault == 23 && r->bRequest == 0x24 && r->wIndex == 0) return EndTimeout;
                if (fault == 24 && r->bRequest == 0xdd && *(uint8_t *)r->pData) return EndTimeout;
                if (fault == 25 && r->bRequest == VCMD_SPEAKER_VOL) return EndTimeout;
                if (fault == 26 && r->bRequest == VCMD_SPEAKER_MUTE) return EndTimeout;
                if (fault == 13 && r->bRequest == 0x24 && r->wIndex == 1) return EndTimeout;
                if (fault == 14 && r->bRequest == 0x23 && r->wIndex == 1) return EndTimeout;
                if (fault == 16 && r->bRequest == 0xdb && ++resets == 2) endpoint->startup = 3;
                if (fault == 6 && r->bRequest == 0x31 && *(uint8_t *)r->pData == 32) return EndTimeout;
                if (fault == 7 && r->bmRequestType == 0x40 && r->bRequest == 0x23) return EndTimeout;
                if (fault == 8 && r->bRequest == 0xc0) return EndTimeout;
                if (fault == 9 && r->bRequest == 0x31 && *(uint8_t *)r->pData == 32) return EndShort;
                return EndNormal;
            };
            uint64_t opened = scriptedNowNs;
            static const char *const gate[] = {
                "readiness", "readiness", "readiness", "readiness", "identity or cards", "identity or cards",
                "route table write", "headphone 1 level", "identity or cards", "route table length", "lock",
                "speaker protection", "speaker protection", "headphone 2 mute", "headphone 2 level",
                "headphone 1 level", "identity readiness", "unlock", "unlock", NULL, NULL,
                "app enrolled", "headphone 1 level", "headphone 1 mute", "lock", NULL, "speaker protection"
            };
            if (gate[fault]) {
                char expected[96];
                snprintf(expected,sizeof expected,"Restore plan not replayed: %s\n",gate[fault]);
                CHECK(logged_during(expected, ^{ configure_pairs(identity,3,secondary,startup); }),expected);
            } else configure_pairs(identity,3,secondary,startup);
            endpointFault = NULL;
            if (fault == 21) {
                CHECK(gUnlockOwed && !pairUnit.unlocks,"enrolled configure holds the unlock");
                scriptedNowNs = gUnlockDueNs;
                tick_owed_unlock();
                enroll_restore_peer(false);
            }
            unsigned n = pairUnit.transfers;
            CC_SHA256_CTX hash;
            CC_SHA256_Init(&hash);
            for (unsigned i = 0; i < n; ++i) {
                RestoreTransfer t = pairUnit.trace[i];
                const uint16_t setup[] = {t.read,t.request,pairUnit.values[i],t.index,t.length};
                CC_SHA256_Update(&hash,setup,sizeof setup);
                CC_SHA256_Update(&hash,t.bytes,t.length);
                CC_SHA256_Update(&hash,&t.status,sizeof t.status);
            }
            CC_SHA256_Update(&hash,gRouteShadow,sizeof gRouteShadow);
            CC_SHA256_Update(&hash,gDigitalShadow,sizeof gDigitalShadow);
            uint8_t digest[32];
            CC_SHA256_Final(digest,&hash);
            char hex[65];
            for (unsigned i = 0; i < sizeof digest; ++i) snprintf(hex+2*i,3,"%02x",digest[i]);
            CHECK(!strcmp(hex,golden[fault]),"configure bytes, results and shadows equal shipped 0.9.44");
            bool eligible = fault == 19 || fault == 20;
            CHECK(reports_applied(&p) == eligible,"only settled, unlocked, verified units replay");
            if (eligible) {
                CHECK(pairUnit.submittedAt[n] >= opened+3*NSEC_PER_SEC && pairUnit.unlocks == 1,
                      "first deferred write follows settle and unlock");
                CHECK(pairUnit.trace[n-1].request == 0xdd,"last configure transfer unlocks");
            } else CHECK(n == pairUnit.transfers,"veto schedules no writes");
        }
    }
    gHeadphones = (HeadphoneBlock){0};
    assert(!unlink(pairPath));
    write_pair_fixture(&prior,sizeof prior);
    restart_plan_store();
}

static void replay_power_cache_and_mask_gates(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    gPowerLockRequested = true;
    CHECK(logged_during("Restore plan not replayed: power lock\n", ^{ configure_pairs(71,3,0,2); }) &&
          !reports_applied(&p),"power lock veto logged");
    gPowerLockRequested = false;
    gPlanCacheComplete = false;
    CHECK(logged_during("Restore plan not replayed: plan cache incomplete\n", ^{ configure_pairs(71,3,0,2); }) &&
          !reports_applied(&p),"incomplete cache veto logged");
    restart_plan_store();
    PlanRowState *state = plan_row(open_plan_key());
    set_additional_mask(state,2);
    CHECK(logged_during("Restore plan not replayed: protected mask\n", ^{ configure_pairs(71,3,0,2); }) &&
          !reports_applied(&p),"mask mismatch veto logged");
    set_additional_mask(state,0);
}

static void replay_prefix_failures(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(71,3,0,2);
    unsigned first = pairUnit.transfers;
    finish_replay();
    RestoreEndpoint success = pairUnit;
    unsigned records = success.transfers-first;
    CHECK(records > 1,"recording sent after unlock");
    for (unsigned fault = 0; fault < 7; ++fault) {
        unsigned stop = first + (fault == 0 ? 0 : fault == 2 ? records-2 : records/2);
        configure_pairs(71,3,0,2);
        endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            (void)r;
            if (fault == 5) scriptedNowNs += 20*NSEC_PER_MSEC;
            if (pairUnit.transfers-1 != stop || fault >= 3) return EndNormal;
            return fault == 1 ? EndUnplug : EndShort;
        };
        tick_replay();
        if (fault == 3) enroll_restore_peer(true);
        if (fault == 4) dispatch_sync(gQueue, ^{ set_power_lock(true); });
        if (fault == 6) dispatch_sync(gQueue, ^{ close_usb_device(); });
        finish_replay();
        endpointFault = NULL;
        CHECK(reports_applied(&p) == (fault == 5), "only the slow successful run applies");
        if (fault < 3) CHECK(pairUnit.transfers == stop+1,"stopped at first failed request");
        if (fault == 3) enroll_restore_peer(false);
        if (fault == 4) dispatch_sync(gQueue, ^{ set_power_lock(false); });
    }
}

static void stale_app_write_keeps_replacement_plan(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(42,6,1,2);
    __block RestoreEndpoint other = {.unit=71,.cards={3,0},.startup=2};
    __block unsigned edits = 0;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        if (r->bRequest == 0xb0 && ++edits == 1) {
            endpoint = &other;
            known_headphones();
            return EndUnplug;
        }
        return EndNormal;
    };
    gLastRecoveryAttempt = 0;
    __block int err;
    dispatch_sync(gQueue, ^{
        uint8_t level = 12;
        err = set_property_write(0xb0,1u<<16,&level,1,&(bool){false});
    });
    CHECK(err && edits == 1 && gUnitIdentity == 71,"app edit never retried against replacement");
    endpointFault = NULL;
    CHECK(reports_applied(&p),"replacement retains and applies its own plan");
    // Reset recovery reconstitutes the configure shadows before the retry.
    edits = 0;
    gLastRecoveryAttempt = 0;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        return r->bRequest == 0xc2 && ++edits == 1 ? EndUnplug : EndNormal;
    };
    dispatch_sync(gQueue, ^{
        uint8_t reset = 1;
        err = usb_vendor_write(0xc2,0,&reset,1);
    });
    endpointFault = NULL;
    CHECK(!err && edits == 2 && gRouteShadow[32] < 0 && gDigitalShadow[0][0] == 0,
          "successful same-unit reset retry clears routes and preserves the configured optical format");
}

static void discard_all_card_rows(void)
{
    TestPlan a = test_plan("line-and-hp"), b = test_plan("both-mixers");
    for (unsigned fault = 0; fault < 3; ++fault) {
        enroll_test_plan(&a);
        enroll_test_plan(&b);
        if (fault == 0) {
            uint8_t value = 1;
            dispatch_sync(gQueue, ^{ usb_vendor_write(0xee,0,(void *)&value,1); });
        } else {
            close_usb_device();
            xpc_object_t m = pair_request(fault == 1 ? 71 : 0,3,0,0);
            xpc_dictionary_set_string(m,"command","discardPlan");
            CHECK(!send_pair_message(m),"signed identity-wide or wildcard discard");
        }
        restart_plan_store();
        CHECK(!cached_plan((ProtectedRow){71,{3,0},0}) && !cached_plan((ProtectedRow){71,{3,4},0}),
              "neither card row survives restart");
    }
}

static void unreadable_startup_slot_is_removed(void)
{
    TestPlan a = test_plan("line-and-hp"), b = test_plan("both-mixers");
    enroll_test_plan(&a);
    enroll_test_plan(&b);
    CachedPlan *plan = cached_plan(open_plan_key());
    assert(plan);
    failedPlanSlot = (int)(plan-gPlans);
    restart_plan_store();
    failedPlanSlot = -1;
    int fd = open(pairPath,O_RDONLY);
    char name[64];
    plan_attribute((unsigned)(plan-gPlans),name);
    CHECK(fgetxattr(fd,name,NULL,0,0,0) <= 0,"unreadable attribute removed during startup");
    close(fd);
    configure_pairs(72,3,4,2);
    uint8_t reset = 1;
    dispatch_sync(gQueue, ^{ usb_vendor_write(0xc2,0,(void *)&reset,1); });
    restart_plan_store();
    CHECK(!cached_plan((ProtectedRow){71,{3,0},0}),"incomplete startup cache discards unrelated stored row too");
}

static void observed_pair_requires_both_channels(void)
{
    configure_pairs(71,3,0,2);
    static uint8_t mixer[] = {34,64}, left[] = {34,194}, right[] = {35,195};
    dispatch_sync(gQueue, ^{ usb_vendor_write(0x31,0,(void *)mixer,2); });
    CHECK(!send_pairs(71,3,0,1),"legacy mask without new pair submitted");
    xpc_object_t publish = pair_request(71,3,0,0);
    xpc_dictionary_set_uint64(publish,"baseRevision",test_revision());
    xpc_dictionary_set_bool(publish,"intersect",false);
    CHECK(!send_pair_message(publish),"ordinary zero-mask publication accepted as union");
    dispatch_sync(gQueue, ^{ usb_vendor_write(0x31,0,(void *)left,2); });
    configure_pairs(71,3,0,2);
    CHECK(pairUnit.atUnlock[34] == 236 && pairUnit.atUnlock[35] == 236,"legacy publish and one channel retain protection");
    dispatch_sync(gQueue, ^{ usb_vendor_write(0x31,0,(void *)right,2); });
    configure_pairs(71,3,0,2);
    CHECK(pairUnit.atUnlock[34] == 194 && pairUnit.atUnlock[35] == 195,"both channels observed direct remove the bit");
    static uint8_t mixed[] = {34,194,35,195,34,64};
    dispatch_sync(gQueue, ^{
        usb_vendor_write(0x31,0,(void *)mixer,2);
        usb_vendor_write(0x31,0,(void *)mixed,sizeof mixed);
    });
    configure_pairs(71,3,0,2);
    CHECK(pairUnit.atUnlock[34] == 236,"last mixer route in one forwarded payload wins");
}

static void replay_yields_to_volume(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    configure_pairs(71,3,0,2);
    unsigned before = pairUnit.transfers;
    dispatch_semaphore_t entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
    dispatch_semaphore_t volume = dispatch_semaphore_create(0);
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        (void)r;
        if (pairUnit.transfers == before+1) {
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(release,DISPATCH_TIME_FOREVER);
        }
        return EndNormal;
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0), ^{ tick_replay(); });
    bool started = !dispatch_semaphore_wait(entered,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC));
    CHECK(started,"first replay request reached endpoint");
    dispatch_async(gQueue, ^{
        set_hw_volume(MONITOR_OUTPUT_SPEAKERS,40);
        dispatch_semaphore_signal(volume);
    });
    if (started) CHECK(dispatch_semaphore_wait(volume,dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_MSEC)),
                       "ordinary outstanding request is never aborted");
    dispatch_semaphore_signal(release);
    CHECK(!dispatch_semaphore_wait(volume,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)) &&
          pairUnit.transfers == before+2 && pairUnit.trace[before+1].request == VCMD_SPEAKER_VOL,
          "volume gets the queue before a second replay write");
    endpointFault = NULL;
    // A real app write between continuations stops the replay before submission.
    dispatch_sync(gQueue, ^{
        uint8_t level = 12;
        usb_vendor_write(0xb0,1u<<16,&level,1);
    });
    unsigned after = pairUnit.transfers;
    CHECK(!reports_applied(&p) && pairUnit.transfers == after,"edit stopped the next record");
    dispatch_release(entered);
    dispatch_release(release);
    dispatch_release(volume);
}

static void nested_configure_with_plan(void)
{
    TestPlan p = test_plan("line-and-hp");
    enroll_test_plan(&p);
    __block RestoreEndpoint replacement = {.unit=71,.cards={3,0},.startup=2};
    __block bool swapped = false;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        if (!swapped && r->bRequest == 0x31 && *(uint8_t *)r->pData == 34) {
            swapped = true;
            endpoint = &replacement;
            known_headphones();
            return EndUnplug;
        }
        return EndNormal;
    };
    gLastRecoveryAttempt = 0;
    gHasReceivedVolume = true;
    configure_pairs(42,6,1,2);
    gHasReceivedVolume = false;
    endpointFault = NULL;
    unsigned afterUnlock = 0;
    for (unsigned i = 0; i < replacement.transfers; ++i)
        if (replacement.trace[i].request == 0xdd && !replacement.trace[i].bytes[0]) afterUnlock = i+1;
    CHECK(afterUnlock && replacement.transfers == afterUnlock+2,
          "only the replacement reapplies cached volume after its unlock");
    CHECK(swapped && reports_applied(&p) && replacement.unlocks == 1, "replacement alone applied and unlocked");
    for (size_t at = 0; at < p.size; at += 6+p.bytes[at+5]) {
        uint8_t *r = p.bytes+at;
        if (r[0] == 0x31 && r[5] == 2 && r[7] != 236)
            CHECK(replacement.routes[r[6]] == r[7], "final register agrees with applied digest");
    }
    dispatch_sync(gQueue, ^{
        uint8_t route[] = {32,192};
        (void)usb_vendor_write_raw(0x31,0,route,2,0,NULL);
    });
    CHECK(!reports_applied(&p), "a later raw route-table write clears applied");
}

static void failed_protected_route_matches_v6(void)
{
    ProtectedFile saved = read_pair_fixture();
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        return r->bRequest == 0x31 && *(uint8_t *)r->pData == 32 ? EndTimeout : EndNormal;
    };
    assert(!unlink(pairPath));
    configure_pairs(42,6,1,2);
    RestoreEndpoint baseline = pairUnit;
    write_pair_fixture(&saved, sizeof saved);
    configure_pairs(42,6,1,2);
    check_pair_trace(baseline.trace, baseline.transfers, lineAndHP, true);
    CHECK(gRouteShadow[32] == -1 && gRouteShadow[33] == 0xec && pairUnit.unlocks == 1,
          "failed silence is unknown and follows the ordinary unlock path");
    endpointFault = NULL;
}

static void nested_configure_uses_replacement(void)
{
    ProtectedFile before = read_pair_fixture();
    /* Fail once on a pair whose protection changes in either direction. */
    for (unsigned destination = 32; destination <= 34; destination += 2) {
        __block RestoreEndpoint replacement = {.unit = 43, .cards = {3,0}, .startup = 2};
        __block bool swapped = false;
        endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            if (!swapped && r->bRequest == 0x31 && *(uint8_t *)r->pData == destination) {
                swapped = true;
                endpoint = &replacement;
                return EndUnplug;
            }
            return EndNormal;
        };
        gLastRecoveryAttempt = 0;
        uint64_t count = gConfigureCount;
        configure_pairs(42,6,1,2);
        CHECK(swapped && gConfigureCount == count+2 && gUnitIdentity == 43, "real stale-handle reopen configured unit B");
        check_unlock_pairs(&replacement, 2);
        check_same_file(&before);
        endpointFault = NULL;
    }
}

static void protected_follow_and_headphones(void)
{
    ProtectedFile saved = read_pair_fixture();
    assert(!unlink(pairPath));
    RestoreEndpoint baseline;
    for (unsigned protected = 0; protected < 2; ++protected) {
        gFollowFrontPanel = true;
        gHeadphones = (HeadphoneBlock){.identity = 42, .outputs = {
            {.levelKnown = true, .attenuation = 32, .muteKnown = true, .muted = true}}};
        configure_pairs(42,6,1,2);
        CHECK(pairUnit.hpLevelWrites == 1 && pairUnit.hpLevel[0] == 32 &&
              pairUnit.hpMuteWrites == 1 && pairUnit.hpMute[0] == 1 &&
              gHeadphoneLevelVerified[0] && gHeadphoneMuteVerified[0],
              "verified headphone level and mute restored with or without a row");
        if (!protected) {
            baseline = pairUnit;
            write_pair_fixture(&saved, sizeof saved);
        }
    }
    /* Keep the follow-mode read and its decoy at the v6 position. Move only
       the readiness read and the existing three-transfer identity proof. */
    RestoreTransfer expected[160];
    unsigned n = 0;
    for (unsigned i = 0; i < baseline.transfers; ++i) {
        RestoreTransfer t = baseline.trace[i];
        if (t.request == 0x31 && t.bytes[0] == 32) {
            expected[n++] = (RestoreTransfer)READY;
            const RestoreTransfer id[] = {BELIEVED_IDENTITY(42)};
            memcpy(expected+n,id,sizeof id);
            n += 3;
        }
        if (i && baseline.trace[i-1].request == 0x31 && baseline.trace[i-1].bytes[0] == 227) continue;
        if (t.request == 0xc0) { i += 2; continue; }
        expected[n++] = t;
    }
    CHECK(n == baseline.transfers, "only v6 reads moved");
    check_pair_trace(expected,n,lineAndHP,false);
    gFollowFrontPanel = false;
    gHeadphones = (HeadphoneBlock){0};
}

static void legacy_app_restores_protected_routes(void)
{
    ProtectedFile old = read_pair_fixture();
    configure_pairs(42,6,1,2);
    check_unlock_pairs(&pairUnit, lineAndHP);
    const uint8_t destinations[] = {32,33,224,225};
    for (unsigned i = 0; i < sizeof destinations; ++i) {
        uint8_t bytes[] = {destinations[i], 64 + (i % 2)};
        xpc_object_t m = test_restore_command("setProperty");
        xpc_dictionary_set_uint64(m, "bRequest", 0x31);
        xpc_dictionary_set_data(m, "data", bytes, sizeof bytes);
        send_test_event(m);
        CHECK(xpc_dictionary_get_int64(testVolumeState, "status") == 0 &&
              pairUnit.routes[bytes[0]] == bytes[1], "legacy restore puts its mixer back on a protected destination");
    }
    check_same_file(&old);
}

static void late_headphone_proof(void)
{
    ProtectedFile before = read_pair_fixture();
    for (unsigned early = 0; early < 2; ++early) {
        if (!early) assert(!unlink(pairPath));
        else write_pair_fixture(&before, sizeof before);
        gHeadphones = (HeadphoneBlock){.identity = 42, .outputs = {
            {.levelKnown = true, .attenuation = 32, .muteKnown = true, .muted = true}}};
        __block bool tableFinished = false, mutedUnderLock = false;
        endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            if (r->bRequest == 0x31 && *(uint8_t *)r->pData == 227) tableFinished = true;
            if (r->bRequest == 0xc0 && !tableFinished) return EndTimeout;
            if (r->bRequest == 0x24 && r->bmRequestType == 0x40)
                mutedUnderLock = tableFinished && pairUnit.locked && *(uint8_t *)r->pData == 1;
            return EndNormal;
        };
        configure_pairs(42,6,1,2);
        CHECK(mutedUnderLock && pairUnit.hpMute[0] && pairUnit.hpLevel[0] == 32,
              "P1 saved HP1 mute and attenuation reach the unit before unlock");
        check_unlock_pairs(&pairUnit, 0);
    }
    endpointFault = NULL;
    gHeadphones = (HeadphoneBlock){0};
}

static void confirm_empty_card(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(43,3,0,2);
    for (unsigned scenario = 0; scenario < 4; ++scenario) {
        unlink(pairPath);
        __block uint64_t first = 0, second = 0;
        endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            if (r->bRequest == 0xa1 && r->wIndex == 1) {
                if (!first) first = scriptedNowNs;
                else {
                    second = scriptedNowNs;
                    if (scenario == 1) endpoint->cards[1] = 6;
                    if (scenario == 2) return EndTimeout;
                }
            }
            return EndNormal;
        };
        configure_pairs(43,3,0,2);
        CHECK(send_pairs(43,3,0,2) == -1, "first enrollment request is refused before the second empty read");
        if (scenario == 0) {
            scriptedNowNs = gEmptyCardConfirmAt + 100 * NSEC_PER_MSEC;
            CHECK(send_pairs(43,3,0,2) == 0, "second empty read enrolls after the separation");
            CHECK(second >= first + 100 * NSEC_PER_MSEC, "empty samples are at least 100 ms apart");
        } else if (scenario == 1) {
            scriptedNowNs = gEmptyCardConfirmAt + 100 * NSEC_PER_MSEC;
            CHECK(send_pairs(43,3,0,2) == -1, "a fitted card refuses first enrollment");
        } else if (scenario == 2) {
            scriptedNowNs = gEmptyCardConfirmAt + 100 * NSEC_PER_MSEC;
            CHECK(send_pairs(43,3,0,2) == -1, "a failed second read refuses first enrollment");
        } else {
            CHECK(send_pairs(43,3,0,2) == -1, "an early first enrollment request is refused");
        }
        check_unlock_pairs(&pairUnit, 0);
        endpointFault = NULL;
    }
    write_pair_fixture(&before, sizeof before);
}

static void readiness_budget_is_single(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,2);
    CHECK(send_pairs(42,6,1,lineAndHP) == 0, "seed a row for the early readiness path");
    uint64_t start = scriptedNowNs;
    configure_pairs(42,6,1,0);
    CHECK(pairConfigureEndedNs - start <= 1500 * NSEC_PER_MSEC,
          "an unready protected configure uses one 1.5 s readiness budget");
    write_pair_fixture(&before, sizeof before);
}

static void configured_shadow_mask(void)
{
    for (unsigned failures = 0; failures <= 2; ++failures) {
        endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
            if (r->bRequest == 0x31 && *(uint8_t *)r->pData >= 32 &&
                *(uint8_t *)r->pData < 32 + failures) return EndTimeout;
            return EndNormal;
        };
        configure_pairs(42,6,1,2);
        send_test_event(test_restore_command("getWriteShadow"));
        CHECK(xpc_dictionary_get_value(testVolumeState, "silencedPairs") &&
              xpc_dictionary_get_uint64(testVolumeState, "silencedPairs") == lineAndHP,
              "P3 report a pair whenever either silence write was attempted");
    }
    endpointFault = NULL;
    configure_pairs(50,6,1,2);
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(xpc_dictionary_get_value(testVolumeState, "silencedPairs") &&
          !xpc_dictionary_get_uint64(testVolumeState, "silencedPairs"), "P3 no row resets the configure mask");
}

static void app_route_consumes_silence(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,2);
    CHECK(send_pairs(42,6,1,1u << 1) == 0, "seed a protected second output pair");
    configure_pairs(42,6,1,2);
    CHECK(gSilencedPairs & (1u << 1), "configure records the protected pair");
    xpc_object_t message = test_restore_command("setProperty");
    uint8_t route[] = {34, 192};
    xpc_dictionary_set_uint64(message, "bRequest", 0x31);
    xpc_dictionary_set_data(message, "data", route, sizeof route);
    send_test_event(message);
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(xpc_dictionary_get_value(testVolumeState, "silencedPairs") &&
          (xpc_dictionary_get_uint64(testVolumeState, "silencedPairs") & (1u << 1)),
          "one channel write keeps the stereo pair outstanding");
    uint8_t rightRoute[] = {35, 193};
    xpc_object_t right = test_restore_command("setProperty");
    xpc_dictionary_set_uint64(right, "bRequest", 0x31);
    xpc_dictionary_set_data(right, "data", rightRoute, sizeof rightRoute);
    send_test_event(right);
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(xpc_dictionary_get_value(testVolumeState, "silencedPairs") &&
          !(xpc_dictionary_get_uint64(testVolumeState, "silencedPairs") & (1u << 1)),
          "the second successful app route write consumes that pair's silence bit");
    write_pair_fixture(&before, sizeof before);
}

static void app_route_retries_one_silent_channel(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,2);
    CHECK(send_pairs(42,6,1,1u << 1) == 0, "seed a protected stereo pair for retry");
    configure_pairs(42,6,1,2);
    __block bool failRight = true;
    endpointFault = ^EndpointResult(IOUSBDevRequest *r) {
        if (r->bRequest == 0x31 && *(uint8_t *)r->pData == 35 && failRight) {
            failRight = false;
            return EndTimeout;
        }
        return EndNormal;
    };
    xpc_object_t left = test_restore_command("setProperty");
    uint8_t leftRoute[] = {34, 194};
    xpc_dictionary_set_uint64(left, "bRequest", 0x31);
    xpc_dictionary_set_data(left, "data", leftRoute, sizeof leftRoute);
    send_test_event(left);
    xpc_object_t right = test_restore_command("setProperty");
    uint8_t rightRoute[] = {35, 195};
    xpc_dictionary_set_uint64(right, "bRequest", 0x31);
    xpc_dictionary_set_data(right, "data", rightRoute, sizeof rightRoute);
    send_test_event(right);
    CHECK(gSilencedPairs & (1u << 1), "one failed channel keeps the pair outstanding");
    endpointFault = NULL;
    xpc_object_t retry = test_restore_command("setProperty");
    xpc_dictionary_set_uint64(retry, "bRequest", 0x31);
    xpc_dictionary_set_data(retry, "data", rightRoute, sizeof rightRoute);
    send_test_event(retry);
    send_test_event(test_restore_command("getWriteShadow"));
    CHECK(!(xpc_dictionary_get_uint64(testVolumeState, "silencedPairs") & (1u << 1)),
          "retrying the failed channel clears the pair after both writes succeed");
    write_pair_fixture(&before, sizeof before);
}

static void reduce_after_expired_readiness(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,0);
    CHECK(send_intersect_pairs(42,6,1,1) == 0, "P5 signed strict subset after readiness expired");
    CHECK(send_pairs(42,6,1,3) == -1, "P5 adding a bit still requires proof");
    useFixtureRequirement = false;
    CHECK(send_pairs(42,6,1,0) == -1, "P5 unsigned reduction refused");
    useFixtureRequirement = true;
    CHECK(send_pairs(42,6,1,0) == 0, "P5 signed clear after readiness expired");
    configure_pairs(42,6,1,2);
    check_unlock_pairs(&pairUnit, 0);
    write_pair_fixture(&before, sizeof before);
}

static void intersect_clear_never_adds(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,2);
    CHECK(send_pairs(42,6,1,3) == 0, "seed two protected pairs for intersection");
    configure_pairs(42,3,0,2);
    CHECK(send_intersect_pairs(42,6,1,1) == 0,
          "a signed intersect clear does not need the attached card match");
    configure_pairs(42,6,1,2);
    check_unlock_pairs(&pairUnit, 1);
    CHECK(send_intersect_pairs(42,6,1,3) == -1, "an intersect request that adds no clear is refused");
    CHECK(send_intersect_pairs(42,6,1,0) == 0, "an intersect clear may remove the row");
    write_pair_fixture(&before, sizeof before);
}

static void transient_pair_read_errors(void)
{
    ProtectedFile before = read_pair_fixture();
    configure_pairs(42,6,1,2);
    for (unsigned mask = 0; mask <= 2; mask += 2) {
        unsigned closes = gProtectedCloseCount;
        pairReadError = EIO;
        CHECK(send_pairs(42,6,1,mask) == -1, "P6 read error refuses clear or replacement");
        CHECK(gProtectedCloseCount > closes, "P6 read error closes the protected-pairs descriptor");
        check_same_file(&before);
        write_pair_fixture(&before, sizeof before);
    }
    pairReadError = EINTR;
    CHECK(send_pairs(42,6,1,2) == 0 && read_pair_fixture().count == before.count,
          "P6 interrupted read retried without losing another unit");
    write_pair_fixture(&before, sizeof before);
}

static void protected_capacity(void)
{
    configure_pairs(115,3,0,2);
    CHECK(send_pairs(115,3,0,1) == 0, "optical card accepts its first output pair");
    CHECK(send_pairs(115,3,0,1u << 4) == 0,
          "optical cards accept their fifth output pair");
    configure_pairs(115,3,0,2);
    check_unlock_pairs(&pairUnit, 1 | (1u << 4));
    // Refresh every row except 100, then enroll a seventeenth identity.
    for (unsigned id = 100; id < 114; ++id) {
        configure_pairs(id,6,1,2);
        CHECK(send_pairs(id,6,1,1) == 0, "each available slot accepts its own unit");
    }
    configure_pairs(42,6,1,2);
    CHECK(send_pairs(42,6,1,PROTECTED_MASK) == -1, "P7 Mic Pre output bits refused");
    const uint32_t fitted = 0x300ff;
    CHECK(send_pairs(42,6,1,fitted) == 0, "both headphones and all fitted outputs accepted");
    configure_pairs(42,6,1,2);
    check_unlock_pairs(&pairUnit, fitted);
    configure_pairs(43,3,0,2);
    CHECK(send_pairs(43,3,0,2) == 0, "refresh another older unit");
    configure_pairs(114,6,1,2);
    CHECK(send_pairs(114,6,1,1) == 0, "P10 seventeenth unit accepted");
    configure_pairs(100,6,1,2);
    check_unlock_pairs(&pairUnit, 0);
    configure_pairs(114,6,1,2);
    check_unlock_pairs(&pairUnit, 1);
    configure_pairs(42,6,1,2);
    check_unlock_pairs(&pairUnit, fitted);
    CHECK(read_pair_fixture().count == 16, "capacity unchanged");
}

static void test_protected_pairs(void)
{
    char directory[] = "/tmp/maestro-pair-tests-XXXXXX";
    assert(mkdtemp(directory));
    gVolumeStateDirectory = directory;
    snprintf(pairPath, sizeof pairPath, "%s/%s", directory, PROTECTED_FILE);
    gMonitorOutput = MONITOR_OUTPUT_SPEAKERS;
    scriptedNowNs = 100 * NSEC_PER_SEC;
    scriptedAudioDevice = 254;
    scriptedRegistryID = 12;
    open_test_peer();
    open_pair_client();
    fresh_and_protected_configure();
    uncertain_configure_matches_v6();
    hostile_file_matches_v6();
    hostile_metadata_is_replaced_on_publish();
    set_protected_pairs_authority();
    ProtectedFile beforePlans = read_pair_fixture();
    HeadphoneBlock priorHeadphones = gHeadphones;
    interrupted_silence_survives_restart();
    first_restore_on_unidentified_unit();
    speaker_mode_preserves_digital_shadow();
    retained_handle_kept_after_pause();
    write_pair_fixture(&beforePlans,sizeof beforePlans);
    restart_plan_store();
    app_reports_held_plan();
    app_report_respects_configure_and_replay();
    write_pair_fixture(&beforePlans,sizeof beforePlans);
    restart_plan_store();
    deferred_replay_and_invalidation();
    gHeadphones = priorHeadphones;
    write_pair_fixture(&beforePlans,sizeof beforePlans);
    restart_plan_store();
    failed_first_plan_preserves_startup();
    replay_recorded_states();
    configure_pairs(71,3,0,2);
    send_pairs(71,3,0,0);
    plan_publication_and_atomicity();
    replay_uncertainty_matches_mask_only();
    replay_power_cache_and_mask_gates();
    replay_prefix_failures();

    stale_app_write_keeps_replacement_plan();
    discard_all_card_rows();
    unreadable_startup_slot_is_removed();
    observed_pair_requires_both_channels();
    send_intersect_pairs(71,3,0,lineAndHP);
    replay_yields_to_volume();
    nested_configure_with_plan();
    configure_pairs(71,3,0,2);
    CHECK(!send_pairs(71,3,0,0), "remove fixture plan");
    write_pair_fixture(&beforePlans, sizeof beforePlans);
    failed_protected_route_matches_v6();
    nested_configure_uses_replacement();
    protected_follow_and_headphones();
    legacy_app_restores_protected_routes();
    late_headphone_proof();
    confirm_empty_card();
    readiness_budget_is_single();
    configured_shadow_mask();
    app_route_consumes_silence();
    app_route_retries_one_silent_channel();
    reduce_after_expired_readiness();
    intersect_clear_never_adds();
    transient_pair_read_errors();
    protected_capacity();
    endpoint = NULL;
    close_usb_device();
    xpc_connection_cancel(secondAppClient);
    xpc_release(secondAppClient);
    xpc_connection_cancel(pairClient);
    xpc_connection_cancel(pairListener);
    xpc_release(pairClient);
    xpc_release(pairListener);
    close_test_peer();
    assert(!unlink(pairPath));
    int dir = open_volume_state_directory();
    assert(dir >= 0);
    unlinkat(dir, VOLUME_STATE_NAME, 0);
    close(dir);
    assert(!rmdir(directory));
    gVolumeStateDirectory = VOLUME_STATE_DIR;
    scriptedNowNs = scriptedAudioDevice = 0;
}

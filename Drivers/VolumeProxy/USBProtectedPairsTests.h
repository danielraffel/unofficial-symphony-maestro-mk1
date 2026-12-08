/* Each configure goes through the production USB open, configure and unlock
   with the scripted endpoint and clock. legacy[] is the shipping v6 trace. */
static RestoreEndpoint pairUnit;
static char pairPath[PATH_MAX];
static const uint32_t lineAndHP = 1 | (1 << 16);
static xpc_connection_t pairClient, pairListener;

static void open_pair_client(void)
{
    dispatch_queue_t queue = dispatch_queue_create("maestro.test-sender", DISPATCH_QUEUE_SERIAL);
    pairListener = xpc_connection_create(NULL, queue);
    xpc_connection_set_event_handler(pairListener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        xpc_connection_set_event_handler(peer, ^(xpc_object_t msg) {
            if (xpc_get_type(msg) != XPC_TYPE_DICTIONARY) return;
            testPeerHandler(msg); /* The original message carries its sender's audit token. */
            dispatch_sync(gQueue, ^{});
            dispatch_sync(protected_file_queue(), ^{});
            xpc_object_t reply = xpc_dictionary_create_reply(msg);
            assert(testVolumeState && xpc_dictionary_get_value(testVolumeState, "status"));
            xpc_dictionary_set_int64(reply, "status", xpc_dictionary_get_int64(testVolumeState, "status"));
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(pairListener);
    xpc_endpoint_t address = xpc_endpoint_create(pairListener);
    assert(address);
    pairClient = xpc_connection_create_from_endpoint(address);
    xpc_release(address);
    xpc_connection_set_event_handler(pairClient, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(pairClient);
    dispatch_release(queue);
}

static int send_pair_message(xpc_object_t m)
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int status = -99;
    xpc_connection_send_message_with_reply(pairClient, m, NULL, ^(xpc_object_t r) {
        if (xpc_get_type(r) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_value(r, "status"))
            status = (int)xpc_dictionary_get_int64(r, "status");
        dispatch_semaphore_signal(done);
    });
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
    xpc_release(m);
    dispatch_release(done);
    return status;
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
    return send_pair_message(pair_request(identity, card0, card1, mask));
}

static int send_intersect_pairs(uint64_t identity, unsigned card0, unsigned card1, uint64_t mask)
{
    xpc_object_t m = pair_request(identity, card0, card1, mask);
    xpc_dictionary_set_bool(m, "intersect", true);
    return send_pair_message(m);
}

static void configure_pairs(uint64_t identity, unsigned a, unsigned b, unsigned startup)
{
    dispatch_sync(gQueue, ^{
        close_usb_device();
        pairUnit = (RestoreEndpoint){.unit = identity, .cards = {a,b}, .startup = startup};
        endpoint = &pairUnit;
        init_usb_hardware();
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
    CHECK(scriptedNowNs - start <= 1500 * NSEC_PER_MSEC,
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
    CHECK(send_pairs(42,6,1,1) == 0, "P5 signed strict subset after readiness expired");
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
    check_unlock_pairs(&pairUnit, 1u << 4);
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

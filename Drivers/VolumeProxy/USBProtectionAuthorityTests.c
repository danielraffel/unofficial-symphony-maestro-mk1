/* A real message carries the sender's audit token. This process connects only
   to its own anonymous endpoint and cannot submit any operation to Maestro. */
#include "USBProtectionAuthority.h"
#include <stdio.h>

int main(int argc, char **argv)
{
    bool developerSigned = argc == 2 && !strcmp(argv[1], "--developer-signed");
    dispatch_queue_t queue = dispatch_queue_create("Maestro.test-signature", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t listener = xpc_connection_create(NULL, queue);
    if (!listener) return 1;
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        xpc_connection_set_event_handler(peer, ^(xpc_object_t message) {
            if (xpc_get_type(message) != XPC_TYPE_DICTIONARY) return;
            xpc_object_t reply = xpc_dictionary_create_reply(message);
            bool valid = signed_message_matches(message, CFSTR("identifier \"com.danielraffel.maestro\"")) &&
                !signed_message_matches(message, CFSTR("identifier \"invalid.maestro.fixture\"")) &&
                signed_maestro_message(message) == developerSigned;
            xpc_dictionary_set_bool(reply, "verified", valid);
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    xpc_endpoint_t endpoint = xpc_endpoint_create(listener);
    if (!endpoint) return 1;
    xpc_connection_t client = xpc_connection_create_from_endpoint(endpoint);
    xpc_connection_set_event_handler(client, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(client);
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block bool verified = false;
    xpc_connection_send_message_with_reply(client, message, queue, ^(xpc_object_t reply) {
        verified = xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_bool(reply, "verified");
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) || !verified) {
        fprintf(stderr, "Signed XPC sender verification failed\n");
        return 1;
    }
    printf("Signed XPC sender verification passed (%s)\n", developerSigned ? "Developer ID" : "ad hoc");
    return 0;
}

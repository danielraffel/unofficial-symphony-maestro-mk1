#pragma once
#include <Security/Security.h>
#include <xpc/xpc.h>

static bool signed_message_matches(xpc_object_t message, CFStringRef requirement)
{
    SecCodeRef code = NULL;
    if (SecCodeCreateWithXPCMessage(message,kSecCSDefaultFlags,&code) != errSecSuccess) return false;
    SecRequirementRef req = NULL;
    OSStatus err = SecRequirementCreateWithString(requirement,kSecCSDefaultFlags,&req);
    if (!err) err = SecCodeCheckValidity(code,kSecCSDefaultFlags,req);
    if (req) CFRelease(req);
    CFRelease(code);
    return err == errSecSuccess;
}

static bool signed_maestro_message(xpc_object_t message)
{
    return signed_message_matches(message, CFSTR("anchor apple generic and "
        "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
        "identifier \"com.danielraffel.maestro\" and certificate leaf[subject.OU] = \"95CX6P84C4\""));
}

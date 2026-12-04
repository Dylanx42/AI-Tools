#include <SystemConfiguration/SCDynamicStoreCopyDHCPInfo.h>
#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>
#include <stdio.h>

// The session belongs to one operation. Route execution is requested only
// for a plan which actually adds or removes a kernel route.
static inline OSStatus IPSRequestNetworkRights(AuthorizationRef ref, bool route) {
    AuthorizationItem items[] = {
        {"system.services.systemconfiguration.network", 0, NULL, 0},
        {kAuthorizationRightExecute, 0, NULL, 0}
    };
    AuthorizationRights rights = {route ? 2u : 1u, items};
    return AuthorizationCopyRights(ref, &rights, NULL,
        kAuthorizationFlagInteractionAllowed | kAuthorizationFlagExtendRights, NULL);
}

// One-shot invocation of Apple's sealed tool. No shell, caller-supplied
// executable, persistent privileged service, or change/flush operation.
static inline OSStatus IPSRunRoute(AuthorizationRef ref, bool add, bool host,
        const char *destination, const char *gateway, const char *device, const char *marker) {
    char *argv[] = {"-n", add ? "add" : "delete", host ? "-host" : "-net",
        (char *)destination, (char *)gateway, "-ifp", (char *)device,
        "-proto2", "-lock", "-hopcount", (char *)marker, NULL};
    AuthorizationItem item = {kAuthorizationRightExecute, 0, NULL, 0};
    AuthorizationRights rights = {1, &item};
    OSStatus granted = AuthorizationCopyRights(ref, &rights, NULL, kAuthorizationFlagDefaults, NULL);
    if (granted != errAuthorizationSuccess) return granted;
    FILE *pipe = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus result = AuthorizationExecuteWithPrivileges(ref, "/sbin/route", 0, argv, &pipe);
#pragma clang diagnostic pop
    if (pipe) {
        char buf[256];
        while (fread(buf, 1, sizeof buf, pipe) > 0) {}
        fclose(pipe);
    }
    return result; // Kernel readback, not launch status, determines success.
}

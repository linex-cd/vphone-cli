// cellulargate.m — experiment 1: reveal and force the Settings cellular row gates.
//
// Static RE of Preferences-27.0.1.bin (see Research/Guest/settings_cellular_sim_slot.md):
// the main-list cellular provider is built only when
//   [UIDevice sf_isCarrierInstall] == YES
//     AND (MobileGestalt_get_cellularDataCapability(device)
//          || MobileGestalt_get_telephonyCapability(device)).
// All three are reachable from a launch-inserted dylib: the MG getters are C
// imports of the main executable (dyld interpose binds them), and
// sf_isCarrierInstall is an ObjC category method on UIDevice (swizzle).
// The pane's CellularTelephonyStateProvider reads the private CT server SPI
// (_CTServerConnectionGetCellularDataSettings / GetRadioModuleIsDead /
// IsUserIdentityModuleRequired), also main-executable imports.
//
// This file logs every gate call with its ORIGINAL answer to a file channel
// (the os_log channel is unreliable for injected dylibs on this build), then
// forces the row gates true and the radio-dead / UIM-required states false.
// Compiled together with BatteryHealthFix so the battery health fix stays.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

// MARK: - Originals (dyld binds the interposer's own references to these)

extern bool MobileGestalt_get_cellularDataCapability(void *device);
extern bool MobileGestalt_get_telephonyCapability(void *device);
extern bool MobileGestalt_get_personalHotspotCapability(void *device);
extern bool MobileGestalt_get_supportsSOS(void *device);
extern bool MobileGestalt_get_researchFuse(void *device);
extern int64_t _CTServerConnectionGetCellularDataSettings(void *conn, void *a, void *b);
extern int64_t _CTServerConnectionGetRadioModuleIsDead(void *conn, uint8_t *out);
extern int64_t _CTServerConnectionIsUserIdentityModuleRequired(void *conn, uint8_t *out);

// MARK: - File log (proven channel: /var/mobile/Library/Caches, capped)

static void cgLog(const char *fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    os_log(OS_LOG_DEFAULT, "VPCellularGate %{public}s", msg);
    // Preferences runs in an app sandbox: the global Caches dir is not
    // writable from it. Fall back to the container's own Caches (SimFix
    // pattern), then to the container tmp.
    char home[1024];
    const char *h = getenv("HOME");
    snprintf(home, sizeof home, "%s/Library/Caches/vphone-cellulargate.log",
             h ? h : "/var/root");
    char tmp[1024];
    snprintf(tmp, sizeof tmp, "%s/tmp/vphone-cellulargate.log",
             h ? h : "/var/root");
    const char *paths[] = {
        "/var/mobile/Library/Caches/vphone-cellulargate.log",
        home,
        tmp,
    };
    for (int i = 0; i < 3; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
        if (fd < 0)
            continue;
        struct stat info;
        if (fstat(fd, &info) == 0 && info.st_size < 256 * 1024)
            dprintf(fd, "pid=%d %s %s\n", getpid(), getprogname(), msg);
        close(fd);
        return;
    }
}

// MARK: - Config gate
//
// Everything below only answers when /var/db/vphone/simfix.plist enables the
// simulated SIM; otherwise every interpose/swizzle passes the original answer
// through, so a guest without a simulated SIM keeps the real (hidden) row.

static Boolean cgConfigEnabled(void) {
    NSDictionary *config = [NSDictionary dictionaryWithContentsOfFile:@"/var/db/vphone/simfix.plist"];
    NSNumber *enabled = config[@"Enabled"];
    return [enabled isKindOfClass:[NSNumber class]] && enabled.boolValue;
}

// MARK: - MobileGestalt capability interposes

static bool cgCellularData(void *device) {
    bool orig = MobileGestalt_get_cellularDataCapability(device);
    if (!cgConfigEnabled())
        return orig;
    cgLog("MG cellularDataCapability orig=%d -> 1", (int)orig);
    return true;
}

static bool cgTelephony(void *device) {
    bool orig = MobileGestalt_get_telephonyCapability(device);
    if (!cgConfigEnabled())
        return orig;
    cgLog("MG telephonyCapability orig=%d -> 1", (int)orig);
    return true;
}

static bool cgHotspot(void *device) {
    bool orig = MobileGestalt_get_personalHotspotCapability(device);
    cgLog("MG personalHotspotCapability orig=%d (pass)", (int)orig);
    return orig;
}

static bool cgSOS(void *device) {
    bool orig = MobileGestalt_get_supportsSOS(device);
    cgLog("MG supportsSOS orig=%d (pass)", (int)orig);
    return orig;
}

static bool cgResearchFuse(void *device) {
    bool orig = MobileGestalt_get_researchFuse(device);
    cgLog("MG researchFuse orig=%d (pass)", (int)orig);
    return orig;
}

// MARK: - CT server SPI interposes

static int64_t cgCellularDataSettings(void *conn, void *a, void *b) {
    int64_t r = _CTServerConnectionGetCellularDataSettings(conn, a, b);
    cgLog("CT GetCellularDataSettings ret=0x%llx domain=%d code=%d (pass)",
          (unsigned long long)r, (int)(r >> 32), (int)(r & 0xffffffff));
    return r;
}

static int64_t cgRadioModuleIsDead(void *conn, uint8_t *out) {
    int64_t r = _CTServerConnectionGetRadioModuleIsDead(conn, out);
    if (!cgConfigEnabled())
        return r;
    cgLog("CT GetRadioModuleIsDead ret=0x%llx out=%d -> 0", (unsigned long long)r,
          out ? (int)*out : -1);
    if (out)
        *out = 0;
    return 0;
}

static int64_t cgUIMRequired(void *conn, uint8_t *out) {
    int64_t r = _CTServerConnectionIsUserIdentityModuleRequired(conn, out);
    if (!cgConfigEnabled())
        return r;
    cgLog("CT IsUserIdentityModuleRequired ret=0x%llx out=%d -> 0",
          (unsigned long long)r, out ? (int)*out : -1);
    if (out)
        *out = 0;
    return 0;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement;
    const void *replacee;
} cgInterpose[] = {
    {(const void *)cgCellularData, (const void *)MobileGestalt_get_cellularDataCapability},
    {(const void *)cgTelephony, (const void *)MobileGestalt_get_telephonyCapability},
    {(const void *)cgHotspot, (const void *)MobileGestalt_get_personalHotspotCapability},
    {(const void *)cgSOS, (const void *)MobileGestalt_get_supportsSOS},
    {(const void *)cgResearchFuse, (const void *)MobileGestalt_get_researchFuse},
    {(const void *)cgCellularDataSettings, (const void *)_CTServerConnectionGetCellularDataSettings},
    {(const void *)cgRadioModuleIsDead, (const void *)_CTServerConnectionGetRadioModuleIsDead},
    {(const void *)cgUIMRequired, (const void *)_CTServerConnectionIsUserIdentityModuleRequired},
};

// MARK: - UIDevice category swizzle

static BOOL (*cgOrigIsCarrierInstall)(id, SEL);

static BOOL cgIsCarrierInstall(id self, SEL _cmd) {
    BOOL orig = cgOrigIsCarrierInstall ? cgOrigIsCarrierInstall(self, _cmd) : NO;
    if (!cgConfigEnabled())
        return orig;
    cgLog("UIDevice sf_isCarrierInstall orig=%d -> 1", (int)orig);
    return YES;
}

static Boolean cgSwizzled;

static void cgSwizzleCarrierInstall(void) {
    if (cgSwizzled)
        return;
    Class device = objc_getClass("UIDevice");
    if (!device)
        return;
    SEL sel = sel_registerName("sf_isCarrierInstall");
    Method method = class_getInstanceMethod(device, sel);
    if (!method) {
        cgLog("sf_isCarrierInstall NOT FOUND on UIDevice");
        return;
    }
    cgOrigIsCarrierInstall = (BOOL (*)(id, SEL))method_getImplementation(method);
    method_setImplementation(method, (IMP)cgIsCarrierInstall);
    cgSwizzled = true;
    cgLog("sf_isCarrierInstall swizzled");
}

static void cgImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header;
    (void)slide;
    cgSwizzleCarrierInstall();
}

__attribute__((constructor)) static void cgInitialize(void) {
    const char *h = getenv("HOME");
    char dir[1024];
    snprintf(dir, sizeof dir, "%s/Library/Caches", h ? h : "/var/root");
    mkdir(dir, 0755);
    snprintf(dir, sizeof dir, "%s/tmp", h ? h : "/var/root");
    mkdir(dir, 0755);
    cgLog("cellulargate exp1 loaded HOME=%s orig cellularData=%p telephony=%p ctSettings=%p",
          h ? h : "(null)", (void *)MobileGestalt_get_cellularDataCapability,
          (void *)MobileGestalt_get_telephonyCapability,
          (void *)_CTServerConnectionGetCellularDataSettings);
    cgSwizzleCarrierInstall();
    if (!cgSwizzled)
        _dyld_register_func_for_add_image(cgImageAdded);
}
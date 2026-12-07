// libstatusbarfix.m — simulate the SpringBoard status bar cellular + Wi-Fi
// indicators from /var/db/vphone/simfix.plist (the SimFix config).
//
// A research guest has no baseband and no Wi-Fi radio, so the SystemStatus
// domains SpringBoard's status bar aggregator observes stay empty and the bar
// shows only time + battery even when SimFix/CellularFix make apps and Settings
// see a SIM. This hook publishes simulated domain data through the aggregator's
// live server handles, so the bar renders signal bars, a carrier and a Wi-Fi
// fan exactly as it would for real hardware.
//
// Route: SystemHook dlopens this into SpringBoard (vpIsSpringBoard), the same
// branch that loads the haptics fix. It swizzles ONE simple-signature method,
// -[SBStatusBarStateAggregator updateStatusBarItem:], to capture the aggregator
// and to re-assert the simulated data on every status bar tick (SpringBoard's
// own hardware-less republishes would otherwise clobber a one-shot publish).
// It never swizzles the multi-argument initializer (dropping its arguments
// PAC-fails on arm64e) and never swizzles the domain-data getters (that layer
// hides the whole bar). Inert while the config is absent or Enabled=false.
//
// See Research/Guest/status_bar_simulation.md for the RE of the data chain.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>

#define VP_SB_CONFIG_PATH "/var/db/vphone/simfix.plist"

static void vpLog(NSString *message) {
    os_log(OS_LOG_DEFAULT, "VPStatusBarFix %{public}s", message.UTF8String ?: "(nil)");
    const char *paths[] = {
        "/var/mobile/Library/Caches/vphone-statusbarfix.log",
        "/var/root/vphone-statusbarfix.log",
    };
    for (int i = 0; i < 2; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
        if (fd < 0) continue;
        struct stat info;
        if (fstat(fd, &info) == 0 && info.st_size < 256 * 1024)
            dprintf(fd, "pid=%d %s\n", getpid(), message.UTF8String ?: "(nil)");
        close(fd);
        return;
    }
}

// MARK: - Config (stamp reload, SimFix pattern)

static pthread_mutex_t vpConfigLock = PTHREAD_MUTEX_INITIALIZER;
static NSDictionary *vpConfig;
static struct stat vpConfigStamp;
static Boolean vpConfigRead;

static Boolean vpSameStamp(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_size == b->st_size &&
           a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec &&
           a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec;
}

static void vpRefreshConfig(void) {
    struct stat info;
    const Boolean present = stat(VP_SB_CONFIG_PATH, &info) == 0;
    if (vpConfigRead &&
        (present ? vpSameStamp(&info, &vpConfigStamp) : vpConfigStamp.st_ino == 0))
        return;
    NSDictionary *config = nil;
    memset(&vpConfigStamp, 0, sizeof(vpConfigStamp));
    if (present) {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:@VP_SB_CONFIG_PATH];
        if ([plist isKindOfClass:[NSDictionary class]] &&
            [plist[@"Enabled"] isKindOfClass:[NSNumber class]] &&
            [plist[@"Enabled"] boolValue]) {
            config = plist;
            vpConfigStamp = info;
        }
    }
    vpConfigRead = true;
    const Boolean wasOn = vpConfig != nil;
    const Boolean isOn = config != nil;
    if (wasOn != isOn)
        vpLog(isOn ? @"status bar simulation on" : @"status bar simulation off");
    vpConfig = config;
}

static NSDictionary *vpCopyConfig(void) {
    pthread_mutex_lock(&vpConfigLock);
    vpRefreshConfig();
    NSDictionary *config = vpConfig;
    pthread_mutex_unlock(&vpConfigLock);
    return config;
}

static NSString *vpConfigString(NSDictionary *c, NSString *k, NSString *d) {
    NSString *v = c[k];
    return [v isKindOfClass:[NSString class]] && v.length > 0 ? v : d;
}
static NSUInteger vpConfigUInt(NSDictionary *c, NSString *k, NSUInteger d) {
    NSNumber *v = c[k];
    return [v isKindOfClass:[NSNumber class]] ? [v unsignedIntegerValue] : d;
}
static BOOL vpConfigBool(NSDictionary *c, NSString *k, BOOL d) {
    NSNumber *v = c[k];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : d;
}

// MARK: - ObjC messaging helpers (private classes, no headers)

static id vpCallId(id o, const char *s) {
    if (!o) return nil;
    SEL sel = sel_registerName(s);
    if ([o respondsToSelector:sel]) return ((id (*)(id, SEL))objc_msgSend)(o, sel);
    return nil;
}
static void vpSetId(id o, const char *s, id v) {
    if (!o) return;
    SEL sel = sel_registerName(s);
    if ([o respondsToSelector:sel]) ((void (*)(id, SEL, id))objc_msgSend)(o, sel, v);
}
static void vpSetBool(id o, const char *s, BOOL v) {
    if (!o) return;
    SEL sel = sel_registerName(s);
    if ([o respondsToSelector:sel]) ((void (*)(id, SEL, BOOL))objc_msgSend)(o, sel, v);
}
static void vpSetUInt(id o, const char *s, NSUInteger v) {
    if (!o) return;
    SEL sel = sel_registerName(s);
    if ([o respondsToSelector:sel]) ((void (*)(id, SEL, NSUInteger))objc_msgSend)(o, sel, v);
}
static id vpAllocInit(Class c, const char *s, id arg) {
    if (!c) return nil;
    id o = ((id (*)(id, SEL))objc_msgSend)(c, sel_registerName("alloc"));
    SEL sel = sel_registerName(s);
    if ([o respondsToSelector:sel]) return ((id (*)(id, SEL, id))objc_msgSend)(o, sel, arg);
    return nil;
}

// MARK: - Simulated domain data

static id vpAggregator;
static id vpTelephonyPublisher;
static id vpWifiPublisher;
static id vpTelephonyData;
static id vpWifiData;
static struct stat vpDataStamp;
static Boolean vpWasOn;

// Rebuild the immutable-ish mutable payloads only when the config changes.
static void vpRebuildData(NSDictionary *c) {
    Class simClass = objc_getClass("STMutableTelephonyStatusDomainSIMInfo");
    Class telClass = objc_getClass("STMutableTelephonyStatusDomainData");
    Class wifiClass = objc_getClass("STMutableWifiStatusDomainData");
    if (!simClass || !telClass || !wifiClass) return;

    id sim = [[simClass alloc] init];
    vpSetBool(sim, "setSIMPresent:", YES);
    // serviceState enum (read back from the domain description): 0 = No Service,
    // 1 = Searching For Service (renders partial/animating bars), 2 = Service
    // (normal full bars), 3 = emergency/SOS. Default to in-service.
    vpSetUInt(sim, "setServiceState:", vpConfigUInt(c, @"ServiceState", 2));
    vpSetUInt(sim, "setCellularServiceState:", vpConfigUInt(c, @"CellularServiceState", 2));
    vpSetUInt(sim, "setSignalStrengthBars:", vpConfigUInt(c, @"SignalBars", 4));
    vpSetUInt(sim, "setMaxSignalStrengthBars:", 4);
    vpSetId(sim, "setServiceDescription:", vpConfigString(c, @"CarrierName", @"Carrier"));
    vpSetBool(sim, "setProvidingDataConnection:", YES);
    vpSetBool(sim, "setPreferredForDataConnections:", YES);
    vpSetBool(sim, "setRegisteredWithoutCellular:", NO);

    id tel = [[telClass alloc] init];
    vpSetBool(tel, "setCellularRadioCapabilityEnabled:", YES);
    vpSetBool(tel, "setRadioModuleDead:", NO);
    vpSetBool(tel, "setDualSIMEnabled:", NO);
    vpSetId(tel, "setSIMOneInfo:", sim);
    vpTelephonyData = tel;

    id wifi = [[wifiClass alloc] init];
    vpSetBool(wifi, "setWifiActive:", vpConfigBool(c, @"WifiEnabled", YES));
    vpSetUInt(wifi, "setSignalStrengthBars:", vpConfigUInt(c, @"WifiBars", 3));
    vpWifiData = wifi;
}

// Publish through the aggregator's live domain server handles. A publisher
// built with plain init from outside SpringBoard does not reach the live
// server, so the handles must come from the captured aggregator.
static void vpPublish(NSDictionary *c) {
    if (!vpAggregator || !c) return;
    struct stat info;
    stat(VP_SB_CONFIG_PATH, &info);
    if (!vpTelephonyData || !vpSameStamp(&info, &vpDataStamp)) {
        vpDataStamp = info;
        vpRebuildData(c);
    }
    if (!vpTelephonyPublisher) {
        id handle = vpCallId(vpCallId(vpAggregator, "telephonyDomain"), "serverHandle");
        if (handle)
            vpTelephonyPublisher = vpAllocInit(objc_getClass("STTelephonyStatusDomainPublisher"),
                                               "initWithServerHandle:", handle);
    }
    if (!vpWifiPublisher) {
        id handle = vpCallId(vpCallId(vpAggregator, "wifiDomain"), "serverHandle");
        if (handle)
            vpWifiPublisher = vpAllocInit(objc_getClass("STWifiStatusDomainPublisher"),
                                          "initWithServerHandle:", handle);
    }
    if (vpTelephonyPublisher && vpTelephonyData)
        vpSetId(vpTelephonyPublisher, "setData:", vpTelephonyData);
    if (vpWifiPublisher && vpWifiData)
        vpSetId(vpWifiPublisher, "setData:", vpWifiData);
    {
        static int logged;
        if (!logged) {
            logged = 1;
            id readback = vpCallId(vpTelephonyPublisher, "data");
            vpLog([NSString stringWithFormat:@"telephony readback: %@",
                   [readback description] ?: @"nil"]);
        }
    }
}

// When the simulation is off we must STILL publish a coherent "no SIM, no
// Wi-Fi" payload: leaving the SystemStatus domains empty makes SpringBoard
// collapse the status bar (home screen loses its top safe area, time/battery
// glyphs overlap the widgets). Publishing SIMPresent=NO / serviceState=0 /
// wifiActive=NO keeps the bar alive with no signal and no Wi-Fi fan.
static void vpPublishDisabled(void) {
    if (!vpAggregator) return;
    if (!vpTelephonyPublisher) {
        id handle = vpCallId(vpCallId(vpAggregator, "telephonyDomain"), "serverHandle");
        if (handle)
            vpTelephonyPublisher = vpAllocInit(objc_getClass("STTelephonyStatusDomainPublisher"),
                                               "initWithServerHandle:", handle);
    }
    if (!vpWifiPublisher) {
        id handle = vpCallId(vpCallId(vpAggregator, "wifiDomain"), "serverHandle");
        if (handle)
            vpWifiPublisher = vpAllocInit(objc_getClass("STWifiStatusDomainPublisher"),
                                          "initWithServerHandle:", handle);
    }
    static id disabledTel, disabledWifi;
    if (!disabledTel) {
        Class simClass = objc_getClass("STMutableTelephonyStatusDomainSIMInfo");
        Class telClass = objc_getClass("STMutableTelephonyStatusDomainData");
        id sim = [[simClass alloc] init];
        // SIMPresent must stay YES: reporting no SIM makes SpringBoard collapse
        // the status bar / home safe area on this baseband-less guest, and the
        // collapse persists until reboot. serviceState=0 (No Service) + 0 bars
        // then shows no usable signal while keeping the bar alive.
        vpSetBool(sim, "setSIMPresent:", YES);
        // serviceState 0 (No Service) also collapses the bar; 1 (Searching)
        // keeps it alive. 0 bars + no Wi-Fi then reads as "no usable connection".
        vpSetUInt(sim, "setServiceState:", 1);
        vpSetUInt(sim, "setCellularServiceState:", 1);
        vpSetUInt(sim, "setSignalStrengthBars:", 0);
        vpSetUInt(sim, "setMaxSignalStrengthBars:", 4);
        id tel = [[telClass alloc] init];
        // Keep the radio capability present even with no SIM: reporting it
        // absent makes SpringBoard collapse the status bar / home safe area on
        // this baseband-less guest. SIMPresent=NO + serviceState=0 then renders
        // no signal and no carrier while the bar itself stays alive.
        vpSetBool(tel, "setCellularRadioCapabilityEnabled:", YES);
        vpSetBool(tel, "setRadioModuleDead:", NO);
        vpSetId(tel, "setSIMOneInfo:", sim);
        disabledTel = tel;
    }
    if (!disabledWifi) {
        id wifi = [[objc_getClass("STMutableWifiStatusDomainData") alloc] init];
        vpSetBool(wifi, "setWifiActive:", NO);
        vpSetUInt(wifi, "setSignalStrengthBars:", 0);
        disabledWifi = wifi;
    }
    if (vpTelephonyPublisher) vpSetId(vpTelephonyPublisher, "setData:", disabledTel);
    if (vpWifiPublisher) vpSetId(vpWifiPublisher, "setData:", disabledWifi);
}

// MARK: - Capture + per-tick re-assert

typedef void (*VPUpdateItemIMP)(id, SEL, int);
static VPUpdateItemIMP vpOriginalUpdateItem;

static void vpUpdateItem(id self, SEL _cmd, int item) {
    if (!vpAggregator) {
        vpAggregator = self;
        vpLog(@"aggregator captured");
    }
    // Re-assert every tick so SpringBoard's hardware-less republishes of the
    // same domains do not clear the simulated indicators.
    NSDictionary *c = vpCopyConfig();
    if (c) {
        vpWasOn = YES;
        vpPublish(c);
    } else {
        if (vpWasOn) {
            vpWasOn = NO;
            vpLog(@"simulation off: publishing no-SIM/no-Wi-Fi state");
        }
        vpPublishDisabled();
    }
    if (vpOriginalUpdateItem) vpOriginalUpdateItem(self, _cmd, item);
}

static Boolean vpInstalled;
static void vpInstall(void) {
    if (vpInstalled) return;
    Class agg = objc_getClass("SBStatusBarStateAggregator");
    if (!agg) return;
    Method m = class_getInstanceMethod(agg, sel_registerName("updateStatusBarItem:"));
    if (!m) {
        vpLog(@"updateStatusBarItem: not found");
        return;
    }
    vpOriginalUpdateItem = (VPUpdateItemIMP)method_getImplementation(m);
    method_setImplementation(m, (IMP)vpUpdateItem);
    vpInstalled = true;
    vpLog(@"status bar hook installed");
}

static void vpImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header; (void)slide;
    if (!vpInstalled && objc_getClass("SBStatusBarStateAggregator")) vpInstall();
}

__attribute__((constructor)) static void vpInitialize(void) {
    dlopen("/System/Library/PrivateFrameworks/SystemStatus.framework/SystemStatus",
           RTLD_LAZY | RTLD_LOCAL);
    dlopen("/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard",
           RTLD_LAZY | RTLD_LOCAL);
    vpInstall();
    if (!vpInstalled)
        _dyld_register_func_for_add_image(vpImageAdded);
}

int vphone_statusbarfix_version(void) { return 1; }
// libsimfix.m — SIM presence and carrier simulation for apps.
//
// A research guest has no baseband, so CommCenter reports no subscriber:
// CTTelephonyNetworkInfo returns an empty provider dictionary, a nil radio
// technology and a nil CTCarrier, and apps that gate on SIM presence or read
// the carrier for region detection see "no SIM". This hook swizzles the
// public CoreTelephony getters in the app process and answers them from
// /var/db/vphone/simfix.plist, which vphoned's device.sim.set writes in one
// atomic rename. The file is checked on every call and re-read only when its
// identity, size or modification time changed (the DeviceName pattern), so a
// host-side change reaches the next read without an app relaunch. Absent or
// disabled config passes every call through to the original implementation.
//
// SystemHook dlopens this into every app (vpIsAppPath), the same route it
// uses for libsigninfix. It swizzles rather than interposes because
// CoreTelephony lives in the dyld shared cache, which dyld interposing does
// not rebind. This is API-level presence only: no radio registration, no
// SMS or calls, and Settings' cellular rows stay hidden by the device tree.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <dlfcn.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <limits.h>

#define VP_SIM_CONFIG_PATH "/var/db/vphone/simfix.plist"
#define VP_CORE_TELEPHONY \
    "/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony"
// The service key shape CommCenter uses for the primary subscription.
#define VP_SIM_SERVICE_KEY @"0000000100000001"
#define VP_SIM_DEFAULT_RADIO @"CTRadioAccessTechnologyLTE"

static void vpLog(NSString *message) {
    os_log(OS_LOG_DEFAULT, "VPSimFix %{public}s", message.UTF8String ?: "(nil)");
    // A capped file log beside the app's own caches, readable from the host.
    char home[PATH_MAX];
    const char *h = getenv("HOME");
    snprintf(home, sizeof home, "%s/Library/Caches/vphone-simfix.log", h ? h : "/var/root");
    const char *paths[] = {
        "/var/mobile/Library/Caches/vphone-simfix.log",
        home,
    };
    for (int i = 0; i < 2; i++) {
        int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
        if (fd < 0) continue;
        struct stat info;
        if (fstat(fd, &info) == 0 && info.st_size < 256 * 1024)
            dprintf(fd, "pid=%d %s %s\n", getpid(), getprogname(), message.UTF8String ?: "(nil)");
        close(fd);
        return;
    }
}

// MARK: - Config

// The last config read from VP_SIM_CONFIG_PATH and the file it came from.
// vphoned replaces the file in one rename, so a new inode or time marks every
// write. nil means pass-through (absent, invalid or Enabled=false).
static pthread_mutex_t vpConfigLock = PTHREAD_MUTEX_INITIALIZER;
static NSDictionary *vpConfig;
static struct stat vpConfigStamp;
static Boolean vpConfigRead;

static Boolean vpSameStamp(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_size == b->st_size &&
           a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec &&
           a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec;
}

// Make vpConfig match the file. Called with vpConfigLock held.
static void vpRefreshConfig(void) {
    struct stat info;
    const Boolean present = stat(VP_SIM_CONFIG_PATH, &info) == 0;
    if (vpConfigRead &&
        (present ? vpSameStamp(&info, &vpConfigStamp) : vpConfigStamp.st_ino == 0))
        return;
    NSDictionary *config = nil;
    memset(&vpConfigStamp, 0, sizeof(vpConfigStamp));
    if (present) {
        int fd = open(VP_SIM_CONFIG_PATH, O_RDONLY | O_CLOEXEC);
        if (fd < 0 && !vpConfigRead)
            vpLog([NSString stringWithFormat:@"config open failed errno=%d (sandbox?)", errno]);
        if (fd >= 0) {
            // The stamp of what is read, not of what stat saw a moment ago.
            if (fstat(fd, &vpConfigStamp) == 0 &&
                vpConfigStamp.st_size > 0 && vpConfigStamp.st_size <= 64 * 1024) {
                UInt8 *bytes = malloc((size_t)vpConfigStamp.st_size);
                if (bytes) {
                    ssize_t count = pread(fd, bytes, (size_t)vpConfigStamp.st_size, 0);
                    if (count == vpConfigStamp.st_size) {
                        NSData *data = [NSData dataWithBytesNoCopy:bytes length:(NSUInteger)count
                                                      freeWhenDone:YES];
                        NSDictionary *plist = [NSPropertyListSerialization
                            propertyListWithData:data options:NSPropertyListImmutable
                                          format:NULL error:NULL];
                        if ([plist isKindOfClass:[NSDictionary class]] &&
                            [plist[@"Enabled"] isKindOfClass:[NSNumber class]] &&
                            [plist[@"Enabled"] boolValue])
                            config = plist;
                    } else {
                        free(bytes);
                    }
                }
            }
            close(fd);
        }
    }
    vpConfigRead = true;
    const Boolean wasOn = vpConfig != nil;
    const Boolean isOn = config != nil;
    if (wasOn != isOn)
        vpLog(isOn ? @"SIM simulation on" : @"SIM simulation off (pass-through)");
    vpConfig = config;
}

// The enabled config, retained, or nil to pass through.
static NSDictionary *vpCopyConfig(void) {
    pthread_mutex_lock(&vpConfigLock);
    vpRefreshConfig();
    NSDictionary *config = vpConfig;
    pthread_mutex_unlock(&vpConfigLock);
    return config;
}

static NSString *vpConfigString(NSDictionary *config, NSString *key, NSString *fallback) {
    NSString *value = config[key];
    return [value isKindOfClass:[NSString class]] && value.length > 0 ? value : fallback;
}

// Log the first call of each getter per process, so a host can see which
// surface an app actually reads.
#define VP_HIT(name) do { static int hit_; if (!hit_) { hit_ = 1; vpLog(@"hit " name); } } while (0)

// MARK: - Fake carrier

static id vpFakeCarrier(void) {
    Class carrierClass = objc_getClass("CTCarrier");
    if (!carrierClass)
        return nil;
    // The getters below answer for every CTCarrier instance while enabled;
    // the instance itself carries no state the hook reads.
    return [[carrierClass alloc] init];
}

// MARK: - CTCarrier getters

typedef NSString *(*VPStringIMP)(id, SEL);
typedef BOOL (*VPBoolIMP)(id, SEL);
static VPStringIMP vpOriginalCarrierName;
static VPStringIMP vpOriginalMCC;
static VPStringIMP vpOriginalMNC;
static VPStringIMP vpOriginalISO;
static VPBoolIMP vpOriginalVOIP;

static NSString *vpCarrierName(id self, SEL _cmd) {
    VP_HIT("CarrierName");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalCarrierName ? vpOriginalCarrierName(self, _cmd) : nil;
    return vpConfigString(config, @"CarrierName", @"Carrier");
}

static NSString *vpMCC(id self, SEL _cmd) {
    VP_HIT("MCC");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalMCC ? vpOriginalMCC(self, _cmd) : nil;
    return vpConfigString(config, @"MCC", @"310");
}

static NSString *vpMNC(id self, SEL _cmd) {
    VP_HIT("MNC");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalMNC ? vpOriginalMNC(self, _cmd) : nil;
    return vpConfigString(config, @"MNC", @"00");
}

static NSString *vpISO(id self, SEL _cmd) {
    VP_HIT("ISO");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalISO ? vpOriginalISO(self, _cmd) : nil;
    return vpConfigString(config, @"ISOCountry", @"us");
}

static BOOL vpVOIP(id self, SEL _cmd) {
    VP_HIT("VOIP");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalVOIP ? vpOriginalVOIP(self, _cmd) : NO;
    NSNumber *value = config[@"AllowsVOIP"];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

// MARK: - CTTelephonyNetworkInfo getters

typedef id (*VPIdIMP)(id, SEL);
static VPIdIMP vpOriginalSubscriber;
static VPIdIMP vpOriginalProviders;
static VPIdIMP vpOriginalRadio;
static VPIdIMP vpOriginalServiceRadio;

static id vpSubscriber(id self, SEL _cmd) {
    VP_HIT("Subscriber");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalSubscriber ? vpOriginalSubscriber(self, _cmd) : nil;
    return vpFakeCarrier();
}

static id vpProviders(id self, SEL _cmd) {
    VP_HIT("Providers");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalProviders ? vpOriginalProviders(self, _cmd) : nil;
    id carrier = vpFakeCarrier();
    return carrier ? @{VP_SIM_SERVICE_KEY: carrier} : @{};
}

static id vpRadio(id self, SEL _cmd) {
    VP_HIT("Radio");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalRadio ? vpOriginalRadio(self, _cmd) : nil;
    return vpConfigString(config, @"RadioAccessTechnology", VP_SIM_DEFAULT_RADIO);
}

static id vpServiceRadio(id self, SEL _cmd) {
    VP_HIT("ServiceRadio");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalServiceRadio ? vpOriginalServiceRadio(self, _cmd) : nil;
    return @{VP_SIM_SERVICE_KEY: vpConfigString(config, @"RadioAccessTechnology", VP_SIM_DEFAULT_RADIO)};
}

// Settings' cellular provider (in the shared cache) gates the Cellular row on
// the service descriptors / data service identifier, not on the public carrier
// getters above. With no baseband both are nil and the row (and SIM slot) is
// dropped. Answer them with the simulated service so the row appears.
static VPIdIMP vpOriginalDescriptors;
static VPIdIMP vpOriginalDataServiceIdentifier;

static id vpDescriptors(id self, SEL _cmd) {
    VP_HIT("Descriptors");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalDescriptors ? vpOriginalDescriptors(self, _cmd) : nil;
    id carrier = vpFakeCarrier();
    return carrier ? @{VP_SIM_SERVICE_KEY: carrier} : @{};
}

static id vpDataServiceIdentifier(id self, SEL _cmd) {
    VP_HIT("DataServiceIdentifier");
    NSDictionary *config = vpCopyConfig();
    if (!config)
        return vpOriginalDataServiceIdentifier ? vpOriginalDataServiceIdentifier(self, _cmd) : nil;
    return VP_SIM_SERVICE_KEY;
}

// MARK: - Install

static void vpSwizzle(Class cls, const char *selectorName, IMP replacement, void *original) {
    if (!cls)
        return;
    SEL selector = sel_registerName(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        vpLog([NSString stringWithFormat:@"%s not found on %s", selectorName, class_getName(cls)]);
        return;
    }
    *(IMP *)original = method_getImplementation(method);
    method_setImplementation(method, replacement);
}

static Boolean vpInstalled;

static void vpInstall(void) {
    if (vpInstalled)
        return;
    Class info = objc_getClass("CTTelephonyNetworkInfo");
    Class carrier = objc_getClass("CTCarrier");
    if (!info || !carrier)
        return;
    vpSwizzle(info, "subscriberCellularProvider", (IMP)vpSubscriber, &vpOriginalSubscriber);
    vpSwizzle(info, "serviceSubscriberCellularProviders", (IMP)vpProviders, &vpOriginalProviders);
    vpSwizzle(info, "currentRadioAccessTechnology", (IMP)vpRadio, &vpOriginalRadio);
    vpSwizzle(info, "serviceCurrentRadioAccessTechnology", (IMP)vpServiceRadio, &vpOriginalServiceRadio);
    vpSwizzle(info, "descriptors", (IMP)vpDescriptors, &vpOriginalDescriptors);
    vpSwizzle(info, "dataServiceIdentifier", (IMP)vpDataServiceIdentifier, &vpOriginalDataServiceIdentifier);
    vpSwizzle(carrier, "carrierName", (IMP)vpCarrierName, &vpOriginalCarrierName);
    vpSwizzle(carrier, "mobileCountryCode", (IMP)vpMCC, &vpOriginalMCC);
    vpSwizzle(carrier, "mobileNetworkCode", (IMP)vpMNC, &vpOriginalMNC);
    vpSwizzle(carrier, "isoCountryCode", (IMP)vpISO, &vpOriginalISO);
    vpSwizzle(carrier, "allowsVOIP", (IMP)vpVOIP, &vpOriginalVOIP);
    vpInstalled = true;
    vpLog(@"CoreTelephony getters hooked");
}

// CoreTelephony may not be loaded yet when the constructor runs; install when
// its classes appear.
static void vpImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header;
    (void)slide;
    if (!vpInstalled && objc_getClass("CTTelephonyNetworkInfo"))
        vpInstall();
}

__attribute__((constructor)) static void vpInitialize(void) {
    dlopen(VP_CORE_TELEPHONY, RTLD_LAZY | RTLD_LOCAL);
    vpInstall();
    if (!vpInstalled)
        _dyld_register_func_for_add_image(vpImageAdded);
}

int vphone_simfix_version(void) { return 1; }
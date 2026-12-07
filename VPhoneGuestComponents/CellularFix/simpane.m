// simpane.m — experiment 2b: populate the Settings cellular pane's SIM slot.
//
// The pane (PSUICellularController, SettingsCellularUI) reads PSSimStatusCache
// (SettingsCellular.framework), which fetches CTXPCServiceSubscriptionInfo /
// CTXPCServiceSubscriptionContext from CoreTelephonyClient
// (getSubscriptionInfoWithError:, getActiveContextsWithCallback:,
// getSubscriptionInfo:). With no baseband all of those answer nil/empty, so
// isAnySimPresent stays NO and the pane shows only its description card.
//
// This builds a fake subscription (one physical slot, present and good) from
// /var/db/vphone/simfix.plist and answers the cache's getters with it, plus
// the CTTelephonyNetworkInfo carrier SPIs the pane reads once a SIM exists.
// The async CT fetches are left passing through: they only write the cache's
// ivars, and every getter the pane reads is answered here.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <string.h>
#include <sys/stat.h>

#define VP_CONFIG "/var/db/vphone/simfix.plist"

// Compile-time declarations of the private CoreTelephony XPC service classes
// (runtime-resolved via objc_getClass; the framework is dlopened below).
@interface CTXPCServiceSubscriptionContext : NSObject
- (instancetype)initWithSlot:(long long)slot;
- (void)setIsSimPresent:(BOOL)value;
- (void)setIsSimGood:(BOOL)value;
- (void)setIsSimHidden:(BOOL)value;
- (void)setIsSimDataOnly:(BOOL)value;
- (void)setLabelID:(NSString *)labelID;
- (void)setLabel:(NSString *)label;
- (void)setUserDefaultVoice:(NSNumber *)value;
- (void)setUserDataPreferred:(NSNumber *)value;
@end

@interface CTXPCServiceSubscriptionInfo : NSObject
- (void)setSubscriptions:(NSArray *)value;
- (void)setSubscriptionsInUse:(NSArray *)value;
- (void)setSubscriptionsValid:(NSArray *)value;
@end

@interface CTCellularPlan : NSObject
- (instancetype)initWithProfile:(id)profile subscription:(id)subscription;
- (void)setIsHomePlan:(BOOL)value;
- (void)setPhoneNumber:(NSString *)value;
@end

@interface CTCellularPlanCarrierItem : NSObject
- (instancetype)initWithName:(NSString *)name plan:(id)plan url:(id)url
             applePaySupported:(BOOL)applePay responseType:(id)responseType
                   warningText:(NSString *)warning purchaseOption:(id)option;
@end

@interface CTCellularPlanItem : NSObject
- (instancetype)initWithCellularPlan:(id)plan uuid:(id)uuid type:(long long)type
                         phoneNumber:(id)phone cachedPhoneNumber:(id)cachedPhone
                                label:(id)label transferredStatus:(long long)transferred
          transferredToDeviceDisplayName:(id)deviceName
                supportedTransferOption:(unsigned long long)transferOption
                         settingsMode:(long long)settingsMode;
- (void)setStatus:(int)value;
- (void)setSimLocation:(long long)value;
- (void)setLockState:(long long)value;
- (void)setIsActiveDataPlan:(BOOL)value;
- (void)setIsDefaultVoice:(BOOL)value;
- (void)setIsSimStateValid:(BOOL)value;
- (void)setShouldDisplay:(BOOL)value;
- (void)setIsSelectable:(BOOL)value;
@end

static void spLog(NSString *msg) {
    os_log(OS_LOG_DEFAULT, "VPCellularGate %{public}s", msg.UTF8String ?: "(nil)");
}
#define SP_HIT(name) do { static int h_; if (!h_) { h_ = 1; spLog(@"pane hit " name); } } while (0)

static void spInvalidate(void);
static struct stat spStamp;
static Boolean spStampValid;

static NSDictionary *spConfig(void) {
    // Stamp-check like SimFix: when the host rewrites simfix.plist, drop the
    // per-process fakes and invalidate the pane's caches so an open Settings
    // pane follows carrier/number changes without a relaunch.
    struct stat st;
    Boolean present = stat(VP_CONFIG, &st) == 0;
    Boolean same = spStampValid && present &&
        st.st_dev == spStamp.st_dev && st.st_ino == spStamp.st_ino &&
        st.st_size == spStamp.st_size &&
        st.st_mtimespec.tv_sec == spStamp.st_mtimespec.tv_sec &&
        st.st_mtimespec.tv_nsec == spStamp.st_mtimespec.tv_nsec;
    Boolean wasPresent = spStampValid && spStamp.st_ino != 0;
    if (spStampValid && !same && (present || wasPresent)) {
        spLog([NSString stringWithFormat:@"pane stamp changed ino=%llu->%llu size=%lld->%lld",
               (unsigned long long)spStamp.st_ino, (unsigned long long)st.st_ino,
               (long long)spStamp.st_size, (long long)st.st_size]);
        spStamp = st;
        spInvalidate();
    } else if (!spStampValid || !same) {
        // First read (or a change seen before any pane build): just record it.
        spStamp = st;
        spStampValid = true;
    }
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@VP_CONFIG];
    if ([d[@"Enabled"] isKindOfClass:[NSNumber class]] && [d[@"Enabled"] boolValue])
        return d;
    return nil;
}
static NSString *spStr(NSString *key, NSString *fallback) {
    NSDictionary *d = spConfig();
    NSString *v = d[key];
    return [v isKindOfClass:[NSString class]] && v.length ? v : fallback;
}

// MARK: - Fake subscription

static id spContext;   // CTXPCServiceSubscriptionContext
static id spInfo;      // CTXPCServiceSubscriptionInfo
static id spPlan;      // CTCellularPlan
static id spPlanItem;  // CTCellularPlanItem
static id spCarrierItem; // CTCellularPlanCarrierItem

@interface PSSimStatusCache : NSObject
+ (instancetype)sharedInstance;
- (void)clearSubscriptionInfoAndSimStatusCache;
- (void)clearSubscriptionContextCache;
- (void)subscriptionInfoDidChange;
@end

// Pull-based stamp checks only notice a rewrite when something reads the
// config; an open pane stops reading once built. Watch the file on a 1 s main
// queue timer so any host-side rewrite invalidates and reloads regardless.
static void spStartWatcher(void) {
    static dispatch_source_t timer;
    if (timer)
        return;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        struct stat st;
        Boolean present = stat(VP_CONFIG, &st) == 0;
        Boolean same = spStampValid && present &&
            st.st_dev == spStamp.st_dev && st.st_ino == spStamp.st_ino &&
            st.st_size == spStamp.st_size &&
            st.st_mtimespec.tv_sec == spStamp.st_mtimespec.tv_sec &&
            st.st_mtimespec.tv_nsec == spStamp.st_mtimespec.tv_nsec;
        Boolean wasPresent = spStampValid && spStamp.st_ino != 0;
        if (spStampValid && !same && (present || wasPresent)) {
            spStamp = st;
            spInvalidate();
        } else if (!spStampValid || !same) {
            spStamp = st;
            spStampValid = true;
        }
    });
    dispatch_resume(timer);
}

// Reload whichever Settings list controller is on screen so an open pane
// rebuilds its specifiers from the fresh fakes; the notification alone is not
// guaranteed to reach every controller version.
static void spReloadVC(UIViewController *vc, int depth) {
    if (!vc || depth > 6)
        return;
    if ([vc respondsToSelector:@selector(reloadSpecifiers)])
        [vc performSelector:@selector(reloadSpecifiers)];
    for (UIViewController *child in vc.childViewControllers)
        spReloadVC(child, depth + 1);
    spReloadVC(vc.presentedViewController, depth + 1);
    if ([vc isKindOfClass:[UINavigationController class]])
        spReloadVC([(UINavigationController *)vc topViewController], depth + 1);
}

static void spReloadOpenPane(void) {
    UIViewController *root = UIApplication.sharedApplication.keyWindow.rootViewController;
    spReloadVC(root, 0);
}

// Drop the per-process fakes and tell the pane its caches are stale; the
// controller reloads on PSSimStatusChangedNotification, so an open pane picks
// up a host-side config rewrite without relaunching Preferences.
// The cache touch must NOT run synchronously: spConfig can be called from
// inside +[PSSimStatusCache sharedInstance]'s dispatch_once block (through our
// swizzled getters), and calling sharedInstance again there deadlocks the once.
static void spInvalidate(void) {
    spContext = nil;
    spInfo = nil;
    spPlan = nil;
    spPlanItem = nil;
    spCarrierItem = nil;
    spLog(@"pane config changed, fakes dropped");
    dispatch_async(dispatch_get_main_queue(), ^{
        Class cache = objc_getClass("PSSimStatusCache");
        if (cache) {
            PSSimStatusCache *shared = [cache sharedInstance];
            [shared clearSubscriptionInfoAndSimStatusCache];
            [shared clearSubscriptionContextCache];
            [shared subscriptionInfoDidChange];
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:@"PSSimStatusChangedNotification"
                                                            object:nil];
        spReloadOpenPane();
    });
}

// CTCellularPlan reads iccid off the subscription context; the XPC service
// class does not implement it in-guest (no baseband ever populates it).
static id spCtxIccid(id self, SEL cmd) {
    return @"8955101234567890123";
}
// CTCellularPlan.planDescription asks the subscription context for its own
// planDescription/carrierName; the XPC class lacks them in-guest.
static id spCtxCarrierName(id self, SEL cmd) {
    return spStr(@"CarrierName", @"Carrier");
}
static id spCtxDataUsage(id self, SEL cmd) {
    return @{};
}
static int spCtxPlanStatus(id self, SEL cmd) {
    return 1;
}
// The SIM detail group reads these off the plan item on some paths; the real
// class only has them on CTCellularPlan. Answer 0 instead of forwarding (a
// double-returning selector through the id-signature forwarder crashes).
static double spZeroDate(id self, SEL cmd) {
    return 0.0;
}

// The pane reads many optional getters off these objects that a baseband-less
// guest never populates. Answer unknown selectors with nil/0 instead of
// crashing on doesNotRecognizeSelector.
static NSMethodSignature *spForwardSig(id self, SEL cmd, SEL sel) {
    spLog([NSString stringWithFormat:@"pane sigfor %s on %s",
           sel_getName(sel), class_getName(object_getClass(self))]);
    return [NSMethodSignature signatureWithObjCTypes:"@16@0:8"];
}
static void spForwardInvocation(id self, NSInvocation *inv) {
    spLog([NSString stringWithFormat:@"pane forward %s on %s",
           sel_getName(inv.selector), class_getName(object_getClass(self))]);
    id nilValue = nil;
    [inv setReturnValue:&nilValue];
}
static void spAddForwarding(Class cls) {
    if (!cls)
        return;
    class_addMethod(cls, sel_registerName("methodSignatureForSelector:"),
                    (IMP)spForwardSig, "@24@0:8:16");
    class_addMethod(cls, sel_registerName("forwardInvocation:"),
                    (IMP)spForwardInvocation, "v24@0:8@16");
}

static void spBuild(void) {
    if (spContext)
        return;
    if (!spConfig())
        return;
    Class ctxCls = objc_getClass("CTXPCServiceSubscriptionContext");
    Class infoCls = objc_getClass("CTXPCServiceSubscriptionInfo");
    if (!ctxCls || !infoCls)
        return;
    class_addMethod(ctxCls, sel_registerName("iccid"), (IMP)spCtxIccid, "@16@0:8");
    class_addMethod(ctxCls, sel_registerName("planDescription"), (IMP)spCtxCarrierName, "@16@0:8");
    class_addMethod(ctxCls, sel_registerName("carrierName"), (IMP)spCtxCarrierName, "@16@0:8");
    class_addMethod(ctxCls, sel_registerName("dataUsage"), (IMP)spCtxDataUsage, "@16@0:8");
    class_addMethod(ctxCls, sel_registerName("planStatus"), (IMP)spCtxPlanStatus, "i16@0:8");
    class_addMethod(ctxCls, sel_registerName("status"), (IMP)spCtxPlanStatus, "i16@0:8");
    Class itemCls0 = objc_getClass("CTCellularPlanItem");
    if (itemCls0) {
        class_addMethod(itemCls0, sel_registerName("billingStartDate"), (IMP)spZeroDate, "d16@0:8");
        class_addMethod(itemCls0, sel_registerName("billingEndDate"), (IMP)spZeroDate, "d16@0:8");
        class_addMethod(itemCls0, sel_registerName("timestamp"), (IMP)spZeroDate, "d16@0:8");
    }
    spAddForwarding(ctxCls);
    CTXPCServiceSubscriptionContext *ctx = [[ctxCls alloc] initWithSlot:1];
    if (!ctx)
        return;
    [ctx setIsSimPresent:YES];
    [ctx setIsSimGood:YES];
    [ctx setIsSimHidden:NO];
    [ctx setIsSimDataOnly:NO];
    [ctx setLabelID:@"Primary"];
    [ctx setLabel:spStr(@"CarrierName", @"Carrier")];
    [ctx setUserDefaultVoice:@YES];
    [ctx setUserDataPreferred:@YES];
    CTXPCServiceSubscriptionInfo *info = [[infoCls alloc] init];
    [info setSubscriptions:@[ctx]];
    [info setSubscriptionsInUse:@[ctx]];
    [info setSubscriptionsValid:@[ctx]];
    spContext = ctx;
    spInfo = info;
    Class planCls = objc_getClass("CTCellularPlan");
    if (planCls) {
        spAddForwarding(planCls);
        CTCellularPlan *plan = [[planCls alloc] initWithProfile:nil subscription:ctx];
        [plan setIsHomePlan:YES];
        spPlan = plan;
    }
    Class itemCls = objc_getClass("CTCellularPlanCarrierItem");
    if (itemCls) {
        spAddForwarding(itemCls);
        spCarrierItem = [[itemCls alloc] initWithName:spStr(@"CarrierName", @"Carrier")
                                                 plan:spPlan url:nil applePaySupported:NO
                                         responseType:nil warningText:nil purchaseOption:nil];
    }
    Class planItemCls = objc_getClass("CTCellularPlanItem");
    if (planItemCls && spPlan) {
        spAddForwarding(planItemCls);
        CTCellularPlanItem *pi = [[planItemCls alloc]
            initWithCellularPlan:spPlan uuid:[NSUUID UUID] type:0
                     phoneNumber:nil cachedPhoneNumber:nil
                            label:ctx
               transferredStatus:0 transferredToDeviceDisplayName:nil
         supportedTransferOption:0 settingsMode:1];
        [pi setStatus:1];
        [pi setSimLocation:1];
        [pi setLockState:0];
        [pi setIsActiveDataPlan:YES];
        [pi setIsDefaultVoice:YES];
        [pi setIsSimStateValid:YES];
        [pi setShouldDisplay:YES];
        [pi setIsSelectable:YES];
        spPlanItem = pi;
    }
    spLog([NSString stringWithFormat:@"pane fake subscription built: %@", [ctx description]]);
}

// MARK: - PSSimStatusCache getters

static id spSubscriptionContexts(id self, SEL cmd) {
    SP_HIT("subscriptionContexts");
    spBuild();
    return spContext ? @[spContext] : @[];
}
static id spSubscriptionContextsLock(id self, SEL cmd, BOOL locked) {
    SP_HIT("subscriptionContextsHasCacheLock");
    spBuild();
    return spContext ? @[spContext] : @[];
}
static id spSubscriptionInfo(id self, SEL cmd) {
    SP_HIT("subscriptionInfo");
    spBuild();
    return spInfo;
}
static id spSubscriptionsInUse(id self, SEL cmd) {
    SP_HIT("subscriptionsInUse");
    spBuild();
    return spContext ? @[spContext] : @[];
}
static id spCurrentDataContext(id self, SEL cmd) {
    SP_HIT("currentDataSubscriptionContext");
    spBuild();
    return spContext;
}
static id spActiveDataContext(id self, SEL cmd) {
    SP_HIT("activeDataSubscriptionContext");
    spBuild();
    return spContext;
}
static id spDefaultVoiceContext(id self, SEL cmd) {
    SP_HIT("defaultVoiceSubscriptionContext");
    spBuild();
    return spContext;
}
static id spUserDefaultVoiceContext(id self, SEL cmd) {
    SP_HIT("userDefaultVoiceSubscriptionContext");
    spBuild();
    return spContext;
}
static BOOL spIsAnySimPresent(id self, SEL cmd) {
    SP_HIT("isAnySimPresent");
    return spConfig() != nil;
}
static BOOL spIsSIMMissing(id self, SEL cmd) {
    SP_HIT("isSIMMissing");
    return spConfig() == nil;
}
static BOOL spIsDualSimCapable(id self, SEL cmd) {
    SP_HIT("isDualSimCapable");
    return NO;
}
static BOOL spIsSlotActiveDataSlot(id self, SEL cmd, long long slot) {
    SP_HIT("isSlotActiveDataSlot");
    return slot == 1 && spConfig() != nil;
}

// Observe-only: status vocabulary and hardware type still unknown.
static id (*spOrigSimStatus)(id, SEL, id);
static id spSimStatus(id self, SEL cmd, id ctx) {
    id r = spOrigSimStatus ? spOrigSimStatus(self, cmd, ctx) : nil;
    SP_HIT("simStatus");
    spLog([NSString stringWithFormat:@"pane simStatus orig=%@", r ?: @"nil"]);
    return r;
}
static long long (*spOrigSimHardwareInfo)(id, SEL, id);
static long long spSimHardwareInfo(id self, SEL cmd, id ctx) {
    SP_HIT("simHardwareInfo");
    if (spConfig())
        return 1; // physical slot
    return spOrigSimHardwareInfo ? spOrigSimHardwareInfo(self, cmd, ctx) : 0;
}
static id (*spOrigSimHardwareTypeDict)(id, SEL);
static id spSimHardwareTypeDict(id self, SEL cmd) {
    SP_HIT("simHardwareTypeDict");
    if (spConfig())
        return @{@1: @1}; // slot 1 -> physical
    return spOrigSimHardwareTypeDict ? spOrigSimHardwareTypeDict(self, cmd) : nil;
}
static BOOL (*spOrigEuiccSlotConfigured)(id, SEL);
static BOOL spEuiccSlotConfigured(id self, SEL cmd) {
    SP_HIT("isEuiccSimSlotConfigured");
    if (spConfig())
        return NO;
    return spOrigEuiccSlotConfigured ? spOrigEuiccSlotConfigured(self, cmd) : NO;
}

// MARK: - SIM status (CoreTelephonyClient)

static id (*spOrigSIMStatus)(id, SEL, id, NSError **);
static id spSIMStatus(id self, SEL cmd, id ctx, NSError **err) {
    SP_HIT("getSIMStatus");
    if (!spConfig())
        return spOrigSIMStatus ? spOrigSIMStatus(self, cmd, ctx, err) : nil;
    // kCTSIMSupportSIMStatusReady is an NSString *const variable: dlsym gives
    // the variable's address, dereference for the string object.
    void *sym = dlsym(RTLD_DEFAULT, "kCTSIMSupportSIMStatusReady");
    NSString *ready = sym ? (__bridge NSString *)*(void **)sym : nil;
    if (err)
        *err = nil;
    return ready ?: @"Ready";
}

// MARK: - CTTelephonyNetworkInfo carrier SPIs

static BOOL spCarrierName(id self, SEL cmd, id *out, id ctx, NSError **err) {
    SP_HIT("getCarrierName");
    if (!spConfig())
        return NO;
    if (out)
        *out = spStr(@"CarrierName", @"Carrier");
    return YES;
}
static BOOL spMCCISO(id self, SEL cmd, id *mcc, id *iso, id ctx, NSError **err) {
    SP_HIT("getMobileCountryCode");
    if (!spConfig())
        return NO;
    if (mcc)
        *mcc = spStr(@"MCC", @"310");
    if (iso)
        *iso = spStr(@"ISOCountry", @"us");
    return YES;
}
static BOOL spMNC(id self, SEL cmd, id *out, id ctx, NSError **err) {
    SP_HIT("getMobileNetworkCode");
    if (!spConfig())
        return NO;
    if (out)
        *out = spStr(@"MNC", @"00");
    return YES;
}
static BOOL spVOIP(id self, SEL cmd, BOOL *out, id ctx, NSError **err) {
    SP_HIT("getAllowsVOIP");
    if (!spConfig())
        return NO;
    if (out)
        *out = YES;
    return YES;
}

// MARK: - PSUICellularPlanManagerCache (SIM row data source)

static id spPlanItems(id self, SEL cmd) {
    SP_HIT("planItems");
    spBuild();
    id item = spPlanItem ?: spPlan;
    return item ? @[item] : @[];
}
static id spCarrierItems(id self, SEL cmd) {
    SP_HIT("carrierItems");
    spBuild();
    return spCarrierItem ? @[spCarrierItem] : @[];
}
static id spPlanItemForContext(id self, SEL cmd, id ctx) {
    SP_HIT("planItemForSubscriptionContext");
    spBuild();
    return spPlanItem ?: spPlan;
}
static id spPlanFromReference(id self, SEL cmd, id ref) {
    SP_HIT("planFromReference");
    spBuild();
    return spPlanItem ?: spPlan;
}
static id spContextForPlanItem(id self, SEL cmd, id item, id cached) {
    SP_HIT("subscriptionContextForPlanItem");
    spBuild();
    return spContext;
}
static id spSelectedPlanItem(id self, SEL cmd) {
    SP_HIT("selectedPlanItem");
    spBuild();
    return spPlanItem ?: spPlan;
}
static id spEmbeddedPlanItems(id self, SEL cmd) {
    SP_HIT("embeddedPlanItems");
    spBuild();
    id item = spPlanItem ?: spPlan;
    return item ? @[item] : @[];
}
static BOOL spHasSubscriptions(id self, SEL cmd) {
    SP_HIT("hasSubscriptions");
    return spConfig() != nil;
}
static BOOL spCarrierItemFlowSupported(id self, SEL cmd) {
    SP_HIT("isCarrierItemFlowSupported");
    return spConfig() != nil;
}
static BOOL spCarrierItemBeingFetched(id self, SEL cmd) {
    SP_HIT("isCarrierItemBeingFetched");
    return NO;
}
static BOOL spCarrierListFetchInProgress(id self, SEL cmd) {
    SP_HIT("carrierListFetchInProgress");
    return NO;
}
static BOOL (*spOrigShouldShowNewUI)(id, SEL);
static BOOL spShouldShowNewUI(id self, SEL cmd) {
    BOOL orig = spOrigShouldShowNewUI ? spOrigShouldShowNewUI(self, cmd) : NO;
    SP_HIT("shouldShowNewUI");
    spLog([NSString stringWithFormat:@"pane shouldShowNewUI orig=%d (pass)", (int)orig]);
    return orig;
}

// Dump the built specifier tree so the missing SIMs group can be located.
static id (*spOrigSpecifiers)(id, SEL);
static id spSpecifiers(id self, SEL cmd) {
    id r = spOrigSpecifiers ? spOrigSpecifiers(self, cmd) : nil;
    SP_HIT("specifiers-tree");
    NSString *d = [r description];
    if (d.length > 3000)
        d = [d substringToIndex:3000];
    spLog([NSString stringWithFormat:@"pane specifiers tree: %@", d]);
    return r;
}

// MARK: - PSUICellularController section gates

static BOOL spShouldShowCarrierGroup(id self, SEL cmd) {
    // Original not called: its body can create flows / touch UI state.
    SP_HIT("_shouldShowCarrierItemGroup");
    return spConfig() != nil;
}
static BOOL (*spOrigNoSIMsUI)(id, SEL);
static BOOL spNoSIMsUI(id self, SEL cmd) {
    BOOL orig = spOrigNoSIMsUI ? spOrigNoSIMsUI(self, cmd) : NO;
    SP_HIT("shouldShowNoSIMsOrActivatePlansUI");
    spLog([NSString stringWithFormat:@"pane shouldShowNoSIMsOrActivatePlansUI orig=%d -> 0", (int)orig]);
    return spConfig() != nil ? NO : orig;
}
static BOOL (*spOrigChinaRegion)(id, SEL);
static BOOL spChinaRegion(id self, SEL cmd) {
    BOOL orig = spOrigChinaRegion ? spOrigChinaRegion(self, cmd) : NO;
    SP_HIT("sf_isChinaRegionCellularDevice");
    spLog([NSString stringWithFormat:@"pane sf_isChinaRegionCellularDevice orig=%d (pass)", (int)orig]);
    return orig;
}

// MARK: - PSUICarrierItemGroup: force the carrier-items path on

static id (*spOrigCarrierGroupInit)(id, SEL, id, id, BOOL);
static id spCarrierGroupInit(id self, SEL cmd, id lc, id gs, BOOL show) {
    SP_HIT("carrierGroupInit");
    spLog([NSString stringWithFormat:@"pane carrierGroupInit show=%d -> 1", (int)show]);
    return spOrigCarrierGroupInit ? spOrigCarrierGroupInit(self, cmd, lc, gs, YES) : nil;
}
static id (*spOrigCarrierGroupInit2)(id, SEL, id, id, id, id, BOOL);
static id spCarrierGroupInit2(id self, SEL cmd, id lc, id gs, id pm, id ctpm, BOOL show) {
    SP_HIT("carrierGroupInit2");
    spLog([NSString stringWithFormat:@"pane carrierGroupInit2 show=%d -> 1", (int)show]);
    return spOrigCarrierGroupInit2 ? spOrigCarrierGroupInit2(self, cmd, lc, gs, pm, ctpm, YES) : nil;
}

// The menus group's debug os_log ("menus: plan item: %@, context: %@") crashes
// in os_log flatten with the fake objects; its whole log block is gated on
// getLogger, so answer nil to skip it.
static id spNullLogger(id self, SEL cmd) {
    return nil;
}

// The menus group skips the SIM row when carrierName is nil (no CommCenter
// carrier on a baseband-less guest). Answer it from the simulated config.
static id spCarrierNameOfPlan(id self, SEL cmd) {
    SP_HIT("planCarrierName");
    return spConfig() ? spStr(@"CarrierName", @"Carrier") : nil;
}

static BOOL (*spOrigShouldShowDataPlans)(id, SEL);
static BOOL spShouldShowDataPlans(id self, SEL cmd) {
    BOOL orig = spOrigShouldShowDataPlans ? spOrigShouldShowDataPlans(self, cmd) : NO;
    SP_HIT("shouldShowDataPlans");
    spLog([NSString stringWithFormat:@"pane shouldShowDataPlans orig=%d -> %d",
           (int)orig, spConfig() != nil]);
    return spConfig() != nil ? YES : orig;
}
static BOOL (*spOrigShowDataPlanOnly)(id, SEL);
static BOOL spShowDataPlanOnly(id self, SEL cmd) {
    BOOL orig = spOrigShowDataPlanOnly ? spOrigShowDataPlanOnly(self, cmd) : NO;
    SP_HIT("showDataPlanOnly");
    spLog([NSString stringWithFormat:@"pane showDataPlanOnly orig=%d (pass)", (int)orig]);
    return orig;
}

// MARK: - SIM detail page
//
// Apple's PSUIDataPlanDetailsController dies silently in viewDidLoad on a
// baseband-less guest (system bundle/XPC paths). Push a plain UIKit detail
// table built from the simulated config instead: same information, no system
// fatal paths.

@interface SPDetailVC : UITableViewController
@end

@implementation SPDetailVC {
    NSArray<NSArray<NSString *> *> *_rows;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SIM 详情";
    _rows = @[
        @[@"运营商", spStr(@"CarrierName", @"Carrier")],
        @[@"电话号码", spStr(@"PhoneNumber", @"")],
        @[@"MCC", spStr(@"MCC", @"")],
        @[@"MNC", spStr(@"MNC", @"")],
        @[@"国家/地区", spStr(@"ISOCountry", @"")],
        @[@"无线技术", spStr(@"RadioAccessTechnology", @"")],
        @[@"SIM 状态", @"活跃"],
        @[@"槽位", @"1"],
        @[@"默认数据/语音", @"是"],
    ];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return _rows.count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"c"];
    if (!c)
        c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"c"];
    NSArray *r = _rows[ip.row];
    c.textLabel.text = r[0];
    c.detailTextLabel.text = r[1];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}
@end

// MARK: - SIM detail wiring
//
// The fake subscription's SIM row is created without a detail controller, so
// tapping it (or its info accessory) does nothing. Give those rows the real
// PSUIDataPlanDetailsController; its specifier groups read plan getters that
// the fakes already answer.

@interface PSSpecifier : NSObject
- (void)setDetailControllerClass:(Class)cls;
- (Class)detailControllerClass;
@end

@interface PSListController : UIViewController
- (id)specifierAtIndexPath:(id)indexPath;
- (void)showController:(id)controller;
- (id)initWithParentSpecifier:(id)specifier;
@end

static id (*spOrigPrefSpec)(id, SEL, id, id, SEL, SEL, Class, long long, Class);
// Tag SIM rows so didSelect can push the custom detail VC. We must NOT set
// detailControllerClass to PSUIDataPlanDetailsController: with it set, the
// original didSelect (and the SwiftUI representable path) constructs Apple's
// controller, whose viewDidLoad dies in configurePlanSpecifiers on the fakes.
static const void *spSIMRowTag = &spSIMRowTag;
static id spPrefSpec(id self, SEL cmd, id name, id target, SEL set, SEL get,
                     Class detail, long long cell, Class edit) {
    id r = spOrigPrefSpec ? spOrigPrefSpec(self, cmd, name, target, set, get, detail, cell, edit) : nil;
    if (r && [name isKindOfClass:[NSString class]]) {
        NSString *carrier = spStr(@"CarrierName", @"Carrier");
        if ([name isEqualToString:carrier] || [name containsString:@"SIM"] ||
            [name containsString:@"选项"] || [name containsString:@"Options"]) {
            NSString *props = [[r valueForKey:@"properties"] description];
            if (props.length > 300)
                props = [props substringToIndex:300];
            spLog([NSString stringWithFormat:@"pane row %@ detail=%@ props=%@", name, detail, props]);
        }
        if (!detail && ([name isEqualToString:carrier] || [name containsString:@"SIM"])) {
            objc_setAssociatedObject(r, spSIMRowTag, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            spLog([NSString stringWithFormat:@"pane SIM row tagged %@", name]);
        }
    }
    return r;
}

// Diagnostic: does a row tap reach the list controller, and is it a SIM row?
static void (*spOrigDidSelect)(id, SEL, id, id);
static void spDidSelect(id self, SEL cmd, id tv, id indexPath) {
    PSListController *lc = (PSListController *)self;
    id spec = nil;
    if ([self respondsToSelector:@selector(specifierAtIndexPath:)])
        spec = [self performSelector:@selector(specifierAtIndexPath:) withObject:indexPath];
    NSString *ident = [spec valueForKey:@"identifier"];
    BOOL isSIM = spec && objc_getAssociatedObject(spec, spSIMRowTag) != nil;
    spLog([NSString stringWithFormat:@"pane didSelect ident=%@ sim=%d", ident, isSIM]);
    if (isSIM) {
        // Push only the custom UIKit detail; never call the original, which
        // would construct Apple's fatal PSUIDataPlanDetailsController.
        UINavigationController *nav = lc.navigationController;
        if (nav) {
            SPDetailVC *vc = [[SPDetailVC alloc] initWithStyle:UITableViewStyleGrouped];
            spLog(@"pane detail push custom VC");
            [nav pushViewController:vc animated:YES];
        }
        return;
    }
    if (spOrigDidSelect)
        spOrigDidSelect(self, cmd, tv, indexPath);
}

static void spWireDetail(void) {
    Class spec = objc_getClass("PSSpecifier");
    if (!spec)
        return;
    Method m = class_getClassMethod(spec, sel_registerName("preferenceSpecifierNamed:target:set:get:detail:cell:edit:"));
    if (!m)
        return;
    spOrigPrefSpec = (id (*)(id, SEL, id, id, SEL, SEL, Class, long long, Class))method_getImplementation(m);
    method_setImplementation(m, (IMP)spPrefSpec);
    Class plc = objc_getClass("PSListController");
    Method dm = class_getInstanceMethod(plc, sel_registerName("tableView:didSelectRowAtIndexPath:"));
    if (dm) {
        spOrigDidSelect = (void (*)(id, SEL, id, id))method_getImplementation(dm);
        method_setImplementation(dm, (IMP)spDidSelect);
    }
}

// MARK: - SIM selection persistence
//
// Selecting the SIM as default data/voice normally persists through
// CommCenter / CellularPlanDaemon, absent on the guest, so the UI check
// reverts. Keep the selection in Preferences' own defaults and answer the
// read-back getters from it; the select SPIs record locally and never reach
// the dead daemon (their completion blocks are not invoked).

static BOOL spSelectedData = YES;
static BOOL spSelectedVoice = YES;

static void spLoadSelection(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d objectForKey:@"VPSimSelectedData"])
        spSelectedData = [d boolForKey:@"VPSimSelectedData"];
    if ([d objectForKey:@"VPSimSelectedVoice"])
        spSelectedVoice = [d boolForKey:@"VPSimSelectedVoice"];
}
static void spSaveSelection(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:spSelectedData forKey:@"VPSimSelectedData"];
    [d setBool:spSelectedVoice forKey:@"VPSimSelectedVoice"];
    [d synchronize];
}

static void spSelectData(id self, SEL cmd, id plan, void *completion) {
    SP_HIT("didSelectPlanForData");
    spSelectedData = YES;
    spSaveSelection();
}
static void spSelectVoice(id self, SEL cmd, id plan, void *completion) {
    SP_HIT("didSelectPlanForDefaultVoice");
    spSelectedVoice = YES;
    spSaveSelection();
}
static void spSelectItem(id self, SEL cmd, id item, BOOL enable, void *completion) {
    SP_HIT("didSelectPlanItem");
    spSelectedData = enable;
    spSaveSelection();
}
static BOOL spIsSelected(id self, SEL cmd) {
    SP_HIT("isSelected");
    return spSelectedData;
}
static id spIsSelectedOverride(id self, SEL cmd) {
    SP_HIT("isSelectedOverride");
    return spSelectedData ? @YES : @NO;
}
static BOOL spIsActiveDataPlan(id self, SEL cmd) {
    SP_HIT("isActiveDataPlan");
    return spSelectedData;
}
static BOOL spIsDefaultVoice(id self, SEL cmd) {
    SP_HIT("isDefaultVoice");
    return spSelectedVoice;
}

// MARK: - Install

static void spSwizzle(Class cls, const char *sel, IMP repl, void *orig) {
    if (!cls)
        return;
    Method m = class_getInstanceMethod(cls, sel_registerName(sel));
    if (!m) {
        spLog([NSString stringWithFormat:@"pane %s NOT FOUND", sel]);
        return;
    }
    if (orig)
        *(IMP *)orig = method_getImplementation(m);
    method_setImplementation(m, repl);
}

static Boolean spInstalled;

static void spInstall(void) {
    if (spInstalled)
        return;
    Class cache = objc_getClass("PSSimStatusCache");
    Class info = objc_getClass("CTTelephonyNetworkInfo");
    Class client = objc_getClass("CoreTelephonyClient");
    Class ui0 = objc_getClass("PSUICellularController");
    Class pm0 = objc_getClass("PSUICellularPlanManagerCache");
    if (!cache || !info || !ui0 || !pm0)
        return;
    spSwizzle(client, "getSIMStatus:error:", (IMP)spSIMStatus, &spOrigSIMStatus);
    spSwizzle(cache, "subscriptionContexts", (IMP)spSubscriptionContexts, NULL);
    spSwizzle(cache, "subscriptionContextsHasCacheLock:", (IMP)spSubscriptionContextsLock, NULL);
    spSwizzle(cache, "subscriptionInfo", (IMP)spSubscriptionInfo, NULL);
    spSwizzle(cache, "subscriptionsInUse", (IMP)spSubscriptionsInUse, NULL);
    spSwizzle(cache, "currentDataSubscriptionContext", (IMP)spCurrentDataContext, NULL);
    spSwizzle(cache, "activeDataSubscriptionContext", (IMP)spActiveDataContext, NULL);
    spSwizzle(cache, "defaultVoiceSubscriptionContext", (IMP)spDefaultVoiceContext, NULL);
    spSwizzle(cache, "userDefaultVoiceSubscriptionContext", (IMP)spUserDefaultVoiceContext, NULL);
    spSwizzle(cache, "isAnySimPresent", (IMP)spIsAnySimPresent, NULL);
    spSwizzle(cache, "isSIMMissing", (IMP)spIsSIMMissing, NULL);
    spSwizzle(cache, "isDualSimCapable", (IMP)spIsDualSimCapable, NULL);
    spSwizzle(cache, "isSlotActiveDataSlot:", (IMP)spIsSlotActiveDataSlot, NULL);
    spSwizzle(cache, "simStatus:", (IMP)spSimStatus, &spOrigSimStatus);
    spSwizzle(cache, "simHardwareInfo:", (IMP)spSimHardwareInfo, &spOrigSimHardwareInfo);
    spSwizzle(cache, "simHardwareTypeDict", (IMP)spSimHardwareTypeDict, &spOrigSimHardwareTypeDict);
    spSwizzle(cache, "isEuiccSimSlotConfigured", (IMP)spEuiccSlotConfigured, &spOrigEuiccSlotConfigured);
    spSwizzle(info, "getCarrierName:forContext:withError:", (IMP)spCarrierName, NULL);
    spSwizzle(info, "getMobileCountryCode:andIsoCountryCode:forContext:withError:", (IMP)spMCCISO, NULL);
    spSwizzle(info, "getMobileNetworkCode:forContext:withError:", (IMP)spMNC, NULL);
    spSwizzle(info, "getAllowsVOIP:forContext:withError:", (IMP)spVOIP, NULL);
    Class ui = objc_getClass("PSUICellularController");
    Class pm = objc_getClass("PSUICellularPlanManagerCache");
    spSwizzle(pm, "planItems", (IMP)spPlanItems, NULL);
    spSwizzle(pm, "carrierItems", (IMP)spCarrierItems, NULL);
    spSwizzle(pm, "cachedCarrierItems", (IMP)spCarrierItems, NULL);
    spSwizzle(pm, "planItemForSubscriptionContext:", (IMP)spPlanItemForContext, NULL);
    spSwizzle(pm, "planFromReferenceSafe:", (IMP)spPlanFromReference, NULL);
    spSwizzle(pm, "planFromReference:", (IMP)spPlanFromReference, NULL);
    spSwizzle(pm, "subscriptionContextForPlanItem:cachedSubscriptionContexts:", (IMP)spContextForPlanItem, NULL);
    spSwizzle(pm, "selectedPlanItem", (IMP)spSelectedPlanItem, NULL);
    spSwizzle(pm, "embeddedPlanItems", (IMP)spEmbeddedPlanItems, NULL);
    spSwizzle(pm, "hasSubscriptions", (IMP)spHasSubscriptions, NULL);
    spSwizzle(pm, "isCarrierItemFlowSupported", (IMP)spCarrierItemFlowSupported, NULL);
    spSwizzle(pm, "isCarrierItemBeingFetched", (IMP)spCarrierItemBeingFetched, NULL);
    spSwizzle(pm, "carrierListFetchInProgress", (IMP)spCarrierListFetchInProgress, NULL);
    spSwizzle(pm, "shouldShowNewUI", (IMP)spShouldShowNewUI, &spOrigShouldShowNewUI);
    spSwizzle(ui, "_shouldShowCarrierItemGroup", (IMP)spShouldShowCarrierGroup, NULL);
    spSwizzle(ui, "shouldShowDataPlans", (IMP)spShouldShowDataPlans, &spOrigShouldShowDataPlans);
    spSwizzle(ui, "showDataPlanOnly", (IMP)spShowDataPlanOnly, &spOrigShowDataPlanOnly);
    Class cig = objc_getClass("PSUICarrierItemGroup");
    spSwizzle(objc_getClass("PSUISubscriptionContextMenusGroup"), "getLogger", (IMP)spNullLogger, NULL);
    spSwizzle(objc_getClass("PSUICellularPlanListGroup"), "getLogger", (IMP)spNullLogger, NULL);
    spSwizzle(objc_getClass("PSUICarrierItemGroup"), "getLogger", (IMP)spNullLogger, NULL);
    spSwizzle(objc_getClass("CTCellularPlan"), "carrierName", (IMP)spCarrierNameOfPlan, NULL);
    spSwizzle(objc_getClass("CTCellularPlanItem"), "carrierName", (IMP)spCarrierNameOfPlan, NULL);
    spSwizzle(objc_getClass("CTCellularPlanItem"), "name", (IMP)spCarrierNameOfPlan, NULL);
    Class pmgr = objc_getClass("CTCellularPlanManager");
    spSwizzle(pmgr, "didSelectPlanForData:completion:", (IMP)spSelectData, NULL);
    spSwizzle(pmgr, "didSelectPlanForDefaultVoice:completion:", (IMP)spSelectVoice, NULL);
    spSwizzle(pmgr, "didSelectPlanItem:isEnable:completion:", (IMP)spSelectItem, NULL);
    spSwizzle(objc_getClass("CTCellularPlanItem"), "isSelected", (IMP)spIsSelected, NULL);
    spSwizzle(objc_getClass("CTCellularPlanItem"), "isSelectedOverride", (IMP)spIsSelectedOverride, NULL);
    spSwizzle(objc_getClass("CTCellularPlanItem"), "isActiveDataPlan", (IMP)spIsActiveDataPlan, NULL);
    spSwizzle(objc_getClass("CTCellularPlanItem"), "isDefaultVoice", (IMP)spIsDefaultVoice, NULL);
    spLoadSelection();
    spStartWatcher();
    spWireDetail();
    spSwizzle(cig, "initWithListController:groupSpecifier:showCarrierItems:",
              (IMP)spCarrierGroupInit, &spOrigCarrierGroupInit);
    spSwizzle(cig, "initWithListController:groupSpecifier:planManager:ctPlanManager:showCarrierItems:",
              (IMP)spCarrierGroupInit2, &spOrigCarrierGroupInit2);
    spSwizzle(ui, "shouldShowNoSIMsOrActivatePlansUI", (IMP)spNoSIMsUI, &spOrigNoSIMsUI);
    spSwizzle(objc_getClass("UIDevice"), "sf_isChinaRegionCellularDevice", (IMP)spChinaRegion, &spOrigChinaRegion);
    spInstalled = true;
    spLog(@"pane hooks installed");
}

static void spImageAdded(const struct mach_header *h, intptr_t s) {
    (void)h;
    (void)s;
    spInstall();
}

__attribute__((constructor)) static void spInitialize(void) {
    dlopen("/System/Library/PrivateFrameworks/SettingsCellular.framework/SettingsCellular", RTLD_LAZY | RTLD_LOCAL);
    dlopen("/System/Library/PrivateFrameworks/SettingsCellularUI.framework/SettingsCellularUI", RTLD_LAZY | RTLD_LOCAL);
    dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_LAZY | RTLD_LOCAL);
    spInstall();
    if (!spInstalled)
        _dyld_register_func_for_add_image(spImageAdded);
}
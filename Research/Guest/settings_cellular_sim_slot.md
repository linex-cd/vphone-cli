# Showing the Cellular / SIM-slot row in Settings (iPhone guest)

Status 2026-12-02 (later session): **SOLVED on Pear-clone3 (experiment dylib, per-launch).**
The Settings main list shows the Cellular row and the pane shows a populated SIM slot
("SIM 卡" section, carrier row "Vivo / SIM 卡：活跃" from `device.sim.set`), alongside the
Cellular Data toggle, data options (roaming), usage and per-app toggles. Evidence:
`~/vios/proxy-build/simslot/exp1/mainlist2.jpg`, `pane-final.jpg`. The fix is an experiment
dylib in the `libbatteryhealthfix.dylib` insert slot (`exp1/cellulargate.m` + `ctspy.m` +
`simpane.m` compiled with BatteryHealthFix); the boot-time environment sync reverts it at
every reboot, so shipping it in the bundle is the remaining work (see "Ship form" below).
Original goal statement and earlier negative results follow.

Goal: make Settings show the
Cellular row and a populated SIM slot (carrier from `device.sim.set`), the way a
real iPhone does. Today both are absent on research guests.

## What gates the row (verified live, Pear-clone3, iOS 27.0.1)

- The iPhone main list is SwiftUI `SettingsApp` providers, not `Sidebar124.plist`
  (that plist is the iPad/Mac sidebar and has no cellular entry either).
- `Preferences` (standalone arm64e Mach-O) carries
  `_TtC11SettingsApp28CellularDataListItemProvider` and
  `CellularTelephonyStateProvider`; the visibility metadata references
  `OS_MobileGestalt` (`ySo16OS_MobileGestaltCSbG…capability_…hideWhen…`).
- The row is dropped because the capability reads **false**: the research device
  tree has no baseband/SIM hardware. This is the same device-tree
  capability-absent mechanism the 2026-10 row-hiding work relies on
  (`signin_and_vm_feature_hiding.md`), just in the opposite direction.
- `OS_MobileGestalt` ObjC surface is only `init / overrides / setOverrides: /
  log / setLog:` — no capability getter to swizzle.

## Negative result: dyld interpose does NOT reach the gate

Built `mglog.dylib` / `mgforce.dylib` (interpose `MGCopyAnswer` /
`MGGetBoolAnswer`, the latter forced `true`), installed as
`libbatteryhealthfix.dylib` via `environment.install` (staging
`/var/root/Library/Caches/vphone-environment`), rebooted, relaunched Settings.
**No interpose log and no row change.** The visibility decision runs inside the
shared cache (SettingsApp → MobileGestalt, cache-to-cache), which dyld
`__interpose` cannot rebind — exactly the caveat in
`settings_app_row_hiding.md`. `/usr/lib` is read-only to `push`; only
`environment.install` (root) can replace an injected library, and a reboot is
required for launchdhook to remap it.

**Consequence:** the only sanctioned lever for the row is the **device tree**
(add the cellular/SIM capability property so MobileGestalt answers true), via the
cfw device-tree patchers (`DeviceTreeResearchBoardConversion.swift`,
`FirmwareDeviceTreePatchSet.swift`).

## The gate property, found (2026-12-02)

Decoded the real `DeviceTree.d47ap.im4p` and the VM `DeviceTree.vphone600ap.im4p`
(IM4P payload is **LZFSE** `bvx2`, not LZVN; decoded in-guest with iOS
`compression_decode_buffer(COMPRESSION_LZFSE=0x801)`, probe `proxy-build/lzvntry.c`).
Diff of `/product`:

- real D47 has `has-baseband` = 1, plus `baseband` nodes and `CSIM`;
- the VM tree has **none** of these.

`has-baseband` is the cellular capability MobileGestalt reports. Implemented the
row lever on the `fw patch` path: `("has-baseband", cellularCapabilityPatch)` added
to `DeviceTreeGuestDevicePatches.copiedProductProperties`, declared as
`devicetree-cfw-product_has_baseband` in `FirmwareDeviceTreePatchSet`, recorded in
`0_binary_patch_comparison.md`. New restores get it. **Existing machines** need the
preboot/`cfw update-environment` re-apply (mirror
`preboot-cfw-devicetree_microphone_array`), not yet wired.

## Live result (2026-12-02, Pear-clone3): flag alone is NOT sufficient

Deployed `2.17.1-local.a8dc764f`, `cfw update-environment` applied the repair
(`[+] product/has-baseband: 'absent' -> '01000000'`), rebooted, relaunched
Settings. **The Cellular row is still absent.** Live IORegistry probe
(`proxy-build/ioprop.c`) confirms `IODeviceTree:/product/has-baseband = 01000000`
IS loaded at boot — so the preboot repair is the boot source and the flag is
present, yet MobileGestalt's cellular capability does not flip. The gate reads
**baseband hardware presence**, not the flag: the real D47 tree carries
`baseband` as an `arm-io` child plus a `CSIM` node (`compatible = iop,ascwrap-v6`,
an ASC/UART wrap for the modem), both absent on the VM. Faking those nodes would
make IOKit match baseband drivers that probe nonexistent hardware — unsafe to
ship without careful driver-stubbing. That, plus the SimFix async-SPI pane work,
is the remaining RE.

## SimFix CT-surface extension (2026-12-02): also not the gate

Extended `libsimfix` to swizzle `descriptors` and `dataServiceIdentifier`
(returning the simulated service), deployed via `environment.install` + reboot
(`pid=301 Preferences … hooked` confirms load). **No `Descriptors` /
`DataServiceIdentifier` hits from Preferences** and the row is still absent. So
the cellular visibility gate is NOT on `CTTelephonyNetworkInfo`'s public getters,
nor `descriptors`/`dataServiceIdentifier`, nor `/product/has-baseband`, nor
MG-from-the-standalone-binary. It lives deeper: the cache-internal
`CellularDataListItemProvider` / `CellularTelephonyStateProvider` (netRB /
CommCenter SIM service) or a private CT class. Identifying it requires
disassembling the provider's visibility path (arm64e Swift in `Preferences`) or
the CommCenter SIM-status service — the remaining RE. The descriptors hooks are
kept (harmless, correct for apps that do read them).

## Provider is pure Swift (2026-12-02): ObjC swizzle cannot reach it

A SimFix image-add hook dumped `objc_copyClassList` filtered for
`CellularDataListItemProvider` / `CellularTelephonyStateProvider` inside
Preferences: **no match** — the providers are pure Swift classes (only Swift
metadata `_TtC11SettingsApp…` in the binary, not ObjC runtime classes). So their
visibility logic is Swift code, not ObjC-swizzle-able, and not C-interposable
(cache-to-cache). The remaining levers are exactly the two the 2026-10 doc names:
**device-tree capability** (add the baseband/`CSIM` hardware nodes so the gate's
hardware read succeeds — risks IOKit baseband drivers probing nonexistent
hardware) or a **Swift binary patch** of the provider's visibility branch
(arm64e, stripped). Neither is a quick safe patch; both need a dedicated RE
session. The `descriptors`/`dataServiceIdentifier` SimFix hooks are kept (correct
for apps that read them) but are not the Settings gate.

## Interpose diagnostic channel also silent (2026-12-02)

`mglog`/`mgforce` (MG) and `ioklog` (IOKit `IOServiceMatching` /
`IOServiceGetMatchingService` / `IORegistryEntryFromPath` / `IOServiceNameMatching`)
interpose dylibs installed as `libbatteryhealthfix.dylib` + reboot produced **no
os_log output** in Preferences. Either launchdhook does not insert the replaced
library into Preferences on this build, or `logs.syslog` does not capture
os_log from injected dylibs. So the gate cannot be revealed by runtime
interpose-logging here; a working log channel (file-based in a writable sandbox
location, or `log stream` on-device) plus Swift disassembly (ipsw/Ghidra) is
required. Original `libbatteryhealthfix.dylib` restored after each experiment.

## Pane content: selectors discovered (for the SimFix extension)

No `CTSimRuntime` / `CTSIMRuntime` / `CTSimRecords` class exists. The pane's data
path is the async CoreTelephony SPI on `CTTelephonyNetworkInfo` plus a
CommCenter/netRB telephony-state provider:

- `getCarrierName:forContext:withError:`
- `getMobileCountryCode:andIsoCountryCode:forContext:withError:`
- `getMobileNetworkCode:forContext:withError:`
- `getAllowsVOIP:forContext:withError:`
- `descriptors`, `dataServiceIdentifier`, `serviceCurrentRadioAccessTechnology`
- Settings strings: `getSIMStatus:completion:`, `simIsMissing`, `simIsRequired`,
  `basebandRadioModuleIsDead`, `CellularTelephonyStateProvider` (netRBClient).

SimFix is already injected into Settings (`pid=… Preferences … hooked`) and
swizzles the *public* getters, but the row gate does not consult them, and the
pane uses the async SPI above — so a SIM slot additionally needs those hooked
and a SIM record faked (no baseband ⇒ CommCenter reports none).

## Plan (two layers, both require bundle rebuild + per-machine update + reboot)

1. Row: **done on the `fw patch` path** — `has-baseband` copied via
   `copiedProductProperties`, declared `devicetree-cfw-product_has_baseband`.
   Blob-level helpers for re-patching an already-restored VM exist
   (`DeviceTreePatcher.setHasBaseband(from:)`,
   `CustomFirmwarePostRestoreDeviceTree.withHasBaseband(_:/at:)`), but the
   `cfw patch-dt-has-baseband` verb + `repairGroup` + `prebootRepairs` + preset /
   catalog registration are **not yet wired**, so existing machines (clone3,
   newphone) do not get it from `cfw update-environment` yet.
2. Pane: extend `libsimfix` to answer the async CT SPI and `getSIMStatus:` with a
   simulated SIM built from `/var/db/vphone/simfix.plist`. Not started.

Probes kept in `proxy-build/`: `mgprobe.c`, `mgclass.c`, `simclass.c`,
`mglog.c`, `mgforce.c` (arm64e, ad-hoc signed). Original
`libbatteryhealthfix.dylib` restored on Pear-clone3 after the experiment.
## New-session handoff (2026-12-02)

Persistent artifacts (NOT /tmp): `~/vios/proxy-build/simslot/`
- `Preferences-27.0.1.bin` — iOS 27.0.1 (24A446) Preferences, arm64e (pull via socket `t:pull`).
- `d47.dtb` / `vm.dtb` — LZFSE-decoded real D47 vs VM device trees (decode in-guest with
  `compression_decode_buffer(COMPRESSION_LZFSE=0x801)`, probe `proxy-build/lzvntry.c`;
  IM4P payload magic `bvx2` = LZFSE, not LZVN).
- `Sidebar124.plist` — iPad/Mac sidebar (no cellular; iPhone uses SwiftUI providers).
Probes in `~/vios/proxy-build/`: `mgprobe/mgclass/simclass/ctdesc/ioprop/provclass/ctnames`
(in-guest dumps), `mglog/mgforce/ioklog` (interpose, silent on clone3), `lzvntry/lzvndec`.
Git branch: `wip/sim-slot-and-battery`.

Start here:
1. Get a WORKING log channel first (interpose os_log is silent on clone3): write to a
   sandbox-writable path from Preferences, or on-device `log stream`, before more interpose.
2. Disassemble `CellularDataListItemProvider` / `CellularTelephonyStateProvider` visibility
   (pure Swift, arm64e, stripped) in `Preferences-27.0.1.bin` (ipsw/Ghidra) to find the exact
   gate source (baseband/CSIM IOKit node vs MG capability vs CommCenter SIM state).
3. Only then pick the lever: device-tree baseband/CSIM node addition (risk: driver probes)
   or a Swift binary patch; plus SimFix async-SPI for pane SIM content.

## BREAKTHROUGH (2026-12-02, later session): the row gates are reachable imports

The "interpose cannot reach the gate" and "os_log channel silent" conclusions above were
**false negatives from interposing the wrong symbols**. `nm -u Preferences-27.0.1.bin`
shows Preferences imports **none** of `MGCopyAnswer`, `MGGetBoolAnswer`,
`IOServiceMatching`, `IORegistryEntryFromPath` — the mglog/mgforce/ioklog interpose tables
had nothing to rebind in the main executable, so silence proved nothing. What Preferences
DOES import (all main-executable → cache, hence interpose-bindable from a launch-inserted
dylib, exactly like BatteryHealthFix's shipped `MGGetBoolAnswer` interpose):

- `MobileGestalt_get_cellularDataCapability`, `_telephonyCapability`,
  `_personalHotspotCapability`, `_supportsSOS`, `_researchFuse`, `_current_device`
- `_CTServerConnectionGetCellularDataSettings`, `_CTServerConnectionGetRadioModuleIsDead`,
  `_CTServerConnectionIsUserIdentityModuleRequired`, `_CTServerConnectionCreateOnTargetQueue`

Static decode of the main-list provider builder (function at `0x10011f570`, arm64e):

```
device = [UIDevice currentDevice]
if ([device sf_isDeveloperModeEnabled])        -> developer-build path
else if (![device sf_isCarrierInstall])        -> DROP cellular row   (gate 1, ObjC category)
else if (MG_get_cellularDataCapability(device)
         || MG_get_telephonyCapability(device)) -> build cellular provider (gate 2, C)
else                                            -> DROP
```

(`sf_isCarrierInstall` / `sf_isDeveloperModeEnabled` are ObjC category methods on UIDevice
— swizzle-able, unlike the pure-Swift provider classes. Stub decode: `__objc_stubs`
0x100133140 → selref 0x100183B98 → `sf_isCarrierInstall`; 0x100131da0 → `currentDevice`;
0x100132620 → `isMultiUser`.) The pane's `CellularTelephonyStateProvider` reads the three
`_CTServerConnection*` SPIs at 0x10002b9bc / 0x10002baec / 0x10002bc18.

### Experiment 1 (Pear-clone3): forcing the gates SHOWS the row

`proxy-build/simslot/exp1/cellulargate.m` compiled together with BatteryHealthFix and
installed as `libbatteryhealthfix.dylib` (the Preferences-only insert slot):
interposes the five MG getters (log original, force cellularData/telephony true, pass the
rest) and the three CT SPIs (force RadioModuleIsDead / UIMRequired out=0 ret=0, pass
GetCellularDataSettings), swizzles `-[UIDevice sf_isCarrierInstall]` → YES.
**Result: the 蜂窝网络 (Cellular) row appears in the Settings main list between Bluetooth
and Battery, and opens a Cellular pane** (`exp1/mainlist2.jpg`, `exp1/battery1.jpg`).
The pane currently shows only its description card — SIM slot content is the next phase.

Original answers captured via `logs.syslog {message_contains:"VPCellularGate"}`:
`sf_isCarrierInstall orig=0`, `cellularDataCapability orig=0` (both gates false),
`researchFuse orig=0`, `personalHotspotCapability orig=0`, `supportsSOS orig=1`,
`GetCellularDataSettings ret=0` (CommCenter answers), `GetRadioModuleIsDead
ret=0x1300000001` (domain 19 code 1 = no baseband), `IsUserIdentityModuleRequired ret=0`.
telephonyCapability is never consulted once cellularData answers true (|| short-circuit).

### Log channel facts (corrects the handoff)

- **os_log from the inserted dylib WORKS**; capture with `logs.syslog`. The earlier
  "silent channel" was the wrong-target artifact above.
- **File logs from Preferences do NOT work**: its `HOME=/var/mobile` (no per-app container
  env), and the app sandbox denies writes to `/var/mobile/Library/Caches` and
  `/var/mobile/tmp`; a scan of all 249 app containers' Caches found no vphone logs at all
  (SimFix's file log is equally dead in Preferences; its earlier "pid=… hooked" sighting
  must have been os_log). Root daemons' file logs (launchdhook, devicehubfix) are fine.
- `files.find` is unreliable on this build (returns 0 matches for files that exist);
  use `files.list`, or `script.eval` with the in-guest JSC probe (`fs.ls/read/write/stat`,
  `proc.run`, `ObjC`) for scans.

### Boot-time environment sync reverts experiment dylibs

The host VM process re-syncs `/usr/lib` environment libraries from the bundle after each
boot connection (`VPhoneGuestEnvironment`), so an experiment installed into the
batteryhealthfix slot is reverted at the next reboot before Preferences launches. This
explains experiment 1 v1 (installed, rebooted, row absent) vs v2 (installed, relaunched
without reboot, row present). Verify via `environment.status` hash after boot. Shipping
therefore requires the fix in the bundle's guest components, not a hand-installed dylib.

### Remaining work (superseded by the solved recipe below)

1. ~~Pane SIM content~~ — done in experiment v27 (see "Pane progress" / "Ship form").
2. Ship form: see "Ship form (remaining)" at the end of this doc.
3. Decide whether `personalHotspotCapability` should also be forced (Hotspot row inside
   the Cellular pane) once pane content lands.

### Pane content RE (2026-12-02, continued): the data chain, mapped

With the row gates forced, the pane opens and renders placard + Cellular Data toggle +
usage + call time + per-app toggles, but **no SIMs section**. The pane's ObjC machinery
(all swizzle-able, in cache frameworks; `SettingsCellular.bundle` itself is standalone):

- `PSUICellularController` (SettingsCellularUI) `specifiers` builds groups via
  `setUpCellularDataOptionsGroup:`, `setUpCellularListGroup:`,
  `setUpSubscriptionContextMenusGroup:`, `setUpAddPlanGroup:`, …
- `setUpCellularListGroup:` creates a child `PSUICarrierListController` whose
  `specifiers` calls `createCarrierItemGroupIfNeeded:` → `PSUICarrierItemGroup`
  (`specifiersForCarrierItems` reads `carrierItems`, gated by `sf_isiPad` /
  `isCarrierItemFlowSupported`); `_shouldShowCarrierItemGroup` (PSUICellularController)
  first reads `[UIDevice sf_isChinaRegionCellularDevice]`.
- SIM/subscription state: `PSSimStatusCache` (SettingsCellular) fetches
  `CTXPCServiceSubscriptionInfo` / `CTXPCServiceSubscriptionContext` from
  `CoreTelephonyClient` (`getSubscriptionInfoWithError:` — nil on VM,
  `getActiveContextsWithCallback:`, `getSubscriptionInfo:`), and per-context SIM status
  via `getSIMStatus:error:` (nil + NSPOSIXErrorDomain 19 on VM). Status vocabulary:
  exported `kCTSIMSupportSIMStatus*` NSString constants (Ready/Inserted/NotInserted/…).
- Plan/carrier items: `PSUICellularPlanManagerCache` (SettingsCellularUI) exposes
  `planItems`, `carrierItems`, `cachedCarrierItems`, `hasSubscriptions`,
  `isCarrierItemFlowSupported`, `planItemForSubscriptionContext:`; elements are
  `CTCellularPlanItem` (wraps `CTCellularPlan`, `initWithCellularPlan:uuid:type:…label:…`
  where label is a label OBJECT, e.g. the subscription context) and
  `CTCellularPlanCarrierItem` (`initWithName:plan:url:applePaySupported:responseType:warningText:purchaseOption:`).
  `CTCellularPlan` = `initWithProfile:subscription:`; reads `subscription.iccid`
  (missing on the XPC context class in-guest — added at runtime).

Experiment dylib `proxy-build/simslot/exp1/` (cellulargate.m + ctspy.m + simpane.m,
compiled with BatteryHealthFix into the batteryhealthfix slot) now fakes: the subscription
context/info (slot 1, present+good, label from simfix.plist), `getSIMStatus:error:` →
kCTSIMSupportSIMStatusReady, PSSimStatusCache getters, plan-manager cache getters with a
CTCellularPlanItem/CTCellularPlanCarrierItem, carrier SPIs, and the section gates.
Unknown selectors on the fake classes forward to nil (spAddForwarding) to stop
doesNotRecognizeSelector crashes. As of v14 the pane still shows no SIMs section and
never consults `carrierItems` / `_shouldShowCarrierItemGroup` / `hasSubscriptions` —
the SIMs group builder is reached through a path not yet identified; next step is
dumping the built specifier tree (the controller's own `logSpecifiers:origin:` os_log,
captured via `logs.syslog {process:"Preferences", level:"debug"}`).

RE tooling built this session (in `exp1/`, pushed to guest `/var/root/`):
`ctmeths`/`psmeths2`/`psui`/`psclasses`/`cs2`/`cs4`/`who` (ObjC surface dumps),
`funcdump` (arm64e cache-function tracer: ADRP string refs, cache-wide objc-stub pool
SEL decode — stubs are ADRP x1+ADD x1 to the SEL string, NOT per-image sections;
PAC strip mask 0x00007FFFFFFFFFFF; retab/retaa must terminate the walk),
`ctstrings` (cache __cstring vocabulary scan), `enums` (typeAsString probes).
Crash reports via `logs.crashes` + `guest pull` give the exact unrecognized selector
when a fake object misses a method.

### Pane progress v19–v22 (same session)

- `shouldShowDataPlans` (PSUICellularController) is the master gate for the SIMs/"data
  plans" group: forcing YES adds the SIM row to the table (and a 蜂窝数据选项 / roaming
  row appears even without it). `showDataPlanOnly` passes through.
- The SIMs group is `PSUISubscriptionContextMenusGroup` (per-plan, created by
  `createOrUpdateSubscriptionContextMenuGroup:` from `planItems`); its `specifiers`
  resolves the plan via `PSUICellularPlanManagerCache planFromReferenceSafe:` and the
  context via `subscriptionContextForPlanItem:cachedSubscriptionContexts:` (both now
  answered with the fakes). Its debug os_log ("menus: plan item: %@, context: %@")
  crashes in os_log flatten with fake objects — bypassed by answering `getLogger` nil
  on the group classes (log block is gated on it).
- With the row present, cell render (`PSUICellularDataPlanTableCell primaryText` /
  `detailText`) asks the **subscription context** for getters the XPC class lacks
  in-guest. Each missing one crashed until implemented (v22–v27):
  `planDescription` (NSString), `carrierName` (NSString), `dataUsage` (NSDictionary —
  an NSNumber crashes with `-[NSConstantIntegerNumber count]`), `planStatus` / `status`
  (int, 1 = active). All added with `class_addMethod` on
  `CTXPCServiceSubscriptionContext` in `simpane.m` (`spCtx*` IMPs).
- **v27 = working recipe.** Full lever set (all in `exp1/`, config-gated on
  `/var/db/vphone/simfix.plist` Enabled):
  1. Row: interpose `MobileGestalt_get_cellularDataCapability` / `_telephonyCapability`
     → true; swizzle `-[UIDevice sf_isCarrierInstall]` → YES (cellulargate.m).
  2. Pane state: interpose `_CTServerConnectionGetRadioModuleIsDead` /
     `IsUserIdentityModuleRequired` → out 0 ret 0; swizzle
     `CoreTelephonyClient getSIMStatus:error:` → `kCTSIMSupportSIMStatusReady`;
     PSSimStatusCache getters → fake `CTXPCServiceSubscriptionContext` (slot 1,
     present+good, label/labelID from config) + `CTXPCServiceSubscriptionInfo`.
  3. SIMs group: `shouldShowDataPlans` → YES; plan-manager cache
     (`planItems`, `embeddedPlanItems`, `carrierItems`, `cachedCarrierItems`,
     `selectedPlanItem`, `planFromReference(Safe):`,
     `subscriptionContextForPlanItem:cachedSubscriptionContexts:`,
     `planItemForSubscriptionContext:`, `hasSubscriptions`,
     `isCarrierItemFlowSupported`, fetch-in-progress → NO) answered with
     `CTCellularPlanItem` (initWithCellularPlan:uuid:type:0 …label:<context>…
     settingsMode:1, status 1, simLocation 1, activeData+defaultVoice YES) wrapping
     `CTCellularPlan` (initWithProfile:nil subscription:<context>), and
     `CTCellularPlanCarrierItem` (name from config).
  4. Carrier text: `carrierName`/`name` on plan+item and `planDescription`/
     `carrierName` on the context → config CarrierName; CT carrier SPIs
     (`getCarrierName:forContext:withError:` etc.) answered from config.
  5. Crash guards: `getLogger` → nil on PSUICellularPlanListGroup /
     PSUISubscriptionContextMenusGroup / PSUICarrierItemGroup (their debug os_log
     flattens fake objects and crashes); nil-forwarding (`spAddForwarding`) on the
     fake classes for any remaining optional getters.
- Boot-time environment sync still reverts the experiment dylib at every reboot
  (verified: hash back to bundle original); all pane work above is per-launch until
  the fix ships in the bundle.

### Ship form (implemented and verified 2026-12-02)

The lever set now ships as `VPhoneGuestComponents/CellularFix/`
(`cellulargate.m` + `simpane.m`, cleaned of the RE diagnostics), built as
`libcellularfix.dylib` and inserted into Preferences at spawn beside
SystemHook (`Shared/InjectionEnvironment.h` `vpCellularFixFor`, allowlisted in
vphoned `environmentLibraries` and host `VPhoneGuestEnvironment.libraries`).
Every hook is gated on simfix `Enabled`; with it absent or false the original
answers pass through and the row stays hidden. The selection persistence and
the phone-number rebind (`SimFix/simfixnumber.c`, config key `PhoneNumber`,
validated by `device.sim.set`) ship in the same bundle. Deploy: rebuild the
`VPhone` scheme, `bundle install-local`, stop the machine,
`vm set-bundle <name> <ver> --update-environment`, start; the boot-time
environment sync then installs `libcellularfix.dylib` and restores the original
`libbatteryhealthfix.dylib`, so the experiment dylib is no longer needed.
See `0_binary_patch_comparison.md` (`guest-cellularfix`, `guest-simfix-number`).

Verified on Pear-clone3 with bundle `2.17.1-local.5bde2186` after a full stop /
`vm set-bundle --update-environment` / start, with no hand-installed dylibs:
`environment.status` hashes match the bundle for `libcellularfix.dylib`,
`libsimfix.dylib` and the restored original `libbatteryhealthfix.dylib`; the
main list shows the Cellular row, the pane shows the SIM slot (Vivo / SIM 卡:
活跃) with a stable selection check, and the DeviceInfo app reads
`+5511999999999` from `_CTServerConnectionCopyPhoneNumber`
(`exp1/ship-main.jpg`, `exp1/ship-pane2.jpg`, `deviceinfo-app/shot-ship.jpg`).
With `device.sim.set {"config":null}` the row disappears again
(`exp1/ship-disabled.jpg`), confirming the config gate.

### Live config updates (2026-12-02, later)

`simpane.m` stamp-checks simfix.plist (SimFix's stamp pattern) both in
`spConfig()` and on a **1 s main-queue dispatch timer** (`spStartWatcher`) —
pull-only checks never fired because an open pane stops reading the config
once built. On a rewrite it drops the per-process fakes, then asynchronously
on the main queue clears `PSSimStatusCache`
(`clearSubscriptionInfoAndSimStatusCache` / `clearSubscriptionContextCache` /
`subscriptionInfoDidChange`), posts `PSSimStatusChangedNotification` and calls
`reloadSpecifiers` on every on-screen PSListController (walk from the key
window). The cache touch must stay off the synchronous path: `spConfig` can
run inside `+[PSSimStatusCache sharedInstance]`'s dispatch_once block through
the swizzled getters, and re-entering sharedInstance there deadlocks the once
(crashed Preferences on opening Cellular; fixed in `fdad28a`).
Verified on bundle `2.17.1-local.153cb641`: pane open on Globe, web POST
carrier GlobeLive, pane shows GlobeLive ~1 s later without relaunch
(`/tmp/w-A.jpg` / `/tmp/w-B.jpg`).
Phone-number changes never needed any restart: the SimFix SPI replacement
re-reads the plist per call (verified in one running app process:
…881 → …882 → …881 with only a refresh tap). Guest reboots and resprings are
never required for config changes; only apps that cache a query at launch
need their own relaunch.
The SIM detail group (`PSUICellularDataPlanDetailGroup`) reads
`billingStartDate` / `billingEndDate` / `timestamp` on paths where the
receiver is the plan item; zero-valued double getters are added on
`CTCellularPlanItem` so those never reach the id-signature forwarder
(`308de46`).

The web tool (`~/vios/vphone-webui/server.py`) exposes this as
`GET /api/sim?machine=…` and `POST /api/sim {machine, carrier?, mcc?, mnc?,
iso?, number?, radio?, enabled?, voip?, clear?}` (merge-into-config +
`device.sim.set`; vphoned validates shapes). The page's sim-card panel number
field is editable (`sim-number`): get fills it, apply sends it (empty clears).

### SIM detail page (2026-12-02, later)

Tapping the SIM row now pushes a detail page. Apple's
`PSUIDataPlanDetailsController` cannot be used on a baseband-less guest: its
viewDidLoad dies silently (no crash report; watchdog-style kill after the
CellularPlanDaemon XPC lookup fails mid-render). Init alone
(`initWithParentSpecifier:`) is safe; pushing it kills Settings. The internal
push path also gates on a `controllerLoadAction` SEL property plus a deferred
bundle-loading delegate answer that the fake row lacks, so wiring
`detailControllerClass` alone never pushed.
Solution (`simpane.m`): swizzle `PSSpecifier
preferenceSpecifierNamed:target:set:get:detail:cell:edit:` to tag SIM rows,
swizzle `PSListController tableView:didSelectRowAtIndexPath:` and, for tagged
rows, push a plain UIKit grouped table (`SPDetailVC`) built from simfix config
(carrier, number, MCC, MNC, ISO, radio, status, slot, default data/voice) via
the navigation controller. Verified on bundle `2.17.1-local.d443673c`: detail
pushes with correct values, back navigation returns to the pane, process
survives (`/tmp/d-custom2.jpg`, `/tmp/d-back.jpg`). The detail reads config at
open time; reopen to pick up changes.

### SIM detail crash regression + fix (2026-12-03)

Tapping the SIM row crash-loops Preferences (`EXC_BAD_ACCESS` in
`libcellularfix spForwardInvocation` ← `+[PSUICellularDataPlanDetailGroup
configurePlanSpecifiers:planItem:target:]`, crash
`Preferences-2026-12-03-113053.ips`). Root cause: `spPrefSpec` wired the row's
`detailControllerClass` to Apple's `PSUIDataPlanDetailsController` AND
`spDidSelect` called the original didSelect first; with the detail class set,
the original / SwiftUI representable path constructs Apple's fatal controller,
whose detail group reads plan getters through the id-signature forwarder and
retains garbage. Fix (`simpane.m`): tag SIM rows with an associated object
instead of setting `detailControllerClass`, and in `spDidSelect` push only
`SPDetailVC` and RETURN without calling the original for tagged rows. Verified
on clone3 with a hand-installed rebuilt `libcellularfix.dylib`: SIM 详情 opens
with correct values, back navigation fine, no new crash report. Ship via bundle
rebuild (boot-sync reverts hand-installed dylibs at reboot).

### SIM selection checkmark flicker + query app (2026-12-02, evening)

- Tapping the SIM row's check (select as default data/voice) flashes then reverts:
  selection persists through CommCenter / `com.apple.CellularPlanDaemon.xpc`, which does
  not exist on the guest (lookup fails, NSCocoaErrorDomain 4099). **It does not affect
  carrier/SIM queries** — those read CoreTelephony getters (SimFix answers them in every
  app process), independent of which plan is selected.
- Phone number: `_CTServerConnectionCopyPhoneNumber` EXISTS in guest CoreTelephony.
  Verified signature (connprobe2): `(conn, CFTypeRef *out, void *context) -> int64`
  packed error (domain<<32|code); two-arg calls crash (context register garbage).
  On the guest it returns domain 22 code 1, out nil — no number data source yet.
  `_CTServerConnectionCopyMobileEquipmentInfo` same shape, domain 19 code 1.
- Diagnostic app: `~/vios/deviceinfo-app/` (`DeviceInfoApp.swift`, bundle
  `com.vphone.deviceinfo`), SwiftUI, swiftc arm64-apple-ios16 + ad-hoc sign, IPA installed
  via `apps.install` (ideviceinstaller now also brew-installed for the installd path).
  Sections: 设备 (UIDevice/utsname/MGCopyAnswer), 网络 (getifaddrs/reachability/CT radio),
  Wi-Fi (CaptiveNetwork / WiFiManager / NEHotspotNetwork / SCDynamicStore AirPort),
  SIM (CTCarrier public getters + private SPI protocols + CTClient getSIMStatus),
  私有 C SPI (connection copy functions). On clone3 it shows Vivo/724/10/br + LTE
  (SimFix), en0 192.168.64.5, and Wi-Fi SSID nil from all four sources — guest Wi-Fi is
  paravirtual and SSID reads are entitlement-gated exactly as on stock iOS.
  Screenshots: `deviceinfo-app/shot3/5/6/10.jpg`.

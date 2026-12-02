# Showing the Cellular / SIM-slot row in Settings (iPhone guest)

Status 2026-12-02: **investigated, not yet shipped.** Goal: make Settings show the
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

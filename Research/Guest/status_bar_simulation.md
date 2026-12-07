# Status bar cellular + Wi-Fi simulation (SpringBoard / SystemStatus)

Goal: the guest has no baseband and no Wi-Fi radio, so the SpringBoard status bar
shows only time + battery even when `SimFix`/`CellularFix` make Settings and apps
see a SIM. This note maps the status-bar data chain and records a working
experiment that makes the indicators appear.

Status: **experiment proven on Pear-clone3 (iOS 27.0.1), not yet shipped.**
Experiment dylib + probes: `~/vios/proxy-build/statusbar/` (see "Experiment" below).

## The data chain (RE of in-guest ObjC surface, iOS 27.0.1)

SpringBoard's main executable is tiny; the logic lives in
`SpringBoard.framework` and `SystemStatus.framework` (dyld shared cache).
Dumped with in-guest probes (`sbmeths`, `sbmeths2`, `sbmeths3` in
`proxy-build/statusbar/`, run via `script.eval` `proc.run`; they `dlopen` the
frameworks and `class_copyMethodList`).

- `SBStatusBarStateAggregator` (SpringBoard) owns the status bar items. It holds
  `telephonyDomain` / `wifiDomain` (`STStatusDomain` client objects) and observes
  them; on a domain publish it runs
  `_updateStatusBarItemsForSystemStatusDomain:andData:` →
  `_updateSignalStrengthItem:withData:SIMInfo:barsGetter:barsSetter:`,
  `_updateServiceItem…`, `_updateDataNetworkItem…`, and the Wi-Fi item.
  No-arg refresh entry points also exist (`_updateSignalStrengthItem`,
  `_updateServiceItem`, `_updateDataNetworkItem`, …).
- `STTelephonyStatusDomainData` (SystemStatus) is the telephony payload:
  `primarySIMInfo` / `SIMOneInfo` → `STTelephonyStatusDomainSIMInfo`, plus
  `isRadioModuleDead`, `isCellularRadioCapabilityEnabled`, `isDualSIMEnabled`.
- `STTelephonyStatusDomainSIMInfo` fields (getters + `STMutable…` setters):
  `isSIMPresent`, `serviceState` (Q), `cellularServiceState` (Q),
  `signalStrengthBars` (Q), `maxSignalStrengthBars` (Q), `serviceDescription`
  (carrier string), `dataNetworkType` (Q), `isProvidingDataConnection`,
  `isPreferredForDataConnections`, `isRegisteredWithoutCellular`, `label`, …
- `STMutableWifiStatusDomainData`: `setWifiActive:` (BOOL),
  `setSignalStrengthBars:` (Q), `setAssociatedToIOSHotspot:` (BOOL). That is the
  whole Wi-Fi payload the aggregator reads.
- Publishing: `STStatusDomainPublisher.setData:` (and
  `updateDataWithBlock:`); subclasses `STTelephonyStatusDomainPublisher`,
  `STWifiStatusDomainPublisher`. A publisher is created with
  `initWithServerHandle:` using the **live** server handle taken from the
  aggregator's domain (`[agg telephonyDomain] serverHandle`). A publisher created
  with plain `init` from OUTSIDE SpringBoard does NOT reach the live server
  (verified: standalone `pubprobe` published but the bar did not change).
- `SBWiFiManager` (SpringBoard) is the hardware-facing side
  (`isPowered`/`wiFiEnabled`/`isAssociated`/`signalStrengthBars`/
  `currentNetworkName`/`_updateWiFiState`); it republishes the Wi-Fi domain from
  real (absent) hardware and will clobber a one-shot fake Wi-Fi publish.

## What works (experiment)

Inject a dylib into SpringBoard (SystemHook already has a SpringBoard branch; the
experiment rides the otherwise-empty `fold-guard` slot
`/usr/lib/libvphonefoldguard.dylib`, which SystemHook dlopens for SpringBoard).
Inside SpringBoard:

1. Capture the aggregator by swizzling a **simple-signature** periodically-called
   method, `-[SBStatusBarStateAggregator updateStatusBarItem:]` (void, int).
2. On each such tick, build a real `STMutableTelephonyStatusDomainSIMInfo` +
   `STMutableTelephonyStatusDomainData` via their setters and
   `STMutableWifiStatusDomainData`, and `setData:` on publishers created once
   from the aggregator's domain server handles. Re-asserting every tick keeps
   SpringBoard's own hardware-less republishes from clobbering the fake.
3. Gate everything on `/var/db/vphone/simfix.plist` `Enabled` (SimFix pattern).

Observed on clone3:
- **`serviceState` / `cellularServiceState` enum, read back from the published
  domain's own `description` (the reliable oracle, not screenshots):**
  `0 = No Service`, `1 = Searching For Service`, `2 = Service` (normal in-service),
  `3 = emergency/SOS`. **Use 2.** With 2 and `SignalBars=4` / `maxSignalStrengthBars=4`
  the bar renders **four full ascending bars** + Wi-Fi fan + battery, exactly like
  real hardware. The earlier "only 2 lit bars" symptom was `serviceState=1`
  (Searching renders partial/animating bars), NOT a bars-scale problem.
- `signalStrengthBars` maps 1:1 to lit slots while in service; keep
  `maxSignalStrengthBars=4`. Publishing 8 for either field hides the whole
  status bar item (out-of-range), so both stay 0…4.
- Wi-Fi domain `wifiActive=YES` + bars renders the fan alongside the bars; the
  per-tick re-assert keeps both stable. On the lock screen the carrier string
  (`serviceDescription`) also appears ("Globe").
- `signalStrengthBars` / `WifiBars` / `CarrierName` come from the simfix config.
- **`device.sim.set` REPLACES the whole config** (the webui `/api/sim` merges
  client-side). Sending a partial config drops `Enabled`/`CarrierName` and
  silently turns the simulation off — always send the full config when poking
  it by hand.
- Config changes alone do NOT republish (the repeating timer is inert and
  `updateStatusBarItem:` ticks are sparse); a respring re-publishes at capture.
  For live tuning, respring per value.
- Tap coordinate space ≈ points×1.344 − 13 (calibrated empirically); transitions
  misland taps, so settle ~2 s between navigation taps.

## Lessons / traps

- **Do NOT swizzle the aggregator's multi-argument initializer** by casting it to
  a 2-arg IMP: the dropped arguments cause `EXC_ARM_PAC_FAIL` / `EXC_BAD_ACCESS`
  and a SpringBoard crash-loop (black screen). Capture via a simple-signature
  method instead. (Crash reports pulled to `exp1/crash1.ips`.)
- Swizzling the domain-data / `SBWiFiManager` *getters* (exp1) hid the entire
  status bar (even time/battery) even in config-pass-through mode — avoid that
  layer; publish domain data instead (exp2).
- `logs.syslog` `seconds` is a **live capture window**, not a lookback; to see
  injected-dylib logs either capture live across the event or use a file log
  (`/var/mobile/Library/Caches/vphone-statusbar.log`, SpringBoard is unsandboxed).
- A repeating `dispatch_source` timer on the main queue did not fire in
  SpringBoard; `dispatch_after` did. Prefer driving refresh from a swizzled
  periodic method (`updateStatusBarItem:`) over a timer.
- Respring = kill SpringBoard pid (no `/bin/kill` in guest; use a tiny signed
  `respring` probe, `proxy-build/statusbar/respring`). After respring the guest
  locks; swipe up (`input.swipe` from [233,660] to [233,200]) or wait to unlock.
- Boot-time environment sync reverts hand-installed `/usr/lib` dylibs at reboot;
  shipping requires a bundle guest component (see CellularFix ship form).

## Ship form (implemented and deployed 2026-12-03)

Shipped as `VPhoneGuestComponents/StatusBarFix/libstatusbarfix.m`, following the
CellularFix model: an unconditional, config-guest-gated environment library (no
patch-set record). Wired in Makefile (`STATUSBARFIX` + stage dir + ARTIFACTS +
tar), `StageBundle.sh`, `ValidateBundle.sh`, SystemHook's `vpIsSpringBoard`
branch (`VP_STATUS_BAR_FIX`), and both environment library lists
(`GuestAPI+Environment.environmentLibraries`, `VPhoneGuestEnvironment.libraries`).
`device.sim.set` validates the new keys (`SignalBars`/`WifiBars` 0…4,
`ServiceState`/`CellularServiceState` 0…8, `WifiEnabled`, `WifiSSID`). The webui
SIM panel gained those fields and `simApply()` now MERGES into the stored config
(it previously rebuilt it, dropping keys). Deployed as bundle
`2.17.1-local.4074921b` (initial) then `2.17.1-local.613d43d0` (serviceState=2
default) to Pear-clone3 and newphone (`vm set-bundle
--update-environment` + reboot); `environment.status` hashes match the bundle.

**First-boot ordering caveat:** on the first boot after a bundle adds a brand-new
environment library, SpringBoard can spawn BEFORE the boot-time environment sync
installs it, so the hook misses that boot (no load log, no indicators). A single
respring picks it up; subsequent boots are fine because the file already exists.
Observed on both machines; not a code bug.

Verified shipped on clone3: status bar shows cellular bars + Wi-Fi fan + battery
together (no SOS), and Settings → Cellular → SIM row opens the custom SIM 详情
with the phone number, no crash.

**Resolved (was "open cosmetic item"):** the fewer-lit-bars / faint-glyph symptom
was `serviceState=1` (Searching), not a bars normalization. With `serviceState=2`
the render is correct (4 full bars). Diagnosed by logging the publisher's
read-back `data` `description`, which prints the service-state enum by name —
far more reliable than reading screenshots. Final tuning shipped in bundle
`2.17.1-local.613d43d0` (defaults ServiceState/CellularServiceState=2), deployed
to Pear-clone3 and newphone; clone3 home shows 4 bars + Wi-Fi + battery, newphone
lock screen shows the carrier "Globe" + Wi-Fi.

## Off-path status-bar collapse (found and fixed 2026-12-03)

Turning the simulation off (`Enabled=false`) originally left the SystemStatus
domains empty / reporting no SIM, and on this baseband-less guest SpringBoard
then **collapses the status bar**: the home screen loses its top safe area
(widgets slide up over the time/battery glyphs, home indicator renders at top)
and Wi-Fi + battery appear to "disappear". The collapse **persists across
resprings until a full reboot**. Reproduced on the shipped bundle, and shown
NOT to be caused by SimFix/CellularFix (persisted with those removed).

Fix (`libstatusbarfix.m`, bundle `2.17.1-local.6ebc6302`): when the config is
off, still publish a coherent payload every tick — `SIMPresent=YES`,
`serviceState=1` (Searching), `signalStrengthBars=0`, `wifiActive=NO`,
`cellularRadioCapabilityEnabled=YES`. Empirically `serviceState=0` (No Service)
and `SIMPresent=NO` both still collapse the bar; only the Searching state keeps
it alive. Off therefore renders time + battery with no Wi-Fi fan and no usable
signal (a faint searching dot cluster), layout intact. Verified on clone3:
off = time+battery only; on = 4 bars + Wi-Fi + battery.

## Experiment artifacts (`~/vios/proxy-build/statusbar/`)

- `sbmeths*.c/out` — ObjC surface dumps (the class map above).
- `pubprobe.m/out` — standalone publish attempt (proved outside-publish is inert)
  + the `STMutableWifiStatusDomainData` setter dump.
- `respring.c` — kill-SpringBoard helper.
- `exp1/libstatusbarfix.m` — getter-swizzle approach (DO NOT use; hides bar).
- `exp1/libstatusbarfix2.m` — **working publisher approach** (current experiment).
- `exp1/*.png` — screenshots: `baseline.png` (time+battery only),
  `shot-exp2c.png` (Wi-Fi icon), `shot-ss3.png`/`shot-final3.png` (cellular bars).
- `sock.py` (in `proxy-build/`) — one-shot control-socket client used throughout.

## Ship form (next step)

Promote `exp1/libstatusbarfix2.m` to `VPhoneGuestComponents/StatusBarFix/`, load it
in SystemHook's `vpIsSpringBoard` branch (its own slot, not fold-guard), add to
Makefile/StageBundle/ValidateBundle + `environmentLibraries` +
`VPhoneGuestEnvironment.libraries`, declare a patch set, add config keys
(`SignalBars`, `WifiBars`, `WifiSSID`, `ServiceState`) to `device.sim.set`
validation and the webui SIM panel, rebuild bundle + `vm set-bundle
--update-environment` + reboot. Tune the Wi-Fi-alongside-cellular persistence and
the `dataNetworkType` (LTE/5G glyph) mapping before shipping.
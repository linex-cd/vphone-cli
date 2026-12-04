# Simulating an incoming SMS in the real Messages app — findings

Status: explored 2026-12-04 on Pear-clone3 (iOS 27.2, bundle 2.17.1-local.6ebc6302).
The injection component was **reverted**; the shipped mechanism lives in the webui
(`smsnotify` banner + a standalone `vp-notify dbwrite` helper). This note records why.

## What the guest has / lacks

- The real `MobileSMS.app` **is installed**, on the Data volume at
  `/var/containers/Bundle/Application/<uuid>/MobileSMS.app` (not `/Applications`).
  `apps.launch com.apple.MobileSMS` works; launchd job
  `UIKitApplication:com.apple.MobileSMS[rb-legacy]` exists; it survives backgrounding
  for minutes but is eventually suspended (no silent-audio keepalive like smsnotify).
- `SystemHook`'s `vpIsAppPath` gate **does dlopen into MobileSMS** — the simfix log
  shows `pid=… MobileSMS CoreTelephony getters hooked` across many launches. So an
  every-app self-gated hook is a viable injection vehicle.
- `/var/mobile/Library/SMS/sms.db` is the **stock ChatKit schema** (WAL):
  `handle / chat / chat_handle_join / message / chat_message_join / chat_lookup /
  chat_service / kvtable …`, plus BEFORE-INSERT/DELETE triggers.
- `usernotificationsd` is a registered on-demand launchd service (not always resident).
- There is **no live ChatKit SMS account** (no baseband). This is the crux below.

## Results per mechanism

1. **In-process public UN post → real-identity banner: WORKS.**
   A hook running *inside* MobileSMS calling
   `UNUserNotificationCenter.currentNotificationCenter` posts under the app's own
   section: `requestAuthorization` → `granted=1`, `addNotificationRequest` → `err=none`,
   and a real green-Messages banner appears. The earlier "cross-bundle UN fails with
   UNErrorDomain 1" wall only blocks *foreign* processes claiming another bundle; a
   process posting to *its own* section is legitimate. Caveat: the hook only runs while
   MobileSMS is awake (a suspended app gets no Darwin notification).

2. **Direct sqlite write → persists, but the conversation list does NOT render.**
   Rows insert and commit (queryable), yet a cold-restarted Messages still shows
   "No Messages". Populating `chat_handle_join` and `chat_lookup` did not help. The
   modern conversation list is driven by a live ChatKit SMS account/datastore that the
   baseband-less guest does not have. So raw writes persist data but cannot surface it.
   - Trigger gotcha: `chat` has `verify_chat_insert BEFORE INSERT … SELECT
     verify_chat(NEW.guid)`. `verify_chat` is a UDF registered only on the app's own
     connection; an external writer must register a stub via
     `sqlite3_create_function_v2` (result is discarded by the trigger) or the insert
     fails with `no such function: verify_chat`.
   - An **external root helper** (`script.eval → proc.run`) *can* open and write
     `sms.db` — no injection or MobileSMS residency required. This is the shipped
     persistence path (`vp-notify dbwrite`).

3. **In-process `kCTMessageAvailableNotification` → app self-write: DEAD.**
   Posting the classic CT message-arrival notification (with userInfo, on the CF
   distributed center) from inside the app does not make Messages ingest a message:
   its handler re-queries an (empty) CommCenter rather than trusting the dict. No new
   row appears. So "let the app write its own DB" does not work on this guest.

## Shipped decision

Banner = `smsnotify` (own bundle, self-kept-alive, stable) — the **only** shipped
mechanism. A direct `sms.db` write (`vp-notify dbwrite`) was implemented and wired into
`POST /api/sms`, then **removed** at the user's direction: the rows persist but never
render in Messages (result 2), so they do not count as "written into the SMS app". The
webui was reverted to the banner-only flow. The in-process-UN real-identity banner
(result 1) is a strictly nicer banner but needs MobileSMS resident, so it was not chosen
either. The `MessagesFix` injection component (Makefile + SystemHook load + dylib) was
reverted. The dbwrite technique (result 2, incl. the `verify_chat` stub) is recorded above
for reuse if a guest ever gains a live ChatKit SMS account.

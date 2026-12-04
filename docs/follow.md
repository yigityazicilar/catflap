# Clipboard follow and links

Follow is opt-in and has two independent choices: a sender chooses **Follow my copies to**
one paired device (or off), and each receiver permits that sender to set its clipboard.
Normal sends remain ordinary deliveries. Follow and Open use wire protocol 3's existing
`intent` and `clip_kind`; there is no second transfer protocol.

## Commands

All commands accept `--data-dir` and `--json`. Device arguments accept an id or an
unambiguous, case-insensitive paired-device name.

```sh
catflap follow                         # current target
catflap follow --to <device>
catflap follow --off
catflap follow --device <device>       # target, sender permission and link policy
catflap follow --device <device> --permission unset
catflap follow --device <device> --permission allowed
catflap follow --device <device> --permission refused
catflap follow --device <device> --open-links ask
catflap follow --device <device> --open-links always
catflap follow --pending
catflap follow --answer <prompt-id> --allow
catflap follow --answer <prompt-id> --refuse
catflap open --from <sender> <received-item-id>
catflap open --to <device> --url https://example.org/
catflap open --to <device> --url https://example.org/ --dont-keep
catflap clip filter
catflap clip filter --on
catflap clip filter --off
```

`open --to` starts a normal transfer with the Open intent and prints its batch. It does
not wait for someone to answer the receiver's question. Inspect the transfer with
`transfers show`. Follow does not enqueue a backlog of copies for an absent device.

## Capture, privacy and loops

The default `clipboard.filter_secrets` setting is on. Its settings label is **Skip things
that look like secrets**, with **Password managers' copies are always skipped.** underneath.
Off skips only the content detector. Password-manager markers, frontmost-password-manager,
pause and size gates still precede the content reader. A marked copy is never read,
recorded or offered Keep, regardless of this setting.

Known provider formats are checked before exemptions. Whole one-case hex digests of 40,
64 or 128 digits (optionally their matching `sha1:`, `sha256:` or `sha512:` prefix), UUIDs,
version strings and word-like versioned/acronym identifiers are not treated as secrets just
for their entropy. This is best-effort detection, not a promise that all keys are found.
An unmarked filtered item can still be explicitly kept.

`ClipboardFilterWorker` uses a serial utility queue, not the store actor or the cooperative
executor, with one running detector and one replaceable newest pending job. Superseded work
cannot commit or become the pending Keep item. A generation gate and the persisted pause
and filter policy are checked inside the same store transaction as the content write.
A skipped item leaves no body or identifier in the database or a temporary file. The newest
copy is pending while read/filter work runs; Send Latest never falls back to an older row.

A recorded local copy calls the follow handler only after all capture gates and the commit.
A platform origin marker suppresses onward follow even if its payload is malformed or its
sender is unknown. This also blocks forwarding to a third device, not just back to the sender.
Known origins appear as `followed_from` in clipboard results/items and survive history reads
through the additive `clipboard_origins` metadata table, created by the schema-v3 migration.
Fresh stores and v1/v2 stores finish at v3; existing rows and settings are preserved, and
`status.schema_version` reports 3. Corrupt and future-schema stores are refused. There is no
destructive down-migration for this unreleased product. An origin's `keep:false` never
places its body in clipboard history. Keep on any filtered copy, local or origin, keeps it in this device's history only and never follows it on.
Origin is loop metadata, never authentication or permission.

## Receiver permissions

Permission is `unset` by default, independently per sender. Unset holds only the newest
verified body for that sender in memory, with a ten-minute deadline starting at the first
question; replacement does not extend the deadline. There is one question per sender per
agent lifetime until answered; explicitly resetting permission to `unset` re-arms the
question for a later copy. Receipt metadata can exist in transfer history while held,
but neither a held text body nor a held image reaches SQLite or disk. A restart forgets it.
There are at most 32 pending sender/intent entries.

Allowed writes through the platform hook with an origin marker. Refused records receipt
but never writes the clipboard. Answering either way retains the body only when Keep was
selected; otherwise the ordinary memory-only received-copy lifetime applies. Expired or
replaced unanswered bodies are not retroactively recovered. Explicitly choosing allowed
when no held item remains applies to subsequent copies.

## URLs

`LinkNormalizer.normalize` is the only gateway to the opener. It accepts one absolute
HTTP or HTTPS URL, lowercases the scheme and host, and removes the default port. One
terminating LF from a shell copy is removed. Embedded whitespace, other controls (including
percent-encoded controls), userinfo, backslashes, absent hosts, invalid ports, other schemes,
multiple URLs and input over 8 KiB are refused. URLs handed to the platform are the core's
normalised URL, never the sender's unchecked text.

Received URL rows have `openable:true` in `transfers.get` and `transfers.list`, including
memory-only received text while available. Lists still contain previews, never bodies.
Open defaults to asking per device. `always` removes that question for future requests;
it is not a grant to open other schemes. A refusal or expired question never invokes the
opener. A new Open request supersedes the previous unanswered request from that sender,
with a new prompt id and its own displayed normalised URL.

## Linux desktop implementation

The production adapter attaches for the agent/platform lifetime, not panel visibility. Closing
or hiding the panel does not detach Follow. The existing Settings device list exposes incoming
Allow/Block/Ask again, Open Ask/Always, and one outgoing Follow target/Off.

Local Copy and remote Follow share one agent-owned publisher on the GTK owner thread.
Each offer retains its own immutable text/URL or PNG/JPEG bytes, exact origin representation,
and (for unkept or explicitly secret data) `x-kde-passwordManagerHint` with exactly `secret`
bytes. Connections, atoms/sources and representations are prepared before the shared lease is
consumed. Its synchronous terminal closure submits the selection itself; it never queues a
later write or invokes an external clipboard command. The legacy ordinary received-text Copy
preference still excludes Follow/Open intent.

A separate raw X11 connection uses the SetSelectionOwner wire operation through XCB, with
INCR for large representations and connection-local protocol errors rather than changing
process-wide Xlib handlers. Wayland discovers an actual seat and prefers advertised ext data
control, then wlr data control, on an independent publisher connection. Both serve each target's
own bytes, retain in-flight snapshots through replacement, and bound transfers and their lifetime.
Retirement closes only matching sources/windows and owned transfers; it never unconditionally
clears a successor's selection. The publisher's polling source and connections close before GTK.

Some GDK versions reject the legacy secrecy target. GDK interning is not a capability test for
these raw publishers. On Wayland without data control, supported **unprotected** offers may
still use a complete GDK union under the same lease. Protected offers refuse before changing
the prior selection; the fallback never strips the required marker. Connection failure does not
silently switch a raw publisher to GDK. Origin metadata is not a substitute secrecy marker.
Native submission is not a promise of later visibility or rollback after an uncertain error.
Standard GDK Wayland publication can depend on the compositor's input/selection-serial
policy; a successful local setter is not independent readback. The isolated no-manager
fallback fixture requires a legitimate input serial as well as an active private window.
The isolated KWin fixture supplies one confined key event and verifies external body and
origin readback without weakening protected-offer refusal. Its forced no-manager probe
still uses GDK's real private display; it is not a complete no-data-control compositor
matrix or GNOME support clearance. Independent surface, failure-path and final V1 gates
remain separate from implementation.

Open uses `GtkUriLauncher` on GTK's context and normalized HTTP(S) only. Its actual typed
submission is inside the lease. A failed async completion after submission is partial/uncertain,
not proof of rollback; success is a handoff, not proof that a browser became visible. Test-only
private handler registration is isolated in a fresh child with private HOME/XDG/display/bus set
before GTK/GIO initialization, never by changing the parent test process's MIME environment.

## Desktop integration contract

The agent installs and provides `FollowService`. After the platform has started, retrieve
it with `await runtime.service(FollowService.self)` and call `await service.setPlatform(adapter)`.
The adapter implements the `Sendable` protocol `FollowPlatform`:

- `writeClipboard(_:origin:lease:) async throws -> FollowEffectResult`: write the content and
  origin in the **same** clipboard offer. Respect `origin.keep` and don't-keep concealment.
- `requestPermission(_:lease:) async -> FollowEffectResult`: present the question and return
  promptly, **without waiting for the person's answer**. `kind` is `follow` or `open`; the prompt
  carries `id`, `device_id`, `expires_at`, and an Open question's normalised `url`. Resolve the
  display name using the paired-device summary, not the marker payload.
- `openURL(_:lease:) async throws -> FollowEffectResult`: invoke the platform browser opener,
  never a shell command.
- `withdrawPrompt(id:lifetime:) async`: destroy only that question in that adapter lifetime.
- `retire(lifetime:) async`: fence admission, cancel and join that lifetime's owned work and
  remove its widgets. There is deliberately no production default no-op implementation.
  Test doubles implement these explicitly because they own no native widgets/callbacks.

Every method receives a `FollowEffectLease`. Finish native preparation and executor hops
first, then call `lease.commit { /* synchronous terminal native handoff */ }`. This is the
only authorized effect boundary: there is no legacy/default unguarded implementation. The
closure must not suspend, start a Task, enqueue another closure, defer a process launch, or
re-enter the authorization owner. An executor hop belongs **before** `commit`, never inside
it. Native submission must happen inside it, not on later callback completion. Prompt
presentation must likewise occur there, not merely record that a UI callback was scheduled.

The lease is immutable and cannot be publicly constructed. Copies share a single use.
`FollowEffectResult.rejected` means the closure did not execute; `.committed` means it returned.
A native error can throw from `commit`; this also consumes the lease. Neither a throw nor a
later fence rolls back an already submitted or partially performed native operation. Report
such native failures honestly; a committed handoff is not a guarantee of subsequent browser
visibility. Core control commands still report request/answer acceptance, not desktop visibility.

One core authority serializes lease validation, consumption and synchronous invocation with
invalidation. Refusal/reset invalidate dispatched clipboard work before the settings write
can suspend. Permission and Open-policy writes retain admission-order persistence chains;
reads wait for the in-flight write and retry when its revision changes. Real Store errors
propagate, and a failed predecessor does not prevent a later explicit policy choice. A failed
write does not pretend to roll back a prior persisted policy. Subsequent reads use actual
persisted state, never an old read relabelled under a newer revision.

Detach, replacement and terminal stop fence all old leases. A newer verified same-sender
follow arrival fences older clipboard work immediately. Authorized follow writers reserve
original ingress order before retention/native preparation, across senders too; a failed
newer eligible write does not resurrect an older write. Refused/unset senders do not advance
that eligible watermark. Granting a held item uses its original ingress position, not the
answer's completion time. Linux local Copy now calls synchronous `admitLocalCopy()` before
fetching full content or hopping to GTK. This immediately advances the same eligible watermark;
its lease cannot publish over a later eligible local/remote write, even if that newer operation
fails. Every Linux writer, including secret/pairing-code Copy, uses this authority. The macOS
adapter must adopt it separately; this increment does not change Mac sources or personal state.

Presentation leases check the current pending generation, deadline and adapter lifetime at
actual presentation. Replacement invalidates a queued presentation even when a Follow
question preserves its id and original deadline; an already presented Follow question is
not stacked again. The authority records presentation inside the synchronous commit, not
when the async adapter callback returns. Replacing the generation and inheriting that state
share the commit lock: if the old presentation wins, the replacement preserves it; if the
replacement wins, the old lease is rejected and the unpresented current question can show.
Rejected attempts do not mark a question presented. This state is retired with the question
or adapter lifetime, so attaching a new adapter can replay a still-live question.
Permission-write admission fences queued presentation but does not itself retire a live
question's committed state: if persistence fails, same-lifetime Follow payload replacement
must not show that question again. Attaching a replacement adapter first revokes the old
lifetime, then issues fresh presentation generations for current live questions, including
those left pending by failed writes. No new arrival is needed. Replay preserves the original
question ID/deadline and latest held payload; it does not restore an invalidated old lease.
After an awaited callback, replay re-reads the current pending item rather than reusing a
snapshot. A presentation already committed in the new lifetime is not duplicated. Answer,
expiry and successful permission resolution still retire the question.

An Open replacement has a new id and URL; the old native question is withdrawn. A fresh explicit one-shot answer uses the policy
epoch at **answer admission**, not question creation, without waiting for a Store read/write.
An earlier same-device policy update (including a failed write) does not poison that answer.
Its lease still retains the question deadline, sender-arrival and adapter-lifetime fences;
a policy change admitted **after** the answer fences its dispatched but uncommitted handoff.
An ask policy change likewise fences dispatched always-Open work before its Store write can
suspend. No fence rolls back a handoff that already committed.

Return an answer through `FollowService.answer(id:allow:)` or `follow.answer`. A Follow answer
sets the sender's allowed/refused permission. Its question stays pending until that is applied:
a Store failure leaves it to be answered again, and an answer overtaken by an unpair, a newer
permission choice, detach or stop fails with a non-success instead of `answered:true`. An Open answer applies to that single question,
not the device's future policy. `setPlatform(nil)` fences and retires the old adapter lifetime,
without terminating the service. `stop()` is the terminal admission fence. The agent awaits
`drain()` before platform GTK teardown; it joins owned expiry tasks, adapter retirement/withdrawal
work and in-flight permission/policy persistence. Never synchronously wait on the cooperative
executor. Retire by the lease's `lifetimeID`, not adapter object identity: the same adapter can
be detached/re-attached, and a delayed old retirement must not fence its new lifetime.

Attaching an adapter replays still-live questions, so replace questions by id rather than
stacking duplicate dialogs. Re-read `follow.prompts` when displaying or answering a question:
expired/superseded ids are rejected, and an Open replacement has a new id and URL. Detaching
an adapter does not grant permission or extend a deadline. Do not cache a prompt's body;
Follow questions intentionally contain no clipboard content. `stop()` is terminal for the
agent's lifecycle; do not use it as a panel-close action.

Origin marker types, containing UTF-8 JSON `{ "device_id": "…", "keep": true|false }`:

- macOS private pasteboard type: `org.catflap.clipboard-origin` (`ClipboardOrigin.macType`).
- Linux MIME type: `application/x-catflap-clipboard-origin` (`ClipboardOrigin.linuxType`).

Check raw offered password-manager marker types before reading **any** content or origin
payload. Linux uses `ClipboardHistory.ingestOffer` so both origin and body reads happen behind
these gates. Its returned `CapturedClipboardOffer` binds them together: Wayland reads use one
selection serial; X11 reads use one owner/timestamp and reject an intervening owner change.
Other adapters may retain `ingest(...origin:read:)` only when they already have an equally bound
snapshot. Even an undecodable origin marker remains in `offeredTypes`, suppressing onward
follow without granting permission. Do not translate it into an unmarked local copy. Its
Keep choice is unknown, so the core treats it like `keep:false` and records no body.

Control requests have string arguments; responses use snake_case and ISO-8601 dates:

| Command | Arguments | Result |
| --- | --- | --- |
| `follow` | optional `device_id` | `target`, optional `device_id`, `permission`, `open_policy`, `last_failure` |
| `follow.set` | `device_id` **or** `off=true` | target settings |
| `follow.permission` | `device_id`, optional `permission=unset\|allowed\|refused` | device settings |
| `links.policy` | `device_id`, optional `policy=ask\|always` | device settings |
| `follow.prompts` | none | metadata-only array of live questions (Open includes URL) |
| `follow.answer` | `id`, `allow=true\|false` | `answered:true` |
| `open` | `device_id`, received transfer `id` | `requested:true` (may await a question, not a browser) |
| `clip.filter` | optional `filter_secrets=true\|false` | `filter_secrets` boolean |
| `transfers.send` | existing arguments, `intent=open` | existing transfer batch |

Platform failures do not undo verified receipt. `follow` exposes a fixed, content-free
`last_failure`; platform exception values are never copied into it. A headless test adapter is
available only when both `CATFLAP_PLATFORM=off` and `CATFLAP_TEST_FOLLOW_PLATFORM=1` are set.
It implements the same lease-bearing hooks. Its synthetic clipboard offer (content and origin)
and write count change synchronously inside `commit`; only then does the simulated watcher
call `ClipboardHistory.ingest`. Watcher observation is downstream of publication, not an async
publication hidden inside the gate; a watcher failure cannot undo the committed offer. Its
synthetic URL handoff also happens synchronously inside `commit`, without a clipboard/browser.
All prior in-tree protocol conformers, including the headless adapter and controlled test
doubles, implement explicit lifetime retirement/withdrawal. Their synthetic counters remain
headless core evidence, never native clipboard or browser proof. Native coverage is recorded
separately by source-bound private surface receipts. Neither kind is pairing-policy, public
release, or V1 clearance.

A lifetime fence prevents old uncommitted effects; it does **not** alone join callbacks or
whole-agent resources. Linux `FollowEffectTasks` tracks answer/local-fetch tasks by lifetime,
`LinuxFollowAdapter` tracks typed URI submissions and waits for their completions, and
`FollowPromptController` owns nonmodal question widgets. `GtkLoop` closes admission, drains
accepted jobs exactly once, and returns nil for post-close work before its thread is joined. The new tests release and join their callback tasks on success and failure,
and capture timer/memory handles at creation before answer/replacement/stop can remove them.
Existing receiver admission, retention/Keep, filter and loop rules remain in force. Unpairing
and legacy-consent migration remain separate policy decisions; this API does not change them.

The replay regression uses a real SQLite permission-write failure and replacement before
any new arrival or expiry, with committed and queued old presentations and an awaited
multi-question callback. Its corrected ordering control keeps an older held item from
publishing over a newer eligible sender even after explicit consent. The review classified
R1 as an existing earlier-BASE interaction; the fail-first run establishes it dynamically
only on the reviewed product, not on that earlier baseline. Existing G3 concurrency tests
establish contender readiness and outcomes, not deterministic lock contention. The finite
verification output does not retain a complete XCTest skip tally; headless suite totals do
not establish native-platform execution or any of the excluded completion claims above.

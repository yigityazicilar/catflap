# Managed relay: one Linux operator, one DERP process

This is the server-side part of R4. It grants transport to the holder of a registered **DERP node public key**, not to a device name, IP, billing record or Catflap peer. An empty policy denies everyone. It does not read or write Catflap state. No managed component is required for self-hosting.

## Trust boundary

Use the `cmd/derper` from `tailscale.com@v1.105.0-pre.0.20261013225543-fb79793d99f5`; provision and verify that binary as a trusted operator input. `derp/derpserver.Server.recvClientKey` opens the encrypted client info using the claimed public key **before** `verifyClient` calls `POST /admit`. The pinned `tailcfg/derpmap.go` defines the request (`NodePublic`, `Source`) and response (`Allow`). Sending a key to the HTTP endpoint is **not** proof of possession and cannot create a relay connection.

The supervisor binds the callback to an OS-assigned IPv4 loopback port before starting derper. It fixes `-verify-client-url-fail-open=false` (the upstream default is **true**), manual TLS, no mesh key/peers (mesh peers bypass the callback), no STUN, no ACME, no auxiliary HTTP port, and no arbitrary extra flags or inherited child environment. Run the two processes under one dedicated unprivileged account in a dedicated network namespace with **only trusted local processes**. Loopback is the callback trust boundary, not client authentication. Do not proxy or expose the callback. Do not forward untrusted traffic from a loopback or Tailscale source to derper: its built-in `/debug/` treats those sources as trusted. Pin a non-setuid executable with no file capabilities; Linux parent-death signaling must not be cleared by a privileged exec.

Only the filesystem operator may change the policy. Serialize edits (one writer); use local storage with working Unix permissions, atomic rename and flock, trusted ancestor directories, and a reliable clock. No registration, billing, peer management or administrative HTTP endpoint exists in the controller. For a well-formed callback it returns `200 {"Allow":true|false}`. Unknown, revoked, expired and rate-limited registrations get the same negative decision. An invalid request gets a non-200 denial. `Source` is validated but is never a credential. Keep private keys on devices; do not supply key bundles, invitation codes, PSKs or addresses. The controller never logs request bodies, policy values or keys. Raw derper output is discarded, including on failure; use supervisor exit status and authenticated test connections to diagnose.

## Register and operate locally

1. Build on Linux with Go 1.27.2 or compatible newer Go: `go build -o "$OUT/managed-relay" .` from this directory. Choose a private local state directory `$STATE` (absolute path; owned by the service UID, mode `0700`, not a symlink). The operator must provide a manual TLS certificate and key for the configured DNS name in `$STATE/<hostname>.crt` and `.key`. Keep private files `0600`; derper creates its own private `derper.json` there on first start. Secure/restore the relay's server identity separately from the policy. Do not replace or rename the state directory while running.
2. Through a trusted local operator, associate the exact **public** node key(s) with an authorized entitlement. Verify the origin out of band; there is no external enrollment or billing integration. Write `$STATE/policy.next` under `umask 077`. The format is whitespace-delimited; blank lines and full-line `#` comments are ignored. Example **template** (substitute canonical `nodekey:` + 64 lowercase hex characters; placeholders are deliberately invalid):

   ```text
   # entitlement LABEL UTC-EXPIRY KEY-SLOTS ADMISSIONS-PER-60-SECONDS
   entitlement example 2030-01-01T00:00:00Z 2 12
   # register LABEL KEY-EXPIRY PUBLIC-NODE-KEY
   register example 2029-10-01T00:00:00Z <server-public-node-key>
   register example 2029-10-01T00:00:00Z <client-public-node-key>
   ```

   Declare an entitlement before its registrations. Labels are short lowercase identifiers, not real identities. A key may appear only once in the whole file. Each registration (including expired entries) occupies one slot. Both limits are integers from 1 to 1024; the snapshot is capped at 256 KiB. A registration expires at the **earlier** of the two RFC3339 deadlines. Invalid or over-quota policy prevents startup; there is no last-good fallback. An empty file is a valid deny-all policy.
3. Validate and atomically install on the same filesystem:

   ```sh
   "$OUT/managed-relay" check "$STATE/policy.next" && mv -T -- "$STATE/policy.next" "$STATE/policy"
   ```

   The policy and its parent must be private and owned by the effective UID. Keep a durable, current source of authorized registrations; after a storage failure do not restore an older policy that resurrects revoked keys. If uncertain, start empty. Use your local store's sync/durability procedure before declaring a persistent change complete.
4. Start one foreground generation, for example inside the operator's isolated environment:

   ```sh
   "$OUT/managed-relay" serve -state "$STATE" -derper "$PINNED_DERPER" \
     -hostname relay.test -listen 127.0.0.1:8443
   ```

   Use the same trusted TLS name, endpoint and port in the client region. Paths to the state directory and derper must be absolute. The state-directory lock prevents concurrent generations. Do not separately run or automatically restart **derper**; the wrapper must own its lifecycle. The wrapper does not auto-restart. An authenticated DERP `ServerInfo` plus a successful packet exchange tests more than a TLS connect or HTTP 101.

## Rotate, expire, revoke

`verify-client-url` checks only at connection time. Removing a row alone is **not** an immediate kick. This implementation uses a deliberately coarse barrier: the supervisor **kills and waits for the entire owned derper process**, closing every socket, including handshakes and duplicate connections. It does this when the policy bytes change, the file disappears/becomes unsafe, the admission listener fails, or the earliest eligible key/entitlement expires. Policy checks normally run every 250 ms; expiry also has a deadline timer. A SIGTERM, SIGHUP or SIGINT stops the generation rather than reloading it in place. On supervisor death Linux delivers SIGKILL to derper (`Pdeathsig`). This is not a distributed revocation protocol or a real-time scheduling guarantee.

- **Rotate:** replace the old key with the new public key in one candidate snapshot. **Revoke:** remove a registration, or the entitlement and all its registrations. Install the validated snapshot, **wait for the old supervisor to exit**, and only then start a new generation. Exit status 1 with `policy changed or unavailable; generation stopped` or `registration expired; generation stopped` is an intentional stop; invalid replacement state must stay offline. Non-revoked sessions also disconnect and must reconnect; no local app pair is deleted.
- **Immediate barrier / emergency:** stop the supervised instance and wait for actual process exit **before** editing and restarting. If the controller is hung, kill it via the trusted local supervisor, verify the child has exited and the managed listener is gone, and keep the relay offline if this cannot be confirmed. Never acknowledge revocation based only on an editor save, elapsed time or an HTTP response. Do not suspend the supervisor independently of derper: new admissions time out closed, but a suspended process cannot execute an active-expiry timer.
- **Expiry:** restart with the same snapshot after an expiry stop. The expired key is omitted; unrelated valid registrations can reconnect. **Rollback:** stop first and reconstruct a validated policy from *current* authorizations, not yesterday's allowlist. Do not relax fail-closed flags to restore availability.
- **Limits:** the rolling one-minute admission budget is shared across keys of an entitlement and updated atomically. Unknown keys consume no entitlement slots or admission budget. Derper also limits TCP accepts to 20/s with a burst of 40. These are registration and connection-admission controls, **not** transferred-byte quotas, billing meters or concurrent-session counters. Budgets are local to a generation and reset on operator restart. The hook has no per-frame accounting or disconnect callback. Multi-relay limits and availability require separate work.

## Which device keys to register

- **Already paired:** with the agent stopped, `catflap relay-keys` reports the permanent `server` and `client` public keys for an unenrolled identity. Register both to carry traffic for that pair. Moving it from another relay also requires the [authenticated location exchange](../../docs/relay-migration.md); registration does not change its saved address.
- **Pairing for the first time on this relay:** follow [managed pairing](../../docs/managed-pairing.md). Each device explicitly enrolls a third public key, `pairing`; allow three registration slots per device and register all three keys. The initiator names the intended recipient's public pairing key. The dedicated pairing nodes use their locally held private keys, and the invitation address has a fresh PSK. Never register a key from an invitation or permit unknown keys to make legacy pairing work.
- **Revoking a whole device:** remove **all** its registrations (including `pairing` when enrolled) using the stop-and-restart procedure above. Removing just its pairing key does not block established pairs from using the permanent keys.

Relay admission does not add an application peer or grant Follow/Open or clipboard access. Both people must still compare the six digits and confirm. The [isolated Linux fixtures](../../docs/testing-isolated-relay.md) cover fresh pairing separately from cutover, revocation and self-hosted recovery; the backend suite checks active expiry, rotation and unknown-key denial. None of these is a packaged-device check.

## Verification

From this directory, with an offline Go module cache matching `go.sum`, OpenSSL 3, a race-enabled Go toolchain/C compiler, `ip`, `ss` and permission to create Linux user/network/PID namespaces:

```sh
GOMODCACHE=/path/to/go/pkg/mod TMPDIR=/private/scratch bash verify.sh /absolute/path/to/pinned/derper
```

The runner creates a private scratch tree and fresh loopback-only network namespace. It checks gofmt, builds the service, runs `go vet` and race-enabled unit/integration tests, then checks for surviving listeners/processes before tearing down the namespace. The TLS and node keys are synthetic. The tests exercise denial after DERP proof (not just HTTP status), payload delivery, rolling limits, rotation while connected, active expiry, invalid policy, callback timeout and supervisor death. No public service or host firewall is needed.

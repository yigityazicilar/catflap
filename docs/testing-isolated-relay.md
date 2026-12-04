# Prove a transfer used a self-hosted relay

This Linux development test starts two real Catflap agents and a real `derper`. It uses a private network namespace containing **only loopback**, blocks outbound UDP (including direct WireGuard traffic), maps only the test relay hostname, and uses a temporary TLS certificate. It changes no host firewall rules, DNS or trust settings. Run as a regular user with working unprivileged user namespaces. You need Python 3.9+, iproute2, nftables, util-linux and OpenSSL. Neither a Catflap account nor a Tailscale account is needed.

From the Catflap checkout, build the CLI as usual. Build the relay daemon from the *tailscale.com version selected by the pinned tailcat checkout*, not from `@latest`. Installing dependencies before the test may need Internet access; the running test has none.

```sh
swift build --disable-automatic-resolution
root=$PWD
(
  set -eu
  cd .build/tailcat-src
  version=$(go list -m -f '{{.Version}}' tailscale.com)
  go mod download "tailscale.com@$version"
  cd "$(go env GOMODCACHE)/tailscale.com@$version"
  GOTOOLCHAIN=local go build -mod=readonly -o "$root/.build/relay-fixture-derper" ./cmd/derper
)
python3 scripts/test-isolated-relay.py .build/debug/catflap .build/relay-fixture-derper
```

The test compares the six pairing digits, confirms both peers, sends a random 512 KiB file, and checks the sender record, receiver record, actual file SHA-256, and relay byte counters. It stops and restarts both agents, reverses the sender and receiver, and repeats with a **different** payload without re-pairing. A transfer that succeeds without advancing both relay counters by at least the payload size fails. Agent shutdown must succeed without a forced kill. Synthetic identities, trust material and payloads are removed at exit.

This checks two processes on one Linux host, not packaged macOS behavior or a product UI that distinguishes direct from relayed transfers.

## Existing pair: outage, managed cutover, revocation, recovery

From the checkout, build the Linux supervisor and pass it to the same fixture:

```sh
(cd relay/managed && GOTOOLCHAIN=local go build -mod=readonly -o ../../.build/fixture-managed-relay .)
python3 scripts/test-isolated-relay.py .build/debug/catflap .build/relay-fixture-derper --managed .build/fixture-managed-relay
```

Use a short private `TMPDIR` so the generated Unix socket path fits. The fixture stops both agents and checks that neither relay accepts connections before exchanging per-peer encrypted location files. It registers the two **public** keys produced by `catflap relay-keys` for each device, starts a different TLS relay under the managed supervisor and verifies two more transfers across a restart. It removes one device's registrations while the agents are connected, waits for the supervisor and relay to stop, and restarts with the revoked key absent. The revoked device must fail an application peer check while the relay is up. Finally the pair returns to the self-hosted relay and transfers another file without pairing again. A passing cutover does not by itself establish first-time managed pairing.

## Fresh pair: registered keys and two confirmations

Run `python3 scripts/test-managed-pairing.py .build/debug/catflap .build/relay-fixture-derper .build/fixture-managed-relay`. This separate fixture starts with three enrolled but unpaired devices. Only the intended recipient can use the invitation. Both devices must confirm before either stores a peer; the third cannot send. The success check compares the received 512 KiB file digest and both relay byte counters. See [managed pairing](managed-pairing.md) for the enrollment steps and the optional low-space refusal test.

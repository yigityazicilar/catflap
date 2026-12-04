# Move an existing pair to another relay

Use `migrate-relay` when the devices are already paired. You need a build with these commands on **both** devices, their existing data directories and keys, and a DERP relay with a DNS hostname and a valid TLS certificate on port 443. This does not provision the relay. `set-relay` is for a device with no pairs: before its first pairing, or after the last pair was removed, when it moves the address to the new relay and keeps the identity and keys. Do not erase an identity, edit the database or run as another user.

## Cut over

1. On each device, note the **other** device's ID from `catflap devices` while its agent is running. Use the ID, not the display name. If a device is away, it can do this when it returns; the local device list does not need the old relay. Stop the local agent (including any automatic restart) before running migration commands. Use the same signed build/key access on macOS. Append `--data-dir PATH` to each command if not using the default identity.
2. On the first device, select the new relay and write an export for the second device. Substitute your relay hostname and the recorded device ID. Use a **new filename in an owner-controlled private local directory**; the exporter will not overwrite a file.

   ```sh
   catflap migrate-relay select relay.example.com
   catflap migrate-relay export SECOND_DEVICE_ID first-to-second.location
   ```

   Selection switches only this device's listener configuration. On export, Tailcat briefly starts with its original keys, the existing allowlist and the new region to generate the address; no application port is opened. No confirmation from the other device, old relay, or default map is needed. You may restart the agent now. Existing peers with a different stored region are not dialed until their locations match.
3. Carry `first-to-second.location` to the second device, for example on removable media. When it returns, stop its agent and run:

   ```sh
   catflap migrate-relay select relay.example.com
   catflap migrate-relay import FIRST_DEVICE_ID first-to-second.location
   catflap migrate-relay export FIRST_DEVICE_ID second-to-first.location
   ```

4. Carry `second-to-first.location` back. Stop the first agent if it was restarted, then run:

   ```sh
   catflap migrate-relay import SECOND_DEVICE_ID second-to-first.location
   ```

   Restart both agents normally. Repeat the export/import **in each direction for each existing pair**, not once for all recipients. Send a known test file, compare its digest at the recipient, restart and repeat: a successful import alone does not verify reachability or delivery. Remove the carried files when finished; never paste addresses, keys or pairing codes into a terminal, ticket or chat.

## What commits and how to recover

- A local selection atomically replaces only the listener's relay metadata. Selecting a host does not change the stored keys, authorize a client or change any peer address. An interrupted exchange can leave one direction pending. Resume it; it does not fall back to another host.
- Each file is encrypted and authenticated with a key derived specifically for migration from the existing pair secret. The sender, recipient, sequence and native address are authenticated together. Import requires that exact pair, the locally selected region (including TLS settings) and the original server identity. It cannot create a device, replace its client key, mark it confirmed, grant Follow/Open or copy history and settings from another device.
- An import commits one peer address and its replay counter in a single SQLite transaction. A failed import leaves both as they were. If interrupted, retry the file with the agent stopped. A stale result means that sequence or a newer one was already accepted. If unsure, export a fresh file for that peer to a new filename. Skipped export numbers are harmless; no clock synchronization is needed.
- If import says the location is invalid, check the selected host, sender and recipient IDs and that the file arrived intact. If the lock is held, stop the local agent; do not delete its lock file. If keys are missing or inaccessible, recover the original identity rather than minting new keys.
- To return to a previous **self-hosted** relay, select its hostname on both ends and exchange **fresh** exports. Do not roll back the data directory, restore a stale DB snapshot or downgrade to an older build as a migration mechanism: restoring old state can rewind replay counters, and older binaries do not enforce the pending-route guard. Switching back to automatic public-map selection is not provided.

#!/usr/bin/env bash
# Usage: bash verify.sh /absolute/path/to/the/pinned/derper
set -euo pipefail
umask 077
cd -- "$(dirname -- "$0")"
[[ $# == 1 && $1 == /* && -f $1 && -x $1 ]] || { printf '%s\n' 'supply the absolute path to the pinned derper' >&2; exit 2; }
: "${TMPDIR:?set TMPDIR to a private scratch location}"
export DERPER="$1" GOTOOLCHAIN=local GOENV=off GOWORK=off GOSUMDB=off GOTELEMETRY=off GOFLAGS='-modcacherw -mod=readonly'
proxy="$(go env GOMODCACHE)/cache/download"
[[ -d $proxy && $proxy == /* ]] || { printf '%s\n' 'offline Go module proxy required' >&2; exit 2; }
export GOPROXY="file://$proxy" GONOPROXY=none
scratch="$(mktemp -d -- "$TMPDIR/managed-verify.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
export HOME="$scratch" TMPDIR="$scratch" GOCACHE="$scratch/build" GOMODCACHE="$scratch/mod" MANAGED_BIN="$scratch/managed-relay"
MANAGED_PARENT_NETNS="$(readlink /proc/self/ns/net)"; export MANAGED_PARENT_NETNS
# If isolation is unavailable, stop. PID namespace teardown is a second
# cleanup barrier; assert quiescence *before* relying on that teardown.
timeout 300s unshare --user --map-root-user --net --pid --fork --kill-child --mount-proc bash -euc '
  ip link set lo up
  [[ $(readlink /proc/self/ns/net) != "$MANAGED_PARENT_NETNS" && $(ip -o link show | wc -l) == 1 ]]
  [[ -z $(gofmt -l *.go) ]]
  go build -o "$MANAGED_BIN" .
  go vet -tags=integration ./...
  go test -race -tags=integration -count=1 -timeout=90s -v ./...
  [[ -z $(ss -H -lntu) ]]
  for exe in /proc/[0-9]*/exe; do
    target=$(readlink "$exe") || continue
    [[ $target != "$MANAGED_BIN" && $target != "$(realpath "$DERPER")" ]]
  done
  printf "%s\n" "cleanup: no TCP/UDP listeners or live managed-relay/derper processes"
'

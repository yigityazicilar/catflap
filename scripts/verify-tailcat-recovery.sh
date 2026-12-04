#!/usr/bin/env bash
# Cold Linux/amd64 restore. Use a locally trusted, digest-pinned Go/C toolchain image.
set -euo pipefail
if (($# != 3)); then
    printf 'usage: bash %s KIT TRUSTED_MANIFEST_SHA256 LOCAL_IMAGE_ID\n' "$0" >&2; exit 64
fi
kit=$(realpath -- "$1"); expected=$2; image=$3
[[ $expected =~ ^[a-f0-9]{64}$ && $image =~ ^sha256:[a-f0-9]{64}$ ]] || exit 64
python3 - "$kit" "$expected" <<'PY'
from pathlib import Path
import hashlib, json, sys
root=Path(sys.argv[1]); file=root/'manifest.json'
def sha(path): return hashlib.sha256(path.read_bytes()).hexdigest()
if sha(file) != sys.argv[2]: raise SystemExit('manifest hash mismatch')
manifest=json.loads(file.read_bytes()); assert manifest['format']==1
for name, expected in manifest['files_sha256'].items():
    path=root/name
    if not path.is_file() or path.is_symlink() or not path.resolve().is_relative_to(root) or sha(path)!=expected:
        raise SystemExit('kit input hash mismatch')
print('Verified manifest and',len(manifest['files_sha256']),'source/module inputs')
PY
pin=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tailcat_commit"])' "$kit/manifest.json")
[[ $pin =~ ^[a-f0-9]{40}$ ]] || exit 64
docker run --rm --pull=never --network=none --read-only --cap-drop ALL --security-opt no-new-privileges \
  --user "$(id -u):$(id -g)" --pids-limit 512 --cpus 6 --memory 8g \
  --tmpfs "/work:exec,uid=$(id -u),gid=$(id -g),mode=0700,size=5g" \
  -v "$kit:/kit:ro" -e PIN="$pin" --entrypoint /usr/bin/timeout "$image" -k 5s 300s bash -euo pipefail -c '
    umask 077
    export PATH=/usr/local/go/bin:$PATH HOME=/work/home TMPDIR=/work/tmp GOPATH=/work/gopath GOCACHE=/work/gocache GOMODCACHE=/work/modcache
    export GOTOOLCHAIN=local GOPROXY=file:///kit/proxy GIT_TERMINAL_PROMPT=0 GOWORK=off GOFLAGS="-p=6 -mod=readonly" GOSUMDB=sum.golang.org
    mkdir -p "$HOME" "$TMPDIR"
    test ! -e "$GOCACHE"; test ! -e "$GOMODCACHE"; test ! -e /work/app
    cp -R /kit/catflap /work/app; cd /work/app
    mkdir -p .build; git -c protocol.allow=never -c protocol.file.allow=always clone --quiet --no-local --depth 1 file:///kit/tailcat.git .build/tailcat-src
    test "$(git -C .build/tailcat-src rev-parse HEAD)" = "$PIN"; git -C .build/tailcat-src fsck --full --no-dangling
    go version; bash scripts/build-libtailcat.sh
    test -s build/lib/libtailcat.so
    printf "%s\n" "#include <stdio.h>" "#include \"tailcat.h\"" "int main(void){ unsigned v=tc_abi_version(); printf(\"fresh libtailcat ABI %u\\n\",v); return v==1 ? 0 : 1; }" > /work/abi.c
    cc /work/abi.c -I Sources/CTailcat -L "$PWD/build/lib" -Wl,-rpath,"$PWD/build/lib" -ltailcat -o /work/abi
    /work/abi; sha256sum build/lib/libtailcat.so
  '

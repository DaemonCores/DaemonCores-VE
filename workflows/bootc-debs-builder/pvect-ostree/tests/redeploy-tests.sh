#!/bin/bash
# Behaviour test of the persistent-source round trip:
#   publish -> create -> records -> images loaded -> host wiped -> redeploy.
# Run:  tests/redeploy-tests.sh
# The shipped pvect-ostree code runs for real; pct is a stateful fake writing
# PVE-style config files, podman/compose2bootc/pvesm/pvesh are fakes, and the
# root-only deployment steps (ostree, composefs, mounts) are stubbed. The last
# section runs the shipped compose2bootc generator for real.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../usr/sbin/pvect-ostree"
C2B="$HERE/../../compose2bootc/usr/sbin/compose2bootc"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
HOST="$TMP/host"       # state a fresh host loses
KEEP="$TMP/persistent" # persistent storage
mkdir -p "$BIN" "$HOST/lxc" "$HOST/images" "$HOST/stacks" "$KEEP/secrets"
export T_HOST=$HOST T_LOG="$TMP/calls.log"
: >"$T_LOG"

cat >"$TMP/storage.cfg" <<'EOF'
dir: dir-a
	content rootdir images vztmpl
EOF

cat >"$BIN/pvesm" <<'EOF'
#!/bin/bash
printf 'name\ttype\tstatus\n'
printf 'dir-a\tdir\tactive\n'
EOF

cat >"$BIN/pct" <<'EOF'
#!/usr/bin/env python3
import os, sys, urllib.parse
host = os.environ["T_HOST"]
cmd, vmid, rest = sys.argv[1], sys.argv[2], sys.argv[3:]
conf = f"{host}/lxc/{vmid}.conf"
state = f"{host}/{vmid}.running"
with open(os.environ["T_LOG"], "a") as log:
    log.write("pct " + " ".join(sys.argv[1:]) + "\n")
if cmd == "create":
    opts, args = {}, rest[1:]
    while args:
        key = args.pop(0).lstrip("-")
        if key in opts:
            sys.exit(f"duplicate option {key}")
        opts[key] = args.pop(0)
    lines = []
    for line in opts.pop("description", "").split("\n"):
        if line:
            lines.append("#" + urllib.parse.quote(line))
    for key, value in opts.items():
        source, *extra = value.split(",")
        if (key == "rootfs" or key.startswith("mp")) and not source.startswith("/"):
            store, size = source.split(":")
            source = f"{store}:subvol-{vmid}-{key}"
            value = ",".join([source] + extra + [f"size={size}G"])
        lines.append(f"{key}: {value}")
    with open(conf, "w") as fh:
        fh.write("\n".join(lines) + "\n")
elif cmd == "status":
    print("status: running" if os.path.exists(state) else "status: stopped")
elif cmd == "start":
    open(state, "w").close()
elif cmd == "shutdown":
    os.remove(state)
elif cmd == "exec":
    if not os.path.exists(state):
        sys.exit("CT not running")
    inner = rest[1:]
    if inner[:2] == ["getent", "passwd"]:
        print(f"svc:x:{inner[2]}:{inner[2]}::/var/home/svc:/bin/bash")
    elif inner[-2:] == ["podman", "load"]:
        with open(f"{host}/{vmid}.loaded", "a") as fh:
            fh.write(f"{inner[2]} {sys.stdin.read().strip()}\n")
EOF

cat >"$BIN/podman" <<'EOF'
#!/bin/bash
store="$T_HOST/images"
key() { tr '/:' '__' <<<"$1"; }
echo "podman $*" >>"$T_LOG"
case "$1 $2" in
  "image exists") [[ -f $store/$(key "$3") ]] ;;
  "build -t")
    ctx=${!#}
    [[ -f $ctx/Containerfile ]] || exit 1
    : >"$store/$(key "$3")" ;;
  "pull "*) exit 1 ;;
  "save "*) [[ -f $store/$(key "$2") ]] && echo "$2" ;;
  *) exit 1 ;;
esac
EOF

cat >"$BIN/compose2bootc" <<'EOF'
#!/bin/bash
echo "compose2bootc $*" >>"$T_LOG"
verb=$1 compose=$2 name=$4
[[ $3 == --name && -f $compose ]] || exit 1
[[ $verb == install-timer ]] && exit 0
units="$COMPOSE2BOOTC_STATE_ROOT/$name/context/systemd/users/1500"
mkdir -p "$units"
printf '[Container]\nImage=localhost/app:v1\n' >"$units/app.container"
EOF

cat >"$BIN/pvesh" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$BIN"/*

cat >"$TMP/pvect.conf" <<EOF
STATE_DIR=$KEEP/cts
COMPOSE_DIR=$KEEP/compose
COMPOSE_ENV_DIR=$KEEP/secrets
STACKS_DIR=$HOST/stacks
TEMPLATE_STORAGE=dir-a
ROOTFS_STORAGE=dir-a
LOAD_TIMEOUT=2
EOF

export PATH="$BIN:$PATH"
export PVECT_CONF="$TMP/pvect.conf" PVECT_STORAGE_CFG="$TMP/storage.cfg"
export PVECT_LXC_CONF_DIR="$HOST/lxc"

# shellcheck source=../usr/sbin/pvect-ostree
source "$SCRIPT"
set +e

# Root-only steps. pve configs stay owned by the fake pct.
need_root() { :; }
need_tools() { :; }
cmd_deploy() { :; }
normalise_conf() { :; }
mount_rootfs() { :; }
alloc_template() { echo seed.tar.gz; }
ct_sysroot() { echo "$HOST/sysroot"; }

fail=0
ok() { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
check() {
  local name=$1
  shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}
logged() { grep -qF -- "$1" "$T_LOG"; }

# --- a stack with sibling files ---------------------------------------------
SRC="$TMP/src/app"
mkdir -p "$SRC/image" "$SRC/conf"
cat >"$SRC/compose.yml" <<'EOF'
services:
  app:
    image: localhost/app:v1
    build: ./image
EOF
echo 'FROM scratch' >"$SRC/image/Containerfile"
echo 'setting=1' >"$SRC/conf/app.ini"
: >"$HOST/images/localhost_app_v1" # built by hand on the first host
# Rebuild configuration left by install-timer on the persistent storage.
printf 'COMPOSE=%s\nSECRET=x\n' "$SRC/compose.yml" >"$KEEP/secrets/app.env"
chmod 0600 "$KEEP/secrets/app.env"
seed_compose_env() { :; }

(cmd_publish "$SRC/compose.yml" --name app) >"$TMP/publish.out" 2>&1 \
  || { cat "$TMP/publish.out"; bad "publish"; }
REC="$KEEP/compose/app"
check "compose file recorded as docker-compose.yml" cmp -s "$SRC/compose.yml" "$REC/docker-compose.yml"
check "image/ directory recorded" cmp -s "$SRC/image/Containerfile" "$REC/image/Containerfile"
check "sibling files recorded" cmp -s "$SRC/conf/app.ini" "$REC/conf/app.ini"
check "payload kept beside the record" test -f "$REC/app.payload.env"
check "record directory is private" test "$(stat -c %a "$REC")" = 700

(cmd_create 101 localhost/app:latest --memory 2048 --onboot 1 \
  --net0 name=eth0,bridge=vmbr7,ip=10.0.0.5/24,type=veth \
  --mp3 /data,mp=/data --mp4 dir-a:4,mp=/srv/db \
  --mp1-size=32 '--lxc-line=lxc.environment: A=b') >"$TMP/create.out" 2>&1 \
  || { cat "$TMP/create.out"; bad "create"; }

check "registry records the compose source" \
  grep -qxF "COMPOSE='$REC/docker-compose.yml'" "$KEEP/cts/101.env"
args=$(tr '\0' '\n' <"$KEEP/cts/101.pct")
for want in --memory 2048 name=eth0,bridge=vmbr7,ip=10.0.0.5/24,type=veth \
  /data,mp=/data dir-a:4,mp=/srv/db --mp1-size=32 '--lxc-line=lxc.environment: A=b'; do
  check "pct record holds $want" grep -qxF -- "$want" <<<"$args"
done
check "images loaded into the service user store" \
  grep -qxF 'svc localhost/app:v1' "$HOST/101.loaded"
check "create announces the start/shutdown" grep -q 'starting it to load' "$TMP/create.out"
check "container left stopped after create" test ! -e "$HOST/101.running"
check "service started after the load" logged 'systemctl --user start app.service'

: >"$T_LOG"
(cmd_create 102 localhost/app:latest --no-load-images) >"$TMP/create2.out" 2>&1 \
  || { cat "$TMP/create2.out"; bad "create --no-load-images"; }
if logged 'pct start 102'; then bad "--no-load-images still starts the CT"; else ok "--no-load-images never starts the CT"; fi
rm -f "$KEEP/cts/102.env" "$KEEP/cts/102.pct" "$HOST/lxc/102.conf"

# --- fresh host: only the persistent storage survives ------------------------
cp "$HOST/lxc/101.conf" "$TMP/101.before"
rm -rf "$HOST" "$TMP/src"
mkdir -p "$HOST/lxc" "$HOST/images" "$HOST/stacks"
: >"$T_LOG"

(cmd_redeploy 101) >"$TMP/redeploy.out" 2>&1
rc=$?
[[ $rc -eq 0 ]] || cat "$TMP/redeploy.out"
check "redeploy succeeds" test "$rc" -eq 0
check "identical container config after redeploy" diff <(sort "$TMP/101.before") <(sort "$HOST/lxc/101.conf")
check "application image rebuilt from image/" logged "podman build -t localhost/app:v1 $REC/image"
check "stack image rebuilt from the record" logged "compose2bootc convert $REC/docker-compose.yml --name app"
check "images loaded again" grep -qxF 'svc localhost/app:v1' "$HOST/101.loaded"
check "rebuild timer reinstalled" logged "compose2bootc install-timer $REC/docker-compose.yml --name app"
check "timer configuration points at an existing compose" \
  grep -qxF "COMPOSE=$REC/docker-compose.yml" "$KEEP/secrets/app.env"
check "secrets and mode preserved" test "$(stat -c %a "$KEEP/secrets/app.env")$(grep -c '^SECRET=x$' "$KEEP/secrets/app.env")" = 6001
check "onboot container started" test -e "$HOST/101.running"
check "what is not restored is stated" grep -q 'not restored' "$TMP/redeploy.out"
check "sibling files survive a publish from the record" test -f "$REC/conf/app.ini"

: >"$T_LOG"
(cmd_redeploy 101) >"$TMP/again.out" 2>&1
check "existing container left untouched" grep -q 'left untouched' "$TMP/again.out"

rm -f "$HOST/lxc/101.conf" "$KEEP/cts/101.pct"
if (cmd_redeploy 101) >"$TMP/norec.out" 2>&1; then
  bad "redeploy without a pct record must fail"
else
  check "redeploy without a pct record refuses to guess" grep -q 'refusing to guess' "$TMP/norec.out"
fi

check "--help lists redeploy and load-images" \
  test "$(bash "$SCRIPT" --help | grep -cE 'pvect-ostree (redeploy|load-images|guest-destroy)')" = 3

# --- real compose2bootc: bind mount points outside /var ---------------------
GEN="$TMP/gen/binds"
mkdir -p "$GEN"
cat >"$GEN/compose.yml" <<'EOF'
services:
  web:
    image: docker.io/library/alpine:latest
    command: ["sleep", "infinity"]
    volumes:
      - /data:/data
      - /var/lib/app:/state
EOF
if COMPOSE2BOOTC_STATE_ROOT="$TMP/gen/state" COMPOSE2BOOTC_CONF_ROOT="$TMP/gen/conf" \
  bash "$C2B" generate "$GEN/compose.yml" --name binds --root >"$TMP/gen.out" 2>&1; then
  CF="$TMP/gen/state/binds/context/Containerfile"
  check "image ships the /data mount point" grep -qF "mkdir -p \"\$(realpath -m /data)\"" "$CF"
  if grep -q 'realpath -m /var' "$CF"; then bad "/var paths must not be baked in"; else ok "/var paths are left to the writable layer"; fi
else
  cat "$TMP/gen.out"
  bad "compose2bootc generate"
fi

# --- real compose2bootc: base image from the configuration -------------------
printf 'BASE=registry.invalid/conf-base:1\n' >"$TMP/gen/base.conf"
gen_base() { # name, extra environment assignments
  local name=$1
  shift
  env "$@" COMPOSE2BOOTC_CONF_FILE="$TMP/gen/base.conf" \
    COMPOSE2BOOTC_STATE_ROOT="$TMP/gen/state" COMPOSE2BOOTC_CONF_ROOT="$TMP/gen/conf" \
    bash "$C2B" generate "$GEN/compose.yml" --name "$name" --root >"$TMP/$name.out" 2>&1
  grep -m1 '^FROM ' "$TMP/gen/state/$name/context/Containerfile"
}
check "BASE of the configuration file is used" \
  test "$(gen_base confbase)" = "FROM registry.invalid/conf-base:1"
check "COMPOSE2BOOTC_BASE wins over the file" \
  test "$(gen_base envbase COMPOSE2BOOTC_BASE=registry.invalid/env-base:2)" = "FROM registry.invalid/env-base:2"

if ((fail)); then
  echo "redeploy tests FAILED"
  exit 1
fi
echo "redeploy tests PASSED"

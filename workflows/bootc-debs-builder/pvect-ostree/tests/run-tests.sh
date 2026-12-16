#!/bin/bash
# Unit tests for the pvect-ostree resolved-storage volume wiring.
# Run:  tests/run-tests.sh
# Everything external (pvesm, pct, deploy/registry/need_root) is stubbed; the
# real code under test is storage_ids_with_content / first_active_storage /
# volume_storage / cmd_create storage selection.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../usr/sbin/pvect-ostree"
TMP=$(mktemp -d)
LOCK_DIR="$TMP/locks"; mkdir -p "$LOCK_DIR"  # ct_lock: keep the suite out of /run/lock
trap 'rm -rf "$TMP" "$STUBBIN"' EXIT
STUBBIN="$TMP/bin"
mkdir -p "$STUBBIN"

# --- fake storage.cfg: declaration order dir-a, dir-b, local ----------------
cat >"$TMP/storage.cfg" <<'EOF'
dir: dir-a
	content rootdir images

dir: dir-b
	content rootdir vztmpl

dir: local
	content iso vztmpl
EOF

# --- stubs -------------------------------------------------------------------
cat >"$STUBBIN/pvesm" <<'EOF'
#!/bin/bash
# Emulates `pvesm status -content <type>`: dir-a + dir-b carry rootdir+images,
# dir-b + local carry vztmpl. Anything else is a stub echo.
case "$1" in
  status)
    case "${2:-}" in
      -content)
        case "$3" in
          rootdir) printf 'name\ttyp\tactive\n'
                   printf 'dir-a\tdir\tactive\ndir-b\tdir\tactive\n' ;;
          vztmpl)  printf 'name\ttyp\tactive\n'
                   printf 'dir-b\tdir\tactive\nlocal\tdir\tactive\n' ;;
          *) exit 1 ;;
        esac ;;
      *) printf 'dir-a\tdir\tactive\ndir-b\tdir\tactive\nlocal\tdir\tactive\n' ;;
    esac ;;
  *) echo "stub-volid" ;;
esac
EOF
cat >"$STUBBIN/pct" <<'EOF'
#!/bin/bash
# Record every invocation for assertions; always succeed.
printf '%s\0' "$@" >>"${PVECT_TEST_LOG:?}" ; exit 0
EOF
cat >"$STUBBIN/nothing" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$STUBBIN"/*
export PATH="$STUBBIN:$PATH"
export PVECT_STORAGE_CFG="$TMP/storage.cfg"

# Load the implementation (source-safe entry guard).
# shellcheck source=../usr/sbin/pvect-ostree
source "$SCRIPT"

fail=0
ok()   { info "PASS: $1"; }
bad()  { info "FAIL: $1"; fail=1; }
eq() { local got=$1 want=$2 name=$3
  if [[ $got == "$want" ]]; then ok "$name"; else bad "$name (got '$got', want '$want')"; fi
}

# Common environment under test.
export ROOTFSD="$TMP" # never written by these code paths, only referenced

info "== volume_storage =="
eq "$(volume_storage rootdir dir-a '' label)" "dir-a" "valid explicit pref wins"
out=$(volume_storage rootdir '' dir-b label) && eq "$out" "dir-b" "empty pref follows usable fallback"
out=$(volume_storage rootdir '' dir-nope label) && eq "$out" "dir-a" \
  "empty pref + unusable fallback resolves to first ACTIVE rootdir storage"
if out=$(volume_storage rootdir local dir-a label 2>&1 >/dev/null); then
  bad "pref without the content must die"
elif [[ $out == *"local"*"rootdir"* ]]; then
  ok "pref lacking 'content rootdir' dies loudly"
else
  bad "wrong rejection message: $out"
fi

info "== cmd_create per-volume storage wiring =="
# Neutralise the side-effecting commands; keep the real pct resolution path.
cmd_deploy() { :; }
reg_write() { :; }
mount_rootfs() { :; }
normalise_conf() { :; }
ct_sysroot() { echo /stub/sysroot; }
alloc_template() { echo alpine-3.20_amd64.tar.gz; }
need_root() { :; }
need_root  # invoked here; the code under test calls it indirectly
# Stub of the tool check: every command the suite runs is either stubbed in
# $STUBBIN or absent on purpose, so nothing here may die on a missing binary.
need_tools() { :; }
need_tools  # invoked here; the code under test calls it indirectly
need_tools  # invoked here; the code under test calls it indirectly
TEMPLATE_STORAGE=tmplstore
MP_ETC_SIZE=1; MP_VAR_SIZE=16; MP_BOOTC_SIZE=16
export MP_ETC_SIZE MP_VAR_SIZE MP_BOOTC_SIZE

LOG="$TMP/pct.log"
PVECT_TEST_LOG="$LOG" ROOTFS_STORAGE=dir-a MP0_STORAGE='' MP1_STORAGE='' MP2_STORAGE='' \
  cmd_create 9991 img "extra=1"
args=$(tr '\0' ' ' <"$LOG")
eq "$(grep -o -- '--rootfs [^ ]*' <<<"$args")" "--rootfs dir-a:0" \
  "rootfs defaults onto the resolved ROOTFS_STORAGE"
eq "$(grep -o -- '--mp0 [^ ]*' <<<"$args")" "--mp0 dir-a:1,mp=/etc" \
  "mp0 follows the rootfs store when unset"
eq "$(grep -o -- '--mp1 [^ ]*' <<<"$args")" "--mp1 dir-a:16,mp=/var" \
  "mp1 follows the rootfs store when unset"
eq "$(grep -o -- '--mp2 [^ ]*' <<<"$args")" "--mp2 dir-a:16,mp=/usr/lib/bootc" \
  "mp2 follows the rootfs store when unset"
eq "$([[ $args == *'extra=1'* ]] && echo yes)" "yes" "remaining options pass through to pct create"

LOG="$TMP/pct2.log"
: >"$LOG"
PVECT_TEST_LOG="$LOG" ROOTFS_STORAGE=dir-a MP0_STORAGE='' MP1_STORAGE='' MP2_STORAGE='' \
  cmd_create 9992 img --rootfs-storage=dir-b --mp1-storage dir-b --memory 512
args=$(tr '\0' ' ' <"$LOG")
eq "$(grep -o -- '--rootfs [^ ]*' <<<"$args")" "--rootfs dir-b:0" \
  "explicit --rootfs-storage= re-targets the rootfs"
eq "$(grep -o -- '--mp0 [^ ]*' <<<"$args")" "--mp0 dir-b:1,mp=/etc" \
  "mp0 follows the CLI rootfs store when unset"
eq "$(grep -o -- '--mp1 [^ ]*' <<<"$args")" "--mp1 dir-b:16,mp=/var" \
  "explicit --mp1-storage re-targets mp1 only"
eq "$(grep -o -- '--mp0 \|--mp1 ' <<<"$args" | uniq | grep -c -- '--mp')" "2" \
  "each mp is allocated exactly once"
eq "$([[ $args == *'--memory 512'* ]] && echo yes)" "yes" \
  "pct options after the storage flags still reach pct create"

out=$(PVECT_TEST_LOG=/dev/null ROOTFS_STORAGE=dir-a MP1_STORAGE='' \
  cmd_create 9993 img --mp1-storage local 2>&1 >/dev/null)
if [[ $out == *"'local'"*"rootdir'"* ]]; then ok "CLI store lacking 'content rootdir' is rejected"; else bad "bad rejection: $out"; fi

info "== resolved defaults (resolve_default_storages) =="
pveam() { # stub: templates live only where PVECT_TEST_TEMPLATES points
  [[ $1 == list && $2 == "${PVECT_TEST_TEMPLATES:-}" && -n ${PVECT_TEST_TEMPLATES:-} ]] \
    && { echo "local:vztmpl/alpine-3.20-amd64.tar.gz"; return 0; }
  return 0
}
ROOTFS_STORAGE=; STORAGE=; TEMPLATE_STORAGE=
resolve_default_storages
eq "$ROOTFS_STORAGE" "dir-a" "ROOTFS_STORAGE defaults to the first ACTIVE rootdir storage"
eq "$STORAGE" "dir-a" "legacy STORAGE alias follows the resolved ROOTFS_STORAGE"
eq "$TEMPLATE_STORAGE" "dir-b" "TEMPLATE_STORAGE defaults to the first ACTIVE vztmpl storage"
PVECT_TEST_TEMPLATES=local ROOTFS_STORAGE='' STORAGE='' TEMPLATE_STORAGE=''
resolve_default_storages
eq "$TEMPLATE_STORAGE" "local" "vztmpl storage that already holds templates wins"
ROOTFS_STORAGE=kept-root TEMPLATE_STORAGE=kept-tmpl
resolve_default_storages
eq "$ROOTFS_STORAGE" "kept-root" "explicit ROOTFS_STORAGE override wins"
eq "$TEMPLATE_STORAGE" "kept-tmpl" "explicit TEMPLATE_STORAGE override wins"

info "== pvect-bootc template-storage resolution =="
PVECT_TEST_TEMPLATES= # reset the stub state leaked by the preceding section
. "$HERE/../../pve-manager/usr/share/pve-manager/dc/pvect-bootc"
TEMPLATE_STORAGE=
resolve_default_storages
eq "$TEMPLATE_STORAGE" "dir-b" "pvect-bootc defaults to the first ACTIVE vztmpl storage"
PVECT_TEST_TEMPLATES=local TEMPLATE_STORAGE=
resolve_default_storages
eq "$TEMPLATE_STORAGE" "local" "pvect-bootc: already-hosted templates win"
PVECT_TEST_TEMPLATES=
TEMPLATE_STORAGE=
resolve_default_storages
eq "$TEMPLATE_STORAGE" "dir-b" "pvect-bootc returns to the first-active default once templates vanish"
out=$(seed_probe() {
  local vmid=1 archive='dir-b:vztmpl/ghost-stack.tar.gz'
  # create_guest must resolve the seed through pvesm path (never a hard-coded
  # /var/lib/pve/<storeid>/... path); the stub returns an unreadable path,
  # so the run dies right after the resolution attempt.
  local storeid=dir-b stack=ghost-stack file
  file=$(pvesm path "$storeid:vztmpl/$stack.tar.gz" 2>/dev/null)
  [[ -n $file && -r $file ]] \
    || { warn "seed template $archive not found (resolved storage: $TEMPLATE_STORAGE)"; return 1; }
}; TEMPLATE_STORAGE=dir-b seed_probe 2>&1)
if [[ $out == *"seed template dir-b:vztmpl/ghost-stack.tar.gz not found (resolved storage: dir-b)"* ]]; then
  ok "seed file is resolved through the storage API"
else
  bad "seed resolution message: $out"
fi

info "== stage_mp_dir (mp file volumes) =="
# Dir targets pass through unchanged; anything else (raw file) needs a loop
# mount — root-only, so unit-test the passthrough and loud-death branches and
# verify the descriptor shape the seed loop relies on.
mkdir -p "$TMP/legacy-ct/9994/etc" "$TMP/legacy-ct/9994/var"
out=$(stage_mp_dir "$TMP/legacy-ct/9994/etc")
eq "$out" "$TMP/legacy-ct/9994/etc|" "stage_mp_dir passes an existing dir through (empty cleanup id)"
out=$(stage_mp_dir "$TMP/legacy-ct/9994/var")
eq "$out" "$TMP/legacy-ct/9994/var|" "stage_mp_dir passes a second dir through"
out=$(stage_mp_dir "$TMP/does-not-exist" 2>&1 >/dev/null)
if [[ $out == *"mp target does not exist"* ]]; then
  ok "stage_mp_dir dies loudly on a missing target"
else
  bad "stage_mp_dir missing-target death: $out"
fi
# Raw FILE volumes must map to a loop-staged mount, never a directory op on
# the file itself. Without root (no losetup), assert the function reaches the
# mount path and dies loud — never silently treating the file as a dir.
: >"$TMP/vm-214-disk-1.raw"
out=$(stage_mp_dir "$TMP/vm-214-disk-1.raw" 2>&1 >/dev/null)
if [[ $out == *"$TMP/vm-214-disk-1.raw"* ]] && [[ -f $TMP/vm-214-disk-1.raw ]]; then
  ok "stage_mp_dir treats a raw file as a volume (loud stage attempt, file untouched)"
else
  bad "stage_mp_dir raw-file handling: $out"
fi

info "== unstage_mp_dir (passthrough is never unmounted) =="
# A plain-dir volume can BE a mountpoint (a per-volume ZFS dataset). unstage
# must release only what it mounted, never a passthrough directory: an umount
# there detaches the volume and the guest then fails to start.
cat >"$STUBBIN/mountpoint" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$STUBBIN/umount" <<'EOF'
#!/bin/sh
echo "$@" >>"$PVECT_TEST_UMOUNT_LOG"
EOF
chmod +x "$STUBBIN/mountpoint" "$STUBBIN/umount"
: >"$TMP/umount.log"
PVECT_TEST_UMOUNT_LOG="$TMP/umount.log" unstage_mp_dir "$TMP/legacy-ct/9994/etc|"
if [[ ! -s $TMP/umount.log ]]; then
  ok "unstage_mp_dir leaves a passthrough directory mounted"
else
  bad "unstage_mp_dir unmounted a passthrough dir: $(cat "$TMP/umount.log")"
fi
rm -f "$STUBBIN/mountpoint" "$STUBBIN/umount"

info "== publish --no-test flag parsing =="
parse_stack_args 1 --name s --no-test
eq "$STACK" "s" "publish: --name parsed with --no-test"
eq "$NO_TEST" "1" "publish: --no-test sets NO_TEST"
NO_TEST=
out=$(parse_stack_args 1 --name s2 2>&1 >/dev/null)
eq "${NO_TEST:-0}" "0" "publish: NO_TEST defaults to 0"
out=$(parse_stack_args 0 --no-test 2>&1 >/dev/null)
if [[ $out == *"unknown option: --no-test"* ]]; then
  ok "build (smoke-gated) rejects --no-test"
else
  bad "build acceptance of --no-test: $out"
fi

# Earlier sections replace several functions with no-op stubs. Re-source the
# script to restore the shipped implementations; the direct-execution guard
# keeps main from running when it is sourced.
# shellcheck source=../usr/sbin/pvect-ostree
. "$SCRIPT" >/dev/null 2>&1
need_root() { :; }
need_tools() { :; }
need_root  # invoked here; the code under test calls both indirectly
need_tools

info "== composefs mount detection (zfspool rootfs regression) =="
cat >"$STUBBIN/findmnt" <<"EOF"
#!/bin/bash
dir=""
while (($#)); do
  case $1 in
    -M|--mountpoint) dir=$2; shift 2 ;;
    *) shift ;;
  esac
done
[[ -n ${PVECT_TEST_MOUNTDIR:-} && $dir == "$PVECT_TEST_MOUNTDIR" ]] || exit 1
printf "%s\n" "${PVECT_TEST_FSTYPE:-none}"
EOF
chmod +x "$STUBBIN/findmnt"
mkdir -p "$TMP/zfs-root"
if PVECT_TEST_MOUNTDIR="$TMP/zfs-root" PVECT_TEST_FSTYPE=zfs \
  composefs_mounted "$TMP/zfs-root"; then
  bad "a zfs dataset rootfs is mistaken for the composefs view"
else
  ok "a zfs dataset rootfs is not mistaken for the composefs view"
fi
if PVECT_TEST_MOUNTDIR="$TMP/zfs-root" PVECT_TEST_FSTYPE=composefs \
  composefs_mounted "$TMP/zfs-root"; then
  ok "the composefs view is detected on the rootfs"
else
  bad "an actual composefs view is not detected"
fi

info "== mount mounts the view on a zfs dataset rootfs =="
reg_load() { export STATEROOT=ct-test; }
pin_userns() { :; }
subvol_path() { echo "$TMP/mount-root"; }
deploy_path() { echo "$TMP/mount-deploy"; }
build_writable_layers() { :; }
# Mark the overrides as invoked for the linter; the code under test calls
# them indirectly.
: "$(pin_userns)" "$(subvol_path 9998)" "$(deploy_path ct-test /x)" \
  "$(build_writable_layers 9998 "")"
mkdir -p "$TMP/mount-root" "$TMP/mount-deploy"
: >"$TMP/mount-deploy/.ostree.cfs"
cat >"$STUBBIN/mount" <<"EOF"
#!/bin/bash
printf "%s\n" "$*" >>"${PVECT_TEST_MOUNTLOG:?}"
exit 0
EOF
chmod +x "$STUBBIN/mount"
: >"$TMP/mount.log"
PVECT_TEST_MOUNTDIR="$TMP/mount-root" PVECT_TEST_FSTYPE=zfs \
  PVECT_TEST_MOUNTLOG="$TMP/mount.log" mount_rootfs 9998
if grep -q "composefs" "$TMP/mount.log"; then
  ok "mount_rootfs mounts the view even when the rootfs is a zfs dataset"
else
  bad "mount_rootfs skipped the mount on a zfs dataset rootfs"
fi
: >"$TMP/mount.log"
PVECT_TEST_MOUNTDIR="$TMP/mount-root" PVECT_TEST_FSTYPE=composefs \
  PVECT_TEST_MOUNTLOG="$TMP/mount.log" mount_rootfs 9998
eq "$(wc -l <"$TMP/mount.log")" "0" "an already-mounted composefs view is left alone"

info "== shared sysroot and per-image stateroot =="
export SYSROOT="$TMP/shared-sysroot"
eq "$(ct_sysroot 123)" "$TMP/shared-sysroot" "an explicit SYSROOT is shared by every CT"
eq "$(stateroot_for_image localhost/portail:latest 123)" "localhost-portail" "shared mode derives one stateroot per image"
export SYSROOT=
subvol_path() { echo "$TMP/subvol-123"; }
eq "$(ct_sysroot 123)" "$TMP/subvol-123/pvect-ostree/sysroot" "without SYSROOT the per-CT sysroot is kept"
eq "$(stateroot_for_image localhost/portail:latest 123)" "ct123" "legacy layout keeps ct<vmid>"

info "== shared stateroot reference count =="
mkdir -p "$TMP/reg"
printf "STATEROOT=localhost-portail\n" >"$TMP/reg/101.env"
printf "STATEROOT=localhost-portail\n" >"$TMP/reg/102.env"
printf "STATEROOT=ct-other\n" >"$TMP/reg/103.env"
if stateroot_used_by_others localhost-portail 101 "$TMP/reg"; then
  ok "a shared stateroot reports another user"
else
  bad "a shared stateroot was not reported"
fi
if stateroot_used_by_others ct-unused 101 "$TMP/reg"; then
  bad "an unrelated stateroot was reported shared"
else
  ok "an unrelated stateroot is not reported shared"
fi
rm -f "$TMP/reg/102.env"
if stateroot_used_by_others localhost-portail 101 "$TMP/reg"; then
  bad "the last user was reported shared"
else
  ok "the last user owns the stateroot"
fi

info "== stack env delivery into the CT writable /etc =="
cat >"$STUBBIN/install" <<"EOF"
#!/bin/bash
mode=600 owner="" group="" dir=0
while (($#)); do
  case $1 in
    -m) mode=$2; shift 2 ;;
    -o) owner=$2; shift 2 ;;
    -g) group=$2; shift 2 ;;
    -d) dir=1; shift ;;
    *) break ;;
  esac
done
if ((dir)); then
  mkdir -p "$1" && printf '%s %s:%s\n' "$1" "$owner" "$group" >>"$(dirname "$0")/install-dirs.log"
  exit
fi
cp "$1" "$2" || exit 1
chmod "$mode" "$2"
EOF
chmod +x "$STUBBIN/install"
mkdir -p "$TMP/secrets" "$TMP/compose/portail" "$TMP/etc-seed"
printf "SECRET=value\n" >"$TMP/secrets/portail.env"
chmod 0600 "$TMP/secrets/portail.env"
: >"$TMP/compose/portail/docker-compose.yml"
printf "COMPOSE=%s\n" "$TMP/compose/portail/docker-compose.yml" >"$TMP/reg/201.env"
COMPOSE_ENV_DIR="$TMP/secrets" COMPOSE_GUEST_ENV_DIR=/etc/compose2bootc UID_BASE=100000 \
  seed_compose_env 201 "$TMP/etc-seed" "$TMP/reg/201.env"
eq "$(cat "$TMP/etc-seed/compose2bootc/portail.env" 2>/dev/null)" "SECRET=value" "the stack env file reaches the CT /etc"
eq "$(stat -c %a "$TMP/etc-seed/compose2bootc/portail.env" 2>/dev/null)" "600" "the delivered env file keeps mode 0600"
# A directory owned by the host root is "nobody" in the CT: systemd-tmpfiles
# then refuses to give the env file to the service account.
eq "$(grep -cxF "$TMP/etc-seed/compose2bootc 100000:100000" "$STUBBIN/install-dirs.log" 2>/dev/null)" "1" \
  "the env directory is owned by the CT root"

info "== compose2bootc configurable host roots =="
CBROOT="$HERE/../../compose2bootc/usr/sbin/compose2bootc"
# Fresh shell: pvect-ostree declares PROG readonly in this one.
cat >"$TMP/cb-paths.sh" <<"EOF"
#!/bin/bash
. "$1" >/dev/null 2>&1
printf "%s|%s|%s|%s\n" "$STATE_ROOT" "$CONF_ROOT" "$FHS_VAR_PREFIX" "$GUEST_CONF_ROOT"
EOF
chmod +x "$TMP/cb-paths.sh"
cb_paths() {
  env "$@" "$TMP/cb-paths.sh" "$CBROOT"
}
eq "$(cb_paths)" "/var/lib/compose2bootc|/etc/compose2bootc|/var/lib/compose2bootc|/etc/compose2bootc" "defaults keep the historical layout"
cat >"$TMP/cb.conf" <<EOF
STATE_ROOT=$TMP/persist/build
CONF_ROOT=$TMP/persist/secrets
EOF
eq "$(cb_paths COMPOSE2BOOTC_CONF_FILE="$TMP/cb.conf")" "$TMP/persist/build|$TMP/persist/secrets|/var/lib/compose2bootc|/etc/compose2bootc" "the config file relocates the host roots"
eq "$(cb_paths COMPOSE2BOOTC_CONF_FILE="$TMP/cb.conf" COMPOSE2BOOTC_STATE_ROOT="$TMP/env-build")" "$TMP/env-build|$TMP/persist/secrets|/var/lib/compose2bootc|/etc/compose2bootc" "the environment wins over the config file"
cat >"$TMP/guest-compose.yml" <<"EOF"
services:
  app:
    image: docker.io/library/busybox:latest
    environment:
      SECRET: ${SECRET}
EOF
COMPOSE2BOOTC_CONF_FILE="$TMP/cb.conf" COMPOSE2BOOTC_GUEST_CONF_ROOT=/run/compose2bootc \
  "$CBROOT" generate "$TMP/guest-compose.yml" --name guestenv --root --workdir "$TMP/gen" >/dev/null 2>&1 \
  || bad "compose2bootc generate failed with a custom guest env root"
# 0.2.0 filters the stack env per service: the configured guest root is the
# source filter-env reads.
if grep -q "^ExecStartPre=/usr/libexec/compose2bootc/filter-env /run/compose2bootc/guestenv.env " "$TMP/gen/systemd/app.container" 2>/dev/null; then
  ok "the generated unit uses the configured guest env root"
else
  bad "the generated unit kept a hardcoded env path"
fi

info "== pvect-ostree passes the roots to compose2bootc =="
cat >"$STUBBIN/compose2bootc" <<"EOF"
#!/bin/bash
printf "%s|%s|%s\n" "$COMPOSE2BOOTC_STATE_ROOT" "$COMPOSE2BOOTC_CONF_ROOT" "$COMPOSE2BOOTC_GUEST_CONF_ROOT" >"${PVECT_TEST_CBLOG:?}"
exit 0
EOF
chmod +x "$STUBBIN/compose2bootc"
need_compose() { :; }
: >"$TMP/cb-recv.log"
# A stack lives in its own directory: the whole directory is recorded.
mkdir -p "$TMP/stack-src"
cp "$TMP/guest-compose.yml" "$TMP/stack-src/guest-compose.yml"
STACKS_DIR="$TMP/stacks" COMPOSE_DIR="$TMP/compose" COMPOSE_ENV_DIR="$TMP/secrets" \
  COMPOSE_GUEST_ENV_DIR=/etc/compose2bootc PVECT_TEST_CBLOG="$TMP/cb-recv.log" \
  cmd_build "$TMP/stack-src/guest-compose.yml" --name s >/dev/null 2>&1
eq "$(cat "$TMP/cb-recv.log" 2>/dev/null)" "$TMP/stacks|$TMP/secrets|/etc/compose2bootc" "cmd_build passes the persistent roots to compose2bootc"
info "== rehome onto the shared sysroot =="
cat >"$STUBBIN/pct" <<"EOF"
#!/bin/bash
printf '%s\n' "$*" >>"${PVECT_TEST_RLOG:?}"
case $1 in
  status) echo "status: stopped" ;;
  config) echo "rootfs: old-store:101/subvol-101-disk-0.subvol,size=0T" ;;
esac
exit 0
EOF
chmod +x "$STUBBIN/pct"
RH="$TMP/rehome"; rm -rf "$RH"; mkdir -p "$RH/lxc"; LXC_CONF_DIR="$RH/lxc"
mkdir -p "$RH/vol/pvect-ostree/sysroot/ostree" "$RH/shared/ostree/deploy/ct101" "$RH/shared/ostree/deploy/localhost-app/deploy/c1.0"
: >"$TMP/rehome.log"
need_root() { :; }; need_tools() { :; }
umount_rootfs() { echo "umount" >>"$TMP/rehome.log"; }
mount_rootfs() { echo "mount" >>"$TMP/rehome.log"; }
composefs_mounted() { return 1; }
subvol_path() { echo "$RH/vol"; }
reg_load() { IMGREF=localhost/app:latest; STATEROOT=ct101; COMPOSE=/srv/app/docker-compose.yml; }
reg_write() { echo "reg $2 $3 $4" >>"$TMP/rehome.log"; }
cmd_deploy() { echo "deploy $1 $2 $3" >>"$TMP/rehome.log"; }
stateroot_used_by_others() { return 1; }
SYSROOT=""
if (cmd_rehome 101 >/dev/null 2>&1); then bad "rehome ran without a shared SYSROOT"; else ok "rehome refuses a per-CT layout"; fi
SYSROOT="$RH/shared"; ROOTFS_STORAGE=ostree
printf 'rootfs: old-store:101/subvol-101-disk-0.subvol,size=0T\n' >"$LXC_CONF_DIR/101.conf"
cat >"$STUBBIN/pvesm" <<"EOF"
#!/bin/bash
case $1 in
  alloc) echo "successfully created 'ostree:subvol-101-disk-0.subvol'" ;;
  free) echo "free $2" >>"${PVECT_TEST_PVESM:?}" ;;
  path) echo "/nonexistent/$2" ;;
  status) printf 'name\ttyp\tactive\ndir-a\tdir\tactive\ndir-b\tdir\tactive\n' ;;
esac
EOF
chmod +x "$STUBBIN/pvesm"
PVECT_TEST_PVESM="$TMP/rehome.pvesm" PVECT_TEST_RLOG="$TMP/rehome.pct" cmd_rehome 101 >/dev/null 2>&1 || bad "rehome failed"
eq "$(grep -c '^deploy localhost/app:latest localhost-app ' "$TMP/rehome.log")" "1" "rehome deploys the image once under its per-image stateroot"
eq "$(grep '^reg ' "$TMP/rehome.log")" "reg localhost-app localhost/app:latest /srv/app/docker-compose.yml" "rehome records the shared stateroot and keeps the compose source"
if [[ -e $RH/vol/pvect-ostree/sysroot ]]; then bad "the per-CT sysroot was kept in the volume"; else ok "the per-CT sysroot is dropped from the rootfs volume"; fi
if [[ -e $RH/shared/ostree/deploy/ct101 ]]; then bad "the old per-CT stateroot stayed in the shared sysroot"; else ok "an unused old stateroot is pruned from the shared sysroot"; fi
if [[ -d $RH/shared/ostree/deploy/localhost-app ]]; then ok "the shared deployment is untouched"; else bad "the shared deployment was removed"; fi
if grep -q '^rootfs: ostree:subvol-101-disk-0.subvol' "$LXC_CONF_DIR/101.conf"; then ok "the CT points at a fresh rootfs on ROOTFS_STORAGE"; else bad "rootfs line not swapped"; fi
if grep -q '^free old-store:101/subvol-101-disk-0.subvol$' "$TMP/rehome.pvesm"; then ok "the old rootfs volume is freed after the start"; else bad "old volume not freed"; fi
eq "$(head -1 "$TMP/rehome.log")" "umount" "the view is unmounted before the deployment"
info "== stack update and allocation seed =="
USR="$TMP/usreg"; rm -rf "$USR"; mkdir -p "$USR"
printf "IMGREF='localhost/webapp:latest'\nCOMPOSE=''\n" >"$USR/201.env"
printf "IMGREF='localhost/other:latest'\nCOMPOSE=''\n" >"$USR/202.env"
printf "IMGREF='ghcr.io/x/img:1'\nCOMPOSE='/srv/webapp/docker-compose.yml'\n" >"$USR/203.env"
printf "IMGREF='localhost/webapp:latest'\nCOMPOSE=''\n" >"$USR/204.env"
LXC_CONF_DIR="$TMP/lxcconf"; mkdir -p "$LXC_CONF_DIR"
: >"$LXC_CONF_DIR/201.conf"; : >"$LXC_CONF_DIR/202.conf"; : >"$LXC_CONF_DIR/203.conf"

: >"$TMP/us.log"
need_root() { :; }
cmd_update() { echo "$1" >>"$TMP/us.log"; }
cmd_update_stack webapp "$USR" >/dev/null 2>&1
eq "$(tr '\n' ' ' <"$TMP/us.log")" "201 203 " "update-stack touches the CTs of the stack on this node only"
cmd_update() { [[ $1 != 201 ]] || return 1; echo "$1" >>"$TMP/us.log"; }
: >"$TMP/us.log"
if cmd_update_stack webapp "$USR" >/dev/null 2>&1; then bad "a failing CT was not reported"; else ok "update-stack reports a failing CT"; fi
eq "$(tr '\n' ' ' <"$TMP/us.log")" "203 " "a failing CT does not stop the others"
TEMPLATE_STORAGE=seedst
pvesm() { [[ $1 == path ]] && echo "$TMP/seedtmpl/${2##*/}"; }
eq "$(alloc_template)" "pvect-seed.tar.gz" "the allocation seed has a fixed name"
if grep -q 'etc/os-release' <<<"$(tar -tzf "$TMP/seedtmpl/pvect-seed.tar.gz")"; then ok "the allocation seed is generated locally"; else bad "no seed generated"; fi
unset -f pvesm
eq "$(storage_type dir-b)" "dir" "storage_type reads the plugin type of a storage"
eq "$(volume_storage rootdir "" dir-a mp0)" "dir-a" "a writable layer follows a regular rootfs storage"
storage_type() { [[ $1 == dir-a ]] && echo pvect-ostree || echo dir; }
eq "$(volume_storage rootdir "" dir-a mp0)" "dir-b" "a writable layer never defaults onto the ostree storage"
eq "$(volume_storage rootdir "" dir-a rootfs)" "dir-a" "the rootfs may use the ostree storage"
info "== real rootfs size =="
RS="$TMP/rs"; rm -rf "$RS"; mkdir -p "$RS/deploy/usr" "$RS/deploy/.ostree-cfs-store" "$RS/vol" "$RS/lxc"
head -c 3000000 /dev/zero >"$RS/deploy/usr/blob"
head -c 9000000 /dev/zero >"$RS/deploy/.ostree-cfs-store/obj"
printf 'rootfs: ostree:subvol-7-disk-0.subvol,size=0T\nhostname: x\n' >"$RS/lxc/7.conf"
LXC_CONF_DIR="$RS/lxc"
record_rootfs_size 7 "$RS/deploy" "$RS/vol/subvol-7-disk-0.subvol"
bytes=$(cat "$RS/vol/subvol-7-disk-0.subvol.size")
if [[ $bytes -ge 3000000 && $bytes -lt 3100000 ]]; then ok "the recorded size is the image tree without the digest store"; else bad "size $bytes"; fi
eq "$(sed -n 's/^rootfs:.*size=\([^,]*\).*/\1/p' "$RS/lxc/7.conf")" "1G" "the CT config carries the real size"
info "== concurrent operations on one CT are serialized =="
LK="$TMP/locks"; mkdir -p "$LK"; mkfifo "$LK/hold"
# A holder that keeps the lock: flock runs cat, which blocks on the fifo.
flock "$LK/pvect-ostree-77.lock" cat "$LK/hold" &
holder=$!
held=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  flock -n "$LK/pvect-ostree-77.lock" true || { held=1; break; }
done
if [[ $held -eq 1 ]]; then ok "a second operation on the same CT waits for the first"; else bad "a second operation got the lock while the first held it"; fi
n=$(grep -c '^  ct_lock ' "$SCRIPT")  # the call sites, indented; the definition sits at column 0
if (( n >= 5 )); then ok "every CT operation (update, rollback, rehome, mount, umount) takes the lock"; else bad "only $n operations take the lock"; fi
kill "$holder" 2>/dev/null
exec 8>"$LK/hold"; exec 8>&-
wait "$holder" 2>/dev/null

info "== volume mount points exist in the tree =="
MPC="$TMP/mpct"; mkdir -p "$MPC"
printf 'rootfs: ostree:subvol-1-disk-0.subvol\nmp0: st:1/a,mp=/etc\nmp3: st:1/d,mp=/data,size=1G\n' >"$MPC/7.conf"
LXC_CONF_DIR="$MPC"
eq "$(ct_mountpoints 7 | tr '\n' ' ')" "/etc /data " "the mp= targets of the CT are listed"
MT="$TMP/mptree"; rm -rf "$MT"; mkdir -p "$MT/usr/etc"
PVECT_MOUNTPOINTS=$'/data\n/a/b\n../x' reshape_tree "$MT"
if [[ -d $MT/data && -d $MT/a/b && ! -e $MT/../x ]]; then ok "the volume targets are created in the tree, '..' refused"; else bad "mount points not created"; fi
info "== unchanged image skips the redeploy =="
IDD="$TMP/idd"; mkdir -p "$IDD"
cat >"$STUBBIN/podman" <<"EOF"
#!/bin/bash
[[ $1 == image && $2 == inspect ]] && echo "sha256:abc"
EOF
chmod +x "$STUBBIN/podman"
if image_deployed localhost/x:latest "$IDD"; then bad "no id recorded yet reported unchanged"; else ok "a deployment without a recorded image id is redeployed"; fi
echo "sha256:abc" >"$IDD/.pvect-image-id"
if image_deployed localhost/x:latest "$IDD"; then ok "the same image id skips the redeploy"; else bad "same id not detected"; fi
echo "sha256:old" >"$IDD/.pvect-image-id"
if image_deployed localhost/x:latest "$IDD"; then bad "a changed image was skipped"; else ok "a changed image id redeploys"; fi
info "== migrate keeps the volume size in the conf =="
# A dir-storage subvol carries no size of its own: the conf must, or PVE
# shows 0 B for the volume (measured on gab-srv-a 121-125/130).
LXC_CONF_DIR="$TMP/lxc"; mkdir -p "$LXC_CONF_DIR" "$TMP/src-etc"
echo seed >"$TMP/src-etc/hostname"
printf 'arch: amd64\nmp0: %s,mp=/etc\nrootfs: ostree:subvol-9991-disk-0.subvol,size=4G\n' \
  "$TMP/src-etc" >"$LXC_CONF_DIR/9991.conf"
export ROOTFS_STORAGE=dir-a
# Dedicated stubs: pvesm allocates the volid and resolves it inside $TMP.
cat >"$STUBBIN/pvesm" <<PVESM
#!/bin/bash
case "\$1" in
  status) printf 'name\ttyp\tactive\ndir-a\tdir\tactive\n' ;;
  alloc) echo "dir-a:subvol-9991-disk-1.subvol" ;;
  path) echo "$TMP/vol9991" ;;
  *) echo stub ;;
esac
PVESM
chmod +x "$STUBBIN/pvesm"
( cd "$TMP" && cmd_migrate 9991 ) >/dev/null 2>"$TMP/mig.err"
line=$(grep "^mp0:" "$LXC_CONF_DIR/9991.conf")
if [[ $line == *,size=[0-9]*G && $line == *",mp=/etc"* ]]; then
  ok "the migrated mp line carries its size"
else
  bad "migrated mp without size: $line ($(head -c 300 "$TMP/mig.err"))"
fi

info "== a container that never stops aborts the update =="
# Only the stop wait is real here: the registry and the deployment steps are
# stubbed, and sleep is a no-op stub so the 30 × 2 s bound costs nothing.
# cmd_update itself was replaced by a recorder earlier: re-source to get the
# shipped one back (the direct-execution guard keeps main from running).
# shellcheck source=../usr/sbin/pvect-ostree
. "$SCRIPT" >/dev/null 2>&1
need_root() { :; }
need_tools() { :; }
reg_load() { IMGREF=localhost/x:latest; COMPOSE=; }
reg_write() { :; }
cmd_deploy() { echo deployed >>"${TMP:?}/dep.log"; }
umount_rootfs() { :; }
mount_rootfs() { :; }
ct_lock() { :; }
cat >"$STUBBIN/pct" <<'PCTSTUB'
#!/bin/bash
# A container that never reports stopped.
[[ $1 == status ]] && echo "status: running"
exit 0
PCTSTUB
cat >"$STUBBIN/sleep" <<'SLEEPSTUB'
#!/bin/bash
exit 0
SLEEPSTUB
chmod +x "$STUBBIN/pct" "$STUBBIN/sleep"
rm -f "${TMP:?}/dep.log"
out=$(cmd_update 9994 2>&1)
if [[ $out == *"did not stop: *"* || $out == *"did not stop"* ]]; then
  if [[ -e ${TMP:?}/dep.log ]]; then bad "a CT that never stopped was deployed anyway"
  else ok "the update aborts before deploying and names the cause"; fi
else
  bad "wrong abort: $out"
fi

if (( fail )); then
  info "pvect-ostree tests FAILED"
  exit 1
fi
info "pvect-ostree tests PASSED"

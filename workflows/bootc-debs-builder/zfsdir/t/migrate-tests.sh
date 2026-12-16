#!/bin/bash
# Sandbox tests for zfsdir-migrate: real rsync on a temp tree, an emulated
# zfs CLI (no dataset is ever created), nothing touches a host.
set -u
HERE=$(cd "$(dirname "$0")" && pwd) || exit 1
MIG=$HERE/../usr/sbin/zfsdir-migrate
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT

fail=0
eq() { # want got label
  if [ "$1" = "$2" ]; then echo "ok - $3"; else echo "FAIL - $3 (want '$1', got '$2')" >&2; fail=1; fi
}
check() { # label cmd... ; runs, reports
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok - $label"; else echo "FAIL - $label" >&2; fail=1; fi
}
rc_is() { # want cmd... ; runs, compares the exit status
  local want=$1; shift
  "$@" >"$TMP/out" 2>&1
  local got=$?
  eq "$want" "$got" "$* (exit)"
}

PATH_ROOT=$TMP/pool
ROOT_DS=DATA/vm-disks
VOL=121/subvol-121-disk-1.subvol
mkdir -p "$PATH_ROOT/images/121/subvol-121-disk-1.subvol/usr/share"
printf 'hello\n' >"$PATH_ROOT/images/121/subvol-121-disk-1.subvol/usr/share/a.txt"
printf 'world\n' >"$PATH_ROOT/images/121/subvol-121-disk-1.subvol/b.txt"

printf 'zfsdir: DATA\n\tpath %s\n\tzfsroot %s\n\tcontent rootdir,images\n' "$PATH_ROOT" "$ROOT_DS" >"$TMP/storage.cfg"

cat >"$TMP/bin-zfs" <<'EOF'
#!/bin/bash
echo "zfs $*" >>"${ZFSDIR_TEST_LOG:?}"
op=$1
case $op in
  list) [ -f "$ZFSDIR_TEST_STATE" ] || exit 1; echo "$2"; exit 0 ;;
  get)  prop=$5
        if [ "$prop" = type ]; then
          [ -f "$ZFSDIR_TEST_STATE" ] && { echo filesystem; exit 0; }
          exit 1
        fi
        if [ "$prop" = refquota ]; then sed -n "s/^refquota //p" "$ZFSDIR_TEST_STATE"; exit 0; fi
        exit 1 ;;
  create) ds=${!#}
         mkdir -p "$ZFSDIR_TEST_BASE/images/${ds#*/images/}" || exit 1
         echo "type filesystem" >"$ZFSDIR_TEST_STATE"
         exit 0 ;;
  set)   kv=$2; echo "${kv%%=*} ${kv#*=}" >>"$ZFSDIR_TEST_STATE"; exit 0 ;;
esac
exit 1
EOF
chmod +x "$TMP/bin-zfs"
export ZFSDIR_ZFS=$TMP/bin-zfs ZFSDIR_TEST_BASE=$PATH_ROOT
export ZFSDIR_TEST_LOG=$TMP/zfs.log ZFSDIR_TEST_STATE=$TMP/zfs.state

echo "== refusal paths =="
rc_is 2 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG"
rc_is 2 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG" migrate DATA
rc_is 1 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG" migrate DATA 121/vm-121-disk-0.raw
check "a raw volume is refused" grep -q "not a dir container volume" "$TMP/out"

printf 'dir: DATA\n\tpath %s\n' "$PATH_ROOT" >"$TMP/dir.cfg"
rc_is 1 env PVECT_STORAGE_CFG="$TMP"/dir.cfg "$MIG" migrate DATA "$VOL"
check "a dir stanza is refused" grep -q "no zfsdir storage" "$TMP/out"

rc_is 1 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG" migrate DATA 999/subvol-999-disk-1.subvol
check "a missing volume is refused" grep -q "does not exist" "$TMP/out"

echo "== check =="
: >"$ZFSDIR_TEST_LOG"
rc_is 0 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG" check DATA "$VOL"
check "check reports readiness" grep -q "ready to migrate" "$TMP/out"
check "check changes nothing" test -d "$PATH_ROOT/images/$VOL"

echo "== migrate --quota =="
rc_is 0 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG" migrate DATA "$VOL" --quota 512M
sed "s/^/    /" "$TMP/out" >&2
eq "2" "$(find "$PATH_ROOT/images/$VOL" -type f | wc -l)" "the files are in the dataset mountpoint"
eq "hello" "$(cat "$PATH_ROOT/images/$VOL/usr/share/a.txt")" "content preserved"
check "the source tree is kept" test -d "$PATH_ROOT/images/$VOL.zfsdir-source"
check "zfs create issued at the volume path" grep -q "zfs create DATA/vm-disks/images/$VOL" "$ZFSDIR_TEST_LOG"
check "refquota set" grep -q "zfs set refquota=512M" "$ZFSDIR_TEST_LOG"

echo "== second run is refused (dataset exists) =="
rc_is 1 env PVECT_STORAGE_CFG="$TMP"/storage.cfg "$MIG" migrate DATA "$VOL"
check "a migrated volume is refused" grep -q "already" "$TMP/out"

if [ "$fail" -eq 0 ]; then
  echo "ALL zfsdir-migrate tests PASSED"
else
  echo "zfsdir-migrate tests FAILED" >&2
  exit 1
fi

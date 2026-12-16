#!/bin/bash
# Sandboxed spec tests for the zfsdir plugin. Nothing touches a real
# dataset: the zfs CLI is emulated by the shared PVE::Tools stub that the
# qcowbind tree already carries (t/lib there), so the two plugins share one
# emulator instead of drifting copies.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE/.." || exit 1
LIB="../qcowbind/t/lib"

fail=0

if perl -I "$LIB" -I usr/share/perl5 t/zfsdir-plugin.t; then
    echo "perl: plugin spec tests PASSED"
else
    echo "perl: plugin spec tests FAILED" >&2
    fail=1
fi

if perl -I "$LIB" -I usr/share/perl5 -MPVE::Storage::Custom::ZfsDirPlugin -e 'print ""' 2>/dev/null; then
    echo "perl: plugin compiles"
else
    echo "perl: plugin compile FAILED" >&2
    fail=1
fi

if bash t/migrate-tests.sh 2>&1 | tail -1 | grep -q "ALL zfsdir-migrate tests PASSED"; then
    echo "bash: migrate helper spec tests PASSED"
else
    echo "bash: migrate helper spec tests FAILED" >&2
    fail=1
fi

if bash -n usr/sbin/zfsdir-migrate; then
    echo "bash: migrate helper compiles"
else
    echo "bash: migrate helper compile FAILED" >&2
    fail=1
fi

exit $fail

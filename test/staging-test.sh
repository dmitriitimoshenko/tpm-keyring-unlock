#!/bin/bash
# Exercise only the packager targets. Never run the staged programs or edit PAM.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/source"
cp -R Makefile bin led pam selinux install.sh uninstall.sh "$scratch/source/"
cd "$scratch/source"
make -s clean
make -s build PREFIX=/usr/local
stage="$scratch/stage"
args=(PREFIX=/usr PAMDIR=/usr/lib/security LIBEXECDIR=/usr/lib/tpm-keyring-unlock)
lib="$stage/usr/lib/tpm-keyring-unlock"
module="$stage/usr/lib/security/pam_tpm_keyring_authtok.so"
failed=0
check() {
    local label=$1
    shift
    if "$@"; then
        echo "ok   - $label"
    else
        echo "FAIL - $label" >&2
        failed=1
    fi
}
make -s "${args[@]}" DESTDIR="$stage" install
check 'packaged module uses the selected helper' grep -aFq /usr/lib/tpm-keyring-unlock/tpm-keyring-unseal "$module"
check 'helper mode is 0700' test "$(stat -c %a "$lib/tpm-keyring-unseal")" = 700
check 'unchanged path reuses the built module' make -s "${args[@]}" CC=false DESTDIR="$stage" install
check 'staged wrappers parse' sh -n "$stage/usr/bin/tpm-keyring-unlock-configure"
printf 'local data\n' > "$lib/extra.conf"
make -s "${args[@]}" DESTDIR="$stage" uninstall
check 'uninstall keeps local additions' grep -qx 'local data' "$lib/extra.conf"
check 'all packaged files removed' test "$(find "$stage" -type f ! -name extra.conf -print -quit)" = ""
check 'uninstall is idempotent' make -s "${args[@]}" DESTDIR="$stage" uninstall
stage="$scratch/stage with spaces"
check 'staging directory with spaces' make -s "${args[@]}" DESTDIR="$stage" install
check 'custom layout was staged' test -f "$stage/usr/lib/tpm-keyring-unlock/tpm-keyring-unseal"
if [[ -f "$stage/usr/lib/tpm-keyring-unlock/tpm-keyring-unseal" ]]; then
    make -s "${args[@]}" DESTDIR="$stage" uninstall
    check 'empty private directory removed' test ! -e "$stage/usr/lib/tpm-keyring-unlock"
fi
stage="$scratch/overrides"
override=(HELPER_PATH=/usr/lib/private/tpm-keyring-unseal)
check 'separate helper location' make -s "${args[@]}" "${override[@]}" DESTDIR="$stage" install
check 'custom helper was staged' test -f "$stage/usr/lib/private/tpm-keyring-unseal"
if [[ -f "$stage/usr/lib/private/tpm-keyring-unseal" ]]; then
    make -s "${args[@]}" "${override[@]}" DESTDIR="$stage" uninstall
    check 'custom helper removed' test ! -e "$stage/usr/lib/private/tpm-keyring-unseal"
fi
stage="$scratch/wrappers"
libexec="/usr/lib/private helpers"
make -s "${args[@]}" LIBEXECDIR="$libexec" DESTDIR="$stage" install
check 'generated wrappers keep each path in one argument' python3 - "$stage" "$libexec" <<'PYTHON'
from pathlib import Path
import shlex, sys
folder = Path(sys.argv[1]) / "usr/bin"
libexec = sys.argv[2]
for cmd in ("configure", "deconfigure", "seal"):
    name = "tpm-keyring-seal" if cmd == "seal" else "tpm-keyring-unlock-" + cmd
    actual = shlex.split((folder / name).read_text().splitlines()[1])
    expected = ["exec"]
    if cmd != "seal":
        expected.extend(["env", "TPM_KEYRING_HELPER=" + libexec + "/tpm-keyring-unseal"])
    expected.append(libexec + "/" + cmd + ".sh")
    if cmd != "seal":
        expected.append("--no-build")
    expected.append("$@")
    if actual != expected:
        sys.exit(f"{cmd} arguments: {actual!r}")
PYTHON
exit "$failed"

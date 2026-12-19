#!/usr/bin/env bash
# VM test for Fedora 45 (GitHub issue #31): Fedora's cloud image, SELinux
# enforcing, a swtpm TPM 2.0 behind OVMF with Secure Boot on - the harness of
# run-selinux-test.sh, with what changed in Fedora 45:
#
# - gdm (51.2) ships every PAM file in /usr/lib/pam.d and none in /etc/pam.d;
# - oo7 keeps the user's secrets instead of gnome-keyring: pam_oo7 and
#   oo7-daemon, no gnome-keyring at all.
#
# What it covers:
#
# - release 1.7.1, the version the issue was filed against, run on such a
#   machine: it edits nothing in /etc/pam.d or /usr/lib/pam.d, loads no
#   SELinux module, and says the gdm stacks are in /usr/lib/pam.d;
# - install.sh offers /etc/pam.d/gdm-fingerprint as a copy of the vendor file,
#   with pam_oo7's lines, and writes exactly the checked-in expected file,
#   labelled as /etc/pam.d's files are;
# - gdm-fingerprint run as xdm_t, auth and session: the helper unseals,
#   pam_oo7 takes the token, and the user's oo7-daemon unlocks the login
#   keyring with it - the whole way, from the TPM to an unlocked collection;
# - a second install.sh run finds the copy wired and asks nothing about it;
# - a gdm update to the vendor file is noticed and said, not overwritten;
# - uninstall.sh deletes a copy that is still the vendor file plus the lines,
#   and keeps one that is not, taking out only the lines.
#
# The finger is pam_flow_stub standing in for pam_fprintd, which needs a
# reader. A cloud image has no gdm, so gdm's PAM files come from the fixture
# tree (test/fixtures/pam.d/fedora45/usr-lib, from gdm-51.2-1.fc45). Everything
# else on the path is real: libpam, authselect's fingerprint-auth, our module,
# the helper, tpm2-tools, pam_oo7 and oo7-daemon.
#
# Opt-in (`make test-vm-fedora45`), like the other VM tests: KVM, swtpm, OVMF
# and a ~600 MB image fetched once and cached. Not in CI.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK=""
PIDS=()
FAIL=0

# Same reasons as in run-vm-test.sh: qemu daemonizes away from this shell, so
# `wait` proves nothing, and only polling the PID does.
stop_pid() {
  local pid="$1"
  [ -n "$pid" ] || return 0
  kill "$pid" >/dev/null 2>&1 || return 0
  for _ in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  kill -9 "$pid" >/dev/null 2>&1 || true
}

cleanup() {
  local pid
  for pid in "${PIDS[@]:-}"; do
    [ -n "$pid" ] && stop_pid "$pid"
  done
  [ -n "$WORK" ] && rm -rf "$WORK"
}
trap cleanup EXIT

check() {
  local desc="$1" got="$2" want="$3" errfile="${4:-}"
  if [ "$got" = "$want" ]; then
    echo "ok   - $desc"
  else
    echo "FAIL - $desc (got: $got, want: $want)"
    if [ -n "$errfile" ] && [ -s "$errfile" ]; then
      echo "  -- $errfile: --"
      sed 's/^/  | /' "$errfile"
    fi
    FAIL=1
  fi
}

# --- preflight: a clean SKIPPED (exit 0) when the host cannot run it --------
MISSING=()
for bin in qemu-system-x86_64 qemu-img swtpm ssh ssh-keygen scp curl python3 sha256sum git; do
  command -v "$bin" >/dev/null 2>&1 || MISSING+=("$bin")
done
if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "Missing tools, skipping the Fedora 45 VM test: ${MISSING[*]}" >&2
  exit 0
fi
if [ ! -e /dev/kvm ] || [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "No usable /dev/kvm - skipping the Fedora 45 VM test." >&2
  exit 0
fi
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
OVMF_VARS_ON=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
for f in "$OVMF_CODE" "$OVMF_VARS_ON"; do
  if [ ! -f "$f" ]; then
    echo "Missing OVMF firmware file: $f - skipping. (sudo apt install ovmf)" >&2
    exit 0
  fi
done
# The release the issue was filed against, from this checkout's own tags.
OLD_RELEASE="${OLD_RELEASE:-v1.7.1}"
if ! git -C "$REPO_DIR" rev-parse -q --verify "refs/tags/$OLD_RELEASE" >/dev/null; then
  echo "No $OLD_RELEASE tag in this checkout (git fetch --tags) - skipping." >&2
  exit 0
fi

# mktemp's short /tmp path on purpose: the swtpm socket lives in here, and a
# UNIX socket path must stay under 108 bytes.
WORK=$(mktemp -d)

# --- the base image: fetched once, checked against Fedora's published
# CHECKSUM file on every run ---------------------------------------------------
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tpm-keyring-unlock-vm-test"
FEDORA_RELEASE=45
FEDORA_COMPOSE="${FEDORA_COMPOSE:-1.4}"
IMG_NAME="Fedora-Cloud-Base-Generic-$FEDORA_RELEASE-$FEDORA_COMPOSE.x86_64.qcow2"
IMG_BASE_URL="https://dl.fedoraproject.org/pub/fedora/linux/releases/$FEDORA_RELEASE/Cloud/x86_64/images"
SUMS_NAME="Fedora-Cloud-$FEDORA_RELEASE-$FEDORA_COMPOSE-x86_64-CHECKSUM"
BASE_IMG="$CACHE_DIR/$IMG_NAME"

mkdir -p "$CACHE_DIR"
echo "-- checking the cached Fedora image against the published checksum --"
EXPECTED_SHA="$(curl -fsSL --max-time 30 "$IMG_BASE_URL/$SUMS_NAME" \
  | sed -n "s/^SHA256 ($IMG_NAME) = \([0-9a-f]\{64\}\)$/\1/p")"
if [ -z "$EXPECTED_SHA" ]; then
  echo "Couldn't fetch/parse $SUMS_NAME - skipping (no network?)." >&2
  exit 0
fi
if [ ! -f "$BASE_IMG" ] || ! echo "$EXPECTED_SHA  $BASE_IMG" | sha256sum -c - >/dev/null 2>&1; then
  echo "-- downloading $IMG_NAME (~600 MB, cached at $CACHE_DIR after this) --"
  curl -fL --max-time 1200 -o "$BASE_IMG.tmp" "$IMG_BASE_URL/$IMG_NAME"
  if ! echo "$EXPECTED_SHA  $BASE_IMG.tmp" | sha256sum -c - >/dev/null 2>&1; then
    echo "Downloaded image failed checksum verification - aborting." >&2
    rm -f "$BASE_IMG.tmp"
    exit 1
  fi
  mv "$BASE_IMG.tmp" "$BASE_IMG"
else
  echo "ok   - cached image matches the published checksum"
fi

pick_free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'
}

ssh-keygen -t ed25519 -N "" -f "$WORK/id_test" -q
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes
  -o ConnectTimeout=5 -o LogLevel=ERROR)
SSHPORT=$(pick_free_port)
HTTPPORT=$(pick_free_port)
vm_ssh() { ssh "${SSH_OPTS[@]}" -i "$WORK/id_test" -p "$SSHPORT" fedora@127.0.0.1 "$@"; }
vm_scp() { scp -q "${SSH_OPTS[@]}" -i "$WORK/id_test" -P "$SSHPORT" "$@"; }
VM_TTY_TIMEOUT="${VM_TTY_TIMEOUT:-420}"
# Answers each prompt only once it has appeared - see test/vm/pty-drive.py.
vm_drive() {
  local logfile="$1" cmd="$2"
  shift 2
  local expects=() e
  for e in "$@"; do expects+=(--expect "$e"); done
  python3 "$REPO_DIR/test/vm/pty-drive.py" \
    --timeout "$VM_TTY_TIMEOUT" --log "$logfile" "${expects[@]}" \
    -- ssh "${SSH_OPTS[@]}" -tt -i "$WORK/id_test" -p "$SSHPORT" fedora@127.0.0.1 "$cmd"
}

# --- boot -------------------------------------------------------------------
mkdir -p "$WORK/seed" "$WORK/tpmstate"
cat >"$WORK/seed/meta-data" <<EOF
instance-id: tpm-keyring-unlock-fedora45-test-$$
local-hostname: f$FEDORA_RELEASE
EOF
# pam_oo7 and oo7-daemon in place of gnome-keyring, as Fedora 45 Workstation
# has them; libsecret for secret-tool. The rest is what install.sh would
# dnf-install itself, plus pamtester and auditd for the checks.
cat >"$WORK/seed/user-data" <<EOF
#cloud-config
ssh_authorized_keys:
  - $(cat "$WORK/id_test.pub")
packages:
  - tpm2-tools
  - gcc
  - make
  - pam-devel
  - pamtester
  - mokutil
  - pam_oo7
  - oo7-daemon
  - libsecret
  - audit
EOF
( cd "$WORK/seed" && exec python3 -m http.server "$HTTPPORT" --bind 0.0.0.0 >/dev/null 2>&1 ) &
PIDS+=("$!")
swtpm socket --tpm2 --tpmstate "dir=$WORK/tpmstate" \
  --ctrl "type=unixio,path=$WORK/tpm.sock" --log level=1 >"$WORK/swtpm.log" 2>&1 &
PIDS+=("$!")
for _ in $(seq 1 50); do [ -S "$WORK/tpm.sock" ] && break; sleep 0.1; done
qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$WORK/disk.qcow2" 20G >/dev/null
cp "$OVMF_VARS_ON" "$WORK/vars.fd"
qemu-system-x86_64 \
  -M q35 -accel kvm -cpu host -m 3072 -smp 2 \
  -display none -monitor none -serial "file:$WORK/console.log" \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$WORK/vars.fd" \
  -drive "if=virtio,file=$WORK/disk.qcow2,format=qcow2" \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSHPORT}-:22" -device virtio-net-pci,netdev=n0 \
  -smbios "type=1,serial=ds=nocloud-net;s=http://10.0.2.2:${HTTPPORT}/" \
  -chardev "socket,id=chrtpm,path=$WORK/tpm.sock" \
  -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0 \
  -pidfile "$WORK/qemu.pid" -daemonize >"$WORK/qemu.log" 2>&1
PIDS+=("$(cat "$WORK/qemu.pid" 2>/dev/null)")

echo "-- waiting for the VM --"
up=0
for _ in $(seq 1 80); do
  if vm_ssh true >/dev/null 2>&1; then up=1; break; fi
  sleep 3
done
if [ "$up" = 0 ]; then
  check "the Fedora VM is reachable over SSH" unreachable reachable "$WORK/console.log"
  exit 1
fi
vm_ssh 'sudo cloud-init status --wait' >/dev/null 2>&1 || true

check "SELinux is enforcing, as Fedora ships it" "$(vm_ssh getenforce 2>/dev/null)" "Enforcing"
check "Secure Boot is on" \
  "$(vm_ssh 'mokutil --sb-state 2>/dev/null | grep -c "SecureBoot enabled"')" "1"
check "the TPM is there, labelled as the policy expects" \
  "$(vm_ssh 'stat -c %C /dev/tpmrm0' 2>/dev/null)" "system_u:object_r:tpm_device_t:s0"
check "oo7 is installed, and gnome-keyring is not" \
  "$(vm_ssh 'rpm -q pam_oo7 oo7-daemon >/dev/null && echo oo7; rpm -q gnome-keyring-pam gnome-keyring >/dev/null 2>&1 && echo gnome-keyring' 2>/dev/null)" \
  "oo7"

# --- the machine: Fedora 45's gdm stacks, and a finger that always matches -----
vm_ssh 'mkdir -p ~/tpm-keyring-unlock/test/fixtures/pam.d ~/tpm-keyring-unlock/test/fixtures/expected ~/tku-old'
vm_scp -r "$REPO_DIR/bin" "$REPO_DIR/pam" "$REPO_DIR/selinux" "$REPO_DIR/install.sh" \
  "$REPO_DIR/uninstall.sh" fedora@127.0.0.1:tpm-keyring-unlock/
vm_scp "$REPO_DIR/test/fixtures/pam_flow_stub.c" fedora@127.0.0.1:tpm-keyring-unlock/test/fixtures/
vm_scp -r "$REPO_DIR/test/fixtures/pam.d/fedora45" fedora@127.0.0.1:tpm-keyring-unlock/test/fixtures/pam.d/
vm_scp "$REPO_DIR/test/fixtures/expected/fedora45-gdm-fingerprint" \
  fedora@127.0.0.1:tpm-keyring-unlock/test/fixtures/expected/
git -C "$REPO_DIR" archive --format=tar "$OLD_RELEASE" bin pam selinux install.sh uninstall.sh \
  >"$WORK/old.tar"
vm_scp "$WORK/old.tar" fedora@127.0.0.1:tku-old/
vm_ssh 'cd ~/tku-old && tar xf old.tar && rm -f old.tar' >/dev/null 2>&1

# The files gdm-51.2-1.fc45 installs, where it installs them. with-fingerprint
# is what Fedora Workstation runs, and what puts pam_fprintd into
# fingerprint-auth. The stand-in for pam_fprintd returns PAM_SUCCESS; it has no
# max-tries= in it, so install.sh offers no attempt stack here.
vm_ssh 'set -e
  cd ~/tpm-keyring-unlock
  for f in test/fixtures/pam.d/fedora45/usr-lib/gdm-*; do
    sudo install -m 0644 "$f" /usr/lib/pam.d/
  done
  sudo restorecon /usr/lib/pam.d/gdm-*
  ! ls /etc/pam.d/gdm-* >/dev/null 2>&1
  sudo authselect enable-feature with-fingerprint >/dev/null
  gcc -Wall -Wextra -fPIC -shared -o /tmp/pam_fprintd.so test/fixtures/pam_flow_stub.c -lpam
  sudo install -m 0755 /tmp/pam_fprintd.so /usr/lib64/security/pam_fprintd.so
  sudo restorecon /usr/lib64/security/pam_fprintd.so
  sudo loginctl enable-linger fedora' >"$WORK/setup.out" 2>&1
check "the Fedora 45 gdm stacks, in /usr/lib/pam.d only, and the stand-in finger" \
  "$?" "0" "$WORK/setup.out"

# Runs a PAM service the way gdm-session-worker does: as xdm_t, with stdout
# and stderr on a journal stream named gdm-session-worker. systemd executing a
# file labelled xdm_exec_t transitions to xdm_t - the rule that puts
# /usr/sbin/gdm there.
vm_ssh 'set -e
  sudo install -m 0755 /usr/bin/pamtester /usr/local/libexec/tku-pamtester-xdm
  sudo install -m 0755 /usr/bin/bash /usr/local/libexec/tku-bash-xdm
  sudo chcon -t xdm_exec_t /usr/local/libexec/tku-pamtester-xdm /usr/local/libexec/tku-bash-xdm' \
  >"$WORK/harness.out" 2>&1
check "the xdm_t harness is in place" "$?" "0" "$WORK/harness.out"
check "...and really runs as xdm_t" \
  "$(vm_ssh 'sudo systemd-run --wait --pipe --quiet /usr/local/libexec/tku-bash-xdm -c "id -Z" </dev/null 2>&1 | cat' 2>/dev/null)" \
  "system_u:system_r:xdm_t:s0-s0:c0.c1023"

# A snapshot of every PAM file there is, to prove a run left them alone.
pam_snapshot() {
  vm_ssh 'sudo find /etc/pam.d /usr/lib/pam.d -type f -exec sha256sum {} + | sort -k 2' 2>/dev/null
}

# --- release 1.7.1 on Fedora 45: what the issue asked about -------------------
echo
echo "-- $OLD_RELEASE install.sh on Fedora 45 --"
pam_snapshot >"$WORK/pam.before"
OLD_SECRET="vm-f45-old-secret-$(date +%s)"
vm_drive "$WORK/old-install.out" 'cd ~/tku-old && ./install.sh' \
  'Proceed with all of the above\? \[Y/n\] =' \
  "Password to seal[^:]*: =$OLD_SECRET" \
  "Confirm: =$OLD_SECRET"
OLD_RC=$?
echo "     ($OLD_RELEASE install.sh exited $OLD_RC)"
pam_snapshot >"$WORK/pam.after-old"
if cmp -s "$WORK/pam.before" "$WORK/pam.after-old"; then got=untouched; else got=changed; fi
check "$OLD_RELEASE leaves every file in /etc/pam.d and /usr/lib/pam.d as it was" "$got" "untouched" \
  "$WORK/old-install.out"
check "...it loads no SELinux module" \
  "$(vm_ssh 'sudo semodule -l | grep -cx tpm_keyring_unlock')" "0" "$WORK/old-install.out"
check "...and it says gdm-fingerprint is read from /usr/lib/pam.d" \
  "$(grep -c 'gdm-fingerprint: libpam reads it from /usr/lib/pam.d' "$WORK/old-install.out")" "1" \
  "$WORK/old-install.out"
vm_drive "$WORK/old-uninstall.out" 'cd ~/tku-old && ./uninstall.sh' '*\[Y/n\] ='
check "$OLD_RELEASE uninstall.sh cleans up after it" "$?" "0" "$WORK/old-uninstall.out"
check "...the sealed secret is gone" \
  "$(vm_ssh '[ -e ~/.local/share/tpm-keyring-unlock/seal.priv ] && echo there || echo gone')" "gone" \
  "$WORK/old-uninstall.out"

# --- the user's oo7 login keyring, locked, with a known password ---------------
# oo7-daemon creates the Login keyring with the secret it starts with, and
# takes that secret from oo7-daemon-login when one runs - the helper pam_oo7
# itself starts at a login. Restarted without one, the keyring stays locked:
# the state a fingerprint login finds it in.
echo
echo "-- the user's oo7 keyring --"
SECRET="vm-f45-secret-$(date +%s)"
vm_ssh "set -e
  export XDG_RUNTIME_DIR=/run/user/\$(id -u)
  systemctl --user stop oo7-daemon.service 2>/dev/null || true
  rm -rf ~/.local/share/keyrings
  printf '%s' '$SECRET' | setsid /usr/libexec/oo7-daemon-login >/dev/null 2>&1 &
  sleep 1
  systemctl --user start oo7-daemon.service
  sleep 2
  printf 'tku-value' | secret-tool store --label=tku tku-test 1
  systemctl --user stop oo7-daemon.service
  systemctl --user start oo7-daemon.service
  sleep 2" >"$WORK/keyring-setup.out" 2>&1
check "a Login keyring exists, created with the test password" "$?" "0" "$WORK/keyring-setup.out"
keyring_locked() {
  vm_ssh 'XDG_RUNTIME_DIR=/run/user/$(id -u) busctl --user get-property org.freedesktop.secrets \
    /org/freedesktop/secrets/collection/login org.freedesktop.Secret.Collection Locked' 2>/dev/null
}
check "...and oo7-daemon, restarted, holds it locked" "$(keyring_locked)" "b true"

# --- install.sh, end to end ---------------------------------------------------
echo
echo "-- install.sh on Fedora 45, SELinux enforcing --"
pam_snapshot >"$WORK/pam.before-new"
vm_drive "$WORK/install.out" 'cd ~/tpm-keyring-unlock && ./install.sh' \
  'Create the copy\? \[Y/n\] =' \
  'Proceed with all of the above\? \[Y/n\] =' \
  "Password to seal[^:]*: =$SECRET" \
  "Confirm: =$SECRET"
check "install.sh completes a full run" "$?" "0" "$WORK/install.out"
check "it offered the copy, naming pam_oo7" \
  "$(grep -c 'with the keyring lines added (pam_oo7.so)' "$WORK/install.out")" "1" "$WORK/install.out"
check "the plan created gdm-fingerprint as a copy of the vendor file" \
  "$(grep -c 'Create /etc/pam.d/gdm-fingerprint as a copy of /usr/lib/pam.d/gdm-fingerprint' "$WORK/install.out")" \
  "1" "$WORK/install.out"
check "the plan offered the SELinux module" \
  "$(grep -c 'Load the SELinux module tpm_keyring_unlock' "$WORK/install.out")" "1" "$WORK/install.out"
check "the plan masks no gnome-keyring units, there being none" \
  "$(grep -c "mask systemd's eager gnome-keyring-daemon" "$WORK/install.out")" "0" "$WORK/install.out"
check "/etc/pam.d/gdm-fingerprint is exactly what the fixture expects" \
  "$(vm_ssh 'cmp -s /etc/pam.d/gdm-fingerprint ~/tpm-keyring-unlock/test/fixtures/expected/fedora45-gdm-fingerprint && echo identical || echo differs')" \
  "identical" "$WORK/install.out"
check "...0644 root, labelled as /etc/pam.d's own files" \
  "$(vm_ssh 'stat -c "%a %U %C" /etc/pam.d/gdm-fingerprint')" "644 root system_u:object_r:etc_t:s0"
check "...and libpam reads it now" \
  "$(vm_ssh 'source ~/tpm-keyring-unlock/bin/lib.sh; pam_config_file gdm-fingerprint')" \
  "/etc/pam.d/gdm-fingerprint"
check "the vendor file is untouched" \
  "$(vm_ssh 'cmp -s /usr/lib/pam.d/gdm-fingerprint ~/tpm-keyring-unlock/test/fixtures/pam.d/fedora45/usr-lib/gdm-fingerprint && echo identical || echo differs')" \
  "identical"
pam_snapshot >"$WORK/pam.after-new"
check "nothing else in /etc/pam.d or /usr/lib/pam.d changed" \
  "$(diff "$WORK/pam.before-new" "$WORK/pam.after-new" | grep '^[<>]' | awk '{print $1 " " $3}' | sort -u | tr '\n' ' ')" \
  "> /etc/pam.d/gdm-fingerprint "
check "the marker that lets uninstall.sh delete the copy is there" \
  "$(vm_ssh 'tail -n 1 ~/.local/share/tpm-keyring-unlock/gdm-fingerprint-copy')" "/usr/lib/pam.d/gdm-fingerprint"
check "the module is loaded, after the stack is wired" \
  "$(vm_ssh 'sudo semodule -l | grep -cx tpm_keyring_unlock')" "1"

# --- gdm-fingerprint from GDM's domain, auth and session -----------------------
echo
echo "-- gdm-fingerprint as xdm_t --"
vm_ssh 'n=$(sudo sh -c "wc -l </var/log/audit/audit.log"); since=$(date +%s); sleep 1
  sudo systemd-run --wait --quiet -p SyslogIdentifier=gdm-session-worker \
    -p StandardOutput=journal -p StandardError=journal \
    /usr/local/libexec/tku-pamtester-xdm gdm-fingerprint fedora authenticate open_session close_session
  echo "rc=$?"
  sleep 2
  sudo journalctl --since "@$since" --no-pager -o cat >/tmp/xdm.journal 2>/dev/null
  sudo sh -c "tail -n +$((n + 1)) /var/log/audit/audit.log" | grep "type=AVC" >/tmp/xdm.avc || true' \
  >"$WORK/xdm.out" 2>&1
vm_ssh 'cat /tmp/xdm.journal' >"$WORK/xdm.journal" 2>/dev/null
vm_ssh 'cat /tmp/xdm.avc' >"$WORK/xdm.avc" 2>/dev/null
check "the stand-in finger matches, so gdm-fingerprint authenticates and opens a session" \
  "$(grep -c '^rc=0$' "$WORK/xdm.out")" "1" "$WORK/xdm.journal"
check "the helper unseals from xdm_t and PAM_AUTHTOK is set" \
  "$(grep -c 'TPM keyring unseal succeeded for user fedora, PAM_AUTHTOK set' "$WORK/xdm.journal")" "1" \
  "$WORK/xdm.journal"
check "pam_oo7 takes the token in auth" \
  "$(grep -c 'Stashed password to try later in open session' "$WORK/xdm.journal")" "1" "$WORK/xdm.journal"
check "...and hands it to the user's oo7-daemon in session" \
  "$(grep -c 'Successfully sent secret to oo7 daemon for user: fedora' "$WORK/xdm.journal")" "1" \
  "$WORK/xdm.journal"
check "no AVC denial on the way" "$(wc -l <"$WORK/xdm.avc" | tr -d ' ')" "0" "$WORK/xdm.avc"
check "the Login keyring is unlocked" "$(keyring_locked)" "b false" "$WORK/xdm.journal"
check "...and gives back what was stored in it" \
  "$(vm_ssh 'XDG_RUNTIME_DIR=/run/user/$(id -u) secret-tool lookup tku-test 1' 2>/dev/null)" "tku-value"

# --- a second run: nothing asked about the copy, the stack left as it is -------
echo
echo "-- install.sh, second run --"
vm_drive "$WORK/install2.out" 'cd ~/tpm-keyring-unlock && ./install.sh' \
  'Proceed with all of the above\? \[Y/n\] =' \
  'Overwrite\? \[Y/n\] =n'
check "the second run completes" "$?" "0" "$WORK/install2.out"
check "it does not ask about the copy again" \
  "$(grep -c 'Create the copy' "$WORK/install2.out")" "0" "$WORK/install2.out"
check "it calls gdm-fingerprint already wired" \
  "$(grep -c 'gdm-fingerprint: already wired in' "$WORK/install2.out")" "1" "$WORK/install2.out"
check "gdm-fingerprint is unchanged" \
  "$(vm_ssh 'cmp -s /etc/pam.d/gdm-fingerprint ~/tpm-keyring-unlock/test/fixtures/expected/fedora45-gdm-fingerprint && echo identical || echo differs')" \
  "identical" "$WORK/install2.out"

# --- uninstall.sh: the copy is still the vendor file plus the lines ------------
echo
echo "-- uninstall.sh --"
vm_drive "$WORK/uninstall.out" 'cd ~/tpm-keyring-unlock && ./uninstall.sh' '*\[Y/n\] ='
check "uninstall.sh completes a full run" "$?" "0" "$WORK/uninstall.out"
check "it deletes the copy" \
  "$(vm_ssh '[ -e /etc/pam.d/gdm-fingerprint ] && echo there || echo gone')" "gone" "$WORK/uninstall.out"
check "...so libpam reads the vendor file again" \
  "$(vm_ssh 'source ~/tpm-keyring-unlock/bin/lib.sh; pam_config_file gdm-fingerprint')" \
  "/usr/lib/pam.d/gdm-fingerprint"
check "...and the marker with it" \
  "$(vm_ssh '[ -e ~/.local/share/tpm-keyring-unlock/gdm-fingerprint-copy ] && echo there || echo gone')" \
  "gone"
check "the SELinux module is gone" \
  "$(vm_ssh 'sudo semodule -l | grep -cx tpm_keyring_unlock')" "0" "$WORK/uninstall.out"

# --- a copy that gdm's update has left behind ---------------------------------
# Wired again, then the vendor file changes the way a gdm update changes it.
# install.sh says so and leaves the copy; uninstall.sh keeps the copy, which may
# hold somebody's edit, and takes out only the three lines.
echo
echo "-- a gdm update to the vendor file --"
vm_drive "$WORK/install3.out" 'cd ~/tpm-keyring-unlock && ./install.sh' \
  'Create the copy\? \[Y/n\] =' \
  'Proceed with all of the above\? \[Y/n\] =' \
  "Password to seal[^:]*: =$SECRET" \
  "Confirm: =$SECRET"
check "wired again" "$?" "0" "$WORK/install3.out"
vm_ssh 'printf "# a gdm update\n" | sudo tee -a /usr/lib/pam.d/gdm-fingerprint >/dev/null'
vm_drive "$WORK/install4.out" 'cd ~/tpm-keyring-unlock && ./install.sh' \
  'Proceed with all of the above\? \[Y/n\] =' \
  'Overwrite\? \[Y/n\] =n'
check "the next run completes" "$?" "0" "$WORK/install4.out"
check "...and says the copy no longer matches the vendor file" \
  "$(grep -c 'no longer matches' "$WORK/install4.out")" "1" "$WORK/install4.out"
check "...leaving the copy as it was" \
  "$(vm_ssh 'cmp -s /etc/pam.d/gdm-fingerprint ~/tpm-keyring-unlock/test/fixtures/expected/fedora45-gdm-fingerprint && echo identical || echo differs')" \
  "identical" "$WORK/install4.out"
vm_drive "$WORK/uninstall2.out" 'cd ~/tpm-keyring-unlock && ./uninstall.sh' '*\[Y/n\] ='
check "uninstall.sh completes" "$?" "0" "$WORK/uninstall2.out"
check "it keeps the copy, minus the three lines: the stock file" \
  "$(vm_ssh 'cmp -s /etc/pam.d/gdm-fingerprint ~/tpm-keyring-unlock/test/fixtures/pam.d/fedora45/usr-lib/gdm-fingerprint && echo identical || echo differs')" \
  "identical" "$WORK/uninstall2.out"
check "...and says how to see what differs" \
  "$(grep -c 'diff /usr/lib/pam.d/gdm-fingerprint /etc/pam.d/gdm-fingerprint' "$WORK/uninstall2.out")" "1" \
  "$WORK/uninstall2.out"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "All Fedora 45 VM tests passed."
else
  echo "Some Fedora 45 VM tests FAILED." >&2
fi
exit "$FAIL"

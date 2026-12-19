#!/usr/bin/env bash
# GitHub issue #31 from start to end, on a real desktop in a VM: Fedora 44 with
# release 1.7.1, the real upgrade to Fedora 45, then this checkout.
#
# GDM, gnome-shell, fprintd, the keyrings, the TPM path and SELinux are all
# real. Logins are cold boots, with the keyboard driven over QMP. The finger is
# libfprint's own virtual reader (FP_VIRTUAL_DEVICE), which Fedora builds in.
#
#   Fedora 44, 1.7.1     a finger logs in, gnome-keyring is unlocked
#   upgraded to 45       a finger logs in, the keyring is locked: the issue
#   this checkout        a wrong finger is refused; the right one logs in, and oo7
#                        is unlocked, with the secret stored on Fedora 44
#
# GNOME 51 takes no finger at the first login, so the greeter gets the
# workaround the reporter uses (RHBZ #2549082, comment 3).
#
# Opt-in (`make test-vm-gdm`), not in CI: about 15 minutes, 8 GB of disk and
# 1.5 GB of packages from Fedora's mirrors each time.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OLD_RELEASE="${OLD_RELEASE:-v1.7.1}"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tpm-keyring-unlock-vm-test"
# The login password, which is the keyring's too. Nothing but this VM has it.
PASSWORD="vmtest-$(date +%s)"
WORK=""
PIDS=()
FAIL=0

cleanup() {
  local pid
  for pid in "${PIDS[@]:-}"; do
    [ -z "$pid" ] || kill "$pid" >/dev/null 2>&1 || true
  done
  sleep 1
  [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap cleanup EXIT

check() {
  local desc="$1" got="$2" want="$3" errfile="${4:-}"
  if [ "$got" = "$want" ]; then
    echo "ok   - $desc"
    return
  fi
  echo "FAIL - $desc (got: $got, want: $want)"
  FAIL=$((FAIL + 1))
  if qmp shot "$CACHE_DIR/gdm-fail-$FAIL.png" 2>/dev/null; then
    echo "  screen: $CACHE_DIR/gdm-fail-$FAIL.png"
  fi
  [ -z "$errfile" ] || sed 's/^/  | /' "$errfile"
}

# --- preflight: a clean SKIPPED (exit 0) when the host cannot run it --------
for bin in qemu-system-x86_64 qemu-img swtpm ssh ssh-keygen scp curl python3 sha256sum git; do
  command -v "$bin" >/dev/null 2>&1 || { echo "No $bin - skipping the GDM VM test." >&2; exit 0; }
done
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "No usable /dev/kvm - skipping the GDM VM test." >&2
  exit 0
fi
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
OVMF_VARS=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
if [ ! -f "$OVMF_CODE" ] || [ ! -f "$OVMF_VARS" ]; then
  echo "No OVMF Secure Boot firmware - skipping. (sudo apt install ovmf)" >&2
  exit 0
fi
if ! git -C "$REPO_DIR" rev-parse -q --verify "refs/tags/$OLD_RELEASE" >/dev/null; then
  echo "No $OLD_RELEASE tag in this checkout (git fetch --tags) - skipping." >&2
  exit 0
fi

# --- the base image, checked against Fedora's published checksum -------------
IMG=Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2
URL=https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/x86_64/images
mkdir -p "$CACHE_DIR"
SHA="$(curl -fsSL --max-time 30 "$URL/Fedora-Cloud-44-1.7-x86_64-CHECKSUM" \
  | sed -n "s/^SHA256 ($IMG) = \([0-9a-f]\{64\}\)$/\1/p")"
if [ -z "$SHA" ]; then
  echo "Couldn't fetch Fedora's checksum file - skipping (no network?)." >&2
  exit 0
fi
if ! echo "$SHA  $CACHE_DIR/$IMG" | sha256sum -c - >/dev/null 2>&1; then
  echo "-- downloading $IMG (~580 MB, cached after this) --"
  curl -fsSL --max-time 1200 -o "$CACHE_DIR/$IMG.tmp" "$URL/$IMG"
  if ! echo "$SHA  $CACHE_DIR/$IMG.tmp" | sha256sum -c - >/dev/null 2>&1; then
    echo "The downloaded image does not match its checksum - aborting." >&2
    rm -f "$CACHE_DIR/$IMG.tmp"
    exit 1
  fi
  mv "$CACHE_DIR/$IMG.tmp" "$CACHE_DIR/$IMG"
fi

# mktemp's short /tmp path for the sockets, which must stay under 108 bytes.
# The disk grows to several GB and /tmp may be memory, so it goes to the cache.
WORK="$(mktemp -d)"
DISK="$(mktemp -p "$CACHE_DIR" gdm-test-XXXXXX.qcow2)"
trap 'cleanup; rm -f -- "$DISK"' EXIT

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'
}
SSHPORT="$(free_port)"
HTTPPORT="$(free_port)"
SSH_OPTS=(-i "$WORK/id" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR)
# Root, for everything but the installer: an ssh login as the user would start
# their session, and the secrets daemon in it, before GDM does.
vm() { ssh -n "${SSH_OPTS[@]}" -p "$SSHPORT" root@127.0.0.1 "$@"; }
qmp() { python3 "$REPO_DIR/test/vm/qmp.py" "$WORK/qmp" "$@"; }
# Runs a command as the user on a terminal, answering its prompts in order.
vm_drive() {
  local log="$1" cmd="$2" expects=() e
  shift 2
  for e in "$@"; do expects+=(--expect "$e"); done
  python3 "$REPO_DIR/test/vm/pty-drive.py" --timeout 240 --log "$log" "${expects[@]}" \
    -- ssh "${SSH_OPTS[@]}" -tt -p "$SSHPORT" fedora@127.0.0.1 "$cmd"
}
# Polls a command in the VM until it succeeds, for up to $1 seconds.
vm_until() {
  local end=$((SECONDS + $1))
  while [ "$SECONDS" -lt "$end" ]; do
    ! timeout 10 ssh -n "${SSH_OPTS[@]}" -p "$SSHPORT" root@127.0.0.1 "$2" >/dev/null 2>&1 || return 0
    sleep 1
  done
  return 1
}

# --- boot Fedora 44 ----------------------------------------------------------
mkdir "$WORK/seed" "$WORK/tpm"
ssh-keygen -q -t ed25519 -N "" -f "$WORK/id"
printf 'instance-id: tku-gdm-%s\nlocal-hostname: tku-gdm\n' "$$" >"$WORK/seed/meta-data"
cat >"$WORK/seed/user-data" <<EOS
#cloud-config
disable_root: false
users:
  - default
  - {name: root, ssh_authorized_keys: ["$(cat "$WORK/id.pub")"]}
ssh_authorized_keys: ["$(cat "$WORK/id.pub")"]
chpasswd: {expire: false, users: [{name: fedora, password: "$PASSWORD", type: text}]}
EOS
python3 -m http.server "$HTTPPORT" --bind 127.0.0.1 -d "$WORK/seed" >/dev/null 2>&1 &
PIDS+=("$!")
swtpm socket --tpm2 --tpmstate "dir=$WORK/tpm" --ctrl "type=unixio,path=$WORK/tpm.sock" \
  >"$WORK/swtpm.log" 2>&1 &
PIDS+=("$!")
for _ in $(seq 50); do [ -S "$WORK/tpm.sock" ] && break; sleep 0.1; done
cp "$OVMF_VARS" "$WORK/vars.fd"
qemu-img create -q -f qcow2 -F qcow2 -b "$CACHE_DIR/$IMG" "$DISK" 40G
qemu-system-x86_64 -M q35 -accel kvm -cpu host -m 4096 -smp 4 \
  -display none -monitor none -serial "file:$WORK/console.log" \
  -device virtio-vga,xres=1280,yres=800 -device virtio-keyboard-pci \
  -qmp "unix:$WORK/qmp,server=on,wait=off" \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=pflash,format=raw,file=$WORK/vars.fd" \
  -drive "if=virtio,file=$DISK,format=qcow2" \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSHPORT-:22" -device virtio-net-pci,netdev=n0 \
  -smbios "type=1,serial=ds=nocloud-net;s=http://10.0.2.2:$HTTPPORT/" \
  -chardev "socket,id=ct,path=$WORK/tpm.sock" -tpmdev emulator,id=t0,chardev=ct \
  -device tpm-tis,tpmdev=t0 -pidfile "$WORK/qemu.pid" -daemonize >"$WORK/qemu.log" 2>&1
PIDS+=("$(cat "$WORK/qemu.pid" 2>/dev/null)")
if ! vm_until 180 true; then
  echo "FAIL - the VM never answered on ssh"
  tail -20 "$WORK/console.log" "$WORK/qemu.log"
  exit 1
fi
echo "-- Fedora 44: installing the desktop --"
vm 'cloud-init status --wait >/dev/null 2>&1
  dnf -y -q --setopt=install_weak_deps=False install gdm gnome-shell gnome-session-wayland-session \
    gnome-keyring gnome-keyring-pam fprintd fprintd-pam tpm2-tools gcc make pam-devel mokutil \
    libsecret policycoreutils-python-utils audit glib2-devel nmap-ncat google-noto-sans-vf-fonts' \
  >"$WORK/dnf.log" 2>&1
check "the desktop is installed" "$?" "0" "$WORK/dnf.log"

# --- the finger --------------------------------------------------------------
# fprintd runs in a domain of its own, which may not create the virtual
# reader's socket. That domain alone is made permissive: GDM's, the one this
# tool is about, stays enforcing.
vm 'set -e
  mkdir -p /etc/systemd/system/fprintd.service.d
  printf "[Service]\nEnvironment=FP_VIRTUAL_DEVICE=/run/fprintd-virt/sock\nRuntimeDirectory=fprintd-virt\n" \
    >/etc/systemd/system/fprintd.service.d/virt.conf
  semanage permissive -a fprintd_t
  cat >/usr/local/bin/finger <<"EOS"
#!/bin/bash
# finger NAME [TIMES]: touch the virtual reader
for _ in $(seq "${2:-1}"); do
  for _ in $(seq 40); do printf "SCAN $1" | ncat -U --send-only /run/fprintd-virt/sock 2>/dev/null && break; sleep 0.25; done
  sleep 0.7
done
EOS
  chmod 755 /usr/local/bin/finger
  authselect enable-feature with-fingerprint >/dev/null
  systemctl daemon-reload
  systemctl set-default graphical.target
  systemctl enable gdm
  timeout 50 fprintd-enroll -f right-index-finger fedora >/tmp/enroll.log 2>&1 &
  sleep 2
  finger right 6
  grep -q enroll-completed /tmp/enroll.log' >"$WORK/finger.log" 2>&1
check "a finger is enrolled with fprintd" "$?" "0" "$WORK/finger.log"
check "SELinux is enforcing and Secure Boot is on" \
  "$(vm 'echo "$(getenforce) $(mokutil --sb-state | head -1)"')" "Enforcing SecureBoot enabled"

# --- logging in --------------------------------------------------------------
GREETER='pgrep -f "gnome-shell --mode=gdm"'
SESSION='loginctl list-sessions --no-legend | grep -q "fedora *seat0"'
REFUSED='journalctl -b --no-pager -o cat | grep "op=PAM:authentication" | grep "acct=\"fedora\"" \
  | grep gdm-session-worker | grep -q "res=failed"'
AS_USER='runuser -u fedora -- env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus'

# Restarts the VM and waits for the greeter. Every login here is the first one
# after a boot, which is the only one that finds the keyring locked.
cold_boot() {
  local id
  id="$(vm cat /proc/sys/kernel/random/boot_id)"
  vm systemctl reboot >/dev/null 2>&1
  vm_until 120 "[ \$(cat /proc/sys/kernel/random/boot_id) != $id ] && $GREETER"
  sleep 8 # until the user list is drawn and takes keys
}
# Selects the only user, and waits for GDM to ask for what is named.
select_user() {
  qmp key ret
  vm_until 20 "pgrep -f 'pam/$1\\]'"
}
keyring_locked() {
  vm "$AS_USER busctl --user get-property org.freedesktop.secrets \
    /org/freedesktop/secrets/collection/login org.freedesktop.Secret.Collection Locked" 2>&1
}
# A locked keyring would ask for its password on the screen, hence the timeout.
stored_secret() {
  vm "timeout 5 $AS_USER secret-tool lookup tku-test 1 || echo unreadable" 2>/dev/null
}
logged_in_by() {
  vm 'journalctl -b --no-pager -o cat | grep "op=PAM:authentication" | grep "acct=\"fedora\"" \
    | grep gdm-session-worker | grep -o "grantors=[^ ]*" | tail -1'
}
xdm_denials() {
  vm 'ausearch --input-logs -m avc -ts boot 2>/dev/null | grep -c "scontext=system_u:system_r:xdm_t"'
}

# --- Fedora 44, the release the issue was filed against ------------------------
# Installed the way a package installs it, so the commands are the reporter's.
for v in old new; do
  if [ "$v" = old ]; then
    git -C "$REPO_DIR" archive --format=tar "$OLD_RELEASE"
  else
    # tracked and new files as they are on disk, uncommitted changes included
    (cd "$REPO_DIR" && git ls-files -z -co --exclude-standard | tar c --null -T -)
  fi | ssh "${SSH_OPTS[@]}" -p "$SSHPORT" root@127.0.0.1 "mkdir -p /opt/$v && tar x --no-same-owner -C /opt/$v"
done
echo "-- Fedora 44, $OLD_RELEASE --"
cold_boot
select_user gdm-password
qmp type "$PASSWORD"
qmp key ret
vm_until 40 "$SESSION"
sleep 5
check "a password login creates and unlocks the keyring" "$(keyring_locked)" "b false"
vm "printf from-fedora-44 | $AS_USER secret-tool store --label=tku tku-test 1"
vm 'make -C /opt/old install PREFIX=/usr' >"$WORK/old-make.log" 2>&1
check "$OLD_RELEASE installs its files" "$?" "0" "$WORK/old-make.log"
vm_drive "$WORK/old.log" tpm-keyring-unlock-configure \
  'Proceed with all of the above\? \[Y/n\] =' "Password to seal[^:]*: =$PASSWORD" "Confirm: =$PASSWORD"
check "$OLD_RELEASE configures it" "$?" "0" "$WORK/old.log"
cold_boot
select_user gdm-fingerprint
check "GNOME 50 asks for a finger at the first login" "$?" "0"
vm 'finger right'
vm_until 30 "$SESSION"
sleep 5
check "the finger logs in" "$(logged_in_by)" "grantors=pam_fprintd"
check "...and the keyring is unlocked" "$(keyring_locked)" "b false"
check "...with the stored secret in it" "$(stored_secret)" "from-fedora-44"

# --- the upgrade ---------------------------------------------------------------
echo "-- upgrading to Fedora 45 --"
vm 'dnf -y system-upgrade download --releasever=45' >"$WORK/download.log" 2>&1
check "Fedora 45's packages are downloaded" "$?" "0" "$WORK/download.log"
vm 'dnf -y offline reboot' >/dev/null 2>&1
vm_until 900 "grep -q 'release 45' /etc/fedora-release && [ ! -e /system-update ] && $GREETER"
check "the VM comes back as Fedora 45" "$(vm 'rpm -E %fedora')" "45"
check "oo7 has replaced gnome-keyring" \
  "$(vm 'rpm -q --qf "%{NAME}\n" gnome-keyring gnome-keyring-pam oo7-daemon pam_oo7 2>/dev/null | grep -v "not installed" | xargs')" \
  "oo7-daemon pam_oo7"
check "the wired gdm-fingerprint is a .rpmsave now, and libpam reads gdm's own" \
  "$(vm 'cd /etc/pam.d; [ -e gdm-fingerprint.rpmsave ] && [ ! -e gdm-fingerprint ] && ls /usr/lib/pam.d/gdm-fingerprint')" \
  "/usr/lib/pam.d/gdm-fingerprint"

# The greeter, patched as in RHBZ #2549082, comment 3, to offer the finger at
# the first login. An overlay of one JavaScript file; nothing in /usr changes.
vm 'set -e
  js=/org/gnome/shell/gdm/authServicesLegacy.js out=/usr/local/share/tku/authServicesLegacy.js
  mkdir -p "${out%/*}" "/etc/systemd/user/org.gnome.Shell@gdm.service.d"
  gresource extract "$(ls /usr/lib64/gnome-shell/libshell-*.so)" "$js" | python3 -c "
import sys
s = sys.stdin.read()
def sub(old, new, find=str.find):
    global s
    i = find(s, old)
    if i < 0: sys.exit(\"not in this gnome-shell: \" + old)
    s = s[:i] + new + s[i + len(old):]
sub(\"if (!this._reauthOnly)\", \"if (false)\")
sub(\"if (this._selectedMechanism)\", \"if (this._selectedMechanism && this._userName)\")
sub(\"this._userName);\", \"this._selectedMechanism && this._userName);\")
sub(\"this._updateEnabledMechanisms();\", \"this._updateEnabledMechanisms(); if (!this._userName) return;\", str.rfind)
sys.stdout.write(s)" >"$out"
  printf "[Service]\nEnvironment=G_RESOURCE_OVERLAYS=%s=%s\n" "$js" "$out" \
    >"/etc/systemd/user/org.gnome.Shell@gdm.service.d/finger.conf"' >"$WORK/greeter.log" 2>&1
check "the greeter takes the workaround" "$?" "0" "$WORK/greeter.log"

echo "-- Fedora 45, as the upgrade left it --"
cold_boot
select_user gdm-fingerprint
vm 'finger right'
vm_until 30 "$SESSION"
sleep 5
check "the finger logs in" "$(logged_in_by)" "grantors=pam_fprintd"
check "...and the stored secret is out of reach: the issue" "$(stored_secret)" "unreadable"

# --- this checkout ---------------------------------------------------------------
echo "-- Fedora 45, this checkout --"
vm 'make -C /opt/new install PREFIX=/usr' >"$WORK/new-make.log" 2>&1
check "this version installs its files" "$?" "0" "$WORK/new-make.log"
vm_drive "$WORK/new.log" 'tpm-keyring-unlock-configure --upgrade' \
  'Create the copy\? \[Y/n\] =' 'Proceed with all of the above\? \[Y/n\] ='
check "tpm-keyring-unlock-configure --upgrade runs through" "$?" "0" "$WORK/new.log"
check "...without asking for the password again" "$(grep -c 'Password to seal' "$WORK/new.log")" "0" "$WORK/new.log"
# Three tries are what pam_fprintd allows. The helper unseals even then, since
# libpam runs the rest of the stack (README, "What this protects"), and the
# login still has to fail. Its record in the audit log proves the finger was
# read, and that "nobody is logged in" is not just a touch that got lost.
cold_boot
select_user gdm-fingerprint
vm 'finger wrong 3'
vm_until 20 "$REFUSED"
check "a wrong finger is refused" "$(vm "$REFUSED && echo refused || echo no record")" "refused"
check "...with the password unsealed all the same" \
  "$(vm 'journalctl -b --no-pager -o cat | grep -c "(gdm-fingerprint:auth): TPM keyring unseal succeeded"')" "1"
check "...and nobody logged in" "$(vm "$SESSION && echo in || echo out")" "out"
cold_boot
select_user gdm-fingerprint
vm 'finger right'
vm_until 30 "$SESSION"
sleep 5
check "the right finger logs in" "$(logged_in_by)" "grantors=pam_fprintd"
check "...and oo7's login keyring is unlocked" "$(keyring_locked)" "b false"
check "...with the secret stored on Fedora 44 in it" "$(stored_secret)" "from-fedora-44"
check "...and SELinux denied GDM nothing" "$(xdm_denials)" "0"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "All GDM VM tests passed."
else
  echo "$FAIL GDM VM tests FAILED." >&2
fi
[ "$FAIL" -eq 0 ]

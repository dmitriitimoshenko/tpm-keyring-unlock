#!/usr/bin/env bash
# Installs tpm-keyring-unlock: TPM-backed auto-unlock of the GNOME login
# keyring, working for both password and fingerprint logins, without
# blanking the keyring password. See README.md for how/why this works.
#
# Safe by design at every step except the /etc/pam.d/ edits, all backed up
# first: the line it adds to the fingerprint PAM stack is "optional" and
# cannot itself grant or block login, and the one it can optionally make to
# pam_fprintd.so (an attempt stack, only ever on a fingerprint-only stack)
# changes how many times the sensor is re-armed before the prompt gives up,
# never who gets in. The one edit that does change who gets in - a
# fingerprint line for polkit's prompts - is made only on an explicit "n",
# never on Enter. See README.md "How it works" before running this if you
# want to understand exactly what it touches.
set -euo pipefail

# readlink -f, because a packaged copy of this script is reached through a
# symlink in $PATH and dirname of the *link* would point at /usr/bin.
REPO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
DATA_DIR="$HOME/.local/share/tpm-keyring-unlock"
# Overridable so a distribution package can point at its own helper: /usr/local
# is off limits to packages, so `make install` puts it under libexec and the
# generated wrapper passes the path in. The hand-rolled install keeps the path
# it has always used, which is also the one compiled into the module by default.
HELPER_DST="${TPM_KEYRING_HELPER:-/usr/local/sbin/tpm-keyring-unseal}"
PCR_BANK="sha256:7"

# Two layouts to support: a git checkout (bin/lib.sh, bin/seal.sh) and an
# installed copy, where everything lands flat in one libexec directory.
LIB_SH="$REPO_DIR/bin/lib.sh"
[ -f "$LIB_SH" ] || LIB_SH="$REPO_DIR/lib.sh"
SEAL_SH="$REPO_DIR/bin/seal.sh"
[ -f "$SEAL_SH" ] || SEAL_SH="$REPO_DIR/seal.sh"

# shellcheck source=bin/lib.sh
source "$LIB_SH"

# Same two layouts for the SELinux policy module.
SELINUX_CIL="$REPO_DIR/selinux/$SELINUX_MODULE_NAME.cil"
[ -f "$SELINUX_CIL" ] || SELINUX_CIL="$REPO_DIR/$SELINUX_MODULE_NAME.cil"

# And for the optional power-button LED service's files.
LED_SRC_DIR="$REPO_DIR/led"
[ -f "$LED_SRC_DIR/$LED_NAME.service" ] || LED_SRC_DIR="$REPO_DIR"

# --no-build: the PAM module and the helper are already on disk, put there by
# a distribution package, so this run must not compile or install them - it
# only does the parts a package is not allowed to do (sealing a secret, which
# needs the user's password, and editing /etc/pam.d, which needs consent).
#
# --upgrade: an install from an earlier version moves to the newest one. A git
# checkout first moves to the newest release and the run starts over from
# there (bin/lib.sh, upgrade_checkout); then every step runs again, as on any
# re-run, except that a sealed secret that still unseals is kept rather than
# re-sealed. What the new version adds is offered as it would be to a new
# install. JOURNAL.md, 2026-11-15.
ORIG_ARGS=("$@")
DO_BUILD=true
UPGRADE=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-build) DO_BUILD=false ;;
    --upgrade) UPGRADE=true ;;
    -h | --help)
      echo "usage: ${0##*/} [--no-build] [--upgrade]"
      echo "  --no-build  configure only; expects the module and helper to be installed"
      echo "  --upgrade   move an install from an earlier version to the newest one:"
      echo "              a git checkout first moves to the newest release, then every"
      echo "              step runs again, keeping the sealed secret if it still unseals"
      exit 0
      ;;
    *)
      echo "${0##*/}: unknown option '$1'" >&2
      exit 2
      ;;
  esac
  shift
done

# The version these files are. A package's libexec directory has no VERSION;
# it is only ever printed.
TOOL_VERSION="$(tr -d '[:space:]' <"$REPO_DIR/VERSION" 2>/dev/null || true)"

# The power-button LED watcher the unit runs. The hand-rolled install copies
# it beside the unseal helper; a package ships it next to this script, and it
# is run from there, as the helper is. bin/lib.sh's led_service_install()
# reads all three.
if [ "$DO_BUILD" = true ]; then
  LED_BIN="$LED_BIN_LOCAL"
  LED_WATCHER_SRC="$LED_SRC_DIR/$LED_NAME.sh"
else
  LED_BIN="$REPO_DIR/$LED_NAME"
  LED_WATCHER_SRC=""
fi

confirm() {
  local prompt="$1"
  local ans
  # Defaults to yes: an empty answer accepts. A failed read (EOF, i.e. no
  # terminal) is a "no", so nothing here can be auto-approved by a pipe.
  read -rp "$prompt [Y/n] " ans || return 1
  [[ ! "$ans" =~ ^[Nn][Oo]?$ ]]
}

# The same [Y/n], for the one question whose "yes" leaves things as they are,
# so a run can still be answered by holding Enter: succeeds only on an
# explicit n. A failed read fails too - with confirm()'s "EOF is a no", the
# inverted question would make the change on EOF.
declines() {
  local prompt="$1"
  local ans
  read -rp "$prompt [Y/n] " ans || return 1
  [[ "$ans" =~ ^[Nn][Oo]?$ ]]
}

# One timestamp for the whole run, so a file touched by two different steps
# below gets exactly one backup, holding its pristine pre-run content -
# rather than a second backup of the already-half-edited file. bin/lib.sh's
# backup_pam_file() and pam_file_write() name the copies with it.
RUN_TS="$(date +%Y%m%d%H%M%S)"

# Removes pam_fprintd from the shared auth stack, the only supported way.
# A function because it is called from two places: the planned step below, and
# the final check at the end of the run, which offers it again if the machine
# still has the conflict. Duplicating this guarded write would be a way for
# the two copies to drift, and it is the one write in this script that can
# lock the machine out.
disable_fprintd_profile() {
  local f RC
  local common_files=()
  echo "-- Fixing the lock screen --"
  # Re-checked here for the same reason the fprintd step above re-checks
  # eligibility: the plan was printed before the package install, and on this
  # family of distros that step can run pam-auth-update itself.
  if ! pam_fprintd_in_shared_stack; then
    echo "Already gone from $PAM_SHARED_AUTH_STACK - nothing to do."
  elif ! pam_auth_update_owns_fprintd; then
    echo "The pam_fprintd.so line in $PAM_SHARED_AUTH_STACK is no longer" >&2
    echo "pam-auth-update's - left untouched, so the extra tries get no sensor." >&2
  else
    # Derived from the shared stack's own location rather than hard-coded, so
    # the restore path below is reachable from the tests.
    for f in "$(dirname "$PAM_SHARED_AUTH_STACK")"/common-*; do
      [ -f "$f" ] || continue
      if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
      common_files+=("$f")
      # pam-auth-update regenerates every common-* file, not just common-auth,
      # so every one of them gets the same pre-edit copy install.sh takes
      # before any other login-critical write.
      backup_pam_file "$f"
    done

    # DEBIAN_FRONTEND=noninteractive on purpose. pam-auth-update refuses to
    # rewrite common-* files carrying local modifications it cannot reconcile
    # against /var/lib/pam, and asks about overriding at debconf's *high*
    # priority - i.e. it would stop this script with a whiptail dialog. With
    # the noninteractive frontend that question takes its default, which is
    # "don't override", so the refusal is a printed no-op instead. Caught
    # below and reported. --force is deliberately not used: it discards local
    # modifications to all four common-* files, which is not this installer's
    # call to make.
    RC=0
    sudo env DEBIAN_FRONTEND=noninteractive pam-auth-update --disable fprintd || RC=$?
    [ "$RC" = 0 ] || echo "pam-auth-update exited $RC." >&2

    if pam_shared_stack_is_sane_without_fprintd; then
      mkdir -p "$DATA_DIR"
      # Records that *this tool* disabled a profile that was enabled before.
      # uninstall.sh re-enables only on the strength of this file, so a user
      # who had fprintd disabled themselves never gets it switched back on.
      {
        echo "# written by install.sh at $RUN_TS: the 'fprintd' pam-auth-update"
        echo "# profile was enabled before this run and was disabled here, so the"
        echo "# attempt stack could get the sensor. uninstall.sh offers to undo it."
      } >"$DATA_DIR/$PAM_FPRINTD_PROFILE_MARKER"
      chmod 0644 "$DATA_DIR/$PAM_FPRINTD_PROFILE_MARKER"
      echo "Done. Backup: <file>.bak-$RUN_TS. Undo: pam-auth-update --enable fprintd"
    elif pam_fprintd_in_shared_stack; then
      # Refused, nothing written: the line is still there and the file is
      # otherwise untouched. Nothing to restore, but say what to do next.
      echo "pam-auth-update refused (local modifications in common-*); nothing" >&2
      echo "changed. Run 'sudo pam-auth-update' and untick 'Fingerprint" >&2
      echo "authentication', or add --force to discard those local edits." >&2
    else
      # It wrote something, and what came out has no fingerprint line *and* no
      # primary auth module - i.e. a stack nobody can log in through. Put the
      # pre-run copies straight back; this is the one step in this script that
      # could lock the machine out.
      echo "pam-auth-update left $PAM_SHARED_AUTH_STACK with no usable auth" >&2
      echo "module - restoring the pre-run copies of every common-* file." >&2
      for f in "${common_files[@]}"; do
        [ -f "$f.bak-$RUN_TS" ] || continue
        sudo cp "$f.bak-$RUN_TS" "$f"
        echo "Restored $f" >&2
      done
      echo "Check $PAM_SHARED_AUTH_STACK before logging out." >&2
    fi
  fi
}

# Prints what disabling the fprintd profile costs on this machine and asks the
# question that leads to disable_fprintd_profile. Asked from the same two
# places, so the cost is printed at both, right above the question: it
# defaults to yes like every prompt here, and at the end-of-run check nothing
# else had printed it. Every word of it is read off this machine's files - a
# fixed "sudo keeps it" was wrong on the Ubuntu that ships a /etc/pam.d/sudo
# with no fingerprint line of its own (GitHub issue #19), and a fixed "GDM
# keeps it" sat right in front of a list naming gdm-password.
#
# $@ are the fingerprint-only stacks that keep fingerprint: the ones carrying
# the attempt stack, or about to.
fprintd_conflict_offer() {
  local losers=() prompts
  mapfile -t losers < <(pam_fprintd_services_losing_fingerprint)
  prompts="$(pam_fprintd_shared_stack_prompts)"
  if [ "${#losers[@]}" -gt 0 ]; then
    echo "Cost: ${#losers[@]} services fall back to the password${prompts:+, $prompts prompts among them}."
    [ "$#" -eq 0 ] || echo "Fingerprint stays in ${*##*/}, which gets the extra attempts."
    echo "All ${#losers[@]}: ${losers[*]##*/}"
  fi
  confirm "$(pam_fprintd_conflict_question "$prompts" "${#losers[@]}")"
}

# Whether the user has a finger enrolled, asked of fprintd once per run. Two
# questions want the answer, polkit's and the power-button LED's, and each
# fprintd-list starts fprintd and can take seconds. Nothing in a run changes
# the answer.
FINGER_ENROLLED=""
user_has_enrolled_finger() {
  if [ -z "$FINGER_ENROLLED" ]; then
    if fprintd_user_has_enrolled_finger "$USER"; then FINGER_ENROLLED=yes; else FINGER_ENROLLED=no; fi
  fi
  [ "$FINGER_ENROLLED" = yes ]
}

# Succeeds, with POLKIT_STACK set to polkit's file, when the question below is
# worth asking: pam_fprintd knows the line's options, polkit's file has the
# shape the line goes into, and you have a finger enrolled. The caller has
# already made sure polkit has no fingerprint from the shared stack. Asked
# from the same two places as fprintd_conflict_offer(), so one rule.
polkit_fprintd_offerable() {
  pam_fprintd_supports_attempt_options || return 1
  POLKIT_STACK="$(pam_polkit_fprintd_target)" || return 1
  user_has_enrolled_finger
}

# Asks whether polkit's prompts get a fingerprint line of their own, and
# succeeds when the answer is to add it. Unlike every other question here,
# "yes" leaves things as they are: the line adds a way to approve admin
# actions, so Enter must not be what adds it (the repo owner's call,
# 2026-10-21). It is still [Y/n], so a run stays Enter-through-able, and the
# security cost is in the text right above it.
#
# $1 is the file libpam reads for polkit; $2 is true when this run is what
# takes polkit's fingerprint away.
polkit_fprintd_offer() {
  local target="$1" losing="$2"
  if [ "$losing" = true ]; then
    echo "polkit prompts (App Center and snap installs, other admin actions) lose"
    echo "fingerprint with that. A line of their own in /etc/pam.d/polkit-1 would"
    echo "keep it for them without bringing the race back: GDM never reads that file."
  else
    echo "Optional: polkit prompts (App Center and snap installs, other admin"
    echo "actions) take no fingerprint here. A line of their own in"
    echo "/etc/pam.d/polkit-1 would let them, without touching the lock screen."
  fi
  echo "Security: with it, an enrolled finger alone approves any of them,"
  echo "installing software and other root-level changes included."
  if [ "$target" != /etc/pam.d/polkit-1 ]; then
    echo "And /etc/pam.d/polkit-1 would be a copy of $target that replaces it"
    echo "for good: polkit's updates to that file stop reaching you. README.md."
  fi
  declines "Keep polkit prompts password-only?"
}

# Adds PAM_POLKIT_FPRINTD_LINE to polkit's file: the write behind a "no" to
# polkit_fprintd_offer(). A function for the reason disable_fprintd_profile()
# is one - the planned step and the end-of-run check both call it. Where
# libpam reads polkit from the vendor directory, /etc/pam.d/polkit-1 is
# created as a copy carrying the line; where the release ships that file
# itself (Ubuntu 22.04), it is edited in place, backed up.
polkit_fprintd_add() {
  local dst=/etc/pam.d/polkit-1 target rewritten how
  echo "-- Fingerprint for polkit --"
  # Re-checked against what is on disk now, as every write here is: the
  # package install since the plan can have rewritten polkit's file, or run
  # pam-auth-update and put the profile back - and with the shared stack's
  # line back, a line of polkit's own asks for the finger twice.
  if pam_fprintd_in_shared_stack; then
    echo "pam_fprintd.so is in $PAM_SHARED_AUTH_STACK, which polkit reads already -"
    echo "a line of its own would ask for the finger twice. Left alone."
    return 0
  fi
  if ! target="$(pam_polkit_fprintd_target)"; then
    echo "polkit's PAM file changed since the plan was printed and no longer" >&2
    echo "qualifies - left untouched. Re-run to reconsider it." >&2
    return 0
  fi
  rewritten="$(mktemp)"
  pam_polkit_fprintd_line_add <"$target" >"$rewritten"
  # Every admin prompt on the machine goes through this file, so refuse
  # anything that is not the same file plus exactly the one line. `awk 1`
  # ends a last line that had no newline, as the filter does.
  if [ "$(grep -cxF "$PAM_POLKIT_FPRINTD_LINE" "$rewritten")" != 1 ] \
    || ! pam_polkit_fprintd_line_remove <"$rewritten" | cmp -s - <(awk 1 "$target"); then
    echo "Unexpected result adding the line to $target - left it untouched." >&2
    rm -f "$rewritten"
    return 0
  fi
  if [ "$target" = "$dst" ]; then
    pam_file_write "$dst" "$rewritten"
    how=edited
  elif [ -e "$dst" ]; then
    # pam_polkit_fprintd_target() would have named it, so it appeared since
    echo "$dst appeared while this ran - left untouched. Re-run to reconsider it." >&2
    rm -f "$rewritten"
    return 0
  else
    # install, not cp: the temporary file is 0600, and a polkit file only
    # root can read would be one this tool's own scans count as unreadable
    sudo install -o root -g root -m 0644 "$rewritten" "$dst"
    how=copied
  fi
  rm -f "$rewritten"
  if [ "$(pam_config_file "$PAM_POLKIT_SERVICE")" != "$dst" ] \
    || [ "$(grep -cxF "$PAM_POLKIT_FPRINTD_LINE" "$dst")" != 1 ]; then
    echo "$dst does not read back as written - check it before the next admin prompt." >&2
    return 0
  fi
  mkdir -p "$DATA_DIR"
  # What lets uninstall.sh take the line out, and tells it whether the whole
  # file is this tool's copy. See bin/lib.sh, PAM_POLKIT_FPRINTD_MARKER.
  {
    echo "# written by install.sh at $RUN_TS: it added"
    echo "#   $PAM_POLKIT_FPRINTD_LINE"
    echo "# to $dst. uninstall.sh offers to take it out again."
    echo "$how"
  } >"$DATA_DIR/$PAM_POLKIT_FPRINTD_MARKER"
  chmod 0644 "$DATA_DIR/$PAM_POLKIT_FPRINTD_MARKER"
  if [ "$how" = copied ]; then
    echo "Done: polkit now reads $dst. Undo: uninstall.sh, or sudo rm $dst"
  else
    echo "Done. Backup: $dst.bak-$RUN_TS. Undo: uninstall.sh, or delete the pam_fprintd line"
  fi
}


# Every prompt below defaults to yes, so a run with no terminal must not be
# allowed to answer them by hitting EOF. read() failing counts as "no" in
# confirm() for that reason, but bail out up front anyway rather than
# half-running and then dying on "sudo: a terminal is required to
# authenticate" partway through.
if [ ! -t 0 ]; then
  echo "This script is interactive - run it directly from a terminal." >&2
  exit 1
fi

echo "== tpm-keyring-unlock installer =="
echo

if [ "$UPGRADE" = true ]; then
  # An upgrade is of an install that exists. Without a sealed secret there is
  # nothing to keep, and the run would be a first install by another name.
  # Asked before the checkout moves: refusing after it had would leave the
  # checkout switched for a run that then did nothing (review, 2026-11-16).
  if [ ! -f "$DATA_DIR/seal.priv" ]; then
    echo "Nothing to upgrade for $USER: no sealed secret in $DATA_DIR." >&2
    echo "Run the installer without --upgrade to install." >&2
    exit 1
  fi
  if [ -z "${TPM_KEYRING_UPGRADE_REEXEC:-}" ]; then
    upgrade_checkout
    echo
  fi
fi

# --- 0. hard requirements - checked before touching anything, including
# before installing dependencies, so a machine that can't use this tool
# finds out immediately instead of after a sudo package install -----------
[ -e /dev/tpmrm0 ] || {
  echo "No /dev/tpmrm0 - is TPM 2.0 enabled in BIOS/UEFI?" >&2
  exit 1
}
require_secure_boot

# --- 1. plan - figure out everything this run would need to do, without
# changing anything yet, so we can ask for approval exactly once instead of
# interrupting partway through with one y/N per step. ---------------------

# 1a. missing packages
missing=()
command -v tpm2_createprimary >/dev/null || missing+=(tpm2-tools)
command -v gcc >/dev/null || missing+=(gcc)
[ -f /usr/include/security/pam_modules.h ] || missing+=(pam-dev)

# Looked up whether or not anything is missing yet: the power-button LED
# question in 1h can add gdbus to the list.
PKG_MGR=""
for m in apt dnf pacman zypper; do
  if command -v "$m" >/dev/null; then
    PKG_MGR="$m"
    break
  fi
done
PKGS=()
if [ "${#missing[@]}" -gt 0 ]; then
  # Package names differ across distros; pam-dev is a placeholder above,
  # translated per package manager below. gcc's placeholder stays literal
  # everywhere except Arch, where it comes from the base-devel group.
  case "$PKG_MGR" in
    apt)
      for m in "${missing[@]}"; do [ "$m" = pam-dev ] && PKGS+=(libpam0g-dev) || PKGS+=("$m"); done
      ;;
    dnf)
      for m in "${missing[@]}"; do [ "$m" = pam-dev ] && PKGS+=(pam-devel) || PKGS+=("$m"); done
      ;;
    pacman)
      for m in "${missing[@]}"; do case "$m" in gcc) PKGS+=(base-devel);; pam-dev) PKGS+=(pam);; *) PKGS+=("$m");; esac; done
      ;;
    zypper)
      for m in "${missing[@]}"; do case "$m" in pam-dev) PKGS+=(pam-devel);; tpm2-tools) PKGS+=(tpm2.0-tools);; *) PKGS+=("$m");; esac; done
      ;;
    *)
      echo "Missing: ${missing[*]}" >&2
      echo "No apt/dnf/pacman/zypper found - install tpm2-tools, gcc and the PAM" >&2
      echo "headers (security/pam_modules.h) yourself, then re-run." >&2
      exit 1
      ;;
  esac
fi

# 1b. tss group (passwordless TPM access)
TSS_GROUP_PRESENT=false
NEED_TSS_ADD=false
if getent group tss >/dev/null; then
  TSS_GROUP_PRESENT=true
  groups "$USER" | grep -qw tss || NEED_TSS_ADD=true
else
  echo "No 'tss' group here - TPM access must come from somewhere else."
  echo
fi

# 1c. seal vs. re-seal (with --upgrade, a sealed secret is there: checked
# before anything else)
RESEAL=false
[ -f "$DATA_DIR/seal.priv" ] && RESEAL=true

# 1d. login PAM stacks that need the helper wired in - and every stack that
# carries it already, keyring line or not. One whose keyring line was taken
# out by hand after an earlier run wired it used to fall out of this list, so
# its re-check never ran and our line stayed ahead of whatever came after it,
# unvetted (review of PR #24). Now it is re-checked like the rest, and the
# check, which has no keyring line to anchor on, plans our line's removal.
mapfile -t candidates < <(grep -lE "$PAM_KEYRING_AUTH_RE|pam_tpm_keyring_authtok\.so" \
  /etc/pam.d/* 2>/dev/null | grep -vE "$PAM_NON_SERVICE_RE")
targets=()
# Stacks the insertion check refuses. Our module sets PAM_AUTHTOK from the TPM
# before anyone has authenticated, so whatever runs after it has to be
# something that cannot turn that token into a login. Since 2026-09-26 that
# means a short list of vetted modules, with everything else - an unknown
# module, a line the check does not read, an include it cannot follow -
# refused. Collected separately and reported with the reason, never patched.
# See bin/lib.sh's pam_auth_insertion_point_is_safe and JOURNAL.md,
# 2026-09-15 and 2026-09-26.
unsafe_targets=()
# The reason for each refusal, keyed by file, printed with the plan.
declare -A refusal_reason=()
# Stacks an earlier run wired that the same check refuses today. That is
# possible because the check has been wrong in the permissive direction
# before - until 2026-09-26 it missed an include resolved in /usr/lib/pam.d, a
# comment after an include, keyword case and absolute module paths - and a
# stack wired under an old verdict used to be skipped here as "already wired
# in", never looked at again. Our line sits above the keyring line, so the
# check gives the same answer with it in place as without it. One that fails
# gets our line taken back out, as a planned and backed-up step. See
# JOURNAL.md, 2026-09-26 (review of PR #20).
unsafe_wired=()
# Whether a stack an earlier run wired still passes: nothing to do to it, but
# it makes the SELinux step below worth asking about.
WIRED_OK=false
for c in "${candidates[@]}"; do
  if grep -q pam_tpm_keyring_authtok.so "$c"; then
    if ! pam_wired_stack_is_safe "$c"; then
      unsafe_wired+=("$c")
      refusal_reason["$c"]="$PAM_INSERTION_REFUSAL"
    else
      WIRED_OK=true
    fi
    continue
  fi
  if pam_auth_insertion_point_is_safe "$c"; then
    targets+=("$c")
  else
    unsafe_targets+=("$c")
    refusal_reason["$c"]="$PAM_INSERTION_REFUSAL"
  fi
done

# 1d'. gdm-fingerprint with no keyring line at all, which is how Fedora ships
# it (GitHub issue #23). The grep above never matched it, so until now it was
# passed over without a word, and fingerprint logins kept asking for the
# keyring password. It is the one stack this tool exists for, so it is either
# planned here - the keyring lines added along with ours, where gdm-password
# has them, and unable to vote - or listed below with the reason it is not.
# One that carries our line already is the re-check's, above. See bin/lib.sh,
# pam_keyring_lines_can_be_added().
keyring_add_targets=()
FINGERPRINT_STACK="/etc/pam.d/$PAM_FINGERPRINT_SERVICE"
# Where the add path reads the stack from: FINGERPRINT_STACK itself, or the
# vendor file a copy of it would be made of (below). Empty when neither
# qualifies.
FINGERPRINT_ADD_SOURCE=""
# Set when the plan creates FINGERPRINT_STACK as a copy of this vendor file.
FINGERPRINT_COPY_FROM=""
# The keyring module the added lines name (bin/lib.sh, pam_keyring_module_pick).
PLANNED_KEYRING_MODULE=""
KEYRING_MODULE_DIR="$(find_pam_module_dir || true)"
if [ -f "$FINGERPRINT_STACK" ] && ! grep -qE "$PAM_KEYRING_AUTH_RE" "$FINGERPRINT_STACK" \
  && ! grep -q pam_tpm_keyring_authtok.so "$FINGERPRINT_STACK"; then
  FINGERPRINT_ADD_SOURCE="$FINGERPRINT_STACK"
elif FINGERPRINT_VENDOR="$(pam_fingerprint_vendor_stack /etc/pam.d)" \
  && ! grep -qE "$PAM_KEYRING_AUTH_RE" "$FINGERPRINT_VENDOR" \
  && ! grep -q pam_tpm_keyring_authtok.so "$FINGERPRINT_VENDOR"; then
  # Fedora 45: gdm ships gdm-fingerprint in /usr/lib/pam.d only, and an
  # upgrade from 44 left this tool's edited copy as a .rpmsave (GitHub issue
  # #31). bin/lib.sh, PAM_FINGERPRINT_COPY_MARKER.
  FINGERPRINT_ADD_SOURCE="$FINGERPRINT_VENDOR"
fi
if [ -n "$FINGERPRINT_ADD_SOURCE" ]; then
  # The lines name a keyring module, so one has to be there to name: a missing
  # module locks nobody out behind a control that cannot vote, but it is an
  # error logged at every fingerprint login, for a keyring nothing can unlock
  # anyway. And only the one that keeps this user's secrets: the token goes
  # nowhere it is not needed.
  if ! pam_keyring_module_pick "$KEYRING_MODULE_DIR"; then
    unsafe_targets+=("$FINGERPRINT_ADD_SOURCE")
    refusal_reason["$FINGERPRINT_ADD_SOURCE"]="$PAM_KEYRING_MODULE_REFUSAL"
  else
    PLANNED_KEYRING_MODULE="$PAM_KEYRING_MODULE_PICK"
    pam_keyring_module_use "$PLANNED_KEYRING_MODULE"
    if ! pam_keyring_lines_can_be_added "$FINGERPRINT_ADD_SOURCE"; then
      unsafe_targets+=("$FINGERPRINT_ADD_SOURCE")
      refusal_reason["$FINGERPRINT_ADD_SOURCE"]="$PAM_INSERTION_REFUSAL"
    elif [ "$FINGERPRINT_ADD_SOURCE" = "$FINGERPRINT_STACK" ]; then
      keyring_add_targets+=("$FINGERPRINT_STACK")
    else
      echo "Fingerprint logins go through $FINGERPRINT_ADD_SOURCE, and this"
      echo "tool edits /etc/pam.d only. It can create $FINGERPRINT_STACK as a copy"
      echo "of that file with the keyring lines added (pam_${PLANNED_KEYRING_MODULE}.so):"
      echo "libpam then reads the copy instead, for good - gdm's updates to that file"
      echo "stop reaching you until the copy is deleted. uninstall.sh deletes it while"
      echo "it is still the vendor file plus those lines. README.md, 'How it works'."
      if confirm "Create the copy?"; then
        FINGERPRINT_COPY_FROM="$FINGERPRINT_ADD_SOURCE"
        keyring_add_targets+=("$FINGERPRINT_STACK")
      else
        unsafe_targets+=("$FINGERPRINT_ADD_SOURCE")
        refusal_reason["$FINGERPRINT_ADD_SOURCE"]="libpam reads it from ${FINGERPRINT_ADD_SOURCE%/*}, and the copy in /etc/pam.d was declined"
      fi
      echo
    fi
  fi
fi

# A copy an earlier run made, whose original gdm has updated since, or which
# somebody has edited: it still shadows the vendor file, and keeps what it
# had. Said, not fixed - the difference may be somebody's own.
if [ -f "$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER" ] && [ -f "$FINGERPRINT_STACK" ] \
  && pam_keyring_lines_are_ours "$FINGERPRINT_STACK"; then
  FINGERPRINT_VENDOR="$(pam_config_file "$PAM_FINGERPRINT_SERVICE" /usr/lib/pam.d || true)"
  if [ -n "$FINGERPRINT_VENDOR" ] \
    && ! pam_fingerprint_copy_is_pristine "$FINGERPRINT_STACK" "$FINGERPRINT_VENDOR"; then
    echo "Note: $FINGERPRINT_STACK, the copy an earlier run made, no longer matches"
    echo "$FINGERPRINT_VENDOR apart from this tool's lines: gdm updated that file, or"
    echo "the copy was edited. libpam keeps reading the copy. To see what differs:"
    echo "  diff $FINGERPRINT_VENDOR $FINGERPRINT_STACK"
    echo "To take gdm's version: sudo rm $FINGERPRINT_STACK, then re-run this."
    echo
  fi
fi

# 1d''. Stacks libpam reads from the distribution's own directory,
# /usr/lib/pam.d: a keyring stack there, or gdm-fingerprint itself. This tool
# edits /etc/pam.d only, and every grep above reads nothing else, so such a
# stack was passed over in silence - the way issue #23 went unnoticed (review
# of PR #24). Wiring it means a copy in /etc/pam.d first, which then replaces
# the vendor file for good, package updates and all. That is the admin's call
# to make, as README's polkit recipe makes it, so it is listed with what to
# do rather than done - except gdm-fingerprint, which 1d' above offers to copy
# itself, and has listed already when it does not. See bin/lib.sh,
# pam_stacks_outside().
mapfile -t vendor_stacks < <(pam_stacks_outside /etc/pam.d)
for c in "${vendor_stacks[@]}"; do
  [ "$c" != "$FINGERPRINT_ADD_SOURCE" ] || continue
  unsafe_targets+=("$c")
  refusal_reason["$c"]="libpam reads it from ${c%/*}, and this tool edits /etc/pam.d only: copy it there, then re-run (README.md, 'How it works')"
done

# 1e. fingerprint stacks that drop the reader after one unlucky scan or one
# idle timeout. Both cases make pam_fprintd return PAM_AUTHINFO_UNAVAIL -
# "there is no such auth method here" rather than "that did not match" - and
# gnome-shell treats that as permanent: fingerprint is gone for the rest of
# the unlock prompt and only the password is left, with the sensor sitting
# right there working. pam_fprintd_harden() gives the stack extra attempts,
# each keeping the module's own idle deadline. Full chain, traced through
# gnome-shell's gdm/util.js and
# pam_fprintd's disassembly, in JOURNAL.md (2026-09-14).
UNLIMIT_FPRINTD=false
FPRINTD_STACK_PRESENT=false
fprintd_targets=()
fprintd_stacks_present=()
if pam_fprintd_supports_attempt_options; then
  for f in /etc/pam.d/*; do
    [ -f "$f" ] || continue
    if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
    if ! grep -qE "$PAM_FPRINTD_AUTH_RE" "$f"; then continue; fi
    # already in the target state - hardening it again would change nothing,
    # but it still means an attempt stack is in place, which is what decides
    # whether the shared-stack conflict in 1f below is worth raising at all
    if pam_fprintd_harden <"$f" | cmp -s - "$f"; then
      FPRINTD_STACK_PRESENT=true
      fprintd_stacks_present+=("$f")
      continue
    fi
    # the whole eligibility rule lives in bin/lib.sh, because step 3 below has
    # to apply the exact same one again just before it writes
    if ! pam_fprintd_stack_is_eligible "$f"; then continue; fi
    fprintd_targets+=("$f")
  done
fi

if [ "${#fprintd_targets[@]}" -gt 0 ]; then
  # The full account - why one bad scan kills the prompt, why max-tries=
  # doesn't cover it, why only fingerprint-only stacks qualify - is in
  # README.md and JOURNAL.md. Printing it here made every run a wall of text.
  echo "Optional: one bad scan or a 30s idle ends your fingerprint prompt for"
  echo "good. This gives it $PAM_FPRINTD_ATTEMPTS attempts, in ${fprintd_targets[*]##*/} (README.md)."
  if confirm "Let the reader try $PAM_FPRINTD_ATTEMPTS times per prompt instead of once?"; then
    UNLIMIT_FPRINTD=true
  else
    echo "Left as it is."
  fi
  echo
fi

# 1f. the shared auth stack racing the hardened one for the sensor. The
# attempt stack above is dead code while pam_fprintd is also in common-auth:
# gnome-shell opens gdm-password and gdm-fingerprint as two PAM conversations
# at once, both reach for the same reader, and gdm-password wins. Full
# measurement and reasoning in bin/lib.sh next to the predicates, and in
# JOURNAL.md, 2026-09-15.
FPRINTD_CONFLICT_FIX=false
if { [ "$UNLIMIT_FPRINTD" = true ] || [ "$FPRINTD_STACK_PRESENT" = true ]; } \
  && pam_fprintd_in_shared_stack; then
  # Same trade as above: the greeter race, the D-Bus round trip that decides
  # it, and why fingerprint cannot live in the shared stack are all in
  # README.md, 'Fingerprint for sudo'. Two lines here, not twenty.
  echo "It only gets the sensor if pam_fprintd.so leaves $PAM_SHARED_AUTH_STACK -"
  echo "the shared stack wins that race at the greeter. Why: README.md."

  if pam_auth_update_owns_fprintd; then
    # The prompts people meet (sudo, polkit) come first and the full list
    # last: it is long, mostly services that never prompt for a finger (cron,
    # cups, ppp), and leading with it makes the change look bigger than it is.
    fprintd_kept=("${fprintd_stacks_present[@]}")
    [ "$UNLIMIT_FPRINTD" = false ] || fprintd_kept+=("${fprintd_targets[@]}")
    if fprintd_conflict_offer "${fprintd_kept[@]}"; then
      FPRINTD_CONFLICT_FIX=true
    else
      echo "Left as it is - the extra tries will not reach the reader."
    fi
  else
    # Not pam-auth-update's line, so this tool has no supported way to remove
    # it and will not hand-edit a login-critical file it did not write.
    echo "Not a pam-auth-update line - remove it yourself, or the stack is inert."
  fi
  echo
fi

# 1f'. polkit's own fingerprint line. Whoever has polkit without a finger -
# because 1f is about to take it, or because the shared stack never had one -
# is asked whether polkit's prompts should get a line of their own, which the
# greeter race above never reads. Enter keeps polkit password-only. With the
# shared stack's line staying, polkit has a finger already and is not asked.
# See bin/lib.sh, PAM_POLKIT_FPRINTD_LINE, and JOURNAL.md, 2026-10-21.
POLKIT_FPRINTD_ADD=false
POLKIT_STACK=""
if { [ "$FPRINTD_CONFLICT_FIX" = true ] || ! pam_fprintd_in_shared_stack; } \
  && polkit_fprintd_offerable; then
  if polkit_fprintd_offer "$POLKIT_STACK" "$FPRINTD_CONFLICT_FIX"; then
    POLKIT_FPRINTD_ADD=true
  else
    echo "Left as it is."
  fi
  echo
fi

# 1g. SELinux. The helper runs in the domain of the PAM stack that starts it,
# which under GDM is xdm_t, and Fedora's policy does not let xdm_t open the
# TPM: every fingerprint login and unlock then fails to unseal, while this
# installer reports the stacks as wired (GitHub issue #23). The kernel is
# asked, not the module list - what matters is whether the access is allowed,
# whoever's policy allows it, and the kernel can answer that without root.
# Only asked when a stack is or will be wired: otherwise the helper never
# runs, and the policy has no reason to change. And only acted on once a
# stack really is wired, at the very end of step 3 - see there. See bin/lib.sh,
# selinux_domain_may_use_tpm().
SELINUX_FIX=false
SELINUX_NOTE=()
if selinux_is_enabled \
  && { [ "${#targets[@]}" -gt 0 ] || [ "${#keyring_add_targets[@]}" -gt 0 ] || [ "$WIRED_OK" = true ]; }; then
  SELINUX_RC=0
  selinux_domain_may_use_tpm || SELINUX_RC=$?
  case "$SELINUX_RC" in
    0) ;;
    1)
      if command -v semodule >/dev/null 2>&1 && [ -f "$SELINUX_CIL" ]; then
        SELINUX_FIX=true
      else
        SELINUX_NOTE=("SELinux keeps GDM's logins (xdm_t) away from the TPM, and there is"
          "no semodule or no $SELINUX_MODULE_NAME.cil here to change that with. Until"
          "it changes, the keyring stays locked at GDM logins. README.md, 'SELinux'.")
      fi
      ;;
    *)
      # The kernel answers this only for a domain allowed to ask it
      # (security:compute_av), which a confined login need not be - so the
      # note names this login's domain rather than leaving it at "could not".
      SELF_DOMAIN="$(id -Z 2>/dev/null || true)"
      SELINUX_NOTE=("SELinux is on, and whether GDM's logins (xdm_t) may open the TPM"
        "could not be checked. Either the policy lacks a type it needs, or the"
        "kernel will not answer this login's domain (${SELF_DOMAIN:-unknown}): a confined"
        "login may not ask. If the keyring stays locked at GDM logins, README.md,"
        "'SELinux', says how to check by hand.")
      ;;
  esac
fi

# 1h. the power-button LED. Nothing to do with the keyring: a Framework laptop
# keeps the fingerprint reader in its power button, and nothing shows when the
# reader is waiting for a finger. Asked only on such a laptop, with that LED
# under the EC's control and a finger enrolled to wait for (the owner's call,
# 2026-11-15) - everyone else never sees the question. An install from an
# earlier run is brought up to date without asking again, as wired stacks are
# re-checked, and only when its files differ or the running watcher is older
# than the one on disk. See bin/lib.sh, framework_power_led() and
# led_service_install(), and README.md, "Power-button LED".
LED_STEP=""
if framework_power_led >/dev/null && user_has_enrolled_finger; then
  if LED_CONFLICT="$(led_install_conflict)"; then
    # A unit, rule, sysusers file, user or group by this tool's names that is
    # not this tool's: installing over it would take over what somebody else
    # set up, or run the service as somebody else. Said once, not asked about.
    echo "Not offering to blink the power button: $LED_CONFLICT."
    echo
  elif led_service_installed; then
    led_service_up_to_date || LED_STEP=refresh
  elif led_upstream_present; then
    # Two blinkers would fight over one LED.
    echo "The power button already blinks through $LED_UPSTREAM_UNIT - not"
    echo "offering a second blinker."
    echo
  else
    LED_GDBUS_PKG=""
    if ! command -v gdbus >/dev/null 2>&1; then
      case "$PKG_MGR" in
        apt) LED_GDBUS_PKG=libglib2.0-bin ;;
        dnf | pacman) LED_GDBUS_PKG=glib2 ;;
        zypper) LED_GDBUS_PKG=glib2-tools ;;
      esac
    fi
    if command -v gdbus >/dev/null 2>&1 || [ -n "$LED_GDBUS_PKG" ]; then
      echo "Optional: blink the power button's LED while the fingerprint reader in it"
      echo "waits for a finger - a small sandboxed service, no root (README.md)."
      if confirm "Blink the power button while the reader waits?"; then
        LED_STEP=install
        [ -z "$LED_GDBUS_PKG" ] || PKGS+=("$LED_GDBUS_PKG")
      else
        echo "Left as it is."
      fi
      echo
    fi
  fi
fi

# --- 2. print the full plan and ask for approval exactly once ------------
# Every path listed below is in the same directory, so the lists print as bare
# service names with the directory named once.
pam_names() {
  local p out=""
  for p in "$@"; do out="$out ${p##*/}"; done
  printf '%s' "${out# }"
}
echo "This installer will make the following changes:"
echo
n=1
if [ "${#PKGS[@]}" -gt 0 ]; then
  echo "  $n. Install via $PKG_MGR (needs sudo): ${PKGS[*]}"
  n=$((n + 1))
fi
if [ "$NEED_TSS_ADD" = true ]; then
  echo "  $n. Add $USER to 'tss' for TPM access (sudo); the rest of the run"
  echo "     continues inside 'sg tss', so no logout is needed."
  n=$((n + 1))
fi
# A machine whose secrets oo7 keeps (Fedora 45) may have no gnome-keyring
# units at all, and step 3 then masks nothing: the plan says so by leaving it
# out.
GK_UNITS=false
if systemctl --user list-unit-files 'gnome-keyring-daemon.*' 2>/dev/null | grep -q gnome-keyring-daemon; then
  GK_UNITS=true
fi
if [ "$DO_BUILD" = true ] && [ "$GK_UNITS" = true ]; then
  echo "  $n. Compile + install the PAM module and helper, and mask systemd's"
  echo "     eager gnome-keyring-daemon startup (sudo)."
  n=$((n + 1))
elif [ "$DO_BUILD" = true ]; then
  echo "  $n. Compile + install the PAM module and helper (sudo)."
  n=$((n + 1))
elif [ "$GK_UNITS" = true ]; then
  echo "  $n. Mask systemd's eager gnome-keyring-daemon startup."
  n=$((n + 1))
fi
if [ "$UPGRADE" = true ]; then
  echo "  $n. Keep your sealed secret if it still unseals with the updated helper"
  echo "     (checked with sudo, nothing shown); re-seal only if it does not."
elif [ "$RESEAL" = true ]; then
  echo "  $n. Re-seal (overwrite) the existing sealed secret at $DATA_DIR."
else
  echo "  $n. Seal your keyring password into the TPM."
fi
n=$((n + 1))
if [ "$UNLIMIT_FPRINTD" = true ]; then
  echo "  $n. Rewrite pam_fprintd.so into $PAM_FPRINTD_ATTEMPTS attempts (backed up) in"
  echo "     /etc/pam.d/$(pam_names "${fprintd_targets[@]}"), as:"
  pam_fprintd_harden <"${fprintd_targets[0]}" | grep -E "$PAM_FPRINTD_AUTH_RE" \
    | sed -E 's/\[success=([0-9]+).*default=die\]/[success=\1 ...die]/; s/\t/ /g; s/^/       /' 
  n=$((n + 1))
fi
if [ "$FPRINTD_CONFLICT_FIX" = true ]; then
  echo "  $n. Disable the 'fprintd' pam-auth-update profile, taking"
  echo "     pam_fprintd.so out of $PAM_SHARED_AUTH_STACK (common-* backed up)."
  n=$((n + 1))
fi
if [ "$POLKIT_FPRINTD_ADD" = true ]; then
  if [ "$POLKIT_STACK" = /etc/pam.d/polkit-1 ]; then
    echo "  $n. Give polkit prompts a fingerprint line of their own in"
    echo "     /etc/pam.d/polkit-1 (backed up):"
  else
    echo "  $n. Give polkit prompts a fingerprint line of their own: create"
    echo "     /etc/pam.d/polkit-1 as a copy of $POLKIT_STACK, which it then replaces:"
  fi
  # Printed from the file itself, so it shows the include the line lands above.
  pam_polkit_fprintd_line_add <"$POLKIT_STACK" | grep -A1 -xF "$PAM_POLKIT_FPRINTD_LINE" \
    | sed -E 's/[[:space:]]+/ /g; 1s/^/     + /; 2s/^/       /'
  n=$((n + 1))
fi
if [ "${#unsafe_wired[@]}" -gt 0 ]; then
  echo "  $n. Take the TPM helper back OUT of $(pam_names "${unsafe_wired[@]}") (backed up):"
  echo "     an earlier run wired it, and the check refuses it today:"
  for c in "${unsafe_wired[@]}"; do
    echo "       ${c##*/}: ${refusal_reason[$c]}"
    # The keyring lines an earlier run added along with ours go with it, back
    # to the copy taken before they were added - but only when that copy is
    # there to prove they were ours. Lines of the same shape somebody wrote
    # stay (bin/lib.sh, pam_keyring_exact_original).
    if [ "$c" = "$FINGERPRINT_STACK" ] && [ -f "$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER" ] \
      && pam_fingerprint_copy_is_pristine "$c" \
        "$(pam_config_file "$PAM_FINGERPRINT_SERVICE" /usr/lib/pam.d || echo /nonexistent)"; then
      echo "       (by deleting the copy of the vendor file an earlier run made there)"
    elif pam_keyring_exact_original "$c" >/dev/null; then
      echo "       (and the two keyring lines it added there, from the pre-install copy)"
    elif pam_keyring_lines_are_ours "$c"; then
      echo "       (its two keyring lines stay: no pre-install copy proves they are this tool's)"
    fi
  done
  n=$((n + 1))
fi
if [ "${#keyring_add_targets[@]}" -gt 0 ]; then
  # Printed from the file itself, so it shows where the lines land in it.
  for c in "${keyring_add_targets[@]}"; do
    if [ -n "$FINGERPRINT_COPY_FROM" ] && [ "$c" = "$FINGERPRINT_STACK" ]; then
      echo "  $n. Create $c as a copy of $FINGERPRINT_COPY_FROM, which it then"
      echo "     replaces, with the keyring lines it has none of and the TPM helper"
      echo "     between them. None of the three can vote, so the stack lets in"
      echo "     exactly whom it let in before:"
      pam_keyring_lines_preview "$FINGERPRINT_COPY_FROM"
    else
      echo "  $n. Give ${c##*/} the keyring lines it has none of, with the TPM helper"
      echo "     between them (backed up). None of the three can vote, so the stack"
      echo "     lets in exactly whom it let in before:"
      pam_keyring_lines_preview "$c"
    fi
    n=$((n + 1))
  done
fi
if [ "${#targets[@]}" -gt 0 ]; then
  # One 'optional' line above the existing keyring line, in each stack. The
  # diff is printed once rather than per file: it is the same two lines every
  # time, and repeating them per target was most of this plan's length.
  echo "  $n. Wire the TPM helper into these, in /etc/pam.d (all backed up):"
  echo "       $(pam_names "${targets[@]}")"
  echo "     + auth  optional  pam_tpm_keyring_authtok.so  <-- new, above the"
  echo "       auth  optional  pam_gnome_keyring.so         first existing keyring"
  echo "                       (or pam_oo7.so)              line"
  n=$((n + 1))
fi
# Last, because that is when it happens: only once a stack is wired, so a run
# that stops early, or ends with every stack refused, leaves the policy as it
# found it (review of PR #24).
if [ "$SELINUX_FIX" = true ]; then
  echo "  $n. Load the SELinux module $SELINUX_MODULE_NAME (sudo), once a stack is wired."
  echo "     GDM runs the helper as xdm_t, which may not open the TPM; this lets"
  echo "     every xdm_t process open it, not only the helper. README.md, 'SELinux'."
  n=$((n + 1))
fi
if [ "$LED_STEP" = install ]; then
  echo "  $n. Install $LED_NAME.service (sudo), which blinks the power button while"
  echo "     the reader waits: no root, sandboxed; a udev rule lets its group, and"
  echo "     nothing else, write that LED's trigger, brightness and colour."
  n=$((n + 1))
elif [ "$LED_STEP" = refresh ]; then
  echo "  $n. Update $LED_NAME.service, the power-button LED service an earlier run"
  echo "     installed, to this version's files (sudo)."
  n=$((n + 1))
fi
# Reported whether or not anything is being wired up: a refused stack is the
# one case where the tool declines to do what the user asked, so it must not
# be silent about it.
if [ "${#unsafe_targets[@]}" -gt 0 ]; then
  echo
  # Not only the vetting check any more: gdm-fingerprint can also be refused
  # for having no keyring line this tool may add (GitHub issue #23), so the
  # heading promises no more than "here is why".
  echo "  !! NOT wiring $(pam_names "${unsafe_targets[@]}"), each for the reason given:"
  for c in "${unsafe_targets[@]}"; do
    echo "       ${c##*/}: ${refusal_reason[$c]}"
  done
  echo "     Logins there work as before; only the keyring stays locked. README.md."
fi
if [ "${#SELINUX_NOTE[@]}" -gt 0 ]; then
  echo
  echo "  !! ${SELINUX_NOTE[0]}"
  for note_line in "${SELINUX_NOTE[@]:1}"; do echo "     $note_line"; done
fi
echo

if ! confirm "Proceed with all of the above?"; then
  echo "Nothing was changed. Re-run when ready."
  exit 0
fi
echo

# --- 3. execute, in order, with no further prompts ------------------------

if [ "${#PKGS[@]}" -gt 0 ]; then
  echo "-- Installing packages --"
  case "$PKG_MGR" in
    apt) sudo apt update && sudo apt install -y "${PKGS[@]}" ;;
    dnf) sudo dnf install -y "${PKGS[@]}" ;;
    pacman) sudo pacman -Sy --needed "${PKGS[@]}" ;;
    zypper) sudo zypper install -y "${PKGS[@]}" ;;
  esac
  echo
fi

if [ "$NEED_TSS_ADD" = true ]; then
  sudo usermod -aG tss "$USER"
  echo "Added $USER to 'tss'."
  echo
fi

# A new group only applies to new sessions, so the TPM steps below would fail
# in this one - that's what used to make this script stop here and ask for a
# logout and a second run. `sg` starts a shell that reads the group database
# fresh, so the run can simply continue inside it. Verified: it keeps the
# terminal (seal.sh still reads the password from the tty, never a pipe) and
# every supplementary group (so the sudo calls further down still work); only
# the primary group differs, which is why seal.sh sets explicit modes on the
# files it writes rather than trusting the umask.
USE_SG=false
if ! tpm2_pcrread "$PCR_BANK" >/dev/null 2>&1 \
  && command -v sg >/dev/null 2>&1 \
  && id -nG "$USER" 2>/dev/null | tr ' ' '\n' | grep -qx tss; then
  USE_SG=true
fi

tpm_run() {
  if [ "$USE_SG" = true ]; then
    sg tss -c "$(printf '%q ' "$@")"
  else
    "$@"
  fi
}

if ! tpm_run tpm2_pcrread "$PCR_BANK" >/dev/null 2>&1; then
  if [ "$NEED_TSS_ADD" = true ]; then
    echo "Added you to 'tss', but still can't read TPM PCRs and 'sg' didn't" >&2
    echo "work either. Log out, back in, and re-run - nothing else was done." >&2
  elif [ "$TSS_GROUP_PRESENT" = true ]; then
    echo "Can't read TPM PCRs though you're in 'tss' - log out, back in," >&2
    echo "then re-run." >&2
  else
    echo "Can't read TPM PCRs and there's no 'tss' group - check how your" >&2
    echo "distro grants /dev/tpmrm0 access." >&2
  fi
  exit 1
fi

if [ "$USE_SG" = true ]; then
  echo "Running the TPM steps inside 'sg tss'."
  echo
fi

PAM_MODULE_DIR="$(find_pam_module_dir || true)"
if [ -z "$PAM_MODULE_DIR" ]; then
  echo "Couldn't find the PAM module directory (no pam_unix.so). Locate it" >&2
  echo "(dpkg -L libpam-modules | grep pam_unix.so) and install" >&2
  echo "pam/pam_tpm_keyring_authtok.so there by hand." >&2
  exit 1
fi

if [ "$DO_BUILD" = true ]; then
  echo "-- Build + install --"
  gcc -Wall -Wextra -fPIC -shared \
    -o "$REPO_DIR/pam/pam_tpm_keyring_authtok.so" \
    "$REPO_DIR/pam/pam_tpm_keyring_authtok.c" -lpam

  sudo install -o root -g root -m 0700 \
    "$REPO_DIR/pam/tpm-keyring-unseal.sh" "$HELPER_DST"
  sudo install -o root -g root -m 0644 \
    "$REPO_DIR/pam/pam_tpm_keyring_authtok.so" \
    "$PAM_MODULE_DIR/pam_tpm_keyring_authtok.so"
else
  # Checked, not assumed: wiring a PAM stack to a module that is not there
  # would leave every login logging "module not found" on a file that cannot
  # be fixed without a working shell.
  missing_parts=()
  [ -f "$PAM_MODULE_DIR/pam_tpm_keyring_authtok.so" ] \
    || missing_parts+=("$PAM_MODULE_DIR/pam_tpm_keyring_authtok.so")
  [ -e "$HELPER_DST" ] || missing_parts+=("$HELPER_DST")
  if [ "${#missing_parts[@]}" -gt 0 ]; then
    echo "--no-build was given, but this is missing: ${missing_parts[*]}" >&2
    echo "Install the package properly, or run without --no-build." >&2
    exit 1
  fi
fi

echo
echo "-- Mask the eager keyring daemon units --"
if systemctl --user list-unit-files 'gnome-keyring-daemon.*' 2>/dev/null | grep -q gnome-keyring-daemon; then
  systemctl --user mask gnome-keyring-daemon.socket gnome-keyring-daemon.service
  echo "Masked. Undo: systemctl --user unmask gnome-keyring-daemon.{socket,service}"
else
  echo "No gnome-keyring-daemon.* user units - nothing to mask."
fi

echo
if [ "$UPGRADE" = true ]; then
  # Asked of the helper every login runs, just installed, as README's
  # troubleshooting asks it: as root, the secret into /dev/null, only the exit
  # status kept. Re-sealing needs the keyring password typed again, so it
  # happens only when keeping would not do: the secret no longer unseals, or
  # it predates the persisted primary that makes logins fast.
  echo "-- Sealed secret --"
  SEAL_REASON=""
  if [ ! -f "$DATA_DIR/primary.handle" ]; then
    SEAL_REASON="it was sealed before logins got the fast path (no primary.handle)"
  elif ! sudo "$HELPER_DST" "$USER" >/dev/null; then
    SEAL_REASON="it no longer unseals - a Secure Boot change moves PCR7, and the seal with it"
  fi
  if [ -z "$SEAL_REASON" ]; then
    # Unsealing proves the seal works, not that what it holds is still the
    # keyring password - nothing here can check that. A plain re-run asks
    # "Overwrite?", and Enter re-seals; --upgrade does not ask, so it says
    # when to (review, 2026-11-16).
    echo "It unseals through the updated helper - kept. Nothing to type."
    echo "Changed your keyring password since you sealed it? Then re-seal: $SEAL_SH"
  else
    echo "Re-sealing, because $SEAL_REASON."
    tpm_run "$SEAL_SH"
  fi
else
  if [ "$RESEAL" = true ]; then
    echo "-- Re-seal into the TPM --"
  else
    echo "-- Seal into the TPM --"
  fi
  tpm_run "$SEAL_SH"
fi

echo
if [ "$UNLIMIT_FPRINTD" = true ]; then
  echo "-- Fingerprint attempts --"
  rewritten_stacks=()
  for TARGET in "${fprintd_targets[@]}"; do
    # The plan was made before the package install above, and on some distros
    # that step regenerates /etc/pam.d files on its own (pam-auth-update out of
    # libpam-runtime's postinst, a gdm upgrade shipping its own
    # gdm-fingerprint). So prove eligibility again against what is on disk
    # right now: the invariant check below only proves the rewrite is faithful
    # to the current content, never that the current content is still a file
    # this tool may touch. A stack that has gained an `auth required
    # pam_unix.so` since passes every one of those checks, and writing it
    # would put an attempt stack into a shared stack. See JOURNAL.md,
    # 2026-09-15.
    if pam_fprintd_harden <"$TARGET" | cmp -s - "$TARGET"; then
      echo "${TARGET##*/}: already in the target state."
      continue
    fi
    if ! pam_fprintd_stack_is_eligible "$TARGET"; then
      echo "$TARGET changed since the plan was printed and no longer" >&2
      echo "qualifies - left untouched. Re-run to reconsider it." >&2
      continue
    fi
    REWRITTEN="$(mktemp)"
    pam_fprintd_harden <"$TARGET" >"$REWRITTEN"
    # Login-critical file, so refuse anything that isn't recognisably the same
    # file with only the fprintd auth lines changed: every other line byte for
    # byte identical, and exactly the expected number of attempt lines.
    if ! diff -q <(grep -vE "$PAM_FPRINTD_AUTH_RE" "$TARGET") \
        <(grep -vE "$PAM_FPRINTD_AUTH_RE" "$REWRITTEN") >/dev/null \
      || [ "$(grep -cE "$PAM_FPRINTD_AUTH_RE" "$REWRITTEN")" != "$PAM_FPRINTD_ATTEMPTS" ] \
      || [ "$(grep -cE "$PAM_FPRINTD_RETRY_LINE_RE" "$REWRITTEN")" != "$((PAM_FPRINTD_ATTEMPTS - 1))" ]; then
      echo "Unexpected result rewriting $TARGET - left it untouched." >&2
      rm -f "$REWRITTEN"
      continue
    fi
    pam_file_write "$TARGET" "$REWRITTEN"
    rm -f "$REWRITTEN"
    rewritten_stacks+=("$TARGET")
  done
  [ "${#rewritten_stacks[@]}" -eq 0 ] || echo "Rewritten: ${rewritten_stacks[*]##*/}"
  echo
fi

if [ "$FPRINTD_CONFLICT_FIX" = true ]; then
  disable_fprintd_profile
  echo
fi

if [ "$POLKIT_FPRINTD_ADD" = true ]; then
  polkit_fprintd_add
  echo
fi

echo "-- Login PAM stacks --"
wired_stacks=()
already_wired=()
unwired_stacks=()
if [ "${#candidates[@]}" -eq 0 ] && [ "${#keyring_add_targets[@]}" -eq 0 ]; then
  echo "No service in /etc/pam.d has an auth-phase keyring line -"
  echo "password logins are already fixed by the mask above. See README.md."
else
  for TARGET in "${candidates[@]}"; do
    # Same race the fprintd step above guards against: this list was built
    # before the package install, which can remove, rename or regenerate a
    # file under /etc/pam.d. Without the re-check a vanished target falls
    # straight through to backup_pam_file -> sudo cp on a missing path, which
    # under `set -e` aborts the run with nothing but cp's error, after the
    # fprintd edits are already written. See JOURNAL.md, 2026-09-15.
    if [ ! -f "$TARGET" ]; then
      echo "$TARGET is gone since the plan above was printed - left alone." >&2
      continue
    fi
    if grep -q pam_tpm_keyring_authtok.so "$TARGET"; then
      # Every wired stack is checked again here, not only the ones planned
      # for removal, keyring line or not: the package install above may have
      # rewritten a file that passed at plan time into one that does not, and
      # "already wired in" must not be said of a stack the check refuses.
      # Taking our line out cannot lock anyone out - it never votes - so this
      # is the uninstaller's edit, backed up the same way. One that was not in
      # the plan still gets asked about first.
      if pam_wired_stack_is_safe "$TARGET"; then
        echo "${TARGET##*/}: already wired in."
        already_wired+=("$TARGET")
        continue
      fi
      if [[ " ${unsafe_wired[*]} " != *" $TARGET "* ]]; then
        echo "!! ${TARGET##*/} changed since the plan was printed, and the check" >&2
        echo "   now refuses it: $PAM_INSERTION_REFUSAL" >&2
        if ! confirm "Take the TPM helper back out of ${TARGET##*/}?"; then
          echo "Left wired - re-run to reconsider it." >&2
          continue
        fi
      fi
      # The keyring lines an earlier run added along with ours (GitHub issue
      # #23) go too, but only when the copy taken right before they were added
      # proves they were ours - and then that copy goes back, exactly. Lines
      # of the same shape somebody wrote stay where they are (review of PR
      # #24). Neither the keyring lines nor ours can vote.
      ORIGINAL="$(pam_keyring_exact_original "$TARGET" || true)"
      # A copy of the vendor file this tool made goes altogether, back to the
      # vendor file - while it is still that file plus our lines.
      FINGERPRINT_VENDOR=""
      if [ "$TARGET" = "$FINGERPRINT_STACK" ] && [ -f "$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER" ]; then
        FINGERPRINT_VENDOR="$(pam_config_file "$PAM_FINGERPRINT_SERVICE" /usr/lib/pam.d || true)"
      fi
      if [ -n "$FINGERPRINT_VENDOR" ] \
        && pam_fingerprint_copy_is_pristine "$TARGET" "$FINGERPRINT_VENDOR"; then
        backup_pam_file "$TARGET"
        sudo rm -f "$TARGET"
        rm -f "$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER"
      elif [ -n "$ORIGINAL" ]; then
        pam_file_write "$TARGET" "$ORIGINAL"
      else
        backup_pam_file "$TARGET"
        sudo sed -i "$PAM_TPM_LINE_DELETE_SED" "$TARGET"
      fi
      unwired_stacks+=("$TARGET")
      continue
    fi
    if ! grep -qE "$PAM_KEYRING_AUTH_RE" "$TARGET"; then
      echo "$TARGET changed since the plan above was printed (no auth-phase" >&2
      echo "keyring line any more) - left untouched." >&2
      continue
    fi
    # Re-checked here, not just when the plan was built, for the same reason
    # the existence check above is: the package install between the two can
    # rewrite a file under /etc/pam.d. This is the check that must not be
    # skipped on a stale plan - getting it wrong writes a login bypass.
    if ! pam_auth_insertion_point_is_safe "$TARGET"; then
      echo "$TARGET is refused by the check now ($PAM_INSERTION_REFUSAL) -" >&2
      echo "left untouched." >&2
      continue
    fi
    backup_pam_file "$TARGET"
    pam_tpm_line_insert "$TARGET"
    wired_stacks+=("$TARGET")
  done
  for TARGET in "${keyring_add_targets[@]}"; do
    # Re-proved against what is on disk now, for the reason every stack above
    # is: the package install between the plan and this write can replace the
    # file, and a gdm upgrade ships its own gdm-fingerprint. That includes a
    # file that has gained a keyring line of its own since, which the check
    # refuses by name - and a machine whose keyring module has changed since.
    SOURCE="$TARGET"
    if [ -n "$FINGERPRINT_COPY_FROM" ] && [ "$TARGET" = "$FINGERPRINT_STACK" ]; then
      SOURCE="$FINGERPRINT_COPY_FROM"
      if [ "$(pam_fingerprint_vendor_stack /etc/pam.d || true)" != "$SOURCE" ]; then
        echo "$TARGET appeared, or libpam no longer reads $SOURCE, since the plan" >&2
        echo "was printed - no copy made. Re-run to reconsider it." >&2
        continue
      fi
    fi
    PAM_INSERTION_REFUSAL=""
    pam_keyring_module_pick "$KEYRING_MODULE_DIR" || true
    if [ "$PAM_KEYRING_MODULE_PICK" != "$PLANNED_KEYRING_MODULE" ]; then
      echo "The keyring module changed since the plan was printed (pam_$PLANNED_KEYRING_MODULE.so" >&2
      echo "then) - $TARGET left untouched. Re-run to reconsider it." >&2
      continue
    fi
    if [ ! -f "$SOURCE" ] || ! pam_keyring_lines_can_be_added "$SOURCE"; then
      echo "$SOURCE changed since the plan was printed${PAM_INSERTION_REFUSAL:+ ($PAM_INSERTION_REFUSAL)}" >&2
      echo "- left untouched. Re-run to reconsider it." >&2
      continue
    fi
    REWRITTEN="$(mktemp)"
    pam_keyring_lines_add <"$SOURCE" >"$REWRITTEN"
    # Login-critical file, so refuse anything that is not recognisably the
    # same file plus exactly our three lines: the round trip has to hold, and
    # taking them out has to give back every line of the original, in order.
    # `awk 1` ends a last line that had no newline, as the filter does.
    if ! pam_keyring_lines_are_ours "$REWRITTEN" \
      || ! pam_keyring_lines_remove <"$REWRITTEN" | cmp -s - <(awk 1 "$SOURCE"); then
      echo "Unexpected result adding the keyring lines to $SOURCE - left it untouched." >&2
      rm -f "$REWRITTEN"
      continue
    fi
    if [ "$SOURCE" = "$TARGET" ]; then
      pam_file_write "$TARGET" "$REWRITTEN"
      # A file that was already there is not this tool's copy, whatever a
      # marker left from an earlier one says.
      rm -f "$REWRITTEN" "$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER"
      wired_stacks+=("$TARGET")
      continue
    fi
    # The copy. install, not cp, for the reason polkit_fprintd_add() gives:
    # the temporary file is 0600, and a stack only root could read would fail
    # for the greeter. The new file takes /etc/pam.d's own SELinux label.
    sudo install -o root -g root -m 0644 "$REWRITTEN" "$TARGET"
    rm -f "$REWRITTEN"
    if [ "$(pam_config_file "$PAM_FINGERPRINT_SERVICE")" != "$TARGET" ] \
      || ! pam_fingerprint_copy_is_pristine "$TARGET" "$SOURCE"; then
      # Not left for the next login to find. The file did not exist a moment
      # ago, so deleting it is exactly the state before.
      sudo rm -f "$TARGET"
      echo "$TARGET did not read back as written - deleted again, so libpam" >&2
      echo "keeps reading $SOURCE." >&2
      continue
    fi
    mkdir -p "$DATA_DIR"
    # What lets uninstall.sh delete the copy again. See bin/lib.sh,
    # PAM_FINGERPRINT_COPY_MARKER.
    {
      echo "# written by install.sh at $RUN_TS: it created"
      echo "#   $TARGET"
      echo "# as a copy of $SOURCE with the TPM helper and the"
      echo "# pam_${PLANNED_KEYRING_MODULE}.so lines added. uninstall.sh offers to delete it."
      echo "$SOURCE"
    } >"$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER"
    chmod 0644 "$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER"
    echo "Created $TARGET from $SOURCE. Undo: uninstall.sh, or sudo rm $TARGET"
    wired_stacks+=("$TARGET")
  done
  [ "${#wired_stacks[@]}" -eq 0 ] || echo "Wired: ${wired_stacks[*]##*/}"
  [ "${#unwired_stacks[@]}" -eq 0 ] \
    || echo "Taken back out: ${unwired_stacks[*]##*/} (backups beside them, .bak-$RUN_TS)"
fi

# The SELinux module, last, and only once a stack is wired. It widens all of
# xdm_t, and was loaded before the seal and the PAM edits until the review of
# PR #24: a seal that failed (which ends the run here, under `set -e`), or a
# run whose every stack was refused at the moment of writing, left GDM able to
# open the TPM for no helper at all.
if [ "$SELINUX_FIX" = true ]; then
  echo
  echo "-- SELinux --"
  if [ "${#wired_stacks[@]}" -eq 0 ] && [ "${#already_wired[@]}" -eq 0 ]; then
    echo "No stack ended up wired, so $SELINUX_MODULE_NAME is not loaded: nothing here"
    echo "would use it."
  else
    # Not fatal either way: the PAM edits above are just as safe without it,
    # they only stay useless at GDM logins until the policy lets xdm_t
    # through. Asked of the kernel again afterwards rather than trusting
    # semodule's exit status, because that is the only answer the helper will
    # get.
    echo "Loading $SELINUX_MODULE_NAME (semodule rebuilds the policy; a few seconds)."
    if sudo semodule -i "$SELINUX_CIL" && selinux_domain_may_use_tpm; then
      echo "Loaded. Undo: sudo semodule -r $SELINUX_MODULE_NAME"
    else
      echo "xdm_t still may not open the TPM, so GDM logins will not unseal until" >&2
      echo "it can. See README.md, 'SELinux'." >&2
    fi
  fi
fi

# The power-button LED, after everything the keyring needs: it is independent
# of all of it, and a failure here rolls back to no LED service and leaves the
# run going.
if [ -n "$LED_STEP" ]; then
  echo
  led_service_install "$LED_STEP" || true
fi

echo
if [ "$UPGRADE" = true ]; then
  echo "Upgraded${TOOL_VERSION:+ to $TOOL_VERSION}. Log out and back in to test."
else
  echo "Log out and back in to test."
fi

# --- 4. did the fingerprint side actually end up able to work? -----------
# The attempt stack fails silently when it loses the sensor: it returns
# "reader unavailable" in under a second, GNOME falls back to the password,
# and what the user sees is indistinguishable from the bug it was installed to
# fix. That happened on the reporting machine - the installer asked, the answer
# was no, and the run still ended with "log out and back in to test", which
# reads as success. So the state on disk is checked here and said plainly. See
# JOURNAL.md, 2026-09-15.
fprintd_stack_installed=false
fprintd_installed_stacks=()
for f in /etc/pam.d/*; do
  [ -f "$f" ] || continue
  if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
  if grep -qE "$PAM_FPRINTD_RETRY_LINE_RE" "$f"; then
    fprintd_stack_installed=true
    fprintd_installed_stacks+=("$f")
  fi
done

if [ "$fprintd_stack_installed" = true ] && pam_fprintd_in_shared_stack; then
  echo
  echo "!! The attempt stack is inert: pam_fprintd.so is still in"
  echo "   $PAM_SHARED_AUTH_STACK and wins the race for the sensor."
  if [ "$FPRINTD_CONFLICT_FIX" = true ]; then
    # Already attempted this run and the line is still there, so the step
    # above printed why. Repeating the offer would just repeat the failure.
    echo "   The step earlier in this run could not remove it - see above."
  elif pam_auth_update_owns_fprintd; then
    echo "   Fix: sudo pam-auth-update --disable fprintd (undo: --enable)."
    if fprintd_conflict_offer "${fprintd_installed_stacks[@]}"; then
      disable_fprintd_profile
      pam_fprintd_in_shared_stack && echo "Still there - see above." || true
      # polkit has just lost its finger too, and 1f' did not ask about it:
      # at plan time the shared stack still gave it one.
      if ! pam_fprintd_in_shared_stack && polkit_fprintd_offerable; then
        echo
        if polkit_fprintd_offer "$POLKIT_STACK" true; then
          polkit_fprintd_add
        else
          echo "Left as it is."
        fi
      fi
    else
      echo "Left alone."
    fi
  else
    echo "   Not a pam-auth-update line - remove it yourself."
  fi

  # Re-checked, because the offer above may have just fixed it. Everything
  # else this installer does succeeded, but if the line is still there the
  # fingerprint stack it wrote provably cannot get the sensor - so say that
  # in the exit status too, not only in a paragraph somebody may scroll past.
  # "install.sh finished 0" must not mean "and the thing it installed does
  # nothing". Checked first that nothing keys off the status: no test, no
  # Makefile target and no CI job runs install.sh. See JOURNAL.md, 2026-09-15.
  if pam_fprintd_in_shared_stack; then
    echo "(exit 2: everything else is installed; the attempt stack stays inert)"
    exit 2
  fi
fi

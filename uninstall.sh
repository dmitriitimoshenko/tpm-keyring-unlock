#!/usr/bin/env bash
# Reverses install.sh. Safe to run even if only some steps were applied.
set -euo pipefail

DATA_DIR="$HOME/.local/share/tpm-keyring-unlock"
HELPER_DST="${TPM_KEYRING_HELPER:-/usr/local/sbin/tpm-keyring-unseal}"

# readlink -f and the two-layout fallback, for the same reason install.sh has
# them: an installed copy is reached through a symlink and keeps lib.sh flat
# beside itself rather than under bin/.
REPO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
LIB_SH="$REPO_DIR/bin/lib.sh"
[ -f "$LIB_SH" ] || LIB_SH="$REPO_DIR/lib.sh"
# shellcheck source=bin/lib.sh
source "$LIB_SH"

# --no-build: the module and the helper belong to a distribution package, so
# this script must not delete them - that is what `dnf remove` / `apt remove`
# is for, and deleting a packaged file behind the package manager's back
# leaves it convinced the file is still there.
KEEP_PACKAGED_FILES=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-build) KEEP_PACKAGED_FILES=true ;;
    -h | --help)
      echo "usage: ${0##*/} [--no-build]"
      echo "  --no-build  leave the packaged module and helper to the package manager"
      exit 0
      ;;
    *)
      echo "${0##*/}: unknown option '$1'" >&2
      exit 2
      ;;
  esac
  shift
done

# ONE prompt helper, and it defaults to yes. Every question in this script and
# in install.sh is [Y/n]: an empty answer accepts, so both can be run by
# holding Enter. That is a standing requirement from the repo owner, not a
# default that happened to end up this way - a [y/N] added later for a step
# that felt scarier breaks the property, because a run is only
# Enter-through-able if *every* prompt behaves the same. A step whose
# consequences need weighing says so in its own prompt text, right where it
# is asked, instead of hiding the warning in the default. A failed read (EOF,
# i.e. no terminal) is still a "no", so nothing here can be auto-approved by
# a pipe. See JOURNAL.md, 2026-09-14 and 2026-09-16.
confirm() {
  local prompt="$1"
  local ans
  read -rp "$prompt [Y/n] " ans || return 1
  [[ ! "$ans" =~ ^[Nn][Oo]?$ ]]
}

# One timestamp for the whole run, so a file touched by two different steps
# below gets exactly one backup, holding its pristine pre-run content - same
# rule install.sh follows, through the same bin/lib.sh backup_pam_file().
# Undoing an edit to a login-critical file is still an edit to a
# login-critical file, so it gets the same .bak-<timestamp> copy.
RUN_TS="$(date +%Y%m%d%H%M%S)"

# Every prompt below defaults to yes, so a run with no terminal must not be
# allowed to answer them by hitting EOF. read() failing counts as "no" in
# confirm() for that reason, but bail out up front anyway rather than
# half-running and then dying on "sudo: a terminal is required to
# authenticate" partway through.
if [ ! -t 0 ]; then
  echo "This script is interactive - run it directly from a terminal." >&2
  exit 1
fi

echo "== tpm-keyring-unlock uninstaller =="
echo

# Worked out once, up front, because the very first step below already
# affects other people: removing the PAM line from a shared service stops
# their keyring auto-unlocking just as surely as deleting the module does.
# Whoever is answering these prompts should know that before the first one,
# not after three of them. Best-effort and non-fatal - other users' data dirs
# are 0700, so this needs root, and a declined sudo just means we say less.
# Three outcomes, not two. "Nobody else uses this" and "could not find out"
# look identical if the scan's failure is swallowed, and they are not the
# same claim at all - the second one gets asserted to somebody about to take
# auto-unlock away from every account on the machine. The eviction step
# further down already distinguishes them; so does this.
OTHER_SEALED=""
OTHER_SCAN_OK=0
if command -v getent >/dev/null 2>&1; then
  if OTHER_SEALED="$(sudo bash -c '
         while IFS=: read -r u _ _ _ _ h _; do
           [ -n "$u" ] && [ -n "$h" ] || continue
           [ "$u" != "$1" ] || continue
           [ -f "$h/.local/share/tpm-keyring-unlock/seal.priv" ] || continue
           printf "%s\n" "$u"
         done < <(getent passwd)
       ' _ "$USER" 2>/dev/null)"; then
    OTHER_SCAN_OK=1
  else
    OTHER_SEALED=""
  fi
fi
if [ -n "$OTHER_SEALED" ]; then
  echo "Heads up: other users have sealed secrets on this machine -"
  echo "$OTHER_SEALED" | sed 's/^/  /'
  echo "The PAM lines, the module and the helper are shared by all of you."
  echo "Removing any of them stops their keyring auto-unlocking too, and they"
  echo "would need to re-install to get it back. Their sealed secrets and"
  echo "keyring passwords are untouched either way."
  echo
elif [ "$OTHER_SCAN_OK" -eq 0 ]; then
  echo "Heads up: couldn't check whether anyone else on this machine has a"
  echo "sealed secret (that needs root, and the check was declined or"
  echo "unavailable). The PAM lines, the module and the helper are shared by"
  echo "every user of this tool here, so removing them may stop someone"
  echo "else's keyring auto-unlocking. Their sealed secrets and keyring"
  echo "passwords are untouched either way."
  echo
fi

# --- 1. remove the PAM stack line ---------------------------------------
# Scans every /etc/pam.d/ service, not just ones named after fingerprints:
# install.sh patches any service with an auth-phase keyring line,
# pam_gnome_keyring.so or pam_oo7.so (gdm-password included, once system-wide
# fingerprint auth is on).
FINGERPRINT_MARKER="$DATA_DIR/$PAM_FINGERPRINT_COPY_MARKER"
for f in /etc/pam.d/*; do
  [ -f "$f" ] || continue
  if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
  if ! grep -q pam_tpm_keyring_authtok.so "$f"; then continue; fi
  # A gdm-fingerprint install.sh created as a copy of the vendor file (Fedora
  # 45; GitHub issue #31). While it is still that file plus the three lines,
  # deleting it is the whole undo: libpam reads the vendor file again. Once it
  # differs - gdm updated the vendor file, or somebody edited the copy - the
  # copy stays and only the three lines go, which the marker proves are this
  # tool's. See bin/lib.sh, PAM_FINGERPRINT_COPY_MARKER.
  if [ "$f" = "/etc/pam.d/$PAM_FINGERPRINT_SERVICE" ] && [ -f "$FINGERPRINT_MARKER" ] \
    && pam_keyring_lines_are_ours "$f"; then
    FINGERPRINT_VENDOR="$(pam_config_file "$PAM_FINGERPRINT_SERVICE" /usr/lib/pam.d || true)"
    if [ -n "$FINGERPRINT_VENDOR" ] && pam_fingerprint_copy_is_pristine "$f" "$FINGERPRINT_VENDOR"; then
      echo "install.sh created $f as a copy of $FINGERPRINT_VENDOR, with the TPM"
      echo "helper and two keyring lines added. It is unchanged since."
      if confirm "Delete the copy, so libpam reads $FINGERPRINT_VENDOR again?"; then
        backup_pam_file "$f"
        sudo rm -f "$f"
        rm -f "$FINGERPRINT_MARKER"
        echo "Deleted (backed up as $f.bak-$RUN_TS)."
      fi
      continue
    fi
    echo "install.sh created $f as a copy of ${FINGERPRINT_VENDOR:-the vendor file}, and"
    echo "without its three lines it no longer matches that file: gdm updated it, or"
    echo "somebody edited the copy. To see what differs:"
    echo "  diff ${FINGERPRINT_VENDOR:-/usr/lib/pam.d/$PAM_FINGERPRINT_SERVICE} $f"
    if confirm "Remove the three lines, and keep the copy?"; then
      REWRITTEN="$(mktemp)"
      pam_keyring_lines_remove <"$f" >"$REWRITTEN"
      pam_file_write "$f" "$REWRITTEN"
      rm -f "$REWRITTEN" "$FINGERPRINT_MARKER"
      echo "Removed (previous content backed up as $f.bak-$RUN_TS). Delete the copy"
      echo "yourself to have libpam read ${FINGERPRINT_VENDOR:-the vendor file} again."
    fi
    continue
  fi
  # A gdm-fingerprint that had no keyring line of its own got the keyring
  # lines from install.sh along with ours (Fedora's; GitHub issue #23). Those
  # are this tool's too, so they go as well - but only on proof: the copy
  # install.sh took right before it added them, which adding them turns into
  # this file byte for byte. That copy goes back, exact to the byte. Lines of
  # the same shape without it may be somebody's own, written from README, and
  # the shape alone cannot tell; they stay (review of PR #24).
  ORIGINAL="$(pam_keyring_exact_original "$f" || true)"
  if [ -n "$ORIGINAL" ]; then
    echo "Found the TPM helper in $f, with the two keyring lines install.sh"
    echo "added next to it - the file had none of its own."
    if confirm "Remove all three, back to the file as it was?"; then
      pam_file_write "$f" "$ORIGINAL"
      echo "Restored exactly, from $ORIGINAL"
      echo "Previous content backed up as $f.bak-$RUN_TS."
    fi
    continue
  fi
  echo "Found the injected line in $f"
  if KEYRING_MODULE="$(pam_keyring_lines_module "$f")"; then
    echo "The two pam_${KEYRING_MODULE}.so lines beside it match the ones install.sh"
    echo "adds, but no pre-install copy (.bak-*) proves this tool put them there,"
    echo "so they stay. They never vote; delete them by hand if you did not add"
    echo "them yourself."
  fi
  if confirm "Remove it?"; then
    backup_pam_file "$f"
    sudo sed -i "$PAM_TPM_LINE_DELETE_SED" "$f"
    echo "Removed (previous content backed up as $f.bak-$RUN_TS)."
  fi
done
# The copy's marker outlives nothing it could still claim: the copy deleted by
# hand or by the steps above, or our line gone from it.
if [ -f "$FINGERPRINT_MARKER" ] \
  && ! grep -qs pam_tpm_keyring_authtok.so "/etc/pam.d/$PAM_FINGERPRINT_SERVICE"; then
  rm -f "$FINGERPRINT_MARKER"
fi

# --- 1b. undo the fingerprint attempt-stack edit -------------------------
# Two ways back, best first:
#
#   exact     restore the .bak-<timestamp> copy install.sh took before it
#             edited the file - but only one that is provably the direct
#             ancestor of what's on disk now (see pam_fprintd_exact_original
#             below). This is the only path that brings back an explicit
#             timeout=/max-tries= the distro had set, since unharden has no
#             way to know what was there before.
#   defaults  failing that, strip the attempt lines and the options install.sh
#             set, leaving one pam_fprintd.so line on the module's own
#             defaults (30s idle, and one bad scan ends fingerprint for that
#             prompt - see JOURNAL.md, 2026-09-14).
#
# pam_fprintd_stack_is_generated() is the gate, not "unharden would change
# something": unharden strips max-tries=1, which Debian's pam-auth-update
# writes into common-auth itself, so the looser test offered to "restore" a
# shared stack install.sh refuses to touch by design. A file that carries our
# attempt lines but fails that gate has been edited since, so it gets a
# warning rather than a silent skip - it is the one case where the user walks
# away thinking everything is reverted when it isn't. See JOURNAL.md,
# 2026-09-15.

for f in /etc/pam.d/*; do
  [ -f "$f" ] || continue
  if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi

  HAS_ATTEMPTS=false
  if grep -qE "$PAM_FPRINTD_RETRY_LINE_RE" "$f"; then HAS_ATTEMPTS=true; fi
  # timeout=-1 is a *legacy* signature: versions of this tool before
  # 2026-09-15 put it on every attempt, and no distro ships it, so unlike
  # max-tries=1 (which Debian's own pam-auth-update writes into common-auth)
  # it cannot be confused with somebody else's config. Checked separately so
  # an older install whose attempt lines are gone but whose options are still
  # ours - a partial hand edit - is still offered, instead of being skipped in
  # silence with this tool's settings left on a login path.
  #
  # Current installs leave no such single-line signature, because max-tries=1
  # is all they set and that is genuinely ambiguous. Stated rather than
  # papered over: a current stack whose attempt lines someone deleted by hand
  # is not detected here. That leftover is also far milder than timeout=-1 was
  # - one scan per prompt, which is what the distro's own line does on a bad
  # scan anyway - and the attempt lines remain the reliable marker for every
  # file this tool actually wrote.
  HAS_OUR_OPTS=false
  if grep -qE "${PAM_FPRINTD_AUTH_RE}.*timeout=-1" "$f"; then HAS_OUR_OPTS=true; fi
  if [ "$HAS_ATTEMPTS" = false ] && [ "$HAS_OUR_OPTS" = false ]; then continue; fi

  if [ "$HAS_ATTEMPTS" = true ] && ! pam_fprintd_stack_is_generated "$f"; then
    echo "$f carries fingerprint attempt lines with this tool's marker" >&2
    echo "(authinfo_unavail=ignore), but the file is not what install.sh" >&2
    echo "would have written - either something edited it since, or it was" >&2
    echo "somebody's own retry stack all along. Left untouched rather than" >&2
    echo "guessed at." >&2
    if compgen -G "$f.bak-*" >/dev/null; then
      echo "There is a pre-install copy beside it, if it was ours:" >&2
      # shellcheck disable=SC2012
      ls -1 "$f".bak-* >&2
    fi
    echo >&2
    continue
  fi

  if [ "$HAS_ATTEMPTS" = true ]; then
    echo "Found install.sh's fingerprint attempt stack in $f"
  else
    echo "Found an older install.sh's timeout=-1 on the pam_fprintd.so line in $f"
    echo "(its attempt lines are already gone - only the options are left)"
  fi
  ORIGINAL="$(pam_fprintd_exact_original "$f" || true)"
  if [ -n "$ORIGINAL" ]; then
    PROMPT="Restore the original line exactly, from $(basename "$ORIGINAL")?"
  else
    PROMPT="Put it back to a single pam_fprintd.so line with module defaults?"
  fi
  if confirm "$PROMPT"; then
    if [ -n "$ORIGINAL" ]; then
      pam_file_write "$f" "$ORIGINAL"
      echo "Restored exactly, from $ORIGINAL"
      echo "(previous content backed up as $f.bak-$RUN_TS)."
      continue
    fi
    REWRITTEN="$(mktemp)"
    pam_fprintd_unharden <"$f" >"$REWRITTEN"
    # same invariant install.sh writes under: every non-fprintd line identical,
    # exactly one fprintd auth line left, no generated lines, no timeout=-1
    if diff -q <(grep -vE "$PAM_FPRINTD_AUTH_RE" "$f") \
        <(grep -vE "$PAM_FPRINTD_AUTH_RE" "$REWRITTEN") >/dev/null \
      && [ "$(grep -cE "$PAM_FPRINTD_AUTH_RE" "$REWRITTEN")" = 1 ] \
      && ! grep -qE "$PAM_FPRINTD_RETRY_LINE_RE" "$REWRITTEN" \
      && ! grep -qE "${PAM_FPRINTD_AUTH_RE}.*timeout=-1" "$REWRITTEN"; then
      pam_file_write "$f" "$REWRITTEN"
      echo "Restored to the module's defaults (no pre-install copy of this file"
      echo "was found, so an explicit timeout= it may have had is not back)."
      echo "Previous content backed up as $f.bak-$RUN_TS."
    else
      echo "Unexpected result rewriting $f - left it untouched." >&2
    fi
    rm -f "$REWRITTEN"
  fi
done

# --- 1b'. polkit's own fingerprint line ----------------------------------
# install.sh adds it when asked to, so polkit's prompts take a finger without
# the shared stack (bin/lib.sh, PAM_POLKIT_FPRINTD_LINE). Taken out on the
# strength of install.sh's marker only, like the profile below: the same line
# written by hand from README is somebody's own. Before the profile, so the
# services its question says would try the reader twice are counted without
# this line.
POLKIT_PAM=/etc/pam.d/polkit-1
POLKIT_MARKER="$DATA_DIR/$PAM_POLKIT_FPRINTD_MARKER"
if [ -f "$POLKIT_MARKER" ]; then
  if [ ! -f "$POLKIT_PAM" ] || ! grep -qxF "$PAM_POLKIT_FPRINTD_LINE" "$POLKIT_PAM"; then
    # Gone already, by hand or by a polkit upgrade: nothing left to claim.
    rm -f "$POLKIT_MARKER"
  else
    # Looked up, never read out of the marker: that lives in a directory this
    # account can write, and the path decides which file gets deleted.
    POLKIT_VENDOR="$(pam_config_file "$PAM_POLKIT_SERVICE" /usr/lib/pam.d || true)"
    echo "install.sh gave polkit prompts a fingerprint line of their own in $POLKIT_PAM."
    # The whole file goes only when it is provably install.sh's copy, nothing
    # changed since: without the line it is the vendor file byte for byte, so
    # deleting it changes nothing else about what libpam reads.
    if grep -qx copied "$POLKIT_MARKER" && [ -n "$POLKIT_VENDOR" ] \
      && pam_polkit_fprintd_line_remove <"$POLKIT_PAM" | cmp -s - <(awk 1 "$POLKIT_VENDOR"); then
      echo "It is install.sh's copy of $POLKIT_VENDOR plus that line, unchanged since."
      if confirm "Delete the copy, so polkit reads $POLKIT_VENDOR again and asks for the password?"; then
        backup_pam_file "$POLKIT_PAM"
        sudo rm -f "$POLKIT_PAM"
        rm -f "$POLKIT_MARKER"
        echo "Deleted (backed up as $POLKIT_PAM.bak-$RUN_TS)."
      fi
    else
      if grep -qx copied "$POLKIT_MARKER"; then
        echo "install.sh made it as a copy of ${POLKIT_VENDOR:-the vendor file}, and without the line"
        echo "it no longer matches that file - polkit updated it, or somebody edited"
        echo "this copy - so the copy stays and only the line goes. Compare them:"
        echo "  diff ${POLKIT_VENDOR:-/usr/lib/pam.d/polkit-1} $POLKIT_PAM"
      fi
      if confirm "Remove the line? polkit prompts go back to the password."; then
        REWRITTEN="$(mktemp)"
        pam_polkit_fprintd_line_remove <"$POLKIT_PAM" >"$REWRITTEN"
        pam_file_write "$POLKIT_PAM" "$REWRITTEN"
        rm -f "$REWRITTEN" "$POLKIT_MARKER"
        echo "Removed (previous content backed up as $POLKIT_PAM.bak-$RUN_TS)."
      fi
    fi
    echo
  fi
fi

# --- 1c. re-enable the fprintd pam-auth-update profile -------------------
# install.sh disables it so the fingerprint attempt stack can actually get the
# sensor (two PAM conversations, one reader - see bin/lib.sh and JOURNAL.md,
# 2026-09-15). Undo that here, but only on the strength of the marker file
# install.sh wrote: a machine where fingerprint was disabled by hand, or by
# something else, must not have it switched back on by this uninstaller. That
# is the same rule the attempt-stack restore above follows - only claim what
# this tool provably did.
if [ -f "$DATA_DIR/$PAM_FPRINTD_PROFILE_MARKER" ]; then
  if ! command -v pam-auth-update >/dev/null 2>&1; then
    echo "install.sh disabled the 'fprintd' pam-auth-update profile on this" >&2
    echo "machine, but pam-auth-update is gone - re-enable it yourself if you" >&2
    echo "want fingerprint back in $PAM_SHARED_AUTH_STACK." >&2
    echo >&2
  elif pam_fprintd_in_shared_stack; then
    # Already back (someone re-enabled it, or a package did). Nothing to do,
    # and the marker no longer describes reality, so drop it.
    rm -f "$DATA_DIR/$PAM_FPRINTD_PROFILE_MARKER"
  else
    # What re-enabling gives back is read off the files, the same way
    # install.sh words the cost of taking it away: on a stock Ubuntu that is
    # sudo as well as polkit (GitHub issue #19). A service that meanwhile got a
    # fingerprint line of its own - README's per-service recipe - would try
    # the reader twice, so that is said too rather than found out at a prompt.
    mapfile -t FPRINTD_REGAIN < <(pam_fprintd_services_losing_fingerprint)
    mapfile -t FPRINTD_TWICE < <(pam_fprintd_services_asking_twice)
    FPRINTD_PROMPTS="$(pam_fprintd_shared_stack_prompts)"
    echo "install.sh disabled the 'fprintd' pam-auth-update profile, which is"
    echo "what took pam_fprintd.so out of $PAM_SHARED_AUTH_STACK."
    echo "Re-enabling puts fingerprint back for ${#FPRINTD_REGAIN[@]} services${FPRINTD_PROMPTS:+, $FPRINTD_PROMPTS prompts among them}:"
    echo "  ${FPRINTD_REGAIN[*]##*/}"
    if [ "${#FPRINTD_TWICE[@]}" -gt 0 ]; then
      echo "These have a fingerprint line of their own as well, so they would try"
      echo "the reader twice before the password: ${FPRINTD_TWICE[*]##*/}"
    fi
    echo "It also puts back the race with the fingerprint attempt stack, if any"
    echo "of that is still installed."
    if confirm "Re-enable the 'fprintd' pam-auth-update profile?"; then
      for f in "$(dirname "$PAM_SHARED_AUTH_STACK")"/common-*; do
        [ -f "$f" ] || continue
        if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
        backup_pam_file "$f"
      done
      # Same noninteractive frontend install.sh uses, and for the same reason:
      # a refusal over local modifications should be a printed no-op, not a
      # debconf dialog in the middle of this script.
      RC=0
      sudo env DEBIAN_FRONTEND=noninteractive pam-auth-update --enable fprintd || RC=$?
      [ "$RC" = 0 ] || echo "pam-auth-update exited $RC." >&2
      if pam_fprintd_in_shared_stack; then
        rm -f "$DATA_DIR/$PAM_FPRINTD_PROFILE_MARKER"
        echo "Re-enabled (previous content backed up as <file>.bak-$RUN_TS)."
      else
        echo "pam-auth-update did not put the line back - it refuses to" >&2
        echo "rewrite common-* files carrying local modifications it can't" >&2
        echo "reconcile. Nothing was changed; run 'sudo pam-auth-update'" >&2
        echo "yourself and tick 'Fingerprint authentication'. Leaving the" >&2
        echo "marker in place so this is offered again." >&2
      fi
    fi
    echo
  fi
fi

# --- 2. remove installed module + helper --------------------------------
# Same candidate list install.sh picks the install directory from (shared
# via bin/lib.sh), just checking for our own module instead of pam_unix.so.
# Every copy, not the first: until the review of PR #24 the list put
# /lib/security ahead of /usr/lib64/security, so on a 64-bit Fedora or
# openSUSE with 32-bit PAM installed the module went into the 32-bit
# directory, and a re-install now puts it into the right one. A directory
# reached under two names (/lib is /usr/lib there) counts once.
found_modules=()
declare -A seen_module=()
for candidate in "${PAM_MODULE_DIR_CANDIDATES[@]}"; do
  [ -f "$candidate/pam_tpm_keyring_authtok.so" ] || continue
  real_module="$(readlink -f "$candidate/pam_tpm_keyring_authtok.so")"
  [ -z "${seen_module[$real_module]:-}" ] || continue
  seen_module["$real_module"]=1
  found_modules+=("$candidate/pam_tpm_keyring_authtok.so")
done
# The module and the helper are machine-wide, not this account's: every user
# who sealed here depends on them, and these were the only destructive steps
# in this script with no confirmation at all. Removing them takes keyring
# auto-unlock away from everyone on the box - a wider blast radius than the
# TPM handle eviction further down, which does ask. Same disclosure as there:
# name who else is relying on this before asking. See JOURNAL.md, 2026-09-15.
if [ "$KEEP_PACKAGED_FILES" = true ]; then
  echo
  echo "The PAM module and helper came from a package - remove it with your"
  echo "package manager if you want them gone."
elif [ "${#found_modules[@]}" -gt 0 ] || [ -f "$HELPER_DST" ]; then
  echo
  REMOVE_PROMPT="Remove the machine-wide PAM module and helper?"
  if [ -n "$OTHER_SEALED" ]; then
    echo "Reminder: these users still depend on the module and helper:"
    echo "$OTHER_SEALED" | sed 's/^/  /'
    # Enter accepts, here as everywhere else in this script, so the one case
    # where that costs someone other than the person answering has to say so
    # in the question itself rather than rely on the default to hold them
    # back. Reinstallable (run install.sh again), but not by them.
    REMOVE_PROMPT="Remove them anyway, taking keyring auto-unlock away from the users listed above?"
  elif [ "$OTHER_SCAN_OK" -eq 0 ]; then
    echo "The PAM module and helper are shared by every user of this tool on"
    echo "this machine, and it was not possible to check whether anyone else"
    echo "is still using them."
  else
    echo "The PAM module and helper are shared by every user of this tool on"
    echo "this machine. No other user's sealed secret was found, though a home"
    echo "that isn't mounted right now wouldn't show up."
  fi
  if confirm "$REMOVE_PROMPT"; then
    for found_module in "${found_modules[@]}"; do
      sudo rm -f "$found_module"
      echo "Removed $found_module"
    done
    if [ -f "$HELPER_DST" ]; then
      sudo rm -f "$HELPER_DST"
      echo "Removed $HELPER_DST"
    fi
  else
    echo "Left the PAM module and helper in place."
  fi
fi

# --- 2b. the SELinux policy module ----------------------------------------
# install.sh loads it so GDM's logins (domain xdm_t) may open the TPM -
# GitHub issue #23, bin/lib.sh. Machine-wide like the module and the helper,
# but the configure step's doing rather than a package's, so it is offered
# with or without --no-build. Looked up in the module store, not inferred from
# whether xdm_t may open the TPM: the distribution's policy, or an admin's own
# module, can grant the same access, and neither is this tool's to remove.
if command -v semodule >/dev/null 2>&1 && [ -d /var/lib/selinux ]; then
  # Captured, not piped into grep -q: under pipefail an early exit there can
  # read a loaded module as a missing one (see bin/lib.sh, _pam_logical_lines).
  SELINUX_MODULES="$(sudo semodule -l 2>/dev/null || true)"
  if grep -qx "$SELINUX_MODULE_NAME" <<<"$SELINUX_MODULES"; then
    echo
    SELINUX_PROMPT="Remove the SELinux module $SELINUX_MODULE_NAME? GDM logins lose the TPM again."
    # The same three cases as the module and the helper above: a scan that
    # could not run is said out loud, not answered as if nobody else were
    # here (review of PR #24).
    if [ -n "$OTHER_SEALED" ]; then
      echo "Reminder: these users' GDM logins reach the TPM through it too:"
      echo "$OTHER_SEALED" | sed 's/^/  /'
      SELINUX_PROMPT="Remove the SELinux module $SELINUX_MODULE_NAME anyway, taking GDM auto-unlock away from the users listed above?"
    elif [ "$OTHER_SCAN_OK" -eq 0 ]; then
      echo "The SELinux module lets the GDM logins of every user of this tool here"
      echo "reach the TPM, and it was not possible to check whether anyone else"
      echo "still relies on it."
      SELINUX_PROMPT="Remove the SELinux module $SELINUX_MODULE_NAME? GDM logins lose the TPM again, possibly other users' too."
    fi
    if confirm "$SELINUX_PROMPT"; then
      if sudo semodule -r "$SELINUX_MODULE_NAME"; then
        echo "Removed $SELINUX_MODULE_NAME."
      else
        echo "semodule -r $SELINUX_MODULE_NAME failed - left in place." >&2
      fi
    else
      echo "Left $SELINUX_MODULE_NAME loaded."
    fi
  fi
fi

# --- 2c. the power-button LED service -------------------------------------
# install.sh offers it on a Framework laptop (bin/lib.sh, framework_power_led).
# Its unit, udev rule and sysusers file each go only if they start with this
# tool's marker line; one by the same name without it is somebody else's, and
# stays (bin/lib.sh, led_service_remove). Offered while any of the three is
# this tool's, so a half-removed install is finished off. The watcher is
# deleted only where install.sh copied it, and only if it carries the marker:
# a package's copy is the package manager's, and another file at that path is
# somebody else's. A watcher left behind by a unit removed by hand goes too.
if led_service_installed || led_file_is_ours "$LED_RULE" || led_file_is_ours "$LED_SYSUSERS" \
  || { [ "$KEEP_PACKAGED_FILES" = false ] && led_watcher_is_ours "$LED_BIN_LOCAL" && [ ! -e "$LED_UNIT" ]; }; then
  echo
  if confirm "Remove the power-button LED service ($LED_NAME), which blinks the button while the reader waits?"; then
    led_service_remove
    if [ "$KEEP_PACKAGED_FILES" = false ] && led_watcher_is_ours "$LED_BIN_LOCAL"; then
      sudo rm -f "$LED_BIN_LOCAL"
    elif [ "$KEEP_PACKAGED_FILES" = false ] && [ -e "$LED_BIN_LOCAL" ]; then
      echo "$LED_BIN_LOCAL is not this tool's watcher - left alone."
    fi
    echo "Removed."
  else
    echo "Left $LED_NAME installed."
  fi
elif [ -e "$LED_UNIT" ]; then
  echo
  echo "$LED_UNIT does not start with this tool's marker line - left alone."
fi

# --- 3. unmask the systemd units ----------------------------------------
if systemctl --user is-enabled gnome-keyring-daemon.service 2>/dev/null | grep -q masked; then
  if confirm "Unmask gnome-keyring-daemon systemd units (restores the original,\npre-tpm-keyring-unlock behavior on this machine)?"; then
    systemctl --user unmask gnome-keyring-daemon.socket gnome-keyring-daemon.service
    echo "Unmasked."
  fi
fi

# --- 4. sealed secret + persisted TPM primary ---------------------------
# The primary key may live persisted in the TPM's own NV storage (see
# JOURNAL.md, 2026-08-16) rather than only as ephemeral state - evict it
# before wiping $DATA_DIR (which is what records the handle), so a leftover
# object doesn't sit in the TPM's limited persistent-object slots forever.
# Only present on installs that have re-sealed since that change; older
# sealed data never persisted anything, so there's nothing to evict.
#
# That object is MACHINE-WIDE, though, not this account's: bin/seal.sh
# persists it at one fixed handle every user of this tool shares. The TPM
# itself cannot say who still depends on it - a persistent object has no
# owner and no refcount - so the only available answer is to look for other
# users' recorded handles on disk, which needs root because those data dirs
# are 0700. See bin/lib.sh's tpm_primary_handle_dependents, GitHub issue #7
# and JOURNAL.md, 2026-09-15.
if [ -f "$DATA_DIR/primary.handle" ] && command -v tpm2_evictcontrol >/dev/null 2>&1; then
  PRIMARY_HANDLE="$(tr -d '[:space:]' <"$DATA_DIR/primary.handle" 2>/dev/null || true)"
  if ! tpm_handle_is_wellformed "$PRIMARY_HANDLE"; then
    echo "$DATA_DIR/primary.handle doesn't contain a TPM persistent handle." >&2
    echo "Not evicting anything on the strength of that." >&2
  else
    echo
    echo "-- checking whether other users still depend on $PRIMARY_HANDLE --"
    echo "(needs root: other users' data directories are 0700)"
    # Fail closed. Anything that stops this from producing a trustworthy
    # answer - sudo declined, getent unavailable, an unreadable home - has
    # to count as "somebody might", because the failure mode on the other
    # side is silently breaking someone else's login.
    #
    # $LIB_SH, the copy this script sourced, not bin/lib.sh: a packaged
    # deconfigure.sh has lib.sh flat beside it, so that path did not exist,
    # the scan failed every time and the eviction was never offered there
    # (found during the review of PR #24).
    if DEPENDENTS="$(sudo bash -c '
           set -euo pipefail
           source "$1"
           tpm_primary_handle_dependents "$2" "$3"
         ' _ "$LIB_SH" "$PRIMARY_HANDLE" "$USER")"; then
      SCAN_OK=1
    else
      SCAN_OK=0
      DEPENDENTS=""
    fi

    if [ "$SCAN_OK" -eq 0 ]; then
      echo "Couldn't check (sudo declined, or the user list is unavailable)." >&2
      echo "Not evicting $PRIMARY_HANDLE - it's shared machine-wide, and an" >&2
      echo "unchecked eviction can break other users' keyring unlock. If you're" >&2
      echo "sure nobody else uses this tool here:" >&2
      echo "  tpm2_evictcontrol -C o -c $PRIMARY_HANDLE" >&2
    elif [ -n "$DEPENDENTS" ]; then
      # Refuse outright rather than prompt. bin/seal.sh sets the precedent
      # for this exact shape: when it finds the handle occupied by an object
      # it didn't create, it refuses and prints the command for someone who
      # knows better, instead of asking a question whose consequences the
      # person answering can't see.
      echo "These users have sealed secrets under $PRIMARY_HANDLE too:" >&2
      echo "$DEPENDENTS" | sed 's/^/  /' >&2
      echo "Not evicting it. It's one shared object - taking it away would make" >&2
      echo "their next login fall back to recreating the primary (several seconds" >&2
      echo "slower) until each of them re-runs bin/seal.sh." >&2
      echo "If you really mean to, after they've re-sealed or moved on:" >&2
      echo "  tpm2_evictcontrol -C o -c $PRIMARY_HANDLE" >&2
    else
      echo "No other user's sealed secret names this handle."
      if confirm "Evict the TPM primary key at $PRIMARY_HANDLE? It is shared by every
user of this tool on this machine. Nobody else was found using it - though a
home that isn't mounted right now wouldn't show up. Anyone still holding one
keeps logging in, just several seconds slower, until they re-run bin/seal.sh."; then
        if tpm2_evictcontrol -C o -c "$PRIMARY_HANDLE" >/dev/null 2>&1; then
          echo "Evicted."
        else
          echo "Couldn't evict $PRIMARY_HANDLE (already gone, or TPM not reachable" >&2
          echo "right now) - continuing anyway." >&2
        fi
      else
        echo "Left $PRIMARY_HANDLE in place."
      fi
    fi
  fi
fi

if [ -d "$DATA_DIR" ]; then
  if confirm "Delete the TPM-sealed secret at $DATA_DIR?"; then
    rm -rf "$DATA_DIR"
    echo "Deleted."
  fi
fi

# --- 5. tss group membership ----------------------------------------------
# install.sh adds you to 'tss' for passwordless TPM access; mirror that here
# rather than leaving it permanently applied with no way back through this
# tool. Harmless to keep, but shouldn't require finding install.sh's source
# to know how to undo.
if getent group tss >/dev/null && groups "$USER" | grep -qw tss; then
  if confirm "Remove $USER from the 'tss' group (added by install.sh)?"; then
    sudo gpasswd -d "$USER" tss
    echo "Removed. Takes effect on your next login."
  fi
fi

echo
echo "Done. Note: your GNOME keyring password itself was never changed by"
echo "this tool, so nothing needs to be restored there."

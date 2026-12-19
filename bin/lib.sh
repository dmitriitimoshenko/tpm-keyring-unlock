#!/usr/bin/env bash
# Shared helpers sourced by install.sh, uninstall.sh, bin/seal.sh, and the
# test suite under test/. Not meant to be run directly - has no
# shebang-executable purpose of its own. Kept here rather than duplicated
# so install.sh/uninstall.sh/tests can't silently drift out of sync with
# each other on the logic that actually matters (which PAM lines get
# touched, which directory the module gets installed to).

# Candidate directories for the PAM modules directory (wherever pam_unix.so
# lives) across distros and architectures, the native one first.
#
# /usr/lib64/security comes before /lib/security and /usr/lib/security on
# purpose. On a 64-bit Fedora or openSUSE /lib is /usr/lib, and once a 32-bit
# PAM package is installed (pam.i686, pam-32bit) /usr/lib/security holds its
# 32-bit modules, which a 64-bit libpam never loads. Taken first, it sent the
# module where no login looks for it and had install.sh call gdm-fingerprint's
# pam_gnome_keyring.so "not installed". Arch's /usr/lib64 is a link to
# /usr/lib, so there it is the same directory as before. Review of PR #24.
PAM_MODULE_DIR_CANDIDATES=(
  /lib/x86_64-linux-gnu/security
  /usr/lib/x86_64-linux-gnu/security
  /lib/aarch64-linux-gnu/security
  /usr/lib/aarch64-linux-gnu/security
  /usr/lib64/security
  /lib/security
  /usr/lib/security
)

# Prints the first candidate directory that actually contains pam_unix.so,
# and returns success. Prints nothing and returns failure if none match.
find_pam_module_dir() {
  local candidate
  for candidate in "${PAM_MODULE_DIR_CANDIDATES[@]}"; do
    if [ -d "$candidate" ] && [ -f "$candidate/pam_unix.so" ]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

# Matches an auth-phase line invoking pam_gnome_keyring.so, with either a
# plain single-token control field (optional, required, ...) or a bracketed
# control expression ([success=ok default=ignore]) - the latter contains
# spaces, which a plain \S+ stops at and fails to match.
#
# The leading '-' is the pam.conf(5) "don't log if this module is missing"
# prefix, written as part of the type field: '-auth optional
# pam_gnome_keyring.so'. Debian-family display-manager stacks use it
# routinely (Ubuntu/Mint ship it in /etc/pam.d/lightdm and lightdm-greeter),
# and without allowing it here those files silently fail detection - the
# installer then patches whatever *other* service happens to match (e.g.
# cinnamon-screensaver) and reports success while the actual login stack
# stays unwired. It stays optional in the pattern, not mandatory, because
# GDM-based stacks write the same line without it.
PAM_GNOME_KEYRING_AUTH_RE='^\s*-?auth\s+(\S+|\[[^]]*\])\s+pam_gnome_keyring\.so'

# The keyring line our module goes above: pam_gnome_keyring.so or pam_oo7.so,
# the same two control syntaxes and the same optional dash. Fedora 45 replaced
# gnome-keyring with oo7 (pam_oo7 and oo7-daemon obsolete gnome-keyring-pam
# and gnome-keyring < 51), and its gdm stacks carry both modules, one line
# each, gnome-keyring's first:
#
#   -auth       optional      pam_gnome_keyring.so
#   -auth       optional      pam_oo7.so
#
# pam_oo7 0.7.3 takes PAM_AUTHTOK the way pam_gnome_keyring does: in auth it
# reads the item with pam_get_item (it never prompts and never checks it),
# keeps a copy with pam_set_data, and in open_session hands it to the user's
# oo7-daemon over a socket in the user's runtime directory, from a child that
# has dropped to the user's uid. GitHub issue #31; JOURNAL.md, 2026-12-19.
PAM_KEYRING_AUTH_RE='^\s*-?auth\s+(\S+|\[[^]]*\])\s+pam_(gnome_keyring|oo7)\.so'

# Any mention of a keyring module or this tool's own, in any phase, comments
# included: what makes a file "somebody's arrangement" to the add path, and a
# backup "keyring-free" to the provenance checks.
PAM_KEYRING_MENTION_RE='pam_gnome_keyring|pam_oo7|pam_tpm_keyring_authtok'

# /etc/pam.d/ holds more than services, and a /etc/pam.d/* glob picks all of
# it up like any other file: this tool's own .bak-<timestamp> copies sit right
# next to the files they back up, and the package managers leave .pacnew
# (Arch, routinely), .rpmnew/.rpmsave (Fedora, openSUSE) and
# .dpkg-old/.dpkg-dist/.ucf-old (Debian, Ubuntu) behind. None of them is a
# service - PAM only ever reads the file whose name matches the service being
# authenticated - but they all carry the same auth lines, so every detection
# loop here has to skip them. Without this, install.sh wires the module into
# its own backups and then backs *those* up on the next run
# (gdm-password.bak-1.bak-2), which is exactly how this was spotted. See
# JOURNAL.md, 2026-09-14 and 2026-09-15.
#
# Matched on "the basename contains a dot" rather than on a list of known
# suffixes: a real PAM service name has no dot in it - true for every service
# shipped by gdm, systemd, sudo, util-linux, shadow and the pam-configs
# machinery on all five distros the test suite covers - so this is both the
# simpler rule and the one that doesn't need extending for the next package
# manager's suffix. Anchored to the last path segment so the "pam.d" in the
# directory part can't match.
PAM_NON_SERVICE_RE='(^|/)[^/]*\.[^/]*$'

# Where libpam looks for a service file or an included one, in its own order:
# /etc/pam.d first, then /usr/lib/pam.d, where distributions ship defaults. A
# file in /etc/pam.d replaces the one of the same name below it outright - an
# override, not a merge. Ubuntu 26.04 ships polkit's service file only in
# /usr/lib/pam.d, so anything reading /etc/pam.d alone misses it, silently.
# See GitHub issue #19 and JOURNAL.md, 2026-09-25.
#
# Measured with pamtester in throwaway containers, not read off a manual:
# service files come from both directories on every libpam tried, and
# *includes* reach /usr/lib/pam.d on libpam 1.5.3 and later (Ubuntu 24.04 and
# 26.04, Fedora 44) but not on Debian 12's 1.5.2. Searching both is exact on
# the newer libpam and merely generous on the older one: a file it would not
# load gets inspected anyway.
#
# Colon-separated like PATH, so the tests can hand every predicate a fixture
# tree through the directory argument they already took - which is also why
# no directory on it can contain a colon. Not modelled: a libpam built with an
# extra vendor directory (openSUSE's /usr/etc/pam.d). A name that exists only
# there resolves to nothing here, and each caller says what it makes of that.
PAM_CONFIG_PATH="/etc/pam.d:/usr/lib/pam.d"

# Prints the file libpam would read for the service or include name $1: an
# absolute name as it stands, anything else from the first directory in $2
# (default PAM_CONFIG_PATH) that has it. Prints nothing and fails when none
# does.
pam_config_file() {
  local name="$1" path="${2:-$PAM_CONFIG_PATH}" dir dirs=()
  if [[ "$name" == /* ]]; then
    [ -e "$name" ] || return 1
    printf '%s\n' "$name"
    return 0
  fi
  IFS=: read -r -a dirs <<<"$path"
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    if [ -e "$dir/$name" ]; then
      printf '%s\n' "$dir/$name"
      return 0
    fi
  done
  return 1
}

# Exits with an explanatory message unless Secure Boot is verifiably on.
# This tool's entire security model rests on PCR7 (the Secure Boot state) -
# a seal made while Secure Boot is off is not a meaningful lock, so this
# check runs on both the install path and the standalone re-seal path
# (bin/seal.sh can be run on its own, without install.sh).
require_secure_boot() {
  if [ ! -d /sys/firmware/efi ]; then
    echo "This machine appears to have booted via legacy BIOS, not UEFI -" >&2
    echo "Secure Boot isn't available at all here, so PCR7 can't be a" >&2
    echo "meaningful lock. This tool needs UEFI with Secure Boot enabled." >&2
    exit 1
  fi

  local sb_var="/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
  local state=""

  if command -v mokutil >/dev/null 2>&1; then
    local out
    out="$(mokutil --sb-state 2>/dev/null || true)"
    if echo "$out" | grep -qi "SecureBoot enabled"; then
      state=on
    elif echo "$out" | grep -qi "SecureBoot disabled"; then
      state=off
    fi
  fi

  if [ -z "$state" ] && [ -r "$sb_var" ]; then
    local byte
    byte="$(od -An -tu1 -j4 -N1 "$sb_var" 2>/dev/null | tr -d ' ')"
    case "$byte" in
      1) state=on ;;
      0) state=off ;;
    esac
  fi

  case "$state" in
    on) return 0 ;;
    off)
      echo "Secure Boot is disabled. This tool seals your password against" >&2
      echo "PCR7 (the Secure Boot state) - with it off, the seal isn't a" >&2
      echo "meaningful lock. Enable Secure Boot in firmware/BIOS setup, then" >&2
      echo "re-run." >&2
      exit 1
      ;;
    *)
      echo "Couldn't determine Secure Boot state (no mokutil, and $sb_var" >&2
      echo "isn't readable). Install mokutil, or check your firmware/BIOS" >&2
      echo "setup directly, and confirm Secure Boot is on before continuing" >&2
      echo "- this tool can't verify it for you on this machine." >&2
      exit 1
      ;;
  esac
}

# Matches an auth-phase line invoking pam_fprintd.so, with the same two
# control-field syntaxes PAM_GNOME_KEYRING_AUTH_RE handles. Anchored to the
# auth phase on purpose: gdm-fingerprint also carries a *password*-phase
# pam_fprintd.so line (that one is fingerprint enrollment, not verification),
# and a verification timeout on it would mean nothing.
PAM_FPRINTD_AUTH_RE='^\s*-?auth\s+(\S+|\[[^]]*\])\s+pam_fprintd\.so'

# Auth-phase modules that can never, by themselves, let anyone in: pure
# gating/bookkeeping (nologin, succeed_if, faillock), secret-stashing that
# only ever runs behind a successful auth (gnome_keyring, kwallet, our own
# module), and fprintd itself. Used as a whitelist by
# pam_auth_is_fingerprint_only() - anything in an auth phase that is NOT on
# this list counts as another way into the account.
PAM_AUTH_PASSIVE_MODULE_RE='^pam_(fprintd|nologin|succeed_if|faillock|tally2?|deny|warn|cap|keyinit|env|localuser|debug|gnome_keyring|oo7|kwallet5?|tpm_keyring_authtok)\.so$'

# The only /etc/pam.d/ files that can be @include'd without dragging an
# auth-phase line in with them. Anything else included from an auth-carrying
# file is unknown territory, and pam_auth_is_fingerprint_only() refuses it
# rather than trying to follow the include.
PAM_AUTHLESS_INCLUDE_RE='^common-(account|session|session-noninteractive|password)$'

# Prints $1 the way libpam reads it, one logical config line per output line.
# Every predicate below reads through this rather than the file directly.
#
# Without it a second auth-phase module split across two physical lines is
# invisible to them - `auth \` on one line has no module token to look at, and
# the `    required  pam_unix.so` that follows does not start with "auth", so
# both are skipped and a shared stack reads as fingerprint-only. Exactly the
# hole the leading-dash form had. See JOURNAL.md, 2026-09-15.
#
# libpam's rules, each one measured with pamtester (JOURNAL.md, 2026-09-26) -
# a predicate that reads a line differently from libpam can call a stack safe
# in which libpam runs a password module:
#
# - A comment starts at the first `#` on a physical line, and is cut *before*
#   continuations are looked at: a backslash inside a comment, or in front of
#   one, continues nothing.
# - A backslash that ends a line, trailing blanks allowed, joins the next line
#   and stands for a space.
# - Blank and comment-only lines are skipped. One *inside* a continuation is
#   where libpam versions part ways: 1.5 carries the continuation on past it,
#   1.7 ends the logical line there. This prints the 1.7 reading and returns
#   2, so a safety check can refuse such a file rather than bet on either.
# - The type (auth, -auth, @include) and a plain control word (required,
#   include, substack, ...) are case-insensitive, so they come out in lower
#   case. A bracketed control stays as written: its values are case-sensitive,
#   and [SUCCESS=DONE] is not [success=done] to libpam.
#
# Returns 1, having printed nothing, when the file cannot be read to the end,
# so a caller that captures the output can tell "no lines" from "could not
# read". Returns 2, having printed the 1.7 reading, when the file has a
# continuation whose meaning depends on the libpam version: one that runs into
# a blank or comment line, or into the end of the file. No distro ships
# either. One pass decides both, so the rules cannot drift apart between two
# readers (review of PR #20).
#
# NEVER put this on the left of a pipe feeding `grep -q` (or anything else
# that exits early): this is a shell function writing one line at a time, so
# when the reader leaves first the writer dies of SIGPIPE, the pipeline's
# status becomes 141, and `set -o pipefail` - which install.sh sets - turns
# that into a failed predicate. The failure is a race against how much the
# writer got through before the reader matched, so the same file gets
# different verdicts on different calls, and the printed plan stops matching
# what gets wired. Feed the reader with `< <(_pam_logical_lines "$f")`
# instead: the process substitution's exit status is nobody's business but
# its own. See JOURNAL.md, 2026-09-16, and mtriam/tpm-keyring-unlock#1.
_pam_logical_lines() {
  # LC_ALL=C for the case fold: in a Turkish locale bash folds `I` to a
  # dotless `ı`, and `INCLUDE` would no longer read as `include` - libpam's
  # strcasecmp runs in the C locale (review of PR #20).
  local LC_ALL=C
  local f="$1" content raw="" line acc="" cont=0 ambiguous=0
  # read in one go, so that a read error (EIO, a file that vanishes) is a
  # failure here rather than an early, silent end of the loop below
  content="$(cat -- "$f" 2>/dev/null)" || return 1
  # Globs and expansions rather than regexes on the common path: this runs on
  # every line of every file each predicate reads, and a regex apiece made the
  # pipefail stability checks alone take over a minute.
  while IFS= read -r raw || [ -n "$raw" ]; do
    line="${raw#"${raw%%[![:space:]]*}"}"
    if [ -z "$line" ] || [ "${line:0:1}" = "#" ]; then
      if [ "$cont" = 1 ]; then
        _pam_print_logical_line "$acc"
        acc="" cont=0 ambiguous=1
      fi
      continue
    fi
    case "$raw" in
      *"#"*)
        line="$acc${raw%%#*}"
        ;;
      *\\*)
        if [[ "$raw" =~ ^(.*)\\[[:space:]]*$ ]]; then
          acc="$acc${BASH_REMATCH[1]} "
          cont=1
          continue
        fi
        line="$acc$raw"
        ;;
      *)
        line="$acc$raw"
        ;;
    esac
    acc="" cont=0
    # the fold is only needed where there is upper case to fold
    case "$line" in
      *[[:upper:]]*) _pam_print_logical_line "$line" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <<<"$content"
  if [ -n "$acc" ]; then
    _pam_print_logical_line "$acc"
    ambiguous=1
  fi
  [ "$ambiguous" = 0 ] || return 2
}

# Prints one logical line with its type and a plain control word folded to
# lower case - the parts libpam compares with strcasecmp. Nothing else is
# touched: file and module names are case-sensitive, and so are the values of
# a bracketed control.
_pam_print_logical_line() {
  local l="$1"
  # nothing to fold on a line with no upper case in it, which is nearly all
  case "$l" in
    *[[:upper:]]*) ;;
    *)
      printf '%s\n' "$l"
      return 0
      ;;
  esac
  if [[ "$l" =~ ^([[:space:]]*)(@[^[:space:]]*)(.*)$ ]]; then
    l="${BASH_REMATCH[1]}${BASH_REMATCH[2],,}${BASH_REMATCH[3]}"
  elif [[ "$l" =~ ^([[:space:]]*)([^[:space:]]+)([[:space:]]+)([^[:space:][]+)(.*)$ ]]; then
    l="${BASH_REMATCH[1]}${BASH_REMATCH[2],,}${BASH_REMATCH[3]}${BASH_REMATCH[4],,}${BASH_REMATCH[5]}"
  elif [[ "$l" =~ ^([[:space:]]*)([^[:space:]]+)(.*)$ ]]; then
    l="${BASH_REMATCH[1]}${BASH_REMATCH[2],,}${BASH_REMATCH[3]}"
  fi
  printf '%s\n' "$l"
}

# Succeeds if no line in $1 continues onto the next, read the way libpam reads
# it (see _pam_logical_lines): a backslash ending the line, blanks after it
# allowed, on a line with no `#` in it - a `#` ends the line right there.
# Fails, too, when $1 cannot be read.
#
# The rewriters work on physical lines. _pam_fprintd_rewrite_stack() appends
# "max-tries=1" to the end of the pam_fprintd.so line, which on a continued
# line lands *after* the trailing backslash - turning the continuation into a
# module argument and orphaning the line below it. The write-time invariant
# does not catch it either (the orphan is a non-fprintd line, identical on
# both sides). _pam_keyring_lines_rewrite() inserts whole lines, and one
# inserted after a continued line becomes that line's arguments. Rather than
# teach the awk to fold and unfold continuations, refuse the file: no distro
# ships one, and this is a login path. See JOURNAL.md, 2026-09-15.
#
# Until the review of PR #24 this matched only a backslash that was the very
# last byte, so `\` followed by a blank passed as no continuation while libpam
# (1.5.2 and 1.7.2, measured) and _pam_logical_lines() joined the next line on.
pam_config_has_no_line_continuations() {
  local f="$1" rc=0
  [ -f "$f" ] || return 1
  grep -qE '^[^#]*\\[[:space:]]*$' "$f" 2>/dev/null || rc=$?
  # 1 is grep's "no such line"; 2, an unreadable file, is no answer at all
  [ "$rc" = 1 ]
}

# Succeeds if $1 is a PAM service whose auth phase offers fingerprint and no
# other way in - i.e. a stack where making pam_fprintd wait forever cannot
# stall some other, non-fingerprint path to a login prompt.
#
# This distinction is the entire safety argument for the timeout=-1 edit.
# GDM runs gdm-fingerprint and gdm-password as two separate PAM conversations
# in parallel, so a fingerprint-only stack that waits indefinitely costs
# nothing: the password prompt is a different stack, still sitting right
# there. A *shared* stack is the exact opposite - Debian's common-auth puts
# pam_fprintd first and pam_unix immediately after it, and PAM is strictly
# serialised (see "LIMITATIONS" in pam_fprintd(8)), so an unlimited wait
# there would mean `sudo` blocks on the sensor forever and never reaches the
# password prompt at all. Hence a whitelist, and a refusal on anything not
# provably fingerprint-only.
pam_auth_is_fingerprint_only() {
  local f="$1" line module lines
  [ -f "$f" ] || return 1
  grep -qE "$PAM_FPRINTD_AUTH_RE" "$f" || return 1
  # Captured rather than read through `< <(...)`, so that a read that fails
  # half-way is a refusal instead of a shorter file (review of PR #20).
  lines="$(_pam_logical_lines "$f")" || return 1

  # `|| [ -n "$line" ]`: a file whose last line has no trailing newline
  # still gets that line checked. Missing it in a *safety* predicate would
  # mean overlooking a trailing pam_unix.so and calling a shared stack
  # fingerprint-only.
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    [[ "$line" =~ [^[:space:]] ]] || continue

    if [[ "$line" =~ ^[[:space:]]*@include[[:space:]]+([^[:space:]]+) ]]; then
      [[ "${BASH_REMATCH[1]}" =~ $PAM_AUTHLESS_INCLUDE_RE ]] || return 1
      continue
    fi

    # Two tokens after "auth": the control field (one word, or a bracketed
    # expression containing spaces) and the module. An `auth include
    # system-auth` / `auth substack ...` line lands here too, with
    # "system-auth" as the module - which is not on the passive whitelist, so
    # it gets refused, which is what we want for a stack we can't see into.
    #
    # `-?auth`: PAM also accepts a leading dash ("skip silently if the module
    # isn't installed"), used in the wild for pam_systemd_home.so and
    # pam_fscrypt.so. Those are real auth-phase modules, and missing them here
    # would mean calling a stack that has a second way in fingerprint-only -
    # exactly the misclassification this predicate exists to prevent. See
    # JOURNAL.md, 2026-09-15.
    if [[ "$line" =~ ^[[:space:]]*-?auth[[:space:]]+(\[[^]]*\]|[^[:space:]]+)[[:space:]]+([^[:space:]]+) ]]; then
      module="${BASH_REMATCH[2]}"
      [[ "$module" =~ $PAM_AUTH_PASSIVE_MODULE_RE ]] || return 1
    fi
  done <<<"$lines"

  return 0
}

# Succeeds if the pam_fprintd.so installed on this machine actually
# understands max-tries= (fprintd >= 1.94), the one option the attempt stack
# sets. Probes the module binary for the option string rather than asking a
# version: pam_fprintd has no --version, and distro version strings don't map
# cleanly onto when the option landed. An older module would simply log the
# argument as unknown and carry on, so a false negative here costs nothing but
# a skipped step.
#
# Probed on max-tries= rather than timeout= since 2026-09-15: the stack no
# longer writes timeout= at all, and a probe should test the thing actually
# being written. Both options landed together, so this changes nothing about
# which modules pass.
pam_fprintd_supports_attempt_options() {
  local dir module
  dir="$(find_pam_module_dir || true)"
  [ -n "$dir" ] || return 1
  module="$dir/pam_fprintd.so"
  [ -f "$module" ] || return 1
  grep -qa 'max-tries=' "$module"
}

# How many times the reader gets re-armed inside one PAM conversation before
# the stack gives up: the service's own pam_fprintd.so line plus
# PAM_FPRINTD_ATTEMPTS-1 lines prepended above it.
#
# Why this is needed at all, and why max-tries= is not enough: max-tries only
# counts *clean mismatches*. In pam_fprintd 1.94.5 the tries counter is
# decremented solely in the "verify-no-match" branch; "verify-unknown-error"
# and "verify-disconnected" - which is what a badly angled or partial scan
# turns into on some readers - jump straight to returning
# PAM_AUTHINFO_UNAVAIL, the same "there is no such auth method here" answer a
# timeout gives. GDM relays that as service-unavailable and gnome-shell then
# drops fingerprint for the rest of the prompt. So one bad scan ends the
# session's fingerprint option entirely, and no pam_fprintd option can change
# that. Verified in the disassembly; see JOURNAL.md, 2026-09-14.
#
# PAM has no loop construct, so the only fix at this level is to invoke the
# module again: each fresh pam_sm_authenticate() re-claims the device and
# re-arms it. Verified directly rather than assumed - driving this exact stack
# through libpam from an unprivileged process (pam_start_confdir(3)) prompts
# for a finger three times and logs no claim conflict, and three claim/release
# cycles against fprintd from one process all succeed. An earlier reading of
# the login journal blamed "Device was already claimed" on these stacked
# invocations; that was wrong, and the measurement is what settled it. See
# JOURNAL.md, 2026-09-15.
PAM_FPRINTD_ATTEMPTS=3

# Matches an attempt line generated by pam_fprintd_harden(). The
# "authinfo_unavail=ignore" control is the marker - deliberately a real part
# of the line's meaning rather than a trailing comment, so nothing here has to
# depend on whether libpam strips trailing comments.
PAM_FPRINTD_RETRY_LINE_RE='^\s*-?auth\s+\[[^]]*authinfo_unavail=ignore[^]]*\]\s+pam_fprintd\.so'

# Filters for stdin -> stdout.
#
#   pam_fprintd_harden    prepend the extra attempt lines and set max-tries=1
#                         on every attempt
#   pam_fprintd_unharden  drop the attempt lines and the options harden sets
#
# The generated stack looks like:
#
#   auth  [success=2 <fallthrough>]  pam_fprintd.so max-tries=1
#   auth  [success=1 <fallthrough>]  pam_fprintd.so max-tries=1
#   auth  required                   pam_fprintd.so max-tries=1
#
# NO timeout= is set, and harden actively strips a timeout=-1 an older version
# of this tool left behind. timeout=-1 and the attempt stack are mutually
# exclusive by construction: an attempt only ends when the module returns, and
# with no deadline the *first* attempt never returns on its own - the stack can
# never reach attempts two and three, and the whole PAM conversation hangs
# instead of failing over to the password. Measured, not reasoned about: the
# real three-line stack with timeout=-1 prompts once and never returns, while
# the same stack with a finite timeout runs all three attempts and exits. The
# stack is also what timeout=-1 was originally for - N attempts at the module's
# own 30s deadline give N*30s at the sensor and still terminate. See
# JOURNAL.md, 2026-09-15.
#
# where <fallthrough> is "authinfo_unavail=ignore auth_err=ignore
# maxtries=ignore default=die".
#
# One line = one scan = one attempt, whatever went wrong:
#
# - max-tries=1 moves the module's own retry counter out of the way. Left at
#   its default of 3, a mismatch would be retried *inside* one module call
#   while a bad scan consumed a whole stack line, so the two failure kinds
#   counted differently and a mixed run could cost up to nine finger
#   placements. With max-tries=1 the module returns after a single scan and
#   the stack does all the counting.
# - authinfo_unavail=ignore covers a bad scan or a timeout, auth_err=ignore a
#   mismatch or an unrecognised verify result, maxtries=ignore the single
#   no-match that max-tries=1 turns into PAM_MAXTRIES. All three fall through
#   to the next attempt.
# - default=die still stops immediately on anything genuinely broken (an
#   aborted conversation, a system error, no enrolled prints), which should
#   not be silently retried three times.
# - success=N is a *relative jump* over the remaining attempts, not "done", so
#   a match still falls through to the keyring lines below. The jump itself
#   records no result: libpam counts the match only through a vote around it,
#   on the gdm-fingerprint Debian and Ubuntu ship pam_nologin's above and the
#   optional keyring line's below. Measured on libpam 1.5.2 and 1.7.2 in the
#   review of PR #24. This note used to say the jump recorded the success,
#   and test/runtime-test.sh only seemed to agree because its stand-in for
#   our module voted. A fingerprint-only stack with no vote on either side
#   would refuse a matched finger once rewritten; none ships one (JOURNAL.md).
# - The service's own line stays as the last attempt with its original control
#   field, so the distro keeps the final verdict.
#
# Three attempts total is also what the module's own default allowed before
# any of this (max-tries=3), so the number of tries per prompt is unchanged -
# only which failures count toward it.
#
# Both directions are idempotent: harden drops any attempt lines it finds
# before generating fresh ones, so re-running cannot stack them up.
#
# unharden removes exactly the options harden sets (max-tries=1), and the
# timeout=-1 older versions set.
# That restores the module defaults, which is the original state for the bare
# line gdm ships, but not for a stack that had its own explicit values. For
# those, uninstall.sh restores install.sh's .bak-<timestamp> copy instead -
# see pam_fprintd_exact_original() at the bottom of this file, which is what
# decides whether such a copy can be trusted.
pam_fprintd_harden() {
  _pam_fprintd_rewrite_stack "$PAM_FPRINTD_ATTEMPTS"
}

# The stack this tool wrote before timeout=-1 was dropped: identical except
# every attempt also carried timeout=-1. Never written any more - it exists so
# the recognisers below still identify a stack an older version installed, and
# so uninstall.sh can still take one apart. See JOURNAL.md, 2026-09-15.
pam_fprintd_harden_legacy() {
  _pam_fprintd_rewrite_stack "$PAM_FPRINTD_ATTEMPTS" legacy
}

pam_fprintd_unharden() {
  _pam_fprintd_rewrite_stack 1
}

# The awk patterns below are the POSIX-class equivalents of
# PAM_FPRINTD_AUTH_RE / PAM_FPRINTD_RETRY_LINE_RE above (awk has no \s) - keep
# them in sync with those.
_pam_fprintd_rewrite_stack() {
  awk -v attempts="$1" -v legacy="${2:-}" '
    function set_opt(code, name, value,   re) {
      re = name "=-?[0-9]+"
      if (code ~ re) {
        sub(re, name "=" value, code)
      } else {
        sub(/[[:space:]]+$/, "", code)
        code = code " " name "=" value
      }
      return code
    }

    function clear_opt(code, name, value,   re) {
      code = code " "
      re = "[[:space:]]+" name "=" value "[[:space:]]"
      sub(re, " ", code)
      sub(/[[:space:]]+$/, "", code)
      return code
    }

    BEGIN {
      auth_re  = "^[[:space:]]*-?auth[[:space:]]+(\\[[^]]*\\]|[^[:space:]]+)[[:space:]]+pam_fprintd\\.so"
      retry_re = "^[[:space:]]*-?auth[[:space:]]+\\[[^]]*authinfo_unavail=ignore[^]]*\\][[:space:]]+pam_fprintd\\.so"
      fallthrough = "authinfo_unavail=ignore auth_err=ignore maxtries=ignore default=die"
    }

    # previously generated attempt lines: drop, they are regenerated below
    $0 ~ retry_re { next }

    $0 ~ auth_re {
      code = $0; comment = ""
      h = index($0, "#")
      if (h > 0) { code = substr($0, 1, h - 1); comment = substr($0, h) }

      if (attempts > 1) {
        # timeout= is deliberately NOT set: see the header comment. legacy
        # reproduces the stack this tool wrote before that change, and is only
        # ever asked for by the recognisers below, never by harden.
        if (legacy != "") code = set_opt(code, "timeout", "-1")
        else              code = clear_opt(code, "timeout", "-1")
        code = set_opt(code, "max-tries", "1")
      } else {
        code = clear_opt(code, "timeout", "-1")
        code = clear_opt(code, "max-tries", "1")
      }
      sub(/[[:space:]]+$/, "", code)

      # generated copies carry the same module + options, minus any comment
      if (!emitted) {
        tail = code
        sub(/^.*pam_fprintd\.so/, "", tail)
        # a leading "-" means "skip silently if the module is not installed";
        # the generated attempts have to carry that too, or a missing
        # pam_fprintd.so would start erroring where the original was quiet
        phase = (code ~ /^[[:space:]]*-/) ? "-auth" : "auth"
        for (i = attempts - 1; i >= 1; i--)
          printf "%s\t[success=%d %s]\tpam_fprintd.so%s\n", phase, i, fallthrough, tail
        emitted = 1
      }

      print (comment == "" ? code : code " " comment)
      next
    }

    { print }
  '
}

# Succeeds if $1 has exactly one auth-phase pam_fprintd.so line that
# pam_fprintd_harden() did not generate itself - i.e. exactly one real line to
# build the attempt stack around. Anything stranger than that is left alone
# rather than guessed at.
pam_fprintd_has_single_auth_line() {
  local total generated
  total="$(grep -cE "$PAM_FPRINTD_AUTH_RE" "$1" || true)"
  generated="$(grep -cE "$PAM_FPRINTD_RETRY_LINE_RE" "$1" || true)"
  [ "$total" = "$((generated + 1))" ]
}

# Succeeds if the service's own pam_fprintd.so auth line - the one that isn't
# a generated attempt line - hands control on to the next module when the
# finger matches, rather than ending the stack there.
#
# The generated attempt lines use `success=N`, a *relative jump* that records
# success and carries on. That is the same thing the original line did only
# when the original was a fall-through control. Two shapes where it isn't:
#
#   auth sufficient pam_fprintd.so      <- success=done: return, stack over
#   auth required   pam_deny.so
#
# Rewritten, a match on attempt 1 jumps over attempts 2 and 3 and lands on
# pam_deny.so, so a *correct* finger now fails the login - and both modules
# are on PAM_AUTH_PASSIVE_MODULE_RE, so nothing else here would have caught
# it. A bracketed `success=<number>` is the other shape: its jump distance was
# measured from where that line sits, and there is no way to reproduce it on
# three lines in three different places.
#
# Refused rather than translated, on purpose: gdm-fingerprint (the service
# this feature exists for) ships `auth required`, so the shapes this turns
# away cost nothing, and guessing at someone else's control field on a login
# path is not worth the little it would buy. See JOURNAL.md, 2026-09-15.
pam_fprintd_control_falls_through() {
  local f="$1" line control inner found=false lines
  [ -f "$f" ] || return 1
  # Captured rather than read through `< <(...)`, so that a read that fails
  # half-way is a refusal instead of a shorter file (review of PR #20).
  lines="$(_pam_logical_lines "$f")" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    [[ "$line" =~ ^[[:space:]]*-?auth[[:space:]]+(\[[^]]*\]|[^[:space:]]+)[[:space:]]+pam_fprintd\.so ]] || continue
    control="${BASH_REMATCH[1]}"
    # lines pam_fprintd_harden() generated are ours, and known to fall through
    if [[ "$control" =~ authinfo_unavail=ignore ]]; then continue; fi
    found=true
    case "$control" in
      required | requisite | optional) ;;
      \[*\])
        inner="${control:1:${#control}-2}"
        inner="${inner//$'\t'/ }"
        [[ " $inner " == *" success=ok "* ]] || return 1
        ;;
      *) return 1 ;;
    esac
  done <<<"$lines"
  [ "$found" = true ]
}

# Succeeds if no auth-phase line *above* the pam_fprintd.so line uses a
# numeric jump in its control field.
#
# A jump counts modules from where the line sits, so inserting the attempt
# lines above pam_fprintd.so silently re-aims every jump that was meant to
# land past it - `auth [success=1 default=ignore] pam_succeed_if.so user
# ingroup nopasswdlogin`, the standard "this group skips the reader" idiom,
# ends up landing on attempt 2 instead of past the reader entirely.
#
# install.sh's write invariant (every non-fprintd line byte-for-byte
# identical) reads like it rules this out and does not: a jump's meaning is
# positional, so identical bytes are not identical semantics. Lines *below*
# pam_fprintd.so are fine - nothing is inserted between them and whatever
# they aim at - which is why this stops at the fprintd line. See JOURNAL.md,
# 2026-09-15.
pam_auth_has_no_relative_jumps() {
  local f="$1" line control lines
  [ -f "$f" ] || return 1
  # Captured rather than read through `< <(...)`, so that a read that fails
  # half-way is a refusal instead of a shorter file (review of PR #20).
  lines="$(_pam_logical_lines "$f")" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    if [[ "$line" =~ ^[[:space:]]*-?auth[[:space:]]+(\[[^]]*\]|[^[:space:]]+)[[:space:]]+pam_fprintd\.so ]]; then
      return 0
    fi
    if [[ "$line" =~ ^[[:space:]]*-?auth[[:space:]]+\[([^]]*)\] ]]; then
      control="${BASH_REMATCH[1]}"
      if [[ "$control" =~ =[0-9]+ ]]; then return 1; fi
    fi
  done <<<"$lines"
  return 0
}

# Succeeds if $1's fingerprint stack is one pam_fprintd_harden() wrote and
# nothing has edited since - proved by round trip: strip it back down, build
# it up again, and require the result to be the file byte for byte.
#
# This is what uninstall.sh keys off, and it has to be this strict. Keying off
# "unharden would change something" instead reaches far too wide: unharden
# strips max-tries=1, and Debian's own pam-auth-update writes exactly that
# into common-auth ("auth [success=3 default=ignore] pam_fprintd.so
# max-tries=1 timeout=10"), so uninstall.sh would offer to "restore" - and
# silently rewrite - a shared stack install.sh refuses to touch by design.
# The same wide net deletes a hand-written retry line that happens to carry
# authinfo_unavail=ignore, because unharden reads it as one of ours.
#
# The attempt count is read off the file rather than taken from
# PAM_FPRINTD_ATTEMPTS, so a stack written by a version of this tool with a
# different count still round-trips and can still be uninstalled.
# See JOURNAL.md, 2026-09-15.
pam_fprintd_stack_is_generated() {
  local f="$1" n
  [ -f "$f" ] || return 1
  grep -qE "$PAM_FPRINTD_RETRY_LINE_RE" "$f" || return 1
  n="$(grep -cE "$PAM_FPRINTD_AUTH_RE" "$f" 2>/dev/null || true)"
  [ -n "$n" ] && [ "$n" -gt 1 ] || return 1
  pam_fprintd_unharden <"$f" | _pam_fprintd_rewrite_stack "$n" | cmp -s - "$f" && return 0
  # ... or the pre-timeout=-1-removal shape, so an older install is still
  # recognised as ours rather than reported as somebody's hand-rolled stack.
  pam_fprintd_unharden <"$f" | _pam_fprintd_rewrite_stack "$n" legacy | cmp -s - "$f"
}

# Prints the newest .bak-<timestamp> copy of $1 that is provably the file
# install.sh hardened into what's on disk now, if there is one. This is the
# only path that brings back an explicit timeout=/max-tries= the distro had
# set on its pam_fprintd.so line: pam_fprintd_unharden() removes exactly the
# options this tool adds, and has no way to know what was there before.
#
# "Provably" is two conditions. The backup holds a single, un-hardened
# pam_fprintd.so auth line - so it is a pre-edit original, not another
# hardened copy. And hardening it reproduces the current file byte for byte -
# which can only happen if every other line in the backup is already identical
# to what's on disk, so a stale backup (a gdm upgrade since, someone's own
# edit to an unrelated line) can never be restored over newer content. That is
# what makes copying the whole backup back safe, rather than having to splice
# single lines out of it.
#
# Newest first, because a re-run of install.sh on an already-hardened file
# takes no new backup: every copy that satisfies both conditions holds the
# same original line, and the newest is the one closest to the current file.
# See JOURNAL.md, 2026-09-15.
pam_fprintd_exact_original() {
  _pam_exact_original "$1" _pam_fprintd_backup_is_unhardened \
    pam_fprintd_harden pam_fprintd_harden_legacy
}

# A backup holding a single pam_fprintd.so auth line that is not an attempt
# stack: a pre-edit original, not another hardened copy.
_pam_fprintd_backup_is_unhardened() {
  [ "$(grep -cE "$PAM_FPRINTD_AUTH_RE" "$1" 2>/dev/null || true)" = 1 ] \
    && ! grep -qE "$PAM_FPRINTD_RETRY_LINE_RE" "$1"
}

# Prints the newest $1.bak-* that the predicate $2 accepts and that one of the
# filters after it (stdin to stdout) turns into $1 byte for byte, and fails
# when there is none. The one backup scan both kinds of edit share:
# pam_fprintd_exact_original() above and pam_keyring_exact_original() below.
# Kept in one place because what makes a copy safe to put back is the same for
# both - it has to be the edit's direct ancestor - and two copies of the scan
# could drift apart (review of PR #24).
_pam_exact_original() {
  local f="$1" accepts="$2" bak filter baks=()
  shift 2
  mapfile -t baks < <(printf '%s\n' "$f".bak-* | sort -r)
  for bak in "${baks[@]}"; do
    [ -f "$bak" ] || continue
    "$accepts" "$bak" || continue
    for filter in "$@"; do
      if "$filter" <"$bak" | cmp -s - "$f"; then
        printf '%s\n' "$bak"
        return 0
      fi
    done
  done
  return 1
}

# Succeeds if $1 is a PAM service install.sh may rewrite into an attempt
# stack. The whole eligibility rule in one place, because it has to be applied
# twice: once when the plan is printed, and again immediately before the file
# is written.
#
# Those two moments are not the same moment. Between them install.sh installs
# packages, and on a Debian/Ubuntu machine that can regenerate files under
# /etc/pam.d on its own - pam-auth-update runs from libpam-runtime's postinst,
# a gdm upgrade ships its own gdm-fingerprint. The invariant install.sh checks
# before writing ("every non-fprintd line byte for byte identical, exactly N
# attempt lines") only proves the rewrite is faithful to whatever is on disk
# now; it says nothing about whether that content is still something this tool
# may touch. A file that was fingerprint-only at plan time and has since
# gained an `auth required pam_unix.so` passes every one of those checks -
# and writing it would put timeout=-1 into a shared, serialised stack, which
# is the one outcome all of this exists to prevent. See JOURNAL.md,
# 2026-09-15.
#
# Deliberately does NOT include "hardening would change something": that is a
# separate question (is a rewrite needed at all), answered separately at both
# call sites, so that "already in the target state" can be reported
# differently from "not eligible".
pam_fprintd_stack_is_eligible() {
  local f="$1"
  [ -f "$f" ] || return 1
  grep -qE "$PAM_FPRINTD_AUTH_RE" "$f" || return 1
  pam_config_has_no_line_continuations "$f" || return 1
  pam_fprintd_has_single_auth_line "$f" || return 1
  # Attempt lines that carry our marker but are not, byte for byte, a stack
  # this tool wrote are somebody else's hand-rolled retry stack:
  # pam_fprintd_has_single_auth_line() counts any authinfo_unavail=ignore line
  # as one of ours, which is right for our own output and wrong for a config
  # that predates the tool. uninstall.sh already refuses to claim those; the
  # install side has to agree, or it silently rewrites a stranger's fingerprint
  # config. See JOURNAL.md, 2026-09-15.
  if grep -qE "$PAM_FPRINTD_RETRY_LINE_RE" "$f"; then
    pam_fprintd_stack_is_generated "$f" || return 1
  fi
  pam_auth_is_fingerprint_only "$f" || return 1
  pam_fprintd_control_falls_through "$f" || return 1
  pam_auth_has_no_relative_jumps "$f" || return 1
  return 0
}

# --- the competing fingerprint stack ------------------------------------
#
# Hardening a fingerprint-only service only helps if that service is the one
# that actually gets the sensor. On a Debian-family desktop it usually is not.
#
# At the greeter and at the lock screen gnome-shell's ShellUserVerifier opens
# *two* PAM conversations at once - gdm-password and gdm-fingerprint - and
# once fingerprint is enabled in Settings, pam-auth-update has put
# pam_fprintd into common-auth, which gdm-password @include's. Both stacks
# therefore begin with pam_fprintd, only one of them can Claim() the reader,
# and the loser gets "Device was already claimed", which pam_fprintd turns
# into PAM_AUTHINFO_UNAVAIL - the same "no such auth method here" that makes
# gnome-shell drop fingerprint for the rest of the prompt.
#
# gdm-password wins that race, because gnome-shell starts the password service
# immediately and the fingerprint one only after a D-Bus round trip to fprintd
# asking whether any prints are enrolled. Measured, not reasoned about: two
# unprivileged pam_start_confdir(3) drivers running the two real stacks 0.2s
# apart give
#
#   common-auth first:  prompts once, times out at its own timeout=10  (10.71s)
#                       attempt stack returns AUTHINFO_UNAVAIL, no prompt (0.49s)
#   attempt stack first: three prompts, 30s each                       (90.92s)
#                       common-auth side returns immediately            (0.16s)
#
# See JOURNAL.md, 2026-09-15.
#
# So while pam_fprintd sits in the shared stack, the attempt stack is dead
# code. Fingerprint has to live in exactly one of the two, and the shared one
# is the one that has to go: it cannot be given extra attempts instead,
# because it is serialised ahead of pam_unix, so N waits on the sensor delay
# sudo's password prompt N times over. That is precisely why
# pam_fprintd_stack_is_eligible() refuses it, and that refusal stands.

# The pam-auth-update-managed shared auth stack. A variable so the tests can
# point the predicates below at a fixture instead of the real thing.
PAM_SHARED_AUTH_STACK="${PAM_SHARED_AUTH_STACK:-/etc/pam.d/common-auth}"

# Basename of the marker install.sh drops in $DATA_DIR when it disables the
# fprintd pam-auth-update profile. Shared so uninstall.sh looks for exactly
# the file install.sh writes; its presence is the *only* thing that lets
# uninstall.sh switch the profile back on, so that a machine where fingerprint
# was already disabled by hand is never silently re-enabled by this tool.
PAM_FPRINTD_PROFILE_MARKER="fprintd-pam-config-disabled"

# Succeeds if the shared auth stack carries an auth-phase pam_fprintd line -
# i.e. any service that @include's it will race the hardened stack for the
# reader, and win.
pam_fprintd_in_shared_stack() {
  local shared="${1:-$PAM_SHARED_AUTH_STACK}"
  [ -f "$shared" ] || return 1
  grep -qE "$PAM_FPRINTD_AUTH_RE" < <(_pam_logical_lines "$shared")
}

# Prints the file the logical line $1 includes into the auth phase - `@include
# X`, `auth include X` or `auth substack X`, spelled any way libpam accepts
# them: keywords in any case, a leading dash on auth, a comment or extra words
# after the name (measured with pamtester; JOURNAL.md, 2026-09-26) - and fails
# when the line includes nothing into the auth phase.
_pam_include_target() {
  # C locale for the case fold, as in _pam_logical_lines()
  local LC_ALL=C
  local t1="" t2="" t3=""
  read -r t1 t2 t3 _ <<<"${1%%#*}"
  if [ "${t1,,}" = "@include" ]; then
    [ -n "$t2" ] || return 1
    printf '%s\n' "$t2"
    return 0
  fi
  case "${t1,,}" in auth | -auth) ;; *) return 1 ;; esac
  case "${t2,,}" in include | substack) ;; *) return 1 ;; esac
  [ -n "$t3" ] || return 1
  printf '%s\n' "$t3"
}

# Walks the auth phase of $1 with every include followed (resolved on $3, the
# shared stack $2 itself not entered) and sets three flags, which the caller
# declares local:
#
#   _pam_fp_reaches  the shared stack is included somewhere on the way
#   _pam_fp_own      a pam_fprintd auth line outside the shared stack runs
#                    *before* it, so the service keeps fingerprint regardless.
#                    One below it does not count: pam-auth-update's
#                    common-auth ends in `requisite pam_deny.so`, so a wrong
#                    password stops the stack before such a line is reached
#                    (measured with pamtester; JOURNAL.md, 2026-09-26)
#   _pam_fp_auth     there is an auth-phase line at all; libpam gives a
#                    service with none the auth phase of "other" instead
#
# All three include forms count, transitively: on Ubuntu su-l reaches
# common-auth only through `auth include su`, and gdm's smartcard stacks
# through `auth substack common-auth`. Reading `@include common-auth` alone
# left five services out of the cost on this machine (review of PR #20).
#
# A file that cannot be read counts as reaching the shared stack with no line
# of its own. For a cost stated in a question that defaults to yes,
# overstating it is the safe mistake.
_pam_fprintd_walk() {
  local f="$1" shared="$2" path="$3" depth="${4:-0}"
  local line inc inc_file lines rc=0
  [ "$depth" -lt 8 ] || return 0
  # unreadable, or failing half-way through: counted as a loss, as promised.
  # The -f test comes first so that nothing ever reads from a FIFO or device.
  if [ -f "$f" ] && [ -r "$f" ]; then
    lines="$(_pam_logical_lines "$f")" || rc=$?
  else
    rc=1
  fi
  if [ "$rc" = 1 ]; then
    _pam_fp_reaches=1
    _pam_fp_auth=1
    return 0
  fi
  # _pam_logical_lines() hands over lines the way libpam reads them: comments
  # cut, type and control in lower case. Nothing to normalise here any more.
  while IFS= read -r line; do
    # Only a line that says "include" or "substack" can be an include, and
    # only those are worth the subshell _pam_include_target() costs. Asking it
    # about every line made the cost take 2.8 s to work out on a real
    # /etc/pam.d, twice per question.
    case "$line" in
      *include* | *substack*)
        if inc="$(_pam_include_target "$line")"; then
          inc_file="$(pam_config_file "$inc" "$path")" || continue
          if [ "$inc_file" = "$shared" ]; then
            _pam_fp_reaches=1
            _pam_fp_auth=1
          else
            _pam_fprintd_walk "$inc_file" "$shared" "$path" "$((depth + 1))"
          fi
          continue
        fi
        ;;
    esac
    [[ "$line" =~ ^[[:space:]]*-?auth[[:space:]] ]] || continue
    _pam_fp_auth=1
    # the walk runs in libpam's order, so "reached yet" is simply the flag
    if [ "$_pam_fp_reaches" = 0 ] && [[ "$line" =~ $PAM_FPRINTD_AUTH_RE ]]; then
      _pam_fp_own=1
    fi
  done <<<"$lines"
  return 0
}

# Prints the files, across every directory in $3 (default PAM_CONFIG_PATH),
# for which _pam_fprintd_walk() answers what $1 asks:
#
#   loses  reaches the shared stack $2 and has no fingerprint line of its own
#   twice  reaches it *and* has one that runs before it - with fingerprint
#          back in the shared stack, such a service tries the reader twice
#          before the password
#
# Only files with an auth phase of their own are listed, and only the copy
# libpam actually reads: /usr/lib/pam.d/polkit-1 counts when /etc/pam.d has no
# polkit-1, and never when it does. Reading /etc/pam.d alone is how polkit
# went missing from the cost on Ubuntu 26.04 (GitHub issue #19).
_pam_fprintd_scan() {
  local mode="$1" shared="$2" path="$3"
  local dir f dirs=() _pam_fp_reaches _pam_fp_own _pam_fp_auth
  IFS=: read -r -a dirs <<<"$path"
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    for f in "$dir"/*; do
      [ -f "$f" ] || continue
      if [ "$f" = "$shared" ]; then continue; fi
      if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
      # shadowed by a copy of the same name earlier in the path: libpam never
      # reads this one, whatever it says
      [ "$(pam_config_file "${f##*/}" "$path")" = "$f" ] || continue
      _pam_fp_reaches=0 _pam_fp_own=0 _pam_fp_auth=0
      _pam_fprintd_walk "$f" "$shared" "$path"
      [ "$_pam_fp_auth" = 1 ] && [ "$_pam_fp_reaches" = 1 ] || continue
      case "$mode" in
        loses) [ "$_pam_fp_own" = 0 ] || continue ;;
        twice) [ "$_pam_fp_own" = 1 ] || continue ;;
      esac
      echo "$f"
    done
  done
  return 0
}

# Prints the services that would stop offering fingerprint if it were removed
# from the shared stack $1: the ones whose auth phase reaches it, with no
# pam_fprintd line of their own anywhere on the way. A service with its own
# line keeps fingerprint and is deliberately left out, so the cost quoted to
# the user is the real one rather than "everything that includes common-auth".
#
# Printed rather than summarised because the list is the whole point.
# pam_fprintd_shared_stack_prompts() below names the part of it people meet.
pam_fprintd_services_losing_fingerprint() {
  _pam_fprintd_scan loses "${1:-$PAM_SHARED_AUTH_STACK}" "${2:-$PAM_CONFIG_PATH}"
}

# Prints the services that reach the shared stack $1 *and* carry a pam_fprintd
# line of their own above it - what README's per-service recipe produces. With
# fingerprint back in the shared stack, they try the reader twice before the
# password; uninstall.sh says so before it re-enables the profile.
pam_fprintd_services_asking_twice() {
  _pam_fprintd_scan twice "${1:-$PAM_SHARED_AUTH_STACK}" "${2:-$PAM_CONFIG_PATH}"
}

# Succeeds if the service whose file is $1 loses fingerprint with the shared
# stack's line gone. A file with no auth-phase line at all - empty,
# session-only - is answered for "other", whose auth phase libpam uses for it.
_pam_fprintd_service_loses() {
  local f="$1" shared="$2" path="$3" other
  local _pam_fp_reaches=0 _pam_fp_own=0 _pam_fp_auth=0
  _pam_fprintd_walk "$f" "$shared" "$path"
  if [ "$_pam_fp_auth" = 0 ]; then
    other="$(pam_config_file other "$path")" || return 1
    [ "$other" != "$f" ] || return 1
    _pam_fprintd_walk "$other" "$shared" "$path"
  fi
  [ "$_pam_fp_reaches" = 1 ] && [ "$_pam_fp_own" = 0 ]
}

# Prints, as one phrase ("sudo and polkit"), the everyday prompts whose
# fingerprint comes from the shared stack on this machine: the part of the
# cost a person actually meets. Prints nothing when none of them depends on
# it.
#
# Worked out from the files, never assumed. Until GitHub issue #19 the
# installer said "sudo keeps it" unconditionally, which was true only where
# /etc/pam.d/sudo had been given its own pam_fprintd.so line by hand - the
# file Ubuntu ships has none. Disabling the fprintd profile there takes
# fingerprint from sudo as well as from polkit, and the question that
# disables it defaults to yes, so its text is where the cost has to be right.
#
# A prompt is named only when its service has a file, found the way libpam
# finds it - a missing file says nothing about whether the program is even
# installed, and its cost is carried by "other" in the full list. `sudo -i` is
# a service of its own on Debian-family systems (sudo-i, checked with sudo-rs),
# and is named only when plain sudo keeps fingerprint; otherwise "sudo" says
# it.
pam_fprintd_shared_stack_prompts() {
  local shared="${1:-$PAM_SHARED_AUTH_STACK}" path="${2:-$PAM_CONFIG_PATH}"
  local names=() svc cfg sudo_lost=false
  for svc in sudo sudo-i polkit-1; do
    cfg="$(pam_config_file "$svc" "$path")" || continue
    _pam_fprintd_service_loses "$cfg" "$shared" "$path" || continue
    case "$svc" in
      sudo) names+=(sudo); sudo_lost=true ;;
      sudo-i) [ "$sudo_lost" = true ] || names+=("sudo -i") ;;
      polkit-1) names+=(polkit) ;;
    esac
  done
  case "${#names[@]}" in
    0) ;;
    1) printf '%s\n' "${names[0]}" ;;
    *) printf '%s and %s\n' "${names[0]}" "${names[1]}" ;;
  esac
  return 0
}

# The question that leads to disabling the fprintd profile. It names the
# prompts in $1 (from pam_fprintd_shared_stack_prompts) when there are any,
# and otherwise the number of services in $2, whose list install.sh prints
# right above it. Every prompt there defaults to yes, so the cost has to be in
# the question itself - a bare "Fix the lock screen?" is what the review of
# PR #20 found the end-of-run check asking.
pam_fprintd_conflict_question() {
  local prompts="$1" count="${2:-0}"
  if [ -n "$prompts" ]; then
    printf 'Fix the lock screen? Fingerprint stops being offered in %s prompts.' "$prompts"
  elif [ "$count" -eq 1 ]; then
    printf 'Fix the lock screen? The service above falls back to the password.'
  elif [ "$count" -gt 1 ]; then
    printf 'Fix the lock screen? The %s services above fall back to the password.' "$count"
  else
    printf 'Fix the lock screen?'
  fi
}

# Succeeds if the pam_fprintd line in the shared stack is one pam-auth-update
# put there and can take back out again.
#
# This is the "is this actually yours to touch" check, and it gates the only
# mechanism this tool will use. The alternative - deleting the line from
# common-auth directly - is rejected on purpose: that file is generated, the
# next pam-auth-update run (any libpam-runtime upgrade) regenerates it from
# /var/lib/pam and the line comes straight back, silently, on a login path.
# Editing it by hand is also the exact bug this repo's own uninstall.sh had
# (see JOURNAL.md, the branch review). If this returns false, the conflict is
# reported and left alone rather than guessed at.
pam_auth_update_owns_fprintd() {
  local profile="${1:-/usr/share/pam-configs/fprintd}" state="${2:-/var/lib/pam/auth}"
  command -v pam-auth-update >/dev/null 2>&1 || return 1
  [ -f "$profile" ] || return 1
  [ -f "$state" ] || return 1
  grep -qE '^Module:[[:space:]]+fprintd[[:space:]]*$' "$state"
}

# Succeeds if $1 still looks like a shared auth stack that can log somebody in:
# no fingerprint line left, and at least one real primary auth module.
#
# Checked *after* pam-auth-update rewrites common-auth, because that write is
# the one step here that could lock the machine out. pam-auth-update
# regenerates the whole managed block and renumbers every success=N jump, so
# there is nothing to diff against; the post-condition is the only thing that
# can be asserted, and a file that fails it gets the backup put straight back.
pam_shared_stack_is_sane_without_fprintd() {
  local shared="${1:-$PAM_SHARED_AUTH_STACK}"
  [ -f "$shared" ] || return 1
  ! grep -qE "$PAM_FPRINTD_AUTH_RE" < <(_pam_logical_lines "$shared") || return 1
  grep -qE '^[[:space:]]*-?auth[[:space:]]+(\[[^]]*\]|[^[:space:]]+)[[:space:]]+pam_(unix|sss|ldap|krb5|winbind|sssd)\.so' \
    < <(_pam_logical_lines "$shared")
}

# --- polkit's own fingerprint line ----------------------------------------
#
# With pam_fprintd out of the shared stack, polkit's prompts take a password
# only: App Center and snap installs, and every other admin action a desktop
# asks about. A pam_fprintd line in polkit's own file gives fingerprint back
# to polkit alone, and stays out of the greeter race above - gdm-password
# never reads that file, and pam_fprintd_stack_is_eligible() refuses it,
# since it includes the shared stack. The line adds a way to approve admin
# actions, so install.sh offers it with "leave polkit as it is" as the answer
# Enter gives. README's polkit recipe is the same line by hand. See
# JOURNAL.md, 2026-10-09 and 2026-10-21.

PAM_POLKIT_SERVICE=polkit-1

# What the fprintd profile put into the shared stack - one try, a 10-second
# wait - spelled the way a service file spells it: `sufficient` is what the
# profile's [success=end default=ignore] means outside a pam-auth-update block.
# The wait counts for more in polkit than anywhere else: GNOME Shell's dialog
# shows no password field until pam_fprintd returns (JOURNAL.md, 2026-10-09).
# The exact text is how uninstall.sh finds the line again.
PAM_POLKIT_FPRINTD_LINE='auth    sufficient      pam_fprintd.so max-tries=1 timeout=10'

# Basename of the marker install.sh writes in $DATA_DIR once it has added the
# line, holding "copied" when it made /etc/pam.d/polkit-1 as a copy of the
# vendor file and "edited" when it changed a file that was already there. Its
# presence is the only thing that lets uninstall.sh take the line out, the
# same rule PAM_FPRINTD_PROFILE_MARKER follows.
PAM_POLKIT_FPRINTD_MARKER="polkit-fprintd-line"

# Succeeds if the polkit service file $1 is one install.sh may add the line
# to: no continuation whose meaning depends on the libpam version, no
# pam_fprintd line of its own, and an auth phase that opens with an include
# of the shared stack $2, resolved on $3 (default PAM_CONFIG_PATH). The line
# goes directly above that include, so the only thing it changes is that the
# reader is asked before the shared stack's password. That is the shape every
# Debian and Ubuntu polkit-1 has; anything else is refused rather than guessed
# at - including any file whose first include is not the shared stack, which
# on a distribution without common-auth is every file.
pam_polkit_fprintd_line_can_be_added() {
  local f="$1" shared="${2:-$PAM_SHARED_AUTH_STACK}" path="${3:-$PAM_CONFIG_PATH}"
  local lines line inc
  { [ -f "$f" ] && [ -r "$f" ]; } || return 1
  pam_config_has_no_line_continuations "$f" || return 1
  lines="$(_pam_logical_lines "$f")" || return 1
  ! grep -qE "$PAM_FPRINTD_AUTH_RE" <<<"$lines" || return 1
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*(@include|-?auth)[[:space:]] ]] || continue
    inc="$(_pam_include_target "$line")" || return 1
    [ "$(pam_config_file "$inc" "$path")" = "$shared" ]
    return
  done <<<"$lines"
  return 1
}

# Prints the file libpam reads for polkit, found on $1 (default
# PAM_CONFIG_PATH), when pam_polkit_fprintd_line_can_be_added() accepts it
# against the shared stack $2. Fails, printing nothing, otherwise.
pam_polkit_fprintd_target() {
  local path="${1:-$PAM_CONFIG_PATH}" shared="${2:-$PAM_SHARED_AUTH_STACK}" f
  f="$(pam_config_file "$PAM_POLKIT_SERVICE" "$path")" || return 1
  pam_polkit_fprintd_line_can_be_added "$f" "$shared" "$path" || return 1
  printf '%s\n' "$f"
}

# Writes the polkit file on stdin to stdout with PAM_POLKIT_FPRINTD_LINE
# directly above the first line that can run in the auth phase - the include
# pam_polkit_fprintd_line_can_be_added() looked at. Comments are cut before
# the match and keywords matched in any case, as libpam reads them.
pam_polkit_fprintd_line_add() {
  awk -v add="$PAM_POLKIT_FPRINTD_LINE" '
    !done {
      l = $0
      sub(/#.*/, "", l)
      if (tolower(l) ~ /^[[:space:]]*(@include|-?auth)[[:space:]]/) { print add; done = 1 }
    }
    { print }'
}

# The reverse: the file on stdin without the line, every other line as it was.
pam_polkit_fprintd_line_remove() {
  awk -v drop="$PAM_POLKIT_FPRINTD_LINE" '$0 != drop'
}

# Succeeds if the user $1 has a finger enrolled with fprintd - nobody else has
# a use for polkit's line. fprintd-list's " - #N: finger" lines are not
# translated (fprintd 1.94.5). Captured before grep reads it, for the reason
# _pam_logical_lines() gives about grep -q at the end of a pipe.
fprintd_user_has_enrolled_finger() {
  local out
  command -v fprintd-list >/dev/null 2>&1 || return 1
  out="$(timeout 10 fprintd-list "$1" 2>/dev/null || true)"
  grep -qE '^ - #[0-9]+: ' <<<"$out"
}

# --- the machine-wide TPM primary handle ---------------------------------
#
# bin/seal.sh persists the TPM primary key at ONE fixed handle shared by
# every user of this tool on the machine. That is deliberate and correct -
# the primary is deterministic, so the second user to seal finds the first
# user's object, compares names, matches, and reuses it rather than burning
# a second persistent-object NV slot on a byte-identical key.
#
# The sharp edge is lifecycle: a persistent TPM object has no owner and no
# refcount, and there is no TPM API that answers "who is still using this?".
# So `uninstall.sh` evicting "its" handle is a machine-wide act that used to
# be taken on one user's say-so, breaking every other user's keyring unlock
# with no warning (GitHub issue #7, JOURNAL.md 2026-09-15). The only place
# the dependency is recorded at all is the filesystem: each user's own
# $DATA_DIR/primary.handle.

# TPM 2.0 persistent objects live in the 0x81000000-0x81ffffff range, and
# bin/seal.sh never records anything outside it. Used to reject a garbled or
# hostile primary.handle before its contents reach a tpm2_* tool, where -C
# would otherwise accept it as a *context-file path* rather than a handle.
# NOTE: pam/tpm-keyring-unseal.sh carries this same pattern inline. It has
# to: install.sh copies that script by itself to /usr/local/sbin, where this
# file isn't reachable. If you change the pattern, change it there too.
TPM_PERSISTENT_HANDLE_RE='^0x81[0-9a-fA-F]{6}$'

tpm_handle_is_wellformed() {
  [[ "$1" =~ $TPM_PERSISTENT_HANDLE_RE ]]
}

# Prints, one per line, the names of OTHER users who have recorded $1 as
# their persisted primary handle and still have a sealed blob next to it.
#
#   $1  the handle about to be evicted (e.g. 0x81018000)
#   $2  username to skip (the one running uninstall.sh)
#   $3  optional passwd-format file to read instead of `getent passwd` -
#       used ONLY by test/unit-regex-test.sh, so this predicate can be
#       driven against a fixture home tree with no TPM, no container and
#       no root. Never passed in production.
#
# Needs to run as root in production: the data dirs are 0700. A user whose
# home is unreadable, unmounted, or not enumerated (LDAP/SSSD with the
# default enumerate=false) simply does not appear here - this can produce a
# false "nobody depends on it", never a false positive, which is why the
# caller must still warn rather than treat an empty result as proof.
#
# Requires seal.priv beside the handle file on purpose: a leftover
# primary.handle with no blob next to it is not a live dependency.
tpm_primary_handle_dependents() {
  local handle="$1" skip_user="$2" passwd_file="${3:-}"
  local user home_dir data_dir recorded

  while IFS=: read -r user _ _ _ _ home_dir _; do
    [ -n "$user" ] || continue
    [ -n "$home_dir" ] || continue
    [ "$user" != "$skip_user" ] || continue
    data_dir="$home_dir/.local/share/tpm-keyring-unlock"
    [ -f "$data_dir/primary.handle" ] || continue
    [ -f "$data_dir/seal.priv" ] || continue
    recorded="$(tr -d '[:space:]' <"$data_dir/primary.handle" 2>/dev/null || true)"
    [ "$recorded" = "$handle" ] || continue
    printf '%s\n' "$user"
  done < <(if [ -n "$passwd_file" ]; then cat "$passwd_file"; else getent passwd; fi)

  # Explicit: finding nobody is a successful scan, not a failure. The caller
  # distinguishes "none found" from "couldn't check" by this exit status and
  # fails closed on the latter, so it must not be left to whatever the last
  # command in the loop body happened to return.
  return 0
}

# --- is our insertion point actually safe? --------------------------------
#
# install.sh inserts `auth optional pam_tpm_keyring_authtok.so` immediately
# above the first auth-phase keyring line (pam_gnome_keyring.so, or Fedora
# 45's pam_oo7.so: PAM_KEYRING_AUTH_RE). That module unseals the
# keyring password and calls pam_set_item(PAM_AUTHTOK) - unconditionally,
# before anyone has authenticated (a failed fingerprint already triggers it;
# see README's threat model section).
#
# The module itself can never grant a login: pam_sm_authenticate returns
# PAM_IGNORE on every path, success included, so it never votes. The hazard
# is a module BELOW it that authenticates using PAM_AUTHTOK instead of
# prompting - pam_unix.so with try_first_pass is the ordinary example. On
# such a stack our module hands it a valid password nobody typed, and since
# the keyring password is usually the login password (that is this tool's
# whole premise), that is a login and screen-unlock bypass.
#
# So the question is what runs BELOW the insertion point, not above it. That
# distinction matters and the first version of this check got it wrong: it
# asked whether something above already authenticated, which reads as the
# same thing and is not. On gdm-fingerprint nothing above is a password
# module - pam_fprintd only answers yes/no - yet nothing below it can consume
# PAM_AUTHTOK either, so it is perfectly safe, and refusing it would have
# disabled the single scenario this tool exists for. See JOURNAL.md,
# 2026-09-15.
#
# How that is decided, since 2026-09-26: a list of the harmless, not of the
# dangerous. Every auth-phase line that runs after our module - below the
# keyring line, in everything included from there, and after the include in
# every file that includes this one - has to read cleanly and name a module
# known to leave PAM_AUTHTOK alone. Anything else is a refusal: a module this
# tool has not vetted, a way of writing a line it does not model, an include
# it cannot find or read. Two reviews in a row found lines libpam runs and the
# old "known password modules" rule could not see - comments, case, absolute
# paths, bracketed tokens, `-@include`, a Turkish locale - and each one was a
# login bypass. Under this rule each is a stack left unwired, with the reason
# printed. The repo owner chose this knowing it refuses stacks that work
# today, such as one with pam_ecryptfs or pam_mount below the keyring line.
# See JOURNAL.md, 2026-09-26.

# Modules allowed to run after pam_tpm_keyring_authtok in the auth phase. Each
# one either never looks at PAM_AUTHTOK or only reads it to unlock something,
# and none can turn it into a successful authentication:
#
#   permit deny                   fixed answers (autologin stacks end in permit)
#   nologin succeed_if localuser  account attributes
#   shells
#   faildelay faillock            delays and failure counting
#   echo warn env keyinit cap     messages, logging, environment, credentials
#   group
#   fprintd                       yes or no from the finger
#   gnome_keyring kwallet         read the token to unlock a keyring or a
#   kwallet5 oo7                  wallet, which is what it is for
#   tpm_keyring_authtok           this tool's own module
#
# None of them imports pam_get_authtok; pam_unix does (checked with nm on
# Ubuntu 26.04). That test alone could not replace this list: pam_extrausers,
# pam_userdb and pam_exec take the token through the general pam_get_item. A
# module that belongs here is added once someone has read what it does with
# the token, never by default.
#
# pam_oo7 was read in its 0.7.3 source (pam/src/lib.rs, the release Fedora 45
# ships): pam_sm_authenticate gets the user, reads PAM_AUTHTOK with
# pam_get_item, stores a copy with pam_set_data and returns PAM_SUCCESS - or
# pam_get_user's error, or PAM_AUTHTOK_RECOVER_ERR when the store fails. It
# compares the token with nothing, so it cannot tell a right one from a wrong
# one, and it takes no arguments in that phase. JOURNAL.md, 2026-12-19.
PAM_AFTER_TOKEN_MODULE_RE='^pam_(permit|deny|nologin|succeed_if|localuser|shells|faildelay|faillock|echo|warn|env|keyinit|cap|group|fprintd|gnome_keyring|oo7|kwallet|kwallet5|tpm_keyring_authtok)\.so$'

# Why the last pam_auth_insertion_point_is_safe() said no, in words install.sh
# prints next to the stack it did not wire.
PAM_INSERTION_REFUSAL=""

# Succeeds if every logical line in $1 may run after our module has set
# PAM_AUTHTOK. $2 is the search path includes are resolved against, $3 the
# include depth. Sets PAM_INSERTION_REFUSAL when it fails.
#
# The lines come from _pam_logical_lines(): comments cut, continuations
# joined, the type and a plain control in lower case. From there the grammar
# is strict on purpose. The type is one of the four phases (with or without
# libpam's leading dash) or `@include`. The control is one plain word, or one
# bracket expression that closes before a blank and holds no `[` or `\`. The
# module is a bare name. libpam accepts more than that - a bracketed type or
# module, `]` glued to the module, `\]` inside a bracket, `-@include` - and
# each of those let a password module through the old check. Here they are
# simply refused.
_pam_lines_are_harmless() {
  local lines="$1" path="$2" depth="$3" line type rest ctl mod inc
  while IFS= read -r line; do
    type="" rest=""
    read -r type rest <<<"$line"
    case "$type" in
      "") continue ;;
      account | -account | session | -session | password | -password) continue ;;
      @include)
        inc=""
        read -r inc _ <<<"$rest"
        _pam_include_is_harmless "$inc" "$path" "$depth" || return 1
        continue
        ;;
      auth | -auth) ;;
      *)
        PAM_INSERTION_REFUSAL="a line this tool does not read: $line"
        return 1
        ;;
    esac
    if [ "${rest:0:1}" = "[" ]; then
      ctl="${rest%%]*}]"
      rest="${rest#"$ctl"}"
      if [[ "$ctl" == *\\* || "${ctl:1}" == *"["* || ! "$rest" =~ ^[[:space:]] ]]; then
        PAM_INSERTION_REFUSAL="a control this tool does not read: $line"
        return 1
      fi
    else
      ctl=""
      read -r ctl rest <<<"$rest"
      case "$ctl" in
        include | substack)
          inc=""
          read -r inc _ <<<"$rest"
          _pam_include_is_harmless "$inc" "$path" "$depth" || return 1
          continue
          ;;
        required | requisite | sufficient | optional) ;;
        *)
          PAM_INSERTION_REFUSAL="a control this tool does not read: $line"
          return 1
          ;;
      esac
    fi
    mod=""
    read -r mod _ <<<"$rest"
    if [[ ! "$mod" =~ $PAM_AFTER_TOKEN_MODULE_RE ]]; then
      PAM_INSERTION_REFUSAL="${mod:-a line with no module} runs after the keyring line, and is not on the list of modules known to leave PAM_AUTHTOK alone"
      return 1
    fi
  done <<<"$lines"
  return 0
}

# Succeeds if the file included as $1 - found on $2 the way libpam finds it -
# may run in full after our module. An include that cannot be found or read
# is a refusal: libpam fails a service over a missing @include and a missing
# `auth include` at its own line (measured; JOURNAL.md, 2026-09-26), so a
# refusal costs at most a stack that works without the file.
_pam_include_is_harmless() {
  local name="$1" path="$2" depth="$3" inc_file
  if [ -z "$name" ]; then
    PAM_INSERTION_REFUSAL="an include that names no file"
    return 1
  fi
  if ! inc_file="$(pam_config_file "$name" "$path")"; then
    PAM_INSERTION_REFUSAL="it includes $name, which is in none of ${path//:/, }"
    return 1
  fi
  _pam_file_is_harmless "$inc_file" "$path" "$((depth + 1))"
}

# Succeeds if every line of the file $1 may run after our module.
_pam_file_is_harmless() {
  local f="$1" path="$2" depth="$3" lines rc=0
  # Include loops are legal to write, and libpam caps them; so does this.
  # Real stacks are one or two levels deep.
  if [ "$depth" -ge 8 ]; then
    PAM_INSERTION_REFUSAL="includes nest more than 8 deep at $f"
    return 1
  fi
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    PAM_INSERTION_REFUSAL="$f cannot be read"
    return 1
  fi
  lines="$(_pam_logical_lines "$f")" || rc=$?
  case "$rc" in
    0) ;;
    2)
      PAM_INSERTION_REFUSAL="$f continues a line past a comment or blank line, which libpam 1.5 and 1.7 read differently"
      return 1
      ;;
    *)
      PAM_INSERTION_REFUSAL="$f could not be read to the end"
      return 1
      ;;
  esac
  _pam_lines_are_harmless "$lines" "$path" "$depth"
}

# Prints the logical lines in $1 that follow its first auth-phase keyring line
# (PAM_KEYRING_AUTH_RE), and fails if there is no such line. A second keyring
# line - Fedora 45's pam_oo7.so under its pam_gnome_keyring.so - is one of the
# lines printed, and gets checked like any other.
_pam_lines_below_keyring() {
  local line seen=0
  while IFS= read -r line; do
    if [ "$seen" = 1 ]; then
      printf '%s\n' "$line"
      continue
    fi
    case "$line" in
      *pam_gnome_keyring* | *pam_oo7*) [[ ! "$line" =~ $PAM_KEYRING_AUTH_RE ]] || seen=1 ;;
    esac
  done <<<"$1"
  [ "$seen" = 1 ]
}

# Prints the logical lines in $1 that follow the first line naming the file
# $2 (resolved on $3). Returns 1 if no line names it, and 2 if the first one
# that does is not an include this tool reads - `-@include`, a bracketed
# token - since whatever follows it may then run after the file's lines
# without a check ever seeing it. A word "names" the file when it is the file's
# name, its absolute path, or either one in brackets.
_pam_lines_after_include_of() {
  local lines="$1" target="$2" path="$3" line inc type name="${2##*/}" seen=0
  while IFS= read -r line; do
    if [ "$seen" = 1 ]; then
      printf '%s\n' "$line"
      continue
    fi
    [[ " $line " == *[[:space:]/[]"$name"[][:space:]]* ]] || continue
    # the other phases never run our auth-phase line, whatever they include
    type=""
    read -r type _ <<<"$line"
    case "$type" in
      account | -account | session | -session | password | -password) continue ;;
    esac
    inc="$(_pam_include_target "$line")" || return 2
    [ "$(pam_config_file "$inc" "$path")" = "$target" ] || return 2
    seen=1
  done <<<"$lines"
  [ "$seen" = 1 ]
}

# Succeeds if no file that includes $1 runs anything after the include that
# our module's token could reach. libpam builds one stack out of a file and
# what it includes, so a `pam_unix.so try_first_pass` after `auth include
# gdm-password` in some other service would take the token as surely as one
# in gdm-password itself - and the old check only ever looked downwards
# (review of PR #20). Includers of includers are followed too.
#
# Every file on the search path counts, backups and all: a file with a dot in
# its name is no service, but libpam reads it when something includes it, so
# skipping it could skip a real link in the chain. That can refuse a stack
# over a stale copy that includes it, which no stock layout has.
_pam_includers_are_harmless() {
  local target="$1" path="$2" depth="${3:-0}" name dir f dirs=() lines rc below
  if [ "$depth" -ge 8 ]; then
    PAM_INSERTION_REFUSAL="files that include $target nest more than 8 deep"
    return 1
  fi
  name="${target##*/}"
  IFS=: read -r -a dirs <<<"$path"
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    # one grep per directory picks out the only files worth parsing: an
    # includer has to name the file it includes
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      [ "$f" != "$target" ] || continue
      [ "$(pam_config_file "${f##*/}" "$path")" = "$f" ] || continue
      rc=0
      lines="$(_pam_logical_lines "$f")" || rc=$?
      if [ "$rc" != 0 ]; then
        PAM_INSERTION_REFUSAL="${f##*/} names ${name}, and cannot be read cleanly to find out how"
        return 1
      fi
      rc=0
      below="$(_pam_lines_after_include_of "$lines" "$target" "$path")" || rc=$?
      [ "$rc" != 1 ] || continue
      if [ "$rc" = 2 ]; then
        PAM_INSERTION_REFUSAL="${f##*/} names ${name} in a line this tool does not read as an include"
        return 1
      fi
      if ! _pam_lines_are_harmless "$below" "$path" 0; then
        PAM_INSERTION_REFUSAL="${f##*/} includes ${name}, and after that: $PAM_INSERTION_REFUSAL"
        return 1
      fi
      _pam_includers_are_harmless "$f" "$path" "$((depth + 1))" || return 1
    done < <(grep -lF -- "$name" "$dir"/* 2>/dev/null)
  done
  return 0
}

# Succeeds if install.sh's writer and this check agree on where our line
# goes. The writer (pam_tpm_line_insert) inserts above the first *physical*
# line that matches PAM_KEYRING_AUTH_RE; this check looks below the first
# *logical* one. They are the same line when every physical line that matches
# is a whole logical line of its own - no comment on it, not part of a
# continuation - and there are as many physical matches as logical ones: then
# the two sets are the same lines, in the same order, and so are their first
# members. Otherwise our line could land above something no check looked at -
# `auth optional#x pam_gnome_keyring.so` above a pam_unix.so, say, which libpam
# ignores and sed does not (review of PR #20). $2 is the file's logical lines.
#
# Until 2026-12-19 this asked for exactly one keyring line, and the writer put
# our line above every one. Fedora 45's gdm stacks have two, pam_gnome_keyring
# and pam_oo7, one under the other (GitHub issue #31). Our line goes above the
# first now, once, and the second is checked as a line that runs after it.
_pam_keyring_anchor_is_single() {
  local f="$1" lines="$2" n raw prev="" logical
  n="$(grep -cE "$PAM_KEYRING_AUTH_RE" "$f" 2>/dev/null || true)"
  logical="$(grep -cE "$PAM_KEYRING_AUTH_RE" <<<"$lines" || true)"
  if [ "${n:-0}" = 0 ] || [ "$n" != "$logical" ]; then
    PAM_INSERTION_REFUSAL="its auth-phase keyring lines (pam_gnome_keyring.so, pam_oo7.so) are not all lines of their own: ${n:-0} as written, ${logical:-0} as libpam reads them"
    return 1
  fi
  while IFS= read -r raw || [ -n "$raw" ]; do
    if [[ "$raw" =~ $PAM_KEYRING_AUTH_RE ]]; then
      if [[ "$raw" == *"#"* || "$raw" =~ \\[[:space:]]*$ || "$prev" =~ \\[[:space:]]*$ ]]; then
        PAM_INSERTION_REFUSAL="a keyring line in it carries a comment or sits in a continued line"
        return 1
      fi
    fi
    prev="$raw"
  done <"$f"
  return 0
}

# Writes PAM_TPM_LINE into the file $1 in place, above its first physical line
# matching PAM_KEYRING_AUTH_RE, and nowhere else. pam_auth_insertion_point_is_safe()
# is what proves that line is the one it checked below. GNU sed's `0,/re/`
# range ends at the first match even on line 1. Run with sudo, as every write
# to a PAM file is; $2, when given, is the command to run it under ("" for none,
# which the tests use).
pam_tpm_line_insert() {
  local f="$1" runner="${2-sudo}"
  $runner sed -E -i "0,/${PAM_KEYRING_AUTH_RE}/{/${PAM_KEYRING_AUTH_RE}/i ${PAM_TPM_LINE}
}" "$f"
}

# Succeeds if it is safe to insert our module immediately above the first
# auth-phase keyring line in $1: nothing that runs after that
# point, in this file or in any file that includes it, could authenticate
# somebody with the PAM_AUTHTOK we are about to set. Sets
# PAM_INSERTION_REFUSAL to the reason when it says no.
#
# No keyring line means no insertion point, which is not the same as a safe
# one. The check does not reason about control flags or jumps: a module off
# the list below the keyring line is a refusal wherever the jumps would take
# the stack, because `optional` ordering is not worth splitting hairs over on
# a login path.
#
# A stack that already carries our line gets the same answer as without it:
# the line sits above the keyring line, where nothing is looked at.
# install.sh relies on that to re-check what it wired before.
#
# $2 is the search path includes are resolved against (PAM_CONFIG_PATH). $3,
# when given, is the service file $1's content is about to replace: $1 is then
# a draft in a scratch directory, and the files that include a stack are
# looked for by the name of the real one. pam_keyring_lines_can_be_added()
# checks a file that does not exist yet that way.
pam_auth_insertion_point_is_safe() {
  local f="$1" path="${2:-$PAM_CONFIG_PATH}" as="${3:-$1}" lines below rc=0
  PAM_INSERTION_REFUSAL=""
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    PAM_INSERTION_REFUSAL="it cannot be read"
    return 1
  fi
  lines="$(_pam_logical_lines "$f")" || rc=$?
  case "$rc" in
    0) ;;
    2)
      PAM_INSERTION_REFUSAL="it continues a line past a comment or blank line, which libpam 1.5 and 1.7 read differently"
      return 1
      ;;
    *)
      PAM_INSERTION_REFUSAL="it could not be read to the end"
      return 1
      ;;
  esac
  # Everything up to and including the keyring line runs before our module
  # does, so it cannot consume what we have not set yet.
  if ! below="$(_pam_lines_below_keyring "$lines")"; then
    PAM_INSERTION_REFUSAL="it has no auth-phase keyring line (pam_gnome_keyring.so or pam_oo7.so)"
    return 1
  fi
  _pam_keyring_anchor_is_single "$f" "$lines" || return 1
  _pam_lines_are_harmless "$below" "$path" 0 || return 1
  _pam_includers_are_harmless "$as" "$path" 0
}

# The line install.sh writes into a stack, and the sed expression that takes
# it back out. Shared so that install.sh (wiring a stack, or un-wiring one
# that no longer passes the check) and uninstall.sh agree on exactly which
# line is this tool's.
PAM_TPM_LINE='auth    optional        pam_tpm_keyring_authtok.so'
PAM_TPM_LINE_DELETE_SED='/pam_tpm_keyring_authtok\.so/d'

# --- a fingerprint stack with no keyring line at all ------------------------
#
# Everything above anchors on the auth-phase keyring line a stack already
# has. Fedora's gdm-fingerprint has none, in any phase:
# GDM's pam-redhat files leave the keyring out of the fingerprint stack, since
# a finger never produces a password to unlock it with. So the candidate grep
# in install.sh never matched it, the file was passed over without a word,
# and fingerprint logins on Fedora kept prompting for the keyring password.
# The same distribution's gdm-password does carry the lines. GitHub issue #23.
#
# For gdm-fingerprint, and only for it, install.sh therefore adds the keyring
# lines as well as its own:
#
#   PAM_TPM_LINE, then PAM_KEYRING_AUTH_LINE    after the stack's last line
#                                               in the auth phase
#   PAM_KEYRING_SESSION_LINE                    right before its last session
#                                               line when that line includes
#                                               postlogin, where gdm-password
#                                               has its own; after it otherwise
#
# None of the three can vote, which is what makes adding them safe at all
# (review of PR #24). Ours returns PAM_IGNORE, and the keyring lines say
# [default=ignore] where gdm-password says `optional`. pam_gnome_keyring's
# auth step returns PAM_SUCCESS even with no password to work with, and
# `optional` counts that success when nothing above has voted. gdm-password
# always has a vote above it, from the password stack it includes. A
# gdm-fingerprint someone has rewritten need not: with `auth sufficient
# pam_fprintd.so` and nothing after it, the optional line let a wrong finger
# in. Measured with pamtester and the real pam_gnome_keyring on libpam 1.5.2:
# refused before the edit, "successfully authenticated" after it. With
# [default=ignore] the stack decides exactly what it decided before.
#
# After the last auth line, not after the authenticator. Nothing in the file
# then runs after our module, so only the files that include this one are left
# for the insertion check to vet - and on Fedora, postlogin's auth phase
# (pam_ecryptfs, once ecryptfs is switched on) stays above it, where the token
# does not exist yet. The session line goes where gdm-password has its own:
# after pam_selinux's `open` and after pam_systemd (in the stack it includes),
# which pam_gnome_keyring needs to start the daemon in the user's context and
# runtime directory, and ahead of postlogin. Behind postlogin it was within
# reach of postlogin's jumps, which count on into the file that includes it:
# see _pam_phase_jumps() below.
#
# No password-phase line: gdm-fingerprint's password phase is a pam_deny.so.
#
# The keyring lines name one module: pam_gnome_keyring, or pam_oo7 on a
# machine whose secrets oo7-daemon keeps (Fedora 45 on; GitHub issue #31).
# pam_oo7 0.7.3 behaves the same in both places: its auth step returns
# PAM_SUCCESS with a token or without one, so it needs [default=ignore] for
# the same reason, and its session step, which hands the stored token to the
# user's daemon (starting it with auto_start), needs the user's runtime
# directory as well - Fedora 45's own gdm-password has
# `-session optional pam_oo7.so auto_start` in that same place. Never both
# modules: the token would go to a second daemon that keeps none of the
# user's secrets, which is a place it did not need to go.
# pam_keyring_module_pick() decides which; install.sh sets it with
# pam_keyring_module_use() before it plans. The lines of either module are
# this tool's to recognise and take out, whichever is set.
PAM_KEYRING_ADD_MODULES=(gnome_keyring oo7)

_pam_keyring_auth_line() { printf 'auth    [default=ignore] pam_%s.so' "$1"; }
_pam_keyring_session_line() { printf 'session [default=ignore] pam_%s.so auto_start' "$1"; }

# Sets the module the add path writes lines for: PAM_KEYRING_MODULE, and the
# two lines in PAM_KEYRING_AUTH_LINE and PAM_KEYRING_SESSION_LINE. Fails, and
# changes nothing, for a module that is not one of PAM_KEYRING_ADD_MODULES.
pam_keyring_module_use() {
  case "$1" in
    gnome_keyring | oo7) ;;
    *) return 1 ;;
  esac
  PAM_KEYRING_MODULE="$1"
  PAM_KEYRING_AUTH_LINE="$(_pam_keyring_auth_line "$1")"
  PAM_KEYRING_SESSION_LINE="$(_pam_keyring_session_line "$1")"
}
pam_keyring_module_use gnome_keyring

# Prints which daemon owns org.freedesktop.secrets on this user's session bus
# right now - gnome_keyring or oo7 - and fails when nobody does, when it is
# something else, or when there is no session bus to ask. Asking for the
# owner's process ID does not start anything: a name with no owner is an
# error, not an activation. The daemon is told apart by its process name,
# which any process of the same user could fake - and such a process could
# read the keyring itself anyway.
secret_service_daemon() {
  local out pid comm
  command -v busctl >/dev/null 2>&1 || return 1
  out="$(busctl --user call org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus GetConnectionUnixProcessID s org.freedesktop.secrets 2>/dev/null)" \
    || return 1
  pid="${out#u }"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  comm="$(cat "/proc/$pid/comm" 2>/dev/null)" || return 1
  case "$comm" in
    oo7-daemon) printf 'oo7\n' ;;
    gnome-keyring-d*) printf 'gnome_keyring\n' ;;
    *) return 1 ;;
  esac
}

# What the last pam_keyring_module_pick() chose, and why it said no.
PAM_KEYRING_MODULE_PICK=""
PAM_KEYRING_MODULE_REFUSAL=""

# Sets PAM_KEYRING_MODULE_PICK to the keyring module the add path should name
# on this machine, given the PAM module directory $1: the one of pam_gnome_keyring.so and pam_oo7.so
# that is installed, or, with both installed, the one whose daemon keeps the
# user's secrets right now (secret_service_daemon). Fails, with
# PAM_KEYRING_MODULE_REFUSAL set, when neither is installed, or both are and
# no running daemon says which: guessing would send the token to a daemon
# that has no use for it, or unlock nothing.
#
# Both answers are variables, not output: called in a $(...), the function
# would set the reason in a subshell, and the caller would print an empty one.
pam_keyring_module_pick() {
  local dir="$1" gk=false oo=false owner
  PAM_KEYRING_MODULE_PICK=""
  PAM_KEYRING_MODULE_REFUSAL=""
  [ -n "$dir" ] && [ -f "$dir/pam_gnome_keyring.so" ] && gk=true
  [ -n "$dir" ] && [ -f "$dir/pam_oo7.so" ] && oo=true
  if [ "$gk" = true ] && [ "$oo" = false ]; then
    PAM_KEYRING_MODULE_PICK=gnome_keyring
  elif [ "$oo" = true ] && [ "$gk" = false ]; then
    PAM_KEYRING_MODULE_PICK=oo7
  elif [ "$gk" = false ]; then
    PAM_KEYRING_MODULE_REFUSAL="it has no keyring line, and neither pam_gnome_keyring.so nor pam_oo7.so is installed to add one with (gnome-keyring-pam or pam_oo7 on Fedora)"
    return 1
  elif owner="$(secret_service_daemon)"; then
    PAM_KEYRING_MODULE_PICK="$owner"
  else
    PAM_KEYRING_MODULE_REFUSAL="it has no keyring line, and both pam_gnome_keyring.so and pam_oo7.so are installed: run this from a terminal in your desktop session, where the running secrets daemon tells which of the two keeps your secrets"
    return 1
  fi
}

# The only service this is done for: the one GDM verifies a finger through.
PAM_FINGERPRINT_SERVICE=gdm-fingerprint

# Filters stdin to stdout. `add` writes the three lines in the places described
# above, naming the module $2 (default PAM_KEYRING_MODULE). `remove` takes
# exactly those lines out again, byte for byte and nothing else - ours, and the
# two keyring lines of every module in PAM_KEYRING_ADD_MODULES, whichever an
# earlier run wrote. A line belongs to the auth phase if its type is auth or -auth,
# to the session phase if it is session or -session, and to both if it is an
# @include, which pulls in every phase. awk prints every line with a newline,
# so `add` also ends a last line that had none.
#
# C locale, so that the type is folded the way libpam folds it (see
# _pam_logical_lines). Physical lines, which is only right for a file with no
# continuations - pam_keyring_lines_can_be_added() requires that.
_pam_keyring_lines_rewrite() {
  local module="${2:-$PAM_KEYRING_MODULE}"
  LC_ALL=C awk -v mode="$1" -v tpm="$PAM_TPM_LINE" \
    -v auth="$(_pam_keyring_auth_line "$module")" \
    -v session="$(_pam_keyring_session_line "$module")" \
    -v auth_gk="$(_pam_keyring_auth_line gnome_keyring)" \
    -v session_gk="$(_pam_keyring_session_line gnome_keyring)" \
    -v auth_oo7="$(_pam_keyring_auth_line oo7)" \
    -v session_oo7="$(_pam_keyring_session_line oo7)" '
    # splits l, comment cut, into the global w; returns the word count
    function words(l) {
      sub(/#.*/, "", l)
      return split(l, w)
    }

    function phase(l,   t) {
      if (words(l) == 0) return ""
      t = tolower(w[1])
      if (t == "auth" || t == "-auth") return "auth"
      if (t == "session" || t == "-session") return "session"
      if (t == "@include" || t == "-@include") return "both"
      return "other"
    }

    # whether l includes postlogin, by name or by path
    function includes_postlogin(l,   n, t, c, name) {
      n = words(l)
      t = tolower(w[1])
      c = tolower(w[2])
      if (t == "@include" || t == "-@include") name = w[2]
      else if (n >= 3 && (c == "include" || c == "substack")) name = w[3]
      else return 0
      sub(/.*\//, "", name)
      return name == "postlogin"
    }

    mode == "remove" {
      if ($0 != tpm && $0 != auth_gk && $0 != session_gk \
        && $0 != auth_oo7 && $0 != session_oo7) print
      next
    }

    {
      line[NR] = $0
      p = phase($0)
      if (p == "auth" || p == "both") last_auth = NR
      if (p == "session" || p == "both") last_session = NR
    }

    END {
      if (mode != "add") exit
      ahead = last_session && includes_postlogin(line[last_session])
      for (i = 1; i <= NR; i++) {
        if (i == last_session && ahead) print session
        print line[i]
        if (i == last_auth) { print tpm; print auth }
        if (i == last_session && !ahead) print session
      }
    }'
}

pam_keyring_lines_add() {
  _pam_keyring_lines_rewrite add "${1:-}"
}

pam_keyring_lines_remove() {
  _pam_keyring_lines_rewrite remove
}

# One filter per module, for the provenance check, which takes filter names.
_pam_keyring_lines_add_gnome_keyring() { pam_keyring_lines_add gnome_keyring; }
_pam_keyring_lines_add_oo7() { pam_keyring_lines_add oo7; }

# Prints what pam_keyring_lines_add() would do to $1, the way install.sh's
# plan shows it: every added line marked +, the lines around it for context,
# and "..." between the places. Worked out from the file itself, so the plan
# shows where the lines go in this file rather than a description of it.
pam_keyring_lines_preview() {
  pam_keyring_lines_add <"$1" | LC_ALL=C awk -v tpm="$PAM_TPM_LINE" \
    -v auth="$PAM_KEYRING_AUTH_LINE" -v session="$PAM_KEYRING_SESSION_LINE" '
    { l[NR] = $0; ours[NR] = ($0 == tpm || $0 == auth || $0 == session) }
    END {
      for (i = 1; i <= NR; i++) {
        if (!ours[i] && (!(ours[i - 1] || ours[i + 1]) || l[i] ~ /^[[:space:]]*$/)) continue
        if (shown && i > shown + 1) print "       ..."
        printf "     %s %s\n", (ours[i] ? "+" : " "), l[i]
        shown = i
      }
    }'
}

# --- jumps, and the lines this tool adds ------------------------------------
#
# A number in a control field ([success=1 default=ignore]) is a jump: libpam
# skips that many modules, counted from where the line sits. A line added to a
# stack lands in the range of every jump that spans it, and that jump then
# skips the new line in place of the last one it used to skip. A jump that ran
# past the end of its phase - which libpam fails as a "bad jump" - lands on
# the new line instead and stops failing. The new line can vote nothing and
# still change who gets in that way.
#
# An include or @include pulls the other file's lines in where it stands, and
# its jumps count on into the file around it. Measured with pamtester on
# libpam 1.5.2 and 1.7.2: a session phase whose included postlogin jumped one
# past its own end failed, and opened once a line stood after the include.
# A substack is the exception, one module to the stack around it, with its
# jumps kept inside. Review of PR #24.

# Prints one line per module that libpam strings together for the phase $2
# (auth or session) out of the logical lines $1, in order: the longest jump
# its control can take, 0 for none. Includes are followed, found on $3, and a
# substack counts once. With $4, a regex, it stops before the first line of $1
# itself that matches. Fails with 2 when it cannot tell: an include it cannot
# find or read cleanly, includes nested more than 8 deep, or a bracketed
# control it does not read.
#
# Printing nothing is an answer too: libpam has no module of that phase for
# the file, and runs "other"'s (libpam 1.5.2), or refuses after an @include
# of a file with none (1.7.2). Measured with pamtester.
_pam_phase_jumps() {
  local lines="$1" phase="$2" path="$3" stop="${4:-}" depth="${5:-0}"
  local line t rest ctl name more n max
  [ "$depth" -lt 8 ] || return 2
  while IFS= read -r line; do
    if [ -n "$stop" ] && [[ "$line" =~ $stop ]]; then return 0; fi
    t="" rest=""
    read -r t rest <<<"$line"
    case "$t" in
      @include | -@include)
        name=""
        read -r name _ <<<"$rest"
        _pam_include_jumps "$name" "$phase" "$path" "$depth" || return 2
        continue
        ;;
      "$phase" | "-$phase") ;;
      *) continue ;;
    esac
    if [ "${rest:0:1}" = "[" ]; then
      ctl="${rest%%]*}"
      if [ "$ctl" = "$rest" ] || [[ "${ctl:1}" == *"["* || "$ctl" == *\\* ]]; then
        return 2
      fi
      max=0 more="$ctl"
      while [[ "$more" =~ =([0-9]+)(.*)$ ]]; do
        n="${BASH_REMATCH[1]}" more="${BASH_REMATCH[2]}"
        # longer than any stack anyway, and kept away from bash's octal
        [ "${#n}" -le 4 ] || n=9999
        n=$((10#$n))
        [ "$n" -le "$max" ] || max="$n"
      done
      printf '%s\n' "$max"
      continue
    fi
    ctl="" name=""
    read -r ctl name _ <<<"$rest"
    case "$ctl" in
      include)
        _pam_include_jumps "$name" "$phase" "$path" "$depth" || return 2
        ;;
      substack)
        { [ -n "$name" ] && pam_config_file "$name" "$path" >/dev/null; } || return 2
        printf '0\n'
        ;;
      *) printf '0\n' ;;
    esac
  done <<<"$lines"
  return 0
}

# What the file named $1, found on $3, puts into the phase $2.
_pam_include_jumps() {
  local name="$1" phase="$2" path="$3" depth="$4" file lines
  [ -n "$name" ] || return 2
  file="$(pam_config_file "$name" "$path")" || return 2
  { [ -f "$file" ] && [ -r "$file" ]; } || return 2
  lines="$(_pam_logical_lines "$file")" || return 2
  _pam_phase_jumps "$lines" "$phase" "$path" "" "$((depth + 1))"
}

# Succeeds if no jump in the phase $2 of the logical lines $1, ahead of the
# first line matching the regex $3, reaches that line - a line this tool puts
# there, which every jump across it would now count. Includes are found on
# $4. Sets PAM_INSERTION_REFUSAL when it says no.
_pam_jumps_stop_short_of() {
  local lines="$1" phase="$2" stop="$3" path="$4" jumps rc=0 i k arr=()
  jumps="$(_pam_phase_jumps "$lines" "$phase" "$path" "$stop")" || rc=$?
  if [ "$rc" != 0 ]; then
    PAM_INSERTION_REFUSAL="the jumps in its $phase phase could not be counted (an include missing, unreadable or nested too deep, or a control this tool does not read)"
    return 1
  fi
  [ -z "$jumps" ] || mapfile -t arr <<<"$jumps"
  k="${#arr[@]}"
  for i in "${!arr[@]}"; do
    # module i+1 skips the next arr[i] modules; the new line is module k+1
    if [ $((i + 1 + arr[i])) -gt "$k" ]; then
      PAM_INSERTION_REFUSAL="a jump in its $phase phase reaches where the new line goes, and would land elsewhere with it there"
      return 1
    fi
  done
  return 0
}

# Succeeds if the lines pam_keyring_lines_add() put into $1 are out of every
# jump's reach: nothing in the auth phase ahead of our module jumps as far as
# it, nor anything in the session phase as far as the keyring line. Run on
# the edited file, so the places checked are the places written. Includes are
# found on $2. Sets PAM_INSERTION_REFUSAL when it says no.
_pam_keyring_lines_out_of_reach() {
  local f="$1" path="$2" lines
  if ! lines="$(_pam_logical_lines "$f")"; then
    PAM_INSERTION_REFUSAL="it could not be read cleanly"
    return 1
  fi
  _pam_jumps_stop_short_of "$lines" auth \
    '^[[:space:]]*-?auth[[:space:]].*pam_tpm_keyring_authtok\.so' "$path" || return 1
  _pam_jumps_stop_short_of "$lines" session \
    '^[[:space:]]*-?session[[:space:]].*pam_(gnome_keyring|oo7)\.so' "$path"
}

# Succeeds if install.sh may add the keyring lines to the service file $1:
#
# - it has no auth-phase keyring line, and names no keyring module
#   (pam_gnome_keyring, pam_oo7) nor this tool's module anywhere else,
#   comments included. A file with a
#   keyring line in some other phase is somebody's own arrangement, and adding
#   a second one is not this tool's call;
# - it has no continuations, so the filter's physical lines are libpam's
#   logical ones, and it reads to the end;
# - its auth phase and its session phase each have a module, counted the way
#   libpam strings them together. A file with none in a phase gets that phase
#   from "other", or fails it, and a line added there would take its place.
#   Until the review of PR #24 any @include counted for both phases, whatever
#   the included file held, so `@include common-session` passed for an auth
#   phase - and the auth phase libpam then built was our two lines alone;
# - the file as it would be afterwards passes pam_auth_insertion_point_is_safe(),
#   includers and all, and no jump ahead of the added lines reaches them. The
#   draft is written to a scratch directory and checked there, under the real
#   file's name.
#
# Sets PAM_INSERTION_REFUSAL when it says no. $2 is the include search path.
pam_keyring_lines_can_be_added() {
  local f="$1" path="${2:-$PAM_CONFIG_PATH}" lines phase modules rc=0 scratch verdict=0
  PAM_INSERTION_REFUSAL=""
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    PAM_INSERTION_REFUSAL="it cannot be read"
    return 1
  fi
  if grep -qE "$PAM_KEYRING_AUTH_RE" "$f"; then
    PAM_INSERTION_REFUSAL="it has an auth-phase keyring line of its own"
    return 1
  fi
  if grep -q pam_tpm_keyring_authtok "$f"; then
    PAM_INSERTION_REFUSAL="this tool's line is in it, but no auth-phase keyring line - edited by hand since it was wired?"
    return 1
  fi
  if grep -qE 'pam_gnome_keyring|pam_oo7' "$f"; then
    PAM_INSERTION_REFUSAL="it names $(grep -oE 'pam_(gnome_keyring|oo7)' "$f" | head -n 1).so, but in no auth line - an arrangement of its own"
    return 1
  fi
  if ! pam_config_has_no_line_continuations "$f"; then
    PAM_INSERTION_REFUSAL="it has no keyring line, and continues a line with a backslash"
    return 1
  fi
  lines="$(_pam_logical_lines "$f")" || rc=$?
  if [ "$rc" != 0 ]; then
    PAM_INSERTION_REFUSAL="it could not be read to the end"
    return 1
  fi
  for phase in auth session; do
    rc=0
    modules="$(_pam_phase_jumps "$lines" "$phase" "$path")" || rc=$?
    if [ "$rc" != 0 ]; then
      PAM_INSERTION_REFUSAL="it has no keyring line, and what its $phase phase includes could not be followed"
      return 1
    fi
    if [ -z "$modules" ]; then
      PAM_INSERTION_REFUSAL="it has no keyring line, and no $phase phase of its own to add one to"
      return 1
    fi
  done
  if ! scratch="$(mktemp -d)"; then
    PAM_INSERTION_REFUSAL="no scratch directory to check the edited file in"
    return 1
  fi
  pam_keyring_lines_add <"$f" >"$scratch/${f##*/}"
  if ! pam_auth_insertion_point_is_safe "$scratch/${f##*/}" "$path" "$f" \
    || ! _pam_keyring_lines_out_of_reach "$scratch/${f##*/}" "$path"; then
    verdict=1
  fi
  rm -rf -- "$scratch"
  return "$verdict"
}

# Succeeds if $1 has the shape pam_keyring_lines_add() gives a file: the three
# lines, each exactly once and exactly where it puts them, and nothing else
# that names the keyring or this tool's module - proved by round trip, as
# pam_fprintd_stack_is_generated() proves the attempt stack: take the lines
# out, put them back, and require the file byte for byte.
#
# Shape is not provenance. The same lines can be written by hand - README shows
# them - and the round trip cannot tell. So nothing takes the keyring lines
# out on the strength of this alone (review of PR #24); only
# pam_keyring_exact_original() says they are this tool's. This is for checking
# install.sh's own draft before it is written, and for finding the files the
# add-path checks apply to.
#
# Either module's lines count (PAM_KEYRING_ADD_MODULES), whichever the run
# that wrote them picked; pam_keyring_lines_module() prints which.
pam_keyring_lines_are_ours() {
  pam_keyring_lines_module "$1" >/dev/null
}

# Prints the keyring module whose lines give $1 the shape
# pam_keyring_lines_are_ours() asks for, and fails when neither module's do.
pam_keyring_lines_module() {
  local f="$1" l m ok
  [ -f "$f" ] || return 1
  # `< <(...)`, not a pipe into grep -q: see _pam_logical_lines().
  if grep -qE "$PAM_KEYRING_MENTION_RE" < <(pam_keyring_lines_remove <"$f"); then
    return 1
  fi
  for m in "${PAM_KEYRING_ADD_MODULES[@]}"; do
    ok=true
    for l in "$PAM_TPM_LINE" "$(_pam_keyring_auth_line "$m")" "$(_pam_keyring_session_line "$m")"; do
      [ "$(grep -cxF -- "$l" "$f" 2>/dev/null || true)" = 1 ] || ok=false
    done
    [ "$ok" = true ] || continue
    if pam_keyring_lines_remove <"$f" | pam_keyring_lines_add "$m" | cmp -s - "$f"; then
      printf '%s\n' "$m"
      return 0
    fi
  done
  return 1
}

# Prints the newest .bak-<timestamp> copy of $1 that names neither the keyring
# nor this tool's module, and that adding the three lines turns into what is
# on disk now, byte for byte - and fails when there is none. Such a copy is
# the proof that the keyring lines in $1 are this tool's: install.sh takes it
# right before it adds them, and nothing else leaves one behind. Lines somebody
# wrote by hand, even byte for byte the same, come with no keyring-free
# ancestor that adds up to the file: install.sh's backup of such a file, taken
# when it wired the file the ordinary way, has the keyring lines in it. With no
# such copy, uninstall.sh and install.sh take out only this tool's own line,
# and say so (review of PR #24).
#
# Restoring the copy is exact even for a file the filter could not give back
# byte for byte - one whose last line had no newline - and a stale copy can
# never pass, for the same reason as in pam_fprintd_exact_original().
#
# Either module's lines count, the way pam_keyring_lines_are_ours() counts them.
pam_keyring_exact_original() {
  _pam_exact_original "$1" _pam_keyring_backup_is_keyringless \
    _pam_keyring_lines_add_gnome_keyring _pam_keyring_lines_add_oo7
}

_pam_keyring_backup_is_keyringless() {
  ! grep -qE "$PAM_KEYRING_MENTION_RE" "$1"
}

# Succeeds if a stack that already carries this tool's line may keep it:
# pam_auth_insertion_point_is_safe(), and for a file of the shape the keyring
# lines are added in, the jump check they were added under as well - an
# include can have changed since. install.sh asks this of every wired stack,
# when it plans and again right before it writes. A file with this tool's line
# and no keyring line under it fails, and gets the line taken back out: no
# check has looked at what runs after it. Sets PAM_INSERTION_REFUSAL.
pam_wired_stack_is_safe() {
  local f="$1" path="${2:-$PAM_CONFIG_PATH}"
  pam_auth_insertion_point_is_safe "$f" "$path" || return 1
  if pam_keyring_lines_are_ours "$f"; then
    _pam_keyring_lines_out_of_reach "$f" "$path" || return 1
  fi
  return 0
}

# Prints the services libpam reads from a directory on $2 (default
# PAM_CONFIG_PATH) other than $1 (default /etc/pam.d) that install.sh would
# have something to do in: one with an auth-phase keyring line, or the
# fingerprint service itself. install.sh edits $1 only, and its other scans
# read nothing else, so these used to be passed over in silence - a distro
# shipping gdm-fingerprint in /usr/lib/pam.d alone would have gone the way
# issue #23 went (review of PR #24). A copy shadowed by one of the same name
# earlier on the path is never read, and is not listed.
pam_stacks_outside() {
  local editable="${1:-/etc/pam.d}" path="${2:-$PAM_CONFIG_PATH}" dir f dirs=()
  IFS=: read -r -a dirs <<<"$path"
  for dir in "${dirs[@]}"; do
    { [ -n "$dir" ] && [ "$dir" != "$editable" ]; } || continue
    for f in "$dir"/*; do
      [ -f "$f" ] || continue
      if [[ "$f" =~ $PAM_NON_SERVICE_RE ]]; then continue; fi
      [ "$(pam_config_file "${f##*/}" "$path")" = "$f" ] || continue
      if [ "${f##*/}" = "$PAM_FINGERPRINT_SERVICE" ] \
        || grep -qE "$PAM_KEYRING_AUTH_RE" "$f"; then
        printf '%s\n' "$f"
      fi
    done
  done
  return 0
}

# --- gdm-fingerprint copied in from the vendor directory --------------------
#
# Fedora 45's gdm (51.2) ships all of its PAM files in /usr/lib/pam.d and none
# in /etc/pam.d. The upgrade from 44 renamed the ones earlier runs had edited
# to .rpmsave, libpam went back to the vendor files, and this tool's module
# stopped running at all (GitHub issue #31). install.sh edits /etc/pam.d only,
# so for gdm-fingerprint - the stack this tool exists for - it offers to create
# /etc/pam.d/gdm-fingerprint as a copy of the vendor file with the three lines
# added, as it offers a copy of polkit-1 (2026-10-21). The copy replaces the
# vendor file for good: gdm's updates to that file stop reaching the machine,
# and the question says so. The repo owner's call, 2026-12-19.

# Basename of the marker install.sh writes in $DATA_DIR once it has created
# the copy. With it, uninstall.sh may delete the copy - only while the copy is
# still the vendor file plus the three lines, byte for byte - and install.sh
# can tell that gdm has updated the vendor file since. The same rule
# PAM_POLKIT_FPRINTD_MARKER follows.
PAM_FINGERPRINT_COPY_MARKER="gdm-fingerprint-copy"

# Prints the file libpam reads gdm-fingerprint from when the directory $1
# (default /etc/pam.d) has none, looked up on $2 (default PAM_CONFIG_PATH):
# the vendor file a copy would be made of. Fails when $1 has one - a broken
# link or anything else by that name included - or when libpam reads none.
pam_fingerprint_vendor_stack() {
  local editable="${1:-/etc/pam.d}" path="${2:-$PAM_CONFIG_PATH}" f
  [ ! -e "$editable/$PAM_FINGERPRINT_SERVICE" ] || return 1
  [ ! -L "$editable/$PAM_FINGERPRINT_SERVICE" ] || return 1
  f="$(pam_config_file "$PAM_FINGERPRINT_SERVICE" "$path")" || return 1
  [ "${f%/*}" != "$editable" ] || return 1
  printf '%s\n' "$f"
}

# Succeeds if the file $1 is the vendor file $2 plus the three lines
# pam_keyring_lines_add() writes, and nothing else: what install.sh created,
# untouched since, and with a vendor file gdm has not changed since. `awk 1`
# ends a last line that had no newline, as the filter does.
pam_fingerprint_copy_is_pristine() {
  local copy="$1" vendor="$2"
  [ -f "$copy" ] && [ -f "$vendor" ] || return 1
  pam_keyring_lines_are_ours "$copy" || return 1
  pam_keyring_lines_remove <"$copy" | cmp -s - <(awk 1 "$vendor")
}

# --- writing a PAM file -----------------------------------------------------

# Backs the PAM file $1 up before its first change in this run, as
# $1.bak-$RUN_TS: one copy per run, holding what was there before the run
# touched it. RUN_TS is the caller's - install.sh and uninstall.sh each set
# one for the whole run.
backup_pam_file() {
  local f="$1" bak="$1.bak-$RUN_TS"
  [ -e "$bak" ] || sudo cp "$f" "$bak"
}

# Puts the content of the file $2 onto the PAM file $1, the way every
# whole-file write here goes: $1 backed up first, then copied *onto* rather
# than replaced, so its mode, owner and SELinux label stay what the
# distribution shipped. One place for the sequence, which install.sh and
# uninstall.sh used to repeat at every write (review of PR #24).
pam_file_write() {
  backup_pam_file "$1" && sudo cp "$2" "$1"
}

# --- SELinux ----------------------------------------------------------------
#
# The helper runs in whatever SELinux domain the PAM stack runs in. Under GDM -
# and under every display manager Fedora packages - that is xdm_t, and
# Fedora's policy does not let xdm_t open the TPM. Every tpm2_* call the helper
# makes then fails with "Failed to open specified TCTI device file
# /dev/tpmrm0: Permission denied", root or not, at every fingerprint login and
# unlock, and the keyring stays locked. A typed password never needs it.
# Measured on Fedora 44, enforcing, in a VM with a software TPM: the AVC is
# `denied { read write } ... scontext=...xdm_t... tcontext=...tpm_device_t...
# tclass=chr_file`. GitHub issue #23, JOURNAL.md 2026-10-05.
#
# The fix is the one-rule policy module in selinux/, which install.sh loads
# with semodule. It lets all of xdm_t open the TPM, not only the helper -
# README.md, "SELinux", says what that gives up.

SELINUX_MODULE_NAME=tpm_keyring_unlock

# Succeeds if SELinux is enabled, enforcing or permissive.
selinux_is_enabled() {
  [ -e "${SELINUXFS:-/sys/fs/selinux}/enforce" ]
}

# Asks the running kernel whether the domain in $1 (default: GDM's) may open
# the TPM device $2 (default /dev/tpmrm0) for reading and writing. Returns 0
# for yes, 1 for no, and 2 when it cannot ask - no selinuxfs, a type the
# loaded policy does not have, or a caller the kernel will not answer.
#
# selinuxfs's `access` file is the kernel's own access-decision interface:
# write "scontext tcontext class", read back the allowed permissions as a hex
# mask. It needs neither root nor setools, and it answers for the policy
# actually loaded, whoever's module granted what. It is not open to every
# process, though, whatever its mode bits say: the kernel answers only a
# caller whose own domain has `security { compute_av }`, and fails the write
# for any other (sel_write_access). A login confined to a domain without it
# gets 2 here, and install.sh says it could not check (review of PR #24).
selinux_domain_may_use_tpm() {
  local scon="${1:-system_u:system_r:xdm_t:s0}" dev="${2:-/dev/tpmrm0}"
  local fs="${SELINUXFS:-/sys/fs/selinux}" tcon idx perm bit want=0 allowed="" rest fd
  tcon="$(stat -c %C -- "$dev" 2>/dev/null)" || return 2
  [ -n "$tcon" ] || return 2
  idx="$(cat "$fs/class/chr_file/index" 2>/dev/null)" || return 2
  for perm in open read write; do
    bit="$(cat "$fs/class/chr_file/perms/$perm" 2>/dev/null)" || return 2
    want=$(( want | (1 << (bit - 1)) ))
  done
  # The braces matter. `exec {fd}<>file 2>/dev/null` would send this whole
  # shell's stderr to /dev/null for good - exec applies every redirection on
  # its line to the shell itself - and install.sh's prompts, which `read -p`
  # writes to stderr, vanished with it. The VM test caught exactly that: the
  # plan printed, and the question after it never appeared.
  { exec {fd}<>"$fs/access"; } 2>/dev/null || return 2
  # One write, one read, on the same descriptor: that is the transaction. The
  # answer carries no newline, so read's status is no use - its content is.
  if ! printf '%s %s %s' "$scon" "$tcon" "$idx" 1>&"$fd" 2>/dev/null; then
    exec {fd}>&-
    return 2
  fi
  read -r allowed rest <&"$fd" || true
  exec {fd}>&-
  [[ "$allowed" =~ ^[0-9a-fA-F]+$ ]] || return 2
  [ $(( 0x$allowed & want )) -eq "$want" ]
}

# --- the power-button LED (optional) -------------------------------------------
#
# On a Framework laptop the fingerprint reader sits in the power button, and
# nothing shows when it is waiting for a finger. install.sh offers a small
# service that blinks the button's LED meanwhile: led/tpm-keyring-led.sh, run
# by tpm-keyring-led.service as a system user of its own with no
# capabilities, which a udev rule lets write that LED and nothing else. It has
# nothing to do with the keyring: it is offered in the same run because this
# tool is where its owner's fingerprint setup lives. README.md, "Power-button
# LED"; JOURNAL.md, 2026-11-15. The idea is framework-fingerprint-led-blink's,
# by alejandroqh.
#
# The whole of the install lives here rather than in install.sh, so that
# test/led-test.sh runs these very functions against stand-in paths. A copy
# of them driven by hand missed that /etc/sysusers.d does not exist on Ubuntu,
# Debian or Arch (review, 2026-11-15). The caller sets three things:
#   LED_SRC_DIR      where the unit, udev rule and sysusers file are
#   LED_BIN          the watcher the unit runs
#   LED_WATCHER_SRC  the watcher to copy to LED_BIN, or empty when a package
#                    owns LED_BIN and it is run where it is

LED_NAME=tpm-keyring-led
LED_GROUP=tpm-keyring-led
# The system user the unit runs as (User=). The sysusers file creates it with
# a group of the same name, LED_GROUP. Not a DynamicUser= throwaway user:
# dbus-daemon, the system bus on Debian and Ubuntu, cannot resolve those and
# turns them away (the unit file; JOURNAL.md, 2026-11-16).
LED_USER=tpm-keyring-led
LED_UNIT="/etc/systemd/system/$LED_NAME.service"
LED_RULE="/etc/udev/rules.d/90-$LED_NAME.rules"
LED_SYSUSERS="/etc/sysusers.d/$LED_NAME.conf"
# Where the hand-rolled install puts the watcher, beside the unseal helper. A
# package ships it in its libexec directory instead.
LED_BIN_LOCAL="/usr/local/sbin/$LED_NAME"
# The first line of the unit, the udev rule and the sysusers file as led/
# ships them. A file by one of those names without it is not this tool's to
# replace or remove.
LED_FILE_MARKER='# tpm-keyring-unlock: power-button LED'
# The power-button LED: chromeos:white:power on most models, the multicolour
# chromeos:multicolor:power on the older Framework 13 (Intel 11th-13th gen).
# NOTE: led/tpm-keyring-led.sh (LED_CANDIDATES) and the udev rule (KERNEL==)
# name the same two, and the rule the same attributes. Neither can read this
# file, so test/led-test.sh holds all three to each other.
LED_SYSFS_NAMES=(chromeos:white:power chromeos:multicolor:power)
# The attributes the udev rule hands to LED_GROUP.
LED_ATTRS=(trigger brightness multi_intensity)
# framework-fingerprint-led-blink's own service. Two blinkers would fight
# over one LED, so with that one installed this tool offers nothing.
LED_UPSTREAM_UNIT=framework-fingerprint-led-blink.service
# The directories led_service_install() had to create, for its rollback.
LED_CREATED_DIRS=()

# Prints the power-button LED's sysfs directory, and succeeds, only on a
# Framework laptop with that LED under the EC's control. Every condition is
# one the feature needs, and the owner's call (2026-11-15) is that nobody
# else is asked about it:
#   - DMI says Framework, and a laptop: every Framework laptop so far keeps
#     the reader in the power button, the Desktop has none there, and other
#     ChromeOS-EC machines expose the same LED with no reader in the button.
#     Product names start "Laptop" on all of them, the first 13s included.
#   - the LED is one of LED_SYSFS_NAMES;
#   - it offers the chromeos-auto trigger, which hands it back to the EC.
#     The watcher only ever takes an LED from that trigger and returns it
#     there.
# LED_SYSFS and DMI_DIR are overridable for the test suite.
framework_power_led() {
  local leds="${LED_SYSFS:-/sys/class/leds}" dmi="${DMI_DIR:-/sys/class/dmi/id}"
  local vendor="" product="" name d t
  { vendor="$(<"$dmi/sys_vendor")"; } 2>/dev/null || return 1
  { product="$(<"$dmi/product_name")"; } 2>/dev/null || return 1
  [ "$vendor" = Framework ] || return 1
  [[ "$product" == Laptop* ]] || return 1
  for name in "${LED_SYSFS_NAMES[@]}"; do
    d="$leds/$name"
    { t="$(<"$d/trigger")"; } 2>/dev/null || continue
    [[ " $t " == *" chromeos-auto "* || " $t " == *" [chromeos-auto] "* ]] || continue
    printf '%s\n' "$d"
    return 0
  done
  return 1
}

# Succeeds when the file $1 is one this tool installed: it is there, and its
# first line is the marker. Read with `read`, not head | grep -q, for the
# reason _pam_logical_lines gives.
led_file_is_ours() {
  local first=""
  [ -f "$1" ] || return 1
  IFS= read -r first <"$1" || [ -n "$first" ] || return 1
  [ "$first" = "$LED_FILE_MARKER" ]
}

# Succeeds when the watcher file $1 is this tool's: the marker is its second
# line, under the shebang. The hand-rolled install copies it to
# /usr/local/sbin, a path anything else could have taken first.
led_watcher_is_ours() {
  local first="" second=""
  [ -f "$1" ] || return 1
  { IFS= read -r first && IFS= read -r second; } <"$1" 2>/dev/null || return 1
  [ "$second" = "$LED_FILE_MARKER" ]
}

# Succeeds when the LED service's unit is installed, and is this tool's.
led_service_installed() {
  led_file_is_ours "$LED_UNIT"
}

# Succeeds when systemd knows framework-fingerprint-led-blink's service, in
# whatever directory it was installed to (its installer: /etc; its AUR
# package: /usr/lib). Captured rather than piped, for pipefail.
led_upstream_present() {
  local out
  out="$(systemctl list-unit-files --no-legend "$LED_UPSTREAM_UNIT" 2>/dev/null || true)"
  [[ "$out" == *"$LED_UPSTREAM_UNIT"* ]]
}

# Succeeds, printing why, when something by one of this tool's names is there
# and is not this tool's: a unit, udev rule or sysusers file without the
# marker, a file where the hand-rolled install would copy the watcher, or the
# group with no sysusers file of this tool's to have created it. Installing over any of them would be taking over state this tool did
# not create - a group somebody already uses would get the LED, and uninstall
# would later delete it. install.sh asks nothing while this holds, and
# led_service_install() checks it again before it writes.
led_install_conflict() {
  local f
  for f in "$LED_UNIT" "$LED_RULE" "$LED_SYSUSERS"; do
    if [ -e "$f" ] && ! led_file_is_ours "$f"; then
      echo "$f is there already, and is not this tool's"
      return 0
    fi
  done
  if [ -n "${LED_WATCHER_SRC:-}" ] && [ -e "$LED_BIN" ] && ! led_watcher_is_ours "$LED_BIN"; then
    echo "$LED_BIN is there already, and is not this tool's"
    return 0
  fi
  if ! led_file_is_ours "$LED_SYSUSERS" && getent group "$LED_GROUP" >/dev/null 2>&1; then
    echo "a group named $LED_GROUP exists already, and is not this tool's"
    return 0
  fi
  if ! led_file_is_ours "$LED_SYSUSERS" && getent passwd "$LED_USER" >/dev/null 2>&1; then
    echo "a user named $LED_USER exists already, and is not this tool's"
    return 0
  fi
  return 1
}

# Succeeds when nobody but root can replace the file $1: a regular file, not
# a link, owned by root with no group or other write bit - and the same for
# every directory above it, since whoever can write a directory can swap what
# is in it. For the packaged watcher, which the unit runs where it lies.
led_path_is_roots_alone() {
  local p="$1" meta
  [ -f "$p" ] && [ ! -L "$p" ] || return 1
  while :; do
    meta="$(stat -c '%u %a' -- "$p" 2>/dev/null)" || return 1
    [ "${meta%% *}" = 0 ] || return 1
    (( (8#${meta##* } & 8#022) == 0 )) || return 1
    [ "$p" != / ] || return 0
    p="$(dirname -- "$p")"
  done
}

# Prints the unit file $1 (led/tpm-keyring-led.service) with the watcher's
# path $2 in place of @LED_BIN@. Refuses any path but a plain absolute one: it
# lands unquoted in ExecStart= and in a sed replacement, where a space, a
# `$`, `|` or `&` would mean something else.
led_unit_render() {
  local src="$1" bin="$2"
  [[ "$bin" =~ ^/[A-Za-z0-9._/+-]+$ ]] || return 1
  sed "s|@LED_BIN@|$bin|g" "$src"
}

# Succeeds when the LED service on disk is what this run would install: the
# unit as rendered for LED_BIN, the udev rule, the sysusers file, the watcher
# where this tool copies it - and the running watcher is not older than the
# file it was started from. That last one is for a package, which replaces
# its watcher under a service that keeps running the old one: the file's
# change time (when the package manager wrote it; its modification time is
# the build's) against the service's start.
led_service_up_to_date() {
  local started changed
  cmp -s <(led_unit_render "$LED_SRC_DIR/$LED_NAME.service" "$LED_BIN") "$LED_UNIT" || return 1
  cmp -s "$LED_SRC_DIR/90-$LED_NAME.rules" "$LED_RULE" || return 1
  cmp -s "$LED_SRC_DIR/$LED_NAME.sysusers" "$LED_SYSUSERS" || return 1
  if [ -n "$LED_WATCHER_SRC" ]; then
    cmp -s "$LED_WATCHER_SRC" "$LED_BIN" || return 1
  fi
  # "@<seconds>" for a running service, empty for a stopped one, and
  # something else from a systemd too old for --timestamp=unix - which then
  # simply is not compared.
  started="$(systemctl show --timestamp=unix -P ExecMainStartTimestamp "$LED_NAME.service" 2>/dev/null || true)"
  changed="$(stat -c %Z -- "$LED_BIN" 2>/dev/null || true)"
  if [[ "$started" =~ ^@[0-9]+$ ]] && [[ "$changed" =~ ^[0-9]+$ ]]; then
    [ "${started#@}" -ge "$changed" ] || return 1
  fi
  return 0
}

# Installs the LED service ($1 = install), or brings an earlier run's up to
# date ($1 = refresh). Never fatal to the caller's run: the keyring work
# before it stands either way. Call it as `... || true`; that turns `set -e`
# off in here, so every step checks itself.
#
# A failure leaves no half-installed service. A fresh install is taken out
# again - a udev rule handing the LED to a group, with no running service to
# show for it, is access given for nothing. A failed update puts the earlier
# files back and restarts what was running: a working service must not be
# lost to a bad update.
led_service_install() {
  local how="$1" led reason rendered a perm pid d keep="" was_active=false
  LED_CREATED_DIRS=()
  echo "-- Power-button LED --"
  # Re-checked against the machine as it is now, as every write here is.
  if ! led="$(framework_power_led)"; then
    echo "The power-button LED is not there any more - left alone." >&2
    return 0
  fi
  if [ "$how" = refresh ] && ! led_service_installed; then
    echo "$LED_UNIT is no longer this tool's - left alone." >&2
    return 0
  fi
  if [ "$how" = install ] && led_service_installed; then
    echo "$LED_UNIT appeared since the plan was printed - left alone." >&2
    return 0
  fi
  if reason="$(led_install_conflict)"; then
    echo "Not installing the power-button LED service: $reason." >&2
    return 1
  fi
  if ! command -v gdbus >/dev/null 2>&1; then
    echo "No gdbus, which the service reads fprintd's signals with - not installed." >&2
    return 1
  fi
  if ! led_unit_render "$LED_SRC_DIR/$LED_NAME.service" "$LED_BIN" >/dev/null; then
    echo "The watcher's path, $LED_BIN, cannot go into a unit file - not installed." >&2
    return 1
  fi
  # A package's watcher is run where it lies, by a unit this run writes, so it
  # gets more than the presence check --no-build gives the module and the
  # helper: a watcher somebody other than root can replace is code of their
  # choosing, run by a service with the LED in its hands.
  if [ -z "$LED_WATCHER_SRC" ] && ! led_path_is_roots_alone "$LED_BIN"; then
    echo "$LED_BIN is missing, or somebody other than root can replace it or a" >&2
    echo "directory above it - the power-button LED service is not installed." >&2
    return 1
  fi

  if [ "$how" = refresh ]; then
    keep="$(mktemp -d)"
    cp -- "$LED_UNIT" "$keep/unit" 2>/dev/null || true
    cp -- "$LED_RULE" "$keep/rule" 2>/dev/null || true
    cp -- "$LED_SYSUSERS" "$keep/sysusers" 2>/dev/null || true
    [ -z "$LED_WATCHER_SRC" ] || cp -- "$LED_BIN" "$keep/bin" 2>/dev/null || true
    ! systemctl is-active --quiet "$LED_NAME.service" 2>/dev/null || was_active=true
  fi

  # /etc/sysusers.d is not there on Ubuntu, Debian or Arch until something
  # puts a file in it. Only a missing directory is created: `install -d` on
  # one that exists would reset its mode and owner.
  for d in "${LED_SYSUSERS%/*}" "${LED_RULE%/*}" "${LED_UNIT%/*}"; do
    [ ! -d "$d" ] || continue
    if ! sudo install -d -o root -g root -m 0755 "$d"; then
      led_service_rollback "creating $d failed" "$keep" "$was_active"
      return 1
    fi
    LED_CREATED_DIRS+=("$d")
  done

  if [ -n "$LED_WATCHER_SRC" ] \
    && ! sudo install -o root -g root -m 0755 "$LED_WATCHER_SRC" "$LED_BIN"; then
    led_service_rollback "copying the watcher failed" "$keep" "$was_active"
    return 1
  fi
  rendered="$(mktemp)"
  led_unit_render "$LED_SRC_DIR/$LED_NAME.service" "$LED_BIN" >"$rendered"
  if ! { sudo install -o root -g root -m 0644 "$LED_SRC_DIR/$LED_NAME.sysusers" "$LED_SYSUSERS" \
    && sudo install -o root -g root -m 0644 "$LED_SRC_DIR/90-$LED_NAME.rules" "$LED_RULE" \
    && sudo install -o root -g root -m 0644 "$rendered" "$LED_UNIT"; }; then
    rm -f "$rendered"
    led_service_rollback "copying its files failed" "$keep" "$was_active"
    return 1
  fi
  rm -f "$rendered"
  if command -v restorecon >/dev/null 2>&1; then
    sudo restorecon "$LED_SYSUSERS" "$LED_RULE" "$LED_UNIT" >/dev/null 2>&1 || true
    [ -z "$LED_WATCHER_SRC" ] || sudo restorecon "$LED_BIN" >/dev/null 2>&1 || true
  fi

  # The group first, since the rule names it, then the rule applied to the LED
  # that is already there - the rule fires on "add" only - and checked: a
  # service that cannot write the LED would sit there doing nothing, all of it
  # looking fine.
  if ! { sudo systemd-sysusers "$LED_SYSUSERS" \
    && sudo udevadm control --reload \
    && sudo udevadm trigger --action=add "$led" \
    && sudo udevadm settle; }; then
    led_service_rollback "creating its group or applying the udev rule failed" "$keep" "$was_active"
    return 1
  fi
  for a in "${LED_ATTRS[@]}"; do
    [ -e "$led/$a" ] || continue
    perm="$(stat -c '%G %a' -- "$led/$a" 2>/dev/null || true)"
    if [ "${perm%% *}" != "$LED_GROUP" ] || ! (( 8#${perm##* } & 8#020 )); then
      led_service_rollback "the udev rule did not reach $led/$a (it is ${perm:-unreadable})" "$keep" "$was_active"
      return 1
    fi
  done

  if ! sudo systemctl daemon-reload; then
    led_service_rollback "systemctl daemon-reload failed" "$keep" "$was_active"
    return 1
  fi
  # An update restarts a running service, so its new watcher runs, and leaves
  # a stopped one stopped. Whether it is enabled is never changed: that is
  # its owner's setting. (Deciding by is-enabled restarted a service stopped
  # by hand, and left one disabled but running on the old watcher, out of
  # date at every later run: review, 2026-11-16.)
  if [ "$how" = refresh ] && [ "$was_active" = false ]; then
    rm -rf -- "$keep"
    echo "Updated. $LED_NAME.service was not running, and is left stopped."
    return 0
  fi
  if [ "$how" = refresh ]; then
    if ! sudo systemctl restart "$LED_NAME.service"; then
      led_service_rollback "the service would not start" "$keep" "$was_active"
      return 1
    fi
  elif ! { sudo systemctl enable --quiet "$LED_NAME.service" \
    && sudo systemctl restart "$LED_NAME.service"; }; then
    led_service_rollback "the service would not start" "$keep" "$was_active"
    return 1
  fi
  # A service failing in a loop still reads "active" straight after a restart,
  # so the same process has to outlast its RestartSec=2.
  pid="$(systemctl show -P MainPID "$LED_NAME.service" 2>/dev/null || echo 0)"
  sleep 3
  if [ "$pid" = 0 ] || [ "$(systemctl show -P MainPID "$LED_NAME.service" 2>/dev/null)" != "$pid" ]; then
    systemctl status "$LED_NAME.service" --no-pager >&2 || true
    led_service_rollback "the service did not stay up" "$keep" "$was_active"
    return 1
  fi
  [ -z "$keep" ] || rm -rf -- "$keep"
  echo "Done. Test: run fprintd-verify and watch the power button."
  echo "Off again: sudo systemctl disable --now $LED_NAME (later runs leave it off)."
  echo "uninstall.sh removes it; it asks about the keyring parts first, and n keeps those."
}

# Undoes a failed led_service_install(), and says so. $1 is what failed. $2
# is the directory holding the files of the install that was being updated,
# or empty for a fresh install; $3 is whether that install's service was
# running. An update goes back to those files, a fresh install to nothing.
led_service_rollback() {
  local reason="$1" keep="${2:-}" was_active="${3:-false}" d
  if [ -n "$keep" ]; then
    echo "!! The power-button LED service was not updated: $reason." >&2
    echo "   Its earlier files are back in place. journalctl -u $LED_NAME -b may" >&2
    echo "   say more. The rest of this run is unaffected." >&2
    [ ! -f "$keep/sysusers" ] || sudo install -o root -g root -m 0644 "$keep/sysusers" "$LED_SYSUSERS" || true
    [ ! -f "$keep/rule" ] || sudo install -o root -g root -m 0644 "$keep/rule" "$LED_RULE" || true
    [ ! -f "$keep/unit" ] || sudo install -o root -g root -m 0644 "$keep/unit" "$LED_UNIT" || true
    [ ! -f "$keep/bin" ] || sudo install -o root -g root -m 0755 "$keep/bin" "$LED_BIN" || true
    sudo systemctl daemon-reload >/dev/null 2>&1 || true
    sudo udevadm control --reload >/dev/null 2>&1 || true
    [ "$was_active" = false ] || sudo systemctl restart "$LED_NAME.service" >/dev/null 2>&1 || true
    rm -rf -- "$keep"
  else
    echo "!! The power-button LED service is not installed: $reason." >&2
    echo "   Rolled back, so nothing of it is left. journalctl -u $LED_NAME -b may" >&2
    echo "   say more. The rest of this run is unaffected." >&2
    led_service_remove
    if [ -n "$LED_WATCHER_SRC" ] && led_watcher_is_ours "$LED_BIN"; then
      sudo rm -f "$LED_BIN"
    fi
  fi
  # rmdir, so a directory something else has used since stays.
  for d in "${LED_CREATED_DIRS[@]}"; do
    sudo rmdir -- "$d" 2>/dev/null || true
  done
  LED_CREATED_DIRS=()
}

# Takes the LED service out: stopped and disabled first, so the watcher gives
# the LED back to the EC, then its unit, udev rule and sysusers file deleted,
# each only if it carries this tool's marker. The LED's attributes keep the
# group the rule gave them until the next boot otherwise, so they go back to
# root without group write, and the user and its group are deleted - all only
# when the sysusers file was this tool's, which is what says they are. The LED's
# trigger is not written here: the watcher returns what it took, and any other
# trigger is its owner's setting. The watcher itself is not deleted either:
# the caller knows whether it is this tool's file or a package's. Best effort
# throughout, and no exit status worth checking - led_service_rollback() calls
# it to undo a half-done install, uninstall.sh to undo a whole one.
led_service_remove() {
  local leds="${LED_SYSFS:-/sys/class/leds}" name d a f group_ours=false
  ! led_file_is_ours "$LED_SYSUSERS" || group_ours=true
  if led_service_installed; then
    sudo systemctl disable --now "$LED_NAME.service" >/dev/null 2>&1 || true
    # The runtime directory is kept across stops (RuntimeDirectoryPreserve=);
    # with the service gone for good, so is its note.
    sudo systemctl clean --what=runtime "$LED_NAME.service" >/dev/null 2>&1 || true
  fi
  for f in "$LED_UNIT" "$LED_RULE" "$LED_SYSUSERS"; do
    ! led_file_is_ours "$f" || sudo rm -f -- "$f"
  done
  sudo systemctl daemon-reload >/dev/null 2>&1 || true
  sudo systemctl reset-failed "$LED_NAME.service" >/dev/null 2>&1 || true
  sudo udevadm control --reload >/dev/null 2>&1 || true
  [ "$group_ours" = true ] || return 0
  for name in "${LED_SYSFS_NAMES[@]}"; do
    d="$leds/$name"
    for a in "${LED_ATTRS[@]}"; do
      [ -e "$d/$a" ] || continue
      [ "$(stat -c %G -- "$d/$a" 2>/dev/null)" = "$LED_GROUP" ] || continue
      sudo chgrp root "$d/$a" 2>/dev/null || true
      sudo chmod g-w "$d/$a" 2>/dev/null || true
    done
  done
  if getent passwd "$LED_USER" >/dev/null 2>&1; then
    sudo userdel "$LED_USER" >/dev/null 2>&1 || true
  fi
  if getent group "$LED_GROUP" >/dev/null 2>&1; then
    sudo groupdel "$LED_GROUP" >/dev/null 2>&1 || true
  fi
}

# --- install.sh --upgrade: a checkout to the newest release --------------------
#
# `install.sh --upgrade` first moves a git checkout of this repository to its
# newest release, then starts over with the new installer. Releases are the
# tags vX.Y.Z the release workflow makes from VERSION on main. JOURNAL.md,
# 2026-11-15.

# Succeeds when the directory $1 is the top of a git work tree of its own: a
# checkout, rather than a package's libexec directory, or a copy inside some
# other repository.
upgrade_checkout_is_git() {
  local top
  top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 1
  [ "$(cd "$top" && pwd -P)" = "$(cd "$1" && pwd -P)" ]
}

# Succeeds when version $1 is newer than version $2, comparing X.Y.Z
# numerically: 1.10.0 is newer than 1.9.0.
version_is_newer() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

# Prints the remote's main line in the checkout $1: what origin/HEAD points
# at, as `git clone` sets it, or else origin/main. Nothing when it has neither.
release_line_ref() {
  local ref
  ref="$(git -C "$1" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null)" \
    || ref=refs/remotes/origin/main
  git -C "$1" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 || return 0
  printf '%s\n' "$ref"
}

# Prints the newest release tag the checkout $1 knows, or nothing. A release
# is a vX.Y.Z tag - not a pre-release, not any other tag - on the remote's
# main line: the release workflow tags main, and a tag pushed onto some other
# commit is no release, however high its number. The tags carry no
# signatures, so this is as far as checking them can go (review, 2026-11-16).
latest_release_tag() {
  local ref tags
  ref="$(release_line_ref "$1")"
  [ -n "$ref" ] || return 0
  tags="$(git -C "$1" tag -l --merged "$ref" 'v*' 2>/dev/null || true)"
  grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags" | sort -V | tail -n1 || true
}

# Decides whether the checkout $1, whose files say version $2, can move to the
# release tag $3. Returns 0 when it can, and otherwise:
#   1  that release is not newer than these files
#   3  tracked files have local changes, which switching could lose
#   4  the checkout has commits the release does not have: a branch cannot be
#      fast-forwarded, rewinding it is not this tool's call, and moving a
#      checkout on no branch would leave its commits to the reflog
# A checkout at an older release, on a branch or on none, moves.
upgrade_checkout_movable() {
  local dir="$1" current="$2" tag="$3" head target
  [ -n "$tag" ] && version_is_newer "${tag#v}" "$current" || return 1
  git -C "$dir" diff --quiet HEAD -- 2>/dev/null || return 3
  head="$(git -C "$dir" rev-parse HEAD)" || return 4
  target="$(git -C "$dir" rev-parse "$tag^{commit}")" || return 4
  git -C "$dir" merge-base --is-ancestor "$head" "$target" || return 4
  return 0
}

# Moves the checkout $1 to the tag $2: a fast-forward of the branch it is on,
# so it stays on that branch, or a checkout of the tag when it is on none.
upgrade_checkout_move() {
  local dir="$1" tag="$2"
  if git -C "$dir" symbolic-ref -q HEAD >/dev/null; then
    git -C "$dir" merge --ff-only --quiet "$tag"
  else
    git -C "$dir" -c advice.detachedHead=false checkout --quiet "$tag"
  fi
}

# --upgrade's first step: a git checkout of this repository moves to the
# newest release tag, and the run starts over with the installer that comes
# with it, so every step after this one is the new version's. It shows what
# changes and asks first. It never rewrites history: a branch is only
# fast-forwarded, and a checkout with local changes, or with commits the
# release does not have, stays where it is - the run then carries on with the
# files it has, and says so. A package's files are its package manager's to
# upgrade.
#
# In bin/lib.sh rather than install.sh so that test/upgrade-test.sh runs this
# very function. The caller provides REPO_DIR, TOOL_VERSION, DO_BUILD,
# ORIG_ARGS (its own command line) and confirm(), install.sh's [Y/n]. On a
# switch it does not return: it execs the new $REPO_DIR/install.sh.
upgrade_checkout() {
  local tag rc=0 commits count
  echo "-- Newest release --"
  if [ "$DO_BUILD" = false ]; then
    echo "Packaged install: your package manager brings the newest files. This run"
    echo "re-checks the configuration against them."
    return 0
  fi
  if ! upgrade_checkout_is_git "$REPO_DIR"; then
    echo "$REPO_DIR is not a git checkout - carrying on with these files${TOOL_VERSION:+ ($TOOL_VERSION)}."
    return 0
  fi
  # The remote this checkout came from, as `git clone` set it up - the same
  # trust as the first install, which ran what that clone fetched.
  if ! timeout 60 git -C "$REPO_DIR" fetch --quiet --tags origin; then
    echo "Could not fetch from origin (offline?) - carrying on with ${TOOL_VERSION:-these files}."
    return 0
  fi
  if [ -z "$(release_line_ref "$REPO_DIR")" ]; then
    echo "No origin/main here to tell releases by - carrying on with ${TOOL_VERSION:-these files}."
    return 0
  fi
  tag="$(latest_release_tag "$REPO_DIR")"
  upgrade_checkout_movable "$REPO_DIR" "$TOOL_VERSION" "$tag" || rc=$?
  case "$rc" in
    0) ;;
    1)
      echo "Already at the newest release${TOOL_VERSION:+ ($TOOL_VERSION)}."
      return 0
      ;;
    3)
      echo "$tag is out, but $REPO_DIR has local changes - not switching versions;"
      echo "carrying on with ${TOOL_VERSION:-these files}. Commit or stash them, then re-run."
      return 0
      ;;
    *)
      echo "$tag is out, but this checkout has commits $tag does not - not moving"
      echo "it; carrying on with ${TOOL_VERSION:-these files}."
      return 0
      ;;
  esac
  commits="$(git -C "$REPO_DIR" log --no-merges --format='  %s' "HEAD..$tag" 2>/dev/null || true)"
  count="$(grep -c . <<<"$commits" || true)"
  echo "$tag is out; these files are ${TOOL_VERSION:-older}. What comes with it:"
  head -n 15 <<<"$commits"
  [ "$count" -le 15 ] || echo "  ... and $((count - 15)) more (git log HEAD..$tag)"
  if ! confirm "Switch $REPO_DIR to $tag and carry on with it?"; then
    echo "Carrying on with ${TOOL_VERSION:-these files}."
    return 0
  fi
  if ! upgrade_checkout_move "$REPO_DIR" "$tag"; then
    echo "Could not switch (git says why above) - carrying on with ${TOOL_VERSION:-these files}." >&2
    return 0
  fi
  echo "Now at $tag. Starting over with its installer."
  echo
  # The marker keeps the new installer from fetching again. exec, so nothing
  # of this old script runs after the switch.
  TPM_KEYRING_UPGRADE_REEXEC=1 exec "$REPO_DIR/install.sh" "${ORIG_ARGS[@]}"
}

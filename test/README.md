# Tests

```bash
test/run-all.sh
```

Runs everything below and prints a pass/fail summary. Needs `docker` for
everything except the first item; without it, those are reported as
`SKIPPED`, not silently omitted. Same for the arm64 cross-build specifically
- it also needs a registered qemu binfmt handler (`docker run --privileged
--rm tonistiigi/binfmt --install all`), separately from `docker buildx`
itself being installed; without one it's `SKIPPED` too, rather than failing.

CI runs the same layers as separate GitHub Actions jobs on every push to
`main` and every PR - see `.github/workflows/test.yml`. The CI runner
registers qemu itself (`docker/setup-qemu-action`), so the arm64 job always
actually runs there, never skips.

## What's actually covered

- **`test/unit-regex-test.sh`** (no container) — the PAM auth-line
  detection/insertion regex (`bin/lib.sh`'s `PAM_GNOME_KEYRING_AUTH_RE`)
  against fixture files under `test/fixtures/pam.d/`: plain control syntax,
  bracketed control syntax, an already-patched file (must be skipped, not
  double-patched), and a file with no `pam_gnome_keyring.so` line at all.
  Also the fingerprint attempt-stack rewrite `install.sh` applies
  (`pam_auth_is_fingerprint_only`, `pam_fprintd_harden/unharden`): which
  stacks are eligible, the jump distances, idempotence and the round trip
  back, and — the one that actually matters — that a *shared* stack like
  `common-auth` is refused, since PAM is serialised and an unlimited
  fingerprint wait there would hang `sudo` before it ever reached the password
  prompt. The other refusals have a fixture each: a `sufficient` fingerprint
  line (`fprintd-sufficient`), a relative jump above the reader
  (`fprintd-jump`), a second auth path written with a leading dash
  (`fprintd-dash-auth`), and someone's hand-written retry stack
  (`fprintd-handrolled`, which `uninstall.sh` must not claim as its own).
  Plus which `/etc/pam.d/` entries count as services at all — `.bak-<ts>`,
  `.pacnew`, `.rpmsave`, `.dpkg-old` and friends are not.
  And the cost `install.sh` quotes before it disables the `fprintd`
  pam-auth-update profile (`pam_fprintd_services_losing_fingerprint`,
  `pam_fprintd_shared_stack_prompts`), against
  `test/fixtures/pam.d/vendor/`: the stock Ubuntu 26.04 layout, byte for
  byte from the packages, where `sudo` and `sudo-i` have no fingerprint line
  of their own, polkit's service file lives only in the vendor directory
  (`vendor/usr-lib` standing in for `/usr/lib/pam.d`), and su-l and gdm's
  smartcard stack reach `common-auth` only through `auth include` and `auth
  substack`, plus a name present in both directories, of which only the
  `/etc/pam.d` copy may count. `test/fixtures/pam.d/forms/` has the other
  spellings libpam accepts: upper case, a comment after the name, a chain
  through a second file, a fingerprint line reached through an include, and
  a polkit with no auth phase, which libpam answers with `other`'s. Also
  the question itself (`pam_fprintd_conflict_question`), which defaults to
  yes and so must state a cost whenever there is one. GitHub issue #19: the
  question used to promise that `sudo` keeps fingerprint.
  And polkit's own fingerprint line, which `install.sh` offers when polkit
  has none (`pam_polkit_fprintd_target`, `pam_polkit_fprintd_line_add` and
  `_remove`). It lands directly above the shared stack's include in the
  file libpam reads, the vendor one on the stock layout, and is found under
  every include spelling. Any other shape is refused: an auth line before
  the include, a different first include (Fedora's `auth include
  system-auth`), a fingerprint line already there, a continuation, no auth
  phase. Taking the line out gives the vendor file back byte for byte and
  leaves README's hand-written line alone. With the line in place, polkit
  drops out of the profile's cost and the attempt stack never takes the file.
  Also `tpm_handle_is_wellformed` and `tpm_primary_handle_dependents`, the
  two predicates `uninstall.sh` consults before evicting the TPM primary
  key that every user of the tool on a machine shares. Driven against a
  generated passwd file and a throwaway home tree — the predicate takes the
  passwd source as an argument precisely so this needs no TPM, no container
  and no root. Covers the cases where being wrong costs someone else their
  login: a stale handle file with no sealed blob beside it (not a
  dependency), a user sealed under a different handle (not one), the
  uninstalling user themselves (never their own dependent), a home that
  doesn't exist (skipped, not an error), a CRLF-terminated handle file
  (still matches), and — the one that decides the fail-closed behaviour —
  that finding nobody exits zero, so `uninstall.sh` can tell "nobody
  depends on this" apart from "couldn't check".
  And `pam_auth_insertion_point_is_safe`, which decides whether `install.sh`
  may wire the module into a given stack at all: the module sets
  `PAM_AUTHTOK` from the TPM before anyone has authenticated, so whatever
  runs after it - below the keyring line, in what that includes, and after
  the include in any service that includes the stack - may only be a module
  on the vetted list (`PAM_AFTER_TOKEN_MODULE_RE`), read with a strict
  grammar. Both directions are asserted, and the accepting
  ones matter most — a false "safe" writes a login bypass, but a false
  "unsafe" refuses `gdm-fingerprint`, which is the entire scenario this tool
  exists for. Fixtures in `test/fixtures/pam.d/ordering/` cover a direct
  authenticator above, one reached through `@include`, one through `auth
  substack`, one split across a line continuation, a fingerprint-only stack
  (no password module above it at all, and still safe), an autologin stack
  (`pam_permit.so` below, which grants regardless and reads no password), a
  keyring line placed before `@include common-auth`, a bare `pam_unix.so
  try_first_pass` below, an `auth substack` below, and an `@include` loop
  below (must refuse rather than hang — the walk fails closed when it gives
  up). Includes are resolved the way libpam resolves them, `/etc/pam.d` and
  then `/usr/lib/pam.d`, and the walk fails closed on those too: an include
  found nowhere (`unsafe-include-missing`), one that exists only in the
  vendor directory and carries `pam_unix.so`
  (`vendor/etc/keyring-above-vendor-auth`), an absolute include path and an
  unreadable include are all refused, while a vendor-only include with no
  auth module in it is still accepted, and so is an absolute include naming a
  file with no auth phase - which is what proves the path is followed rather
  than merely failed on. Lines are read the way libpam reads them
  (`_pam_logical_lines`, with its own checks), and a fixture per way the
  check used to read one differently has to be refused: a comment or extra
  words after an include, a comment ending in a backslash, `AUTH` /
  `Include` / `@INCLUDE`, a module by absolute path, `pam_systemd_home.so`,
  a continuation that libpam 1.5 and 1.7 read differently, an include that
  fails closed one level down, and a read that fails half-way
  (`/proc/self/mem`). A stack with this tool's line already in it gets the
  same verdict as without - `install.sh` relies on that to re-check wired
  stacks. Off the list and refused: `pam_extrausers`, `pam_userdb`, `pam_exec
  expose_authtok`, an unknown module, a module by absolute path, and every
  bracketed or `-@include` spelling the review of PR #20 found libpam
  running; on it and accepted: `pam_permit`, `pam_kwallet5`, a bracketed
  control on `pam_echo`, lines of the other phases. Also refused: a stack
  with two lines `sed` would insert above, a keyring line with a comment, and
  a stack another service includes and follows with `pam_unix.so` - directly,
  through a second file, or in a spelling this tool does not read. Under a
  Turkish locale `AUTH INCLUDE` still reads as libpam reads it. The real
  `@include`-based `gdm-password` fixture is asserted
  accepted separately, and so is the stock Ubuntu 26.04 one: either breaking
  would refuse every supported Debian-family install. The PAM control flow
  of the generated stack is covered by `runtime-test.sh` below, against real
  libpam.
  And the keyring lines `install.sh` adds to a `gdm-fingerprint` that has
  none (GitHub issue #23), against `test/fixtures/pam.d/fedora44/`: the stock
  Fedora 44 files from gdm-50.3-1.fc44 and pam-1.7.2-2.fc44, with
  authselect's local profile generated as Workstation runs it. The edited
  file has to match `test/fixtures/expected/fedora44-gdm-fingerprint`, read
  by eye rather than computed by the code under test; it has to pass the
  insertion check as the candidate it becomes; taking the lines out has to
  give the original back byte for byte, and the exact pre-install copy has
  to be found over a stale one. A postlogin with `pam_ecryptfs` in its auth
  phase still allows the edit, since the new lines go after it; a service
  that includes `gdm-fingerprint` and runs `pam_unix.so` afterwards does
  not. Refused, each with its reason: a keyring line in another phase only,
  our line with no keyring line under it, a continuation, no session or no
  auth phase of its own. A hand edit to one of the three lines, a fourth
  keyring line or a moved session line make the file no longer provably
  ours, so `uninstall.sh` takes only its own line out. The stacks Fedora 44
  ships with a keyring line keep their verdict.
  Fedora 45 (GitHub issue #31) has its own block, against
  `test/fixtures/pam.d/fedora45/`: gdm-51.2-1.fc45's files in `usr-lib/`,
  where Fedora 45 ships every one of them, and authselect-1.8.0's local
  profile in `etc/`. Its `gdm-password` has two keyring lines,
  `pam_gnome_keyring.so` and then `pam_oo7.so`: both count as anchors, the
  stack passes with `pam_oo7` vetted, and the writer adds one line, above the
  first, and nothing else. A comment on the second keyring line, or
  `pam_unix.so` between the two, is a refusal. The vendor `gdm-fingerprint`
  is what a copy would be made of, but not once `/etc/pam.d` has one, or a
  broken link by that name. With `pam_oo7`'s lines it has to match
  `test/fixtures/expected/fedora45-gdm-fingerprint`, read by eye; it is
  recognised as install.sh's whichever module is set, the lines come out
  byte for byte, the pre-install copy proves them ours, and the copy counts
  as pristine until the vendor file changes. Which module the lines name:
  the one installed, or with both, the one whose daemon owns
  `org.freedesktop.secrets` (stubbed), and with neither or no daemon, a
  refusal.
  The review of PR #24 added a block of its own, each check failing on the
  code as that PR first had it: the keyring lines carry `[default=ignore]`,
  so they cannot vote; a phase counts only with a module in it, so an
  `@include` of a session-only file is no auth phase, and an include found
  nowhere is refused; a backslash with a blank after it is a continuation,
  one behind a `#` is not, and an unreadable file is no answer; a jump that
  would reach an added line is refused (one past the end of the auth phase,
  one in an include that runs on into the file around it) while a
  substack's jumps and Fedora's own stay out of reach; the session line goes
  ahead of a closing postlogin include and after the last session line
  otherwise; the plan's preview of the stock file; keyring lines of
  install.sh's shape with no keyring-free pre-install copy are not proved
  its own; the re-check of a wired stack refuses our line with its keyring
  line gone, and an include that later jumps into the session line; vendor
  stacks are listed; and `/usr/lib64/security` is tried before the
  directories 32-bit PAM fills.
- **`test/led-test.sh`** (no container, no root) — the optional
  power-button LED service. The watcher, `led/tpm-keyring-led.sh`, runs
  against a fake `gdbus` first in `PATH` that plays fprintd's signals exactly
  as `gdbus monitor` prints them and answers `gdbus call` as fprintd does,
  with a directory of plain files standing in for `/sys/class/leds`. The fake
  turns a bare trigger word back into the bracketed list sysfs reads back,
  and looks at the LED at chosen points of its script, so each check follows
  the signal that caused it. Covers: the watcher subscribes with `--dest`
  (what keeps forged signals out); `finger-needed` blinks it, dark and lit;
  a finger on the sensor stops it and lifting it off resumes; `finger-needed`
  false and fprintd losing its bus name hand it back to `chromeos-auto`; a
  prompt already up when the watcher starts blinks too, with fprintd asked
  once; a finger on one device does not hide another device that wants one;
  the older Framework 13's multicolour LED lights only white and gets its
  colours back; an LED off `chromeos-auto` - including a button its owner
  switched off with `trigger none` - is never taken or woken; a trigger
  somebody sets mid-blink makes it let go without another write; the
  60-second cap (shortened for the test, with the checks a second clear of
  its window), after which only a new prompt starts it again; a stream of
  lines every 0.1 s neither holds the LED still nor outlasts the cap; a line
  cut in two by a blink tick still counts; SIGTERM
  mid-blink restores the LED and stops `gdbus`; SIGKILL leaves the note that
  `--restore` and the next start act on, and `--restore` without a note, with
  one naming anything else, or with a trigger set since the kill, writes
  nothing. Then `framework_power_led()`,
  which decides who is asked at all. Then the files: the LED names and
  attributes the watcher, the udev rule and `bin/lib.sh` each carry are held
  to each other, every file starts with the marker, and the rendered unit
  is checked line by line. Then `bin/lib.sh`'s install, update, rollback and
  removal, run for real against stub `sudo`, `systemctl`, `udevadm`,
  `install` and `systemd-sysusers` and an `/etc` with no `sysusers.d`, as on
  Ubuntu, Debian and Arch: a fresh install creates it; a failed fresh install
  leaves nothing, the directory included; a failed update puts the earlier
  files back byte for byte and restarts the service; a stopped service stays
  stopped through an update and a running one is restarted, with its
  enablement never touched; a running watcher older than its file counts as
  out of date; a unit, rule, group or watcher file by this tool's names that
  is not this tool's makes it refuse; removal takes only files with the
  marker; a packaged watcher this account could replace is refused. What it cannot
  cover is the unit under the system manager, which `make test-vm` starts
  (its user, its sandbox, the system bus), and the udev rule on the real
  LED: `JOURNAL.md`, 2026-11-15 and 2026-11-16, records what was checked by
  hand, and how.
- **`test/upgrade-test.sh`** (no container, no root, no network) — the
  first step of `install.sh --upgrade`, which moves a git checkout to the
  newest release. A bare repository under a temp directory plays the GitHub
  remote, with releases tagged after the clone. Covers: versions compare as
  numbers (1.10.0 after 1.9.0); only `vX.Y.Z` on the remote's main line
  counts as a release, not an `-rc`, another tag, or a `v9.0.0` pushed onto
  a side commit; a branch is fast-forwarded and stays a branch, a detached
  checkout at an older release moves to the tag, untracked files do not
  block it; a local change to a tracked file, commits of its own (on a
  branch or detached), or a checkout already past the release are left where
  they are; a directory inside a repository or a plain one is no checkout.
  `install.sh --upgrade` with no sealed secret is refused before the
  checkout step, run in a pty with an empty HOME. Then `upgrade_checkout`
  itself, the function install.sh runs, in a subshell because a switch execs
  the new installer: declined, accepted (the release's stand-in installer
  starts with the same options and the re-exec marker), already newest,
  local changes, no checkout, a packaged install, and an unreachable origin.
  The rest of an upgrade needs a TPM; `run-vm-test.sh` runs it.
- **`test/runtime-test.sh`** (one container, distro doesn't matter) — the
  compiled PAM module's actual fork/exec/pipe/timeout/`PAM_AUTHTOK` logic,
  using `pamtester` + a fake helper script standing in for
  `/usr/local/sbin/tpm-keyring-unseal` (swapped in at compile time via
  `-DHELPER_PATH`). Covers four real code paths: helper succeeds (password
  lands in `PAM_AUTHTOK`, read back by `pam_spy_authtok.so` with the same
  `pam_get_item()` call `pam_gnome_keyring.so` makes), helper exits with no
  output (`PAM_AUTHTOK` stays empty), helper hangs past the timeout
  (`-DHELPER_TIMEOUT_SECS=2` for the test, instead of waiting out the real
  25s - asserts the process actually gets killed and the call returns
  promptly instead of hanging), and the host process reaping the helper
  behind the module's back (`pam_autoreap_children.so` sets `SIGCHLD` to
  `SIG_IGN` above it in the stack, so `waitpid()` fails with `ECHILD`;
  asserts output with no confirmable exit status is left unused rather than
  injected - see JOURNAL.md, 2026-09-16).
  Plus the control flow of the fingerprint attempt stack `install.sh`
  writes, with `pam_flow_stub.so` standing in for `pam_fprintd.so`: that a
  match on any attempt still reaches the keyring lines, that a bad scan
  falls through to the next attempt, that three bad scans fail, and that a
  mismatch dies on the spot. A success jump records no result of its own in
  libpam; the match counts through the keyring line's `optional` vote below
  it. The stand-ins return what the real modules do: ours `PAM_IGNORE`,
  `pam_gnome_keyring` `PAM_SUCCESS` (until the review of PR #24 ours voted
  too, which hid that).
  And the same for Fedora's `gdm-fingerprint` once it has the keyring lines,
  built from the fixture tree and the shipped filter: a matched finger
  reaches our line and the keyring line after `auth substack` and `auth
  include postlogin`, and a mismatch or a bad scan still fails the stack.
  Then what the review of PR #24 found: with a `fingerprint-auth` that is
  just `auth sufficient pam_fprintd.so`, a wrong finger and a bad scan are
  refused, a match gets in, and the keyring line as PR #24 first wrote it
  (`optional`) lets the wrong finger in; an auth phase of nothing but the
  lines `install.sh` adds lets nobody in; and a postlogin whose last jump
  runs past its end fails the session with or without the session keyring
  line, which runs ahead of it.
- **`test/distro/Dockerfile.{ubuntu,debian,fedora,arch,opensuse}`** +
  **`test/distro/test-packaging.sh`** — on each distro's own real base
  image: install the declared dependencies via that distro's real package
  manager (exercising `install.sh`'s actual per-manager package-name
  mapping, not a mock of it), compile the module against that distro's
  real PAM headers, and confirm `find_pam_module_dir()` (`bin/lib.sh`)
  lands on a directory that genuinely contains `pam_unix.so` on that
  distro - not just "some directory existed". Debian gets its own
  Dockerfile alongside Ubuntu's even though both go through the same
  `apt` codepath in `install.sh`: same package manager, different base
  image and default package versions, so "works on Ubuntu" isn't proof it
  works on Debian proper too.
  Also the `sg` mechanic `install.sh` leans on to finish in one run: a
  session is held open across a `usermod`, and the test asserts that the
  session itself does *not* see the new group while `sg` does, with the
  session's other groups intact. Distro-specific because `sg` comes from
  shadow-utils; an image without `sg` (or without `su` to build the setup)
  prints a note and skips rather than failing, since `install.sh` falls
  back to asking for a logout and a second run there.
- **arm64 cross-build** of the Ubuntu packaging test, via `docker buildx
  --platform linux/arm64` (needs `qemu-user-static`/binfmt registered on
  the host - see your distro's docs for `docker buildx` + QEMU
  emulation setup if `run-all.sh` reports this skipped). Confirms the
  module actually compiles and `find_pam_module_dir()`'s
  `aarch64-linux-gnu` candidates resolve correctly under real ARM64
  userspace, not just that the string is in the candidate list.

## The VM layer: `test/vm/run-vm-test.sh`

```bash
test/vm/run-vm-test.sh   # or: make test-vm
```

Everything above shares the host kernel and has no independent TPM or UEFI
firmware state, so `bin/seal.sh`, `require_secure_boot()`'s actual
detection paths, and the real `tpm-keyring-unseal` helper are structurally
untestable in a container. This script covers that layer with a real VM:
`qemu`/KVM + OVMF (real, toggleable Secure Boot state - both the plain and
`.ms` vars templates) + `swtpm` (a real TPM 2.0 device, not a fake helper
script). Two scenarios:

- **Secure Boot OFF** - boots with the empty (no enrolled keys) OVMF vars
  template and confirms `require_secure_boot()` genuinely refuses.
- **Secure Boot ON** - boots with the `.ms` (Microsoft keys pre-enrolled)
  vars template, confirms `require_secure_boot()` allows, then runs the
  real `bin/seal.sh` (a throwaway test secret, never a real password) and
  `pam/tpm-keyring-unseal.sh` against the real PCR7 policy. Then it fully
  stops both `swtpm` and `qemu` and restarts them against the same
  on-disk TPM state / OVMF vars / disk image - a genuine TPM reset-count
  increment, the same trigger as a real reboot - and confirms
  `tpm-keyring-unseal.sh` still unseals correctly. That's exactly the "integrity
  check failed" / "PCR have changed since checked" failure class documented
  in `JOURNAL.md`'s reboot-survival bugs, which no container can reproduce.
  Before that reboot it also injects a deterministic `tpm2_create` failure
  during re-sealing and proves that the previously working enrollment still
  unseals, covering the transactional staging path in `bin/seal.sh`.
  It also fires two concurrent unseal calls at the real TPM to check the
  `flock` serialization fix for the second reboot regression in the journal.
  After the reboot check it runs **the installer itself**, end to end: a
  fixture PAM stack goes into `/etc/pam.d`, `install.sh` runs to completion,
  and the checks are that the module line lands *directly above*
  `pam_gnome_keyring.so` rather than merely somewhere in the file, that the
  backup holds the pre-edit content byte for byte, and that what
  `install.sh` sealed unseals through the helper it just installed. Then
  `uninstall.sh` runs and has to restore the stack byte for byte. Then the
  packaged path: `make install`, `tpm-keyring-seal`,
  `tpm-keyring-unlock-configure` (which must not compile anything), and
  `-deconfigure`, which must leave files a package owns alone. Until this
  existed, nothing in the repo had ever executed `install.sh` - the distro
  tests mirror its logic, they do not run it. Between the two it runs
  `install.sh --upgrade`: it has to finish with the plan as its only prompt,
  keep the sealed blob byte for byte (no "Overwrite?", no password), find
  the stack wired already, and leave the secret unsealing.

### Driving the prompts: `test/vm/pty-drive.py`

The interactive steps are not fed from a pipe. `sudo` deliberately discards
whatever is already sitting in the terminal's input queue before it runs, so
answers queued ahead of `install.sh`'s compile-and-install step are gone by
the time a later prompt asks for them:

```
printf 'answer\n' | script -qec 'read -p "p: " v; echo [$v]'            -> [answer]
printf 'answer\n' | script -qec 'sudo true; read -p "p: " v; echo [$v]' -> []
```

`pty-drive.py` writes each answer only once its prompt has appeared. Rules
are `REGEX=ANSWER`, and a `*` prefix keeps a rule active for the rest of the
run - which is how `uninstall.sh` is driven, every prompt of it taking the
same Enter. Every pty-driven step is bounded by `VM_TTY_TIMEOUT` (420s) and
logs `still waiting for: <regex>` on expiry, so a mismatch fails a check with
the prompt named instead of hanging. That failure mode is not hypothetical:
before the timeout existed it stalled a CI run for an hour.
  Then, still in the first boot, it evicts the persisted primary out from
  under the live enrollment — exactly what another user's `uninstall.sh`
  does to a handle that is shared machine-wide (GitHub issue #7) — leaving
  the user's `primary.handle` file in place naming the now-empty handle,
  and confirms the helper still returns the secret by recreating the
  primary instead of failing. It asserts the eviction really emptied the
  handle first, so the recovery check can't pass against a no-op; that the
  fallback says so on stderr and names `bin/seal.sh`, since that journal
  line is the affected user's only clue; and that the user's data directory
  is byte-identical afterwards, which is what pins down the rule that the
  root-run helper never writes into an unprivileged user's home while
  recovering. It then re-persists the primary at the same handle and
  unseals the same blob again, both to leave the reboot check below testing
  what it has always tested and because a freshly recreated primary loading
  the old blob is itself the proof that the primary is deterministic.
  This check fails against the pre-2026-09-15 helper — verified, not
  assumed; see `JOURNAL.md`.
  Finally it goes after the same secret from another account, twice. First
  the static case: a second user whose data dir is a symlink to the first
  user's, confirming the helper refuses rather than
  handing root's unseal of someone else's keyring password to whoever asked —
  asserting both that the secret does not come back *and* that the refusal
  came from the ownership check rather than some incidental failure, then
  that the legitimate owner still unseals (an ownership check that locks out
  the real user would be the worse bug). Then the racing case, which is the
  one that matters: a third account with plausible blobs of her own, so the
  ownership check genuinely passes on her files, and the data dir swapped for
  the first user's *after* that check and *before* the read — with the lock
  deliberately held so the helper is sitting in `flock` and the window is
  wide rather than a few instructions. The static check passes even against
  code that gets this wrong, which is how it was missed the first time, so
  the racing check asserts the only thing that must never happen: the other
  user's secret coming back. Also asserts the unseal lock now
  lives in a root-owned 0700 directory instead of world-writable
  `/run/lock`. Three real accounts and a real TPM, so no other layer can
  cover it.

Needs `swtpm`, `qemu-system-x86_64`/`qemu-img`, `/dev/kvm`, and network
access once to fetch a small Ubuntu cloud image (cached afterward,
re-verified against Ubuntu's published checksum every run). Missing any of
these is a clean `SKIPPED`, same convention as everywhere else in this
suite - see the script's preflight section for exact package names.

Opt-in, not part of `test/run-all.sh`: real VM boots are slower than
containers. It does run in CI though (the `vm` job in
`.github/workflows/test.yml`) - GitHub-hosted Linux runners expose
`/dev/kvm`, which is what makes that possible there at all.

**Known CI-only limitation: the reboot-survival check is informational,
not a gate, in CI specifically.** On GitHub-hosted runners, PCR7 has been
observed to genuinely differ (confirmed via a direct `tpm2_pcrread`
comparison, not inferred from an error code) between boot 1 and boot 2 of
the *same* VM/disk/TPM-state - even with a fully graceful guest shutdown
in between - something never once reproduced across many repeated local
runs. Root cause not understood yet (see `JOURNAL.md` for the full
investigation, including the buffered-pflash-write hypothesis that was
tried and ruled out). Until it is, `.github/workflows/test.yml` sets
`KNOWN_CI_PCR7_DRIFT=1` for the `vm` job specifically, which makes
`run-vm-test.sh` print a mismatch on this one check as `KNOWN LIMITATION`
instead of `FAIL` and not count it toward the exit code - every other
check in the same job (including the same-boot seal/unseal round trip and
the concurrent-unseal `flock` check) still gates normally. Locally,
`make test-vm` never sets that variable, so this check is still a hard
failure there - which is where it actually catches product regressions,
since the CI-specific PCR7 drift appears to be an environment quirk
unrelated to `bin/seal.sh`/`pam/tpm-keyring-unseal.sh`'s own logic.

## The SELinux VM layer: `test/vm/run-selinux-test.sh`

```bash
test/vm/run-selinux-test.sh   # or: make test-vm-selinux
```

The same machinery on Fedora's cloud image, with SELinux enforcing as it
ships, a `swtpm` TPM and Secure Boot on. Ubuntu has no SELinux, so nothing
above can see what GitHub issue #23 reported: GDM runs its PAM stacks as
`xdm_t`, and Fedora's policy keeps that domain away from the TPM.

- **install.sh on Fedora 44's own gdm stacks** (`test/fixtures/pam.d/fedora44`,
  copied in, since the image has no gdm): `gdm-fingerprint`, which has no
  keyring line, ends up exactly as `test/fixtures/expected/fedora44-gdm-fingerprint`
  with its label kept, `gdm-password` is wired the ordinary way, and the
  policy module is planned and loaded - after the PAM stacks are wired,
  not before.
- **The helper from GDM's domain.** A copy of `pamtester` labelled
  `xdm_exec_t` and started by systemd runs as `xdm_t`, the way systemd
  starts gdm itself, with its output on a journal stream named
  `gdm-session-worker`, the way gdm hands it to its session worker. It runs
  the real, edited `gdm-fingerprint`, through authselect's `fingerprint-auth`
  with `with-fingerprint` on; only `pam_fprintd` is a stand-in
  (`pam_flow_stub`, which always matches). With the module: authenticated,
  `PAM_AUTHTOK` set, `pam_gnome_keyring` given the token, no AVC. Without it:
  login unaffected, nothing unsealed, the `tpm_device_t` denial from the
  issue, and the helper's own message naming its context instead of blaming
  an evicted primary.
- **The lock directory.** Created first by the `sudo` run README suggests,
  so it is `var_run_t`, which `xdm_t` may not write a file in. GDM's runs
  have to work regardless.
- **A second install.sh run** plans the module again once it has been
  removed, and finds `gdm-fingerprint` already wired.
- **uninstall.sh** restores `gdm-fingerprint` and `gdm-password` byte for
  byte and removes the module, after which `xdm_t` is denied again. Run
  once more on the same three lines with no pre-install copy beside them,
  it takes out only its own line and says why the keyring lines stay.

Opt-in and not in CI: it fetches a ~580 MB image once (cached, re-verified
against Fedora's published checksum every run) and installs packages from
Fedora's mirrors at boot.

## The Fedora 45 VM layer: `test/vm/run-fedora45-test.sh`

```bash
test/vm/run-fedora45-test.sh   # or: make test-vm-fedora45
```

The SELinux layer's harness on Fedora 45's cloud image (GitHub issue #31).
gdm 51.2 ships its PAM files in `/usr/lib/pam.d` only, so they go there from
`test/fixtures/pam.d/fedora45/usr-lib`, and `pam_oo7` and `oo7-daemon` keep
the secrets, with no gnome-keyring installed.

- **Release 1.7.1 first**, the version the issue was filed against, from
  this checkout's tag: every file in `/etc/pam.d` and `/usr/lib/pam.d` is
  byte for byte as before, no SELinux module is loaded, and the run says
  `gdm-fingerprint` is read from `/usr/lib/pam.d`. Its `uninstall.sh` then
  cleans up.
- **A locked oo7 keyring with a known password.** `oo7-daemon` creates the
  Login keyring from the secret `oo7-daemon-login` hands it, and comes back
  locked when restarted without one.
- **install.sh** asks to create `/etc/pam.d/gdm-fingerprint`, naming
  `pam_oo7`, and writes exactly `test/fixtures/expected/fedora45-gdm-fingerprint`,
  `0644 root` and `etc_t`. libpam reads it, the vendor file and every other
  PAM file are untouched, the marker is written, the policy module loaded,
  and no gnome-keyring units are masked, there being none.
- **gdm-fingerprint as `xdm_t`, auth and session**: the helper unseals,
  `pam_oo7` stores the token and sends it to the user's `oo7-daemon`, no AVC,
  and the Login keyring is unlocked and gives back what was stored in it.
- **A second run** asks nothing about the copy and leaves it as it is.
- **uninstall.sh** deletes the copy and its marker, and libpam reads the
  vendor file again. After a reinstall and a change to the vendor file, the
  way a gdm update changes it, install.sh says the copy no longer matches,
  and uninstall.sh keeps the copy and takes out only the three lines.

Opt-in and not in CI, for the same reasons as the SELinux layer.

## What even the VM layer doesn't cover, and why

A real graphical login (GDM prompting for and reading a fingerprint) isn't
exercised here either - that needs a full desktop session inside the VM,
not just a booted OS. `libfprint` ships a virtual/test fingerprint device
driver (used in its own CI) that could exercise that path inside a VM
without physical hardware, but automating a real GDM greeter reliably is a
meaningfully heavier, more failure-prone undertaking than the headless
seal/unseal round trip above - not implemented here. `virt-manager` makes
building such a VM by hand easy through its GUI, for manual testing.

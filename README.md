# tpm-keyring-unlock

[![test](https://github.com/dmitriitimoshenko/tpm-keyring-unlock/actions/workflows/test.yml/badge.svg)](https://github.com/dmitriitimoshenko/tpm-keyring-unlock/actions/workflows/test.yml)

You log in with your fingerprint, and GNOME still asks for a password the
first time something needs a saved secret. This fixes that without blanking
the keyring password and without leaving it in a file: the password is sealed
into the TPM, bound to this machine's Secure Boot state, and PAM unseals it
at login.

## Requirements

This only helps if your disk is **not** encrypted. If it is, blank the
keyring password and you are done.

- fingerprint login that already works
- TPM 2.0 with `/dev/tpmrm0`, Secure Boot on, systemd
- `gnome-keyring`, or `oo7` on Fedora 45
- `tpm2-tools`, a C compiler and PAM headers; the installer offers to fetch
  them with apt, dnf, pacman or zypper

GNOME 51 asks for the password at the first login and takes the finger only
on the lock screen, so there you need this only with a patched shell or
another display manager.

## Install

```bash
git clone https://github.com/dmitriitimoshenko/tpm-keyring-unlock.git
cd tpm-keyring-unlock
./install.sh
```

**WANT FINGERPRINT FOR POLKIT PROMPTS (APP CENTER, SNAP INSTALLS)? ANSWER `n`
TO `Keep polkit prompts password-only?`**

The installer prints its whole plan, PAM diffs included, and asks before
touching anything. Every file it edits is backed up. It asks for the keyring
password in the same terminal; the password is never written to disk
unencrypted or passed as an argument. Log out and back in to test.

Run `bin/seal.sh` to re-seal after changing the keyring password or a Secure
Boot setting.

### Upgrading

```bash
./install.sh --upgrade
```

It moves the checkout to the newest release, after asking, and runs every step
again. The sealed secret is kept if it still unseals. On 1.6.0 and earlier run
`git pull` first.

### From a distribution package

openSUSE (Tumbleweed, Leap 16.0 - swap the repository name):

```bash
sudo zypper addrepo https://download.opensuse.org/repositories/home:/dmitrii.timoshenko/openSUSE_Tumbleweed/home:dmitrii.timoshenko.repo
sudo zypper refresh && sudo zypper install tpm-keyring-unlock
```

Fedora (44, 43, 42 - swap the repository name):

```bash
sudo dnf config-manager addrepo --from-repofile=https://download.opensuse.org/repositories/home:/dmitrii.timoshenko/Fedora_44/home:dmitrii.timoshenko.repo
sudo dnf install tpm-keyring-unlock
```

Debian 13, Ubuntu 24.04 / 26.04 (swap `Debian_13` for `xUbuntu_24.04` or
`xUbuntu_26.04`):

```bash
B=https://download.opensuse.org/repositories/home:/dmitrii.timoshenko/Debian_13
curl -fsSL "$B/Release.key" | gpg --dearmor | sudo tee /usr/share/keyrings/tpm-keyring-unlock.gpg >/dev/null
echo "deb [signed-by=/usr/share/keyrings/tpm-keyring-unlock.gpg] $B/ /" | sudo tee /etc/apt/sources.list.d/tpm-keyring-unlock.list
sudo apt update && sudo apt install tpm-keyring-unlock
```

Arch (no AUR package yet): clone the repository, then
`cd packaging/aur && makepkg -si`.

A package only installs files, so configure it yourself:

```bash
tpm-keyring-unlock-configure             # seal + wire up PAM, asks first
tpm-keyring-unlock-configure --upgrade   # after every package upgrade
tpm-keyring-seal                         # re-seal later, on its own
```

Use either a package or `./install.sh` on one machine, not both.

## What this protects, and what it doesn't

**Protected: the disk comes out and gets read somewhere else.** The sealed
blob is bound to this machine's TPM and its PCR7 state.

**Not protected: the whole machine is taken.** PCR7 covers the Secure Boot
state, not the kernel, the initrd or the kernel command line. Someone with
your laptop can add `init=/bin/bash` in GRUB, get a root shell, and the TPM
unseals for them. Binding more PCRs would mean re-sealing after every kernel
update to partly cover what disk encryption already covers.

**This replaces a keyring password kept in a plaintext file. It is not a
substitute for full-disk encryption.**

- Root, or you, on the running machine can read the unsealed password.
- A failed fingerprint still makes the TPM unseal. The login fails and the
  password is discarded.
- The TPM key is shared by every user of the machine, the sealed secrets are
  not: the helper refuses a blob the user logging in does not own.

## How it works

1. Some distros start `gnome-keyring-daemon` before PAM can unlock it, so PAM
   unlocks a second, disconnected one. The installer masks the unit. If you
   are asked even after password logins, this alone may be your fix:

   ```bash
   systemctl --user mask gnome-keyring-daemon.socket gnome-keyring-daemon.service
   ```

2. A finger gives PAM no password, so the keyring module has nothing to
   unlock with. A small module unseals it and passes it on:

   ```
   auth    required        pam_fprintd.so
   auth    optional        pam_tpm_keyring_authtok.so   <- added by this tool
   auth    optional        pam_gnome_keyring.so         <- or pam_oo7.so
   ```

The module can neither grant nor deny a login, and does nothing when a
password was typed. A stack is wired only if everything that runs after the
module is known not to turn that password into a login. Otherwise the
installer leaves it alone and prints the reason.

Fedora's `gdm-fingerprint` has no keyring lines, so the installer adds them
too. Only `/etc/pam.d` is edited. Where `gdm-fingerprint` is only in
`/usr/lib/pam.d`, as on Fedora 45, the installer offers to create a copy. gdm's
updates to the original then stop reaching you until the copy is deleted. The
same goes for any other stack you copy yourself to have it wired:

```bash
sudo cp /usr/lib/pam.d/gdm-password /etc/pam.d/gdm-password
```

## The fingerprint reader dropping out mid-prompt

One bad scan, or 30 seconds without a touch, and GNOME drops fingerprint for
the rest of the lock screen. The installer offers to give `gdm-fingerprint`
three attempts instead. If a gdm update undoes it, re-run `install.sh`.

## Fingerprint for `sudo`

```bash
sudo pam-auth-update --enable fprintd
```

Re-run `install.sh` afterwards. On Debian and Ubuntu this profile also takes
the sensor at the lock screen, with one attempt, so it conflicts with the
three attempts above. The installer explains that and offers to disable it.

To have both, disable the profile and give `sudo` a line of its own, above
`@include common-auth` in `/etc/pam.d/sudo` (and `sudo-i`, if you use it):

```
auth    sufficient    pam_fprintd.so
```

A finger alone is then enough to become root. A mistake here can lock you out
of `sudo`, so keep a root shell open until `sudo -k; sudo true` works. For
polkit, answer `n` to the installer's question, or add the same line to
`/etc/pam.d/polkit-1`, copied from `/usr/lib/pam.d` if it is only there.

## Power-button LED

On a Framework laptop the reader is in the power button, and the installer
offers to blink the button while it waits for a finger. It is a sandboxed
service with a system user of its own, and a udev rule lets that user write
this one LED. The idea is
[framework-fingerprint-led-blink](https://github.com/alejandroqh/framework-fingerprint-led-blink)'s,
by alejandroqh.

```bash
sudo systemctl disable --now tpm-keyring-led     # switch it off
journalctl -u tpm-keyring-led -b                 # why it does not blink
echo chromeos-auto | sudo tee /sys/class/leds/chromeos:*:power/trigger   # LED stuck dark
```

## SELinux

Fedora's policy keeps GDM (`xdm_t`) away from the TPM, so the helper cannot
unseal at a GDM login. The installer loads a module with one rule:

```
(allow xdm_t tpm_device_t (chr_file (open read write)))
```

It covers everything GDM runs as root, not only the helper: a compromised GDM
could then send the TPM commands of its choosing. The greeter itself stays
out, through file permissions. `uninstall.sh` offers to remove the module, or
run `sudo semodule -r tpm_keyring_unlock`.

If the installer could not check the policy, look for the denial after a
fingerprint login: `sudo ausearch -m avc -c tpm2_load`.

## Uninstall

```bash
./uninstall.sh      # tpm-keyring-unlock-deconfigure, if you used a package
```

It asks before each step. Your keyring password is never changed.

## Troubleshooting

- **Still prompted.** `journalctl -b | grep -E 'gkr-pam|oo7'` shows which
  service handled the login. Re-run `install.sh` and it will offer that stack
  or say why not.
- **Stopped working after an upgrade to Fedora 45.** gdm moved its PAM files
  to `/usr/lib/pam.d`, and your edited ones became `.rpmsave`. Re-run
  `install.sh`, or `tpm-keyring-unlock-configure --upgrade`, and accept the
  copy.
- **Broke after a reboot.** Run
  `sudo /usr/local/sbin/tpm-keyring-unseal $USER >/dev/null; echo $?`. Not 0
  usually means a Secure Boot setting changed: run `bin/seal.sh`.
- **Login pauses for seconds, then works.** Run `bin/seal.sh` and choose
  Overwrite with the same password.
- **The helper's own messages under GDM:**
  `journalctl -b -t gdm-session-worker | grep tpm-keyring-unseal`.
- **Anything deeper.** [`JOURNAL.md`](JOURNAL.md) has the reasoning, the
  measurements and every bug so far.

## Compatibility

Built and verified on one real machine, with Ubuntu, GNOME and GDM. Tested in
VMs on Ubuntu 24.04 and on Fedora 44 and 45 with SELinux enforcing, with a
stand-in for the fingerprint reader. Other GNOME distros, display managers and aarch64 should work. KDE with
KWallet, machines without TPM 2.0 or Secure Boot, and other init systems will
not. See [`test/README.md`](test/README.md) for what is covered.

## Security

Found a way to reach a secret you should not? See [`SECURITY.md`](SECURITY.md).

## License

MIT, see [LICENSE](LICENSE).

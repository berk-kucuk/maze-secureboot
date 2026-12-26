# maze-secureboot

The Secure Boot / Unified Kernel Image machinery that keeps a Maze system
bootable across kernel updates — **as a pacman package**, so it can be fixed
after a machine has already shipped.

## Why this package exists

Every file in here used to be written per-machine, as inline heredocs, by the
installer (`maze-installer/.../deploy-to-target.sh`) into `/usr/local/bin`,
`/etc/pacman.d/hooks`, `/etc/kernel/install.d` and `/etc/systemd/system`.

That made them **unreachable**. pacman owned none of those files, so a bug in
the signer — or an upstream `systemd` change that broke the `kernel-install`
contract — could never be fixed on an already-installed machine. The one
subsystem whose failure mode is *"the computer does not boot"* was the one
subsystem with no update path.

Now a fix is `pkgrel++` and a publish to `[mazelinux]`. `maze-meta` depends on
this package, so every existing Maze install picks it up on the next
`pacman -Syu`.

## What it ships

**Keeping the chain current and signed**

| Path | Role |
|---|---|
| `/usr/bin/maze-sb-sign` | Signs the UKI with the machine MOK, installs it as `EFI/BOOT/grubx64.efi` (shim's second stage), keeps shim current (see *Shim updates* below), keeps a rollback copy, prunes stale UKIs. Also keeps the firmware entries: "Maze Linux (recovery kernel)" via shim, plus **"Maze Linux (no shim, Secure Boot off)"** and "Maze Linux (recovery kernel, no shim)", which start the UKIs directly — the way in if shim itself ever breaks (disable Secure Boot, pick it from the firmware boot menu). All appended at the end of BootOrder. `flock`-serialised. |
| `/usr/bin/maze-kernel-install-add` | Runs `kernel-install add` for each upgraded kernel — the step stock Arch never performs. |
| `/usr/share/libalpm/hooks/85-maze-kernel-install.hook` | Fires on `usr/lib/modules/*/vmlinuz`; rebuilds the UKI **before** the re-sign pass. |
| `/usr/share/libalpm/hooks/zz-maze-secureboot.hook` | Idempotent re-sign after kernel/nvidia/dkms/mkinitcpio/systemd changes. |
| `/usr/bin/maze-sb-rotate-key` | Opt-in, never run automatically. Replaces the machine MOK key so every image ever signed with the old one stops booting (MOK has no revocation list). Staged `start` → `continue` → `continue` → `continue`, one MokManager confirmation and reboot per stage; boot images are only ever signed with an already-enrolled key, and the old key is deleted only after the new images have booted. `cancel` backs out of any stage. |
| `/usr/bin/maze-sb-mok-cleanup` | Opt-in. Asks MokManager to stop trusting keys this machine no longer needs: the Maze **live-ISO key** (shared by every machine that enrolled it; the installed system never boots with it) and machine keys of earlier installs. Never touches the current key, a rotation in progress, or non-Maze keys, and refuses while any boot image still needs another key. `/usr/share/maze-secureboot/live-iso-mok.cer` identifies the ISO key. |
| `/usr/lib/kernel/install.d/85-maze-sb-trust.install` | Records the sha256 of the UKI `kernel-install add` just built (in `/var/lib/maze-secureboot/trusted-ukis`), before it reaches the ESP. `maze-sb-sign` signs only UKIs listed there whose kernel is installed; anything else on the ESP is reported as REFUSED and left untouched. |
| `/usr/lib/kernel/install.d/95-maze-sb-sign.install` | Signs inline during every `kernel-install add`, including manual ones. |
| `/usr/lib/maze-secureboot/kernel-install-add` | Wrapper both rebuild paths use. If `kernel-install add` fails but the new UKI provably reached the ESP (sha256 matches this run's build record), the failure came from a non-Maze plugin running after the boot image was in place — reported as a warning, not as "do NOT reboot". |
| `/usr/lib/maze-secureboot/{sbcheck,esp}.sh` | Shared by every tool here: `maze_signed_by` (the strict "signed with this key" test, see below) and `maze_find_esp` (one ESP-detection rule, so the signer and the checker always look at the same partition). |
| `/etc/kernel/install.d/99-uki-uefi-setup.install` → `/dev/null` | Masks virt-firmware's plugin, which registers UKIs as direct firmware entries (wrong on a shim chain) and, since 26.10, fails every `kernel-install add` with "shim binary needed but not found". |
| `/usr/lib/systemd/system/maze-splash-sync.{service,path}` | Puts the chosen boot splash into the UKI. KDE's Boot Splash Screen module and `plymouth-set-default-theme` only write `/etc/plymouth/plymouthd.conf` and run the inert `mkinitcpio -P`, so on its own a new theme never reaches the boot image. The path unit sees the change and runs `maze-initramfs-rebuild`, once per actual theme change (the theme the UKI was built with is kept in `/var/lib/maze-secureboot/splash-theme`). A shutdown waits for a running rebuild instead of cutting it off, and every boot checks once more and finishes anything left over. |
| `/usr/lib/systemd/system/maze-sb-resign.{service,path}` | Self-heal for kernel writes with no pacman transaction. When it fires during a pacman transaction (UKIs still being built), it waits for pacman to finish and signs the final state instead of failing on a half-built set. |
| `/usr/lib/systemd/system/systemd-boot-update.service.d/99-maze-resign.conf` | Repairs the chain after `bootctl update` overwrites `BOOTX64.EFI`. |
| `/usr/lib/systemd/system-generators/maze-sulogin-generator` | Decides on every boot whether the emergency/rescue shell may open without a root password (see *The emergency shell* below). |

**Refusing to let you reboot into a broken chain**

| Path | Role |
|---|---|
| `/usr/bin/maze-boot-check` | End-to-end verification of the whole chain — 13 checks, each with the command that fixes it. `--repair` rebuilds and re-signs. |
| `/usr/share/libalpm/hooks/zzz-maze-boot-verify.hook` | Last hook of every relevant transaction; runs the check and raises the flag. |
| `/usr/bin/maze-boot-guard` + `.service` / `.path` | Holds a logind shutdown inhibitor while `/var/lib/maze/boot-unsafe` exists. |
| `/usr/bin/maze-boot-notify` + `etc/xdg/autostart` | Critical desktop notification at login. |
| `/etc/profile.d/maze-boot-warning.sh` | Same warning on TTY and SSH, where notifications never arrive. |
| `maze-boot-check.timer` | 3 min after boot, then daily — catches drift outside any transaction. |

### Why a separate end-to-end check

Every layer above fails loudly in its own lane, but until now nothing verified
the chain as a whole. A machine can pass every individual step and still not
boot. The clearest case: a UKI that builds and signs perfectly but carries an
initramfs with no `encrypt` hook on a LUKS root. It boots, cannot unlock its own
disk, and no signer, hook or unit anywhere reports a problem.

`maze-boot-check` verifies UKI coverage for every installed kernel, that
`grubx64.efi` points at a kernel whose modules are still on disk, that it is
byte-identical to the UKI it claims to be, its MOK signature, shim's presence,
MOK enrolment when Secure Boot is actually on, the `encrypt` hook against a LUKS
root, that the cmdline's UUIDs resolve to real devices, `layout=uki`, ESP
headroom, and that nothing in `/etc` is shadowing the packaged files.

### What the guard does and does not stop

Blocked, with the reason printed: Plasma's log-out menu, `systemctl reboot` from
a session, anything else that goes through logind. **Not** blocked, on purpose:
`systemctl reboot -i` and `reboot -f`. An administrator keeps the last word on
their own machine; the job here is to make the decision an informed one, not to
lock anyone out of their computer.

## What stays per-machine (installer-owned, not packaged)

* `/var/lib/maze-secureboot/MOK.{key,crt,cer}` — the per-machine signing key
* `/var/lib/maze-secureboot/{shim,mm}x64.efi` — the **last known good** shim: copied off the ISO at install, replaced only by a newer `shim-signed` that has booted this machine
* `/etc/kernel/cmdline` and `/etc/kernel/install.conf` (`layout=uki`)
* the `Maze Linux` NVRAM boot entry, and `ENROLLMENT.txt`

### The signing key and disk encryption

`MOK.key` is not encrypted itself: it has to be usable at every kernel update
without anyone typing a passphrase. Root can always read it (root can also
replace the kernel); `maze-boot-check` keeps it root-only and puts loose
permissions right. What protects it from everyone else is the disk: on an
encrypted install, someone with the disk in hand cannot read it. On an
**unencrypted** disk they can copy it and sign a boot image this machine will
trust. The installer says so (in the log and in `ENROLLMENT.txt`), and
`maze-boot-check` reports it as a `[NOTE]` (not a failure: nothing about the
next boot is broken).

Be clear about what Secure Boot covers here: it stops someone with the disk
(but not the passphrase) from changing what boots. It does **not** stop root on
the running system — root can read the key, and every rebuild signs whatever
initramfs and cmdline root configured. And because the Microsoft third-party CA
is in the firmware's db, it does not stop another vendor's signed boot chain
either.

There is no TPM unlock: the busybox `encrypt` hook never reads LUKS2 tokens, so
`systemd-cryptenroll --tpm2-device=...` enrols something nothing uses. (Earlier
versions of `maze-boot-check` recommended it.) PCR 7 alone would also be a poor
policy: it does not change when an older image signed with the same key boots.

### Optional: firmware and MokManager passwords

Neither is set by Maze, because a forgotten one costs more than it protects for
most people. Both close the same physical-access hole and are worth it if you
can keep them safe:

* a **firmware setup password** stops others from turning Secure Boot off;
* `sudo mokutil --password` makes MokManager ask for a password, so nobody can
  enrol a key of their own from the blue screen.

## Shim updates

`shim-signed` is a dependency, and `maze-sb-sign` treats its
`/usr/share/shim-signed/shimx64.efi` as a *candidate*, never as a given — a new
shim writes its own SBAT revocations into firmware the first time it runs, and
that cannot be undone:

1. **Checked first:** Microsoft-signed **by a CA in this firmware's `db`** (the
   Microsoft UEFI CA 2011 expired in 2026; a shim signed only with the 2023 CA
   does not start on firmware that lacks it, and a firmware update is what adds
   it); its generation not revoked by the firmware (`SbatLevelRT`); not older
   than the last known good; and the revocations it would apply must not revoke
   the systemd-stub the UKIs are built on.
2. **One-time trial** (only while Secure Boot is on): the candidate goes into
   `EFI/maze-trial` with a copy of `grubx64.efi`, gets a firmware entry, and
   `BootNext` points at it. `EFI/BOOT` keeps the last known good shim. The
   firmware uses `BootNext` once, so if the new shim does not start, the next
   start is the usual one again — no boot menu, no user action.
3. **Promotion:** the next start came up with Secure Boot on through
   `EFI/maze-trial` (systemd-stub's `StubImageIdentifier`): the candidate becomes
   the last known good and moves into `EFI/BOOT` and the recovery chain.
4. **Rejection:** the next start came through `EFI/BOOT` instead. It is recorded
   in `/var/lib/maze-secureboot/shim-rejected`; `sudo maze-sb-sign --retry-shim`
   offers it again. A firmware that ignores `BootNext` is treated the same way
   (the shim could not be tried safely).

If the last known good is itself revoked, the candidate goes everywhere at once
(there is nothing left to protect). `maze-boot-check` reports a trial, a
rejection, and any shim on the ESP the firmware has revoked.

Until 2.2 the trial put the candidate straight into `EFI/BOOT` and relied on the
firmware falling through to the recovery entry at the end of `BootOrder`; many
firmwares stop on "Security Violation" instead. A trial still pending from that
scheme is settled by the old rules.

## "Signed with this machine's key" — `sbcheck.sh`

`sbverify --cert MOK.crt IMAGE` is **not** proof that IMAGE was signed with the
machine key: it also accepts a signature made by any foreign key whose
certificate comes with an intermediate CA (tested with sbsigntools 0.9.5 /
OpenSSL 4.1). Up to 2.2, `maze-sb-sign` took that answer as "this UKI is ours",
so a UKI planted on the ESP and signed that way was re-signed with the machine
key and installed as `grubx64.efi` — a Secure Boot bypass for anyone who could
write to the ESP. Every tool now uses `maze_signed_by` from
`/usr/lib/maze-secureboot/sbcheck.sh`: exactly one signature, its digest matches
the image (sbverify), and OpenSSL, given the machine certificate and nothing
from the signature itself, verifies that signature with its public key.

## The emergency shell

Root is locked on Maze, and `sulogin` refuses a locked account, so a failed
mount would leave no shell at all. `maze-sulogin-generator` sets
`SULOGIN_FORCE=1` for `emergency.service` and `rescue.service` **only** when
reaching that shell proves the disk passphrase was typed: the root is unlocked
by the busybox `encrypt` hook (`cryptdevice=`), with no `cryptkey=`, no
`/crypto_keyfile.bin` in the initramfs, and not via `rd.luks*`. Anywhere else —
an unencrypted disk included — `sulogin` asks for the root password as usual.

The earlier static drop-ins assumed the sealed cmdline made emergency mode
unreachable at will; that is only true with Secure Boot on, and Secure Boot can
usually be switched off by whoever sits at the machine.

Overrides: `/etc/maze/sulogin-force` (always allow) and
`/etc/maze/sulogin-never` (never). `.../maze-sulogin-generator --status` prints
the current decision.

## Migration off the old layout

Machines installed from an older ISO carry installer-written copies at the old
paths, and those **shadow** the packaged ones — a hook in `/etc/pacman.d/hooks`
overrides the same-named hook in `/usr/share/libalpm/hooks`, and likewise for
`/etc/kernel/install.d` over `/usr/lib/kernel/install.d` and
`/etc/systemd/system` over `/usr/lib/systemd/system`. pacman reports no file
conflict, because the packaged paths are all different. Without migration the
package would install and change nothing, while looking applied.

`maze-secureboot.install` therefore:

1. replaces the old `/usr/local/bin/maze-{sb-sign,kernel-install-add}` with exec
   shims pointing at `/usr/bin` — pacman has *already* read the hook directories
   by the time the scriptlet runs, so the old hooks can still fire once, at
   PostTransaction of this very transaction. If that same `pacman -Syu` also
   upgraded the kernel, a broken run there would fail exactly when the UKI needed
   rebuilding. The shims make every path lead to the packaged implementation;
2. deletes the shadowing hooks, kernel-install plugin, units and drop-in
   (including the pre-`zz-` name `95-maze-secureboot.hook`);
3. drops enablement symlinks left dangling by (2), reloads systemd, unmasks
   `systemd-boot-update.service`, applies the preset;
4. warns if `/etc/kernel/install.conf` has lost `layout=uki` on a machine that
   has a MOK key — that combination silently stops kernel updates from ever
   reaching the boot chain;
5. on **first** install only, rebuilds the UKI for every installed kernel and
   re-signs, in case the old unmanaged copies had been failing quietly.

`post_remove` deletes the shims (marked with `# maze-secureboot-compat-shim`) so
they never point at a binary that is gone.

## Installation

> **Part of Maze Linux.** Every Maze Linux system already has it (pulled in by `maze-meta`). It is built around Maze's own system layout, so installing it on another distribution is not supported.

### From the Maze repository

**On Maze Linux** the repository is already configured:

```bash
sudo pacman -S maze-secureboot
```

**On Arch Linux and Arch-based distributions**, add the repository once:

1. Import and trust the Maze signing key:

   ```bash
   curl -O https://mazerepo.berkkucukk.com.tr/packages/mazelinux.gpg
   gpg --show-keys --with-fingerprint mazelinux.gpg
   sudo pacman-key --add mazelinux.gpg
   sudo pacman-key --lsign-key 7C4D515A6B930CB04794CEF6147C8159B3E2EE5F
   ```

   The fingerprint `gpg` prints must be `7C4D 515A 6B93 0CB0 4794  CEF6 147C 8159 B3E2 EE5F`.

2. Add the repository to the end of `/etc/pacman.conf`:

   ```ini
   [mazelinux]
   SigLevel = Required DatabaseOptional
   Server = https://mazerepo.berkkucukk.com.tr/packages
   ```

3. Sync and install:

   ```bash
   sudo pacman -Syu maze-secureboot
   ```

Optionally install `mazelinux-keyring` as well; it keeps the signing key up to date through pacman.

Remove with `sudo pacman -Rns maze-secureboot`.

### Build from source

```bash
sudo pacman -S --needed base-devel git
git clone https://github.com/berk-kucuk/maze-secureboot.git
cd maze-secureboot
makepkg -si
```

## Build

```bash
./build.sh                       # -> maze-secureboot-<pkgver>-<pkgrel>-any.pkg.tar.zst
./build.sh --install             # build + pacman -U
./build.sh --repo ../MazeLinux/localrepo
```

Publish to `[mazelinux]` **before** bumping `maze-meta`, or `pacman -Syu` fails
with "target not found" on every existing machine.

## Boot-default pinning and rollback

`maze-sb-sign` reads `/etc/maze/kernel-default` — the pkgbase pinned by
`maze-kernel-helper set-default` — and installs **that** kernel's UKI as
`grubx64.efi`. It used to always take the newest installed kernel, so every
kernel install or update silently discarded the user's choice (the switcher had
to warn about it after each `set-default`). The pin is advisory: if the pinned
kernel is not installed, or has no UKI on the ESP, the signer falls back to the
newest and says why.

Because shim chainloads `grubx64.efi` and nothing else — there is no
systemd-boot menu, and the sd-boot NVRAM entry is deliberately removed — a bad
kernel used to leave no way back except a live USB. The signer now keeps the
outgoing image as `grubx64.efi.maze-prev`, rotating it only when the kernel
*version* changes (tracked in `grubx64.efi.maze-kver`), so the three
signer invocations of a single kernel upgrade cannot overwrite the fallback with
the image it is a fallback for. Recovery is a copy:

```bash
cp -f /boot/EFI/BOOT/grubx64.efi.maze-prev /boot/EFI/BOOT/grubx64.efi
```

Stale UKIs are now pruned **before** signing as well as after. The after-only
prune meant a run that kept failing could never reclaim the space causing the
failure — and a full ESP is the obvious way for `sbsign` to fail, so the one
situation the cleanup existed for was the one where it never ran. UKIs of
installed kernels are never touched, which is what makes a second kernel (and
the pin) work. Only images this install signed or built are pruned:
`EFI/Linux` is shared with every other system on the ESP, and another Linux's
UKIs there are left alone (and not reported as broken by `maze-boot-check`).

### The kept previous kernel

`keep-kernel` keeps the version a kernel upgrade replaced in
`/usr/lib/modules/.maze-kept/<kver>`; picked from the boot menu, its modules
are bind-mounted onto `/usr/lib/modules/<kver>`. It is never the default, even
while it runs.

One version is kept per kernel package, plus the running one: after two kernel
updates without a restart, the version just replaced has never started this
machine, so the one that is running stays too. It goes with the first update of
that kernel after a restart into another version (or earlier, once it is no
longer running, if the ESP runs short of space).

To install that exact version again while running it, pacman
needs to be told the mounted files may be replaced (it checks for conflicts
before any hook can step aside):

```bash
sudo pacman -U --overwrite '/usr/lib/modules/<kver>/*' /var/cache/pacman/pkg/linux-<version>-x86_64.pkg.tar.zst
```

The next `settle` turns the kept copy into the real module tree. A mounted
copy — the kept version, or the snapshot of an upgrade that was cut off — is
never deleted or snapshotted over while it is in use.

## Still not handled

Out-of-tree modules (nvidia, dkms) are not signed. That is harmless while the
Arch kernel does not enforce lockdown, but it would break those modules if
upstream ever enables it under Secure Boot.

## License

Copyright © 2026 Berk Küçük

Released under the GNU General Public License v3.0 — see [LICENSE](LICENSE).

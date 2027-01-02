# Sysexts

A sysext adds programs to `/usr` without a new image. Each is a folder in [extensions](../extensions), and
[mkosi](https://github.com/systemd/mkosi) builds it. `just ext` calls mkosi, and tests, signs and publishes what it makes.
[nvidia](#nvidia) is in a folder of its own, as it fits one kernel and is built with the image that has it.

| Sysext | What it is for |
|---|---|
| [`workstation`](#workstation) | Files, Disks, Ghostty, Firefox Beta and GNOME extensions, for the workstation image alone |
| [`desktop`](#desktop) | Ghostty, GNOME extensions and Stowah for Aurora Fedora Remix 45. Use instead of `workstation`, never alongside it |
| [`nvidia`](#nvidia) | NVIDIA's driver, for one kernel of the image |
| [`homebrew`](#homebrew) | Homebrew: command line tools that Fedora lacks |
| [`cockpit`](#cockpit) | looking after a machine from a browser, with pages for virtual machines and the firewall, and QEMU |
| `crampon` | [builds Alpine Linux images](https://github.com/defrostediceman/crampon): disks for virtual machines, and container images |
| `spawnah` | [virtual machines and containers](https://github.com/defrostediceman/spawnah). For machines it needs the `cockpit` sysext too, which has QEMU: `spawnah check` says what is missing |
| [`network`](#network-firmware-bench--hardware) | a router, a WireGuard tunnel, a Wi-Fi client or access point |
| [`firmware`](#network-firmware-bench--hardware) | a machine on real hardware: the server image has no firmware |
| [`hardware`](#network-firmware-bench--hardware) | a machine on real hardware: its network cards, PCI devices, board and interrupts, and [firmware updates](#firmware-updates) |
| [`bench`](#network-firmware-bench--hardware) | a hardware bench: phones and boards over USB, SD cards through a USB-SD-Mux, arm64 containers on an x86-64 machine |
| [`wireshark`](#wireshark) | Wireshark, for the workstation or Aurora: looks at network traffic, and captures it without root |
| [`keyd`](#keyd) | gives keys other functions, such as another one when held. Nothing changes until a machine brings its settings |
| [`sudo`](#sudo) | a real `sudo`, for a machine whose scripts call it. The others have `run0` |
| [`small-base`](#small-base) | what `cockpit` needs & novatron's image has, for a machine on a smaller Fedora base |

A machine names the ones it wants in its [stowah](https://github.com/defrostediceman/stowah) configuration, and stowah keeps
them up to date:

```toml
[sysext.network]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/network:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"
```

**The tag.** `TAG` in [extensions/mkosi.conf](../extensions/mkosi.conf) says where all but nvidia are published. Machines read it as
`45-x86-64` or `45-arm64`, and take what is merged here at their next update.

- **Why `45` and not `main`:** most sysexts hold programs made for Fedora 45, and systemd does not merge those on another
  release. So a machine names the release it runs, and changes the tag in its configuration when it moves to the next one.
- **To try a big change on one machine first:** set the tag to another, such as `next`, and name that in the machine's
  configuration. Don't leave it there for long: meanwhile the other machines get nothing new, not even Fedora's updates.

## Add one

If Fedora has it as a package, two small files are enough. `extensions/scan/mkosi.conf` says what is in it:

```ini
[Content]
Packages=nmap
```

`extensions/scan/test` is a bash script that runs where the sysext is merged, and fails if any command in it does. Here
`nmap --version` would do. `just lint` refuses a sysext that has none.

Only what the packages add to `/usr` goes in. The build says at its end what it left out, such as files in `/etc`: if the program
needs one, a machine gives it in its confext. Files of your own go in `extensions/scan/mkosi.extra/usr`, and a change to a file of a
package in `extensions/scan/patches`. [The README of actions/mkosi](https://github.com/defrostediceman/actions/tree/main/mkosi)
explains the rest, and what each error means. `just ext manual | less` has every setting of a `mkosi.conf`.

**To add a package to a sysext that is there:** a line under its `Packages=`, and a line in its `test` that runs the program.
Without that second line, nothing tells you if the program doesn't start.

Open a pull request, and merge it when its checks are green. Once the workflow Sysexts is green on `main` too, a machine takes it
with this in `/etc/stowah/config.toml`:

```toml
[sysext.scan]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/scan:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"
```

## Build and test one by hand

You need `podman` and `just`. These are the commands that CI runs:

```sh
just ext build network      # leaves it in output/network-x86-64
just ext test network       # merges it in a container of the published image, and runs its test. It asks for your password
just ext show network       # lists what is in it
just ext each build test    # builds and tests all of them, but nvidia
```

`just ext` fetches the folder `mkosi` of [defrostediceman/actions](https://github.com/defrostediceman/actions) at the commit that
[sysexts.yaml](../.github/workflows/sysexts.yaml) names, so both are always the same version. For a newer one, change the commit there,
in both places. To try a change to that folder, name your clone: `ACTIONS=~/actions just ext build network`.

`cockpit`, `homebrew`, `workstation` and `wireshark` can also be booted in a virtual machine, which shows whether SELinux and the services
agree. That needs KVM, QEMU and OVMF:

```sh
just ext build cockpit
just boot cockpit                                 # on the published image
just build                                        # or on one built here, to try a change to it
just image=localhost/fedora-bootc boot cockpit
```

For workstation, the last two are `just build && just build-workstation` and
`just workstation=localhost/fedora-bootc-workstation boot workstation`.

## How a change reaches the machines

A pull request that touches `extensions/` starts the workflow [Sysexts](../.github/workflows/sysexts.yaml). It builds and tests
every sysext on both architectures, and boots those four on x86-64. On `main` it then signs and publishes them. It also runs
every night, for Fedora's updates. One that comes out the same isn't published again, so machines download only what changed. If
one fails, none is published until it is fixed.

- **Look at its checks before you merge.** GitHub doesn't wait for them. The two that `main` requires, `lint` and `ci`, belong to the
  images, and the sysexts' can't be required, as most pull requests don't start them.
- A change to the images or the justfile doesn't start it. To try one with the sysexts, boot them on an image built here, as above.

## A new release of crampon, spawnah or cockpit-machined

Its `mkosi.conf` has the version, with its project in a comment behind it:

```ini
ImageVersion=0.19.22 # defrostediceman/spawnah
```

Renovate looks for releases every few hours. It opens a pull request with the new version, and merges it itself once every check
is green, the sysexts' too. If one is red, the pull request stays open and is assigned to you, and the machines keep what they have. You
can also change the version yourself. The build only takes RPMs of that version, signed with
[our key](../extensions/RPM-GPG-KEY-defrostediceman).

## Hold a version, or go back

- **To hold one of the three:** delete the comment behind its version. Renovate no longer sees it.
- **To go back on one machine, at once:** `run0 stowah rollback sysext.NAME`. It keeps the previous version until a newer one
  is published, even if that has the same fault. So put it right here too:
- **To go back on every machine,** make a pull request with one of these, and merge it. Once Sysexts is green on `main`, the
  machines take it at their next update, or at once with `run0 stowah sync sysext.NAME`.
  - A bad release of one of the three: put the older version in its `mkosi.conf`, and delete the comment.
  - A bad Fedora package: name the version you want in its `mkosi.conf`, `dnsmasq-2.93-2.fc45`. `dnf list --showduplicates dnsmasq` shows which
    there are.
  - A bad change made here: `git revert COMMIT`.

## When the published image is behind

Sysexts are built on the published images. If a build stops with `the packages replace these of the OS`, a package needs something
newer than the image holds. Each new Cockpit does this, about every two weeks: it needs `cockpit-ws-selinux` of its own version,
and that is in the image. Nothing is broken, as machines keep what they have. But no sysext is published until the image has caught
up, and new releases of the three projects wait too.

1. Make a new image: run the workflow Build on `main` by hand. It also runs every Friday.
2. Once Build has published the image, run Sysexts on `main` by hand, or wait for the night.
3. If a pull request is waiting, run its failed checks again.

## A new Fedora release

This finds each place that names the release:

```sh
git grep -nw 45 -- justfile renovate.json '*Containerfile' '*mkosi.conf' '*extension-release.*'
```

The machines stay on `45` until you move them, but nothing new is published there from step 1 on. So do all three in one week.

1. The images, in a pull request of their own: what it finds in `justfile`, `renovate.json`, `nvidia/` and the two folders of the
   images, `fedora` and `fedora-workstation`. Build then publishes them as `46`.
2. The sysexts, once those are published, as they are built on them: what it finds in `extensions/` and `tests/`.
3. Each machine: the tag of each sysext in its stowah configuration, and `run0 bootc switch` to the image with the new tag.

## nvidia

NVIDIA's driver. A driver fits one kernel only, so each kernel of the image has a sysext of its own, and its tag is the kernel, as
`uname -r` prints it. It is for x86-64 only. A machine names it like this, and stowah puts its kernel in place of `{kernel}`:

```toml
[sysext.nvidia]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/nvidia:{kernel}"
key = "/usr/share/pki/sigstore/novatron.pub"
kernel = true
```

| What is in it | Version |
|---|---|
| [nvdriver](https://github.com/nvdriver/nvdriver), the default driver | 0.4.0 |
| NVIDIA's open kernel modules, the fallback | 620.85.02 |
| NVIDIA's userspace and GSP firmware, as its `.run` installs them, but for `libnvidia-gtk2` and `libnvidia-pkcs11`, which need libraries that Fedora hasn't got | 620.85.02 |
| Ada boot firmware, from the kernel object of NVIDIA's open modules (MIT or GPL-2.0) | 580.178.04 |

### On a machine

- **Secure Boot.** Its modules are signed with novatron's MOK, whose certificate is [nvidia/mok.crt](../nvidia/mok.crt). A machine
  that boots a [sealed image](signing.md#sealed-images) with Secure Boot has it enrolled already. On any other, enrol it
  once: steps 1 and 4 of [Install a machine](install.md) say how.

- **Kernel updates.** A machine can hold the sysexts of several kernels, and systemd merges only the one for the kernel that runs.
  **Nothing fetches the next one before the reboot, unless the machine is told to:** `run0 stowah fetch --kernel KERNEL`. Without
  that, the first boot into a new kernel has no NVIDIA driver, and nouveau may take the card. stowah fetches the sysext during that
  boot, and the driver loads at the next one.
- **Which driver.** nvdriver is the default. For NVIDIA's open modules, link `/etc/modprobe.d/nvidia-driver.conf` to
  `/usr/share/nvidia-sysext/nvidia-open.conf`, and reboot.
- **As it boots,** udev loads the driver when it finds an NVIDIA display controller. `nvidia-driver-wait` holds the display
  manager until then, `nvdriver-devnodes` gives nvdriver's devices NVIDIA's names, and `nvidia-cdi` writes `/etc/cdi/nvidia.yaml`
  for containers if the machine has `nvidia-ctk`, which neither the image nor this sysext brings.
- **Suspend and hibernate** keep video memory. Don't set `NVreg_TemporaryFilePath`: `systemd-sleep` opens that file, and SELinux
  denies it (`nvidia_suspend returned 0x59`). For s2idle with the GPU powered off, where the firmware supports it, a machine can
  add `NVreg_EnableS0ixPowerManagement=1`.
- **OpenCL** reads `/etc/OpenCL/vendors/nvidia.icd`, which a sysext can't hold: a machine adds it, with the line
  `libnvidia-opencl.so.1`.
- **Modules of your own** in an image built on this one can't be found while it is merged: its `modules.dep` lists the image's
  modules and the driver's.

### Build and test it by hand

It is built with the same commands as the others, in the folder [nvidia](../nvidia):

```sh
cd nvidia
just ext build nvidia   # for the kernel of the published image. It compiles two drivers: allow 25 GB of free disk
just ext test nvidia
just boot nvidia        # boots the published workstation with it in a virtual machine
```

With no key, it signs the modules with a test key, made for that build. Secure Boot refuses those, so don't use it on a machine.

For the kernel of an image you built with `just build && just build-workstation`, use these instead. They run as root, whose podman
has that image, so run `sudo rm -r nvidia/output` before you go back to the others:

```sh
just nvidia build
just nvidia test
just workstation=localhost/fedora-bootc-workstation boot nvidia
```

These show that it merges, on its kernel alone, and that the right modules would be loaded. They have no NVIDIA card, so only a
machine with one shows whether the driver works.

### How it is published

The workflow [Build](../.github/workflows/build.yaml) makes it for the kernel of the image it has just built, but only if there is
something new. What is published carries a version, which `just nvidia-version` prints: a hash of the last commit's files that it is
made of, and of the certificates and the key that machines trust it by. If the registry has this version for this kernel, the
workflow only boots it with the new workstation image, and runs its `test` there. So a new kernel builds it, or a change to any of
those files. A change to its `test` doesn't, nor does a newer `mkosi` folder of `actions`.

On `main` it is published before the images, so that no machine updates to a kernel that has no driver yet. The keys stay away
from what is downloaded and compiled:

- **The key for the modules** is `MOK_PRIVATE_KEY`, in the environment `publish`. The job that builds the images has it, as it signs
  those with it too. Of the driver's build, only the last step of the [Containerfile](../nvidia/extensions/nvidia/Containerfile) sees it.
  That one has nothing but Fedora's tools and no network, and takes only plain files from the steps before it.
- **On `main`, nothing in the sysext runs on the runner,** only in the virtual machine that `just boot nvidia` starts. That runs its `test`
  too, so publishing takes it as tested. `just nvidia test` runs it on the runner itself, as root, so only pull requests do that.
- **The keys for the image and the registry** are only in the job that publishes, which runs nothing of what was built.
- **A pull request has no keys.** It signs the modules with a test key, and puts the file `/usr/share/nvidia-sysext/TEST-KEY` in
  the image. The publishing job stops if it finds that file.

You shouldn't need to publish it by hand. If you do, use `just nvidia publish`, from a clean checkout: it refuses a test key's modules
too.

### Change it

- **A new driver:** the versions and their checksums are at the top of the Containerfile. nvdriver's release notes say which
  version of NVIDIA's files it is made for. That one is also in
  [nvdriver.conf](../nvidia/extensions/nvidia/mkosi.extra/usr/share/nvidia-sysext/nvdriver.conf), where `test` checks it, and in the table above.
- **A new MOK:** [signing.md](signing.md#a-new-key) has the steps. A machine with Secure Boot that hasn't enrolled it refuses the next
  image, and the driver. The workflow stops on `main` if the secret and `nvidia/mok.crt` don't belong together.
- **To go back on one machine:** `run0 stowah rollback sysext.nvidia`, and reboot. It is for the running kernel alone: the next kernel's sysext
  has the newest driver again. If the driver came with a new kernel, there is no earlier one to go back to, so go back to the old kernel, which still
  has its own: `run0 bootc rollback`, and reboot.
- **To go back on every machine:** revert the change in `nvidia/`. The older driver is then built and published again.

## workstation

The applications the [workstation](images.md#workstation) leaves out, as a sysext for it alone.

| What | From | Key |
|---|---|---|
| Files (Nautilus), with previews of pictures, PDFs & videos whose codec the image has, which H.264 is not | Fedora | Fedora's |
| Disks (`gnome-disk-utility`) | Fedora | Fedora's; not a Flatpak, as it needs the disks themselves |
| [Ghostty](https://ghostty.org) | the [scottames/ghostty](https://copr.fedorainfracloud.org/coprs/scottames/ghostty/) COPR | `2DEF B319 CCC3 F393 B6DA EAB2 97C8 3CA0 FEB5 DAFB` |
| Firefox Beta | [Mozilla's RPM repository](https://packages.mozilla.org/rpm/firefox) | `14F2 6682 D091 6CDD 81E3 7B6D 61B7 B526 D98F 0353` |
| GNOME Extensions & the extensions AppIndicator, Background Logo, Blur my Shell, Caffeine, Dash to Dock, Just Perfection & Launch new instance, installed but not turned on | Fedora | Fedora's |

- The repositories and keys are in [ghostty/etc](../extensions/ghostty/etc) for Ghostty and [mkosi.sandbox/etc](../extensions/workstation/mkosi.sandbox/etc) for Firefox Beta,
  & each gives only its own package. Should Fedora have one of these too, it is still taken from here. If one changes its
  key, the build fails until the new key is put there: compare its fingerprint with what the project publishes first.
- It holds what the packages add to the workstation, & no package of the workstation's may change. It carries
  `ID=novatron-workstation` & `VERSION_ID=45`, no `SYSEXT_LEVEL`: it merges on the workstation only, whose `os-release`
  has `ID_LIKE=novatron-workstation`, whatever its kernel, & outlives kernel updates. The server refuses it.
- Two short scripts beside its `mkosi.conf` do what packages can't in a sysext: `mkosi.postinst` runs with the workstation's
  files underneath, `mkosi.finalize` on those of the sysext alone.
- Its GSettings schemas are compiled in `/usr/share/workstation-sysext/glib-2.0/schemas`, which sessions get as
  `GSETTINGS_SCHEMA_DIR` from `environment.d`, as a sysext cannot rebuild the image's. It carries the hicolor icon cache
  with its icons in it, & `mimeinfo.cache` with its programs.
- What the packages have in `/etc` is left out: LocalSearch's autostart file, as Files starts it over D-Bus, & Disks' warning of a
  failing disk.

## desktop

Part of the [workstation](#workstation)'s sysext, for [Aurora Fedora Remix](https://aurorasilicon.org) 45: Ghostty, GNOME Extensions,
AppIndicator, Blur my Shell, Caffeine, Dash to Dock & Just Perfection. It also has [stowah](https://github.com/defrostediceman/stowah),
which Aurora lacks. Aurora has the rest, such as Files.

- **Icons:** GNOME finds them through the links in `/usr/share/pixmaps`. Aurora's list of the icons in `hicolor` doesn't have them, & a list
  here would hide Aurora's own.
- **Libraries:** it holds only those that Aurora doesn't have. `test` names them, & fails if a package brings another.

**Install it.** Stowah does, as on other machines, but Aurora has neither stowah nor our key yet, so fetch both first:

```sh
sudo mkdir -p /etc/stowah
sudo curl -fsSLo /etc/pki/novatron.pub https://raw.githubusercontent.com/defrostediceman/novatron/main/cosign.pub
printf '%s\n' '[sysext.desktop]' 'image = "ghcr.io/defrostediceman/novatron/fedora/sysext/desktop:45-arm64"' 'key = "/etc/pki/novatron.pub"' | sudo tee /etc/stowah/config.toml
curl -fsSLO https://github.com/defrostediceman/stowah/releases/latest/download/stowah
sudo bash stowah sync sysext.desktop
rm stowah
```

Then log out & in, & turn on the extensions you want in the app Extensions. `systemd-sysext status` lists `desktop` if it is merged, & a
restart merges it again. From now on stowah is in the sysext, so `sudo stowah sync sysext.desktop` fetches a newer one. Nothing does that by itself.

**Before `dnf`, unmerge it.** While a sysext is merged, `/usr` is read-only. `dnf` then installs, upgrades & removes nothing, & says
`/usr is configured to be read-only`:

```sh
sudo systemd-sysext unmerge
sudo dnf upgrade
sudo systemd-sysext merge
```

Ghostty & the extensions are gone in between, so use another terminal, such as Ptyxis. A restart merges it too. So an update that
installs during a restart, such as `dnf offline`, can't work while the sysext is in `/var/lib/extensions`: use the commands above.

**Make Aurora check who signed it.** Stowah checks what it downloads. But at each start systemd merges any image, signed or not, unless a
policy says otherwise. Do this before you install the sysext, or between `sudo systemd-sysext unmerge` & `sudo systemd-sysext merge`:

```sh
sudo mkdir -p /usr/lib/verity.d /etc/systemd/sysext.conf.d
sudo curl -fsSLo /usr/lib/verity.d/novatron-ext.crt https://raw.githubusercontent.com/defrostediceman/novatron/main/fedora/system-files/usr/lib/verity.d/novatron-ext.crt
printf '[SysExt]\nImagePolicy=root=signed+absent:usr=signed+absent\n' | sudo tee /etc/systemd/sysext.conf.d/60-signed.conf
```

- It needs both: the certificate says whom to trust, & the policy refuses all others.
- `openssl x509 -in /usr/lib/verity.d/novatron-ext.crt -noout -fingerprint -sha256` must print
  `D0:4A:DB:C7:4E:39:FA:C1:3E:DE:99:95:F6:4F:E3:D1:48:0D:8F:44:4C:DB:B4:30:B0:A9:19:DA:29:BE:D4:22`.
- The policy is for every sysext of the machine. One image that isn't signed, or by another key, stops them all from merging. The
  certificate of another key can go in the same folder.
- A certificate in `/etc/verity.d` counts too, for systemd & for stowah since 0.3.0.

## homebrew

[Homebrew](https://brew.sh) for the server & the workstation. It holds Homebrew, at the commit pinned in
[its Containerfile](../extensions/homebrew/Containerfile), with git & tar, which Homebrew needs & the images lack. Formulae
come from [stowah](https://github.com/defrostediceman/stowah), not from the sysext.

- `homebrew-setup.service` clones Homebrew into `/home/linuxbrew/.linuxbrew` the first time the sysext merges, & never
  again: `brew update` keeps it current from then on, from GitHub. A merge or refresh at runtime restarts it
  (`EXTENSION_RESTART_UNITS`) & returns once it is done, so no reboot is needed: it makes its user & folders itself.
  stowah's brew items run after it as long as the `sysext.homebrew` item comes before them.
  A Homebrew that is there already, from before the sysext, is kept, & becomes `linuxbrew`'s, whoever had it, but
  for files with two names (hard links), which brew can still replace.
- The prefix belongs to `linuxbrew`, a system user from `sysusers.d`, with its directories from `tmpfiles.d`.
  Homebrew lets only one user write its prefix: it runs with `umask go-w`, & git refuses a repository another user
  owns. So stowah installs as `linuxbrew`, & everyone else uses what it installs.
- `/usr/bin/brew` comes ahead of the prefix on `PATH`: what only reads runs as the caller, but root's as `linuxbrew`, so that root never
  runs what `linuxbrew` can change. What changes the prefix runs as `linuxbrew` for everyone, through `run0` for anyone but root, so `brew install`
  works for every admin.
- Login shells find Homebrew's tools after the system's, from `/usr/lib/profile.d/homebrew.sh`, which the images'
  `/etc/profile.d/usr-lib-profile.sh` reads, as Fedora's `/etc/profile` reads no folder in `/usr`. Being last, none stands in for a
  system command. Root's login shell does too, which `run0 --via-shell` gives. A plain `run0 TOOL` does not.
- At boot, `stowah.service` runs after `homebrew-setup.service`.

```toml
# before the brew items, so the first sync has Homebrew
[sysext.homebrew]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/homebrew:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"

[brew.tools]
file = "/etc/Brewfile"
user = "linuxbrew"
```

## cockpit

[Cockpit](https://cockpit-project.org) for the server & the workstation, with three packages of
[cockpit-machined](https://github.com/defrostediceman/cockpit-machined): `cockpit-machined` (machines, containers, storage,
networkd & units), `cockpit-image` (the system image & its extensions) & `cockpit-nftables` (firewall).

- [Its mkosi.conf](../extensions/cockpit/mkosi.conf) has the version of cockpit-machined & the Fedora packages: Cockpit's own, then what those
  packages need. QEMU is for vmspawn, `swtpm-tools` gives a guest a virtual TPM (`swtpm` is in the images, as its SELinux
  module needs it) & `virtiofsd` a shared folder. `restic` makes backups, & `nfsv4-client-utils` mounts the share they go to:
  NFS 4 alone, without Kerberos. Nothing checks what the release's RPMs ask for, so if a new one needs
  another package, add it there.
- It holds Python, about 28 MB of it, which Cockpit & our pages are partly written in & the server image does not have.
- `cockpit.socket` is enabled from `/usr`, so Cockpit listens on 9090 from the first boot with it, or after
  `systemctl start cockpit.socket` once a refresh merged it. The firewall still drops 9090: a machine opens it in its confext.
- Cockpit's PAM service is in `/usr/lib/pam.d`, & refuses root from `/usr/share/cockpit-sysext/disallowed-users`, as
  Cockpit's own scriptlet would from `/etc`. `/etc/cockpit/disallowed-users` still refuses more. It is
  [a copy](../extensions/cockpit/mkosi.extra/usr/lib/pam.d/cockpit) of the package's with one line added, so if Fedora changes its own, change
  this one too.
- Cockpit has novatron's colours in dark mode, & light mode keeps its own. They are in
  [branding.css](../extensions/cockpit/mkosi.extra/usr/share/cockpit-sysext/branding/branding.css): change a colour there.
  [mkosi.finalize](../extensions/cockpit/mkosi.finalize) puts them in the place of Fedora's. Cockpit starts dark, whatever the
  browser prefers, until somebody picks light or auto in its menu. The browser remembers that.
- A machine can have a logo of its own: `/etc/cockpit/branding/logo.svg` in its confext, & `favicon.ico` for the browser's tab,
  then `systemctl restart cockpit`. Of the logo only the shape counts, 212 by 80 with the name in it: it gets its colour from
  `branding.css`. That file can be there too, & then takes the place of ours. If `/etc/cockpit/branding` is a link, from an older
  image, a confext can't add to it: update the image first.
- Cockpit runs confined: its SELinux module (`cockpit-ws-selinux`) is in the images, as a sysext cannot load
  policy, & each session moves into its user's SELinux context.
  `cockpit-selinux` is left out too: it needs setroubleshoot, with its configuration in `/etc`, which the images do not
  have. NetworkManager's page is left out: the server uses networkd, which the machined page manages.
- The Storage page is cockpit-machined's too: it shows the disks, what is on them & how full they are, & changes nothing.
  `fdisk`, `mkfs.ext4` & a mount unit set up a new disk. Fedora's page, `cockpit-storaged`, can do that itself: add it to the
  packages, & ours hides. The server's Overview page only warns of a failing disk if there is UDisks, which the sysext
  [`hardware`](#network-firmware-bench--hardware) has: without it, `journalctl -u smartd` & `novatron-audit` do. `mdadm`, for
  software RAID, is in `hardware` too.
- `cockpit-nftables` keeps its rules in a table of its own, `inet cockpit_nftables`, & novatron's firewall in
  `inet novatron`: neither flushes the ruleset or touches the other's table. A packet is dropped if either table drops it,
  so a rule on the Firewall page cannot let in what novatron's table drops, only keep out more. Ports are opened in
  `/etc/novatron/firewall.d`.
- `qemu-bridge-helper` isn't setuid, as only programs that `SETUID=` in a `mkosi.conf` names stay so.
- To reach Cockpit from the network, a machine's confext has `/etc/novatron/firewall.d/cockpit.nft`:

  ```nft
  add rule inet novatron machine tcp dport 9090 accept
  ```

### Change Cockpit itself

This sysext is our own version of Cockpit: Fedora's packages, with our changes in [extensions/cockpit](../extensions/cockpit).

| To | |
|---|---|
| hide a menu entry | `mkosi.extra/usr/share/cockpit/systemd/override.json` with `{"menu": {"logs": null}}` hides Logs. The names are in that page's `manifest.json` |
| add a page | a folder in `mkosi.extra/usr/share/cockpit` with a `manifest.json` & its files: [Cockpit's guide](https://cockpit-project.org/guide/latest/packages.html) |
| change a file | a patch in `patches/`, with what it is for in its first line |

To make a patch, get the file, copy it, change the copy & compare the two:

```sh
mkdir a && podman run --rm quay.io/fedora/fedora:45 bash -c 'dnf -qy download cockpit-ws && rpm2archive -n - < cockpit-ws-*.rpm' | tar -x -C a
cp -r a b && $EDITOR b/usr/share/cockpit/static/login.html
diff -ur --no-dereference a b > extensions/cockpit/patches/mine.patch
rm -r a b
```

The login page is in `cockpit-ws`, & most others are in `cockpit-system`. Files that end in `.gz` can't be patched. When a new Cockpit
changes those lines, or one beside them, the build stops & names the patch, & machines keep what they have: make the patch
again, or delete it if Cockpit has the fix now.

## small-base

`cockpit` & the others are built on novatron's server image, & leave out what that has. This sysext holds that rest, for a machine
on a smaller Fedora 45 base, beside `cockpit`. Not for novatron's own images: it would only hide the same files there.

| What | For |
|---|---|
| `liburing` | QEMU, which doesn't start without it |
| `swtpm` & its libraries | a guest's virtual TPM |
| `smartctl` | the health of a disk. `smartd`, which watches them, isn't in it: its settings are in `/etc` |
| `auditctl` | the kernel's audit rules. Without auditd, which isn't in it, the records go to the journal |
| `registry-login` & its units | [Podman's login](images.md) for a registry, if the machine has the credential `stowah.registry` |

- **Its versions fit `cockpit`'s,** as [its Containerfile](../extensions/small-base/Containerfile) copies the files out of the same server image
  that `cockpit` is built on, in the same run. No file can be in both.
- **The base must still have** what belongs to its systemd or can't be in a sysext: the package `systemd-container`, & the SELinux rules of
  `cockpit-ws-selinux` & `swtpm-selinux`.
- **After a merge at runtime,** `systemctl start registry-login` does what the next start would. At a start it runs by itself if the sysexts
  merge in the initramfs, as on a sealed image. On another base, they merge too late for that.
- **If the base gets one of these packages itself,** this sysext hides it. So take the entry out of the machine's stowah configuration
  once the base has them all.
- `just test-small-base` merges it with `cockpit` on Fedora's own bootc image, & fails if a library is missing there. CI runs it on
  both architectures. Add a missing one's package to the Containerfile. Another base may lack more. On the machine, this prints
  what its programs miss:

  ```sh
  for f in /usr/bin/* /usr/libexec/*; do ldd "$f" 2> /dev/null | grep 'not found' | sed "s|^|$f:|"; done
  ```

## network, firmware, bench & hardware

Fedora packages, listed in the `mkosi.conf` of each.

- Their units are not enabled: a machine enables what it uses in its confext, with its configuration.
  irqbalance & `fwupd-refresh.timer` are the exceptions: they need none, & start at boot. A machine that doesn't want one masks it
  in its confext: mask `fwupd-refresh.timer` without internet, as its service then fails about every hour. After a runtime merge,
  without a restart: `run0 sh -c 'systemctl try-reload-or-restart dbus-broker polkit && systemctl start irqbalance fwupd-refresh.timer'`.
- dnsmasq makes its user & lease folder as it starts, so it runs after a merge at runtime too. hostapd's sysconfig file is
  optional, so `/etc/hostapd/hostapd.conf` from a confext is enough.
- bench's udev rules give a seat's user the devices; a machine driving them over SSH or from a service adds a group in its
  confext. A mux plugged in before a runtime merge needs replugging, or `udevadm trigger`.
- bench runs arm64 programs through QEMU on x86-64, so `podman run --arch arm64` works there.
- Firmware in a sysext reaches the kernel once it merges, which is in the initramfs on a sealed image, so a driver that
  loads before then finds none.
- hardware has `mdadm`, as UDisks needs it, but assembles no RAID by itself. A machine with one does it in a unit of its confext, with
  `mdadm --assemble --scan`.

### Firmware updates

The sysext `hardware` has [fwupd](https://fwupd.org), for the firmware of a physical server: its board, its disks & the list of
programs that Secure Boot refuses. The updates come from the [LVFS](https://fwupd.org/lvfs/devices/), where makers publish them, but not
all do. A virtual machine doesn't need it, & the workstation image has it already.

```sh
run0 fwupdmgr get-devices   # what it found, & the version of each
run0 fwupdmgr get-updates   # what is newer
run0 fwupdmgr update        # installs it. It asks first
```

- **Nothing installs by itself.** `fwupd-refresh.timer` only fetches the list of updates. A person types the last command. Over SSH it needs
  `run0`. At the machine's own screen & keyboard, `fwupdmgr` installs signed firmware for any logged-in user, without a password.
- **It restarts the machine.** Most updates are applied as it starts, & `update` offers to restart it at once. Firmware of the board
  can take some minutes: don't turn it off meanwhile. The next `fwupdmgr` then asks if it may send a report to LVFS: Enter means yes,
  so type `n` if you don't want that.
- **With Secure Boot** the firmware starts shim, & shim starts fwupd's own program, which Fedora signed. fwupd puts both on the boot
  partition, in `EFI/systemd`, & takes shim from the image. If the firmware refuses the update, the machine starts as before.
- **Secrets sealed to PCR 7**, such as the [registry login](images.md), don't unlock after an update of the list of refused programs,
  called *UEFI dbx*, as it is a part of Secure Boot. Keep a copy before, that only root can read, & after the restart
  [seal it again](signing.md), which deletes the copy here:

  ```sh
  run0 sh -c 'umask 077; systemd-creds decrypt /etc/credstore.encrypted/stowah.registry /root/copy'
  run0 sh -c 'systemd-creds encrypt --with-key=tpm2-with-public-key --tpm2-pcrs=7 --name=stowah.registry /root/copy /etc/credstore.encrypted/stowah.registry && rm /root/copy'
  ```

- **Its settings** & the keys it trusts are in `/usr/share/hardware-sysext`, as a sysext can't have `/etc`, so `fwupdmgr` can't
  change them. For its own, a machine's confext has a copy of that folder's content in `/etc`, &
  `/etc/systemd/system/fwupd.service.d/20-own.conf` with `[Service]` & `Environment=FWUPD_SYSCONFDIR=/etc`.
- **On the workstation** it does no harm: the files are the same, but `/etc/fwupd` is no longer read.

## wireshark

[Wireshark](https://www.wireshark.org) from Fedora, with `tshark` and its other tools, for the [workstation](images.md#workstation) and for Aurora, beside
[`desktop`](#desktop). Its Flatpak can't capture.

- **Who may capture:** the members of the group `wireshark`, and root. Everyone else can open saved files. The group comes with the sysext, empty.
  A machine puts its user there in its confext, in `/etc/sysusers.d/20-wireshark.conf`, with `m USER wireshark`. By hand it is
  `run0 usermod -aG wireshark USER`. Both count from the next login on. Any program that such a user runs can then read the machine's traffic.
- **How:** only `dumpcap` captures. A sysext has neither its group nor its capabilities, so `wireshark-dumpcap.service` copies it to
  `/var/lib/wireshark`, with both, at each start and each merge. `/usr/bin/dumpcap` is a link to that.
- **Libraries:** the packages ask for much that Wireshark doesn't use, such as video formats, and Aurora has some of that itself.
  [mkosi.finalize](../extensions/wireshark/mkosi.finalize) names what stays. Of that only `libsnappy`, which Wireshark can't start without, is in
  Aurora too: the same one, as both are Fedora 45's. Left out are X11, so no `ssh -X`, and iLBC, a codec for calls.
- **To open captures with a double-click,** choose Wireshark once in Files, or name it in the confext's `/etc/xdg/mimeapps.list`. The list of
  programs for each type of file is the OS's, and one here would hide it.
- **USB traffic** needs the group `usbmon` and `run0 modprobe usbmon`. It includes what is typed on a USB keyboard.

## keyd

[keyd](https://github.com/rvaiya/keyd) gives keys other functions: one for a tap and another when held, for instance. Fedora doesn't have it, so
[its Containerfile](../extensions/keyd/Containerfile) compiles a release, whose commit is pinned there.

- **By itself it does nothing.** A machine brings its settings in its confext, as `/etc/keyd/NAME.conf`, and a link that starts it:
  `/etc/systemd/system/multi-user.target.wants/keyd.service` to `/usr/lib/systemd/system/keyd.service`. It counts from the next start on.
- **If the keyboard goes wrong,** press Backspace, Escape and Enter together. That ends keyd, and nothing starts it again until the next start.
- **It runs as root,** and so does every `command()` in its settings. There is no group `keyd` here, as its members could become root through it.
  keyd says so in its log, which does no harm: root alone can use `keyd listen` and `keyd bind`.
- **It reads each keyboard, and types on one of its own.** libinput takes that one for an external keyboard. So that a laptop's touchpad still goes off while
  typing, the confext needs `/etc/libinput/local-overrides.quirks`: [keyd's README](https://github.com/rvaiya/keyd#faqs) has its lines.
- **A newer version:** change `KEYD_VERSION` and `KEYD_COMMIT` in the Containerfile. `git ls-remote https://github.com/rvaiya/keyd 'v*'` shows both.

## sudo

The images have no `sudo`: `run0` does its work, with no setuid program. This is for a machine with many scripts that call
`sudo`. It is [sudo-rs](https://github.com/trifectatechfoundation/sudo-rs), from Fedora.

- **The machine says who may use it,** in `/etc/sudoers`, which its confext brings. Without that file `sudo` refuses everyone. This lets
  `wheel` become root without a password:

  ```
  root ALL=(ALL:ALL) ALL
  %wheel ALL=(ALL:ALL) NOPASSWD: ALL
  ```

  `visudo -c -f /etc/sudoers` checks the file. Without `-f` it insists on the mode 0440, which files in a confext don't have.
  `sudo` takes them as they are.
- **It does less than the older sudo:** sudo-rs's page [lists what differs](https://github.com/trifectatechfoundation/sudo-rs#differences-from-original-sudo).
  The man pages here are the older one's. `sudo -E` only warns, and leaves the environment out. Name what a command needs:
  `sudo --preserve-env=NAME COMMAND`, or `sudo NAME=value COMMAND`.
- **Its setuid program** is `/usr/bin/sudo-rs`, the only one that a sysext here holds: `SETUID` in [its mkosi.conf](../extensions/sudo/mkosi.conf)
  names it. `sudo` and `visudo` are links. Fedora's package brings the older sudo along, whose programs aren't setuid, and `su-rs`,
  which isn't either.
- **To turn it off,** delete `[sysext.sudo]` from the machine's stowah configuration. Once that has reached the machine, delete
  `/var/lib/extensions/sudo.raw` there and reboot. Any sooner, and stowah brings it back. `run0` works with or without it.

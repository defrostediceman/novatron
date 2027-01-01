# Your own image on novatron

To add programs to all your machines, or to change what is in `/usr`, build an image on a published one. One Containerfile & one
`podman build` do it, with no clone of this repository. For one program on one machine, a [sysext](sysexts.md#add-one) is less work.

The published image has a UKI: the kernel, initramfs & command line in one file, with a digest of every other file. It starts that
image only. So the Containerfile deletes it, changes what you want & makes a new one:

```dockerfile
FROM ghcr.io/defrostediceman/novatron/fedora/server:45 AS image
RUN rm -rf /boot/EFI

# Your part. The last line stays: systemd does its work after an update only if /usr is newer than before
RUN dnf -y install htop && dnf clean all && rm -rf /var/cache/* /var/lib/dnf /var/log/*
RUN touch /usr

# The tools that make the UKI. They don't get into your image
FROM image AS tools
RUN dnf -y install --setopt=install_weak_deps=False sbsigntools systemd-boot-unsigned systemd-ukify

FROM tools AS uki
RUN --network=none --mount=type=bind,from=image,target=/target,ro --mount=type=secret,id=key --mount=type=secret,id=cert <<'RUN'
set -euo pipefail
mkdir /out
sign=()
[ ! -e /run/secrets/key ] || sign=(--signtool sbsign --secureboot-private-key /run/secrets/key --secureboot-certificate /run/secrets/cert)
bootc container ukify --rootfs /target --allow-missing-verity -- "${sign[@]}" --output "/out/$(ls /target/usr/lib/modules).efi"
RUN

FROM image
COPY --from=uki /out /boot/EFI/Linux
```

Put it in an empty folder as `Containerfile`. Then, with podman 5 or later:

```sh
podman build --pull=newer -t REGISTRY/my-server:45 .   # not signed: for Secure Boot off. With it on, see below
podman push REGISTRY/my-server:45
run0 bootc switch --apply REGISTRY/my-server:45         # on the machine. It reboots
```

The machine now takes its updates from you, not from here: build & push again to pass on novatron's. `run0 bootc rollback --apply`
goes back. novatron's [signature policy](signing.md#signatures) doesn't cover your registry, so nothing checks who made that image
until you add a rule for it.

## With Secure Boot

Only you can sign your UKI, as novatron's key is not published. So you need a key of your own, & each machine has to approve its certificate once:

1. Make the key & keep it safe. Whoever has it can make something your machines start. Never put it into git or the image.

   ```sh
   openssl req -new -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=my images" -addext extendedKeyUsage=codeSigning -keyout my.key -out my.crt
   openssl x509 -in my.crt -outform DER -out my.der
   ```

2. Before the switch, run `run0 mokutil --import my.der` on each machine, reboot & approve it on its screen, as [when it was
   installed](install.md). Keep novatron's approved too: systemd-boot, the UKI add-ons & the NVIDIA driver in your image are still
   signed with that one.
3. Build it signed. The secrets get into no layer. After a change of the key, add `--no-cache`, as podman doesn't notice that:

   ```sh
   podman build --pull=newer --secret id=key,src=my.key --secret id=cert,src=my.crt -t REGISTRY/my-server:45 .
   ```

**Secrets sealed to the TPM** with [novatron's PCR key](signing.md#sealed-images), such as the registry login, don't open under your UKI,
which that key didn't sign. Have the login at hand, & seal it again after the switch, with `--with-key=tpm2`.

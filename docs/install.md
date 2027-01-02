# Install a machine

You need a live Linux USB that has podman, such as [Fedora Workstation's](https://fedoraproject.org/workstation/download), a network,
and memory for the image: about 1 GB for the server, 2.6 GB for the workstation.

1. On your own computer, beside your clone of this repository, make a folder with what the machine needs: the hash of your password,
   your public SSH key, the certificate that novatron's boot files are signed for, and the key that its images are signed with. Copy it to
   the live system.

   ```sh
   mkdir NAME && cd NAME
   openssl passwd -6 > hash
   cp ~/.ssh/id_ed25519.pub keys
   openssl x509 -in ../novatron/nvidia/mok.crt -outform DER -out mok.der
   cp ../novatron/cosign.pub ../novatron/fedora/system-files/usr/share/containers/registries.d/novatron.yaml .
   ```

   If `openssl passwd` says `Verify failure`, the two passwords differed and `hash` is empty: run it again.

2. Turn Secure Boot off in the machine's firmware and start the live system. In that folder, become root with `sudo -s`, which stays
   in the folder. Fetch the image first, so that podman checks who signed it before anything in it runs as root:

   ```sh
   install -D -m 0644 novatron.yaml /etc/containers/registries.d/novatron.yaml
   cat > policy.json << EOF
   {"default": [{"type": "reject"}], "transports": {"docker": {"ghcr.io/defrostediceman/novatron": [
     {"type": "sigstoreSigned", "keyPath": "$PWD/cosign.pub", "signedIdentity": {"type": "matchRepository"}}]}}}
   EOF
   podman pull --signature-policy policy.json ghcr.io/defrostediceman/novatron/fedora/server:45
   ```

   If it says `Source image rejected`, stop there: novatron didn't sign that image. Else run this. **It erases the disk:**

   ```sh
   podman run --rm --pull=never --privileged --pid=host --security-opt label=type:unconfined_t -v /dev:/dev \
       -v /var/lib/containers:/var/lib/containers -v "$PWD:/work" -w /work \
       ghcr.io/defrostediceman/novatron/fedora/server:45 \
       novatron-provision install /dev/DISK --hostname NAME --user YOU:1000:wheel \
       --password-hash-file hash --ssh-key-file keys --file /etc/novatron/mok.der=mok.der -- --wipe
   ```

   For a desktop it is `workstation:45`, in both. If the machine has a confext, add `--confext NAME.raw --confext-key FILE`
   ([what these are](#what-novatron-provision-does)), and see
   [which certificate it needs](#a-confext-with-a-certificate-of-its-own), or the first boot goes without it.

3. Reboot, and log in over SSH.
4. For Secure Boot, run `run0 mokutil --import /etc/novatron/mok.der` and choose a one-time password. Reboot. On the machine's own
   screen, press a key within 10 seconds, choose *Enroll MOK*, *Continue*, *Yes*, and type that password. Then turn Secure Boot on in
   the firmware.
5. `run0 novatron-audit` says what is still wrong.

## To a file instead

For a virtual machine, or to copy to a disk with `dd`. Make the file first, so that it is yours and not root's:
`truncate -s 32G NAME.raw`. Then, in step 2, `novatron-provision disk NAME.raw` takes the place of `install /dev/DISK`, and
`-- --wipe` goes. When it starts, the machine grows its root partition to the end of the disk it is on.

## The options in a file

`novatron-provision` on its own lists the options. `--machine FILE` reads them from a file: the same options, one to a line, without
their `--`. A line that starts with `#` is a comment. Values have no quotes. `--machine` goes before the other options: those win, or
add to the ones that may be repeated. For example, `novatron-provision install /dev/DISK --machine FILE`, with this file:

```
# paths are from the folder you run it in
hostname NAME
# only for a disk image
size 32G
confext NAME.raw
confext-key confext.pub
var-tree var

user you:1000:wheel
password-hash-file hash
ssh-key-file keys

# PATH=SOURCE:MODE
file /etc/credstore/foo=foo:0600

# these two are not for a disk image
seal stowah.registry=registry
bootc-arg --wipe
```

## What novatron-provision does

- It reads any path you give it, the host's too, as the container is privileged. It refuses paths with `..` or in `/proc`, as those
  are more likely mistakes.
- The machine's details go into the install's `/etc` as the drop-ins systemd reads at boot, labelled as the image's
  policy labels them: `/etc/hostname`; `sysusers.d` & `credstore/passwd.hashed-password.<user>` for
  `systemd-sysusers`; `tmpfiles.d` for the home (from `/etc/skel`), `authorized_keys` & the files, which are made at
  any boot if they are not there. So [deleting one](#take-a-key-or-a-user-away) doesn't last.
- The password goes in only as a hash. An empty hash file is refused, & so is an SSH key file with no key.
- A secret goes in with `--seal`, or with `--file` & a mode such as `0600`: then only root can read it on the machine. Never put one in a
  confext, which every user of the machine can read.
- `--confext NAME.raw` puts a signed confext in place, ready to merge at the first boot. It goes where stowah keeps the versions it
  fetches, `/var/lib/stowah/confext/NAME/first`, with a link to it in `/var/lib/confexts`, so that stowah updates it from then on. NAME
  must be the item's in stowah's config: `NAME.raw` for `[confext.NAME]`.
- `--confext-key FILE` is the public key that this item names as its `key`. Without it stowah updates the confext all the same, but
  `stowah rollback confext.NAME` can't come back to this first version.
- `--var-tree DIR` copies a folder into `/var`, labelled, such as what stowah fetched on a machine's previous install. With `--confext`
  too, that confext is the one that merges.
- With a confext, the install gets its machine ID (`/etc/machine-id`) here, so it has the same one in a boot without the confext.
  Without a confext, systemd makes one at the first boot.
- `--seal NAME=FILE` seals a secret with the machine's TPM into `/etc/credstore.encrypted`, such as stowah's
  `stowah.registry` login. A disk image is made without that TPM, so seal it on the machine after the first boot instead.
  It is sealed without PCRs, which differ between the live system & the install: seal it again on
  the machine, to bind it to [its Secure Boot state & novatron's images](signing.md#sealed-images).

## Take a key or a user away

What `novatron-provision` wrote into `/etc` stays there, & systemd reads it at every boot. So on the machine:

- **An SSH key:** take its line out of `~/.ssh/authorized_keys`, & leave the file, even if it is then empty. If you delete the file, the
  next boot makes it again, with the key.
- **A user:** first delete what would make it again, then the user. With its name for USER, in a root shell (`run0`), signed in as somebody
  else:

  ```sh
  grep USER /etc/tmpfiles.d/50-novatron-provision.conf   # its home & SSH keys: take these lines out
  rm -f /etc/sysusers.d/50-novatron-provision.conf /etc/polkit-1/rules.d/49-novatron-provision.rules
  rm -f /etc/credstore/passwd.hashed-password.USER
  userdel -r USER
  ```

  That first file holds what `--file` gave too, so don't delete all of it. A confext that brings the
  same user has to drop it too.

## A confext with a certificate of its own

A confext signed with novatron's own key loads at once. For one signed with another key, the machine has to approve that certificate
in step 4 too, and it loads only while Secure Boot is on: with it off, the kernel takes no approved certificate. So on a new machine:

- Keep `--user` and `--ssh-key-file`, or nobody can log in before that.
- Make `confext.der` from its certificate as in step 1, and add `--file /etc/novatron/confext.der=confext.der` in step 2.
- In step 4, `run0 mokutil --import /etc/novatron/mok.der /etc/novatron/confext.der`.

A machine that is installed again still has both approved. Turn Secure Boot on before you start the new system, and the first boot has
the confext.

## A confext with the users in it

A machine's confext can hold its users too, in place of `--user`, where the first boot
[trusts its certificate](#a-confext-with-a-certificate-of-its-own). `novatron-provision` must also have put the confext there: it is
merged before the root file system's own systemd starts, and only if the folder `/var/lib/extensions.mutable/etc` is there, which
`--confext` makes.

- Their passwords come from credentials named `passwd.hashed-password.USER`. Fedora's unit imports root's alone, so the confext needs
  a drop-in for `systemd-sysusers.service` with `ImportCredential=passwd.hashed-password.*`.
- Such a hash must not end in a newline: `systemd-sysusers` then refuses the user and exits 1, and says why only at debug level.
- Users from sysusers get no subordinate IDs, so the image has `/etc/subuid` and `/etc/subgid` for the UIDs 1000-1099, for rootless
  Podman.

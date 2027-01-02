set shell := ["bash", "-euo", "pipefail", "-c"]

registry := env("REGISTRY", "ghcr.io/defrostediceman")
image := registry + "/novatron/fedora/server"
version := "45"
export TEST_IMAGE := env("TEST_IMAGE", "localhost/fedora-bootc:" + version)
workstation := registry + "/novatron/fedora/workstation"
export WORKSTATION_IMAGE := env("WORKSTATION_IMAGE", "localhost/fedora-bootc-workstation:" + version)
# Only the sealed images are published, as VERSION: this is their local tag, beside the unsealed build they come from
sealed_tag := version + "-sealed"
sysexts := registry + "/novatron/fedora/sysext"
# `just strict=1 seal-uki NAME` seals an image that starts only if fs-verity guards its files. Not for what is published: a
# machine that has started such an image takes no other kind from then on
strict := ""

# root's podman keeps its state out of this user's XDG_RUNTIME_DIR, which sudo keeps on GitHub's runners, so this
# user's podman can still run its containers after it
podman := if `id -u` == "0" { "podman" } else { "sudo env -u XDG_RUNTIME_DIR podman" }

# Run a command in the image of lint/Containerfile, with this folder mounted & no network
tools := 'podman run --rm --network=none --security-opt label=disable -v "$PWD:/src" -w /src localhost/novatron-lint'
sysext_scripts := "extensions/release.build extensions/*/test nvidia/extensions/*/test"

[private]
default:
    @just --list --unsorted

# Most of what a pull request must pass: builds both images & boots them in VMs. Allow an hour. Only CI adds the nvidia sysext & a confext
[group('for you')]
check: lint test-publish build (chunk "fedora") build-workstation (chunk "workstation") workstation-check test test-workstation (_sealed "fedora") (_sealed "workstation")

_sealed name: (seal-uki name) (test-uki name "output/uki/mok.der")

# Find mistakes in every script, the shell in every recipe, the tests, the workflows & the links between pages: takes seconds
[group('for you')]
lint: _tools _lint-keys
    @{{ tools }} bash -c 'shellcheck -x -s bash $(shfmt -f .) {{ sysext_scripts }}'
    @{{ tools }} bash -c 'shfmt -d . {{ sysext_scripts }} && just --fmt --check' || { echo "To fix the format: just fmt" >&2; exit 1; }
    @{{ tools }} just _recipes
    @{{ tools }} actionlint .github/workflows/*
    @{{ tools }} lychee -q --offline --include-fragments README.md docs
    @echo "lint: ok"

# Put every script & this file in the one format. What `lint` says of the shell inside a recipe is to change by hand
[group('for you')]
fmt: _tools
    @{{ tools }} bash -c 'shfmt -w . {{ sysext_scripts }} && just --fmt'

# Run `just lint` before every commit, from now on
[group('for you')]
hooks:
    git config core.hooksPath .githooks

# From what is here, in a second, as a registry is asked about each image otherwise, & may refuse. Else with what is missing
_tools:
    @podman build -q --pull=never -t localhost/novatron-lint lint > /dev/null 2>&1 || podman build -q -t localhost/novatron-lint lint > /dev/null

# The copies of a public key are the same, & every sysext has a test
_lint-keys:
    #!/usr/bin/env bash
    set -euo pipefail
    for copy in keys/registry.pub fedora/system-files/usr/share/pki/sigstore/novatron.pub; do
        cmp cosign.pub "$copy" || {
            echo "$copy must be a copy of cosign.pub" >&2; exit 1
        }
    done
    for f in {,nvidia/}extensions/*/mkosi.conf; do
        [[ -s ${f%/*}/test ]] || {
            echo "there is no ${f%/*}/test" >&2; exit 1
        }
    done

# The shell inside every recipe, as `shfmt -f` doesn't find it, & each list of checks for a VM, as the script it becomes on the
# machine. A {{ }} becomes a word, & two after a ", else shellcheck takes a variable set to it for safe without quotes
[private]
_recipes:
    #!/usr/bin/env bash
    # shellcheck disable=SC2013,SC2016
    set -euo pipefail
    dir=$(mktemp -d)
    just --dump --dump-format json > "$dir/.json"
    cp .editorconfig "$dir"
    mkdir "$dir/checks"
    cd "$dir"
    names=$(jq -er '.recipes[] | select(.body != []).name' .json)
    for name in $names; do
        # A line is a list of text & of lists, which are what just puts in. Before a command, @ & - are just's too
        # shellcheck disable=SC2094 # .json isn't one of the names
        jq -er --arg name "$name" '.recipes[$name] | (if .shebang then "" else "^[@-]+" end) as $sigil
            | .body[] | map(strings // "just_value") | join("") | gsub("\"just_value"; "\"just value") | sub($sigil; "")' .json > "$name"
    done
    for name in $names; do
        for list in $(sed -n "s/^ *read -r -d '' \(.*\) << 'EOF' || true$/\1/p" "$name"); do
            {
                cat _on-machine
                sed "1,/^ *read -r -d '' $list /d; /^EOF$/,\$d" "$name"
                echo 'exit "$fail"'
            } > "checks/$name.$list"
        done
    done
    # shellcheck disable=SC2086 # no name has a space
    shellcheck -x -s bash $names
    shellcheck -s bash -e SC2016,SC2024,SC2154,SC2329 checks/*
    # shellcheck disable=SC2046 # the other recipes have a whole command on a line
    shfmt -d $(jq -er '.recipes[] | select(.shebang).name' .json)

# Build the server image, for this computer's architecture. ARGS go to podman
[group('for you')]
build *args:
    {{ podman }} build --pull=newer --cap-add=all --device /dev/fuse --security-opt label=disable {{ args }} \
        -t {{ TEST_IMAGE }} -f fedora/Containerfile fedora

# Build the workstation image on the server image built here. ARGS go to podman
[group('for you')]
build-workstation *args:
    {{ podman }} build --security-opt label=disable --build-arg BASE={{ TEST_IMAGE }} {{ args }} \
        -t {{ WORKSTATION_IMAGE }} -f fedora-workstation/Containerfile fedora-workstation

# Split the built image NAME, fedora or workstation, into layers by package, so an update downloads only those that changed
[group('for you')]
chunk name:
    #!/usr/bin/env bash
    # The image's Containerfile has to set SOURCE_DATE_EPOCH=0, & make a font cache as the workstation's does
    set -euo pipefail
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    IMAGE=${uki% *} {{ just_executable() }} --justfile {{ justfile() }} _bootc chunk

# Run chunk or seal, of just/bootc.just in defrostediceman/actions, with root's podman. Their inputs are variables, so a key is on
# no command line
_bootc recipe:
    #!/usr/bin/env bash
    set -euo pipefail
    from=$({{ just_executable() }} --justfile {{ justfile() }} _actions chunk)
    root=()
    # sudo never passes TMPDIR on
    # shellcheck disable=SC2054 # the names are one argument
    (($(id -u) == 0)) || root=(sudo --preserve-env=IMAGE,OUT,ALLOW_MISSING_VERITY,SECUREBOOT_KEY,SECUREBOOT_CERT,PCR_KEY,PCR_PUBLIC_KEY,PODMAN_ARGS
        env -u XDG_RUNTIME_DIR TMPDIR="${TMPDIR:-/var/tmp}")
    "${root[@]}" {{ just_executable() }} --justfile "$from/just/shared.just" --working-directory . {{ recipe }}

# The folder of defrostediceman/actions at the commit whose NAME, chunk or mkosi, CI uses. Or the clone that ACTIONS names, to try
# a change to it
_actions name:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ -z ${ACTIONS:-} ]] || {
        echo "$ACTIONS"; exit
    }
    ref=$(grep -ohP 'defrostediceman/actions/{{ name }}@\K\w+' .github/workflows/*.yaml | sort -u)
    [[ $ref =~ ^[0-9a-f]{40}$ ]] || {
        echo "the workflows must name one commit of defrostediceman/actions/{{ name }}, with all 40 digits, not: $ref" >&2; exit 1
    }
    to={{ quote(cache_directory()) }}/defrostediceman-actions/$ref
    # The archive, as raw.githubusercontent.com often answers 503 to GitHub's own runners
    [[ -d $to ]] || {
        mkdir -p "${to%/*}" && new=$(mktemp -d "$to.XXXXXX")
        curl -fsSL --retry 8 "https://github.com/defrostediceman/actions/archive/$ref.tar.gz" | tar -xzC "$new" --strip-components=1
        mv -T "$new" "$to"
    }
    echo "$to"

# The built image NAME, fedora or workstation, then the repository it is published to, sealed with a UKI
[private]
_uki name:
    #!/usr/bin/env bash
    # shellcheck disable=SC2194 # just puts the name in
    case {{ name }} in
        fedora) echo "{{ TEST_IMAGE }} {{ image }}" ;;
        workstation) echo "{{ WORKSTATION_IMAGE }} {{ workstation }}" ;;
        *)
            echo "no sealed UKI image for {{ name }}: fedora or workstation" >&2; exit 1
            ;;
    esac

# Seal the built image NAME, fedora or workstation, for Secure Boot. The key's certificate goes to OUT/mok.der
[group('for you')]
seal-uki name out="output/uki":
    #!/usr/bin/env bash
    # shellcheck disable=SC2016,SC2157
    # What it adds: shim, systemd-boot, the UKI add-ons of fedora/uki-addons.conf & a UKI. It signs them with MOK_PRIVATE_KEY
    # (base64), the key of nvidia/mok.crt, or else with a test key made for this build.
    # The UKI's PCR 11 is signed with PCR_PRIVATE_KEY (base64 PEM), so secrets sealed to it unlock under any UKI that key
    # signed. A test build signs it with a test key. A build with the MOK but without PCR_PRIVATE_KEY doesn't sign it at all,
    # as a key that changed at every build would lock secrets out at every update.
    set -euo pipefail
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    read -r built _ <<< "$uki"
    sealed=${built%:*}:{{ sealed_tag }} signed=${built%:*}-signed-boot:{{ version }}
    if [[ -n "{{ strict }}" ]]; then
        # an older bootc skips the check once fs-verity is taken off the image's own files, & it's the initramfs that checks
        {{ podman }} run --rm "$built" bash -euo pipefail -c 'v=$(rpm -q --qf "%{version}" bootc) f=/usr/lib/bootc/initramfs-setup
            [[ $(printf "%s\n" 1.17.5 "$v" | sort -V | head -n 1) == 1.17.5 ]] || { echo "strict needs bootc 1.17.5 or later: this image has $v" >&2; exit 1; }
            lsinitrd -f "$f" /usr/lib/modules/*/initramfs.img | cmp - "$f" || { echo "strict needs bootc $v in the initramfs too" >&2; exit 1; }'
    fi
    out=$(realpath -m "{{ out }}") keys=$(mktemp -d)
    # sudo only for what a stopped podman leaves, so that the keys go even where sudo asks for a password
    trap 'rm -rf -- "$keys" 2> /dev/null || sudo rm -rf -- "$keys"' EXIT
    mkdir -p "$out" "$keys/shim"
    if [[ -n ${MOK_PRIVATE_KEY:-} ]]; then
        (umask 077 && base64 -d <<< "$MOK_PRIVATE_KEY" > "$keys/key")
        cp nvidia/mok.crt "$keys/cert.pem"
    else
        echo "signing the UKI with a test key made for this build"
        (umask 077 && openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test UKI signing" \
            -addext extendedKeyUsage=codeSigning -keyout "$keys/key" -out "$keys/cert.pem" 2> /dev/null)
    fi
    openssl x509 -in "$keys/cert.pem" -outform DER -out "$out/mok.der"
    pcr=() pcr_key='' pcr_public=''
    if [[ -n ${PCR_PRIVATE_KEY:-} ]]; then
        (umask 077 && base64 -d <<< "$PCR_PRIVATE_KEY" > "$keys/pcr.key")
    elif [[ -z ${MOK_PRIVATE_KEY:-} ]]; then
        echo "signing the UKI's PCR 11 with a test key made for this build"
        (umask 077 && openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$keys/pcr.key" 2> /dev/null)
    else
        echo "::warning::the UKI's PCR 11 is not signed: the PCR_PRIVATE_KEY secret is not set"
    fi
    if [[ -e $keys/pcr.key ]]; then
        openssl pkey -in "$keys/pcr.key" -pubout -out "$keys/pcr.pem"
        cp "$keys/pcr.pem" "$out/pcr.pem"
        pcr=(COPY pcr.pem /usr/lib/systemd/tpm2-pcr-public-key.pem) pcr_key=$(< "$keys/pcr.key") pcr_public=$keys/pcr.pem
    fi
    mkdir -p "$keys/addons"
    cp fedora/uki-addons.conf "$keys/addons.conf"

    # shim starts systemd-boot by the MOK, as it does the UKI, & shim-update puts shim in front of it at install. They &
    # the add-ons go in /usr before the UKI is made, as it holds the digest of /usr
    {{ podman }} run --rm --security-opt label=disable -v "$keys:/keys" "$built" bash -euo pipefail -c '
        dnf -yq install --setopt=install_weak_deps=False sbsigntools systemd-ukify > /dev/null
        case $(uname -m) in x86_64) arch=x64 ;; aarch64) arch=aa64 ;; esac
        sbsign --key /keys/key --cert /keys/cert.pem --output "/keys/shim/systemd-boot$arch.efi" \
            "/usr/lib/systemd/boot/efi/systemd-boot$arch.efi"
        sbverify --cert /keys/cert.pem "/keys/shim/systemd-boot$arch.efi"
        # the add-ons come out the same at every build, so an update does not download them again: sbsign would put the time in
        export SOURCE_DATE_EPOCH=0
        while read -r name args; do
            [[ -z $name || $name == \#* ]] && continue
            ukify build --cmdline "$args" --signtool systemd-sbsign --secureboot-private-key /keys/key \
                --secureboot-certificate /keys/cert.pem --output "/keys/addons/$name.addon.efi" > /dev/null
            sbverify --cert /keys/cert.pem "/keys/addons/$name.addon.efi" > /dev/null
            echo "the add-on $name: $args"
        done < /keys/addons.conf
        # the workstation has its microcode in the UKI
        [[ $1 == fedora && $arch == x64 ]] || exit 0
        dnf -yq install --setopt=install_weak_deps=False amd-ucode-firmware cpio microcode_ctl > /dev/null
        early=$(mktemp -d)
        mkdir -p "$early/kernel/x86/microcode"
        cat /usr/lib/firmware/amd-ucode/microcode_amd*.bin > "$early/kernel/x86/microcode/AuthenticAMD.bin"
        cat /usr/lib/firmware/intel-ucode/??-??-?? > "$early/kernel/x86/microcode/GenuineIntel.bin"
        find "$early/kernel" -exec touch -d @0 {} +
        (cd "$early" && find kernel | LC_ALL=C sort | cpio -o -H newc --quiet --reproducible -R 0:0) > /tmp/ucode.cpio
        ukify build --microcode /tmp/ucode.cpio --signtool systemd-sbsign --secureboot-private-key /keys/key \
            --secureboot-certificate /keys/cert.pem --output /keys/addons/microcode.addon.efi > /dev/null
        sbverify --cert /keys/cert.pem /keys/addons/microcode.addon.efi > /dev/null
        echo "the add-on microcode: Intel & AMD CPU microcode"' - "{{ name }}"
    printf '%s\n' "FROM $built" "COPY shim/ /usr/lib/shim/" "COPY addons/ /usr/lib/novatron/uki-addons/" "${pcr[*]}" \
        > "$keys/Containerfile"
    {{ podman }} build --source-date-epoch 0 --rewrite-timestamp --security-opt label=disable -t "$signed" -f "$keys/Containerfile" "$keys"
    # systemd does its work after an update, such as ldconfig, only if /usr is newer than before
    printf '%s\n' "FROM $signed" "RUN touch /usr" | {{ podman }} build --no-cache --security-opt label=disable -t "$signed" -

    # the UKI, with the digest of the image & the arguments of its kargs.d on the command line. seal checks what it made.
    IMAGE=$signed OUT=$sealed ALLOW_MISSING_VERITY={{ if strict == "" { "1" } else { "''" } }} \
        SECUREBOOT_KEY=$(< "$keys/key") SECUREBOOT_CERT=$keys/cert.pem PCR_KEY=$pcr_key PCR_PUBLIC_KEY=$pcr_public \
        {{ just_executable() }} --justfile {{ justfile() }} _bootc seal

# Boot the sealed image NAME in a VM with Secure Boot & check it. CERT is the mok.der seal-uki made
[group('for you')]
test-uki name cert confext="" confext_cert="":
    #!/usr/bin/env bash
    # shellcheck disable=SC2016,SC2050,SC2157
    # CERT is enrolled as a MOK, as an owner would. novatron-provision installs the image, with CONFEXT if there is one, to follow
    # its published tag. The checks run over SSH.
    set -euo pipefail
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    read -r built repo <<< "$uki"
    port=${PORT:-2222} work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    # shellcheck source=_vm
    source <({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _vm)
    vm='' tpm=''
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        [[ -z $tpm ]] || {{ podman }} rm -f "$tpm" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT
    cp "{{ cert }}" "$work/mok.der"
    confext=
    if [[ -n "{{ confext }}" ]]; then
        confext=$(basename "{{ confext }}")
        cp "{{ confext }}" "$work/$confext"
        openssl x509 -in "{{ confext_cert }}" -outform DER -out "$work/ext.der"
    fi
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 16G "$work/disk.raw"
    # the machine's user, its password & SSH key, its hostname & files, as novatron-provision gives any machine: from
    # a machine file, & options that override it (the hostname) or add to it (a file, bootc's)
    openssl passwd -6 -salt novatrontest provision1234 > "$work/hash"
    printf 'provisioned\n' > "$work/file"
    printf 'debugfs-off\n' > "$work/addons"
    [[ "{{ name }}" != fedora ]] || printf 'microcode\n' >> "$work/addons"
    printf '{"auths":{"registry.example":{"auth":"dGVzdDp0ZXN0"}}}' > "$work/registry"
    mkdir -p "$work/tree/lib/provision-test" && printf 'kept\n' > "$work/tree/lib/provision-test/state"
    # stowah's records from a previous install, if there is a confext, which the new one goes beside
    if [[ -n $confext ]]; then
        before=lib/stowah/confext/${confext%.raw}/before
        mkdir -p "$work/tree/$before" "$work/tree/lib/confexts"
        cp "$work/$confext" "$work/tree/$before/"
        ln -s "/var/$before/$confext" "$work/tree/lib/confexts/"
    fi
    cat > "$work/machine" << EOT
    # the machine
    hostname overridden
    var-tree tree

    user provtest:1101:wheel
    password-hash-file hash
    ssh-key-file key.pub
    file /etc/provision-test=file:0640
    {{ if strict == "" { "bootc-arg --allow-missing-verity" } else { "" } }}
    bootc-arg --skip-fetch-check
    bootc-arg --target-imgref=$repo:{{ version }}
    EOT
    ext=()
    [[ -z $confext ]] || ext=(--confext "/work/$confext" --confext-key cosign.pub)
    cp cosign.pub "$work/"
    : > "$work/empty"
    for option in password-hash-file ssh-key-file; do
        refused=$({{ podman }} run --rm --security-opt label=disable -v "$work:/work" -w /work "${built%:*}:{{ sealed_tag }}" \
            novatron-provision disk none.raw --user provtest --ssh-key key "--$option" empty 2>&1 || true)
        grep "^novatron-provision: empty " <<< "$refused" || {
            echo "boot: novatron-provision took an empty file for --$option: $refused" >&2; exit 1
        }
    done
    {{ podman }} run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" -w /work "${built%:*}:{{ sealed_tag }}" \
        novatron-provision disk disk.raw --machine machine --hostname novatron-test \
        --file /etc/novatron/uki-addons=/work/addons:0644 \
        --file /etc/credstore/stowah.registry=/work/registry:0600 "${ext[@]}" -- --root-ssh-authorized-keys /work/key.pub
    [[ -O $work/disk.raw ]] || {
        echo "boot: bootc replaced $work/disk.raw" >&2; exit 1
    }
    # as if copied onto a bigger disk: the root partition grows into the rest at boot
    truncate -s 20G "$work/disk.raw"

    tools=localhost/novatron-uki-test
    {{ podman }} build -q -t "$tools" - > /dev/null << 'EOT'
    FROM quay.io/fedora/fedora:45
    RUN dnf -y install --setopt=install_weak_deps=False python3-virt-firmware qemu-img swtpm
    EOT
    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.secboot.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.secboot.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.ms.fd vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd format=raw
    {{ podman }} run --rm --security-opt label=disable -v "$(dirname "$vars"):/fw:ro" -v "$work/mok.der:/mok.der:ro" \
        -v "$work:/work:ro" "$tools" bash -c 'ext=(); [[ ! -e /work/ext.der ]] || ext=(--add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /work/ext.der)
            virt-fw-vars -i "/fw/$1" -o /tmp/vars --set-true SecureBootEnable \
            --add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /mok.der "${ext[@]}" > /dev/null && cat /tmp/vars' - "${vars##*/}" > "$work/vars"
    # in the tools' container, out of reach of the AppArmor profile some hosts give swtpm
    mkdir "$work/tpm"
    tpm=$({{ podman }} run -d --rm --security-opt label=disable -v "$work/tpm:/tpm" "$tools" \
        swtpm socket --tpm2 --tpmstate dir=/tpm --ctrl "type=unixio,path=/tpm/sock,uid=$(id -u),gid=$(id -g),mode=0600")
    for ((i = 0; i < 50; i++)); do
        [[ -S $work/tpm/sock ]] && break
        sleep 0.1
    done
    [[ -S $work/tpm/sock ]] || {
        echo "boot: swtpm did not start" >&2; exit 1
    }
    qemu-system-x86_64 -machine q35,accel=kvm,smm=on -global driver=cfi.pflash01,property=secure,value=on \
        -cpu host -smp 2 -m 4096 -display none -serial "file:$work/console" \
        -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
        -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
        -chardev socket,id=tpm,path="$work/tpm/sock" -tpmdev emulator,id=tpm0,chardev=tpm -device tpm-tis,tpmdev=tpm0 \
        -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
    vm=$!
    up
    as provtest true || {
        echo "boot: provtest cannot log in with its key" >&2; exit 1
    }
    echo "ok   the provisioned user logs in with its SSH key"
    as provtest 'cat "$XDG_RUNTIME_DIR/containers/auth.json"' |
        cmp -s - "$work/registry" || {
            echo "boot: wheel's podman did not get the registry login" >&2; exit 1
        }
    echo "ok   wheel's podman gets the registry login, in /run"
    read -r -d '' first_boot << 'EOF' || true
    check "no failed units" settled
    check "Secure Boot is on" bash -c 'mokutil --sb-state | grep -qx "SecureBoot enabled"'
    check "the root grew to fill a bigger disk" bash -c '[ "$(systemctl show -P Result novatron-growroot)" = success ] && df -BG --output=size /sysroot | tail -1 | tee /dev/stderr | awk "{exit !(\$1+0 >= 18)}" || { journalctl -b -o cat -u novatron-growroot >&2; lsblk -b -o NAME,SIZE,PTTYPE,MOUNTPOINTS >&2; exit 1; }'
    check "the kernel is hardened from its command line" bash -c 'for a in init_on_alloc=1 slab_nomerge randomize_kstack_offset=on vsyscall=none page_alloc.shuffle=1; do grep -qw -- "$a" /proc/cmdline || { echo "missing $a" >&2; exit 1; }; done; journalctl -k -b -o cat | grep -q "heap alloc:on"'
    check "the UKI's command line has the composefs digest & no root" bash -c 'cat /proc/cmdline; grep -qE "composefs(\.digest)?=[^ ]*[0-9a-f]{64}" /proc/cmdline && ! grep -q "root=" /proc/cmdline'
    check "it asks for fs-verity only if it was sealed strictly" bash -c 'bootc status --format=json | jq .status.booted.composefs | tee /dev/stderr | jq -e ".missingVerityAllowed == $0" && if $0; then grep "composefs[^ ]*=?" /proc/cmdline; else ! grep "composefs[^ ]*=?" /proc/cmdline; fi' "$LOOSE"
    check "the UKI's stub started it, from systemd-boot" bash -c 'v=/sys/firmware/efi/efivars; tr -d "\\0" < $v/StubInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tee /dev/stderr | grep -aq systemd-stub && echo && tr -d "\\0" < $v/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tee /dev/stderr | grep -aq systemd-boot'
    check "it follows the sealed tag" bash -c 'bootc status --format=json | tee /dev/stderr | grep -qF "\"$0\"" ' "$TARGET"
    check "shim starts the MOK's systemd-boot" bash -c 'f=$(bootctl --print-esp-path)/EFI/BOOT; cmp /usr/lib/shim/shimx64.efi $f/BOOTX64.EFI && cmp /usr/lib/shim/systemd-bootx64.efi $f/grubx64.efi'
    [[ $NAME != workstation ]] || check "GDM shows its greeter" soon pgrep -x gnome-shell
    check "the provisioned hostname" bash -c '[ "$(hostname)" = novatron-test ]'
    check "the provisioned user, in wheel, with its password" bash -c 'id provtest | grep -q wheel && [ "$(getent shadow provtest | cut -d: -f2)" = "$0" ]' "$HASH"
    check "its home & SSH key, owned & labelled" bash -c 'stat -c "%U %a %C" /var/home/provtest/.ssh/authorized_keys | tee /dev/stderr | grep -qE "^provtest 600 .*:ssh_home_t:"'
    check "& what came from /etc/skel is its own, & labelled" bash -c 'stat -c "%U %C" /var/home/provtest /var/home/provtest/.bashrc | tee /dev/stderr | grep -cE "^provtest .*:user_home(_dir)?_t:" | grep -qx 2'
    check "a user with a password asks for it in run0: no rule lets it in without" bash -c '[ ! -e /etc/polkit-1/rules.d/49-novatron-provision.rules ]'
    check "importd may log, mark images immutable & read /proc/net" bash -c 'semodule -l | grep -qx importd'
    check "the provisioned /var tree, labelled" bash -c 'ls -Z /var/lib/provision-test/state | tee /dev/stderr | grep -q ":var_lib_t:" && grep -qx kept /var/lib/provision-test/state'
    check "root's podman gets the registry login, in /run" bash -c 'cmp /etc/credstore/stowah.registry /run/containers/0/auth.json && stat -c %a /run/containers/0/auth.json | grep -qx 600'
    first_session() {
        loginctl terminate-user provtest
        systemctl stop user-runtime-dir@1101 && run0 --lightweight=yes -u provtest bash -c 'cat "$XDG_RUNTIME_DIR/containers/auth.json"' |
            cmp - /run/containers/0/auth.json
    }
    check "& a new session of wheel has it from the first command on" first_session
    check "the provisioned file" bash -c '[ "$(cat /etc/provision-test)" = provisioned ] && stat -c %a /etc/provision-test | grep -qx 640'
    check "what is in it can be read by root alone" bash -c 'stat -c %a /etc/tmpfiles.d/50-novatron-provision.conf | grep -qx 600'
    check "the UKI add-on it turns on is on the ESP, for the next boot" bash -c 'cmp /usr/lib/novatron/uki-addons/debugfs-off.addon.efi "$(bootctl --print-esp-path)/loader/addons/novatron-debugfs-off.addon.efi"'
    check "novatron-audit finds nothing failing, & Secure Boot, the UKI, the TPM, the arguments & the update's signature ok" bash -c 'novatron-audit --json > /tmp/audit.json; rc=$?; jq -r ".[] | \"\(.status) \(.check) \(.detail)\"" /tmp/audit.json >&2; [ "$rc" = 0 ] || exit 1; for c in secure-boot boot-loader tpm2 kargs image-signature; do jq -e --arg c "$c" "any(.[]; .check == \$c and .status == \"ok\")" /tmp/audit.json > /dev/null || { echo "$c is not ok" >&2; exit 1; }; done'
    check "a secret sealed to the signed PCR 11 & PCR 7 unlocks" bash -c '[ -e /usr/lib/systemd/tpm2-pcr-public-key.pem ] || { echo "the UKI has no signed PCR 11"; exit 0; }; echo s3cret | systemd-creds encrypt --with-key=tpm2-with-public-key --tpm2-pcrs=7 --name=t - /var/tmp/t.cred && systemd-creds decrypt --name=t /var/tmp/t.cred - | grep -qx s3cret'
    check "systemd-tpm2-setup ran & may write the TPM measure log" bash -c 'systemctl is-active -q systemd-tpm2-setup && ! journalctl -b --no-pager -o cat _TRANSPORT=audit + _TRANSPORT=kernel | grep "avc:  denied.*tpm2-measure.log"'
    if [[ -n $CONFEXT ]]; then
        check "the machine's confext merged in the initramfs" bash -c 'journalctl -b -o cat -u systemd-confext-sysroot.service | grep -q "^Finished" && systemd-confext status | grep -q "${0%.raw}"' "$CONFEXT"
        check "it is where stowah keeps one, beside an older one" bash -c 'cd /var/lib/stowah/confext/$1 && ls -lZ . first before >&2 && [ "$(readlink /var/lib/confexts/$1.raw)" = "$PWD/first/$1.raw" ] && [ -s before/$1.raw ] && sha256sum /usr/share/pki/sigstore/novatron.pub | cut -d" " -f1 | cmp - first/key' - "${CONFEXT%.raw}"
        # the bind shows /etc without the confext over it
        check "its machine ID is the same without the confext" bash -c 'mount --bind /sysroot /mnt && cmp /etc/machine-id /mnt/state/deploy/*/etc/machine-id; rc=$?; umount /mnt; exit $rc'
        check "its user exists, with the password from its credential" bash -c 'getent passwd confuser && [ "$(getent shadow confuser | cut -d: -f2)" = "$(cat /etc/credstore/passwd.hashed-password.confuser)" ]'
    fi
    EOF
    checks "TARGET=$repo:{{ version }} NAME={{ name }} CONFEXT=$confext LOOSE={{ if strict == "" { "true" } else { "false" } }} HASH='$(< "$work/hash")'
    $first_boot"

    # count the next boot as an update's, with what bootc leaves for one it has staged. Only a good boot: going back was tried
    # by hand, with an image whose kargs.d has rdinit=/nope
    run 'mkdir -p /run/composefs && jq "{depl_id: .status.booted.composefs.verity}" <<< "$(bootc status --format=json)" > /run/composefs/staged-deployment &&
        /usr/libexec/novatron-boot-count && rm /run/composefs/staged-deployment && ls /boot/loader/entries | grep -F +'
    # & leave what a power cut can, right then
    run 'cd /boot/loader/entries && cat ./*.conf > /var/tmp/entries && touch t+3.conf && ! bootc status 2> /dev/null && rm t+3.conf'
    # or in the middle of an update
    run 'mkdir /boot/loader/entries.staged && touch /boot/loader/entries.staged/t.conf && ! bootc status 2> /dev/null'
    run 'cd /boot && touch loader/entries/t+3.conf && head -c 2M /dev/urandom | tee EFI/Linux/bootc/01234567-89ab-cdef-0123-456789abcdef > FSCK0000.REC && cp /var/tmp/entries FSCK0001.REC'
    # the documented way to take a key back
    run ': > /var/home/provtest/.ssh/authorized_keys'
    reboot_vm
    read -r -d '' second_boot << 'EOF' || true
    check "it boots again, with no failed units" settled
    check "an update is finished before /tmp goes" bash -c 'systemctl show -P After bootc-finalize-staged | grep -qw tmp.mount && ! journalctl -b | grep "ordering cycle"'
    check "its tries to start are counted, also when bootc failed after its swap" bash -c 'systemctl show -P ExecStopPost bootc-finalize-staged | grep novatron-boot-count'
    check "but only after this machine's /etc for it & the boot partition are written out" bash -c 'systemctl show -P ExecStopPost bootc-finalize-staged | tr -d "\n" | grep -E "sync -f /sysroot /boot .*novatron-boot-count"'
    # the options of a drop-in replace systemd's, so they must still be there too
    check "the boot partition writes its folders at once, & stays mounted" bash -c 'grep " /boot vfat" /proc/mounts | tee /dev/stderr | grep "dirsync,nosuid,nodev,noexec,.*nosymfollow,fmask=0177,dmask=0077" && [ "$(systemctl show -P TimeoutIdleUSec boot.automount)" = infinity ]'
    check "an update cut short does not stop bootc" bash -c '[ ! -e /boot/loader/entries.staged ] && bootc status > /dev/null'
    check "nor does an empty boot entry, & the good ones are as they were" bash -c 'cd /boot/loader/entries && ls >&2 && [ -s /var/tmp/entries ] && [ -z "$(find . -empty)" ] && cat ./*.conf | cmp - /var/tmp/entries'
    check "what is left of the update's UKI is gone, but not this one or a small piece" bash -c 'cd /boot && find FSCK* EFI/Linux >&2; [ ! -e FSCK0000.REC ] && cmp FSCK0001.REC /var/tmp/entries && [ "$(find EFI/Linux -type f | wc -l)" = 1 ] && ls EFI/Linux/bootc/*.efi'
    check "a good boot that is counted keeps its image" bash -c '[ "$(/usr/lib/systemd/systemd-bless-boot status)" = good ] && ! ls /boot/loader/entries | grep -F +'
    check "the add-on's argument is on the signed command line" bash -c 'cat /proc/cmdline; grep -qw debugfs=off /proc/cmdline'
    # the stub measures microcode it takes by the add-on's file name, in UTF-16; shim logs its whole path, so not after a \
    # backslash. A VM's kernel loads none
    check "the stub took the microcode add-on, where it is turned on" bash -c 'grep -qx microcode /etc/novatron/uki-addons || exit 0; tr -d "\\0" < /sys/kernel/security/tpm0/binary_bios_measurements | LC_ALL=C grep -aq "[^\\]novatron-microcode[.]addon[.]efi"'
    check "the secret sealed last boot still unlocks" bash -c '[ -e /var/tmp/t.cred ] || exit 0; systemd-creds decrypt --name=t /var/tmp/t.cred - | grep -qx s3cret'
    # systemd merges at a start for more than sysexts, & a merge makes /usr writable
    check "/usr is still read-only, as there is no sysext" bash -c '! touch /usr/x'
    check "an SSH key taken out of its file stays out" test ! -s /var/home/provtest/.ssh/authorized_keys -a -e /var/home/provtest/.ssh/authorized_keys
    check "the root is not grown twice" bash -c '! journalctl -b -o cat -u novatron-growroot | grep "^growing"'
    EOF
    checks "$second_boot"

    # without the labelled folder the confext merges only after systemd-sysusers
    if [[ -n $confext ]]; then
        run 'mv /var/lib/extensions.mutable /var/lib/extensions.before'
        reboot_vm
        read -r -d '' late_merge << 'EOF' || true
    check "it boots without that folder too, with no failed units" settled
    check "the confext merged late" bash -c '! journalctl -b -o cat -u systemd-confext-sysroot.service | grep "^Finished" && systemd-confext status | grep -q "${0%.raw}"' "$CONFEXT"
    check "its user is there all the same, with the password from its credential" bash -c 'getent passwd confuser && [ "$(getent shadow confuser | cut -d: -f2)" = "$(cat /etc/credstore/passwd.hashed-password.confuser)" ]'
    check "& no unit waits in a circle for it" bash -c '! journalctl -b -o cat _PID=1 | grep "ordering cycle"'
    EOF
        checks "CONFEXT=$confext
    $late_merge"
    fi

# What the tests that boot a VM share. Each sets $work, a folder with the SSH key & the console's log, $port, which reaches
# the machine's SSH, & $vm, the process of its QEMU. $minutes is how long a boot may take, if not five
#
# This & the next recipe only print themselves, for those tests: sed leaves out the empty lines that just puts first
[script("sed", "/./,$!d")]
_vm:
    # shellcheck disable=SC2016,SC2154

    # as USER COMMAND: run COMMAND on the machine
    as() {
        ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
            -o ServerAliveInterval=2 -o ServerAliveCountMax=15 -o LogLevel=ERROR \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$1@127.0.0.1" "${@:2}"
    }
    run() { as root "$@"; }

    # checks TEXT: run TEXT, a list of `check` lines, on the machine
    checks() {
        printf '%s\n' "$({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _on-machine)" "$1" 'exit "$fail"' | run bash -s || {
            run journalctl -b -p warning --no-pager | grep -v 'Failed to resolve group' | tail -n 40
            exit 1
        }
    }

    # up [BOOT]: wait until the machine has booted, in another boot than BOOT, an id of boot_id's. SSH answers before that, while
    # units still start
    up() {
        local now end=$((SECONDS + ${minutes:-5} * 60))
        while ((SECONDS < end)); do
            now=$(boot_id 2> /dev/null) && [[ $now != "${1:-}" ]] &&
                [[ $(run systemctl is-system-running) == @(running|degraded) ]] && return
            kill -0 "$vm" 2> /dev/null || break
            sleep 2
        done
        tail -n 60 "$work/console"
        echo "boot: the machine did not boot in ${minutes:-5} minutes, or QEMU stopped. Above is the end of its console, below what still starts" >&2
        run systemctl list-jobs --no-pager
        exit 1
    }
    boot_id() { run cat /proc/sys/kernel/random/boot_id; }
    # reboot_vm: restart the machine, & wait until it answers again
    reboot_vm() {
        local before
        before=$(boot_id)
        run systemctl reboot || true
        up "$before"
    }

# What every set of checks starts with, on the machine itself
[script("sed", "/./,$!d")]
_on-machine:
    # shellcheck disable=SC2034

    # check WHAT COMMAND...: say ok or FAIL, & what COMMAND printed if it failed
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    # settled: no unit failed, or else what each says
    settled() {
        local failed units
        failed=$(systemctl --failed --no-legend --plain) || return 1
        [[ -n $failed ]] || return 0
        mapfile -t units < <(cut -d' ' -f1 <<< "$failed")
        systemctl status --no-pager --lines=30 "${units[@]}"
        return 1
    }
    # soon COMMAND...: COMMAND succeeds within a minute, or else what it printed last
    soon() {
        for _ in {1..60}; do
            "$@" > /tmp/soon 2>&1 && return
            sleep 1
        done
        cat /tmp/soon
        return 1
    }
    # label FILE TYPE: FILE has this SELinux type
    label() { [[ $(stat -c %C "$1") == *":$2:"* ]]; }

# Boot the server image built here in a VM, without & with Secure Boot, & check it over SSH
[group('for you')]
test:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016,SC2024
    set -euo pipefail

    # shellcheck source=_vm
    source <({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _vm)

    read -r -d '' on_first_boot << 'EOF' || true
    check "no failed units" settled
    check "SELinux enforces" test "$(getenforce)" = Enforcing
    check "root is composefs, from an image bootc knows" bash -c 'bootc status --format=json | jq -e .status.booted.composefs'
    check "systemd-boot started it" bash -c 'bootctl status | grep -q "systemd-boot"'
    enrol() {
        local h
        h=$(mktemp)
        mokutil --generate-hash=test1234 > "$h"
        ! shim-enrol --help || return 1
        shim-enrol --hash-file "$h" && [[ $(mokutil --list-new) == *fedora-signer-20250530* ]] || return 1
        shim-enrol | grep "Already waiting" && mokutil --revoke-import
    }
    check "shim-enrol asks for approval at the next start" enrol
    check "/usr is read-only" bash -c '! touch /usr/x'
    check "/etc & /var are writable" touch /etc/x /var/x
    useradd -m tester && install -d -o tester -m 700 /var/home/tester/.ssh && restorecon -R /var/home/tester
    check "home is labelled" label /var/home/tester user_home_dir_t
    check ".ssh is labelled" label /var/home/tester/.ssh ssh_home_t
    check "names resolve through resolved" bash -c 'systemctl is-active systemd-resolved && resolvectl query localhost'
    check "no LLMNR, & zram swap" bash -c 'resolvectl status | grep -q -- "-LLMNR" && swapon --show=NAME --noheadings | grep -q zram0'
    check "no su or other setuid programs run0 replaces" bash -c '! command -v su && test ! -e /usr/bin/newgrp -a ! -e /usr/bin/chsh'
    check "the new kernel arguments & sysctls are in force" bash -c 'grep -q "proc_mem.force_override=ptrace" /proc/cmdline && [ "$(sysctl -n kernel.io_uring_disabled)" = 2 ] && [ "$(sysctl -n net.ipv4.tcp_rfc1337)" = 1 ]'
    check "timesyncd keeps the time" bash -c 'systemctl is-active systemd-timesyncd && ! rpm -q chrony'
    check "no NetworkManager, firewalld or sudo" bash -c '! rpm -q NetworkManager && ! rpm -q firewalld && ! rpm -q sudo'
    check "no Python" bash -c '! command -v python3 && ! rpm -q python3-libs && ! compgen -G "/usr/lib*/python3*"'
    check "its name is novatron's, not Fedora's" bash -c 'grep -qx "NAME=\"novatron\"" /usr/lib/os-release && grep -qx ID=fedora /usr/lib/os-release && ! grep -q "fedoraproject\|Fedora" /usr/lib/os-release && ! rpm -qa | grep -E "^fedora-(release|logos)"'
    useradd -m -G wheel admin
    check "run0 asks wheel for a password" bash -c 'runuser -l admin -c "run0 --no-ask-password true" 2>&1 | grep "requires interactive authentication"'
    cat > /etc/polkit-1/rules.d/49-test.rules <<'RULE'
    polkit.addRule(function(action, subject) {
        if (subject.isInGroup("wheel") && action.id === "org.freedesktop.systemd1.manage-units") { return polkit.Result.YES; }
    });
    RULE
    systemctl restart polkit
    check "wheel can use run0 once a rule allows it" bash -c '[ "$(runuser -l admin -c "run0 --no-ask-password id -u")" = 0 ]'
    run0_files() {
        local f
        for f in /var/home/admin/f /tmp/admin-f; do
            runuser -l admin -c "run0 id -u > $f && run0 id -u >> $f && [ \"\$(run0 cat < $f)\" = \$'0\\n0' ] && run0 ls /none 2> $f.err; grep -q none $f.err" || return 1
        done
        run0 id -u > /root/f && [[ $(< /root/f) == 0 ]]
    }
    check "run0 reads & writes files" run0_files
    check "networkd reads a WireGuard key in its state folder" bash -c 'k=/var/lib/systemd/network/check.key n=/run/systemd/network/90-check.netdev; install -m 0640 -g systemd-network /dev/null $k && head -c 32 /dev/urandom | base64 > $k; mkdir -p ${n%/*}; printf "[NetDev]\nName=wgcheck\nKind=wireguard\n[WireGuard]\nPrivateKeyFile=%s\n" $k > $n; networkctl reload; for i in {1..20}; do ip link show wgcheck > /dev/null 2>&1 && break; sleep 0.5; done; ip link show wgcheck; r=$?; rm $k $n; networkctl reload; ip link del wgcheck; exit $r'
    check "run0 runs bootc, with or without a shell" bash -c 'runuser -l admin -c "run0 bootc status" | grep -q BootcHost && runuser -l admin -c "run0 --via-shell bootc status" | grep -q BootcHost'
    key_is_safe() {
        runuser -l admin -c 'mkdir -m 700 .ssh && restorecon .ssh && echo key > .ssh/id && ! run0 true > .ssh/id' && label /var/home/admin/.ssh/id ssh_home_t
    }
    check "but not ~/.ssh" key_is_safe
    check "others cannot" bash -c 'runuser -l tester -c "run0 --no-ask-password true" 2>&1 | grep -i "authentication required\|access denied"'
    check "the update timer is not skipped" bash -c 'systemctl start bootc-fetch-apply-updates.timer && systemctl is-active bootc-fetch-apply-updates.timer; rc=$?; systemctl stop bootc-fetch-apply-updates.timer; exit $rc'
    check "nor is its service" bash -c '! systemctl show -P Conditions bootc-fetch-apply-updates.service | grep ostree-booted'
    check "SSH takes no passwords" bash -c 'sshd -T | grep -iqx "passwordauthentication no"'
    check "SSH takes keys only, root's too" bash -c 'sshd -T | grep -iqx "authenticationmethods publickey" && sshd -T | grep -iqx "permitrootlogin prohibit-password"'
    check "the firewall drops inbound but SSH" bash -c 'systemctl is-active novatron-firewall && nft list chain inet novatron input | grep -q "policy drop" && nft list chain inet novatron input | grep -q "tcp dport 22 accept"'
    check "a machine's rule comes before the defaults, so it can shut SSH" bash -c 'nft list chain inet novatron input | grep -E "jump machine|dport 22" | tee /dev/stderr | head -n 1 | grep -q jump'
    rule=/etc/novatron/firewall.d/t.nft
    mkdir -p "${rule%/*}"
    echo "add rule inet novatron machine tcp dport 8123 accept" > "$rule"
    check "a confext file opens a port" bash -c 'systemctl reload novatron-firewall && nft list chain inet novatron machine | grep "dport 8123"'
    echo "add rule inet novatron machine tcp dprt 8123 accept" > "$rule"
    check "a mistake in it fails a reload, & the rules there were stay in force" bash -c '! systemctl reload novatron-firewall && nft list chain inet novatron machine | grep "dport 8123"'
    # a restart begins with no rules, as a boot does
    check "a mistake in it at boot leaves the default firewall in force, not none" bash -c '! systemctl restart novatron-firewall && nft list chain inet novatron input | grep "policy drop"'
    check "& the failed unit says where the mistake is" bash -c 'systemctl is-failed novatron-firewall && systemctl status novatron-firewall | grep "$0:1:.*Error"' "$rule"
    rm -r /etc/novatron
    check "& a reload-or-restart mends it, once corrected" systemctl reload-or-restart novatron-firewall
    check "the kernel is hardened" bash -c '[ "$(sysctl -n kernel.kptr_restrict kernel.dmesg_restrict kernel.sysrq fs.protected_regular | tr "\n" " ")" = "2 1 0 2 " ]'
    check "rare protocols & filesystems do not load" bash -c 'modprobe -c | grep -qx "install sctp /bin/false" && modprobe -c | grep -qx "install hfsplus /bin/false" && ! modprobe hfsplus 2> /dev/null'
    check "no core dumps are kept" bash -c 'systemd-analyze cat-config systemd/coredump.conf | grep -qx "Storage=none"'
    check "auditd runs, & every rule is loaded" bash -c 'systemctl is-active auditd && [ "$(systemctl show -P Result audit-rules)" = success ] && [ "$(auditctl -l | wc -l)" = "$(cat /etc/audit/rules.d/*.rules | grep -c "^-a")" ]'
    # audited KEY COMMAND: what COMMAND does is recorded under KEY
    recorded() { ausearch --input-logs -ts "$2" -k "$1" -i | grep 'type=SYSCALL.*success=yes'; }
    audited() {
        local since
        since=$(date +%T)
        bash -c "$2" && soon recorded "$1" "$since"
    }
    check "it records a new user" audited users "useradd audited"
    check "& an SSH key" audited ssh-keys "echo '# key' >> /var/home/tester/.ssh/authorized_keys"
    check "& a unit systemd itself enables" audited units "systemctl disable fstrim.timer && systemctl enable fstrim.timer"
    for key in etc:/etc/audited pki:/etc/pki/audited extensions:/var/lib/confexts/audited audit:/etc/audit/audited; do
        check "& a change in ${key#*:}" audited "${key%:*}" "touch ${key#*:} && rm ${key#*:}"
    done
    check "& a kernel module" audited module-load "modprobe dummy && rmmod dummy"
    check "fstrim trims the root partition beneath composefs" bash -c 'systemctl -q is-enabled fstrim.timer && systemctl start fstrim.service && dev=$(findmnt -no SOURCE /var | sed "s/\[.*//") && if [ "$(lsblk -dno DISC-GRAN "$dev" | tr -d " ")" = 0B ]; then echo "$dev cannot discard"; else fstrim --listed-in /proc/self/mountinfo --dry-run --verbose | tee /dev/stderr | grep -q " trimmed on $dev$"; fi'
    check "one port online is enough" bash -c 'systemctl show -P ExecStart systemd-networkd-wait-online | grep -q -- --any && systemctl start systemd-networkd-wait-online'
    check "the merge in the initramfs needs the labelled folder" bash -c 'grep -q ConditionPathIsDirectory /usr/lib/systemd/system/systemd-confext-sysroot.service.d/10-bootc.conf && lsinitrd "/usr/lib/modules/$(uname -r)/initramfs.img" | grep -q systemd-confext-sysroot.service.d/10-bootc.conf'

    EOF

    read -r -d '' with_secure_boot << 'EOF' || true
    check "boots with Secure Boot on" bash -c 'bootctl status 2> /dev/null | grep -F "Secure Boot: enabled (user)"'
    check "through shim" bash -c '[[ $(mokutil --list-enrolled) == *fedora-signer-20250530* ]]'
    check "shim-enrol knows it is approved" bash -c 'shim-enrol | grep -F "Already approved"'
    check "the kernel is locked down" grep -F '[integrity]' /sys/kernel/security/lockdown
    check "units settle" settled
    repair() {
        local f=/boot/EFI/BOOT/grubx64.efi
        echo broken > "$f"
        echo old > /boot/EFI/BOOT/fbx64.efi
        systemctl restart shim-update
        [[ ! -e /boot/EFI/BOOT/fbx64.efi ]] && cmp "$f" /usr/lib/shim/systemd-bootx64.efi && cmp /boot/EFI/BOOT/BOOTX64.EFI /usr/lib/shim/shimx64.efi
    }
    check "an outdated boot file is replaced & a Fedora leftover removed" repair
    check "and left alone once current" bash -c 'out=$(/usr/libexec/shim-update) && [[ -z $out ]]'
    rollback() {
        local v=/boot/EFI/shim.version f=/boot/EFI/BOOT/mmx64.efi
        echo "99-1 1-1" > "$v"
        echo newer > "$f"
        /usr/libexec/shim-update
        [[ $(< "$f") == newer ]] || return 1
        cp /usr/lib/shim/version "$v"
        /usr/libexec/shim-update && cmp "$f" /usr/lib/shim/mmx64.efi
    }
    check "an older OS does not put older boot files back" rollback
    EOF

    read -r -d '' with_confext << 'EOF' || true
    check "no failed units with a confext" settled
    check "the confext merged before the boot began" test "$(hostnamectl hostname)" = probe-host
    check "its user exists" id probe
    check "its service started by itself" systemctl is-active probe
    check "/etc is writable" bash -c 'echo kept > /etc/kept && useradd kept'
    check "sshd & passwd keep their labels" bash -c 'stat -c %C /etc/passwd /etc/shadow | tr "\n" " " | grep "passwd_file_t.*shadow_t"'
    check "its audit rule is loaded" bash -c 'auditctl -l | grep key=probe'
    systemd-confext refresh --always-refresh=yes
    refreshed() { touch /etc/after-refresh && soon ausearch --input-logs -ts recent -k etc -f after-refresh; }
    check "auditd still records changes in /etc after a refresh" refreshed
    check "changes outlive a refresh" bash -c 'grep kept /etc/kept && id kept'
    unmerged() {
        systemctl show -P After confext-unmerge | grep -qw bootc-finalize-staged.service && ! journalctl -b | grep "ordering cycle" &&
            systemctl stop confext-unmerge && ! mountpoint -q /etc/.systemd-confext && systemctl start confext-unmerge
    }
    check "an OS update copies /etc without the confext" unmerged
    systemd-confext refresh
    check "stowah is ready, & idle without a config" bash -c 'stowah version && systemctl is-enabled stowah.timer && [ "$(systemctl show -P ConditionResult stowah)" = no ]'
    EOF

    read -r -d '' with_signed_extensions << 'EOF' || true
    check "the confext is signed for a trusted certificate" bash -c 'systemd-dissect /var/lib/confexts/probe.raw | grep -E "^ *ro root .* signed "'
    check "its units are labelled" label /etc/systemd/system/probe.service systemd_unit_file_t
    check "a signed sysext merged in the initramfs" bash -c '[ "$(probe-ext)" = probe-ext-ok ] && journalctl -b -o cat -u systemd-sysext-sysroot.service | grep -q probe-ext'
    check "its files are labelled" label /usr/bin/probe-ext bin_t
    check "/usr takes a write while it is merged, & a refresh drops it" bash -c 'touch /usr/bin/probe-ephemeral && systemd-sysext refresh --always-refresh=yes && test ! -e /usr/bin/probe-ephemeral && [ "$(probe-ext)" = probe-ext-ok ]'
    check "a sysext of this kernel's level merged" test -e /usr/share/ext-test/level-ok
    check "one of another kernel's did not" test ! -e /usr/share/ext-test/level-bad
    check "one of this VERSION_ID still merges" test -e /usr/share/ext-test/vid
    check "the os-release names the kernel as its SYSEXT_LEVEL" grep -qx "SYSEXT_LEVEL=$(uname -r)" /usr/lib/os-release
    check "of two kernels' sysexts side by side, only this kernel's merged" test "$(cat /usr/share/kprobe/kernel)" = "$(uname -r)"
    check "& in the initramfs" bash -c 'journalctl -b -o cat -u systemd-sysext-sysroot.service | grep "kprobe-$(uname -r)" | grep -v kprobe-0.0.0'
    audited=0
    novatron-audit > /tmp/audit || audited=$?
    sed 's/^/       /' /tmp/audit
    check "novatron-audit finds nothing failing" test "$audited" = 0
    check "& reports as JSON" bash -c 'novatron-audit --json | jq -e length'
    # what is merged: the good sysexts & the confext, or less
    merged() {
        local m=
        [[ $(probe-ext 2> /dev/null) != probe-ext-ok ]] || m+=" probe-ext"
        [[ ! -e /usr/share/ext-test/level-ok ]] || m+=" level-ok"
        [[ $(hostnamectl hostname) != probe-host ]] || m+=" probe-confext"
        echo "${m:- nothing}"
    }
    all=" probe-ext level-ok probe-confext"
    # refresh beside a refused image: it fails, the image never merges, & the good ones stay merged
    refused() {
        local kind=$1 file=$2 marker=$3 dir=/run/confexts rc=0
        [[ $kind == confext ]] || dir=/run/extensions
        install -D -m 0644 "/var/tmp/ext/$file" "$dir/$file" || return 1
        "systemd-$kind" refresh --always-refresh=yes || rc=$?
        echo "exit $rc, merged:$(merged)"
        rm -f "$dir/$file"
        [[ $rc != 0 && ! -e $marker && $(merged) == "$all" ]] || return 1
        "systemd-$kind" refresh --always-refresh=yes && [[ $(merged) == "$all" ]]
    }
    for f in bad-unsigned bad-other bad-plain; do
        check "a sysext refresh beside $f fails, & keeps what was merged" refused sysext "$f.raw" "/usr/share/ext-test/$f"
    done
    check "a confext refresh beside one signed for another certificate fails, & keeps what was merged" refused confext bad-conf.raw /etc/bad-conf
    check "a certificate in /run/verity.d is trusted too" bash -c 'install -D -m 0644 /var/tmp/ext/ext-two.crt /run/verity.d/two.crt && install -m 0644 /var/tmp/ext/bad-conf.raw /run/confexts/ && systemd-confext refresh && test -e /etc/bad-conf; rc=$?; rm -f /run/confexts/bad-conf.raw /run/verity.d/two.crt; systemd-confext refresh --always-refresh=yes; exit $rc'
    anyarch() {
        install -D -m 0644 /var/tmp/ext/anyarch.raw /run/extensions/anyarch.raw
        systemd-sysext refresh --always-refresh=yes > /dev/null 2>&1 || true
        if [[ -e /usr/share/ext-test/anyarch ]]; then echo "note an image typed for arm64 merges here" >> /tmp/notes; else echo "note an image typed for arm64 does not merge here" >> /tmp/notes; fi
        rm -f /run/extensions/anyarch.raw
        systemd-sysext refresh --always-refresh=yes > /dev/null 2>&1
    }
    check "an image typed for another architecture: noted" anyarch
    cat /tmp/notes
    install -m 0644 /var/tmp/ext/bad-other.raw /var/lib/extensions/bad-other.raw
    EOF

    # each boot with one refused image in place ($kind, in /var/lib): no image of that kind merges, the other kind does
    read -r -d '' at_boot << 'EOF' || true
    merged() {
        local m=
        [[ $(probe-ext 2> /dev/null) != probe-ext-ok ]] || m+=" probe-ext"
        [[ ! -e /usr/share/ext-test/level-ok ]] || m+=" level-ok"
        [[ $(hostnamectl hostname) != probe-host ]] || m+=" probe-confext"
        echo "${m:- nothing}"
    }
    initrd() { journalctl -b -o cat -u "systemd-$1-sysroot.service" | grep -iE "fail|refus|signature|polic|merg" | tail -n 2 | tr "\n" " "; }
    check "the refused image is not merged" bash -c '! test -e /usr/share/ext-test/bad-other && ! test -e /etc/bad-conf'
    want=" probe-confext" other=confext
    [[ $kind == sysext ]] || want=" probe-ext level-ok" other=sysext
    check "no $kind merged, & every $other did:$want" test "$(merged)" = "$want"
    check "the initramfs merge of ${kind}s failed" systemctl is-failed -q "systemd-$kind-sysroot.service"
    check "& only the merges of ${kind}s failed" test "$(systemctl --failed --no-legend --plain | cut -d" " -f1 | LC_ALL=C sort | tr "\n" " ")" = "systemd-$kind-sysroot.service systemd-$kind.service "
    echo "note initramfs: $(initrd "$kind")"
    EOF

    read -r -d '' recovered << 'EOF' || true
    check "with the refused images gone, every good one merges again" bash -c '[ "$(probe-ext)" = probe-ext-ok ] && test -e /usr/share/ext-test/level-ok && [ "$(hostnamectl hostname)" = probe-host ] && id probe'
    check "no failed units" settled
    EOF

    image=$TEST_IMAGE port=${PORT:-2222}
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo env -u XDG_RUNTIME_DIR podman rmi -f "${TEST_IMAGE%:*}-signed-test:${TEST_IMAGE##*:}" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    sudo env -u XDG_RUNTIME_DIR podman run --rm "$image" bash -c '
        awk -F: "\$3 >= 1000 && \$3 < 60000" /etc/passwd /usr/lib/passwd
        grep -rshE "^u.? +[^ ]+ +[1-9][0-9]{3}([ :]|$)" /usr/lib/sysusers.d /etc/sysusers.d
        find /etc/ssh /usr/lib/ostree /etc/ostree /root/ -name "ssh_host_*" -o -name auth.json -o -name authorized_keys 2> /dev/null
        true' > "$work/personal"
    [[ ! -s $work/personal ]] || {
        cat "$work/personal" >&2
        echo "boot: the image holds an account, key or login" >&2
        exit 1
    }

    tools=localhost/novatron-test
    sudo env -u XDG_RUNTIME_DIR podman build -q -t "$tools" - > /dev/null << 'EOT'
    FROM quay.io/fedora/fedora:45
    RUN dnf -y install --setopt=install_weak_deps=False python3-virt-firmware qemu-img \
        systemd-repart cryptsetup-libs erofs-utils openssl selinux-policy-targeted
    EOT
    sudo env -u XDG_RUNTIME_DIR podman run --rm "$image" cat /usr/share/secure-boot/fedora-systemd-boot.der > "$work/fedora.der"

    # Extensions signed for a certificate made for the test (one), for another (two), unsigned & with no verity
    kver=$(sudo env -u XDG_RUNTIME_DIR podman run --rm "$image" ls /usr/lib/modules)
    sudo env -u XDG_RUNTIME_DIR podman run --rm --security-opt label=disable -v "$work:/work" -e KVER="$kver" "$tools" bash -euo pipefail -c '
        cd /work
        mkdir ext trees
        for k in one two; do
            openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -keyout "ext-$k.key" -out "ext/ext-$k.crt" -days 1 \
                -subj "/CN=test extensions $k" 2> /dev/null
        done
        fc=/etc/selinux/targeted/contexts/files/file_contexts
        # mk NAME KIND SIGNER|unsigned|plain ARCH: trees/NAME as ext/NAME.raw
        mk() {
            local name=$1 kind=$2 sign=$3 arch=$4 top=usr d args=()
            [[ $kind == sysext ]] || top=etc
            if [[ $sign == plain ]]; then mkfs.erofs --quiet --file-contexts="$fc" "ext/$name.raw" "trees/$name"; return; fi
            d=$(mktemp -d)
            printf "%s\n" "[Partition]" "Type=root" "Format=erofs" "CopyFiles=/$top/" "Verity=data" "VerityMatchKey=root" "Minimize=best" > "$d/10.conf"
            printf "%s\n" "[Partition]" "Type=root-verity" "Verity=hash" "VerityMatchKey=root" "Minimize=best" > "$d/20.conf"
            if [[ $sign != unsigned ]]; then
                printf "%s\n" "[Partition]" "Type=root-verity-sig" "Verity=signature" "VerityMatchKey=root" > "$d/30.conf"
                args=(--private-key="ext-$sign.key" --certificate="ext/ext-$sign.crt")
            fi
            SYSTEMD_REPART_MKFS_OPTIONS_EROFS="--file-contexts=$fc" systemd-repart --empty=create --size=auto --dry-run=no \
                --offline=yes --root="trees/$name" --definitions="$d" --architecture="$arch" "${args[@]}" "ext/$name.raw" > /dev/null 2>&1
        }
        sx() {
            local name=$1 t=trees/$1
            shift
            mkdir -p "$t/usr/lib/extension-release.d" "$t/usr/share/ext-test"
            printf "%s\n" "$@" SYSEXT_SCOPE=system > "$t/usr/lib/extension-release.d/extension-release.$name"
            echo "$name" > "$t/usr/share/ext-test/$name"
        }
        sx probe-ext ID=_any
        install -D -m 0755 /dev/stdin trees/probe-ext/usr/bin/probe-ext <<< $'"'"'#!/bin/sh\necho probe-ext-ok'"'"'
        sx level-ok ID=fedora "SYSEXT_LEVEL=$KVER"
        sx level-bad ID=fedora SYSEXT_LEVEL=0.0
        sx vid ID=fedora VERSION_ID=45
        for b in bad-unsigned bad-other bad-plain anyarch; do sx "$b" ID=_any; done
        # sysexts for two kernels, as after an update fetched its own: both hold the same file
        for k in "$KVER" 0.0.0-1.fc45.x86_64; do
            sx "kprobe-$k" ID=fedora "SYSEXT_LEVEL=$k"
            mkdir -p "trees/kprobe-$k/usr/share/kprobe" && echo "$k" > "trees/kprobe-$k/usr/share/kprobe/kernel"
            mk "kprobe-$k" sysext one x86-64
        done
        mk probe-ext sysext one x86-64; mk level-ok sysext one x86-64; mk level-bad sysext one x86-64; mk vid sysext one x86-64
        mk bad-unsigned sysext unsigned x86-64; mk bad-other sysext two x86-64; mk bad-plain sysext plain x86-64
        mk anyarch sysext one arm64
        c=trees/probe/etc
        mkdir -p "$c"/{audit/rules.d,extension-release.d,sysusers.d,systemd/system/multi-user.target.wants}
        echo "-a always,exit -F arch=b64 -F dir=/var/srv -F perm=wa -F key=probe" > "$c"/audit/rules.d/60-probe.rules
        echo ID=_any > "$c"/extension-release.d/extension-release.probe
        echo probe-host > "$c"/hostname
        echo '"'"'u probe - "Probe"'"'"' > "$c"/sysusers.d/probe.conf
        printf "[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/bin/id probe\n" > "$c"/systemd/system/probe.service
        ln -s ../probe.service "$c"/systemd/system/multi-user.target.wants/
        mk probe confext one x86-64
        mkdir -p trees/bad-conf/etc/extension-release.d
        echo ID=_any > trees/bad-conf/etc/extension-release.d/extension-release.bad-conf
        echo bad > trees/bad-conf/etc/bad-conf
        mk bad-conf confext two x86-64
        ls ext'
    # The image, trusting certificate one, in the initramfs too, as a machine's image adds its own
    tested=${TEST_IMAGE%:*}-signed-test:${TEST_IMAGE##*:}
    mkdir "$work/derived" && cp "$work/ext/ext-one.crt" "$work/derived/"
    printf '%s\n' "FROM $image" "COPY ext-one.crt /usr/lib/verity.d/test.crt" "RUN <<'X'" "set -euo pipefail" \
        'kver=$(ls /usr/lib/modules)' 'dracut --force --no-hostonly --kver "$kver" "/usr/lib/modules/$kver/initramfs.img"' \
        'lsinitrd "/usr/lib/modules/$kver/initramfs.img" > /tmp/initrd' 'grep -q " usr/lib/verity.d/test.crt$" /tmp/initrd' X > "$work/derived/Containerfile"
    sudo env -u XDG_RUNTIME_DIR podman build -q --cap-add=all --device /dev/fuse --security-opt label=disable -t "$tested" "$work/derived" > /dev/null
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 10G "$work/disk.raw"
    sudo env -u XDG_RUNTIME_DIR podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$tested" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    # bootc writes into the file made above, which stays this user's, for qemu
    [[ -O $work/disk.raw ]] || {
        echo "boot: bootc replaced $work/disk.raw" >&2; exit 1
    }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.secboot.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.secboot.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.ms.fd vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd format=raw
    start() {
        # written out through this user's shell, so the file is this user's, for qemu
        sudo env -u XDG_RUNTIME_DIR podman run --rm --security-opt label=disable -v "$(dirname "$vars"):/fw:ro" -v "$work/fedora.der:/fedora.der:ro" "$tools" \
            bash -c 'virt-fw-vars -i "/fw/$1" -o /tmp/vars --set-"$2" SecureBootEnable \
                --add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /fedora.der > /dev/null && cat /tmp/vars' - \
            "${vars##*/}" "$([[ $1 = on ]] && echo true || echo false)" > "$work/vars"
        qemu-system-x86_64 -machine q35,accel=kvm,smm=on -global driver=cfi.pflash01,property=secure,value=on \
            -cpu host -smp 2 -m 2048 -display none -serial "file:$work/console" \
            -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
            -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
            -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
        vm=$!
    }

    start off
    up
    checks "$on_first_boot"
    run 'mkdir -p /var/tmp/ext /var/lib/confexts /var/lib/extensions'
    for f in "$work"/ext/*; do run "cat > /var/tmp/ext/${f##*/}" < "$f"; done
    run 'cp /var/tmp/ext/probe.raw /var/lib/confexts/ && cp /var/tmp/ext/{probe-ext,level-ok,level-bad,vid,kprobe-*}.raw /var/lib/extensions/'
    run systemctl poweroff || true
    wait "$vm"
    start on
    up
    checks "$with_secure_boot"
    checks "$with_confext"
    checks "$with_signed_extensions"
    reboot_vm
    echo "ok   boots with a sysext signed for another certificate in /var/lib/extensions"
    checks "kind=sysext
    $at_boot"
    run 'rm /var/lib/extensions/bad-other.raw && install -m 0644 /var/tmp/ext/bad-conf.raw /var/lib/confexts/'
    reboot_vm
    echo "ok   boots with a confext signed for another certificate in /var/lib/confexts"
    checks "kind=confext
    $at_boot"
    run 'rm /var/lib/confexts/bad-conf.raw && head -c 1M /dev/urandom > /var/lib/confexts/broken.raw'
    reboot_vm
    echo "ok   boots with a confext that is no image at all"
    checks "kind=confext
    $at_boot"
    run 'rm /var/lib/confexts/broken.raw'
    reboot_vm
    checks "$recovered"

# Start a sealed server IMAGE for arm64 in a VM & check it over SSH. Slow, as QEMU emulates the processor: GitHub's arm64 runners have no KVM
[group('only CI')]
test-arm64 image:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016,SC2034
    set -euo pipefail
    # shellcheck source=_vm
    source <({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _vm)
    podman="{{ podman }}" port=${PORT:-2222} work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX) minutes=20
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 10G "$work/disk.raw"
    $podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "{{ image }}" \
        novatron-provision disk /work/disk.raw -- --allow-missing-verity --skip-fetch-check --root-ssh-authorized-keys /work/key.pub
    cp /usr/share/AAVMF/AAVMF_VARS.fd "$work/vars"
    # the root's device alone can take longer than systemd waits. The UKI takes arguments from here while Secure Boot is off
    slow="systemd.default_device_timeout_sec=600 systemd.default_timeout_start_sec=600"
    qemu-system-aarch64 -machine virt -accel tcg,thread=multi -cpu cortex-a76 -smp 4 -m 2048 -display none -serial "file:$work/console" \
        -smbios "type=11,value=io.systemd.stub.kernel-cmdline-extra=$slow" \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/AAVMF/AAVMF_CODE.fd -drive "if=pflash,format=raw,file=$work/vars" \
        -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
    vm=$!
    up
    echo "it booted in $SECONDS seconds, with the install"
    read -r -d '' arm64 << 'EOF' || true
    check "no failed units" settled
    check "SELinux enforces" test "$(getenforce)" = Enforcing
    check "root is composefs, from an image bootc knows" bash -c 'bootc status --format=json | jq -e .status.booted.composefs'
    check "the UKI's stub started it, from systemd-boot" bash -c 'v=/sys/firmware/efi/efivars; tr -d "\\0" < $v/StubInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | grep -a systemd-stub && tr -d "\\0" < $v/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | grep -a systemd-boot'
    check "shim is in front of it" bash -c 'cmp /usr/lib/shim/shimaa64.efi /boot/EFI/BOOT/BOOTAA64.EFI && cmp /usr/lib/shim/systemd-bootaa64.efi /boot/EFI/BOOT/grubaa64.efi'
    EOF
    checks "$arm64"

# Check that the workstation has the server's kernel, modules & extension policy, with no VM
[group('only CI')]
workstation-check:
    #!/usr/bin/env bash
    # So what merges on the server, such as its kernel's nvidia sysext, merges on the workstation too. The workstation's initramfs
    # is its own, with graphics firmware, but holds all that the server's does.
    set -euo pipefail
    same() {
        {{ podman }} run --rm "$1" bash -euo pipefail -c 'shopt -s nullglob; ls /usr/lib/modules; rpm -qa "kernel*" | sort
            find /usr/lib/modules -type f ! -name initramfs.img -print0 | sort -z | xargs -0 sha256sum
            grep -vE "^(ID_LIKE|VARIANT|VARIANT_ID)=" /usr/lib/os-release | sha256sum - /usr/lib/systemd/{sysext,confext}.conf.d/* /usr/lib/verity.d/*'
    }
    initrd() {
        {{ podman }} run --rm "$1" bash -c 'lsinitrd /usr/lib/modules/*/initramfs.img' | awk '/^[-dlcbps][-rwxsStT]{9} / { print $9 }' | sort -u
    }
    {{ podman }} run --rm {{ WORKSTATION_IMAGE }} grep -qx ID_LIKE=novatron-workstation /usr/lib/os-release || {
        echo "the workstation's os-release is not like novatron-workstation, which its sysexts need" >&2; exit 1
    }
    # each on a line of its own, as a failure inside <( ) isn't noticed
    base=$(same {{ TEST_IMAGE }})
    ours=$(same {{ WORKSTATION_IMAGE }})
    diff <(echo "$base") <(echo "$ours") || {
        echo "the workstation's kernel, modules, os-release or extension policy is not its base's" >&2; exit 1
    }
    base=$(initrd {{ TEST_IMAGE }})
    ours=$(initrd {{ WORKSTATION_IMAGE }})
    [[ -n $base ]] || {
        echo "found no files in the list of the base's initramfs: has lsinitrd changed how it prints them?" >&2; exit 1
    }
    lost=$(comm -23 <(echo "$base") <(echo "$ours"))
    [[ -z $lost ]] || {
        echo "the workstation's initramfs lacks what the base's has: $lost" >&2; exit 1
    }
    echo "ok   the workstation has its base's kernel, modules, os-release & extension policy, & its initramfs all the base's has"
    # else a user's own cache takes over, & a font of a later image never shows, as the folders' times are always the same
    {{ podman }} run --rm --user 1000 {{ WORKSTATION_IMAGE }} bash -c 'export HOME=/tmp/h XDG_CACHE_HOME=/tmp/h
        fonts=$(fc-list | wc -l) && (( fonts )) && [[ ! -e /tmp/h/fontconfig ]]' || {
        echo "the image's font cache is missing or out of date" >&2; exit 1
    }
    echo "ok   the image's font cache is up to date"
    {{ podman }} image inspect -f '{{{{.Size}}' {{ TEST_IMAGE }} {{ WORKSTATION_IMAGE }} | {
        read -r base
        read -r ws
        echo "note size: the base $((base >> 20)) MiB, the workstation $((ws >> 20)) MiB"
    }

# Boot the workstation image built here in a VM & check it over SSH, with sysexts too: RAW CERT TEST for each
[group('for you')]
[positional-arguments]
test-workstation *exts:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    # A sysext has to be refused until its CERT is trusted, & then merge & pass its TEST.
    set -euo pipefail

    # shellcheck source=_vm
    source <({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _vm)

    read -r -d '' booted << 'EOF' || true
    check "no failed units" settled
    check "SELinux enforces" test "$(getenforce)" = Enforcing
    check "the kernel is the base's" test "$(uname -r)" = "$KVER"
    check "& the os-release names it as its SYSEXT_LEVEL" grep -qx "SYSEXT_LEVEL=$KVER" /usr/lib/os-release
    check "it boots to the graphical target" bash -c '[ "$(systemctl get-default)" = graphical.target ] && systemctl is-active graphical.target'
    # GDM's greeter runs as gdm, or as a gdm-greeter user of its own
    greeter() {
        systemctl is-active gdm || return 1
        local pid
        for _ in {1..60}; do
            for pid in $(pgrep -x gnome-shell); do [[ $(ps -o user= -p "$pid") == gdm* ]] && return; done
            sleep 2
        done
        pgrep -a -f 'gdm|gnome|mutter|wayland' | while read -r p _; do ps -o user:20=,args= -p "$p"; done
        journalctl -b -o cat --no-pager -u gdm _COMM=gnome-shell _COMM=gdm-wayland-session | tail -n 30
        return 1
    }
    check "GDM shows its greeter" greeter
    check "fingerprint & FIDO key login are on" bash -c '[ "$(systemctl show -P Result novatron-authselect)" = success ] && authselect current | grep -qx -- "- with-fingerprint" && authselect current | grep -qx -- "- with-pam-u2f"'
    check "the dconf databases are compiled from their keyfiles at boot" bash -c '[ "$(systemctl show -P Result novatron-dconf)" = success ] && journalctl -b -o cat -u novatron-dconf | grep -qx "compiled distro"'
    check "a machine missing them gets them back at boot" bash -c 'authselect disable-feature with-pam-u2f > /dev/null && /usr/libexec/novatron-authselect | grep -qx "enabled with-pam-u2f" && authselect current | grep -qx -- "- with-pam-u2f"'
    dev=$(nmcli -g DEVICE,TYPE device | awk -F: '$2 == "ethernet" { print $1; exit }')
    check "NetworkManager owns the wired link" bash -c "systemctl is-active NetworkManager && [ \"\$(nmcli -g GENERAL.STATE device show '$dev')\" = '100 (connected)' ]"
    check "networkd does not run" bash -c '! systemctl is-active systemd-networkd.service systemd-networkd-resolve-hook.socket systemd-networkd-varlink.socket && ! pgrep -x systemd-networkd'
    check "resolved has NetworkManager's DNS" bash -c "resolvectl dns '$dev' | grep -q '[0-9]' && resolvectl query dl.flathub.org"
    check ".local names are found, by Avahi alone" bash -c 'resolvectl mdns | tee /dev/stderr | grep -q "yes\|resolve" && exit 1; getent hosts "$(hostname).local"'
    check "NetworkManager looks for the login page of a Wi-Fi" bash -c 'n=org.freedesktop.NetworkManager; [ "$(busctl get-property $n "/${n//.//}" $n ConnectivityCheckAvailable)" = "b true" ]'
    change_password() {
        useradd -m changer && echo changer:Old-Word-4k2m | chpasswd &&
            printf '%s\n' Old-Word-4k2m New-Word-9x7q New-Word-9x7q | runuser -u changer -- passwd
    }
    check "a user changes their own password" change_password
    check "monospace has one width, & emoji are in colour" bash -c '[ "$(fc-match -f "%{spacing}" monospace)" = 100 ] && [ "$(fc-match -f "%{color}" emoji)" = True ]'
    check "there are fonts for Japanese, Chinese, Korean, Arabic & Hindi" bash -c 'for l in ja zh-cn zh-tw ko ar hi; do fc-list ":lang=$l" | grep -q . || { echo "none for $l"; exit 1; }; done'
    check "sessions of GTK 4 take accents without IBus" bash -c '/usr/lib/systemd/user-environment-generators/30-systemd-environment-d-generator | grep -qx GTK_IM_MODULE=gtk-im-context-simple'
    check "GNOME's sounds have a way out" bash -c 'ls /usr/lib64/libcanberra-*/libcanberra-pulse.so'
    check "Flatpak can list what its programs open" test -x /usr/bin/update-desktop-database -a -s /usr/share/applications/mimeinfo.cache
    check "oomd watches the sessions, & failed logins lock" bash -c 'systemctl is-active systemd-oomd && authselect current | grep -q with-faillock'
    check "Flathub is a remote" bash -c 'flatpak remotes --system --columns=name | grep -qx flathub'
    check "& Flatpak reads it" bash -c 'flatpak remote-ls --system flathub --app --columns=application | grep -qx org.mozilla.firefox'
    check "FlatPark is a remote too, with its signing key" bash -c 'flatpak remotes --system --columns=name,url | grep -qP "^flatpark\thttps://dl.flatpark.org/" && flatpak remote-ls --system flatpark --app --columns=application | grep -q .'
    check "& filters out Flathub's apps, also for sandboxed stores" bash -c 'grep -q "^deny app/" /usr/share/flatpak/flatpark.filter && ! flatpak remote-ls --system flatpark --app --columns=application | grep -qxF -f <(sed -n "s|^deny app/\(.*\)/\*$|\1|p" /usr/share/flatpak/flatpark.filter) && systemctl start novatron-flatpark.service && grep -q "^deny app/" /var/lib/flatpak/repo/flatpark.filter'
    check "flatpak-preinstall waits for a preinstall file" bash -c '[ "$(systemctl show -P ConditionResult novatron-flatpak-preinstall)" = no ]'
    check "& runs flatpak preinstall once there is one" bash -c 'mkdir -p /etc/flatpak/preinstall.d && printf "[Flatpak Preinstall org.example.Absent]\nInstall=false\n" > /etc/flatpak/preinstall.d/t.preinstall && systemctl start novatron-flatpak-preinstall && for _ in {1..60}; do systemctl -q is-active novatron-flatpak-preinstall || break; sleep 1; done; [ "$(systemctl show -P Result novatron-flatpak-preinstall)" = success ] && ! systemctl -q is-active novatron-flatpak-preinstall; rc=$?; rm /etc/flatpak/preinstall.d/t.preinstall; journalctl -b -o cat -u novatron-flatpak-preinstall | tail -n 5; exit $rc'
    check "& the boot does not wait for it" bash -c '[ "$(systemctl show -P Type novatron-flatpak-preinstall)" = exec ]'
    check "fwupd finds the boot partition" bash -c 'systemctl -q is-enabled fwupd-refresh.timer && fwupdtool esp-list | tee /dev/stderr | grep -q "/EFI/systemd/"'
    check "GNOME's defaults are novatron's" bash -c '[ "$(GSETTINGS_BACKEND=memory gsettings get org.gnome.mutter center-new-windows)" = true ]'
    check "only signed sysexts merge" grep -qx 'ImagePolicy=root=signed+absent:usr=signed+absent' /usr/lib/systemd/sysext.conf.d/60-signed.conf
    check "& confexts" grep -qx 'ImagePolicy=root=signed+absent' /usr/lib/systemd/confext.conf.d/60-signed.conf
    check "no extension is trusted that the base does not trust" test ! -e /etc/verity.d -a ! -e /run/verity.d
    EOF

    # each image in /var/tmp/ext, with its certificate & its test beside it: one the image already trusts, as what is
    # published, merges at once
    read -r -d '' with_exts << 'EOF' || true
    merged() { test -e "/usr/lib/extension-release.d/extension-release.$1"; }
    trusted() { local c; for c in /usr/lib/verity.d/*.crt; do cmp -s "$c" "$1" && return; done; return 1; }
    # on the greeter's Wayland display, as its user: Nautilus needs a display even for --version
    nautilus_runs() {
        local pid user run sock
        for pid in $(pgrep -x gnome-shell); do user=$(ps -o user= -p "$pid"); [[ $user != gdm* ]] || break; done
        [[ $user == gdm* ]] || return 1
        run=/run/user/$(id -u "$user")
        sock=$(find "$run" -maxdepth 1 -type s -name 'wayland-[0-9]' -printf '%f\n' | head -1)
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$run" WAYLAND_DISPLAY="$sock" DBUS_SESSION_BUS_ADDRESS="unix:path=$run/bus" \
            GSETTINGS_SCHEMA_DIR=/usr/share/workstation-sysext/glib-2.0/schemas nautilus --version | grep -i 'nautilus [0-9]'
    }
    for raw in /var/tmp/ext/*.raw; do
        f=${raw##*/} rel=$(systemd-dissect --image-policy='*' --list "$raw" | grep -m1 'extension-release\.d/extension-release\.')
        name=${rel##*/extension-release.}
        # linked, not copied: /run is small
        mkdir -p /run/extensions && ln -sf "$raw" "/run/extensions/$f"
        systemd-sysext refresh
        if trusted "${raw%.raw}.crt"; then echo "note $name is signed for a certificate the image trusts"; else
            check "$name is refused while its certificate is not trusted" bash -c "! test -e /usr/lib/extension-release.d/extension-release.$name"
        fi
        install -D -m 0644 "${raw%.raw}.crt" "/run/verity.d/${f%.raw}.crt"
        systemd-sysext refresh
        check "& merges once it is" merged "$name"
        check "& passes its test" bash -euo pipefail -x "${raw%.raw}.test"
        [[ $name != workstation ]] || check "Nautilus runs" nautilus_runs
        rm -f "/run/extensions/$f" "/run/verity.d/${f%.raw}.crt"
        systemd-sysext refresh
    done
    check "no failed units after" settled
    EOF

    exts=("$@")
    ((${#exts[@]} % 3 == 0)) || {
        echo "test-workstation: give each RAW with its CERT & TEST" >&2; exit 1
    }
    image=$WORKSTATION_IMAGE port=${PORT:-2222}
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    kver=$(sudo env -u XDG_RUNTIME_DIR podman run --rm "$TEST_IMAGE" ls /usr/lib/modules)
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 16G "$work/disk.raw"
    sudo env -u XDG_RUNTIME_DIR podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$image" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    [[ -O $work/disk.raw ]] || {
        echo "boot: bootc replaced $work/disk.raw" >&2; exit 1
    }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.fd vars=/usr/share/OVMF/OVMF_VARS_4M.fd format=raw
    cp "$vars" "$work/vars"
    qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 4096 -display none -serial "file:$work/console" \
        -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
        -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
        -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
    vm=$!

    up
    checks "KVER=$kver
    $booted"
    ((${#exts[@]})) || exit 0
    run 'mkdir -p /var/tmp/ext'
    for ((i = 0; i < ${#exts[@]}; i += 3)); do
        f=${exts[i]##*/}
        run "cat > /var/tmp/ext/$f" < "${exts[i]}"
        run "cat > /var/tmp/ext/${f%.raw}.crt" < "${exts[i + 1]}"
        run "cat > /var/tmp/ext/${f%.raw}.test" < "${exts[i + 2]}"
    done
    checks "$with_exts"

# Build & test a sysext: `just ext build bench`, `just ext test bench`. More: `just ext --list`
[group('for you')]
[no-cd]
ext *args:
    #!/usr/bin/env bash
    set -euo pipefail
    # here, as every way of publishing it comes by
    args="{{ args }}"
    [[ " $args " != *" publish "* || ! -e extensions/nvidia ]] || {{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _nvidia-key
    from=$({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _actions mkosi)
    exec {{ quote(just_executable()) }} -f "$from/mkosi/justfile" -d . {{ args }}

# Merge cockpit & small-base, once both are built, on Fedora's own bootc image, which has less than novatron's: no library may be missing
[group('for you')]
test-small-base:
    #!/usr/bin/env bash
    set -euo pipefail
    arch={{ if arch() == "aarch64" { "arm64" } else { "x86-64" } }} images=()
    for n in cockpit small-base; do
        f=$PWD/output/$n-$arch/$n.raw
        [[ -e $f ]] || {
            echo "it isn't built yet: just ext build $n" >&2; exit 1
        }
        images+=(-v "$f:/images/$n.raw:ro")
    done
    {{ podman }} run -qi --rm --privileged --network=none --pull=newer --tmpfs /run -v /dev:/dev "${images[@]}" \
        -v "$PWD/extensions/small-base/test:/test:ro" quay.io/fedora/fedora-bootc:{{ version }} bash -euo pipefail -s << 'EOF'
    fail() { echo "FAIL $*" >&2; exit 1; }
    for n in cockpit small-base; do
        in=$(mktemp -d) start=$(sfdisk -qlo Start /images/$n.raw | sed -n 2p)
        mount -t erofs -o "ro,loop,offset=$((start * 512))" /images/$n.raw "$in"
        (cd "$in" && find . ! -type d -printf '/%P\n') > /tmp/$n
        umount "$in"
    done
    ln -s /tmp/small-base /files # as its test has it
    hidden=$(while read -r f; do [[ ! -e $f && ! -L $f ]] || echo "$f"; done < /files)
    [[ -z $hidden ]] || echo "note: Fedora's image has these by now, & small-base hides them: $hidden"

    mkdir /run/extensions && ln -s /images/*.raw /run/extensions
    mount --make-rshared /
    systemd-sysext merge --no-reload --mutable=no --image-policy='*' > /tmp/log 2>&1 || { cat /tmp/log; fail "they don't merge"; }
    missing=$(cat /tmp/{cockpit,small-base} | while read -r f; do ldd "$f" 2> /dev/null | grep 'not found' | sed "s|^|$f:|" || true; done)
    [[ -z $missing ]] || fail "libraries are missing. Add their packages to small-base: $missing"
    bash -euo pipefail -x /test > /tmp/log 2>&1 < /dev/null || { cat /tmp/log; fail "the test of small-base"; }
    for f in /usr/bin/qemu-system-*; do "$f" --version | head -1; done
    # a guest's TPM, made with both: swtpm_setup is in cockpit, & starts swtpm
    swtpm_setup --tpm2 --tpm-state "$(mktemp -d)" --config <(:) > /tmp/log 2>&1 || { cat /tmp/log; fail "swtpm"; }
    echo "ok   cockpit & small-base work on Fedora's own bootc image"
    EOF

# What the published nvidia sysext is made of, as a version: its files, & the certificates & key that machines trust it by
[group('only CI')]
nvidia-version:
    @git rev-parse HEAD:nvidia/{mok.crt,extensions/{mkosi.conf,nvidia/{mkosi.conf,mkosi.extra,Containerfile}}} \
        HEAD:fedora/system-files/usr/lib/verity.d/novatron-ext.crt HEAD:cosign.pub | sha256sum | cut -c1-12

# Build or test the nvidia sysext on the workstation built here: `just nvidia build`, `just nvidia test`
[group('for you')]
nvidia command:
    version=$({{ just_executable() }} nvidia-version) && cd nvidia && sudo env -u XDG_RUNTIME_DIR ACTIONS="${ACTIONS:-}" \
        EXT_BASE={{ WORKSTATION_IMAGE }} EXT_VERSION="$version" {{ just_executable() }} ext {{ command }} nvidia

# Stop if a test key signed the driver's modules, as Secure Boot refuses those
_nvidia-key:
    #!/usr/bin/env bash
    set -euo pipefail
    cd nvidia
    files=$({{ just_executable() }} ext show nvidia)
    if grep TEST-KEY <<< "$files"; then
        echo "a test key signed the driver's modules: don't publish it" >&2; exit 1
    fi

# Fetch the published nvidia sysext to output/nvidia.raw, if it is of this version & for this image's kernel
[group('only CI')]
nvidia-fetch:
    #!/usr/bin/env bash
    # The image built here fetches it, so one a machine wouldn't take, such as an unsigned one, is an error
    set -euo pipefail
    mkdir -p output && rm -f output/nvidia.raw
    {{ podman }} run --rm -i --security-opt label=disable -v "$PWD/output:/output" -e repo={{ sysexts }}/nvidia \
        -e version="$({{ just_executable() }} nvidia-version)" {{ TEST_IMAGE }} bash -euo pipefail -s << 'EOF'
    image=docker://$repo:$(ls /usr/lib/modules)
    if ! manifest=$(skopeo inspect --raw "$image" 2>&1); then
        grep 'manifest unknown' <<< "$manifest" || { echo "$manifest" >&2; exit 1; }
    elif [[ $(jq -r '.annotations["org.opencontainers.image.version"]' <<< "$manifest") == "$version" ]]; then
        skopeo copy -q "$image" dir:/tmp/image
        mv "/tmp/image/$(jq -r '.layers[0].digest | ltrimstr("sha256:")' /tmp/image/manifest.json)" /output/nvidia.raw
        echo "fetched $image, which is of this version, $version"
        exit
    fi
    echo "$image is not published as version $version yet: build it"
    EOF

# Boot a sysext built here in a VM of the published image & check it: cockpit, homebrew, workstation, wireshark or nvidia
[group('for you')]
boot name:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    set -euo pipefail

    # shellcheck source=_vm
    source <({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} _vm)

    read -r -d '' cockpit_runtime << 'EOF' || true
    check "no failed units before" settled
    check "it merges at runtime" bash -c 'systemd-sysext refresh && test -e /usr/lib/extension-release.d/extension-release.cockpit'
    check "cockpit.socket starts & Cockpit answers" bash -c 'systemctl start cockpit.socket && curl -sfk https://localhost:9090/ | grep -qi cockpit'
    EOF

    read -r -d '' cockpit_at_boot << 'EOF' || true
    login() {
        curl -sk -o /dev/null -w '%{http_code}' -u "$1:$2" https://localhost:9090/cockpit/login
    }
    # for the checks' own shells
    export -f login
    check "no failed units" settled
    check "the sysext merged in the initramfs" bash -c 'journalctl -b -o cat -u systemd-sysext-sysroot.service | grep -q cockpit && test -e /usr/lib/extension-release.d/extension-release.cockpit'
    check "cockpit.socket is active from the start" systemctl is-active cockpit.socket
    check "Cockpit answers on 9090 with its login page" bash -c '[ "$(curl -sk -o /tmp/page -w "%{http_code}" https://localhost:9090/)" = 200 ] && grep -qi cockpit /tmp/page'
    check "the machined & nftables pages are there" test -s /usr/share/cockpit/machined/manifest.json -a -s /usr/share/cockpit/nftables/manifest.json
    useradd -m -G wheel tester
    echo 'tester:Cockpit-test-1' | chpasswd
    echo 'root:Cockpit-test-1' | chpasswd
    check "Cockpit logs a user in, through PAM" bash -c 'code=$(login tester Cockpit-test-1); echo "$code"; [ "$code" = 200 ] || { journalctl -b --no-pager -o cat -t cockpit-session -t cockpit-ws -u "cockpit*" | tail -n 20; ausearch -m avc -ts recent 2> /dev/null | tail -n 20; journalctl -b --no-pager -o cat -k -g avc | tail -n 10; false; }'
    check "& not with a wrong password" bash -c '[ "$(login tester wrong)" != 200 ]'
    check "& refuses root" bash -c 'code=$(login root Cockpit-test-1); echo "$code"; [ "$code" != 200 ]'
    check "Cockpit runs confined, & the session in its user's context" bash -c 'ps -eZ | tee /dev/stderr | grep -E "cockpit_ws_t.* cockpit-ws$" > /dev/null && ! ps -eZ | grep -E "cockpit-(ws|session)$" | grep -q unconfined_service_t'
    check "the novatron firewall drops what it does not let in, & 9090 is not let in" bash -c 'nft list chain inet novatron input | grep -q "policy drop;" && ! nft list table inet novatron | grep -q 9090'
    mkdir -p /etc/nftables
    printf '%s\n' 'table inet cockpit_nftables' 'delete table inet cockpit_nftables' \
        'table inet cockpit_nftables {' '    chain input {' '        type filter hook input priority filter; policy accept;' \
        '        tcp dport 9090 accept' '    }' '}' \
        > /etc/nftables/cockpit-nftables.nft
    check "cockpit-nftables loads its table beside novatron's" bash -c 'systemctl start cockpit-nftables || { journalctl -b --no-pager -o cat -u cockpit-nftables | tail -n 20; journalctl -b --no-pager -o cat -k -g avc | tail -n 10; false; }; nft list table inet cockpit_nftables && nft list chain inet novatron input | grep -q "policy drop;"'
    check "& a reload of the novatron firewall leaves it" bash -c 'systemctl reload novatron-firewall && nft list table inet cockpit_nftables > /dev/null && systemctl reload cockpit-nftables && nft list chain inet novatron input | grep -q "policy drop;"'
    EOF

    read -r -d '' homebrew_runtime << 'EOF' || true
    check "no failed units before" settled
    check "it merges at runtime, & Homebrew is in place when the refresh returns" bash -c 'systemd-sysext refresh && test -e /usr/lib/extension-release.d/extension-release.homebrew && [ "$(cd / && runuser -u linuxbrew -- git -C /home/linuxbrew/.linuxbrew/Homebrew rev-parse HEAD)" = "$COMMIT" ]'
    check "homebrew-setup made its user & prefix" bash -c '[ "$(systemctl show -P Result homebrew-setup)" = success ] && [ "$(stat -c "%U %G %a" /home/linuxbrew/.linuxbrew)" = "linuxbrew linuxbrew 755" ]'
    useradd -m tester
    check "brew runs for a user, from a login shell" bash -c 'runuser -l tester -c "brew --version" | grep "^Homebrew "'
    check "& as linuxbrew" bash -c 'cd / && runuser -u linuxbrew -- /home/linuxbrew/.linuxbrew/bin/brew --version | grep "^Homebrew "'
    check "root's brew updates it, as linuxbrew" bash -c 'cd /root && /usr/bin/brew update'
    # with a brew that says who runs it
    check "root's lookups run as linuxbrew too" bash -c 'b=/home/linuxbrew/.linuxbrew/bin/brew; mv $b $b.real && printf "#!/bin/sh\nid -un\n" | install -m 0755 /dev/stdin $b; out=$(cd / && /usr/bin/brew list); mv -f $b.real $b; echo "$out"; [ "$out" = linuxbrew ]'
    printf '%s\n' 'brew "hello"' > /etc/Brewfile
    mkdir -p /etc/stowah
    printf '%s\n' '[brew.tools]' 'file = "/etc/Brewfile"' 'user = "linuxbrew"' > /etc/stowah/config.toml
    check "stowah installs a formula" stowah sync
    check "every user finds it, after the system's tools" bash -c 'runuser -l tester -c "command -v hello && hello" | tee /dev/stderr | grep -qx "Hello, world!" && runuser -l tester -c "echo \$PATH" | grep -q ":/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin$"'
    check "& root, from a login shell, as run0 --via-shell gives it" bash -c 'bash -lc "hello" | grep -qx "Hello, world!"'
    check "it was poured from a bottle" bash -c 'cd / && runuser -u linuxbrew -- /home/linuxbrew/.linuxbrew/bin/brew info --json=v2 hello | grep -q "\"poured_from_bottle\": *true"'
    check "a user looks things up from linuxbrew's index, with no lock of the prefix" bash -c 'out=$(runuser -l tester -c "cd ~ && brew search hello && brew list && brew desc hello && brew outdated" 2>&1); echo "$out" >&2; ! grep -q "Permission denied" <<< "$out" && grep -qx hello <<< "$out"'
    check "no failed units after" settled
    EOF

    read -r -d '' homebrew_at_boot << 'EOF' || true
    check "no failed units" settled
    check "the sysext merged in the initramfs" bash -c 'journalctl -b -o cat -u systemd-sysext-sysroot.service | grep -q homebrew && test -e /usr/lib/extension-release.d/extension-release.homebrew'
    check "homebrew-setup leaves the Homebrew already in place" bash -c '[ "$(systemctl show -P Result homebrew-setup)" = success ] && ! journalctl -b -o cat -u homebrew-setup | grep "^Homebrew .* is in " && cd / && runuser -u linuxbrew -- git -C /home/linuxbrew/.linuxbrew/Homebrew describe --tags'
    check "brew & what it installed still run" bash -c 'runuser -l tester -c "brew --version && hello" | grep -qx "Hello, world!"'
    # as on a machine that had Homebrew before: a login user's, & no linuxbrew
    systemd-sysext unmerge && userdel linuxbrew
    systemd-tmpfiles --create - <<< 'Z /var/home/linuxbrew - tester tester -'
    check "with a login user's Homebrew there already, a merge makes linuxbrew" bash -c 'systemd-sysext refresh && id linuxbrew'
    check "& gives it all of that Homebrew" bash -c '[ "$(find /var/home/linuxbrew -printf "%u\n" | sort -u | tee /dev/stderr)" = linuxbrew ]'
    check "so brew can change it" bash -c 'cd / && /usr/bin/brew uninstall hello'
    check "no failed units after" settled
    EOF

    name="{{ name }}" port=${PORT:-2222} web=${WEB_PORT:-9092}
    just=("{{ just_executable() }}" -f "{{ justfile() }}") podman="{{ podman }}"
    case $name in
        cockpit) from="{{ image }}" runtime=$cockpit_runtime at_boot=$cockpit_at_boot ;;
        homebrew) from="{{ image }}" runtime=$homebrew_runtime at_boot=$homebrew_at_boot ;;
        workstation | wireshark) from="{{ workstation }}" ;;
        nvidia) from="{{ workstation }}" && cd nvidia ;;
        *)
            echo "boot: cockpit, homebrew, workstation, wireshark or nvidia, not $name" >&2; exit 1
            ;;
    esac
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX) tested=localhost/boot-$name
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        $podman rmi -f "$tested" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    # a copy of it, signed with a key made for this
    mkdir "$work/output" && cp -R "output/$name-x86-64" "$work/output/"
    (cd "$work" && "${just[@]}" ext keygen > /dev/null && "${just[@]}" ext sign "$name")
    raw=$(echo "$work"/output/*/*.raw) cert=$work/keys/extension.crt

    # the published image without its UKI, which starts that image alone, as this one is changed
    printf '%s\n' "FROM $from:{{ version }}" 'RUN rm -rf /boot/EFI' > "$work/Containerfile"
    # trusting that key, in the initramfs too, as a machine's image adds its own. test-workstation adds it at runtime
    [[ $from == "{{ workstation }}" ]] || printf '%s\n' 'COPY keys/extension.crt /usr/lib/verity.d/test.crt' \
        'RUN kver=$(ls /usr/lib/modules) && dracut --force --no-hostonly --kver "$kver" "/usr/lib/modules/$kver/initramfs.img"' >> "$work/Containerfile"
    $podman build -q --pull=newer --cap-add=all --device /dev/fuse --security-opt label=disable -t "$tested" "$work" > /dev/null
    if [[ $from == "{{ workstation }}" ]]; then
        TEST_IMAGE=$tested WORKSTATION_IMAGE=$tested "${just[@]}" test-workstation "$raw" "$cert" "$PWD/extensions/$name/test"
        # it has passed its test, which `just ext publish` asks for: where the MOK is, CI runs it here alone
        [[ $name != nvidia ]] || sudo touch "output/$name-x86-64/tested"
        exit
    fi

    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 10G "$work/disk.raw"
    $podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$tested" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    [[ -O $work/disk.raw ]] || {
        echo "boot: bootc replaced $work/disk.raw" >&2; exit 1
    }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.fd vars=/usr/share/OVMF/OVMF_VARS_4M.fd format=raw
    cp "$vars" "$work/vars"
    start() {
        qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 2048 -display none -serial "file:$work/console" \
            -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
            -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
            -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22,hostfwd=tcp:127.0.0.1:$web-:9090" &
        vm=$!
        up
    }
    commit=$(sed -n 's/^ARG BREW_COMMIT=//p' extensions/homebrew/Containerfile)
    # from outside the machine, through its firewall
    reach() { [[ $(curl -sk -m 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$web/" || true) == 200 ]]; }
    start
    run "mkdir -p /var/lib/extensions && cat > /var/lib/extensions/$name.raw" < "$raw"
    checks "export COMMIT=$commit
    $runtime"
    run systemctl poweroff || true
    wait "$vm"
    start
    checks "export COMMIT=$commit
    $at_boot"
    [[ $name == cockpit ]] || exit 0
    if reach; then
        echo "FAIL Cockpit is reachable from outside before a machine's rule lets it in" >&2; exit 1
    fi
    echo "ok   from outside, the novatron firewall keeps 9090 shut, though cockpit-nftables' table accepts it"
    run 'mkdir -p /etc/novatron/firewall.d && echo "add rule inet novatron machine tcp dport 9090 accept" > /etc/novatron/firewall.d/cockpit.nft && systemctl reload novatron-firewall'
    reach || {
        echo "FAIL a machine's rule in /etc/novatron/firewall.d does not let Cockpit in" >&2; exit 1
    }
    echo "ok   a machine's rule in /etc/novatron/firewall.d lets Cockpit in from outside"

# Push the sealed image NAME, not signed yet, as COMMIT's for ARCH. `publish` takes it by its digest, which goes to output/digests
[group('only CI')]
push name commit arch:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    set -euo pipefail
    # only with a UKI the key of nvidia/mok.crt signed, never a test key's
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    read -r built repo <<< "$uki"
    {{ podman }} run --rm -v "$PWD/nvidia/mok.crt:/cert.pem:ro" --security-opt label=disable "${built%:*}:{{ sealed_tag }}" bash -euo pipefail -c '
        dnf -yq install sbsigntools > /dev/null
        set -- /boot/EFI/Linux/*.efi
        (( $# == 1 )) && sbverify --cert /cert.pem "$1"'
    mkdir -p output/digests
    {{ podman }} push --digestfile "output/digests/{{ name }}-{{ arch }}" "${built%:*}:{{ sealed_tag }}" "$repo:{{ version }}-{{ commit }}-{{ arch }}"

# Sign COMMIT's image NAME, both architectures as in output/digests, with KEY. Then move the tag VERSION to it, & name it VERSION-YYYYMMDD too
[group('only CI')]
publish name commit key:
    #!/usr/bin/env bash
    set -euo pipefail
    read -r _ repo <<< "$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})"
    conf=$(mktemp -d) list=localhost/${repo##*/}-list
    trap 'rm -rf "$conf"' EXIT
    podman manifest rm "$list" 2> /dev/null || true
    podman manifest create "$list"
    for arch in amd64 arm64; do
        # the digest says what was tested, as anyone who may push can move a tag. If one is missing, all stops before 45 moves
        digest=$(< "output/digests/{{ name }}-$arch") tag=$repo:{{ version }}-{{ commit }}-$arch
        now=$(skopeo inspect --raw "docker://$tag" | sha256sum | cut -d' ' -f1)
        [[ $digest == "sha256:$now" ]] || {
            echo "$tag is no longer what this build pushed, so nothing is published: a later run built this commit again, which then is the one to publish, or somebody else moved the tag" >&2; exit 1
        }
        podman manifest add "$list" "docker://$repo@$digest"
    done
    staged=docker://$repo:{{ version }}-staged
    podman manifest push --all --digestfile "$conf/digest" "$list" "$staged"
    pushed=docker://$repo@$(< "$conf/digest")
    : > "$conf/pass"
    printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' "$repo" > "$conf/r.yaml"
    skopeo --registries.d "$conf" copy --all --sign-by-sigstore-private-key "{{ key }}" --sign-passphrase-file "$conf/pass" \
        --sign-identity "$repo:{{ version }}" "$pushed" "$staged"
    # only if the machines' key takes the signature
    jq -n --arg repo "$repo" --arg key "$PWD/cosign.pub" '{default: [{type: "reject"}], transports: {docker: {($repo): [
        {type: "sigstoreSigned", keyPath: $key, signedIdentity: {type: "matchRepository"}}]}}}' > "$conf/policy.json"
    skopeo --policy "$conf/policy.json" --registries.d "$conf" copy --all "$pushed" "docker://$repo:{{ version }}"
    # by its day too, to go back to: no machine follows it
    skopeo copy --all "$pushed" "docker://$repo:{{ version }}-$(date +%Y%m%d)"

# Try `publish` & what stops an old commit, with a registry on this computer & a key made for it: takes seconds
[group('for you')]
test-publish:
    #!/usr/bin/env bash
    set -euo pipefail
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" publish.XXXXXX) registry=""
    cleanup() {
        [[ -z $registry ]] || podman rm -f "$registry" > /dev/null
        podman manifest rm localhost/server-list > /dev/null 2>&1 || true
        podman rmi -f localhost/test-publish-{good,other}-{amd64,arm64} > /dev/null 2>&1 || true
        rm -rf "${work:?}"
    }
    trap cleanup EXIT
    fail() {
        echo "FAIL $*" >&2
        cat "$work/log" >&2
        exit 1
    }
    registry=$(podman run -d --rm -p 127.0.0.1::5000 docker.io/library/registry:2)
    REGISTRY=$(podman port "$registry" 5000)
    export REGISTRY CONTAINERS_REGISTRIES_CONF=$work/registries.conf
    printf '[[registry]]\nlocation = "%s"\ninsecure = true\n' "$REGISTRY" > "$work/registries.conf"
    # Ubuntu's skopeo doesn't know that variable, only the file in the home folder
    install -Dm644 "$work/registries.conf" "$work/home/.config/containers/registries.conf"
    install -Dm755 /dev/stdin "$work/bin/skopeo" <<< $'#!/bin/sh\n'"HOME='$work/home' exec '$(command -v skopeo)' \"\$@\""
    PATH=$work/bin:$PATH
    repo=$REGISTRY/novatron/fedora/server

    # this justfile in a repository of its own, whose cosign.pub is the test's
    mkdir -p "$work/repo/output/digests" && cp justfile "$work/repo/" && cd "$work/repo"
    : > ../pass
    skopeo generate-sigstore-key --output-prefix key --passphrase-file ../pass > /dev/null
    mv key.pub cosign.pub
    just=("{{ just_executable() }}" -f "$work/repo/justfile")
    for what in good other; do
        for arch in amd64 arm64; do
            printf 'FROM scratch\nLABEL what=%s\n' "$what" | podman build -q --platform "linux/$arch" -t "localhost/test-publish-$what-$arch" - > /dev/null
        done
    done
    # push WHAT ARCH [OPTION...]: as commit abc's
    push() { podman push -q "${@:3}" "localhost/test-publish-$1-$2" "$repo:{{ version }}-abc-$2"; }
    for arch in amd64 arm64; do push good "$arch" --digestfile "output/digests/fedora-$arch"; done
    published() { skopeo inspect --raw "docker://$repo:{{ version }}" | jq -r '.manifests[] | "\(.platform.architecture) \(.digest)"' | sort; }
    good=$(for arch in amd64 arm64; do echo "$arch $(< "output/digests/fedora-$arch")"; done)

    # refused WHAT: publishing fails, & the tag stays as it is
    refused() {
        ! "${just[@]}" publish fedora abc key.private > ../log 2>&1 || fail "it published $1"
        [[ $(skopeo list-tags "docker://$repo" | jq '.Tags | index("{{ version }}")') == null ]] || fail "$1 moved the tag {{ version }}"
        echo "ok   $1 stops it"
    }
    mv output/digests/fedora-arm64 ..
    refused "a missing architecture"
    mv ../fedora-arm64 output/digests/
    push other amd64
    refused "another image at the tag of one it built"
    push good amd64
    "${just[@]}" publish fedora abc key.private > ../log 2>&1 || fail "it doesn't publish what was built"
    [[ $(published) == "$good" ]] || fail "it published $(published), not $good"
    echo "ok   it publishes both architectures as they were built, signed"

    git init -q -b main && git remote add origin .
    commit() { mkdir -p extensions && date +%N > "$1" && git add "$1" && git -c user.name=test -c user.email=test commit -qm test; }
    commit justfile-notes
    old=$(git rev-parse HEAD)
    commit extensions/notes
    [[ -z $("${just[@]}" _newer "$old") ]] || fail "a later commit to the sysexts alone keeps an image from being published"
    echo "ok   a later commit to the sysexts alone doesn't stop a commit"
    commit justfile-notes
    REGISTRY_KEY=x "${just[@]}" ci-publish "$old" > ../log 2>&1 || fail "an old commit turns the run red"
    grep -q "::notice::not published" ../log || fail "an old commit isn't stopped"
    echo "ok   an old commit ends calmly, & isn't published"

# Tell the workflow to build no image, with skip=true, if a pull request is for documents, lint or sysexts alone
[group('only CI')]
ci-scope:
    #!/usr/bin/env bash
    set -euo pipefail
    # a pull request is checked out merged into main, so its changes are those since the commit before
    if git diff --quiet HEAD^ HEAD -- . ':!README.md' ':!LICENSE' ':!docs' ':!renovate.json' \
        ':!lint' ':!.githooks' ':!.editorconfig' ':!extensions' ':!.github/workflows/sysexts.yaml'; then
        echo "skip=true" | tee -a "$GITHUB_OUTPUT"
    fi

# Install the QEMU that the tests boot VMs with, on a runner. Only those for amd64 have KVM
[group('only CI')]
ci-qemu:
    #!/usr/bin/env bash
    set -euo pipefail
    case $(uname -m) in
        x86_64) packages=(ovmf qemu-system-x86) ;;
        aarch64) packages=(ipxe-qemu qemu-efi-aarch64 qemu-system-arm) ;;
    esac
    sudo apt-get -qq update
    sudo apt-get -qq install -y --no-install-recommends "${packages[@]}" > /dev/null
    [[ $(uname -m) != x86_64 ]] || sudo chmod 666 /dev/kvm

# Boot every sysext that `boot` can, but nvidia
[group('only CI')]
ci-boot: (boot "cockpit") (boot "homebrew") (boot "workstation") (boot "wireshark")

# Only boot the nvidia sysext for this build's kernel, if one that is made of the same is published, or tell the workflow to build it
[group('only CI')]
ci-nvidia-fetch: nvidia-fetch
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -e output/nvidia.raw ]]; then
        {{ quote(just_executable()) }} test-workstation output/nvidia.raw keys/extension.crt nvidia/extensions/nvidia/test
        mkdir -p nvidia/output && touch nvidia/output/published
    else
        echo "build=true" >> "$GITHUB_OUTPUT"
    fi

# Build the nvidia sysext, its modules signed with MOK_PRIVATE_KEY (base64) if that is set
[group('only CI')]
ci-nvidia-build:
    #!/usr/bin/env bash
    set -euo pipefail
    trap 'rm -f nvidia/mok.key' EXIT
    [[ -z $MOK_PRIVATE_KEY ]] || (umask 077 && base64 -d <<< "$MOK_PRIVATE_KEY" > nvidia/mok.key)
    {{ quote(just_executable()) }} nvidia build

# Test the nvidia sysext on this runner, which runs what is in it, as root. A test key signed its modules, so publishing must refuse it
[group('only CI')]
ci-nvidia-test: (nvidia "test")
    cd nvidia && ! {{ quote(just_executable()) }} ext publish nvidia 2> ../output/refused
    grep "a test key signed" output/refused

# Build a machine's confext, as a sealed install gets one, signed with a key made for this
[group('only CI')]
ci-confext:
    cd tests && {{ quote(just_executable()) }} ext keygen
    cd tests && {{ quote(just_executable()) }} ext build test-user
    cd tests && {{ quote(just_executable()) }} ext sign test-user

# Seal both images built here, & on ARCH amd64 boot each with Secure Boot & the confext: the arm64 runners have no KVM
[group('only CI')]
ci-sealed arch:
    #!/usr/bin/env bash
    set -euo pipefail
    # main has both keys, a pull request neither
    [[ ${MOK_PRIVATE_KEY:+x} == "${PCR_PRIVATE_KEY:+x}" ]] || {
        echo "only one of MOK_PRIVATE_KEY & PCR_PRIVATE_KEY is set: both belong in the environment publish" >&2; exit 1
    }
    arch="{{ arch }}"
    for name in workstation fedora; do
        {{ quote(just_executable()) }} seal-uki "$name" "$RUNNER_TEMP/uki-$name"
        [[ $arch != amd64 ]] || {{ quote(just_executable()) }} test-uki "$name" "$RUNNER_TEMP/uki-$name/mok.der" \
            tests/output/test-user-x86-64/test-user.raw tests/keys/extension.crt
    done

# From now on podman takes none of novatron's images without its signature. Not on your own computer: it replaces podman's rules
[group('only CI')]
trust:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ ${CI:-} ]] || {
        echo "only for GitHub's machine" >&2; exit 1
    }
    jq -n --arg key "$PWD/cosign.pub" '{default: [{type: "insecureAcceptAnything"}], transports: {docker: {"ghcr.io/defrostediceman/novatron":
        [{type: "sigstoreSigned", keyPath: $key, signedIdentity: {type: "matchRepository"}}]}}}' | sudo install -Dm644 /dev/stdin /etc/containers/policy.json
    sudo install -Dm644 -t /etc/containers/registries.d fedora/system-files/usr/share/containers/registries.d/novatron.yaml

# Look that podman here, yours & root's, refuses an unsigned image under novatron's name. A registry on this computer stands in for ghcr.io
[group('only CI')]
test-trust:
    #!/usr/bin/env bash
    set -euo pipefail
    conf=$(mktemp) registry=$(podman run -d --rm -p 127.0.0.1::5000 docker.io/library/registry:2)
    trap 'podman rm -f "$registry" > /dev/null; rm -f "$conf"' EXIT
    here=$(podman port "$registry" 5000)
    printf '[[registry]]\nprefix = "ghcr.io/defrostediceman/novatron"\nlocation = "%s"\ninsecure = true\n' "$here" > "$conf"
    image=$(printf 'FROM scratch\nLABEL unsigned=yes\n' | podman build -q -)
    podman push -q --tls-verify=false "$image" "$here/unsigned"
    podman rmi "$image" > /dev/null
    for podman in podman "{{ podman }}"; do
        ! said=$($podman --registries-conf "$conf" pull -q ghcr.io/defrostediceman/novatron/unsigned 2>&1) || {
            echo "$podman took an unsigned image as novatron's" >&2; exit 1
        }
        # not for another reason, such as a registry that doesn't answer
        grep -q "signature was required" <<< "$said" || {
            echo "$said" >&2; exit 1
        }
    done
    echo "ok   podman refuses an unsigned image under novatron's name"

# Log in to the registry with TOKEN, & put EXTENSION_KEY & REGISTRY_KEY where publishing looks for them
[group('only CI')]
ci-keys:
    #!/usr/bin/env bash
    set -euo pipefail
    podman login ghcr.io -u "$GITHUB_ACTOR" --password-stdin <<< "$TOKEN"
    umask 077
    printf '%s\n' "$EXTENSION_KEY" > keys/extension.key
    printf '%s\n' "$REGISTRY_KEY" > keys/registry.key

# The commits on main after COMMIT that the workflow Build runs for too: not those to the sysexts alone, as there
_newer commit:
    @git fetch -q origin main
    @git rev-list "{{ commit }}..FETCH_HEAD" -- . ':!extensions' ':!.github/workflows/sysexts.yaml'

# Publish the nvidia sysext, if it was built, & then COMMIT's images, with the keys that `ci-keys` takes
[group('only CI')]
ci-publish commit:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ -n $REGISTRY_KEY ]] || {
        echo "::warning::not published: the SIGNING_PRIVATE_KEY secret is not set"; exit 0
    }
    # Else an old run that is started again takes every machine back. Not an error, as a run that had to wait finds newer ones too
    newer=$({{ quote(just_executable()) }} _newer "{{ commit }}")
    [[ -z $newer ]] || {
        echo "::notice::not published: main has newer commits, & their own run publishes"; exit 0
    }
    {{ quote(just_executable()) }} ci-keys
    umask 077
    # the nvidia sysext first, so a machine never updates to a kernel with no driver
    if [[ ! -e nvidia/output/published ]]; then
        version=$({{ quote(just_executable()) }} nvidia-version)
        (cd nvidia && EXT_VERSION=$version {{ quote(just_executable()) }} ext publish nvidia)
    fi
    {{ quote(just_executable()) }} publish workstation "{{ commit }}" keys/registry.key
    {{ quote(just_executable()) }} publish fedora "{{ commit }}" keys/registry.key

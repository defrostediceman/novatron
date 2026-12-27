# shellcheck shell=bash disable=SC2034
# What every set of checks starts with, on the machine itself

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
    local failed
    mapfile -t failed < <(systemctl --failed --no-legend --plain | cut -d' ' -f1)
    [[ -n ${failed[*]} ]] || return 0
    systemctl status --no-pager --lines=30 "${failed[@]}"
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

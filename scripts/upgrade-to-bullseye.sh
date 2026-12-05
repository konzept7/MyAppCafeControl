#!/bin/bash

# Upgrades a 32-bit Raspberry Pi OS Buster box to Bullseye in place.
#
# Run it by hand over the secure tunnel, one box at a time, in a closed window.
# It is NOT a once script: it restarts Docker, needs a reboot and must never run
# unattended from cron.
#
# Usage: upgrade-to-bullseye.sh <check|prepare|stage1|stage2|post|finish|status>
#
#   check    read-only pre-flight, changes nothing
#   prepare  backup, remove the pi crontab, stop the stack, hold nodejs
#   stage1   bring Buster fully up to date (detached, poll with 'status')
#   stage2   switch apt to Bullseye and upgrade (detached, poll with 'status')
#   post     reinstall the pip tools, fix the dhcpcd override, verify;
#            ends with "safe to reboot" - reboot by hand with 'sudo reboot'
#   finish   after the reboot: restore the crontab, start the stack
#   status   show whether a detached stage is running and tail its log
#
# The two apt runs are detached with systemd-run because a dropped tunnel kills
# a foreground apt halfway through dpkg. Every subcommand can be re-run.
# The script never reboots and never runs 'apt autoremove' (that could remove
# Buster libraries the self-built localproxy links against).
#
# Known Bullseye pitfalls handled here:
# - python3 goes 3.7 -> 3.9, so the pip-installed docker-compose and aws cli
#   must be reinstalled
# - raspi-config's "wait for network" drop-in starts dhcpcd from
#   /usr/lib/dhcpcd5/dhcpcd, which Bullseye no longer ships. Without the fix the
#   box boots without network and needs physical access.

set -u

control=/home/pi/srv/MyAppCafeControl
workdir=/home/pi/upgrade
unit_prefix=mac-os-upgrade
script=$(readlink -f "$0")
min_free_kb=$((2 * 1024 * 1024))
# packages whose removal would take the box offline or break the kiosk
critical_packages="nodejs docker-ce containerd.io openssh-server dhcpcd5 chromium-browser lightdm realvnc-vnc-server"

say() {
    echo "$(date) bullseye-upgrade: $*"
}

die() {
    say "$*"
    exit 1
}

failures=0
ok() {
    echo "  [ OK ] $*"
}
fail() {
    echo "  [FAIL] $*"
    failures=$((failures + 1))
}

env_value() {
    sed -n "s/^$1=//p" "$control/.env" 2>/dev/null | tr -d "\"'\r"
}

codename() {
    [ -r /etc/os-release ] && (. /etc/os-release && echo "${VERSION_CODENAME:-}")
}

require_codename() {
    local current
    current=$(codename)
    for wanted in "$@"; do
        [ "$current" = "$wanted" ] && return 0
    done
    die "OS codename is '${current:-unknown}', expected: $*"
}

require_arch() {
    [ "$(dpkg --print-architecture 2>/dev/null)" = "armhf" ] || die "not an armhf system"
    # Debian armhf packages need ARMv7
    [ "$(uname -m)" != "armv6l" ] || die "armv6l CPU is not supported"
}

unit_active() {
    systemctl is-active --quiet "$unit_prefix-$1"
}

require_no_unit_running() {
    for n in 1 2; do
        unit_active $n && die "$unit_prefix-$n is still running, wait for it (see 'status')"
    done
}

# prints the exit code of the last finished run of a stage, or nothing
stage_result() {
    sed -n 's/^=== finished with exit code \([0-9]*\)$/\1/p' "$workdir/stage$1.log" 2>/dev/null | tail -1
}

require_stage_done() {
    local rc
    rc=$(stage_result "$1")
    [ "$rc" = "0" ] || die "stage$1 has not finished successfully yet (result: '${rc:-not run}')"
}

start_detached() {
    local n=$1 log=$workdir/stage$1.log
    say "starting $unit_prefix-$n, log: $log"
    # --collect unloads the unit after it finished, otherwise a failed run
    # blocks the unit name for the retry
    sudo systemd-run --unit="$unit_prefix-$n" --collect bash "$script" _apt-run "$log" \
        || die "systemd-run failed"
    say "poll with: $script status"
}

sources_files() {
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [ -f "$f" ] && echo "$f"
    done
}

localproxy_bin() {
    echo "$(env_value LOCALPROXY_PATH)/localproxy"
}

# --- detached apt run (started by systemd-run as root) -----------------------

cmd_apt_run() {
    local log=$1
    export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none UCF_FORCE_CONFFOLD=1
    # confold keeps the box's sshd, nginx, lightdm and dhcpcd configs
    local opts=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
    {
        echo "=== started $(date)"
        dpkg --configure -a &&
            apt-get update -o Acquire::Check-Valid-Until=false &&
            apt-get "${opts[@]}" upgrade &&
            apt-get "${opts[@]}" full-upgrade
        echo "=== finished with exit code $?"
    } >>"$log" 2>&1
}

# --- check -------------------------------------------------------------------

cmd_check() {
    require_codename buster
    require_arch
    echo "Pre-flight checks:"

    local free_kb
    free_kb=$(df -Pk / | awk 'NR==2{print $4}')
    if [ "${free_kb:-0}" -ge "$min_free_kb" ]; then
        ok "free space on / is $((free_kb / 1024)) MB"
    else
        fail "free space on / is $((${free_kb:-0} / 1024)) MB, need $((min_free_kb / 1024)) MB (try: docker system prune, sudo apt-get clean)"
    fi

    local lp sp
    lp=$(localproxy_bin)
    sp=$(env_value MYAPPCAFESERVER_PATH)
    [ -f "$control/.env" ] && ok "$control/.env found" || fail "$control/.env missing"
    [ -x "$lp" ] && ok "localproxy at $lp" || fail "localproxy not executable at '$lp' (LOCALPROXY_PATH in .env)"
    [ -d "$sp" ] && ok "server path $sp" || fail "MYAPPCAFESERVER_PATH '$sp' is not a directory"

    if [ -x "$lp" ]; then
        if ldd "$lp" | grep -q "not found"; then
            fail "localproxy has missing libraries: $(ldd "$lp" | grep "not found" | tr -s ' ' | tr '\n' ' ')"
        else
            ok "localproxy libraries resolve"
        fi
    fi

    local nodev
    nodev=$(node -v 2>/dev/null)
    case "$nodev" in
        v14.*) ok "node $nodev" ;;
        *) fail "node version is '$nodev', expected v14" ;;
    esac

    docker version --format '{{.Server.Version}}' >/dev/null 2>&1 && ok "docker $(docker version --format '{{.Server.Version}}')" || fail "docker daemon not reachable"
    docker-compose version --short >/dev/null 2>&1 && ok "docker-compose $(docker-compose version --short)" || fail "docker-compose not working"
    /home/pi/.local/bin/aws --version >/dev/null 2>&1 && ok "$(/home/pi/.local/bin/aws --version 2>&1 | cut -d' ' -f1)" || fail "/home/pi/.local/bin/aws not working"

    for svc in dhcpcd ssh docker myappcafecontrol; do
        systemctl is-enabled --quiet "$svc" 2>/dev/null && ok "$svc enabled" || fail "$svc is not enabled"
    done

    if [ -z "$(sudo dpkg --audit)" ]; then
        ok "dpkg --audit is clean"
    else
        fail "dpkg --audit reports problems, fix with: sudo dpkg --configure -a"
    fi

    local apt_out
    apt_out=$(sudo apt-get update -o Acquire::Check-Valid-Until=false 2>&1)
    if echo "$apt_out" | grep -q '^E:'; then
        fail "apt-get update has errors:"
        echo "$apt_out" | grep '^E:' | sed 's/^/         /'
    else
        ok "apt-get update succeeds"
    fi

    echo
    echo "apt sources:"
    # shellcheck disable=SC2046
    grep -h '^deb' $(sources_files) | sed 's/^/  /'
    echo "packages on hold: $(apt-mark showhold | tr '\n' ' ')"
    echo "kernel: $(uname -r), package $(dpkg-query -W -f='${Version}' raspberrypi-kernel 2>/dev/null)"
    echo

    [ "$failures" -eq 0 ] || die "$failures check(s) failed, do not continue"
    say "all checks passed, next: $script prepare"
}

# --- prepare -----------------------------------------------------------------

cmd_prepare() {
    require_codename buster
    require_arch
    require_no_unit_running
    mkdir -p "$workdir" || die "cannot create $workdir"

    local sp backup
    sp=$(env_value MYAPPCAFESERVER_PATH)
    backup=$workdir/backup-$(hostname).tgz

    say "saving package lists"
    dpkg -l >"$workdir/packages-before.txt"
    # the redirect runs as pi on purpose, pi owns $workdir
    # shellcheck disable=SC2024
    sudo python3 -m pip freeze >"$workdir/pip-system-before.txt" 2>/dev/null
    python3 -m pip freeze --user >"$workdir/pip-user-before.txt" 2>/dev/null

    if [ -f "$backup" ]; then
        say "backup $backup exists, keeping it"
    else
        say "writing $backup"
        local files=()
        for f in /etc/apt /etc/dhcpcd.conf /etc/wpa_supplicant /etc/ssh /etc/nginx /etc/lightdm \
            /etc/systemd/system/dhcpcd.service.d /boot/config.txt /boot/cmdline.txt \
            /home/pi/.Xsession /home/pi/.config/chromium/Default/Preferences \
            "$control/.env" "$control/me.cert.pem" "$control/me.private.key" "$control/root-CA.crt" \
            "$sp/.env"; do
            [ -e "$f" ] && files+=("$f")
        done
        sudo tar czf "$backup" "${files[@]}" || die "backup failed"
        sudo chown pi: "$backup"
    fi

    # the 02:00 / @reboot update restarts the control program, which kills the
    # tunnel this session runs through
    if crontab -l >/dev/null 2>&1; then
        if [ ! -s "$workdir/crontab.bak" ]; then
            crontab -l >"$workdir/crontab.bak"
        fi
        crontab -r
        say "pi crontab saved to $workdir/crontab.bak and removed"
    else
        say "no pi crontab installed"
    fi

    say "stopping the compose stack"
    (cd "$sp" && docker-compose stop) || die "docker-compose stop failed"
    docker ps --format '  still running: {{.Names}}'

    # bullseye's own nodejs is 12, the control program and aws-crt need 14
    sudo apt-mark hold nodejs >/dev/null || die "apt-mark hold nodejs failed"
    say "nodejs is on hold"

    sudo rm -f /etc/apt/sources.list.d/buster-backports.list

    echo
    say "copy the backup off the box now (contains the device key), from your workstation:"
    echo "  scp -P <tunnel-port> pi@localhost:upgrade/$(basename "$backup") ."
    say "next: $script stage1"
}

# --- stage1 ------------------------------------------------------------------

cmd_stage1() {
    require_codename buster
    require_arch
    require_no_unit_running
    [ -s "$workdir/crontab.bak" ] || [ -f "$workdir/packages-before.txt" ] || die "run 'prepare' first"
    if [ "$(stage_result 1)" = "0" ]; then
        say "stage1 already finished, delete $workdir/stage1.log to run it again"
        exit 0
    fi
    start_detached 1
}

# --- stage2 ------------------------------------------------------------------

cmd_stage2() {
    # /etc/os-release switches to bullseye early in stage2; an interrupted run
    # must still be resumable
    require_codename buster bullseye
    require_arch
    require_no_unit_running
    require_stage_done 1
    if [ "$(stage_result 2)" = "0" ]; then
        say "stage2 already finished, next: $script post"
        exit 0
    fi

    say "switching apt sources to bullseye"
    local files
    files=$(sources_files)
    sudo rm -f /etc/apt/sources.list.d/buster-backports.list
    # shellcheck disable=SC2086
    sudo sed -i 's|legacy\.raspbian\.org|raspbian.raspberrypi.org|g' $files || die "sed failed"
    # the installer appended a 'stretch' Docker line to sources.list, get.docker.com
    # already wrote docker.list; the duplicate would be a second bullseye entry
    if [ -f /etc/apt/sources.list.d/docker.list ]; then
        sudo sed -i '\#download\.docker\.com/linux/raspbian#d' /etc/apt/sources.list || die "sed failed"
    fi
    # shellcheck disable=SC2086
    sudo sed -i -E 's/\b(buster|stretch)\b/bullseye/g' $files || die "sed failed"
    # shellcheck disable=SC2086
    grep -h '^deb' $files | sed 's/^/  /'

    sudo apt-get update || die "apt-get update with the bullseye sources failed"

    say "simulating the upgrade"
    local removed
    removed=$(sudo apt-get -s -o Dpkg::Options::=--force-confold full-upgrade 2>&1 | sed -n 's/^Remv \([^ ]*\).*/\1/p')
    if [ -n "$removed" ]; then
        echo "packages the upgrade would remove:"
        echo "$removed" | sed 's/^/  /'
        for p in $critical_packages; do
            if echo "$removed" | grep -qx "$p"; then
                fail "critical package $p would be removed"
            fi
        done
        [ "$failures" -eq 0 ] || die "aborting, the apt sources are already switched - investigate before retrying"
    else
        say "the upgrade removes no packages"
    fi

    start_detached 2
}

# --- post --------------------------------------------------------------------

cmd_post() {
    require_codename bullseye
    require_arch
    require_no_unit_running
    require_stage_done 2

    local lp sp backup
    lp=$(localproxy_bin)
    sp=$(env_value MYAPPCAFESERVER_PATH)
    backup=$workdir/backup-$(hostname).tgz

    if [ -n "$(sudo dpkg --audit)" ]; then
        say "dpkg is not clean, running dpkg --configure -a"
        sudo DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold || die "dpkg --configure -a failed"
    fi

    say "reinstalling the pip tools for $(python3 --version)"
    # docker-compose 1.26 pulls docker-py 4.x, which breaks with requests >= 2.32
    # and urllib3 2.x; --prefer-binary takes piwheels wheels instead of compiling
    sudo python3 -m pip install --prefer-binary docker-compose==1.26.0 'requests<2.32' 'urllib3<2' \
        || die "pip install docker-compose failed"
    # pip picks the last awscli release that still supports python 3.9
    python3 -m pip install --user --prefer-binary awscli || die "pip install awscli failed"

    # dhcpcd is NOT restarted: that would drop the address the tunnel runs over.
    # The reboot picks the fix up.
    for f in /etc/systemd/system/dhcpcd.service.d/*.conf; do
        [ -f "$f" ] || continue
        if grep -q '/usr/lib/dhcpcd5/dhcpcd' "$f"; then
            say "fixing dhcpcd path in $f"
            sudo sed -i 's|/usr/lib/dhcpcd5/dhcpcd|/usr/sbin/dhcpcd|g' "$f" || die "sed failed"
        fi
    done
    sudo systemctl daemon-reload

    echo
    echo "Pre-reboot checks:"
    if ldd "$lp" 2>/dev/null | grep -q "not found"; then
        fail "localproxy has missing libraries: $(ldd "$lp" | grep "not found" | tr -s ' ' | tr '\n' ' ')"
    else
        ok "localproxy libraries resolve"
    fi
    "$lp" --help >/dev/null 2>&1 && ok "localproxy starts" || fail "localproxy --help failed"

    local nodev
    nodev=$(node -v 2>/dev/null)
    case "$nodev" in
        v14.*) ok "node $nodev" ;;
        *) fail "node version is '$nodev', expected v14" ;;
    esac
    (cd "$control" && node -e "require('aws-crt')" >/dev/null 2>&1) && ok "aws-crt loads" || fail "aws-crt does not load in $control"

    (cd "$sp" && docker-compose ps >/dev/null 2>&1) && ok "docker-compose $(docker-compose version --short)" || fail "docker-compose ps failed in $sp"
    /home/pi/.local/bin/aws --version >/dev/null 2>&1 && ok "$(/home/pi/.local/bin/aws --version 2>&1 | cut -d' ' -f1)" || fail "/home/pi/.local/bin/aws not working"

    for svc in dhcpcd ssh docker myappcafecontrol; do
        systemctl is-enabled --quiet "$svc" 2>/dev/null && ok "$svc enabled" || fail "$svc is not enabled"
    done
    [ -z "$(sudo dpkg --audit)" ] && ok "dpkg --audit is clean" || fail "dpkg --audit reports problems"

    if [ -f "$backup" ]; then
        if diff -q <(tar xzOf "$backup" boot/config.txt 2>/dev/null) /boot/config.txt >/dev/null; then
            ok "/boot/config.txt unchanged"
        else
            fail "/boot/config.txt differs from the backup, compare: diff <(tar xzOf $backup boot/config.txt) /boot/config.txt"
        fi
    else
        fail "backup $backup not found, cannot compare /boot/config.txt"
    fi

    local missing=""
    for b in $(grep -rhoE '^ExecStart=[-@+!]*/[^ ]+' /etc/systemd/system 2>/dev/null | sed -E 's/^ExecStart=[-@+!]*//' | sort -u); do
        [ -x "$b" ] || missing="$missing $b"
    done
    [ -z "$missing" ] && ok "all ExecStart overrides point to existing programs" || fail "ExecStart points to missing programs:$missing"

    grep -rq '/usr/lib/dhcpcd5/dhcpcd' /etc/systemd/system 2>/dev/null && fail "old dhcpcd path still referenced in /etc/systemd/system" || ok "dhcpcd override fixed"

    ls /boot/kernel*.img >/dev/null 2>&1 && ok "kernel images in /boot" || fail "no kernel image in /boot"

    echo
    echo "versions: chromium-browser $(dpkg-query -W -f='${Version}' chromium-browser 2>/dev/null), libseccomp2 $(dpkg-query -W -f='${Version}' libseccomp2 2>/dev/null), docker-ce $(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null)"
    echo

    [ "$failures" -eq 0 ] || die "$failures check(s) failed, do NOT reboot before they are fixed"
    say "safe to reboot: sudo reboot   (afterwards: $script finish)"
}

# --- finish ------------------------------------------------------------------

cmd_finish() {
    require_codename bullseye
    require_no_unit_running
    systemctl is-active --quiet dhcpcd && say "dhcpcd is running" || die "dhcpcd is not running"

    local sp
    sp=$(env_value MYAPPCAFESERVER_PATH)

    if [ -s "$workdir/crontab.bak" ]; then
        if crontab -l >/dev/null 2>&1; then
            say "pi crontab is already installed"
        else
            crontab "$workdir/crontab.bak" || die "restoring the crontab failed"
            say "pi crontab restored"
        fi
    else
        say "warning: no $workdir/crontab.bak, the crontab was not restored"
    fi

    sudo apt-get clean

    say "starting the compose stack"
    (cd "$sp" && docker-compose up -d) || die "docker-compose up failed"
    sleep 30
    docker ps -a

    echo
    say "done. kernel $(uname -r), chromium-browser $(dpkg-query -W -f='${Version}' chromium-browser 2>/dev/null)"
    say "nodejs stays on hold. $workdir contains the device key in the backup, remove it once the rollout is done"
}

# --- status ------------------------------------------------------------------

cmd_status() {
    local latest=""
    for n in 1 2; do
        local log=$workdir/stage$n.log
        if unit_active $n; then
            echo "stage$n: running"
            latest=$log
        elif [ -f "$log" ]; then
            local rc
            rc=$(stage_result $n)
            echo "stage$n: finished with exit code ${rc:-unknown (interrupted?)}"
            latest=$log
        else
            echo "stage$n: not started"
        fi
    done
    if [ -n "$latest" ]; then
        echo
        echo "--- $latest"
        tail -n 15 "$latest"
    fi
}

case "${1:-}" in
    check) cmd_check ;;
    prepare) cmd_prepare ;;
    stage1) cmd_stage1 ;;
    stage2) cmd_stage2 ;;
    post) cmd_post ;;
    finish) cmd_finish ;;
    status) cmd_status ;;
    _apt-run) cmd_apt_run "${2:?log file}" ;;
    *)
        sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//'
        exit 1
        ;;
esac

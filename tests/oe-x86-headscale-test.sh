#!/usr/bin/env bash
set -euo pipefail

. /repo/scripts/x86/qemu-lib.sh

MACHINE=${MACHINE:-onekvm-qemux86-64}
BUILD_DIR=${KAS_BUILD_DIR:-/work/build-qemux86-64}
DEPLOY_DIR=${DEPLOY_DIR_IMAGE:-$BUILD_DIR/tmp/deploy/images/$MACHINE}
RESULTS_ROOT=${ONEKVM_TEST_RESULTS_DIR:-/work/test-results}
HEADSCALE_PORT=${HEADSCALE_PORT:-18080}
FEED_PORT=${FEED_PORT:-18081}
FEED_UID='OneKVM Development Feed <dev-feed@onekvm.local>'

image="$DEPLOY_DIR/onekvm-image-$MACHINE.rootfs.wic.qcow2"
qemuboot="$DEPLOY_DIR/onekvm-image-$MACHINE.rootfs.qemuboot.conf"
control_url="http://10.0.2.2:$HEADSCALE_PORT"
feed_url="http://10.0.2.2:$FEED_PORT/valid"
data_dir=/data/onekvm/app-data/tailscale
unit=onekvm-extension-tailscale.service

mkdir -p "$RESULTS_ROOT"
results_dir=$(mktemp -d "$RESULTS_ROOT/oe-x86-headscale-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
summary="$results_dir/summary.txt"
test_image="$results_dir/onekvm-image-$MACHINE-headscale.rootfs.wic.qcow2"
feeds_dir="$results_dir/feeds"
headscale_dir=
headscale_pid=
feed_pid=
download_tmp=
boot_number=0
phase=setup

cleanup() {
    local result=$? pid
    set +e
    if (( result != 0 )); then
        printf 'result=FAIL\nfailed_phase=%s\nexit_code=%s\n' "$phase" "$result" >>"$summary"
        if [[ -n $qemu_pid ]]; then
            guest -o ServerAliveInterval=2 -o ServerAliveCountMax=2 "timeout 12 sh -c '
                systemctl status onekvm-extension-tailscale.service --no-pager;
                journalctl -b --no-pager -n 200 -u onekvm-extension-tailscale.service -u onekvm-extension-host.service -u onekvm-storage-write-broker.service;
                ip -4 addr show; opkg list-installed'" \
                >"$results_dir/guest-failure.log" 2>&1
        fi
        printf 'FAIL: %s\n' "$phase" >&2
    fi
    cleanup_test
    for pid in "$feed_pid" "$headscale_pid"; do
        if [[ -n $pid ]]; then
            kill "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
        fi
    done
    if [[ -n $headscale_dir ]]; then rm -rf -- "$headscale_dir"; fi
    if [[ -n $download_tmp ]]; then rm -f -- "$download_tmp"; fi
    rm -f -- "$test_image"
    printf 'results=%s\n' "$results_dir"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

begin() {
    phase=$1
    printf 'Testing %s\n' "$phase"
}

passed() {
    printf '%s=PASS\n' "$phase" >>"$summary"
}

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

wait_for() {
    local limit=$1 deadline
    shift
    deadline=$((SECONDS + limit))
    until "$@"; do
        (( SECONDS < deadline )) || return 1
        sleep 1
    done
}

http_ready() {
    local pid=$1 url=$2
    kill -0 "$pid" 2>/dev/null || fail "HTTP server exited: $url"
    curl --max-time 2 -fsS -o /dev/null "$url" 2>/dev/null
}

prepare_headscale_binary() {
    if [[ -n ${HEADSCALE_BIN:-} ]]; then
        headscale_bin=$(command -v "$HEADSCALE_BIN") || fail "Headscale executable not found: $HEADSCALE_BIN"
        return
    fi

    local version=0.29.8
    local checksum=4f55dc066924bdc234a4b300c7330df4fbd89d42ba180176b6335d4a3c19759b
    local url="https://github.com/juanfont/headscale/releases/download/v${version}/headscale_${version}_linux_amd64"
    mkdir -p /work/downloads
    headscale_bin="/work/downloads/headscale-$version-linux-amd64"
    if ! printf '%s  %s\n' "$checksum" "$headscale_bin" | sha256sum --check --status 2>/dev/null; then
        download_tmp=$(mktemp "$headscale_bin.XXXXXX")
        curl -fLsS --retry 2 --max-time 120 -o "$download_tmp" "$url"
        printf '%s  %s\n' "$checksum" "$download_tmp" | sha256sum --check
        mv -f "$download_tmp" "$headscale_bin"
        download_tmp=
    fi
    chmod +x "$headscale_bin"
}

headscale() {
    "$headscale_bin" --config "$headscale_dir/config.yaml" "$@"
}

start_headscale() {
    prepare_headscale_binary
    # The CLI connects to this private Unix socket. Keep its path short.
    headscale_dir=$(mktemp -d /tmp/onekvm-headscale.XXXXXX)
    cat >"$headscale_dir/config.yaml" <<EOF
server_url: $control_url
listen_addr: 0.0.0.0:$HEADSCALE_PORT
metrics_listen_addr: ""
unix_socket: $headscale_dir/headscale.sock
disable_check_updates: true
noise:
  private_key_path: $headscale_dir/noise.key
prefixes:
  v4: 100.64.0.0/10
database:
  type: sqlite
  sqlite:
    path: $headscale_dir/db.sqlite
derp:
  server:
    enabled: false
  urls: []
  paths: [$headscale_dir/derp.yaml]
  auto_update_enabled: false
dns:
  magic_dns: false
  override_local_dns: false
EOF
    # A single-node enrollment needs no relay. Advertise only a local region.
    cat >"$headscale_dir/derp.yaml" <<EOF
regions:
  900:
    regionid: 900
    regioncode: qemu
    regionname: OneKVM QEMU
    nodes:
      - name: qemu1
        regionid: 900
        hostname: 10.0.2.2
        ipv4: 10.0.2.2
        stunport: -1
        derpport: $HEADSCALE_PORT
EOF
    "$headscale_bin" --config "$headscale_dir/config.yaml" serve >"$results_dir/headscale.log" 2>&1 &
    headscale_pid=$!
    wait_for 30 http_ready "$headscale_pid" "http://127.0.0.1:$HEADSCALE_PORT/health"
}

prepare_feed() {
    local package ipk indexer valid_feed="$feeds_dir/valid"
    mkdir -p "$valid_feed"
    for package in onekvm-feed-metadata onekvm-extension-tailscale tailscale; do
        ipk=$(find "$BUILD_DIR/tmp/deploy/ipk" -mindepth 2 -maxdepth 2 \
            \( -path '*/all/*' -o -path '*/x86_64*/*' \) -type f -name "${package}_*.ipk" \
            -printf '%T@\t%p\n' | sort -nr | sed -n '1s/^[^\t]*\t//p')
        [[ -n $ipk ]] || fail "Missing x86 IPK for $package under $BUILD_DIR/tmp/deploy/ipk"
        cp "$ipk" "$valid_feed/"
    done
    indexer=$(find "$BUILD_DIR/tmp/work" -path '*/onekvm-image/*/recipe-sysroot-native/usr/bin/opkg-make-index' -print -quit)
    [[ -x $indexer ]] || fail "Could not locate the image's native opkg-make-index"
    "$indexer" --checksum sha256 -f -p "$valid_feed/Packages" "$valid_feed"
    gzip -n -c "$valid_feed/Packages" >"$valid_feed/Packages.gz"
    gpg --batch --yes --homedir /work/signing/gnupg --local-user "$FEED_UID" \
        --pinentry-mode loopback --passphrase-file /work/signing/passphrase \
        --armor --detach-sign --output "$valid_feed/Packages.asc" "$valid_feed/Packages"

    python3 -m http.server "$FEED_PORT" --bind 0.0.0.0 --directory "$feeds_dir" >"$results_dir/feed.log" 2>&1 &
    feed_pid=$!
    wait_for 30 http_ready "$feed_pid" "http://127.0.0.1:$FEED_PORT/valid/Packages"
}

start_vm() {
    boot_number=$((boot_number + 1))
    start_qemu "$test_image" "$qemuboot" "$results_dir/qemu-$boot_number.log"
    wait_for_healthy_slot "" 900
    guest 'set -eu
        grep -q " /mnt/.rofs squashfs ro[, ]" /proc/mounts
        curl -kfsS -o /dev/null https://127.0.0.1/api/auth/status'
    guest "curl --max-time 5 -fsS -o /dev/null '$control_url/health'"
}

verify_runtime_user() {
    guest 'set -eux
        account=$(systemctl show -p User --value onekvm-extension-tailscale.service)
        uid=$(id -u "$account")
        test "$uid" -ne 0
        grep -q "^$account:.*:OneKVM extension tailscale:" /etc/passwd
        controller=$(systemctl show -p MainPID --value onekvm-extension-tailscale.service)
        test "$(basename "$(readlink "/proc/$controller/exe")")" = onekvm-tailscale-controller
        daemon=$(pgrep -P "$controller" "^tailscaled$")
        for pid in "$controller" "$daemon"; do
            grep -Eq "^Uid:[[:space:]]+$uid[[:space:]]+$uid[[:space:]]+$uid[[:space:]]+$uid$" "/proc/$pid/status"
        done
        printf "account=%s\nuid=%s\n" "$account" "$uid"'
}

invoke() {
    guest "onekvm-extension invoke tailscale $1" </dev/null
}

read_status() {
    local wanted=$1 status_file="$results_dir/status-$1-$boot_number.json"
    invoke status >"$status_file" || return 1
    python3 -c '
import ipaddress, json, sys

status = json.load(sys.stdin)
wanted = sys.argv[1]
if wanted == "logged-out":
    sys.exit(0 if status["online"] is True and status["loggedIn"] is False else 1)
if status["backendState"] != wanted:
    sys.exit(1)
if wanted == "Running":
    if status["online"] is not True or status["loggedIn"] is not True:
        sys.exit(1)
    for address in status["addresses"]:
        if ipaddress.ip_address(address) in ipaddress.ip_network("100.64.0.0/10"):
            print(address)
            break
    else:
        sys.exit(1)
' "$wanted" <"$status_file"
}

verify_interface() {
    guest 'ip -o -4 addr show dev tailscale0' >"$results_dir/interface-$boot_number.txt"
    awk -v ip="$1" '$4 == ip "/32" { found = 1 } END { exit !found }' "$results_dir/interface-$boot_number.txt"
}

read_headscale_node() {
    local nodes_file="$results_dir/nodes-$boot_number.json"
    headscale nodes list -o json >"$nodes_file" 2>>"$results_dir/headscale-cli.log" || return 1
    python3 -c '
import json, sys

nodes = json.load(sys.stdin)
if len(nodes) != 1 or nodes[0].get("online") is not True or sys.argv[1] not in nodes[0]["ip_addresses"]:
    sys.exit(1)
print(nodes[0]["id"])
' "$1" <"$nodes_file"
}

begin setup
[[ -f $image && -f $qemuboot ]] || fail "Missing x86 image or qemuboot config under $DEPLOY_DIR"
qemuboot=$(readlink -f "$qemuboot")
start_headscale
user_id=$(headscale users create onekvm -o json | python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])')
auth_key=$(headscale preauthkeys create --user "$user_id" --reusable --expiration 1h -o json |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["key"])')
[[ -n $auth_key ]]
prepare_feed
prepare_test_image "$(readlink -f "$image")" "$test_image"
passed

begin first_boot
start_vm
before_boot_id=$(guest 'cat /proc/sys/kernel/random/boot_id')
printf 'boot_id=%s\n' "$before_boot_id" >>"$summary"
passed

begin signed_feed_install
# The image trusts the development signing key and the standard x86 test
# port. Register this test's URL for the current boot while retaining both
# package signature and distribution metadata validation.
guest "set -eu
    grep -qx 'option check_signature 1' /etc/opkg/opkg.conf
    trusted_prefixes=/usr/share/onekvm/trusted-feed-prefixes
    test_prefixes=/run/onekvm/headscale-feed-prefixes
    cat \"\$trusted_prefixes\" >\"\$test_prefixes\"
    printf '%s\\n' '$feed_url' >>\"\$test_prefixes\"
    mount --bind \"\$test_prefixes\" \"\$trusted_prefixes\"
    printf '%s\\n' 'src/gz onekvm-metadata $feed_url' 'src/gz onekvm-extensions $feed_url' >/etc/opkg/onekvm-feed.conf
    rm -f /data/pkg-state/opkg/lists/* /run/onekvm/opkg-update.json
    onekvm-extension install onekvm-extension-tailscale
    onekvm-extension validate tailscale
    onekvm-extension enable tailscale" >"$results_dir/install.log" 2>&1
wait_for 45 guest "systemctl is-active --quiet $unit && onekvm-extension health tailscale" >"$results_dir/health.log" 2>&1
wait_for 30 verify_runtime_user >"$results_dir/runtime-user.txt" 2>&1
passed

begin headscale_enrollment
printf '%s' "$auth_key" | python3 -c '
import json, sys

json.dump({"settings": {"control_url": sys.argv[1], "auth_key": sys.stdin.read()}}, sys.stdout)
' "$control_url" | guest 'onekvm-extension configure tailscale'
unset auth_key
invoke connect_key >"$results_dir/connect-key.json"
tailscale_ip=$(wait_for 90 read_status Running)
verify_interface "$tailscale_ip"
node_id=$(wait_for 30 read_headscale_node "$tailscale_ip")
printf 'node_id=%s\ntailscale_ip=%s\n' "$node_id" "$tailscale_ip" >>"$summary"
passed

begin persisted_identity
guest 'set -eu
    controller=$(systemctl show -p MainPID --value onekvm-extension-tailscale.service)
    tr "\000" "\n" <"/proc/$controller/environ" | grep -Fx ONEKVM_EXTENSION_DATA=/data/onekvm/app-data/tailscale
    stat -c "state_size=%s" /data/onekvm/app-data/tailscale/tailscaled/tailscaled.state
    test -s /data/onekvm/app-data/tailscale/tailscaled/tailscaled.state' >>"$summary"
printf '%s\n' '{"settings":{"auth_key":""}}' | guest 'onekvm-extension configure tailscale'
stop_qemu
start_vm
after_boot_id=$(guest 'cat /proc/sys/kernel/random/boot_id')
[[ $after_boot_id != "$before_boot_id" ]]
wait_for 45 guest "systemctl is-active --quiet $unit && onekvm-extension health tailscale" >>"$results_dir/health.log" 2>&1
after_ip=$(wait_for 90 read_status Running)
verify_interface "$after_ip"
after_node_id=$(wait_for 30 read_headscale_node "$after_ip")
printf 'boot_id_after_reboot=%s\nnode_id_after_reboot=%s\ntailscale_ip_after_reboot=%s\n' \
    "$after_boot_id" "$after_node_id" "$after_ip" >>"$summary"
[[ $after_ip == "$tailscale_ip" && $after_node_id == "$node_id" ]] || fail 'Headscale identity changed after reboot'
passed

begin disconnect_logout_remove_purge
invoke disconnect >"$results_dir/disconnect.json"
wait_for 30 read_status Stopped
invoke logout >"$results_dir/logout.json"
wait_for 30 read_status logged-out
guest "set -eu
    onekvm-extension disable tailscale
    if systemctl is-active --quiet $unit; then exit 1; fi
    onekvm-extension remove onekvm-extension-tailscale
    onekvm-extension purge tailscale
    test ! -e /etc/onekvm/extensions/tailscale.json
    test ! -e '$data_dir'" >"$results_dir/remove-and-purge.log" 2>&1
stop_qemu
passed
printf 'result=PASS\n' >>"$summary"
printf 'PASS: Tailscale enrolled with Headscale and retained node %s (%s) across a full reboot\n' "$node_id" "$tailscale_ip"

#!/bin/bash

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_DIR=$(mktemp -d)
BASE_PATH=$PATH
trap 'rm -rf "$TEST_DIR"' EXIT

setup_mocks() {
    local name=$1
    export TEST_TC_DIR="$TEST_DIR/$name/tc"
    export TEST_IFB_DIR="$TEST_DIR/$name/ifb"
    export INTLIMITER_STATE_DIR="$TEST_DIR/$name/state"
    export INTLIMITER_LOCK_FILE="$TEST_DIR/$name/lock"
    export PATH="$TEST_DIR/bin:$BASE_PATH"
    mkdir -p "$TEST_TC_DIR" "$TEST_IFB_DIR" "$INTLIMITER_STATE_DIR" "$TEST_DIR/bin"

    cat > "$TEST_DIR/bin/sudo" << 'MOCK'
#!/bin/bash
[[ "${1:-}" == "-n" ]] && shift
exec "$@"
MOCK
    cat > "$TEST_DIR/bin/modprobe" << 'MOCK'
#!/bin/bash
exit 0
MOCK
    cat > "$TEST_DIR/bin/ip" << 'MOCK'
#!/bin/bash
if [[ "$1" == "link" && "$2" == "show" ]]; then
    [[ "$3" == "eth0" || -e "$TEST_IFB_DIR/$3" ]]
    exit
fi
if [[ "$1" == "link" && "$2" == "add" ]]; then
    touch "$TEST_IFB_DIR/$3"
    printf '%s\n' "$3" > "$TEST_TC_DIR/current_ifb"
    exit
fi
if [[ "$1" == "link" && "$2" == "del" ]]; then
    rm -f "$TEST_IFB_DIR/$3"
    exit
fi
exit 0
MOCK
    cat > "$TEST_DIR/bin/tc" << 'MOCK'
#!/bin/bash
[[ "${1:-}" == "-d" ]] && shift
cmd=$1
shift
action=$1
args=" $* "
dev=""
parent=""
protocol=""
pref=""
handle=""
while (($#)); do
    case "$1" in
        dev) [[ -n "$dev" ]] || dev=$2; shift 2 ;;
        parent) parent=$2; shift 2 ;;
        protocol) protocol=$2; shift 2 ;;
        pref) pref=$2; shift 2 ;;
        handle) handle=$2; shift 2 ;;
        *) shift ;;
    esac
done
state="$TEST_TC_DIR/${dev}.qdiscs"
filter_state="$TEST_TC_DIR/${dev}.filters"
case "$cmd" in
    qdisc)
        case "$action" in
            show)
                [[ ! -f "$state" ]] || cat "$state"
                ;;
            add)
                if [[ "$args" == *" root "* ]]; then
                    grep -q ' root' "$state" 2>/dev/null && exit 2
                    printf '%s\n' 'qdisc htb 7f00: root' >> "$state"
                elif [[ "$args" == *" ingress "* ]]; then
                    printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' >> "$state"
                else
                    printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' >> "$state"
                fi
                ;;
            del)
                if [[ "$args" == *" root "* ]]; then
                    grep -v ' root' "$state" > "$state.tmp" 2>/dev/null || true
                    if [[ -f "$filter_state" ]]; then
                        awk -F'|' '$1 != "7f00:"' "$filter_state" > "$filter_state.tmp"
                        mv "$filter_state.tmp" "$filter_state"
                    fi
                else
                    grep -v '^qdisc ingress ffff: ' "$state" > "$state.tmp" 2>/dev/null || true
                fi
                mv "$state.tmp" "$state"
                ;;
        esac
        ;;
    filter)
        case "$action" in
            show)
                [[ ! -f "$filter_state" ]] || awk -F'|' -v parent="$parent" '$1 == parent {print $5}' "$filter_state"
                ;;
            add)
                if [[ ! "$handle" =~ ^800:[1-9a-f][0-9a-f]?:[1-9a-f][0-9a-f]{0,2}$ ]]; then
                    echo "invalid u32 handle for the default root hash table: $handle" >&2
                    exit 1
                fi
                if [[ "${TEST_FAIL_IPV6_FILTER:-0}" == "1" && "$protocol" == "ipv6" ]]; then
                    echo "injected test failure" >&2
                    exit 1
                fi
                if [[ "${TEST_RACE_PRIORITY:-}" == "$pref" && "$protocol" == "ip" && ! -e "$TEST_TC_DIR/race-injected" ]]; then
                    printf '%s|%s|%s||filter protocol %s pref %s flower chain 0\n' \
                        "$parent" "$protocol" "$pref" "$protocol" "$pref" >> "$filter_state"
                    touch "$TEST_TC_DIR/race-injected"
                fi
                if awk -F'|' -v parent="$parent" -v protocol="$protocol" -v pref="$pref" -v handle="$handle" \
                    '$1 == parent && $2 == protocol && $3 == pref && $4 == handle {found = 1} END {exit !found}' "$filter_state" 2>/dev/null; then
                    echo "filter handle already exists" >&2
                    exit 2
                fi
                target=$(cat "$TEST_TC_DIR/current_ifb")
                printf '%s|%s|%s|%s|filter protocol %s pref %s u32 chain 0 fh %s order 1 action order 1: mirred (Egress Redirect to device %s) stolen\n' \
                    "$parent" "$protocol" "$pref" "$handle" "$protocol" "$pref" "$handle" "$target" >> "$filter_state"
                ;;
            replace)
                awk -F'|' -v parent="$parent" -v protocol="$protocol" -v pref="$pref" \
                    '$1 != parent || $2 != protocol || $3 != pref' "$filter_state" > "$filter_state.tmp" 2>/dev/null || true
                printf '%s|%s|%s|%s|filter protocol %s pref %s u32\n' \
                    "$parent" "$protocol" "$pref" "$handle" "$protocol" "$pref" >> "$filter_state.tmp"
                mv "$filter_state.tmp" "$filter_state"
                ;;
            del)
                awk -F'|' -v parent="$parent" -v protocol="$protocol" -v pref="$pref" -v handle="$handle" \
                    '$1 != parent || $2 != protocol || $3 != pref || $4 != handle' "$filter_state" > "$filter_state.tmp" 2>/dev/null || true
                mv "$filter_state.tmp" "$filter_state"
                ;;
        esac
        ;;
    class)
        ;;
esac
MOCK
    chmod +x "$TEST_DIR/bin/"*
}

setup_mocks unmanaged-root
printf '%s\n' 'qdisc fq_codel 0: root refcnt 2' > "$TEST_TC_DIR/eth0.qdiscs"
if "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected upload to refuse an unmanaged root qdisc" >&2
    exit 1
fi
grep -q 'not owned by intlimiter' "$TEST_DIR/output"
grep -q '^qdisc fq_codel 0: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]

setup_mocks shared-clsact
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
printf '%s|%s|%s|%s|filter protocol ip pref 49152 flower chain 0 handle 9:1:1\n' \
    'ffff:fff2' 'ip' '49152' '9:1:1' > "$TEST_TC_DIR/eth0.filters"
printf '%s|%s|%s|%s|filter protocol ipv6 pref 49153 flower chain 0 handle 9:1:2\n' \
    'ffff:fff2' 'ipv6' '49153' '9:1:2' >> "$TEST_TC_DIR/eth0.filters"
printf '%s|%s|%s|%s|filter protocol ip pref 49154 flower chain 0 handle 9:1:3\n' \
    'ffff:fff3' 'ip' '49154' '9:1:3' >> "$TEST_TC_DIR/eth0.filters"
if ! "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null; then
    cat "$TEST_TC_DIR/eth0.filters" >&2
    cat "$TEST_TC_DIR/current_ifb" >&2
    exit 1
fi
grep -q '^FILTER_PARENT=ffff:fff2 -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -Eq '^FILTER_HANDLE=800:0:[1-9a-f][0-9a-f]{0,2}
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^FILTER_PREF=49154
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -Eq '^FILTER_HANDLE=800::[1-9a-f][0-9a-f]{0,2} -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -Eq '^FILTER_HANDLE=800:0:[1-9a-f][0-9a-f]{0,2}
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^FILTER_PREF=49154
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^FILTER_PREF=49154 -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -Eq '^FILTER_HANDLE=800:0:[1-9a-f][0-9a-f]{0,2}
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^FILTER_PREF=49154
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -Eq '^FILTER_HANDLE=800:0:[1-9a-f][0-9a-f]{0,2}
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^FILTER_PREF=49154
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"
 "$INTLIMITER_STATE_DIR/eth0.down.state"
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ip" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
[[ $(awk -F'|' '$1 == "ffff:fff2" && $2 == "ipv6" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
grep -q '^ffff:fff2|ip|49152|9:1:1|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff2|ipv6|49153|9:1:2|' "$TEST_TC_DIR/eth0.filters"
grep -q '^ffff:fff3|ip|49154|9:1:3|' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks existing-ingress
printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
grep -q '^FILTER_PARENT=ffff:$' "$INTLIMITER_STATE_DIR/eth0.down.state"
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks priority-race
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
export TEST_RACE_PRIORITY=49152
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected a concurrent priority claim to fail safely" >&2
    exit 1
fi
unset TEST_RACE_PRIORITY
grep -q 'claimed concurrently' "$TEST_DIR/output"
[[ $(wc -l < "$TEST_TC_DIR/eth0.filters") -eq 1 ]]
grep -q '|ip|49152||filter protocol ip pref 49152 flower' "$TEST_TC_DIR/eth0.filters"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

setup_mocks replaced-filter
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
"$ROOT/intlimiter" --down --mbit 10 --interface eth0 > /dev/null
pref=$(sed -n 's/^FILTER_PREF=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
handle=$(sed -n 's/^FILTER_HANDLE=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
awk -F'|' -v OFS='|' -v pref="$pref" '$2 == "ip" && $3 == pref { $4 = "9:1:1"; $5 = "filter protocol ip pref " pref " flower chain 0 handle 9:1:1"; found = 1 } { print } END { if (!found) exit 1 }' \
    "$TEST_TC_DIR/eth0.filters" > "$TEST_TC_DIR/eth0.filters.tmp"
mv "$TEST_TC_DIR/eth0.filters.tmp" "$TEST_TC_DIR/eth0.filters"
if "$ROOT/intlimiter" --clear --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected clear to preserve a replaced filter" >&2
    cat "$TEST_DIR/output" "$TEST_TC_DIR/eth0.filters" "$INTLIMITER_STATE_DIR/eth0.down.state" >&2
    exit 1
fi
grep -q "FILTER_HANDLE=$handle" "$INTLIMITER_STATE_DIR/eth0.down.state"
awk -F'|' -v pref="$pref" -v ifb="$ifb" '$2 == "ip" && $3 == pref && index($5, "device " ifb) {found = 1} END {exit found}' "$TEST_TC_DIR/eth0.filters" || {
    echo "Expected the replaced filter to remain unrelated to the owned IFB" >&2
    exit 1
}
grep -q "handle 9:1:1" "$TEST_TC_DIR/eth0.filters"
[[ -e "$TEST_IFB_DIR/$ifb" ]]

setup_mocks rollback
if ! "$ROOT/intlimiter" --up --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
export TEST_FAIL_IPV6_FILTER=1
if "$ROOT/intlimiter" --down --mbit 5 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected the injected download setup failure" >&2
    exit 1
fi
unset TEST_FAIL_IPV6_FILTER
grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ -f "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -e "$TEST_IFB_DIR/ifb0" ]]
if awk -F'|' '$1 == "ffff:" || $1 == "ffff:fff2" {print; found = 1} END {exit !found}' "$TEST_TC_DIR/eth0.filters"; then
    echo "Expected rollback to remove partial ingress filters" >&2
    exit 1
fi

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 > /dev/null
first_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
"$ROOT/intlimiter" --down --mbit 6 --interface eth0 > /dev/null
second_ifb=$(sed -n 's/^IFB_DEV=//p' "$INTLIMITER_STATE_DIR/eth0.down.state")
[[ "$first_ifb" != "$second_ifb" ]]
[[ ! -e "$TEST_IFB_DIR/$first_ifb" ]]
[[ $(awk -F'|' '$1 == "ffff:" {count++} END {print count+0}' "$TEST_TC_DIR/eth0.filters") -eq 2 ]]
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
"$ROOT/intlimiter" --clear --interface eth0 > /dev/null
if grep -q '^qdisc htb 7f00: root' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned HTB root qdisc" >&2
    exit 1
fi
if grep -q '^qdisc ingress ffff: ' "$TEST_TC_DIR/eth0.qdiscs"; then
    echo "Expected clear to remove the owned ingress qdisc" >&2
    exit 1
fi
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]
[[ ! -s "$TEST_TC_DIR/eth0.filters" ]]

echo "qdisc ownership tests passed"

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

    cat > "$TEST_DIR/bin/sudo" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == "-n" ]] && shift
exec "$@"
MOCK
    cat > "$TEST_DIR/bin/modprobe" <<'MOCK'
#!/bin/bash
exit 0
MOCK
    cat > "$TEST_DIR/bin/ip" <<'MOCK'
#!/bin/bash
if [[ "$1" == "link" && "$2" == "show" ]]; then
    [[ "$3" == "eth0" || -e "$TEST_IFB_DIR/$3" ]]
    exit
fi
if [[ "$1" == "link" && "$2" == "add" ]]; then
    touch "$TEST_IFB_DIR/$3"
    exit
fi
if [[ "$1" == "link" && "$2" == "del" ]]; then
    rm -f "$TEST_IFB_DIR/$3"
    exit
fi
exit 0
MOCK
    cat > "$TEST_DIR/bin/tc" <<'MOCK'
#!/bin/bash
cmd=$1
shift
action=$1
dev=""
while (($#)); do
    if [[ "$1" == "dev" ]]; then
        dev=$2
        break
    fi
    shift
done
state="$TEST_TC_DIR/${dev}.qdiscs"
case "$cmd" in
    qdisc)
        case "$action" in
            show)
                [[ ! -f "$state" ]] || cat "$state"
                ;;
            add)
                if [[ " $* " == *" root "* ]]; then
                    grep -q ' root' "$state" 2>/dev/null && exit 2
                    printf '%s\n' 'qdisc htb 7f00: root' >> "$state"
                else
                    printf '%s\n' 'qdisc ingress ffff: parent ffff:fff1' >> "$state"
                fi
                ;;
            del)
                if [[ " $* " == *" root "* ]]; then
                    grep -v ' root' "$state" > "$state.tmp" 2>/dev/null || true
                else
                    grep -v '^qdisc ingress ffff: ' "$state" > "$state.tmp" 2>/dev/null || true
                fi
                mv "$state.tmp" "$state"
                ;;
        esac
        ;;
    filter|class)
        if [[ "${TEST_FAIL_IPV6_FILTER:-0}" == "1" && " $* " == *" protocol ipv6 "* ]]; then
            echo "injected test failure" >&2
            exit 1
        fi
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
grep -q 'not owned by intlimiter' "$TEST_DIR/output" || {
    cat "$TEST_DIR/output" >&2
    exit 1
}
grep -q '^qdisc fq_codel 0: root' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.up.state" ]]

setup_mocks ingress-conflict
printf '%s\n' 'qdisc clsact ffff: parent ffff:fff1' > "$TEST_TC_DIR/eth0.qdiscs"
if "$ROOT/intlimiter" --down --mbit 10 --interface eth0 > "$TEST_DIR/output" 2>&1; then
    echo "Expected download to refuse an unmanaged clsact qdisc" >&2
    exit 1
fi
grep -q 'unmanaged ingress/clsact' "$TEST_DIR/output"
grep -q '^qdisc clsact ffff: ' "$TEST_TC_DIR/eth0.qdiscs"
[[ ! -e "$INTLIMITER_STATE_DIR/eth0.down.state" ]]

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

"$ROOT/intlimiter" --down --mbit 5 --interface eth0 >/dev/null
"$ROOT/intlimiter" --clear --interface eth0 >/dev/null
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

echo "qdisc ownership tests passed"

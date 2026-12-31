#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
TEST_DIR=$(mktemp -d)
trap 'rm -rf -- "$TEST_DIR"' EXIT
export TMPDIR="$TEST_DIR/tmp"
mkdir -p "$TMPDIR"
mkdir -p "$TEST_DIR/mock-bin"

source "$ROOT/intlimiter-update"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

cli_source_version=$(sed -n 's/^readonly INTLIMITER_VERSION="\([^"]*\)"$/\1/p' "$ROOT/intlimiter")
[[ "$cli_source_version" == "$INTLIMITER_UPDATE_VERSION" ]] ||
    fail "Repository CLI and update helper versions must match"
cli_version_output=$("$ROOT/intlimiter" --version)
[[ "$cli_version_output" == "intlimiter $cli_source_version" ]] ||
    fail "--version did not report the embedded version"
cli_help_output=$("$ROOT/intlimiter" --help)
[[ "$cli_help_output" == *--update* ]] ||
    fail "Help output does not document --update"

if ((EUID != 0)); then
    if output=$(bash "$ROOT/install.sh" 2>&1); then
        fail "Installer did not require root privileges"
    fi
    [[ "$output" == *"Installation requires root privileges"* ]] ||
        fail "Installer privilege failure was not explained"
fi

cat > "$TEST_DIR/mock-bin/curl" << 'MOCK'
#!/usr/bin/env bash

set -euo pipefail

output=""
url=""
while (($#)); do
    case "$1" in
        --output)
            output=$2
            shift 2
            ;;
        https://*)
            url=$1
            shift
            ;;
        *)
            shift
            ;;
    esac
done
[[ -n "$output" && -n "$url" ]] || exit 2
if [[ "$url" == "https://api.github.com/repos/oluxid/intlimiter/releases/latest" ]]; then
    cp -- "$MOCK_RELEASE_JSON" "$output"
elif [[ "$url" == https://github.com/oluxid/intlimiter/releases/download/* ]]; then
    name=${url##*/}
    [[ "${MOCK_FAIL_ASSET:-}" != "$name" ]] || exit 22
    cp -- "$MOCK_ASSET_DIR/$name" "$output"
else
    printf 'Mock curl rejected unexpected URL: %s\n' "$url" >&2
    exit 97
fi
MOCK
chmod 0755 "$TEST_DIR/mock-bin/curl"
PATH="$TEST_DIR/mock-bin:$PATH"
export PATH

make_assets() {
    local version=$1 destination=$2
    mkdir -p "$destination"
    cat > "$destination/intlimiter" << EOF
#!/usr/bin/env bash
# intlimiter-managed
readonly INTLIMITER_VERSION="$version"
EOF
    cat > "$destination/intlimiter-update" << EOF
#!/usr/bin/env bash
readonly INTLIMITER_UPDATE_VERSION="$version"
readonly INTLIMITER_UPDATE_MARKER="intlimiter-helper-v1"
EOF
    chmod 0755 "$destination/intlimiter" "$destination/intlimiter-update"
    (cd "$destination" && sha256sum intlimiter intlimiter-update > SHA256SUMS)
}

make_metadata() {
    local version=$1 prerelease=${2:-false} draft=${3:-false} extra=${4:-false} prefix=${5:-v}
    MOCK_RELEASE_JSON="$TEST_DIR/release.json"
    jq -n \
        --arg tag "$prefix$version" \
        --arg base "https://github.com/oluxid/intlimiter/releases/download/$prefix$version/" \
        --argjson prerelease "$prerelease" \
        --argjson draft "$draft" \
        --argjson extra "$extra" \
        '{
            tag_name: $tag,
            prerelease: $prerelease,
            draft: $draft,
            assets: (
                ["intlimiter", "intlimiter-update", "SHA256SUMS"]
                | map(. as $name | {
                    name: $name,
                    state: "uploaded",
                    browser_download_url: ($base + $name)
                })
            )
        } + (if $extra then {
            assets: (
                ["intlimiter", "intlimiter-update", "SHA256SUMS", "unexpected"]
                | map(. as $name | {
                    name: $name,
                    state: "uploaded",
                    browser_download_url: ($base + $name)
                })
            )
        } else {} end)' > "$MOCK_RELEASE_JSON"
}

prepare_release() {
    local version=$1 prerelease=${2:-false} draft=${3:-false} extra=${4:-false} prefix=${5:-v}
    MOCK_ASSET_DIR="$TEST_DIR/assets"
    make_assets "$version" "$MOCK_ASSET_DIR"
    make_metadata "$version" "$prerelease" "$draft" "$extra" "$prefix"
    export MOCK_ASSET_DIR MOCK_RELEASE_JSON
}

remove_helper_temp() {
    [[ -z "$TEMP_DIR" ]] || rm -rf -- "$TEMP_DIR"
    TEMP_DIR=""
}

version_is_valid 0.0.0 || fail "Version 0.0.0 should be valid"
[[ "$(version_compare 1.10.0 1.9.9)" == 1 ]] || fail "Version comparison should compare numeric components"
[[ "$(version_compare 1.2.3 1.2.3)" == 0 ]] || fail "Equal versions should compare equal"
[[ "$(version_compare 1.2.2 1.2.3)" == -1 ]] || fail "Lower versions should compare lower"
if version_is_valid 01.2.3; then fail "Leading-zero version component should be invalid"; fi

prepare_release 1.2.0
fetch_release_metadata
[[ "$RELEASE_TAG" == v1.2.0 && "$RELEASE_VERSION" == 1.2.0 ]] ||
    fail "Latest stable release metadata was not read"
remove_helper_temp

prepare_release 1.2.0 false false false V
fetch_release_metadata
[[ "$RELEASE_TAG" == V1.2.0 && "$RELEASE_VERSION" == 1.2.0 ]] ||
    fail "Existing uppercase-V stable tag convention was not recognized"
remove_helper_temp

prepare_release 1.2.0 true false
if output=$(fetch_release_metadata 2>&1); then fail "Prerelease metadata was accepted"; fi
[[ "$output" == *"draft, or prerelease"* ]] || fail "Prerelease failure was not explained"

prepare_release 1.2.0 false true
if output=$(fetch_release_metadata 2>&1); then fail "Draft metadata was accepted"; fi
[[ "$output" == *"draft, or prerelease"* ]] || fail "Draft failure was not explained"

prepare_release 1.2.0 false false true
if output=$(fetch_release_metadata 2>&1); then fail "Ambiguous release assets were accepted"; fi
[[ "$output" == *"missing, duplicate, unexpected, or invalid assets"* ]] ||
    fail "Ambiguous asset failure was not explained"

prepare_release 1.2.0
fetch_release_metadata
MOCK_FAIL_ASSET=intlimiter
export MOCK_FAIL_ASSET
if output=$(fetch_and_verify_assets 2>&1); then fail "Failed release asset download was accepted"; fi
[[ "$output" == *"Could not download release asset 'intlimiter'"* ]] ||
    fail "Download failure was not explained"
unset MOCK_FAIL_ASSET
remove_helper_temp

prepare_release 1.2.0
printf 'tampered\n' >> "$MOCK_ASSET_DIR/intlimiter"
fetch_release_metadata
if output=$(fetch_and_verify_assets 2>&1); then fail "Invalid checksum was accepted"; fi
[[ "$output" == *"SHA-256 verification failed"* ]] || fail "Checksum failure was not explained"
remove_helper_temp

prepare_release 2.0.0
make_assets 1.9.9 "$MOCK_ASSET_DIR"
fetch_release_metadata
if output=$(fetch_and_verify_assets 2>&1); then fail "Release assets with mismatched embedded versions were accepted"; fi
[[ "$output" == *"Release assets do not match tag v2.0.0"* ]] ||
    fail "Release-version mismatch was not explained"
remove_helper_temp

prepare_release 1.2.0
output=$(perform_update 1.2.0 2>&1)
[[ "$output" == *"already up to date"* ]] || fail "Already-current update was not reported"
output=$("$ROOT/intlimiter" --update 2>&1)
[[ "$output" == *"already up to date"* ]] || fail "CLI --update did not use the shared updater"

if output=$(perform_update 9.0.0 2>&1); then fail "Incompatible helper/CLI versions were accepted"; fi
[[ "$output" == *"incompatible with update helper version"* ]] ||
    fail "Helper compatibility failure was not explained"

prepare_release 2.0.0
INSTALL_DIR="$TEST_DIR/install-full"
TEMP_DIR=""
require_root() { :; }
check_dependencies() { :; }
acquire_install_lock() { :; }
perform_install
grep -Fqx 'readonly INTLIMITER_VERSION="2.0.0"' "$INSTALL_DIR/intlimiter" ||
    fail "Installer did not install the verified release executable"
grep -Fqx 'readonly INTLIMITER_UPDATE_VERSION="2.0.0"' "$INSTALL_DIR/intlimiter-update" ||
    fail "Installer did not install the verified release helper"
rm -rf -- "$PAIR_STAGE" "$TEMP_DIR"
PAIR_STAGE=""
TEMP_DIR=""

seed_previous_pair() {
    local directory=$1
    mkdir -p "$directory"
    cat > "$directory/intlimiter" << 'EOF'
#!/usr/bin/env bash
readonly INTLIMITER_STATE_OWNER="intlimiter-v1"
readonly INTLIMITER_VERSION="1.2.0"
EOF
    cat > "$directory/intlimiter-update" << 'EOF'
#!/usr/bin/env bash
readonly INTLIMITER_UPDATE_VERSION="1.2.0"
readonly INTLIMITER_UPDATE_MARKER="intlimiter-helper-v1"
EOF
    chmod 0755 "$directory/intlimiter" "$directory/intlimiter-update"
}

prepare_release 2.0.0
INSTALL_DIR="$TEST_DIR/install-success"
seed_previous_pair "$INSTALL_DIR"
mkdir -p "$TEST_DIR/state" "$TEST_DIR/config"
printf 'active limit state\n' > "$TEST_DIR/state/eth0.down.state"
printf 'user configuration\n' > "$TEST_DIR/config/intlimiter.conf"
TEMP_DIR="$MOCK_ASSET_DIR"
RELEASE_VERSION=2.0.0
install_verified_pair > /dev/null
grep -Fqx 'readonly INTLIMITER_VERSION="2.0.0"' "$INSTALL_DIR/intlimiter" ||
    fail "New executable was not installed"
grep -Fqx 'readonly INTLIMITER_UPDATE_VERSION="2.0.0"' "$INSTALL_DIR/intlimiter-update" ||
    fail "New helper was not installed"
[[ "$(cat "$TEST_DIR/state/eth0.down.state")" == 'active limit state' ]] ||
    fail "Update modified the existing state file"
[[ "$(cat "$TEST_DIR/config/intlimiter.conf")" == 'user configuration' ]] ||
    fail "Update modified user configuration"
output=$(check_installed_release 2>&1) ||
    fail "Installer did not recognize an already-current installation"
[[ "$output" == *"already up to date"* ]] ||
    fail "Installer did not report an already-current version"
RELEASE_VERSION=1.9.9
output=$(check_installed_release 2>&1) ||
    fail "Installer did not recognize a newer installed version"
[[ "$output" == *"newer than the latest stable release"* ]] ||
    fail "Installer did not prevent a downgrade"
rm -rf -- "$PAIR_STAGE"
PAIR_STAGE=""

prepare_release 2.0.0
INSTALL_DIR="$TEST_DIR/install-rollback"
seed_previous_pair "$INSTALL_DIR"
TEMP_DIR="$TEST_DIR/stage-rollback"
cp -a -- "$MOCK_ASSET_DIR" "$TEMP_DIR"
RELEASE_VERSION=2.0.0
before_cli=$(sha256sum "$INSTALL_DIR/intlimiter")
before_helper=$(sha256sum "$INSTALL_DIR/intlimiter-update")
if (
    trap cleanup_on_exit EXIT
    mv() {
        if [[ "$4" == "$INSTALL_DIR/intlimiter-update" && "$3" == "$PAIR_STAGE/new-intlimiter-update" ]]; then
            return 1
        fi
        command mv "$@"
    }
    install_verified_pair
) > "$TEST_DIR/rollback.out" 2>&1; then
    fail "Pair replacement failure was not propagated"
fi
[[ "$(sha256sum "$INSTALL_DIR/intlimiter")" == "$before_cli" ]] ||
    fail "Failed pair replacement did not restore the executable"
[[ "$(sha256sum "$INSTALL_DIR/intlimiter-update")" == "$before_helper" ]] ||
    fail "Failed pair replacement did not restore the helper"

prepare_release 2.0.0
INSTALL_DIR="$TEST_DIR/install-interrupt"
seed_previous_pair "$INSTALL_DIR"
TEMP_DIR="$TEST_DIR/stage-interrupt"
cp -a -- "$MOCK_ASSET_DIR" "$TEMP_DIR"
RELEASE_VERSION=2.0.0
before_cli=$(sha256sum "$INSTALL_DIR/intlimiter")
before_helper=$(sha256sum "$INSTALL_DIR/intlimiter-update")
if (
    trap cleanup_on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mv() {
        command mv "$@"
        if [[ "$4" == "$INSTALL_DIR/intlimiter" && "$3" == "$PAIR_STAGE/new-intlimiter" ]]; then
            kill -TERM "$BASHPID"
        fi
    }
    install_verified_pair
) > "$TEST_DIR/interrupt.out" 2>&1; then
    fail "Interrupted pair replacement unexpectedly succeeded"
fi
[[ "$(sha256sum "$INSTALL_DIR/intlimiter")" == "$before_cli" ]] ||
    fail "Interrupted pair replacement did not restore the executable"
[[ "$(sha256sum "$INSTALL_DIR/intlimiter-update")" == "$before_helper" ]] ||
    fail "Interrupted pair replacement did not preserve the helper"

INSTALL_DIR="$TEST_DIR/install-unrelated"
mkdir -p "$INSTALL_DIR"
printf 'unrelated\n' > "$INSTALL_DIR/intlimiter"
TEMP_DIR="$MOCK_ASSET_DIR"
if output=$(install_verified_pair 2>&1); then fail "Unrelated executable was overwritten"; fi
[[ "$output" == *"Refusing to overwrite unrelated file"* ]] ||
    fail "Unrelated-file rejection was not explained"
[[ "$(cat "$INSTALL_DIR/intlimiter")" == unrelated ]] ||
    fail "Unrelated file changed after rejection"

echo "update tests passed"

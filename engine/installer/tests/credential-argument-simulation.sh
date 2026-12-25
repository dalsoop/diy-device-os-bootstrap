#!/bin/bash
# SPDX-FileCopyrightText: 2026 dalsoop
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

# Runs the four commands that send a Technitium credential against a fake API.
# The arguments of curl, jq, age and openssl are recorded; no credential may
# appear among them, and each one must arrive on curl's stdin instead.
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH='' cd -- "$script_dir/.." && pwd)
temporary=$(mktemp -d "${TMPDIR:-/tmp}/dns-credential-test.XXXXXX")
trap 'rm -rf "$temporary"' EXIT HUP INT TERM

die() {
    echo "FAIL $*" >&2
    exit 1
}

export MOCK_ARGUMENTS=$temporary/arguments
export MOCK_CONFIG=$temporary/config
REAL_JQ=$(command -v jq)
export REAL_JQ
mkdir -p "$temporary/bin" "$temporary/state/secrets" "$temporary/etc" \
    "$temporary/backups" "$temporary/credentials"

# Fake Technitium API.
cat > "$temporary/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$MOCK_ARGUMENTS"
config=
case " $* " in *' --config - '*) config=$(cat) ;; esac
output=/dev/stdout
url=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) output=$2; shift ;;
        https://*) url=$1 ;;
    esac
    shift
done
printf '%s\n%s\n' "$url" "$config" >> "$MOCK_CONFIG"
response='{"status":"ok","response":{}}'
case "$url" in
    https://10.0.5.1:*/api/user/createToken) response='{"token":"secret-dns01-token"}' ;;
    https://10.0.5.2:*/api/user/createToken) response='{"token":"secret-dns02-token"}' ;;
    https://10.0.5.3:*/api/user/createToken) response='{"token":"secret-dns03-token"}' ;;
    */api/admin/sessions/createToken) response='{"status":"ok","response":{"token":"secret-agent-token"}}' ;;
esac
printf '%s\n' "$response" > "$output"
EOF
cat > "$temporary/bin/jq" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$MOCK_ARGUMENTS"
exec "$REAL_JQ" "$@"
EOF
cat > "$temporary/bin/openssl" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >> "$MOCK_ARGUMENTS"
printf 'secret-generated-password\n'
EOF
cat > "$temporary/bin/dig" <<'EOF'
#!/bin/sh
printf '10.0.9.9\n'
EOF
# Copies its input unencrypted so the test can read what would be encrypted.
cat > "$temporary/bin/age" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$MOCK_ARGUMENTS"
while [ "$#" -gt 1 ]; do
    case "$1" in
        -o) output=$2; shift ;;
    esac
    shift
done
cat "$1" > "$output"
EOF
printf '#!/bin/sh\nexit 0\n' > "$temporary/bin/unzip"
chmod 0755 "$temporary/bin"/*

# run NAME COMMAND... runs one command on the fakes, with fresh records.
run() {
    name=$1
    shift
    : > "$MOCK_ARGUMENTS"
    : > "$MOCK_CONFIG"
    PATH="$temporary/bin:$PATH" "$@" > "$temporary/output" 2>&1 ||
        die "$name: $(cat "$temporary/output")"
    [ -s "$MOCK_ARGUMENTS" ] || die "$name: no argument was recorded"
    if grep -q secret- "$MOCK_ARGUMENTS"; then
        die "$name: a credential reached a process argument"
    fi
    if grep -q secret- "$temporary/output"; then
        die "$name: a credential reached the output"
    fi
}

# sent URL LINE requires LINE in the configuration curl read for URL.
sent() {
    URL=$1 LINE=$2 awk '
        /^https:/ { current = $0; next }
        current == ENVIRON["URL"] && $0 == ENVIRON["LINE"] { found = 1 }
        END { exit !found }
    ' "$MOCK_CONFIG" || die "$name: $1 did not receive its credential on stdin"
}

printf 'secret-token\n' > "$temporary/token"
bearer='header = "Authorization: Bearer secret-token"'

run dnsctl env TECHNITIUM_TOKEN_FILE="$temporary/token" TECHNITIUM_URL=https://node.test \
    DNSCTL_AUDIT_LOG="$temporary/audit.jsonl" "$repo_root/management/dnsctl" health
sent https://node.test/api/dashboard/metrics/json "$bearer"

printf 'archive\n' > "$temporary/backup.zip.age"
printf 'identity\n' > "$temporary/identity"
run restore-node "$repo_root/management/restore-node" --url https://node.test \
    --token-file "$temporary/token" --backup "$temporary/backup.zip.age" \
    --identity "$temporary/identity" --confirm 'RESTORE https://node.test'
sent "$(grep '^https://node.test/api/settings/restore' "$MOCK_CONFIG")" "$bearer"

cp "$temporary/token" "$temporary/state/secrets/technitium-static-token"
recipient=age1$(printf 'q%.0s' {1..58})
printf '%s\n' "$recipient" > "$temporary/etc/age-recipient"
sed -e "s#/etc/dns-appliance#$temporary/etc#g" \
    -e "s#/var/lib/dns-appliance#$temporary/state#g" \
    -e "s#/var/backups/dns-appliance#$temporary/backups#g" \
    -e "s#/var/tmp/#$temporary/#g" \
    "$repo_root/dns-image/payload/dns-appliance-backup" > "$temporary/dns-appliance-backup"
run dns-appliance-backup bash "$temporary/dns-appliance-backup"
sent "$(grep '^https://127.0.0.1:53443/api/settings/backup' "$MOCK_CONFIG")" "$bearer"

# The quote and backslash prove that a password reaches curl unchanged.
printf '%s\n' 'secret-dns01"\password' > "$temporary/credentials/dns01-admin-password"
printf '%s\n' secret-dns02-password > "$temporary/credentials/dns02-admin-password"
printf '%s\n' secret-dns03-password > "$temporary/credentials/dns03-admin-password"
run cluster-bootstrap env DNS_CLUSTER_CREDENTIALS_DIR="$temporary/credentials" \
    DNS_CLUSTER_ACCESS_OUTPUT="$temporary/access/cluster-access.json.age" \
    DNS_CLUSTER_AGE_RECIPIENT="$temporary/etc/age-recipient" \
    bash "$repo_root/management/cluster-bootstrap"
dns01_password='secret-dns01\"\\password'
sent https://10.0.5.1:53443/api/user/createToken "data-urlencode = \"pass=$dns01_password\""
sent https://10.0.5.2:53443/api/user/createToken 'data-urlencode = "pass=secret-dns02-password"'
sent https://10.0.5.3:53443/api/user/createToken 'data-urlencode = "pass=secret-dns03-password"'
for join in 2:secret-dns02-token 3:secret-dns03-token; do
    url=https://10.0.5.${join%%:*}:53443/api/admin/cluster/initJoin
    sent "$url" "header = \"Authorization: Bearer ${join#*:}\""
    sent "$url" "data-urlencode = \"primaryNodePassword=$dns01_password\""
done
sent https://10.0.5.1:53443/api/admin/users/create \
    'data-urlencode = "pass=secret-generated-password"'
"$REAL_JQ" -e '.schema_version == 1 and .tokens == {
    "agent-dns-reader": "secret-agent-token",
    "agent-dns-planner": "secret-agent-token",
    "agent-dns-applier": "secret-agent-token"
}' "$temporary/access/cluster-access.json.age" >/dev/null ||
    die "cluster-bootstrap: the access bundle does not hold the agent tokens"

echo "RESULT credential argument simulation passed"

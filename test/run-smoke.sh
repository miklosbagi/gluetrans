#!/bin/bash

SERVICE_NAME="gluetrans" # as in docker-compose.yml
COMPOSE_FILE="${GLUETRANS_COMPOSE_FILE:-test/docker-compose-build.yaml}"

check_docker_logs() {
    test_name=$1
    pattern=$2
    end_time=$((SECONDS+TIMEOUT))
    while [ $SECONDS -lt $end_time ]; do
        if docker_logs=$(docker compose -f "$COMPOSE_FILE" logs "$SERVICE_NAME" 2>&1 | tac); then
            if echo "$docker_logs" | grep -qE "$pattern"; then
                echo "  👍🏻 [$test_name] passed: Pattern '$pattern' found in the logs."
                return 0
            fi
        fi
        sleep 1  # Avoid hammering docker logs
    done
    echo "  😵 [$test_name] failed: Pattern '$pattern' not found in the logs within $TIMEOUT seconds."
    return 1
}

assert_keyword() {
    test_name=$1
    pattern=$2
    if ! check_docker_logs "$test_name" "$pattern"; then
        echo "  😵 [$test_name] failed for pattern: $pattern"
        exit 1
    fi
}


# country-jump test: get country hashes
get_hash() {
    log_output=$1
    if [[ $log_output =~ $HASH_PATTERN ]]; then
        if [[ $hash_count -eq 0 ]]; then
            hash1="${BASH_REMATCH[0]}"
            ((hash_count++))
        else
            hash2="${BASH_REMATCH[0]}"  # Fixed: was [1] but should be [0] since there's no capture group
            #DEBUG echo "2: $hash2"
        fi
        return 0
    else
        # Country details not found - return error but don't exit
        return 1
    fi
}

echo "Running tests..."

# Security: Sensitive vars are removed (DEBUG=0 by default)
TIMEOUT=30
assert_keyword "Security: sensitive vars removed" "security: sensitive environment variables removed from environment \(stored in memory only\)"

# Security: Verify unset worked
TIMEOUT=30
assert_keyword "Security: unset verification" "security: verified - sensitive vars are not accessible in main process environment"

# Active Gluetun is detected (a slow or dead PIA server can take a few retries)
TIMEOUT=300
assert_keyword "Active gluetun is detected" "gluetun is active, country details"
hash_count=0
HASH_PATTERN="country details: [[:alpha:]]+/[[:alpha:]]+,"
if ! get_hash "$docker_logs"; then
    echo "  ⚠️  [Country Jump] skipped: country details not available for comparison"
    hash1=""  # Mark as unavailable
fi

# Port change is detected
TIMEOUT=60
assert_keyword "Port change is detected" "port change detected: gluetun is .*, transmission is .*,  updating..."

# Transmission port updated successfully
TIMEOUT=60
assert_keyword "Transmission port update is successful" "success: transmission port updated successfully."

# Heartbeat is happening
TIMEOUT=120
assert_keyword "Heartbeat is happening" "heartbeat: .*"

# Gluetun and Transmission ports end up matching
TIMEOUT=60
assert_keyword "Gluetun and Transmission ports end up matching" "heartbeat: gluetun & transmission ports match"

# Transmission reports port is open (optional - depends on external services)
TIMEOUT=60
if ! check_docker_logs "Transmission reports port is open" ", Port is open: Yes$"; then
    echo "  ⚠️  [Transmission reports port is open] skipped: External port check service may be unavailable (non-critical)"
fi

# Country jump timer is running
TIMEOUT=60
assert_keyword "Country jump timer is running" "country jump timer: [0-9]+ minute\(s\) left on this server."

# Asking gluetun to disconnect
TIMEOUT=120
assert_keyword "Asking gluetun to disconnect" "asking gluetun to disconnect from .*,$"

# gluetrans must start the VPN again after stopping it: from gluetun v3.39 on, a VPN stopped
# through the control server stays stopped (gluetun v3.38 may restart it by itself, hence "already ...")
TIMEOUT=60
assert_keyword "Asking gluetun to reconnect" "gluetun start request: (running|starting|already running|already starting)$"

# gluetun must come back: a second "gluetun is active" line after the disconnect.
# Matching the pattern alone is not enough, the first connection already logged it.
TIMEOUT=300 # reconnecting can take a while
end_time=$((SECONDS+TIMEOUT))
active_count=0
while [ $SECONDS -lt $end_time ]; do
    docker_logs=$(docker compose -f "$COMPOSE_FILE" logs "$SERVICE_NAME" 2>&1 | tac)
    active_count=$(echo "$docker_logs" | grep -c "gluetun is active, country details")
    [ "$active_count" -ge 2 ] && break
    sleep 1
done
if [ "$active_count" -ge 2 ]; then
    echo "  👍🏻 [Gluetun reconnects after the disconnect] passed: gluetun is active again."
else
    echo "  😵 [Gluetun reconnects after the disconnect] failed: gluetun was not active again within $TIMEOUT seconds."
    exit 1
fi

# Compare country details before and after the jump (non-critical: the same country may be picked again)
if [ -n "$hash1" ]; then
    HASH_PATTERN="country details: [[:alpha:]]+/[[:alpha:]]+,"
    # docker_logs is newest first, so this picks up the details of the reconnection
    if get_hash "$docker_logs"; then
        if [ "$hash1" = "$hash2" ]; then
            echo "  ⚠️  [Country Jump] warning: gluetun reconnected to the same country (random selection)"
        else
            echo "  👍🏻 [Country Jump] passed: country hashes are different."
        fi
    else
        echo "  ⚠️  [Country Jump] skipped: country details not available after reconnection"
    fi
else
    echo "  ⚠️  [Country Jump] skipped: initial country details were not available"
fi

### END
exit 0

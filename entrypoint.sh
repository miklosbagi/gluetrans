#!/bin/bash

# GlueTrans: A Gluetun + Transmission + VPN peer port updater
# Please take a look at https://github.com/miklosbagi/gluetrans for more information.
# Further recommended reading:
# - GlueTun: https://github.com/qdm12/gluetun-wiki
# - PIA VPN: https://github.com/qdm12/gluetun-wiki/blob/main/setup/providers/private-internet-access.md
# - ProtonVPN: https://github.com/qdm12/gluetun-wiki/blob/main/setup/providers/protonvpn.md
# - Control server: https://github.com/qdm12/gluetun-wiki/blob/main/setup/advanced/control-server.md
# - Port forwarding: https://github.com/qdm12/gluetun-wiki/blob/main/setup/options/port-forwarding.md

# Mandatory env vars, please set these:
# GLUETUN_CONTROL_ENDPOINT
# GLUETUN_HEALTH_ENDPOINT
# GLUETUN_CONTROL_API_KEY
# TRANSMISSION_ENDPOINT
# TRANSMISSION_USER
# TRANSMISSION_PASS
#
# Optional security/debugging env vars:
# DEBUG: Set to 1 to keep sensitive env vars visible for debugging (default: 0)
# SANITIZE_LOGS: Set to 1 to omit sensitive information from logs (default: 0)
# Optional timeouts (issue #89): avoid long blocks when Gluetun/Transmission are slow
# CURL_API_TIMEOUT: max seconds for curl to Gluetun API and country endpoints (default: 10)
# RPC_TIMEOUT: max seconds for transmission-remote RPC calls (default: 15)
GLUETUN_PICK_NEW_SERVER_AFTER=${GLUETUN_PICK_NEW_SERVER_AFTER:-10}
PEERPORT_CHECK_INTERVAL=${PEERPORT_CHECK_INTERVAL:-15}
STANDARD_WAIT_TIME=${STANDARD_WAIT_TIME:-5}
# Timeouts for external calls to avoid long blocks (issue #89)
CURL_API_TIMEOUT=${CURL_API_TIMEOUT:-10}
RPC_TIMEOUT=${RPC_TIMEOUT:-15}

FORCED_COUNTRY_JUMP=${FORCED_COUNTRY_JUMP:-0}
FORCE_JUMP_INTERVAL=$((FORCED_COUNTRY_JUMP * 60))

# For secure run
SANITIZE_LOGS=${SANITIZE_LOGS:-0}
DEBUG=${DEBUG:-0}

# Country detection
COUNTRY_DETECT_ENDPOINTS="http://ipinfo.io,http://ifconfig.co/json"

# constants
tag="gt"
country_jump_timer=0
gluetun_port_fail_count=0
transmission_port_fail_count=0

required_vars=(
    GLUETUN_CONTROL_ENDPOINT
    GLUETUN_CONTROL_API_KEY
    TRANSMISSION_ENDPOINT
    TRANSMISSION_USER
    TRANSMISSION_PASS
    GLUETUN_HEALTH_ENDPOINT
)

# general logging to stdout (docker friendly)
log () {
    stamp=$(date +"%b %d %H:%M:%S")
    # handle log sanitization
    if [[ "$SANITIZE_LOGS" -ne 0 ]] && [[ "$2" != "" ]]; then
        echo "$stamp [$tag] $1" | sed -E "$2" >> /proc/1/fd/1
    else
        echo "$stamp [$tag] $1" >> /proc/1/fd/1
    fi
}

# get current connection country
get_connection_country() {
    IFS=',' read -ra endpoints <<< "${COUNTRY_DETECT_ENDPOINTS}"
    retries=3
    for endpoint in "${endpoints[@]}"; do
        for ((i=0; i<retries; i++)); do
            country=$(curl -s -m "$CURL_API_TIMEOUT" "$endpoint" | jq -r '.timezone' 2>&1) || country=$(curl -s -m "$CURL_API_TIMEOUT" "$endpoint" | jq -r '.time_zone' 2>&1)
            if [[ $country != *"parse error"* ]]; then
                echo "$country"
                return 0
            fi
            log "Error occurred while fetching the country from $endpoint, attempt $((i + 1)) of $retries"
            sleep 1
        done
    done
    log "Unable to retrieve country information from any of the endpoints."
    echo "unknown"
}

# hash sensitive info
hash_sensitive_info() {
    echo "${RANDOM}${1}${RANDOM}" | sha256sum | awk '{print $1}'
}

# wait for gluetun to become healthy
wait_for_gluetun() {
    until curl -s -m "$STANDARD_WAIT_TIME" -o /dev/null -w "%{http_code}" "$GLUETUN_HEALTH_ENDPOINT" | grep -q 200; do
        log "waiting for gluetun to establish connection..."
        sleep "$STANDARD_WAIT_TIME"
    done
    country_details=$(get_connection_country)
    hashed_country_details=$(hash_sensitive_info "$country_details")
    log "gluetun is active, country details: $country_details", "s#$country_details#$hashed_country_details#"
}

# get transmission peer port
get_transmission_port() {
    # transmission-remote -si layout: older "Listenport: PORT", newer "Listen port: PORT" (issue #94)
    transmission_response=$(timeout "$RPC_TIMEOUT" transmission-remote "$TRANSMISSION_ENDPOINT" -n "$_transmission_user":"$_transmission_pass" -si \
        | awk '/Listen port:/{print $3; exit} /Listenport/{print $2; exit}')
    if [ "$transmission_response" == "" ]; then
        log "transmission returned '$transmission_response', waiting for $gluetun_port to be picked up, retrying ($transmission_port_fail_count / $GLUETUN_PICK_NEW_SERVER_AFTER)...", "s#$gluetun_port#* OMITTED *#g"
        return 1
    else
        echo "$transmission_response"
    fi
}

# call the gluetun control server: the v3.41.0+ route first, then the older route.
# usage: gluetun_api METHOD NEW_PATH OLD_PATH [JSON_BODY]
# Prints the body of the first 2xx answer and returns 0; returns 1 if neither route answers 2xx.
# Status codes are checked rather than the body: v3.41+ answers the old routes with a
# "301 Moved Permanently" HTML page, which curl does not follow.
gluetun_api() {
    local method=$1 new_path=$2 old_path=$3 body=${4:-} path response code refused=""
    for path in "$new_path" "$old_path"; do
        local args=(-s -m "$CURL_API_TIMEOUT" -w '\n%{http_code}' -X "$method" -H "X-API-Key: $_gluetun_api_key")
        if [ -n "$body" ]; then
            args+=(-H "Content-Type: application/json" -d "$body")
        fi
        response=$(curl "${args[@]}" "$GLUETUN_CONTROL_ENDPOINT$path") || response=$'\n000'
        code=${response##*$'\n'}
        response=${response%$'\n'*}
        case "$code" in
            2??) echo "$response"; return 0 ;;
            401|403) refused="$refused \"$method $path\"" ;;
        esac
    done
    if [ -n "$refused" ]; then
        log "gluetun control server refused$refused (401/403): allow \"$method $new_path\" for gluetrans in gluetun's control server auth (config.toml role or HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE)."
    fi
    return 1
}

# get peer port from vpn via gluetun control server
get_gluetun_port() {
    local port
    gluetun_response=$(gluetun_api GET /v1/portforward /v1/openvpn/portforwarded)
    port=$(echo "$gluetun_response" | jq -r '.port // empty' 2>/dev/null)
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -eq 0 ]; then
        log "gluetun returned '$gluetun_response', retrying ($gluetun_port_fail_count / $GLUETUN_PICK_NEW_SERVER_AFTER)..."
        return 1
    fi
    echo "$port"
}

# get transmission peer port from rpc endpoint
update_transmission_port() {
    transmission_response=$(timeout "$RPC_TIMEOUT" transmission-remote "$TRANSMISSION_ENDPOINT" -n "$_transmission_user":"$_transmission_pass" -p "$1") || return 1
}

# check if transmission port is open
check_transmission_port_open() {
    transmission_response=$(timeout "$RPC_TIMEOUT" transmission-remote "$TRANSMISSION_ENDPOINT" -n "$_transmission_user":"$_transmission_pass" -pt) || return 1
    echo "$transmission_response"
}

# pick a new gluetun server
pick_new_gluetun_server() {
    log "asking gluetun to disconnect from $country_details", "s#$country_details#* OMITTED *#"

    # gluetun answers {"outcome":"stopped"}, or "already <status>" when the VPN was not running
    gluetun_server_response=$(gluetun_api PUT /v1/vpn/status /v1/openvpn/status '{"status":"stopped"}')
    log "gluetun stop request: $(echo "$gluetun_server_response" | jq -r '.outcome // empty' 2>/dev/null || true)"

    # Start the VPN again explicitly: a stopped VPN stays stopped (seen with gluetun v3.41.1), and the
    # health endpoint keeps answering 200 meanwhile, so waiting for health alone never brings it back.
    sleep "$STANDARD_WAIT_TIME"
    gluetun_server_response=$(gluetun_api PUT /v1/vpn/status /v1/openvpn/status '{"status":"running"}')
    outcome=$(echo "$gluetun_server_response" | jq -r '.outcome // empty' 2>/dev/null || true)
    if [ -z "$outcome" ]; then
        log "error: gluetun did not answer the start request ('$gluetun_server_response'), the VPN may stay stopped."
    else
        log "gluetun start request: $outcome"
    fi

    # this is fixed as ~ around this time it takes for gluetun to reconnect, this avoids some nag in logs
    sleep 15
    # just in case this takes longer than expected
    wait_for_gluetun
}

# exit of any env var is unset
for var in "${required_vars[@]}"; do
    if [[ -z "${!var}" ]]; then
        echo "$var is not set. please set the environment variable." >&2
        exit 1
    fi
done

# Store sensitive credentials in memory and remove from environment
# This prevents them from being visible via 'docker exec <container> env'
_gluetun_api_key="$GLUETUN_CONTROL_API_KEY"
_transmission_user="$TRANSMISSION_USER"
_transmission_pass="$TRANSMISSION_PASS"

# Unset sensitive environment variables (unless DEBUG mode is enabled)
if [[ "$DEBUG" != "1" ]]; then
    unset GLUETUN_CONTROL_API_KEY
    unset TRANSMISSION_USER
    unset TRANSMISSION_PASS
    log "security: sensitive environment variables removed from environment (stored in memory only)"
    
    # Verify the unset worked (for the main script process)
    if [[ -z "$GLUETUN_CONTROL_API_KEY" ]] && [[ -z "$TRANSMISSION_USER" ]] && [[ -z "$TRANSMISSION_PASS" ]]; then
        log "security: verified - sensitive vars are not accessible in main process environment"
    else
        log "warning: unset may not have worked as expected"
    fi
else
    log "debug: DEBUG=1, keeping sensitive environment variables visible"
fi

# wait for gluetun to wake up
wait_for_gluetun
log "monitoring..."

# main loop
while true; do
    sleep "$PEERPORT_CHECK_INTERVAL"
    
    # get gluetun port, and handle too many failures
    gluetun_port=$(get_gluetun_port) && gluetun_port_fail_count=0

    # get gluetun port, and handle too many failures
    if [ -z "$gluetun_port" ]; then 
        if [ "$gluetun_port_fail_count" == "$GLUETUN_PICK_NEW_SERVER_AFTER" ]; then
            log "gluetun port check failed $GLUETUN_PICK_NEW_SERVER_AFTER times, instructing gluetun to pick a new server."
            pick_new_gluetun_server
            gluetun_port_fail_count=0; 
        fi
        gluetun_port_fail_count=$((gluetun_port_fail_count + 1)); 
        continue; 
    fi

    # get transmission port
    transmission_port=$(get_transmission_port) && transmission_port_fail_count=0
    if [ -z "$transmission_port" ]; then 
        if [ "$transmission_port_fail_count" == "$GLUETUN_PICK_NEW_SERVER_AFTER" ]; then
            log "transmission port check failed $GLUETUN_PICK_NEW_SERVER_AFTER times, instructing gluetun to pick a new server."
            pick_new_gluetun_server
            gluetun_port_fail_count=0;
            transmission_port_fail_count=0;
        fi
        transmission_port_fail_count=$((transmission_port_fail_count + 1)); 
        continue; 
    fi

    # check if forced country jump is needed
    if [[ $FORCED_COUNTRY_JUMP -ne 0 ]]; then
        # increment country jump timer
        country_jump_timer=$((country_jump_timer + PEERPORT_CHECK_INTERVAL))
        log "country jump timer: $(( (FORCE_JUMP_INTERVAL - country_jump_timer) / 60 )) minute(s) left on this server."

        if [[ $country_jump_timer -ge $FORCE_JUMP_INTERVAL ]]; then
            log "countryjump: forcing gluetun to pick a new server after $FORCED_COUNTRY_JUMP minute(s)."
            pick_new_gluetun_server
            country_jump_timer=0
            continue;
        fi
    fi

    # check for port change, and instruct transmission to pick enanble new port
    if [ "$gluetun_port" != "$transmission_port" ] || [ "$is_open" != "Port is open: Yes" ]; then
        log "port change detected: gluetun is $gluetun_port, transmission is $transmission_port, $is_open updating..." "s#$gluetun_port, transmission is $transmission_port#* OMITTED *, transmission is * OMITTED *#"
        update_transmission_port "$gluetun_port"

        # wait for transmission port to update
        attempt=0
        while [ "$attempt" -lt 5 ]; do
            sleep "$STANDARD_WAIT_TIME"
            is_open=$(check_transmission_port_open)
            if [ "$is_open" == "Port is open: Yes" ]; then
                break
            fi
            log "waiting for transmission port to update ($attempt/5)..."
            update_transmission_port "$gluetun_port"
            attempt=$((attempt + 1))
        done

        # check if transmission port updated successfully
        new_transmission_port=$(get_transmission_port)
        if [ "$new_transmission_port" != "$gluetun_port" ]; then
            log "error: transmission port update failed."
        else
            log "success: transmission port updated successfully."
            # reset country jump timer
            country_jump_timer=0
        fi

    else
        is_open=$(check_transmission_port_open)
        log "heartbeat: gluetun & transmission ports match ($new_transmission_port), $is_open" "s#\([0-9]+\)#\(* OMITTED *\)#"
    fi
done

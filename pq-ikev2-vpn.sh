#!/usr/bin/env bash
set -euo pipefail
umask 077

INSTALL_LOG_DIR="/var/log/pq-ikev2"
INSTALL_LOG="${PQ_IKEV2_INSTALL_LOG:-}"
if [[ ${PQ_IKEV2_LOGGED:-0} != 1 || -z $INSTALL_LOG ]] &&
   [[ $EUID -eq 0 && -t 0 ]]; then
    if [[ -L $INSTALL_LOG_DIR ]] ||
       ! install -d -o root -g root -m 700 "$INSTALL_LOG_DIR" ||
       ! chown root:root "$INSTALL_LOG_DIR" ||
       ! chmod 700 "$INSTALL_LOG_DIR"; then
        echo "Error: Could not create the installer log directory: ${INSTALL_LOG_DIR}." >&2
        exit 1
    fi
    LOG_TIMESTAMP=$(date -u '+%Y%m%dT%H%M%SZ') || {
        echo "Error: Could not determine the time for the installer log filename." >&2
        exit 1
    }
    INSTALL_LOG="${INSTALL_LOG_DIR}/installer-${LOG_TIMESTAMP}-$$.log"
    if ! (umask 077; set -o noclobber; : > "$INSTALL_LOG") ||
       ! chmod 600 "$INSTALL_LOG"; then
        echo "Error: Could not create a private installer log at ${INSTALL_LOG}." >&2
        exit 1
    fi
    {
        printf '%s\n' "Post-Quantum IKEv2 VPN installer log"
        printf 'Started: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
        printf 'Host: %s\n' "$(hostname)"
        printf 'Script: %s\n' "$0"
        printf '%s\n\n' "Installer and child-process output follows."
    } >> "$INSTALL_LOG" || {
        echo "Error: Could not write the installer log: ${INSTALL_LOG}." >&2
        exit 1
    }
    printf 'Installer log: %s\n' "$INSTALL_LOG"

    WRAPPER_SIGNAL_STATUS=0
    trap 'WRAPPER_SIGNAL_STATUS=130' INT
    trap 'WRAPPER_SIGNAL_STATUS=143' TERM
    trap 'WRAPPER_SIGNAL_STATUS=129' HUP
    set +e
    PQ_IKEV2_LOGGED=1 PQ_IKEV2_INSTALL_LOG="$INSTALL_LOG" \
        "$BASH" "$0" "$@" 2>&1 | (trap '' INT TERM HUP; exec tee -a "$INSTALL_LOG")
    PIPE_STATUS=("${PIPESTATUS[@]}")
    set -e
    INSTALL_STATUS=${PIPE_STATUS[0]}
    TEE_STATUS=${PIPE_STATUS[1]}
    if [[ $WRAPPER_SIGNAL_STATUS -ne 0 ]]; then
        INSTALL_STATUS=$WRAPPER_SIGNAL_STATUS
    fi
    if [[ $TEE_STATUS -ne 0 ]]; then
        echo "Error: The installer log could not be written completely." >&2
        INSTALL_STATUS=1
    fi

    if [[ $INSTALL_STATUS -eq 0 ]]; then
        if ! printf '[%s] INFO  Installer exited successfully.\n' \
            "$(date '+%Y-%m-%dT%H:%M:%S%z')" >> "$INSTALL_LOG"; then
            echo "Warning: Could not write the final success marker to ${INSTALL_LOG}." >&2
        fi
    else
        printf '[%s] ERROR Installer exited with status %s.\n' \
            "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$INSTALL_STATUS" >> "$INSTALL_LOG" || true
        printf 'Installation failed. Diagnostic log: %s\n' "$INSTALL_LOG" >&2
    fi
    exit "$INSTALL_STATUS"
fi

CURRENT_INSTALL_STAGE="startup"
installer_log_event() {
    local LEVEL="$1" MESSAGE="$2"
    printf '[%s] %-5s [stage=%s] %s\n' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$LEVEL" \
        "$CURRENT_INSTALL_STAGE" "$MESSAGE"
}

installer_error_trap() {
    local STATUS="$1" COMMAND="${2%%[[:space:]]*}"
    installer_log_event ERROR \
        "Command '${COMMAND:-unknown}' failed with status ${STATUS}."
}

systemd_unit_directory() {
    local UNIT_DIRECTORY CANDIDATE

    UNIT_DIRECTORY=$(pkg-config --variable=systemdsystemunitdir systemd 2>/dev/null || true)
    if [[ -n $UNIT_DIRECTORY && -d $UNIT_DIRECTORY ]]; then
        printf '%s\n' "$UNIT_DIRECTORY"
        return 0
    fi

    for CANDIDATE in /usr/lib/systemd/system /lib/systemd/system; do
        if [[ -d $CANDIDATE ]]; then
            printf '%s\n' "$CANDIDATE"
            return 0
        fi
    done
    return 1
}

write_pq_ike_fragmentation_config() {
    cat > "$1" <<'EOF'
charon {
    fragment_size_v4 = 576
}
EOF
}

ensure_pq_ike_fragmentation_config() {
    local CONFIG_FILE="/etc/strongswan.d/pq-vpn.conf" CONFIG_TMP

    if ! mkdir -p /etc/strongswan.d; then
        echo "Error: Could not create /etc/strongswan.d." >&2
        return 1
    fi
    if ! CONFIG_TMP=$(mktemp /etc/strongswan.d/pq-vpn.conf.XXXXXX); then
        echo "Error: Could not create the IPv4 IKE fragmentation configuration." >&2
        return 1
    fi
    if ! write_pq_ike_fragmentation_config "$CONFIG_TMP" ||
       ! chmod 644 "$CONFIG_TMP"; then
        rm -f -- "$CONFIG_TMP"
        echo "Error: Could not prepare the IPv4 IKE fragmentation configuration." >&2
        return 1
    fi
    if [[ -e $CONFIG_FILE || -L $CONFIG_FILE ]]; then
        if cmp -s "$CONFIG_TMP" "$CONFIG_FILE"; then
            if ! rm -f -- "$CONFIG_TMP"; then
                echo "Error: Could not remove temporary configuration ${CONFIG_TMP}." >&2
                return 1
            fi
            return 0
        fi
        if ! rm -f -- "$CONFIG_TMP"; then
            echo "Error: Could not remove temporary configuration ${CONFIG_TMP}." >&2
        fi
        echo "Error: ${CONFIG_FILE} exists with different settings; refusing to overwrite it." >&2
        return 1
    fi
    if ! mv -- "$CONFIG_TMP" "$CONFIG_FILE"; then
        if ! rm -f -- "$CONFIG_TMP"; then
            echo "Error: Could not remove temporary configuration ${CONFIG_TMP}." >&2
        fi
        echo "Error: Could not install ${CONFIG_FILE}." >&2
        return 1
    fi
}

if [[ -n $INSTALL_LOG ]]; then
    set -E
    trap 'installer_error_trap "$?" "$BASH_COMMAND"' ERR
    installer_log_event INFO "Installer process started."
fi

# --- CONFIGURATION ---
VPN_DOMAIN=""
INITIAL_CLIENT="default"
STRONGSWAN_VER="6.2.0"
VPN_SERVER_IP="172.22.16.1"
VPN_SUBNET="172.22.16.0/20"
VPN_CLIENT_POOL="172.22.16.2-172.22.31.254"
VPN_IPV6_SUBNET="fd10:10:10::/64"
DNS_SERVERS=""
IPV6_MODE_FILE="/etc/swanctl/pq-vpn-ipv6-enabled"
IPV6_ENABLED=1
if [[ -r $IPV6_MODE_FILE ]]; then
    read -r IPV6_ENABLED < "$IPV6_MODE_FILE"
    if [[ $IPV6_ENABLED != 0 && $IPV6_ENABLED != 1 ]]; then
        echo "Error: Invalid IPv6 mode in ${IPV6_MODE_FILE}."
        exit 1
    fi
fi

run_firewall_command() {
    local TOOL="$1"
    shift
    local ACTION_INDEX=-1 INDEX
    local -a COMMAND=("$@") CHECK_COMMAND INVERSE_COMMAND

    for INDEX in "${!COMMAND[@]}"; do
        case "${COMMAND[$INDEX]}" in
            -C|-I|-A|-D)
                ACTION_INDEX="$INDEX"
                break
                ;;
        esac
    done
    if [[ ${INSTALL_TXN_ACTIVE:-0} -eq 1 &&
          $ACTION_INDEX -ge 0 &&
          ( ${COMMAND[$ACTION_INDEX]} == -I || ${COMMAND[$ACTION_INDEX]} == -A ) ]]; then
        CHECK_COMMAND=("${COMMAND[@]}")
        CHECK_COMMAND[$ACTION_INDEX]=-C
        if "$TOOL" "${CHECK_COMMAND[@]}" >/dev/null 2>&1; then
            return 0
        fi
        INVERSE_COMMAND=("${COMMAND[@]}")
        INVERSE_COMMAND[$ACTION_INDEX]=-D
        txn_record_firewall_rule "$TOOL" "${INVERSE_COMMAND[@]}" || return 1
        "$TOOL" "${COMMAND[@]}" || return 1
        return 0
    fi
    "$TOOL" "${COMMAND[@]}"
}

client_server_access_rule() {
    run_firewall_command iptables "$1" INPUT \
        -m iprange --src-range "$VPN_CLIENT_POOL" \
        -d "$VPN_SERVER_IP" \
        -m policy --dir in --pol ipsec \
        -j ACCEPT
}

client_server_block_rule() {
    run_firewall_command iptables "$1" INPUT \
        -m iprange --src-range "$VPN_CLIENT_POOL" \
        -d "$VPN_SERVER_IP" \
        -m policy --dir in --pol ipsec \
        -j DROP
}

client_server_access_enabled() {
    client_server_access_rule -C 2>/dev/null
}

set_client_server_access_state() {
    local DESIRED_STATE="$1"

    while client_server_access_rule -C 2>/dev/null; do
        if ! client_server_access_rule -D; then
            echo "Error: Could not remove VPN client access rule."
            return 1
        fi
    done
    while client_server_block_rule -C 2>/dev/null; do
        if ! client_server_block_rule -D; then
            echo "Error: Could not remove VPN client access block rule."
            return 1
        fi
    done

    if [[ $DESIRED_STATE == enabled ]]; then
        if ! client_server_access_rule -I; then
            echo "Error: Could not add VPN client access rule."
            return 1
        fi
    elif ! client_server_block_rule -I; then
        echo "Error: Could not add VPN client access block rule."
        return 1
    fi
}

remove_legacy_client_server_access_rule() {
    local CHANGED=0 LEGACY_RULE_REMOVED=0

    while iptables -C INPUT -s "$VPN_SUBNET" -d "$VPN_SERVER_IP" -j ACCEPT 2>/dev/null; do
        if ! iptables -D INPUT -s "$VPN_SUBNET" -d "$VPN_SERVER_IP" -j ACCEPT; then
            echo "Error: Could not remove the legacy unrestricted VPN-client access rule."
            return 1
        fi
        CHANGED=1
        LEGACY_RULE_REMOVED=1
    done

    if client_server_access_enabled; then
        while client_server_block_rule -C 2>/dev/null; do
            if ! client_server_block_rule -D; then
                echo "Error: Could not remove the default VPN-client access block."
                return 1
            fi
            CHANGED=1
        done
    elif ! client_server_block_rule -C 2>/dev/null; then
        if ! client_server_block_rule -I; then
            echo "Error: Could not install the default VPN-client access block."
            return 1
        fi
        CHANGED=1
    fi

    if [[ $CHANGED -eq 1 ]]; then
        if ! netfilter-persistent save; then
            echo "Error: Could not persist the VPN-client access firewall state; legacy access may return after reboot."
            return 1
        fi
        if [[ $LEGACY_RULE_REMOVED -eq 1 ]]; then
            echo "Removed the legacy unrestricted VPN-client access rule."
        else
            echo "Enforced the default-disabled VPN-client access policy."
        fi
    fi
}

toggle_client_server_access() {
    local CONFIRM CURRENT_STATE DESIRED_STATE

    if client_server_access_enabled; then
        CURRENT_STATE="enabled"
        DESIRED_STATE="disabled"
        read -r -p "Disable all-port VPN client access to ${VPN_SERVER_IP}? [Y/n]: " CONFIRM
        case "$CONFIRM" in
            n|N|no|NO)
                echo "VPN client access to the server remains enabled."
                return 0
                ;;
        esac
    else
        CURRENT_STATE="disabled"
        DESIRED_STATE="enabled"
        read -r -p "Enable all-port VPN client access to ${VPN_SERVER_IP}? [y/N]: " CONFIRM
        case "$CONFIRM" in
            y|Y|yes|YES)
                ;;
            *)
                echo "VPN client access to the server remains disabled."
                return 0
                ;;
        esac
    fi

    if ! set_client_server_access_state "$DESIRED_STATE"; then
        return 1
    fi
    if ! netfilter-persistent save; then
        if ! set_client_server_access_state "$CURRENT_STATE"; then
            echo "Error: Could not restore the previous VPN-client access state."
        fi
        echo "Error: Could not save the updated firewall state."
        return 1
    fi

    if [[ $DESIRED_STATE == enabled ]]; then
        echo "VPN clients can access services on ${VPN_SERVER_IP}; restrict this in the host firewall if needed."
    else
        echo "VPN clients are blocked from accessing services on ${VPN_SERVER_IP}."
    fi
}

client_peer_rule_v4() {
    run_firewall_command iptables "$1" FORWARD -s "$VPN_SUBNET" -d "$VPN_SUBNET" -j "$2"
}

client_peer_rule_v6() {
    run_firewall_command ip6tables "$1" FORWARD -s "$VPN_IPV6_SUBNET" -d "$VPN_IPV6_SUBNET" -j "$2"
}

client_peer_access_allowed() {
    client_peer_rule_v4 -C ACCEPT 2>/dev/null || return 1
    [[ $IPV6_ENABLED -eq 0 ]] || client_peer_rule_v6 -C ACCEPT 2>/dev/null
}

set_client_peer_access_state() {
    local DESIRED_STATE="$1" VERDICT

    if [[ $DESIRED_STATE == blocked ]]; then
        VERDICT="DROP"
    else
        VERDICT="ACCEPT"
    fi

    while client_peer_rule_v4 -C ACCEPT 2>/dev/null; do
        if ! client_peer_rule_v4 -D ACCEPT; then
            echo "Error: Could not remove the IPv4 client-peer rule."
            return 1
        fi
    done
    while client_peer_rule_v4 -C DROP 2>/dev/null; do
        if ! client_peer_rule_v4 -D DROP; then
            echo "Error: Could not remove the IPv4 client-peer rule."
            return 1
        fi
    done
    if [[ $IPV6_ENABLED -eq 1 ]]; then
        while client_peer_rule_v6 -C ACCEPT 2>/dev/null; do
            if ! client_peer_rule_v6 -D ACCEPT; then
                echo "Error: Could not remove the IPv6 client-peer rule."
                return 1
            fi
        done
        while client_peer_rule_v6 -C DROP 2>/dev/null; do
            if ! client_peer_rule_v6 -D DROP; then
                echo "Error: Could not remove the IPv6 client-peer rule."
                return 1
            fi
        done
    fi

    if ! client_peer_rule_v4 -I "$VERDICT"; then
        echo "Error: Could not install the IPv4 client-peer rule."
        return 1
    fi
    if [[ $IPV6_ENABLED -eq 1 ]]; then
        if ! client_peer_rule_v6 -I "$VERDICT"; then
            echo "Error: Could not install the IPv6 client-peer rule."
            return 1
        fi
    fi
}

client_to_client_isolation_enabled() {
    client_peer_rule_v4 -C DROP 2>/dev/null || return 1
    [[ $IPV6_ENABLED -eq 0 ]] || client_peer_rule_v6 -C DROP 2>/dev/null
}

ensure_client_to_client_isolation() {
    local CHANGED=0

    if client_peer_access_allowed; then
        while client_peer_rule_v4 -C DROP 2>/dev/null; do
            if ! client_peer_rule_v4 -D DROP; then
                echo "Error: Could not reconcile the IPv4 client-peer firewall state."
                return 1
            fi
            CHANGED=1
        done
        if [[ $IPV6_ENABLED -eq 1 ]]; then
            while client_peer_rule_v6 -C DROP 2>/dev/null; do
                if ! client_peer_rule_v6 -D DROP; then
                    echo "Error: Could not reconcile the IPv6 client-peer firewall state."
                    return 1
                fi
                CHANGED=1
            done
        fi
    else
        while client_peer_rule_v4 -C ACCEPT 2>/dev/null; do
            if ! client_peer_rule_v4 -D ACCEPT; then
                echo "Error: Could not remove the IPv4 client-peer allow rule."
                return 1
            fi
            CHANGED=1
        done
        if [[ $IPV6_ENABLED -eq 1 ]]; then
            while client_peer_rule_v6 -C ACCEPT 2>/dev/null; do
                if ! client_peer_rule_v6 -D ACCEPT; then
                    echo "Error: Could not remove the IPv6 client-peer allow rule."
                    return 1
                fi
                CHANGED=1
            done
        fi
        if ! client_peer_rule_v4 -C DROP 2>/dev/null; then
            if ! client_peer_rule_v4 -I DROP; then
                echo "Error: Could not install the IPv4 client-peer block."
                return 1
            fi
            CHANGED=1
        fi
        if [[ $IPV6_ENABLED -eq 1 ]]; then
            if ! client_peer_rule_v6 -C DROP 2>/dev/null; then
                if ! client_peer_rule_v6 -I DROP; then
                    echo "Error: Could not install the IPv6 client-peer block."
                    return 1
                fi
                CHANGED=1
            fi
        fi
    fi

    if [[ $CHANGED -eq 1 ]] && ! netfilter-persistent save; then
        echo "Error: Could not persist the client-to-client firewall state."
        return 1
    fi
}

toggle_client_to_client_isolation() {
    local CURRENT_STATE DESIRED_STATE CONFIRM IP_FAMILIES="IPv4"
    if [[ $IPV6_ENABLED -eq 1 ]]; then
        IP_FAMILIES="IPv4 and IPv6"
    fi

    if client_to_client_isolation_enabled; then
        CURRENT_STATE="blocked"
        DESIRED_STATE="allowed"
        read -r -p "Allow VPN clients to communicate with each other over ${IP_FAMILIES}? [y/N]: " CONFIRM
        case "$CONFIRM" in
            y|Y|yes|YES)
                ;;
            *)
                echo "Client-to-client traffic remains blocked."
                return 0
                ;;
        esac
    else
        CURRENT_STATE="allowed"
        DESIRED_STATE="blocked"
        read -r -p "Block VPN clients from communicating with each other over ${IP_FAMILIES}? [Y/n]: " CONFIRM
        case "$CONFIRM" in
            n|N|no|NO)
                echo "Client-to-client traffic remains allowed."
                return 0
                ;;
        esac
    fi

    if ! set_client_peer_access_state "$DESIRED_STATE"; then
        return 1
    fi
    if ! netfilter-persistent save; then
        if ! set_client_peer_access_state "$CURRENT_STATE"; then
            echo "Error: Could not restore the previous client-to-client firewall state."
        fi
        echo "Error: Could not save the updated client-to-client firewall state."
        return 1
    fi

    if [[ $DESIRED_STATE == blocked ]]; then
        echo "Client-to-client traffic is blocked over ${IP_FAMILIES}."
    else
        echo "Client-to-client traffic is allowed over ${IP_FAMILIES}."
    fi
}

server_to_client_rule() {
    local ACTION="$1" FAMILY="$2" DIRECTION="$3" VERDICT="$4" TOOL

    if [[ $FAMILY == ipv4 ]]; then
        TOOL="iptables"
        if [[ $DIRECTION == output ]]; then
            run_firewall_command "$TOOL" "$ACTION" OUTPUT -m iprange --dst-range "$VPN_CLIENT_POOL" \
                -m conntrack --ctdir ORIGINAL -j "$VERDICT"
        else
            run_firewall_command "$TOOL" "$ACTION" FORWARD ! -s "$VPN_SUBNET" \
                -m iprange --dst-range "$VPN_CLIENT_POOL" \
                -m conntrack --ctdir ORIGINAL -j "$VERDICT"
        fi
    else
        TOOL="ip6tables"
        if [[ $DIRECTION == output ]]; then
            run_firewall_command "$TOOL" "$ACTION" OUTPUT -d "$VPN_IPV6_SUBNET" \
                -m conntrack --ctdir ORIGINAL -j "$VERDICT"
        else
            run_firewall_command "$TOOL" "$ACTION" FORWARD ! -s "$VPN_IPV6_SUBNET" -d "$VPN_IPV6_SUBNET" \
                -m conntrack --ctdir ORIGINAL -j "$VERDICT"
        fi
    fi
}

server_to_client_access_allowed() {
    server_to_client_rule -C ipv4 output ACCEPT 2>/dev/null || return 1
    server_to_client_rule -C ipv4 forward ACCEPT 2>/dev/null || return 1
    [[ $IPV6_ENABLED -eq 0 ]] ||
        { server_to_client_rule -C ipv6 output ACCEPT 2>/dev/null &&
            server_to_client_rule -C ipv6 forward ACCEPT 2>/dev/null; }
}

server_to_client_state_matches() {
    local VERDICT="$1" OTHER_VERDICT FAMILY DIRECTION
    local -a FAMILIES=(ipv4)

    if [[ $VERDICT == DROP ]]; then
        OTHER_VERDICT="ACCEPT"
    else
        OTHER_VERDICT="DROP"
    fi

    if [[ $IPV6_ENABLED -eq 1 ]]; then
        FAMILIES+=(ipv6)
    fi

    for FAMILY in "${FAMILIES[@]}"; do
        for DIRECTION in output forward; do
            server_to_client_rule -C "$FAMILY" "$DIRECTION" "$VERDICT" 2>/dev/null || return 1
            if server_to_client_rule -C "$FAMILY" "$DIRECTION" "$OTHER_VERDICT" 2>/dev/null; then
                return 1
            fi
        done
    done
    return 0
}

set_server_to_client_state() {
    local VERDICT="$1" FAMILY DIRECTION VERDICT_TO_REMOVE
    local -a FAMILIES=(ipv4)

    if [[ $IPV6_ENABLED -eq 1 ]]; then
        FAMILIES+=(ipv6)
    fi

    for FAMILY in "${FAMILIES[@]}"; do
        for DIRECTION in output forward; do
            for VERDICT_TO_REMOVE in ACCEPT DROP; do
                while server_to_client_rule -C "$FAMILY" "$DIRECTION" "$VERDICT_TO_REMOVE" 2>/dev/null; do
                    if ! server_to_client_rule -D "$FAMILY" "$DIRECTION" "$VERDICT_TO_REMOVE"; then
                        echo "Error: Could not remove the ${FAMILY} ${DIRECTION} server-to-client rule."
                        return 1
                    fi
                done
            done
            if ! server_to_client_rule -I "$FAMILY" "$DIRECTION" "$VERDICT"; then
                echo "Error: Could not install the ${FAMILY} ${DIRECTION} server-to-client rule."
                return 1
            fi
        done
    done
    return 0
}

ensure_server_to_client_default() {
    local DESIRED_VERDICT

    if server_to_client_state_matches DROP || server_to_client_state_matches ACCEPT; then
        return 0
    fi
    if server_to_client_access_allowed; then
        DESIRED_VERDICT="ACCEPT"
    else
        DESIRED_VERDICT="DROP"
    fi
    if ! set_server_to_client_state "$DESIRED_VERDICT"; then
        return 1
    fi
    if ! netfilter-persistent save; then
        echo "Error: Could not persist the server-to-client firewall state."
        return 1
    fi
    if [[ $DESIRED_VERDICT == DROP ]]; then
        echo "Enforced client-initiated-only access to VPN clients."
    fi
    return 0
}

toggle_server_to_client_access() {
    local CURRENT_VERDICT DESIRED_VERDICT CONFIRM IP_FAMILIES="IPv4"
    if [[ $IPV6_ENABLED -eq 1 ]]; then
        IP_FAMILIES="IPv4 and IPv6"
    fi

    if server_to_client_access_allowed; then
        CURRENT_VERDICT="ACCEPT"
        DESIRED_VERDICT="DROP"
        read -r -p "Block new server-originated and server-side-forwarded connections to VPN clients over ${IP_FAMILIES}? Client-initiated replies remain allowed. [Y/n]: " CONFIRM
        case "$CONFIRM" in
            n|N|no|NO)
                echo "New server-to-client connections remain allowed."
                return 0
                ;;
        esac
    else
        CURRENT_VERDICT="DROP"
        DESIRED_VERDICT="ACCEPT"
        read -r -p "Allow new server-originated and server-side-forwarded connections to VPN clients over ${IP_FAMILIES}? [y/N]: " CONFIRM
        case "$CONFIRM" in
            y|Y|yes|YES)
                ;;
            *)
                echo "New server-to-client connections remain blocked."
                return 0
                ;;
        esac
    fi

    if ! set_server_to_client_state "$DESIRED_VERDICT"; then
        return 1
    fi
    if ! netfilter-persistent save; then
        if ! set_server_to_client_state "$CURRENT_VERDICT"; then
            echo "Error: Could not restore the previous server-to-client firewall state."
        fi
        echo "Error: Could not save the updated server-to-client firewall state."
        return 1
    fi
    if [[ $DESIRED_VERDICT == DROP ]]; then
        echo "New server-to-client connections are blocked; client-initiated replies remain allowed."
    else
        echo "New server-to-client connections are allowed."
    fi
}

if [[ $EUID -ne 0 ]]; then
   echo "Error: Please run this script as root."
   exit 1
fi

if [[ ! -t 0 ]]; then
    echo "Error: This installer requires an interactive terminal."
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "Error: This installer requires apt-get on Debian or Ubuntu."
    exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: This installer requires a Debian/Ubuntu system with systemd."
    exit 1
fi

PREREQUISITE_PACKAGES=()
if ! command -v flock >/dev/null 2>&1; then
    PREREQUISITE_PACKAGES+=(util-linux)
fi
if ! command -v sysctl >/dev/null 2>&1; then
    PREREQUISITE_PACKAGES+=(procps)
fi
if [[ ${#PREREQUISITE_PACKAGES[@]} -gt 0 ]]; then
    printf 'Installing missing prerequisite packages:'
    printf ' %s' "${PREREQUISITE_PACKAGES[@]}"
    echo
    if ! apt-get update ||
       ! DEBIAN_FRONTEND=noninteractive apt-get \
           -o Dpkg::Options::=--force-confold upgrade -y ||
       ! DEBIAN_FRONTEND=noninteractive apt-get install -y \
           "${PREREQUISITE_PACKAGES[@]}"; then
        echo "Error: Could not install all required prerequisite packages." >&2
        exit 1
    fi
fi
if ! command -v flock >/dev/null 2>&1 || ! command -v sysctl >/dev/null 2>&1; then
    echo "Error: Required installer tools are still unavailable after package setup." >&2
    exit 1
fi
exec 9>/run/lock/pq-ikev2-installer.lock
if ! flock -n 9; then
    echo "Error: Another installer or management session is already running."
    exit 1
fi

manage_clients() {
    while true; do
        ui_header "CLIENT MANAGEMENT" "Client identities, credentials, and profile exports"
        ui_option 1 "Add client"
        ui_option 2 "Revoke client"
        ui_option 3 "List clients and active sessions"
        ui_option 4 "Get client profiles"
        ui_option 5 "Back to the main menu"
        printf '\n'
        read -r -p "Select an option [1-5]: " CLIENT_ACTION
        case "$CLIENT_ACTION" in
            1)
                read -r -p "New client name: " CLIENT_NAME
                if ! /usr/local/bin/pq-vpn-client add "$CLIENT_NAME"; then
                    echo "Client add failed; see the error above."
                fi
                ;;
            2)
                read -r -p "Client name to revoke: " CLIENT_NAME
                read -r -p "Revoke '${CLIENT_NAME}'? [y/N]: " CONFIRM
                case "$CONFIRM" in
                    y|Y|yes|YES)
                        if ! /usr/local/bin/pq-vpn-client revoke "$CLIENT_NAME"; then
                            echo "Client revocation failed; see the error above."
                        fi
                        ;;
                    *)
                        echo "Revocation cancelled."
                        ;;
                esac
                ;;
            3)
                if ! /usr/local/bin/pq-vpn-client list; then
                    echo "Client listing failed; see the error above."
                fi
                ;;
            4)
                read -r -p "Client name: " CLIENT_NAME
                if ! /usr/local/bin/pq-vpn-client profiles "$CLIENT_NAME"; then
                    echo "Could not prepare client profiles; see the error above."
                fi
                ;;
            5)
                return
                ;;
            *)
                echo "Choose 1, 2, 3, 4, or 5."
                ;;
        esac
    done
}

cleanup_upgrade_build() {
    if [[ -n ${UPGRADE_BUILD_DIR:-} &&
          $UPGRADE_BUILD_DIR == /usr/local/src/pq-vpn-upgrade.* &&
          -d $UPGRADE_BUILD_DIR ]]; then
        rm -rf -- "$UPGRADE_BUILD_DIR"
    fi
    UPGRADE_BUILD_DIR=""
}

restart_strongswan() {
    local CONFIRM

    read -r -p "Restart StrongSwan? Active VPN sessions may be interrupted. [y/N]: " CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES)
            ;;
        *)
            echo "Restart cancelled."
            return 0
            ;;
    esac

    if ! systemctl restart strongswan; then
        echo "Error: Could not restart StrongSwan."
        return 1
    fi
    if ! systemctl is-active --quiet strongswan; then
        echo "Error: StrongSwan is not active after restart."
        return 1
    fi
    echo "StrongSwan restarted successfully."
}

reload_vpn_configuration() {
    if ! swanctl --load-all; then
        echo "Error: Could not reload VPN configuration and credentials."
        return 1
    fi
    echo "VPN configuration and credentials reloaded successfully."
}

verify_pq_key_exchange() {
    if ! swanctl --list-sas; then
        echo "Error: Could not list active IKE/IPsec security associations."
        return 1
    fi
    return 0
}

show_strongswan_stats() {
    if ! swanctl --stats; then
        echo "Error: Could not read StrongSwan statistics."
        return 1
    fi
    return 0
}

follow_strongswan_logs() {
    local LOG_INTERRUPTED=0 LOG_STATUS=0

    echo "Following StrongSwan logs; press Ctrl-C to return to the menu."
    trap 'LOG_INTERRUPTED=1' INT
    if journalctl -u strongswan -f; then
        LOG_STATUS=0
    else
        LOG_STATUS=$?
    fi
    trap - INT

    if [[ $LOG_INTERRUPTED -eq 1 || $LOG_STATUS -eq 130 ]]; then
        echo
        echo "Stopped following logs."
        return 0
    fi
    if [[ $LOG_STATUS -ne 0 ]]; then
        echo "Error: Could not follow StrongSwan logs."
        return "$LOG_STATUS"
    fi
    return 0
}

upgrade_server() {
    local CONFIRM SOURCE_ROOT SOURCE_DIR ARCHIVE CONFIG_BACKUP SYSTEMD_UNIT_DIR

    read -r -p "Upgrade all system packages and StrongSwan? Services may restart. [y/N]: " CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES)
            ;;
        *)
            echo "Upgrade cancelled."
            return 0
            ;;
    esac

    if ! command -v apt-get >/dev/null || ! command -v systemctl >/dev/null; then
        echo "Error: Server upgrades require apt-get and systemd."
        return 1
    fi

    export DEBIAN_FRONTEND=noninteractive
    echo "Updating package lists and upgrading installed packages..."
    if ! apt-get update ||
       ! apt-get -o Dpkg::Options::=--force-confold full-upgrade -y ||
       ! apt-get install -y build-essential wget ca-certificates libgmp-dev \
           libssl-dev pkg-config libsystemd-dev; then
        echo "Error: System package upgrade failed."
        return 1
    fi
    if ! SYSTEMD_UNIT_DIR=$(systemd_unit_directory); then
        echo "Error: Could not locate the systemd system unit directory."
        return 1
    fi

    UPGRADE_BUILD_DIR=$(mktemp -d /usr/local/src/pq-vpn-upgrade.XXXXXX)
    trap 'if [[ -n ${UPGRADE_BUILD_DIR:-} &&
          $UPGRADE_BUILD_DIR == /usr/local/src/pq-vpn-upgrade.* &&
          -d $UPGRADE_BUILD_DIR ]]; then
        rm -rf -- "$UPGRADE_BUILD_DIR"
    fi
    UPGRADE_BUILD_DIR=""' EXIT
    trap 'if [[ -n ${UPGRADE_BUILD_DIR:-} &&
          $UPGRADE_BUILD_DIR == /usr/local/src/pq-vpn-upgrade.* &&
          -d $UPGRADE_BUILD_DIR ]]; then
        rm -rf -- "$UPGRADE_BUILD_DIR"
    fi
    UPGRADE_BUILD_DIR=""
    trap - RETURN' RETURN
    ARCHIVE="${UPGRADE_BUILD_DIR}/strongswan.tar.bz2"

    echo "Downloading the latest stable StrongSwan release..."
    if ! wget -q -O "$ARCHIVE" https://download.strongswan.org/strongswan.tar.bz2; then
        echo "Error: Could not download the StrongSwan release archive."
        return 1
    fi

    if ! SOURCE_ROOT=$(tar -tjf "$ARCHIVE" |
        awk -F/ 'found == 0 && $1 ~ /^strongswan-[0-9]+(\.[0-9]+)*$/ {print $1; found = 1}'); then
        echo "Error: Could not inspect the StrongSwan release archive."
        return 1
    fi
    if [[ ! $SOURCE_ROOT =~ ^strongswan-[0-9]+(\.[0-9]+)*$ ]]; then
        echo "Error: The StrongSwan archive has an unexpected layout."
        return 1
    fi

    SOURCE_DIR="${UPGRADE_BUILD_DIR}/${SOURCE_ROOT}"
    echo "Building ${SOURCE_ROOT} with ML-KEM and OpenSSL support..."
    if ! tar -xjf "$ARCHIVE" -C "$UPGRADE_BUILD_DIR"; then
        echo "Error: Could not extract the StrongSwan source archive."
        return 1
    fi
    if ! (
        cd "$SOURCE_DIR" &&
        ./configure --prefix=/usr --sysconfdir=/etc \
            --enable-openssl --enable-ml --enable-systemd --enable-swanctl \
            --with-systemdsystemunitdir="$SYSTEMD_UNIT_DIR" \
            --disable-stroke --disable-scepclient &&
        make -j"$(nproc)"
    ); then
        echo "Error: StrongSwan build failed."
        return 1
    fi

    CONFIG_BACKUP="${UPGRADE_BUILD_DIR}/swanctl-backup"
    if ! mkdir -m 700 "$CONFIG_BACKUP"; then
        echo "Error: Could not create a StrongSwan configuration backup."
        return 1
    fi
    if ! cp -a /etc/swanctl/. "$CONFIG_BACKUP/"; then
        echo "Error: Could not back up /etc/swanctl; refusing to install the upgrade."
        return 1
    fi
    if ! (cd "$SOURCE_DIR" && make install); then
        if ! cp -a "$CONFIG_BACKUP/." /etc/swanctl/; then
            echo "Error: StrongSwan installation failed and automatic configuration restore failed."
            return 1
        fi
        echo "Error: StrongSwan installation failed; restored the existing VPN configuration and credentials."
        return 1
    fi
    if ! cp -a "$CONFIG_BACKUP/." /etc/swanctl/; then
        echo "Error: Could not restore the VPN configuration and credentials after installation."
        return 1
    fi
    if ! ensure_pq_ike_fragmentation_config; then
        echo "Error: StrongSwan was upgraded, but its IPv4 IKE fragmentation setting could not be applied."
        return 1
    fi

    if ! systemctl daemon-reload ||
       ! systemctl restart strongswan ||
       ! swanctl --load-all; then
        echo "Error: StrongSwan was upgraded, but service restart/configuration reload failed."
        echo "Check the service with: systemctl status strongswan"
        return 1
    fi

    trap - EXIT RETURN
    cleanup_upgrade_build
    echo "Server package and StrongSwan upgrade completed."
    swanctl --version
    if [[ -f /var/run/reboot-required ]]; then
        echo "A system reboot is required to finish applying package updates."
    fi
}

manage_server() {
    local CLIENT_SERVER_ACCESS_STATUS CLIENT_PEER_STATUS SERVER_CLIENT_ACCESS_STATUS IPV6_STATUS
    if [[ $IPV6_ENABLED -eq 1 ]]; then
        IPV6_STATUS="enabled"
    else
        IPV6_STATUS="IPv4-only fallback"
    fi

    while true; do
        if client_server_access_enabled; then
            CLIENT_SERVER_ACCESS_STATUS="enabled"
        else
            CLIENT_SERVER_ACCESS_STATUS="disabled"
        fi
        if client_to_client_isolation_enabled; then
            CLIENT_PEER_STATUS="blocked"
        else
            CLIENT_PEER_STATUS="allowed"
        fi
        if server_to_client_access_allowed; then
            SERVER_CLIENT_ACCESS_STATUS="allowed"
        else
            SERVER_CLIENT_ACCESS_STATUS="blocked"
        fi

        ui_header "SERVER CONTROL" "Service, updates, access policies, and diagnostics"
        printf '  %bIPv6 mode%b  %s\n' "$UI_BOLD" "$UI_RESET" "$IPV6_STATUS"
        ui_option 1 "Upgrade server"
        ui_option 2 "Restart StrongSwan"
        ui_option 3 "Reload VPN configuration"
        ui_option 4 "Verify PQ key exchange"
        ui_option 5 "Show StrongSwan statistics"
        ui_option 6 "Follow StrongSwan logs"
        ui_option 7 "Toggle all-port VPN client access to server [${CLIENT_SERVER_ACCESS_STATUS}]"
        ui_option 8 "Toggle client-to-client isolation [${CLIENT_PEER_STATUS}]"
        ui_option 9 "Toggle new server-to-client connections [${SERVER_CLIENT_ACCESS_STATUS}]"
        ui_option 10 "Back to the main menu"
        printf '\n'
        read -r -p "Select an option [1-10]: " SERVER_ACTION
        case "$SERVER_ACTION" in
            1)
                if ! upgrade_server; then
                    echo "Upgrade did not complete successfully."
                fi
                ;;
            2)
                if ! restart_strongswan; then
                    echo "Restart did not complete successfully."
                fi
                ;;
            3)
                if ! reload_vpn_configuration; then
                    echo "Configuration reload did not complete successfully."
                fi
                ;;
            4)
                if ! verify_pq_key_exchange; then
                    echo "Could not verify the active key exchange."
                fi
                ;;
            5)
                if ! show_strongswan_stats; then
                    echo "Could not display StrongSwan statistics."
                fi
                ;;
            6)
                if ! follow_strongswan_logs; then
                    echo "Log viewing ended with an error."
                fi
                ;;
            7)
                if ! toggle_client_server_access; then
                    echo "Could not change VPN client access to the server."
                fi
                ;;
            8)
                if ! toggle_client_to_client_isolation; then
                    echo "Could not change client-to-client traffic filtering."
                fi
                ;;
            9)
                if ! toggle_server_to_client_access; then
                    echo "Could not change server-to-client traffic filtering."
                fi
                ;;
            10)
                return
                ;;
            *)
                echo "Choose a number from 1 to 10."
                ;;
        esac
    done
}

manage_existing_installation() {
    remove_legacy_client_server_access_rule
    ensure_client_to_client_isolation
    ensure_server_to_client_default

    while true; do
        ui_header "PQ IKEv2 // CONTROL PANEL" "Hybrid ECP-384 + ML-KEM-768  |  No classical fallback"
        ui_option 1 "Client management"
        ui_option 2 "Server control"
        ui_option 3 "Exit"
        printf '\n'
        read -r -p "Select an option [1-3]: " MANAGEMENT_ACTION
        case "$MANAGEMENT_ACTION" in
            1)
                manage_clients
                ;;
            2)
                manage_server
                ;;
            3)
                return
                ;;
            *)
                echo "Choose 1, 2, or 3."
                ;;
        esac
    done
}

refresh_existing_client_manager() {
    local helper_tmp installed_domain

    installed_domain=$(awk '
        $1 == "id" && $2 == "=" && $3 ~ /^[A-Za-z0-9][A-Za-z0-9.-]*$/ {
            print $3
            exit
        }
    ' /etc/swanctl/swanctl.conf)
    if [[ ! $installed_domain =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; then
        echo "Warning: Could not determine the installed VPN domain; leaving the client manager unchanged."
        return 1
    fi

    helper_tmp=$(mktemp /usr/local/bin/pq-vpn-client.XXXXXX)
    if ! awk '
        /^cat > \/usr\/local\/bin\/pq-vpn-client <<.*HELPER_EOF.*$/ {
            in_helper = 1
            found_start = 1
            next
        }
        in_helper && $0 == "HELPER_EOF" {
            found_end = 1
            exit
        }
        in_helper { print }
        END {
            if (!found_start || !found_end) {
                exit 1
            }
        }
    ' "$0" > "$helper_tmp"; then
        rm -f "$helper_tmp"
        echo "Warning: Could not extract the current client manager; leaving the installed version unchanged."
        return 1
    fi

    if ! sed -i "s|__VPN_DOMAIN_PLACEHOLDER__|${installed_domain}|g" "$helper_tmp" ||
       grep -Fq '__VPN_DOMAIN_PLACEHOLDER__' "$helper_tmp" ||
       ! bash -n "$helper_tmp" ||
       ! chmod 700 "$helper_tmp"; then
        rm -f "$helper_tmp"
        echo "Warning: The extracted client manager failed validation; leaving the installed version unchanged."
        return 1
    fi
    if ! mv -f "$helper_tmp" /usr/local/bin/pq-vpn-client; then
        rm -f "$helper_tmp"
        echo "Warning: Could not update the client manager; leaving the installed version unchanged."
        return 1
    fi

    echo "Updated the installed client manager from this setup script."
}

INSTALL_TXN_BASE="/var/lib/pq-ikev2"
INSTALL_TXN_DIR="${INSTALL_TXN_BASE}/install-in-progress"
INSTALL_TXN_ACTIVE=0

txn_record_firewall_rule() {
    local ID
    ID=$(printf '%06d' "$(($(wc -l < "${INSTALL_TXN_DIR}/firewall.manifest") + 1))")
    printf '%s\0' "$@" > "${INSTALL_TXN_DIR}/firewall/${ID}"
    printf '%s\n' "$ID" >> "${INSTALL_TXN_DIR}/firewall.manifest"
}

txn_remove_directory() {
    if [[ $INSTALL_TXN_DIR == /var/lib/pq-ikev2/install-in-progress &&
          -d $INSTALL_TXN_DIR ]]; then
        rm -rf -- "$INSTALL_TXN_DIR"
    fi
}

txn_begin() {
    if [[ -L $INSTALL_TXN_BASE ]] ||
       { [[ -e $INSTALL_TXN_BASE ]] && [[ ! -d $INSTALL_TXN_BASE ]]; }; then
        echo "Error: ${INSTALL_TXN_BASE} must be a real directory." >&2
        return 1
    fi
    mkdir -m 700 -p "$INSTALL_TXN_BASE"
    if [[ $(stat -c '%a' "$INSTALL_TXN_BASE") != 700 ]]; then
        echo "Error: ${INSTALL_TXN_BASE} must have permissions 700." >&2
        return 1
    fi
    mkdir -m 700 "$INSTALL_TXN_DIR"
    mkdir -m 700 "${INSTALL_TXN_DIR}/firewall"
    : > "${INSTALL_TXN_DIR}/firewall.manifest"
    : > "${INSTALL_TXN_DIR}/strongswan-files.manifest"
    printf 'cleanup-v1\n' > "${INSTALL_TXN_DIR}/recovery-model"
    printf 'in-progress\n' > "${INSTALL_TXN_DIR}/status"
    INSTALL_TXN_ACTIVE=1
}

txn_set_stage() {
    printf '%s\n' "$1" > "${INSTALL_TXN_DIR}/stage"
    CURRENT_INSTALL_STAGE="$1"
    installer_log_event INFO "Installation stage started."
}

txn_cleanup_failed_install() {
    local FAILED=0 ID ENTRY ARG UNIT UNIT_STATE FILE_PATH
    local INDEX FIREWALL_COUNT=0 FIREWALL_ARG_COUNT=0 FILE_COUNT=0 BUILD_PATH=""
    local -a FIREWALL_COMMAND=() FIREWALL_IDS=() CHECK_COMMAND=()
    local -a FILES_TO_REMOVE=() STRONGSWAN_FILES=()

    if [[ ! -d $INSTALL_TXN_DIR ]]; then
        return 0
    fi
    printf 'cleaning-up\n' > "${INSTALL_TXN_DIR}/status"

    for UNIT in pq-vpn-server-ip.service strongswan.service; do
        if systemctl cat "$UNIT" >/dev/null 2>&1; then
            if systemctl is-active --quiet "$UNIT" &&
               ! systemctl stop "$UNIT" >/dev/null 2>&1; then
                echo "Cleanup warning: could not stop ${UNIT}." >&2
                FAILED=1
            fi
            UNIT_STATE=$(systemctl is-enabled "$UNIT" 2>/dev/null || true)
            case "$UNIT_STATE" in
                enabled|enabled-runtime|linked|linked-runtime)
                    if ! systemctl disable "$UNIT" >/dev/null 2>&1; then
                        echo "Cleanup warning: could not disable ${UNIT}." >&2
                        FAILED=1
                    fi
                    ;;
            esac
        fi
    done

    if [[ -s ${INSTALL_TXN_DIR}/firewall.manifest ]]; then
        while IFS= read -r ID || [[ -n ${ID:-} ]]; do
            FIREWALL_IDS+=("$ID")
            FIREWALL_COUNT=$((FIREWALL_COUNT + 1))
        done < "${INSTALL_TXN_DIR}/firewall.manifest"
        for ((INDEX=FIREWALL_COUNT-1; INDEX >= 0; INDEX--)); do
            ID="${FIREWALL_IDS[$INDEX]}"
            ENTRY="${INSTALL_TXN_DIR}/firewall/${ID}"
            if [[ ! -s $ENTRY ]]; then
                echo "Cleanup warning: firewall recovery entry ${ID} is empty." >&2
                FAILED=1
                continue
            fi
            FIREWALL_COMMAND=()
            FIREWALL_ARG_COUNT=0
            while IFS= read -r -d '' ARG; do
                FIREWALL_COMMAND+=("$ARG")
                FIREWALL_ARG_COUNT=$((FIREWALL_ARG_COUNT + 1))
            done < "$ENTRY"
            if [[ $FIREWALL_ARG_COUNT -lt 2 ]]; then
                echo "Cleanup warning: firewall recovery entry ${ID} is malformed." >&2
                FAILED=1
                continue
            fi
            CHECK_COMMAND=("${FIREWALL_COMMAND[@]}")
            local ACTION_INDEX
            for ACTION_INDEX in "${!CHECK_COMMAND[@]}"; do
                if [[ ${CHECK_COMMAND[$ACTION_INDEX]} == -D ]]; then
                    CHECK_COMMAND[$ACTION_INDEX]=-C
                    break
                fi
            done
            if "${CHECK_COMMAND[@]}" >/dev/null 2>&1 &&
               ! "${FIREWALL_COMMAND[@]}"; then
                echo "Cleanup warning: could not remove a firewall rule added by this attempt." >&2
                FAILED=1
            fi
        done

        if ! netfilter-persistent save; then
            echo "Cleanup warning: could not persist the restored firewall state." >&2
            FAILED=1
        fi
    fi

    FILES_TO_REMOVE=(
        /etc/swanctl/pq-vpn-ipv6-enabled
        /etc/swanctl/private/ca-key.pem
        /etc/swanctl/x509ca/ca-cert.pem
        /etc/swanctl/private/server-key.pem
        /etc/swanctl/x509/server-cert.pem
        /etc/swanctl/x509crl/ca-crl.pem
        /etc/swanctl/swanctl.conf
        /etc/systemd/system/pq-vpn-server-ip.service
        /etc/sysctl.d/99-vpn-forward.conf
        /usr/local/bin/pq-vpn-client
        "/etc/swanctl/private/${INITIAL_CLIENT}-key.pem"
        "/etc/swanctl/x509/${INITIAL_CLIENT}-cert.pem"
        "/etc/swanctl/pkcs12/${INITIAL_CLIENT}.p12"
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}.p12.password"
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}.mobileconfig"
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}-macos.mobileconfig"
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}.sswan"
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}-linux.sh"
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}-windows.ps1"
    )
    for ENTRY in "${FILES_TO_REMOVE[@]}"; do
        if { [[ -e $ENTRY ]] || [[ -L $ENTRY ]]; } &&
           ! rm -f -- "$ENTRY"; then
            echo "Cleanup warning: could not remove ${ENTRY}." >&2
            FAILED=1
        fi
    done
    PROFILE_DIRS_TO_REMOVE=(
        "/root/ikev2-client-profiles/${INITIAL_CLIENT}"
    )
    for ENTRY in "${PROFILE_DIRS_TO_REMOVE[@]}"; do
        if { [[ -e $ENTRY ]] || [[ -L $ENTRY ]]; } &&
           ! rm -rf -- "$ENTRY"; then
            echo "Cleanup warning: could not remove profile directory ${ENTRY}." >&2
            FAILED=1
        fi
    done

    if [[ -s ${INSTALL_TXN_DIR}/strongswan-files.manifest ]]; then
        while IFS= read -r FILE_PATH || [[ -n ${FILE_PATH:-} ]]; do
            STRONGSWAN_FILES+=("$FILE_PATH")
            FILE_COUNT=$((FILE_COUNT + 1))
        done < "${INSTALL_TXN_DIR}/strongswan-files.manifest"
        for ((INDEX=FILE_COUNT-1; INDEX >= 0; INDEX--)); do
            FILE_PATH="${STRONGSWAN_FILES[$INDEX]}"
            case "$FILE_PATH" in
                /usr/*|/lib/*|/etc/strongswan*|/etc/swanctl/*)
                    if { [[ -e $FILE_PATH ]] || [[ -L $FILE_PATH ]]; } &&
                       ! rm -f -- "$FILE_PATH"; then
                        echo "Cleanup warning: could not remove ${FILE_PATH}." >&2
                        FAILED=1
                    fi
                    ;;
                *)
                    echo "Cleanup warning: refusing unexpected StrongSwan path ${FILE_PATH}." >&2
                    FAILED=1
                    ;;
            esac
        done
    fi

    if ! systemctl daemon-reload; then
        echo "Cleanup warning: systemd daemon-reload failed." >&2
        FAILED=1
    fi
    if command -v ldconfig >/dev/null 2>&1 && ! ldconfig; then
        echo "Cleanup warning: ldconfig failed after removing StrongSwan files." >&2
        FAILED=1
    fi
    if [[ -r ${INSTALL_TXN_DIR}/build-dir ]]; then
        read -r BUILD_PATH < "${INSTALL_TXN_DIR}/build-dir"
        if [[ $BUILD_PATH == /usr/local/src/pq-vpn-install.* &&
              -d $BUILD_PATH ]] &&
           ! rm -rf -- "$BUILD_PATH"; then
            echo "Cleanup warning: could not remove temporary build directory ${BUILD_PATH}." >&2
            FAILED=1
        fi
    fi

    if [[ $FAILED -eq 1 ]]; then
        printf 'cleanup-failed\n' > "${INSTALL_TXN_DIR}/status"
        echo "Cleanup was incomplete. Recovery data remains at ${INSTALL_TXN_DIR}." >&2
        return 1
    fi

    if ! txn_remove_directory; then
        printf 'cleanup-failed\n' > "${INSTALL_TXN_DIR}/status"
        echo "Cleanup warning: could not remove the recovery record." >&2
        return 1
    fi
    INSTALL_TXN_ACTIVE=0
    echo "VPN configuration and firewall changes from this attempt were cleaned up."
    echo "Installed packages and runtime kernel settings may remain."
}

cleanup_install_build() {
    if [[ -n ${BUILD_DIR:-} &&
          $BUILD_DIR == /usr/local/src/pq-vpn-install.* &&
          -d $BUILD_DIR ]]; then
        if ! rm -rf -- "$BUILD_DIR"; then
            echo "Warning: Could not remove temporary build directory ${BUILD_DIR}." >&2
        fi
    fi
    BUILD_DIR=""
}

handle_install_exit() {
    local STATUS=$?
    trap - EXIT INT TERM HUP
    if [[ ${INSTALL_TXN_ACTIVE:-0} -eq 1 && $STATUS -ne 0 ]]; then
        echo "Installation failed; cleaning up VPN configuration and firewall changes." >&2
        txn_cleanup_failed_install || true
    fi
    cleanup_install_build
    exit "$STATUS"
}

check_vpn_domain_resolution() {
    local RESOLUTION_ACTION

    while ! getent ahostsv4 "$VPN_DOMAIN" >/dev/null 2>&1; do
        ui_warn "${VPN_DOMAIN} does not currently resolve to an IPv4 address."
        ui_option 1 "Wait 60 seconds for DNS propagation, then retry"
        ui_option 2 "Retry immediately"
        ui_option 3 "Quit setup"
        printf '\n'
        read -r -p "Select an option [1-3]: " RESOLUTION_ACTION || return 1
        case "$RESOLUTION_ACTION" in
            1)
                echo "Waiting 60 seconds before checking DNS again..."
                sleep 60
                ;;
            2)
                ;;
            3)
                echo "Setup cancelled."
                return 1
                ;;
            *)
                echo "Choose 1, 2, or 3."
                ;;
        esac
    done

    ui_info "Verified: ${VPN_DOMAIN} resolves to an IPv4 address."
}

print_initial_setup_banner() {
    ui_header "INSTALL // POST-QUANTUM IKEv2 VPN" \
        "Certificate authentication  |  Hybrid key exchange  |  Full tunnel"
    printf '  %bKey exchange%b  ECP-384 + ML-KEM-768; classical fallback disabled\n' \
        "$UI_BOLD" "$UI_RESET"
    printf '  %bAuthentication%b P-384 client certificates\n' "$UI_BOLD" "$UI_RESET"
    printf '  %bRouting%b       Full-tunnel IPv4; IPv6 enabled when available\n' \
        "$UI_BOLD" "$UI_RESET"
    printf '  %bPlatform%b      Debian / Ubuntu with systemd\n\n' "$UI_BOLD" "$UI_RESET"
}

print_initial_setup_section() {
    ui_header "$1"
}

if [[ -t 0 && ( -t 1 || ${PQ_IKEV2_LOGGED:-0} == 1 ) &&
      ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    UI_RESET=$'\033[0m'
    UI_BOLD=$'\033[1m'
    UI_CYAN=$'\033[38;5;45m'
    UI_YELLOW=$'\033[38;5;220m'
    UI_DIM=$'\033[2m'
else
    UI_RESET=""
    UI_BOLD=""
    UI_CYAN=""
    UI_YELLOW=""
    UI_DIM=""
fi

ui_header() {
    local TITLE="$1" SUBTITLE="${2:-}"
    printf '\n%b◆ %s%b\n' "${UI_BOLD}${UI_CYAN}" "$TITLE" "$UI_RESET"
    [[ -z $SUBTITLE ]] || printf '  %b%s%b\n' "$UI_DIM" "$SUBTITLE" "$UI_RESET"
    printf '  %b────────────────────────────────────────────────────────%b\n' \
        "$UI_DIM" "$UI_RESET"
}

ui_option() {
    printf '  %b[%s]%b  %s\n' "${UI_BOLD}${UI_CYAN}" "$1" "$UI_RESET" "$2"
}

ui_info() {
    printf '\n%b[>]%b %s\n' "$UI_CYAN" "$UI_RESET" "$*"
}

ui_warn() {
    printf '\n%b[! ]%b %s\n' "$UI_YELLOW" "$UI_RESET" "$*" >&2
}

if [[ -d $INSTALL_TXN_DIR ]]; then
    TXN_STATUS=unknown
    TXN_STAGE=unknown
    TXN_RECOVERY_MODEL=""
    [[ -r ${INSTALL_TXN_DIR}/status ]] &&
        read -r TXN_STATUS < "${INSTALL_TXN_DIR}/status"
    [[ -r ${INSTALL_TXN_DIR}/stage ]] &&
        read -r TXN_STAGE < "${INSTALL_TXN_DIR}/stage"
    [[ -r ${INSTALL_TXN_DIR}/recovery-model ]] &&
        read -r TXN_RECOVERY_MODEL < "${INSTALL_TXN_DIR}/recovery-model"
    if [[ ! -e ${INSTALL_TXN_DIR}/stage ]]; then
        echo "Discarding an incomplete recovery record; setup had not started changing the system."
        txn_remove_directory
    elif [[ $TXN_STATUS == committed ]]; then
        txn_remove_directory
    elif [[ $TXN_RECOVERY_MODEL != cleanup-v1 ]]; then
        echo "Error: A legacy recovery journal from an older installer version was found."
        echo "This version uses a simpler cleanup and cannot safely interpret that journal."
        echo "Keep it intact and recover with the installer version that created it."
        exit 1
    else
        echo "An interrupted first-time installation was recorded."
        echo "Last stage: ${TXN_STAGE}"
        echo "Cleanup removes generated VPN configuration and firewall rules; packages and kernel settings may remain."
        read -r -p "Clean up the interrupted attempt now? [y/N]: " RECOVER_ACTION
        case "$RECOVER_ACTION" in
            y|Y|yes|YES)
                txn_cleanup_failed_install || exit 1
                echo "Rerun the installer to start a fresh setup."
                exit 0
                ;;
            *)
                echo "Leaving the recovery record untouched. Resolve it before rerunning setup."
                exit 1
                ;;
        esac
    fi
fi

if [[ -x /usr/local/bin/pq-vpn-client &&
      -f /etc/swanctl/swanctl.conf &&
      -f /etc/swanctl/private/ca-key.pem &&
      -f /etc/swanctl/x509ca/ca-cert.pem ]]; then
    refresh_existing_client_manager || true
    manage_existing_installation
    exit 0
fi

if [[ -e /usr/local/bin/pq-vpn-client ||
      -e /etc/swanctl/swanctl.conf ||
      -e /etc/swanctl/private/ca-key.pem ||
      -e /etc/swanctl/private/server-key.pem ||
      -e /etc/swanctl/x509ca/ca-cert.pem ||
      -e /etc/swanctl/x509/server-cert.pem ||
      -e /etc/swanctl/x509crl/ca-crl.pem ||
      -e /etc/swanctl/pq-vpn-ipv6-enabled ||
      -e /etc/systemd/system/pq-vpn-server-ip.service ||
      -e /etc/sysctl.d/99-vpn-forward.conf ||
      -e /root/vpn-profiles ||
      -L /root/vpn-profiles ||
      -e /etc/swanctl/private/${INITIAL_CLIENT}-key.pem ||
      -e /etc/swanctl/x509/${INITIAL_CLIENT}-cert.pem ||
      -e /etc/swanctl/pkcs12/${INITIAL_CLIENT}.p12 ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT} ||
      -L /root/ikev2-client-profiles/${INITIAL_CLIENT} ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}.p12 ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}.mobileconfig ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}-macos.mobileconfig ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}.sswan ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}-linux.sh ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}-windows.ps1 ||
      -e /root/ikev2-client-profiles/${INITIAL_CLIENT}.p12.password ]]; then
    echo "Error: A partial VPN installation was detected."
    echo "Refusing to rerun setup because it could overwrite existing VPN credentials."
    exit 1
fi
if [[ -d /etc/swanctl/private ]] &&
   [[ $(stat -c '%a' /etc/swanctl/private) != 700 ]]; then
    echo "Error: /etc/swanctl/private already exists with permissions other than 700."
    echo "Refusing setup because simplified cleanup does not restore directory metadata."
    exit 1
fi

print_initial_setup_banner
print_initial_setup_section "STEP 1/2 // SERVER IDENTITY"
read -r -p "VPN domain (for example vpn.example.com): " VPN_DOMAIN
if [[ ! $VPN_DOMAIN =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; then
    echo "Error: Enter a valid fully-qualified DNS name."
    exit 1
fi
check_vpn_domain_resolution

if [[ $VPN_SUBNET =~ [[:space:]|] ]] || [[ $VPN_SUBNET != */* ]]; then
    echo "Error: VPN_SUBNET must be a CIDR network, for example 10.10.10.0/24."
    exit 1
fi

print_initial_setup_section "STEP 2/2 // VPN CLIENT DNS"
printf '  %bChoose the DNS resolvers to provide to connected VPN clients:%b\n' \
    "$UI_BOLD" "$UI_RESET"
ui_option 1 "Cloudflare"
ui_option 2 "Quad9"
ui_option 3 "AdGuard DNS (ad and tracker blocking)"
ui_option 4 "Google Public DNS"
ui_option 5 "OpenDNS"
ui_option 6 "CleanBrowsing Security Filter"
ui_option 7 "Cloudflare + Quad9"
ui_option 8 "Custom DNS IP addresses"
printf '\n'
while true; do
    read -r -p "Select an option [1-8]: " DNS_CHOICE
    case "$DNS_CHOICE" in
        1)
            DNS_SERVERS="1.1.1.1, 1.0.0.1, 2606:4700:4700::1111, 2606:4700:4700::1001"
            break
            ;;
        2)
            DNS_SERVERS="9.9.9.9, 149.112.112.112, 2620:fe::fe, 2620:fe::9"
            break
            ;;
        3)
            DNS_SERVERS="94.140.14.14, 94.140.15.15, 2a10:50c0::ad1:ff, 2a10:50c0::ad2:ff"
            break
            ;;
        4)
            DNS_SERVERS="8.8.8.8, 8.8.4.4, 2001:4860:4860::8888, 2001:4860:4860::8844"
            break
            ;;
        5)
            DNS_SERVERS="208.67.222.222, 208.67.220.220, 2620:119:35::35, 2620:119:53::53"
            break
            ;;
        6)
            DNS_SERVERS="185.228.168.9, 185.228.169.9, 2a0d:2a00:1::2, 2a0d:2a00:2::2"
            break
            ;;
        7)
            DNS_SERVERS="1.1.1.1, 1.0.0.1, 2606:4700:4700::1111, 2606:4700:4700::1001, 9.9.9.9, 149.112.112.112, 2620:fe::fe, 2620:fe::9"
            break
            ;;
        8)
            read -r -p "Enter comma-separated IPv4/IPv6 DNS addresses: " DNS_SERVERS
            break
            ;;
        *)
            echo "Choose a number from 1 to 8."
            ;;
    esac
done

if ! command -v apt-get >/dev/null || ! command -v systemctl >/dev/null ||
   ! command -v sysctl >/dev/null; then
    echo "Error: This installer requires a Debian/Ubuntu system with systemd."
    exit 1
fi
if systemctl is-active --quiet strongswan.service; then
    echo "Error: The strongSwan service is already active."
    echo "Stop and inspect the existing service before starting a fresh installation."
    exit 1
fi
STRONGSWAN_UNIT_STATE=$(systemctl is-enabled strongswan.service 2>/dev/null || true)
case "$STRONGSWAN_UNIT_STATE" in
    enabled|enabled-runtime|linked|linked-runtime)
        echo "Error: The strongSwan service is already enabled."
        echo "Disable and inspect the existing service before starting a fresh installation."
        exit 1
        ;;
esac

trap handle_install_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
txn_begin
txn_set_stage "installing-dependencies"

ui_info "1/6  Installing build dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get -o Dpkg::Options::=--force-confold upgrade -y
apt-get install -y build-essential wget ca-certificates openssl libgmp-dev \
    libssl-dev pkg-config libsystemd-dev iptables-persistent iproute2 \
    uuid-runtime python3

if [[ $DNS_CHOICE == "8" ]]; then
    if ! DNS_SERVERS=$(python3 - "$DNS_SERVERS" <<'PY'
import ipaddress
import sys

values = [value.strip() for value in sys.argv[1].split(",")]
if not values or any(not value for value in values):
    sys.exit(1)

servers = []
for value in values:
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        sys.exit(1)
    if address.is_unspecified or address.is_multicast or address.is_link_local:
        sys.exit(1)
    normalized = str(address)
    if normalized not in servers:
        servers.append(normalized)
print(", ".join(servers))
PY
    ); then
        echo "Error: Enter valid unicast IPv4/IPv6 addresses separated by commas."
        exit 1
    fi
fi

WAN_IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
if [[ -z $WAN_IFACE ]]; then
    echo "Error: Could not determine the WAN interface."
    exit 1
fi

IPV6_ENABLED=1
if ! WAN6_IFACE=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null |
    awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}'); then
    WAN6_IFACE=""
fi
if [[ -z $WAN6_IFACE ]]; then
    IPV6_ENABLED=0
    echo "Warning: No IPv6 route is available; continuing in IPv4-only mode."
elif ! python3 - <<'PY'
import socket
import sys

try:
    with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as connection:
        connection.settimeout(5)
        connection.connect(("2606:4700:4700::1111", 443, 0, 0))
except OSError as error:
    print(f"IPv6 TCP connectivity check failed: {error}", file=sys.stderr)
    sys.exit(1)
PY
then
    IPV6_ENABLED=0
    echo "Warning: IPv6 routing exists via ${WAN6_IFACE}, but end-to-end IPv6 connectivity failed; continuing in IPv4-only mode."
else
    echo "IPv6 connectivity verified; configuring dual-stack VPN support."
fi
if [[ $IPV6_ENABLED -eq 0 ]]; then
    DNS_SERVERS=$(python3 - "$DNS_SERVERS" <<'PY'
import ipaddress
import sys

servers = []
for value in sys.argv[1].split(","):
    address = ipaddress.ip_address(value.strip())
    if address.version == 4 and str(address) not in servers:
        servers.append(str(address))
print(", ".join(servers))
PY
    )
    while [[ -z $DNS_SERVERS ]]; do
        read -r -p "IPv4-only mode requires an IPv4 DNS resolver. Enter one or more IPv4 DNS addresses: " DNS_SERVERS
        if ! DNS_SERVERS=$(python3 - "$DNS_SERVERS" <<'PY'
import ipaddress
import sys

values = [value.strip() for value in sys.argv[1].split(",")]
if not values or any(not value for value in values):
    sys.exit(1)
servers = []
for value in values:
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        sys.exit(1)
    if address.version != 4 or address.is_unspecified or address.is_multicast or address.is_link_local:
        sys.exit(1)
    if str(address) not in servers:
        servers.append(str(address))
print(", ".join(servers))
PY
        ); then
            echo "Error: Enter valid IPv4 DNS addresses separated by commas."
            DNS_SERVERS=""
        fi
    done
    echo "IPv4-only mode selected; IPv6 DNS resolvers have been omitted."
    echo "Client IPv6 traffic is not tunneled and may use clients' ordinary networks."
fi

FAMILIES=(ipv4)
if [[ $IPV6_ENABLED -eq 1 ]]; then
    FAMILIES+=(ipv6)
fi
for FAMILY in "${FAMILIES[@]}"; do
    for DIRECTION in output forward; do
        for VERDICT in ACCEPT DROP; do
            if server_to_client_rule -C "$FAMILY" "$DIRECTION" "$VERDICT" 2>/dev/null; then
                echo "Error: Existing VPN-client server-to-client firewall rules were found."
                echo "Remove or reconcile those rules before starting a fresh installation."
                exit 1
            fi
        done
    done
done
if client_server_access_rule -C 2>/dev/null ||
   client_server_block_rule -C 2>/dev/null; then
    echo "Error: Existing VPN-client-to-server firewall rules were found."
    echo "Remove or reconcile those rules before starting a fresh installation."
    exit 1
fi
for FAMILY in "${FAMILIES[@]}"; do
    if [[ $FAMILY == ipv4 ]]; then
        if client_peer_rule_v4 -C ACCEPT 2>/dev/null ||
           client_peer_rule_v4 -C DROP 2>/dev/null; then
            echo "Error: Existing IPv4 client-to-client firewall rules were found."
            echo "Remove or reconcile those rules before starting a fresh installation."
            exit 1
        fi
    elif client_peer_rule_v6 -C ACCEPT 2>/dev/null ||
         client_peer_rule_v6 -C DROP 2>/dev/null; then
        echo "Error: Existing IPv6 client-to-client firewall rules were found."
        echo "Remove or reconcile those rules before starting a fresh installation."
        exit 1
    fi
done
if ip -o -4 address show | awk -v address="$VPN_SERVER_IP" '
    {
        split($4, field, "/")
        if (field[1] == address) {
            found = 1
        }
    }
    END { exit !found }
'; then
    echo "Error: ${VPN_SERVER_IP} is already assigned to an interface."
    echo "Remove or reconcile that address before starting a fresh installation."
    exit 1
fi

ui_info "2/6  Compiling strongSwan ${STRONGSWAN_VER} with ML-KEM & OpenSSL support"
txn_set_stage "building-strongswan"
mkdir -p /usr/local/src
BUILD_DIR=$(mktemp -d /usr/local/src/pq-vpn-install.XXXXXX)
printf '%s\n' "$BUILD_DIR" > "${INSTALL_TXN_DIR}/build-dir"
ARCHIVE="${BUILD_DIR}/strongswan-${STRONGSWAN_VER}.tar.bz2"
wget -q -O "$ARCHIVE" "https://download.strongswan.org/strongswan-${STRONGSWAN_VER}.tar.bz2"
tar -xjf "$ARCHIVE" -C "$BUILD_DIR"
SOURCE_DIR="${BUILD_DIR}/strongswan-${STRONGSWAN_VER}"
cd "$SOURCE_DIR"

if ! SYSTEMD_UNIT_DIR=$(systemd_unit_directory); then
    echo "Error: Could not locate the systemd system unit directory." >&2
    exit 1
fi
./configure --prefix=/usr --sysconfdir=/etc \
    --enable-openssl --enable-ml --enable-systemd --enable-swanctl \
    --with-systemdsystemunitdir="$SYSTEMD_UNIT_DIR" \
    --disable-stroke --disable-scepclient

make -j"$(nproc)"
INSTALL_STAGE="${BUILD_DIR}/stage"
make install DESTDIR="$INSTALL_STAGE"
mkdir -p "${INSTALL_STAGE}/etc/strongswan.d"
write_pq_ike_fragmentation_config "${INSTALL_STAGE}/etc/strongswan.d/pq-vpn.conf"
while IFS= read -r -d '' STAGED_FILE; do
    INSTALL_DESTINATION="/${STAGED_FILE#"$INSTALL_STAGE"/}"
    if [[ -e $INSTALL_DESTINATION || -L $INSTALL_DESTINATION ]]; then
        echo "Error: StrongSwan install would overwrite existing ${INSTALL_DESTINATION}."
        echo "Remove or reconcile the existing file before starting a fresh installation."
        exit 1
    fi
    case "$INSTALL_DESTINATION" in
        /usr/*|/lib/*|/etc/strongswan*|/etc/swanctl/*)
            printf '%s\n' "$INSTALL_DESTINATION" \
                >> "${INSTALL_TXN_DIR}/strongswan-files.manifest"
            ;;
        *)
            echo "Error: StrongSwan install produced an unexpected path: ${INSTALL_DESTINATION}."
            exit 1
            ;;
    esac
done < <(find "$INSTALL_STAGE" \( -type f -o -type l \) -print0)
while IFS= read -r -d '' STAGED_DIRECTORY; do
    [[ $STAGED_DIRECTORY == "$INSTALL_STAGE" ]] && continue
    INSTALL_DESTINATION="/${STAGED_DIRECTORY#"$INSTALL_STAGE"/}"
    if [[ ! -d $INSTALL_DESTINATION ]]; then
        mkdir -p -- "$INSTALL_DESTINATION"
        chown --reference="$STAGED_DIRECTORY" "$INSTALL_DESTINATION"
        chmod --reference="$STAGED_DIRECTORY" "$INSTALL_DESTINATION"
    fi
done < <(find "$INSTALL_STAGE" -type d -print0)
while IFS= read -r -d '' STAGED_FILE; do
    INSTALL_DESTINATION="/${STAGED_FILE#"$INSTALL_STAGE"/}"
    mkdir -p -- "$(dirname "$INSTALL_DESTINATION")"
    cp -a -- "$STAGED_FILE" "$INSTALL_DESTINATION"
done < <(find "$INSTALL_STAGE" \( -type f -o -type l \) -print0)
ldconfig

ui_info "3/6  Generating Root CA and Server Certificates"
txn_set_stage "configuring-server"
mkdir -p /etc/swanctl/{x509,x509ca,x509crl,private,pkcs12,revoked} /root/ikev2-client-profiles
chmod 700 /etc/swanctl/private
printf '%s\n' "$IPV6_ENABLED" > "$IPV6_MODE_FILE"
chmod 600 "$IPV6_MODE_FILE"

txn_set_stage "creating-server-credentials"
# Root CA
pki --gen --type ed25519 --outform pem > /etc/swanctl/private/ca-key.pem
chmod 600 /etc/swanctl/private/ca-key.pem
pki --self --ca --lifetime 3650 --in /etc/swanctl/private/ca-key.pem \
    --type ed25519 --dn "CN=PQ VPN Root CA" --outform pem > /etc/swanctl/x509ca/ca-cert.pem

# Server Cert (ECDSA P-384)
pki --gen --type ecdsa --size 384 --outform pem > /etc/swanctl/private/server-key.pem
chmod 600 /etc/swanctl/private/server-key.pem
pki --pub --in /etc/swanctl/private/server-key.pem --type ecdsa | \
    pki --issue --lifetime 1825 --cacert /etc/swanctl/x509ca/ca-cert.pem \
    --cakey /etc/swanctl/private/ca-key.pem --dn "CN=${VPN_DOMAIN}" \
    --san "${VPN_DOMAIN}" --flag serverAuth --flag ikeIntermediate \
    --outform pem > /etc/swanctl/x509/server-cert.pem

# Create an empty CRL now so credentials are immediately verifiable and revocations
# can be appended to the same CRL later.
pki --signcrl --cacert /etc/swanctl/x509ca/ca-cert.pem \
    --cakey /etc/swanctl/private/ca-key.pem --lifetime 3650 \
    --outform pem > /etc/swanctl/x509crl/ca-crl.pem

ui_info "4/6  Writing /etc/swanctl/swanctl.conf with RFC 9370 (ECP384 + ML-KEM-768)"
txn_set_stage "writing-server-configuration"
IPV6_LOCAL_TS=""
VPN_POOL_NAMES="primary-pool"
IPV6_POOL_CONFIG=""
if [[ $IPV6_ENABLED -eq 1 ]]; then
    IPV6_LOCAL_TS=", ::/0"
    VPN_POOL_NAMES+=", ipv6-pool"
    IPV6_POOL_CONFIG="    ipv6-pool {
        addrs = ${VPN_IPV6_SUBNET}
    }"
fi
cat > /etc/swanctl/swanctl.conf <<EOF
connections {
    ikev2-pq {
        version = 2
        pools = ${VPN_POOL_NAMES}
        fragmentation = yes
        dpd_delay = 30s
        # Classical ECP-384 + Post-Quantum ML-KEM-768 (RFC 9370)
        proposals = aes256gcm16-prfsha384-ecp384-ke1_mlkem768
        local {
            auth = pubkey
            certs = server-cert.pem
            id = ${VPN_DOMAIN}
        }
        remote {
            auth = pubkey
            revocation = strict
        }
        children {
            net {
                local_ts = 0.0.0.0/0${IPV6_LOCAL_TS}
                esp_proposals = aes256gcm16-ecp384-ke1_mlkem768
                dpd_action = clear
            }
        }
    }
}

pools {
    primary-pool {
        addrs = ${VPN_CLIENT_POOL}
        dns = ${DNS_SERVERS}
    }
${IPV6_POOL_CONFIG}
}
EOF

ui_info "5/6  Configuring Kernel Forwarding & NAT"
txn_set_stage "configuring-firewall"
cat > /etc/systemd/system/pq-vpn-server-ip.service <<EOF
[Unit]
Description=Configure the PQ VPN server address
After=network.target
Before=strongswan.service

[Service]
Type=oneshot
ExecStart=/usr/sbin/ip address replace ${VPN_SERVER_IP}/32 dev lo
ExecStop=/usr/sbin/ip address del ${VPN_SERVER_IP}/32 dev lo
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now pq-vpn-server-ip.service
sysctl -w net.ipv4.ip_forward=1
cat > /etc/sysctl.d/99-vpn-forward.conf <<EOF
net.ipv4.ip_forward=1
EOF
if [[ $IPV6_ENABLED -eq 1 ]]; then
    sysctl -w net.ipv6.conf.all.forwarding=1
    sysctl -w net.ipv6.conf.default.forwarding=1
    sysctl -w "net.ipv6.conf.${WAN6_IFACE}.accept_ra=2"
    cat >> /etc/sysctl.d/99-vpn-forward.conf <<EOF
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
net.ipv6.conf.default.accept_ra=2
net.ipv6.conf.${WAN6_IFACE}.accept_ra=2
EOF
fi
iptables -t nat -C POSTROUTING -s "${VPN_SUBNET}" -o "${WAN_IFACE}" -j MASQUERADE 2>/dev/null || \
    run_firewall_command iptables -t nat -A POSTROUTING -s "${VPN_SUBNET}" -o "${WAN_IFACE}" -j MASQUERADE
if [[ $IPV6_ENABLED -eq 1 ]]; then
    ip6tables -t nat -C POSTROUTING -s "${VPN_IPV6_SUBNET}" -o "${WAN6_IFACE}" -j MASQUERADE 2>/dev/null || \
        run_firewall_command ip6tables -t nat -A POSTROUTING -s "${VPN_IPV6_SUBNET}" -o "${WAN6_IFACE}" -j MASQUERADE
fi
iptables -C INPUT -p udp --dport 500 -j ACCEPT 2>/dev/null || \
    run_firewall_command iptables -I INPUT -p udp --dport 500 -j ACCEPT
iptables -C INPUT -p udp --dport 4500 -j ACCEPT 2>/dev/null || \
    run_firewall_command iptables -I INPUT -p udp --dport 4500 -j ACCEPT
iptables -C INPUT -p esp -j ACCEPT 2>/dev/null || \
    run_firewall_command iptables -I INPUT -p esp -j ACCEPT
if ! client_server_block_rule -C 2>/dev/null; then
    if ! client_server_block_rule -I; then
        echo "Error: Could not install the default VPN-client access block."
        exit 1
    fi
fi
iptables -C FORWARD -s "${VPN_SUBNET}" -j ACCEPT 2>/dev/null || \
    run_firewall_command iptables -I FORWARD -s "${VPN_SUBNET}" -j ACCEPT
iptables -C FORWARD -d "${VPN_SUBNET}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
    run_firewall_command iptables -I FORWARD -d "${VPN_SUBNET}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
if [[ $IPV6_ENABLED -eq 1 ]]; then
    ip6tables -C INPUT -p udp --dport 500 -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I INPUT -p udp --dport 500 -j ACCEPT
    ip6tables -C INPUT -p udp --dport 4500 -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I INPUT -p udp --dport 4500 -j ACCEPT
    ip6tables -C INPUT -p esp -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I INPUT -p esp -j ACCEPT
    ip6tables -C INPUT -p ipv6-icmp -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I INPUT -p ipv6-icmp -j ACCEPT
    ip6tables -C FORWARD -p ipv6-icmp -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I FORWARD -p ipv6-icmp -j ACCEPT
    ip6tables -C FORWARD -s "${VPN_IPV6_SUBNET}" -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I FORWARD -s "${VPN_IPV6_SUBNET}" -j ACCEPT
    ip6tables -C FORWARD -d "${VPN_IPV6_SUBNET}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
        run_firewall_command ip6tables -I FORWARD -d "${VPN_IPV6_SUBNET}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
fi
if ! client_peer_rule_v4 -C DROP 2>/dev/null; then
    if ! client_peer_rule_v4 -I DROP; then
        echo "Error: Could not install the default IPv4 client-to-client block."
        exit 1
    fi
fi
if [[ $IPV6_ENABLED -eq 1 ]] && ! client_peer_rule_v6 -C DROP 2>/dev/null; then
    if ! client_peer_rule_v6 -I DROP; then
        echo "Error: Could not install the default IPv6 client-to-client block."
        exit 1
    fi
fi
if ! set_server_to_client_state DROP; then
    echo "Error: Could not install the default client-initiated-only firewall rules."
    exit 1
fi

txn_set_stage "starting-strongswan"
systemctl enable --now strongswan
swanctl --load-all

ui_info "6/6  Installing /usr/local/bin/pq-vpn-client and creating initial profile"
txn_set_stage "creating-initial-client"
cat > /usr/local/bin/pq-vpn-client <<'HELPER_EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077

VPN_DOMAIN="__VPN_DOMAIN_PLACEHOLDER__"
SWAN_DIR="/etc/swanctl"
CA_CERT="${SWAN_DIR}/x509ca/ca-cert.pem"
CA_KEY="${SWAN_DIR}/private/ca-key.pem"
CRL_FILE="${SWAN_DIR}/x509crl/ca-crl.pem"
OUT_DIR="/root/ikev2-client-profiles"
LEGACY_OUT_DIR="/root/vpn-profiles"
IPV6_MODE_FILE="${SWAN_DIR}/pq-vpn-ipv6-enabled"
if [[ -L $OUT_DIR || ( -e $OUT_DIR && ! -d $OUT_DIR ) ]]; then
    echo "Error: Client profile destination is not a directory: ${OUT_DIR}." >&2
    exit 1
fi
if [[ -L $LEGACY_OUT_DIR ]]; then
    echo "Error: Legacy client profile path is a symbolic link: ${LEGACY_OUT_DIR}." >&2
    exit 1
fi
if [[ -e $LEGACY_OUT_DIR ]]; then
    if [[ ! -d $LEGACY_OUT_DIR ]]; then
        echo "Error: Legacy client profile path is not a directory: ${LEGACY_OUT_DIR}." >&2
        exit 1
    fi
    if [[ -e $OUT_DIR ]]; then
        echo "Error: Both ${LEGACY_OUT_DIR} and ${OUT_DIR} exist."
        echo "Merge or move the existing client profiles manually, then rerun this command."
        exit 1
    fi
    if ! mv -- "$LEGACY_OUT_DIR" "$OUT_DIR"; then
        echo "Error: Could not migrate client profiles to ${OUT_DIR}." >&2
        exit 1
    fi
    echo "Migrated existing client profiles to ${OUT_DIR}."
fi
IPV6_ENABLED=1
if [[ -r $IPV6_MODE_FILE ]]; then
    read -r IPV6_ENABLED < "$IPV6_MODE_FILE"
    if [[ $IPV6_ENABLED != 0 && $IPV6_ENABLED != 1 ]]; then
        echo "Error: Invalid IPv6 mode in ${IPV6_MODE_FILE}."
        exit 1
    fi
fi
VPN_REMOTE_ADDR="$VPN_DOMAIN"
VPN_REMOTE_ADDR_RESOLVED=0

resolve_vpn_profile_endpoint() {
    if [[ $VPN_REMOTE_ADDR_RESOLVED -eq 1 ]]; then
        return 0
    fi
    if [[ $IPV6_ENABLED -eq 0 ]]; then
        local IPV4_ENDPOINT
        if ! IPV4_ENDPOINT=$(getent ahostsv4 "$VPN_DOMAIN" | awk 'NR == 1 { print $1; exit }') ||
           [[ -z $IPV4_ENDPOINT ]]; then
            echo "Error: Could not resolve an IPv4 VPN endpoint for ${VPN_DOMAIN}."
            return 1
        fi
        VPN_REMOTE_ADDR="$IPV4_ENDPOINT"
    fi
    VPN_REMOTE_ADDR_RESOLVED=1
}

if [[ $EUID -ne 0 ]]; then
    echo "Error: Please run this command as root."
    exit 1
fi

if ! command -v flock >/dev/null 2>&1; then
    echo "Error: Client management requires flock from util-linux."
    exit 1
fi
exec 9>/run/lock/pq-vpn-client.lock
if ! flock -x 9; then
    echo "Error: Could not acquire the client-management lock."
    exit 1
fi

mkdir -p "${SWAN_DIR}/x509crl" "${SWAN_DIR}/revoked" "${OUT_DIR}"

validate_client_name() {
    local CLIENT_NAME="$1"
    if [[ ! $CLIENT_NAME =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]]; then
        echo "Error: Client names must be 1-64 characters using letters, digits, '-' or '_'."
        exit 1
    fi
}

ensure_client_profile_dir() {
    local CLIENT_PROFILE_DIR="${OUT_DIR}/$1"

    if [[ -L $CLIENT_PROFILE_DIR ]]; then
        echo "Error: Client profile path is a symbolic link: ${CLIENT_PROFILE_DIR}." >&2
        return 1
    fi
    if ! mkdir -p -- "$CLIENT_PROFILE_DIR" || ! chmod 700 "$CLIENT_PROFILE_DIR"; then
        echo "Error: Could not prepare client profile directory '${CLIENT_PROFILE_DIR}'." >&2
        return 1
    fi
    return 0
}

export_client_pkcs12() {
    local CLIENT_NAME="$1"
    local OUTPUT_PATH="$2"
    local PASSWORD="$3"
    local OPENSSL_MAJOR
    local PASS_FILE=""
    local -a PASSOUT_ARGS LEGACY_ARGS=()

    OPENSSL_MAJOR=$(openssl version | sed -E 's/^OpenSSL ([0-9]+).*/\1/')
    if [[ $OPENSSL_MAJOR =~ ^[0-9]+$ ]] && (( OPENSSL_MAJOR >= 3 )); then
        LEGACY_ARGS=(-legacy)
    fi

    if [[ -n $PASSWORD ]]; then
        PASS_FILE=$(mktemp "${SWAN_DIR}/private/p12-pass.XXXXXX")
        if ! chmod 600 "$PASS_FILE" || ! printf '%s\n' "$PASSWORD" > "$PASS_FILE"; then
            rm -f -- "$PASS_FILE"
            echo "Error: Could not prepare the temporary PKCS#12 password file." >&2
            return 1
        fi
        PASSOUT_ARGS=(-passout "file:${PASS_FILE}")
    else
        PASSOUT_ARGS=(-passout "pass:")
    fi

    if ! openssl pkcs12 -export \
        -inkey "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem" \
        -in "${SWAN_DIR}/x509/${CLIENT_NAME}-cert.pem" \
        -certfile "${CA_CERT}" \
        -name "${CLIENT_NAME}" \
        -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES \
        "${LEGACY_ARGS[@]}" \
        -out "$OUTPUT_PATH" "${PASSOUT_ARGS[@]}"; then
        if [[ -n $PASS_FILE ]]; then
            rm -f -- "$PASS_FILE"
        fi
        return 1
    fi

    if [[ -n $PASS_FILE ]] && ! rm -f -- "$PASS_FILE"; then
        echo "Error: Could not remove temporary PKCS#12 password file." >&2
        return 1
    fi
}

ensure_client_pkcs12() {
    local CLIENT_NAME="$1"
    local P12_PATH="${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12"
    local TEMP_P12

    if [[ -f $P12_PATH ]] &&
       openssl pkcs12 -in "$P12_PATH" -noout -passin pass: >/dev/null 2>&1; then
        return 0
    fi

    TEMP_P12=$(mktemp "${P12_PATH}.XXXXXX")
    if ! export_client_pkcs12 "$CLIENT_NAME" "$TEMP_P12" ""; then
        rm -f -- "$TEMP_P12"
        echo "Error: Could not create the empty-password PKCS#12 for '${CLIENT_NAME}'." >&2
        return 1
    fi
    chmod 600 "$TEMP_P12"
    if ! mv -f -- "$TEMP_P12" "$P12_PATH"; then
        rm -f -- "$TEMP_P12"
        echo "Error: Could not install the empty-password PKCS#12 for '${CLIENT_NAME}'." >&2
        return 1
    fi
    return 0
}

generate_mobileconfig() {
    local CLIENT_NAME="$1"
    local PLATFORM="${2:-ios}"
    local CLIENT_PROFILE_DIR="${OUT_DIR}/${CLIENT_NAME}"
    local PROFILE_PATH PROFILE_DISPLAY_NAME VPN_DISPLAY_NAME VPN_USER_DEFINED_NAME
    local CA_B64 P12_B64 P12_PASSWORD PKCS12_PASSWORD_CONFIG P12_TEMP_FILE
    local UUID_TOP UUID_VPN UUID_CA UUID_P12 IPV6_PROFILE_CONFIG=""

    if ! ensure_client_profile_dir "$CLIENT_NAME"; then
        return 1
    fi

    case "${PLATFORM}" in
        ios)
            PROFILE_PATH="${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-ios.mobileconfig"
            PROFILE_DISPLAY_NAME="Post-Quantum IKEv2 (${CLIENT_NAME})"
            VPN_DISPLAY_NAME="PQ IKEv2 VPN"
            VPN_USER_DEFINED_NAME="PQ IKEv2 (${VPN_DOMAIN})"
            ;;
        macos)
            PROFILE_PATH="${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-mac.mobileconfig"
            PROFILE_DISPLAY_NAME="Post-Quantum IKEv2 for macOS (${CLIENT_NAME})"
            VPN_DISPLAY_NAME="PQ IKEv2 VPN (macOS)"
            VPN_USER_DEFINED_NAME="PQ IKEv2 (${VPN_DOMAIN}) (macOS)"
            ;;
        *)
            echo "Error: Unsupported Apple profile platform '${PLATFORM}'." >&2
            return 1
            ;;
    esac

    if ! resolve_vpn_profile_endpoint; then
        return 1
    fi
    P12_PASSWORD=$(python3 -c 'import secrets; alphabet="ABCDEFGHJKLMNPQRZabcdefghijkmnopqrstuvwxyz23456789"; print("".join(secrets.choice(alphabet) for _ in range(18)))')
    P12_TEMP_FILE=$(mktemp "${SWAN_DIR}/private/${CLIENT_NAME}.p12.XXXXXX")
    if ! export_client_pkcs12 "$CLIENT_NAME" "$P12_TEMP_FILE" "$P12_PASSWORD"; then
        if ! rm -f -- "$P12_TEMP_FILE"; then
            unset P12_PASSWORD
            echo "Error: Could not remove the temporary PKCS#12 identity." >&2
            return 1
        fi
        unset P12_PASSWORD
        return 1
    fi
    if ! P12_B64=$(base64 -w 0 "$P12_TEMP_FILE"); then
        rm -f -- "$P12_TEMP_FILE"
        unset P12_PASSWORD
        echo "Error: Could not encode the PKCS#12 identity for '${CLIENT_NAME}'." >&2
        return 1
    fi
    rm -f -- "$P12_TEMP_FILE"
    PKCS12_PASSWORD_CONFIG=$(cat <<EOF
            <key>Password</key>
            <string>${P12_PASSWORD}</string>
EOF
    )
    unset P12_PASSWORD
    CA_B64=$(base64 -w 0 "${CA_CERT}")
    UUID_TOP=$(uuidgen)
    UUID_VPN=$(uuidgen)
    UUID_CA=$(uuidgen)
    UUID_P12=$(uuidgen)
    if [[ $IPV6_ENABLED -eq 1 ]]; then
        IPV6_PROFILE_CONFIG=$(cat <<'EOF'
                <key>IPv6</key>
                <dict>
                    <key>OverridePrimary</key>
                    <integer>1</integer>
                </dict>
EOF
        )
    fi

    cat > "${PROFILE_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>PayloadContent</key>
    <array>
        <dict>
            <key>PayloadCertificateFileName</key>
            <string>ca.pem</string>
            <key>PayloadContent</key>
            <data>${CA_B64}</data>
            <key>PayloadDescription</key>
            <string>Root CA for Post-Quantum VPN</string>
            <key>PayloadDisplayName</key>
            <string>PQ VPN Root CA</string>
            <key>PayloadIdentifier</key>
            <string>com.vpn.pq.ca.${UUID_CA}</string>
            <key>PayloadType</key>
            <string>com.apple.security.root</string>
            <key>PayloadUUID</key>
            <string>${UUID_CA}</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
        </dict>
        <dict>
            <key>PayloadCertificateFileName</key>
            <string>${CLIENT_NAME}.p12</string>
            <key>PayloadContent</key>
            <data>${P12_B64}</data>
            <key>PayloadDescription</key>
            <string>Client Identity Certificate</string>
            <key>PayloadDisplayName</key>
            <string>${CLIENT_NAME}</string>
            <key>PayloadIdentifier</key>
            <string>com.vpn.pq.client.${UUID_P12}</string>
${PKCS12_PASSWORD_CONFIG}
            <key>PayloadType</key>
            <string>com.apple.security.pkcs12</string>
            <key>PayloadUUID</key>
            <string>${UUID_P12}</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
        </dict>
        <dict>
            <key>IKEv2</key>
            <dict>
                <key>AuthenticationMethod</key>
                <string>Certificate</string>
                <key>CertificateType</key>
                <string>ECDSA384</string>
                <key>ServerCertificateIssuerCommonName</key>
                <string>PQ VPN Root CA</string>
                <key>ChildSecurityAssociationParameters</key>
                <dict>
                    <key>DiffieHellmanGroup</key>
                    <integer>20</integer>
                    <key>EncryptionAlgorithm</key>
                    <string>AES-256-GCM</string>
                    <key>IntegrityAlgorithm</key>
                    <string>SHA2-384</string>
                    <key>PostQuantumKeyExchangeMethods</key>
                    <array>
                        <integer>36</integer>
                    </array>
                </dict>
                <key>EnablePFS</key>
                <integer>1</integer>
                <key>IKESecurityAssociationParameters</key>
                <dict>
                    <key>DiffieHellmanGroup</key>
                    <integer>20</integer>
                    <key>EncryptionAlgorithm</key>
                    <string>AES-256-GCM</string>
                    <key>IntegrityAlgorithm</key>
                    <string>SHA2-384</string>
                    <key>PostQuantumKeyExchangeMethods</key>
                    <array>
                        <integer>36</integer>
                    </array>
                </dict>
                <key>OnDemandEnabled</key>
                <integer>1</integer>
                <key>OnDemandRules</key>
                <array>
                    <dict>
                        <key>Action</key>
                        <string>Connect</string>
                    </dict>
                </array>
                <key>IPv4</key>
                <dict>
                    <key>OverridePrimary</key>
                    <integer>1</integer>
                </dict>
${IPV6_PROFILE_CONFIG}
                <key>LocalIdentifier</key>
                <string>${CLIENT_NAME}@${VPN_DOMAIN}</string>
                <key>PayloadCertificateUUID</key>
                <string>${UUID_P12}</string>
                <key>RemoteAddress</key>
                <string>${VPN_REMOTE_ADDR}</string>
                <key>RemoteIdentifier</key>
                <string>${VPN_DOMAIN}</string>
            </dict>
            <key>PayloadDescription</key>
            <string>Configures Post-Quantum IKEv2 VPN</string>
            <key>PayloadDisplayName</key>
            <string>${VPN_DISPLAY_NAME}</string>
            <key>PayloadIdentifier</key>
            <string>com.vpn.pq.ikev2.${UUID_VPN}</string>
            <key>PayloadType</key>
            <string>com.apple.vpn.managed</string>
            <key>PayloadUUID</key>
            <string>${UUID_VPN}</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
            <key>UserDefinedName</key>
            <string>${VPN_USER_DEFINED_NAME}</string>
            <key>VPNType</key>
            <string>IKEv2</string>
        </dict>
    </array>
    <key>PayloadDisplayName</key>
    <string>${PROFILE_DISPLAY_NAME}</string>
    <key>PayloadIdentifier</key>
    <string>com.vpn.pq.profile.${UUID_TOP}</string>
    <key>PayloadRemovalDisallowed</key>
    <false/>
    <key>PayloadType</key>
    <string>Configuration</string>
    <key>PayloadUUID</key>
    <string>${UUID_TOP}</string>
    <key>PayloadVersion</key>
    <integer>1</integer>
</dict>
</plist>
EOF
    chmod 600 "${PROFILE_PATH}"
}

generate_android_profile() {
    local CLIENT_NAME="$1"
    local CLIENT_PROFILE_DIR="${OUT_DIR}/${CLIENT_NAME}"
    local PROFILE_UUID

    if ! ensure_client_profile_dir "$CLIENT_NAME"; then
        return 1
    fi
    if ! resolve_vpn_profile_endpoint; then
        return 1
    fi
    PROFILE_UUID=$(uuidgen)
    python3 - "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-android.sswan" "${CLIENT_NAME}" "${VPN_DOMAIN}" \
        "${VPN_REMOTE_ADDR}" "${IPV6_ENABLED}" "${PROFILE_UUID}" "${CA_CERT}" \
        "${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12" <<'PY'
import base64
import json
import sys
from pathlib import Path

output_path, client_name, vpn_domain, vpn_remote_addr, ipv6_enabled, profile_uuid, ca_path, p12_path = sys.argv[1:]
subnets = ["0.0.0.0/0"]
if ipv6_enabled == "1":
    subnets.append("::/0")
profile = {
    "uuid": profile_uuid,
    "name": f"PQ IKEv2 ({client_name})",
    "type": "ikev2-cert",
    "ike-proposal": "aes256gcm16-prfsha384-ecp384-ke1_mlkem768",
    "esp-proposal": "aes256gcm16-ecp384-ke1_mlkem768",
    "remote": {
        "addr": vpn_remote_addr,
        "id": vpn_domain,
        "cert": base64.b64encode(Path(ca_path).read_bytes()).decode("ascii"),
    },
    "local": {
        "id": f"{client_name}@{vpn_domain}",
        "p12": base64.b64encode(Path(p12_path).read_bytes()).decode("ascii"),
    },
    "split-tunneling": {
        "subnets": subnets,
        "block-ipv4": True,
        "block-ipv6": True,
    },
}
Path(output_path).write_text(json.dumps(profile, indent=2) + "\n", encoding="utf-8")
PY
    chmod 600 "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-android.sswan"
}

generate_linux_setup_script() {
    local CLIENT_NAME="$1"
    local CLIENT_PROFILE_DIR="${OUT_DIR}/${CLIENT_NAME}"

    if ! ensure_client_profile_dir "$CLIENT_NAME"; then
        return 1
    fi
    if ! resolve_vpn_profile_endpoint; then
        return 1
    fi
    python3 - "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-linux.sh" "${CLIENT_NAME}" "${VPN_DOMAIN}" \
        "${VPN_REMOTE_ADDR}" "${IPV6_ENABLED}" "${CA_CERT}" \
        "${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12" <<'PY'
import base64
import sys
from pathlib import Path

output_path, client_name, vpn_domain, vpn_remote_addr, ipv6_enabled, ca_path, p12_path = sys.argv[1:]
template = r'''#!/usr/bin/env bash
set -euo pipefail
umask 077

VPN_DOMAIN="__VPN_DOMAIN__"
CLIENT_NAME="__CLIENT_NAME__"
CONNECTION="pq-vpn-${CLIENT_NAME}"
VPN_REMOTE_ADDR="__VPN_REMOTE_ADDR__"
IPV6_ENABLED=__IPV6_ENABLED__
AUTO_CONNECT_ON_BOOT=0
INSTALL_KILL_SWITCH=0
CA_B64="__CA_B64__"
P12_B64="__P12_B64__"
SWAN_DIR="/etc/swanctl"
CONF_FILE="${SWAN_DIR}/conf.d/${CONNECTION}.conf"

if [[ $EUID -ne 0 ]]; then
    echo "Error: Run this script as root, for example: sudo bash $0"
    exit 1
fi

if [[ ! -f /etc/os-release ]] || ! command -v apt-get >/dev/null || ! command -v systemctl >/dev/null; then
    echo "Error: This client setup script supports Debian/Ubuntu with systemd."
    exit 1
fi

. /etc/os-release
if [[ ${ID:-} != "debian" && ${ID:-} != "ubuntu" && ${ID_LIKE:-} != *debian* ]]; then
    echo "Error: This client setup script supports Debian/Ubuntu only."
    exit 1
fi

if [[ -e $CONF_FILE || -e "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem" ]]; then
    echo "Error: A VPN configuration for '${CLIENT_NAME}' already exists."
    echo "Refusing to overwrite existing credentials or configuration."
    exit 1
fi

if [[ ! -t 0 ]]; then
    echo "Error: Run this script from an interactive terminal to choose optional setup settings."
    exit 1
fi

read -r -p "Enable automatic VPN connection on boot? [y/N]: " AUTO_START_CHOICE
case "$AUTO_START_CHOICE" in
    y|Y|yes|YES) AUTO_CONNECT_ON_BOOT=1 ;;
esac

read -r -p "Install a fail-closed kill switch? When enabled, non-VPN traffic is blocked while the tunnel is down. [y/N]: " KILL_SWITCH_CHOICE
case "$KILL_SWITCH_CHOICE" in
    y|Y|yes|YES) INSTALL_KILL_SWITCH=1 ;;
esac

if [[ $IPV6_ENABLED -eq 0 && $INSTALL_KILL_SWITCH -eq 0 ]]; then
    echo "Warning: This profile tunnels IPv4 only; IPv6 traffic may use the client's ordinary network."
    echo "Choose the kill switch to block non-VPN IPv6 traffic."
fi

if [[ $INSTALL_KILL_SWITCH -eq 1 ]]; then
    if [[ $IPV6_ENABLED -eq 0 ]]; then
        VPN_ENDPOINT_IP="$VPN_REMOTE_ADDR"
    else
        if ! VPN_ENDPOINT_IP=$(getent ahostsv4 "$VPN_DOMAIN" | awk 'NR == 1 { print $1; exit }') ||
           [[ ! $VPN_ENDPOINT_IP =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            echo "Error: Could not resolve ${VPN_DOMAIN} to an IPv4 VPN endpoint for the kill switch."
            exit 1
        fi
    fi
    VPN_REMOTE_ADDR="$VPN_ENDPOINT_IP"
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y build-essential wget ca-certificates openssl libgmp-dev \
    libssl-dev pkg-config libsystemd-dev iproute2
if [[ $INSTALL_KILL_SWITCH -eq 1 ]]; then
    apt-get install -y nftables
fi

SYSTEMD_UNIT_DIR=$(pkg-config --variable=systemdsystemunitdir systemd 2>/dev/null || true)
if [[ -z $SYSTEMD_UNIT_DIR || ! -d $SYSTEMD_UNIT_DIR ]]; then
    for CANDIDATE in /usr/lib/systemd/system /lib/systemd/system; do
        if [[ -d $CANDIDATE ]]; then
            SYSTEMD_UNIT_DIR="$CANDIDATE"
            break
        fi
    done
fi
if [[ -z $SYSTEMD_UNIT_DIR || ! -d $SYSTEMD_UNIT_DIR ]]; then
    echo "Error: Could not locate the systemd system unit directory."
    exit 1
fi

mkdir -p /usr/local/src
BUILD_DIR=$(mktemp -d /usr/local/src/pq-vpn-client.XXXXXX)
cleanup() {
    if [[ -n ${BUILD_DIR:-} && $BUILD_DIR == /usr/local/src/pq-vpn-client.* && -d $BUILD_DIR ]]; then
        rm -rf -- "$BUILD_DIR"
    fi
}
trap cleanup EXIT

P12_FILE="${BUILD_DIR}/${CLIENT_NAME}.p12"
CA_FILE="${SWAN_DIR}/x509ca/pq-vpn-ca.pem"
CLIENT_CERT="${SWAN_DIR}/x509/${CLIENT_NAME}-cert.pem"
CLIENT_KEY="${SWAN_DIR}/private/${CLIENT_NAME}-key.pem"

printf '%s' "$P12_B64" | base64 -d > "$P12_FILE"
printf '%s' "$CA_B64" | base64 -d > "${BUILD_DIR}/ca.pem"
if ! openssl pkcs12 -in "$P12_FILE" -clcerts -nokeys \
    -passin pass: -out "${BUILD_DIR}/${CLIENT_NAME}-cert.pem"; then
    echo "Error: Could not read the empty-password PKCS#12 file."
    exit 1
fi
if ! openssl pkcs12 -in "$P12_FILE" -nocerts -nodes \
    -passin pass: -out "${BUILD_DIR}/${CLIENT_NAME}-key.pem"; then
    echo "Error: Could not extract the client private key."
    exit 1
fi
chmod 600 "${BUILD_DIR}/${CLIENT_NAME}-key.pem"
chmod 644 "${BUILD_DIR}/${CLIENT_NAME}-cert.pem"
unset P12_B64 CA_B64

echo "Downloading the latest stable StrongSwan release with ML-KEM support..."
ARCHIVE="${BUILD_DIR}/strongswan.tar.bz2"
wget -q -O "$ARCHIVE" https://download.strongswan.org/strongswan.tar.bz2
SOURCE_ROOT=$(tar -tjf "$ARCHIVE" |
    awk -F/ 'found == 0 && $1 ~ /^strongswan-[0-9]+(\.[0-9]+)*$/ {print $1; found = 1}')
if [[ ! $SOURCE_ROOT =~ ^strongswan-[0-9]+(\.[0-9]+)*$ ]]; then
    echo "Error: The StrongSwan source archive has an unexpected layout."
    exit 1
fi
tar -xjf "$ARCHIVE" -C "$BUILD_DIR"
SOURCE_DIR="${BUILD_DIR}/${SOURCE_ROOT}"

echo "Building ${SOURCE_ROOT} with ML-KEM and OpenSSL support..."
(
    cd "$SOURCE_DIR"
    ./configure --prefix=/usr --sysconfdir=/etc \
        --enable-openssl --enable-ml --enable-resolve --enable-systemd --enable-swanctl \
        --with-systemdsystemunitdir="$SYSTEMD_UNIT_DIR" \
        --disable-stroke --disable-scepclient
    make -j"$(nproc)"
)

mkdir -p "$SWAN_DIR"
CONFIG_BACKUP="${BUILD_DIR}/swanctl-backup"
mkdir -m 700 "$CONFIG_BACKUP"
cp -a "${SWAN_DIR}/." "$CONFIG_BACKUP/"
if ! (cd "$SOURCE_DIR" && make install); then
    if ! cp -a "${CONFIG_BACKUP}/." "$SWAN_DIR/"; then
        echo "Error: StrongSwan install failed and configuration restore also failed."
        exit 1
    fi
    echo "Error: StrongSwan install failed; restored existing VPN configuration."
    exit 1
fi
if ! cp -a "${CONFIG_BACKUP}/." "$SWAN_DIR/"; then
    echo "Error: Could not restore existing StrongSwan configuration."
    exit 1
fi

mkdir -p "${SWAN_DIR}/x509ca" "${SWAN_DIR}/x509" "${SWAN_DIR}/private" "${SWAN_DIR}/conf.d"
chmod 700 "${SWAN_DIR}/private"
install -m 644 "${BUILD_DIR}/ca.pem" "$CA_FILE"
install -m 644 "${BUILD_DIR}/${CLIENT_NAME}-cert.pem" "$CLIENT_CERT"
install -m 600 "${BUILD_DIR}/${CLIENT_NAME}-key.pem" "$CLIENT_KEY"
rm -f "$P12_FILE"

VIPS="0.0.0.0"
REMOTE_TS="0.0.0.0/0"
if [[ $IPV6_ENABLED -eq 1 ]]; then
    VIPS+=", ::"
    REMOTE_TS+=", ::/0"
fi

cat > "$CONF_FILE" <<EOF
connections {
    ${CONNECTION} {
        version = 2
        remote_addrs = ${VPN_REMOTE_ADDR}
        vips = ${VIPS}
        fragmentation = yes
        mobike = yes
        proposals = aes256gcm16-prfsha384-ecp384-ke1_mlkem768
        local {
            auth = pubkey
            certs = ${CLIENT_NAME}-cert.pem
            id = ${CLIENT_NAME}@${VPN_DOMAIN}
        }
        remote {
            auth = pubkey
            id = ${VPN_DOMAIN}
        }
        children {
            net {
                remote_ts = ${REMOTE_TS}
                esp_proposals = aes256gcm16-ecp384-ke1_mlkem768
                dpd_action = restart
            }
        }
    }
}
EOF
chmod 600 "$CONF_FILE"

MAIN_CONF="${SWAN_DIR}/swanctl.conf"
if [[ ! -f $MAIN_CONF ]]; then
    printf 'include conf.d/*.conf\n' > "$MAIN_CONF"
elif ! grep -Fqx 'include conf.d/*.conf' "$MAIN_CONF"; then
    printf '\ninclude conf.d/*.conf\n' >> "$MAIN_CONF"
fi
chmod 600 "$MAIN_CONF"

if [[ $INSTALL_KILL_SWITCH -eq 1 ]]; then
    KILLSWITCH_TABLE="pq_vpn_${CLIENT_NAME//-/_}"
    KILLSWITCH_RULES="/etc/nftables.d/${CONNECTION}-killswitch.nft"
    KILLSWITCH_LOADER="/usr/local/sbin/${CONNECTION}-killswitch"
    KILLSWITCH_UNIT="${CONNECTION}-killswitch.service"
    mkdir -p /etc/nftables.d
    cat > "$KILLSWITCH_RULES" <<EOF
table inet ${KILLSWITCH_TABLE} {
    chain output {
        type filter hook output priority filter; policy drop;
        oifname "lo" accept
        ip protocol icmp icmp type { destination-unreachable, time-exceeded, parameter-problem } accept
        ip6 nexthdr icmpv6 icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept
        udp sport 68 udp dport 67 accept
        udp sport 546 udp dport 547 accept
        ip daddr ${VPN_ENDPOINT_IP} udp dport { 500, 4500 } accept
        ip daddr ${VPN_ENDPOINT_IP} ip protocol esp accept
        ipsec out ip daddr ${VPN_ENDPOINT_IP} accept
    }
    chain forward {
        type filter hook forward priority filter; policy drop;
        ipsec out ip daddr ${VPN_ENDPOINT_IP} accept
    }
}
EOF
    chmod 600 "$KILLSWITCH_RULES"

    cat > "$KILLSWITCH_LOADER" <<EOF
#!/usr/bin/env bash
set -euo pipefail

TABLE="${KILLSWITCH_TABLE}"
RULES="${KILLSWITCH_RULES}"

case "\${1:-apply}" in
    apply)
        if nft list table inet "\$TABLE" >/dev/null 2>&1; then
            {
                printf 'delete table inet %s\\n' "\$TABLE"
                cat "\$RULES"
            } | nft -f -
        else
            nft -f "\$RULES"
        fi
        ;;
    remove)
        if nft list table inet "\$TABLE" >/dev/null 2>&1; then
            nft delete table inet "\$TABLE"
        fi
        ;;
    *)
        echo "Usage: \$0 [apply|remove]" >&2
        exit 2
        ;;
esac
EOF
    chmod 700 "$KILLSWITCH_LOADER"

    cat > "/etc/systemd/system/${KILLSWITCH_UNIT}" <<EOF
[Unit]
Description=Fail-closed VPN kill switch for ${CLIENT_NAME}
DefaultDependencies=no
After=local-fs.target nftables.service
Before=network-pre.target strongswan.service

[Service]
Type=oneshot
ExecStart=${KILLSWITCH_LOADER} apply
RemainAfterExit=yes
ExecStop=${KILLSWITCH_LOADER} remove

[Install]
WantedBy=network-pre.target
EOF
fi

if [[ $AUTO_CONNECT_ON_BOOT -eq 1 ]]; then
    AUTO_CONNECT_UNIT="${CONNECTION}.service"
    cat > "/etc/systemd/system/${AUTO_CONNECT_UNIT}" <<EOF
[Unit]
Description=Automatic VPN connection for ${CLIENT_NAME}
Wants=network-online.target
Requires=strongswan.service
PartOf=strongswan.service
After=network-online.target strongswan.service

[Service]
Type=oneshot
ExecStartPre=/usr/sbin/swanctl --load-all
ExecStart=/usr/sbin/swanctl --initiate --ike ${CONNECTION} --child net
RemainAfterExit=yes
Restart=on-failure
RestartSec=30s
TimeoutStartSec=90s

[Install]
WantedBy=multi-user.target
EOF
fi

systemctl daemon-reload
if [[ $INSTALL_KILL_SWITCH -eq 1 ]]; then
    if ! nft -c -f "$KILLSWITCH_RULES"; then
        echo "Error: The generated nftables kill-switch rules failed validation."
        exit 1
    fi
    if ! systemctl enable --now "$KILLSWITCH_UNIT"; then
        echo "Error: Could not activate the kill switch; StrongSwan was not started."
        echo "Recovery, if needed: sudo systemctl disable --now ${KILLSWITCH_UNIT}"
        exit 1
    fi
fi
systemctl enable --now strongswan
swanctl --load-all
if [[ $AUTO_CONNECT_ON_BOOT -eq 1 ]]; then
    if ! systemctl enable "$AUTO_CONNECT_UNIT"; then
        echo "Error: Could not enable automatic connection startup."
        exit 1
    fi
    if ! systemctl start "$AUTO_CONNECT_UNIT"; then
        echo "Automatic connection is enabled; systemd will retry if the initial connection fails."
        echo "Check with: sudo journalctl -u ${AUTO_CONNECT_UNIT} -e"
    fi
else
    if ! swanctl --initiate --ike "$CONNECTION" --child net; then
        echo "VPN setup completed, but connection failed. Check network access and:"
        echo "  journalctl -u strongswan -e"
        if [[ $INSTALL_KILL_SWITCH -eq 1 ]]; then
            echo "The kill switch remains active. To disable it: sudo systemctl disable --now ${KILLSWITCH_UNIT}"
        fi
        exit 1
    fi
fi

if [[ $AUTO_CONNECT_ON_BOOT -eq 1 ]]; then
    echo "Linux VPN client configured for automatic connection using the PQ-only proposals."
else
    echo "Linux VPN client configured and connected using the PQ-only proposals."
fi
echo "Disconnect with: sudo swanctl --terminate --ike ${CONNECTION}"
echo "Connection name: ${CONNECTION}"
if [[ $AUTO_CONNECT_ON_BOOT -eq 1 ]]; then
    echo "Automatic startup: enabled (${AUTO_CONNECT_UNIT})"
    echo "Disable automatic startup with: sudo systemctl disable --now ${AUTO_CONNECT_UNIT}"
fi
if [[ $INSTALL_KILL_SWITCH -eq 1 ]]; then
    echo "Kill switch: enabled (${KILLSWITCH_UNIT})"
    echo "The VPN endpoint is pinned to ${VPN_ENDPOINT_IP}; rerun setup if its IP changes."
    echo "Disable the kill switch with: sudo systemctl disable --now ${KILLSWITCH_UNIT}"
fi
'''
template = template.replace("__VPN_DOMAIN__", vpn_domain)
template = template.replace("__CLIENT_NAME__", client_name)
template = template.replace("__VPN_REMOTE_ADDR__", vpn_remote_addr)
template = template.replace("__IPV6_ENABLED__", ipv6_enabled)
template = template.replace("__CA_B64__", base64.b64encode(Path(ca_path).read_bytes()).decode("ascii"))
template = template.replace("__P12_B64__", base64.b64encode(Path(p12_path).read_bytes()).decode("ascii"))
Path(output_path).write_text(template, encoding="utf-8")
PY
    chmod 600 "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-linux.sh"
}

generate_windows_setup_script() {
    local CLIENT_NAME="$1"
    local CLIENT_PROFILE_DIR="${OUT_DIR}/${CLIENT_NAME}"

    if ! ensure_client_profile_dir "$CLIENT_NAME"; then
        return 1
    fi
    if ! resolve_vpn_profile_endpoint; then
        return 1
    fi
    python3 - "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-windows.ps1" "${CLIENT_NAME}" "${VPN_DOMAIN}" \
        "${VPN_REMOTE_ADDR}" "${IPV6_ENABLED}" "${CA_CERT}" \
        "${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12" <<'PY'
import base64
import sys
from pathlib import Path

output_path, client_name, vpn_domain, vpn_remote_addr, ipv6_enabled, ca_path, p12_path = sys.argv[1:]
template = r'''#Requires -Version 5.1
#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"
$VpnName = "PQ IKEv2 (__VPN_DOMAIN__)"
$ClientName = "__CLIENT_NAME__"
$ServerAddress = "__VPN_REMOTE_ADDR__"
$P12Base64 = "__P12_B64__"
$CaBase64 = "__CA_B64__"

if (-not (Test-Path "Cert:\CurrentUser\My")) {
    throw "The Windows certificate store is unavailable."
}

$tempP12 = Join-Path $env:TEMP ("pq-vpn-" + [guid]::NewGuid().ToString("N") + ".p12")

try {
    [IO.File]::WriteAllBytes($tempP12, [Convert]::FromBase64String($P12Base64))

    $emptyPassword = ConvertTo-SecureString "" -AsPlainText -Force
    $clientCertificate = Import-PfxCertificate `
        -FilePath $tempP12 `
        -CertStoreLocation "Cert:\CurrentUser\My" `
        -Password $emptyPassword

    $caCertificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
        [Convert]::FromBase64String($CaBase64)
    )
    $rootStore = [System.Security.Cryptography.X509Certificates.X509Store]::new(
        [System.Security.Cryptography.X509Certificates.StoreName]::Root,
        [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser
    )
    $rootStore.Open(
        [System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite
    )
    $existingCa = $rootStore.Certificates.Find(
        [System.Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint,
        $caCertificate.Thumbprint,
        $false
    )
    if ($existingCa.Count -eq 0) {
        $rootStore.Add($caCertificate)
    }
    $rootStore.Close()

    $existing = Get-VpnConnection -Name $VpnName -AllUserConnection -ErrorAction SilentlyContinue
    if ($null -ne $existing) {
        throw "A VPN connection named '$VpnName' already exists. Remove it before rerunning this script."
    }

    Add-VpnConnection `
        -Name $VpnName `
        -ServerAddress $ServerAddress `
        -TunnelType Ikev2 `
        -AuthenticationMethod MachineCertificate `
        -EncryptionLevel Required `
        -RememberCredential `
        -AllUserConnection

    Write-Host "Windows VPN profile '$VpnName' was configured."
    Write-Host "Client identity: $ClientName"
    Write-Host "Connect from: Settings -> Network & Internet -> VPN"
}
finally {
    Remove-Item -LiteralPath $tempP12 -Force -ErrorAction SilentlyContinue
}
'''
template = template.replace("__VPN_DOMAIN__", vpn_domain)
template = template.replace("__CLIENT_NAME__", client_name)
template = template.replace("__VPN_REMOTE_ADDR__", vpn_remote_addr)
template = template.replace("__CA_B64__", base64.b64encode(Path(ca_path).read_bytes()).decode("ascii"))
template = template.replace("__P12_B64__", base64.b64encode(Path(p12_path).read_bytes()).decode("ascii"))
Path(output_path).write_text(template, encoding="utf-8")
PY
    chmod 600 "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-windows.ps1"
}

show_client_profiles() {
    local CLIENT_NAME="$1"
    local PROFILE
    local LEGACY_PROFILE
    local SERVER_IP
    local REPACKAGE_LEGACY_PROFILES=0
    local P12_PATH="${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12"
    local CLIENT_PROFILE_DIR="${OUT_DIR}/${CLIENT_NAME}"
    local LEGACY_PROFILE_FILES=(
        "${OUT_DIR}/${CLIENT_NAME}.mobileconfig"
        "${OUT_DIR}/${CLIENT_NAME}-macos.mobileconfig"
        "${OUT_DIR}/${CLIENT_NAME}.sswan"
        "${OUT_DIR}/${CLIENT_NAME}-linux.sh"
        "${OUT_DIR}/${CLIENT_NAME}-windows.ps1"
        "${OUT_DIR}/${CLIENT_NAME}.p12.password"
    )
    local PROFILE_FILES=(
        "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-ios.mobileconfig"
        "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-mac.mobileconfig"
        "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-android.sswan"
        "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-linux.sh"
        "${CLIENT_PROFILE_DIR}/${CLIENT_NAME}-windows.ps1"
    )

    validate_client_name "${CLIENT_NAME}"
    if [[ ! -f "${SWAN_DIR}/x509/${CLIENT_NAME}-cert.pem" ||
          ! -f "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem" ]]; then
        echo "Error: Required credentials for client '${CLIENT_NAME}' are missing."
        return 1
    fi
    for LEGACY_PROFILE in "${LEGACY_PROFILE_FILES[@]}"; do
        if [[ -e $LEGACY_PROFILE || -L $LEGACY_PROFILE ]]; then
            REPACKAGE_LEGACY_PROFILES=1
            break
        fi
    done
    if [[ ! -f $P12_PATH ]] ||
       ! openssl pkcs12 -in "$P12_PATH" -noout -passin pass: >/dev/null 2>&1; then
        REPACKAGE_LEGACY_PROFILES=1
    fi
    if ! ensure_client_pkcs12 "$CLIENT_NAME"; then
        return 1
    fi
    if (( REPACKAGE_LEGACY_PROFILES )); then
        if ! rm -f -- "${LEGACY_PROFILE_FILES[@]}"; then
            echo "Error: Could not remove legacy client profile files." >&2
            return 1
        fi
    fi
    if ! ensure_client_profile_dir "$CLIENT_NAME"; then
        return 1
    fi

    if [[ ! -f "${PROFILE_FILES[0]}" ]]; then
        generate_mobileconfig "${CLIENT_NAME}"
    fi
    if [[ ! -f "${PROFILE_FILES[1]}" ]]; then
        generate_mobileconfig "${CLIENT_NAME}" macos
    fi
    if [[ ! -f "${PROFILE_FILES[2]}" ]]; then
        generate_android_profile "${CLIENT_NAME}"
    fi
    if [[ ! -f "${PROFILE_FILES[3]}" ]]; then
        generate_linux_setup_script "${CLIENT_NAME}"
    fi
    if [[ ! -f "${PROFILE_FILES[4]}" ]]; then
        generate_windows_setup_script "${CLIENT_NAME}"
    fi

    for PROFILE in "${PROFILE_FILES[@]}"; do
        if [[ ! -f "$PROFILE" ]]; then
            echo "Error: Expected profile file was not created: ${PROFILE}"
            return 1
        fi
    done

    if ! SERVER_IP=$(getent ahostsv4 "$VPN_DOMAIN" | awk 'NR == 1 { print $1; exit }'); then
        SERVER_IP=""
    fi
    if [[ -z "$SERVER_IP" ]]; then
        echo "Error: Could not resolve an IPv4 address for ${VPN_DOMAIN}."
        echo "Check the server's DNS resolution and try again."
        return 1
    fi

    echo "Profiles for '${CLIENT_NAME}' are ready."
    echo "Detected server IPv4 address: ${SERVER_IP}"
    echo "Run this command from your local computer:"
    printf 'mkdir -p ~/Desktop/%s && scp \\\n' "$CLIENT_NAME"
    for PROFILE in "${PROFILE_FILES[@]}"; do
        printf '    root@%s:%s \\\n' "$SERVER_IP" "$PROFILE"
    done
    printf '    ~/Desktop/%s/\n' "$CLIENT_NAME"
}

add_client() {
    local CLIENT_NAME="$1"
    local CLIENT_ARTIFACT
    local CLIENT_ARTIFACTS=(
        "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem"
        "${SWAN_DIR}/x509/${CLIENT_NAME}-cert.pem"
        "${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12"
        "${OUT_DIR}/${CLIENT_NAME}"
        "${OUT_DIR}/${CLIENT_NAME}.p12.password"
        "${OUT_DIR}/${CLIENT_NAME}.mobileconfig"
        "${OUT_DIR}/${CLIENT_NAME}-macos.mobileconfig"
        "${OUT_DIR}/${CLIENT_NAME}.sswan"
        "${OUT_DIR}/${CLIENT_NAME}-linux.sh"
        "${OUT_DIR}/${CLIENT_NAME}-windows.ps1"
    )

    validate_client_name "${CLIENT_NAME}"
    for CLIENT_ARTIFACT in "${CLIENT_ARTIFACTS[@]}"; do
        if [[ -e "$CLIENT_ARTIFACT" || -L "$CLIENT_ARTIFACT" ]]; then
            echo "Error: Client '${CLIENT_NAME}' already has files; refusing to overwrite credentials."
            return 1
        fi
    done

    CLIENT_CREATE_NAME="${CLIENT_NAME}"
    trap cleanup_failed_client_creation EXIT

    echo "Generating keys and certificate for '${CLIENT_NAME}'..."
    pki --gen --type ecdsa --size 384 --outform pem > "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem"
    chmod 600 "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem"
    pki --pub --in "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem" --type ecdsa | \
        pki --issue --lifetime 1825 --cacert "${CA_CERT}" \
        --cakey "${CA_KEY}" --dn "CN=${CLIENT_NAME}@${VPN_DOMAIN}" \
        --san "${CLIENT_NAME}@${VPN_DOMAIN}" --flag clientAuth \
        --outform pem > "${SWAN_DIR}/x509/${CLIENT_NAME}-cert.pem"

    ensure_client_pkcs12 "$CLIENT_NAME"

    generate_mobileconfig "${CLIENT_NAME}"
    generate_mobileconfig "${CLIENT_NAME}" macos
    generate_android_profile "${CLIENT_NAME}"
    generate_linux_setup_script "${CLIENT_NAME}"
    generate_windows_setup_script "${CLIENT_NAME}"
    echo "Client profiles saved under: ${OUT_DIR}/${CLIENT_NAME}/"
    echo "iOS profile: ${OUT_DIR}/${CLIENT_NAME}/${CLIENT_NAME}-ios.mobileconfig"
    echo "macOS profile: ${OUT_DIR}/${CLIENT_NAME}/${CLIENT_NAME}-mac.mobileconfig"
    echo "Both Apple profiles include the matching PKCS#12 password."
    echo "Android profile: ${OUT_DIR}/${CLIENT_NAME}/${CLIENT_NAME}-android.sswan"
    echo "Linux setup script: ${OUT_DIR}/${CLIENT_NAME}/${CLIENT_NAME}-linux.sh"
    echo "Windows setup script: ${OUT_DIR}/${CLIENT_NAME}/${CLIENT_NAME}-windows.ps1"
    echo "Android and Linux packages use a PKCS#12 identity with an empty password."
    trap - EXIT
    CLIENT_CREATE_NAME=""
}

revoke_client() {
    local CLIENT_NAME="$1"
    local CERT_PATH="${SWAN_DIR}/x509/${CLIENT_NAME}-cert.pem"
    local CLIENT_PROFILE_DIR="${OUT_DIR}/${CLIENT_NAME}"
    validate_client_name "${CLIENT_NAME}"

    if [[ ! -f "${CERT_PATH}" ]]; then
        echo "Error: Certificate for '${CLIENT_NAME}' not found."
        exit 1
    fi

    echo "Revoking certificate for '${CLIENT_NAME}'..."
    if [[ -f "${CRL_FILE}" ]]; then
        pki --signcrl --cacert "${CA_CERT}" --cakey "${CA_KEY}" \
            --reason superseded --cert "${CERT_PATH}" \
            --lastcrl "${CRL_FILE}" --outform pem > "${CRL_FILE}.tmp"
        mv "${CRL_FILE}.tmp" "${CRL_FILE}"
    else
        pki --signcrl --cacert "${CA_CERT}" --cakey "${CA_KEY}" \
            --reason superseded --cert "${CERT_PATH}" \
            --outform pem > "${CRL_FILE}"
    fi

    mv "${CERT_PATH}" "${SWAN_DIR}/revoked/"
    rm -f "${SWAN_DIR}/private/${CLIENT_NAME}-key.pem" \
          "${SWAN_DIR}/pkcs12/${CLIENT_NAME}.p12" \
          "${OUT_DIR}/${CLIENT_NAME}.mobileconfig" \
          "${OUT_DIR}/${CLIENT_NAME}-macos.mobileconfig" \
          "${OUT_DIR}/${CLIENT_NAME}.sswan" \
          "${OUT_DIR}/${CLIENT_NAME}-linux.sh" \
          "${OUT_DIR}/${CLIENT_NAME}-windows.ps1" \
          "${OUT_DIR}/${CLIENT_NAME}.p12.password"
    if ! rm -rf -- "$CLIENT_PROFILE_DIR"; then
        echo "Error: Could not remove generated profiles for '${CLIENT_NAME}'." >&2
        return 1
    fi

    if ! swanctl --load-creds; then
        echo "Error: Client files were removed and the CRL was updated, but StrongSwan could not reload credentials."
        if ! swanctl --terminate --ike ikev2-pq --remote-id "${CLIENT_NAME}@${VPN_DOMAIN}"; then
            echo "Warning: Could not confirm termination of the client's active session."
        fi
        return 1
    fi

    if ! swanctl --terminate --ike ikev2-pq --remote-id "${CLIENT_NAME}@${VPN_DOMAIN}"; then
        echo "Warning: No active session was terminated; verify active sessions if this client was connected."
    fi
    echo "Client '${CLIENT_NAME}' has been revoked; active-session termination was attempted."
}

list_clients() {
    echo "=== Provisioned Clients ==="
    for cert in "${SWAN_DIR}"/x509/*-cert.pem; do
        [[ -e "$cert" ]] || continue
        name=$(basename "$cert" -cert.pem)
        [[ "$name" == "server" ]] && continue
        echo " - $name"
    done
    echo ""
    echo "=== Currently Connected Sessions ==="
    swanctl --list-sas
}

cleanup_failed_client_creation() {
    local STATUS=$?
    local CLEANUP_FAILED=0
    trap - EXIT

    if [[ -n ${CLIENT_CREATE_NAME:-} ]]; then
        if ! rm -f -- \
            "${SWAN_DIR}/private/${CLIENT_CREATE_NAME}-key.pem" \
            "${SWAN_DIR}/x509/${CLIENT_CREATE_NAME}-cert.pem" \
            "${SWAN_DIR}/pkcs12/${CLIENT_CREATE_NAME}.p12" \
            "${OUT_DIR}/${CLIENT_CREATE_NAME}.p12.password" \
            "${OUT_DIR}/${CLIENT_CREATE_NAME}.mobileconfig" \
            "${OUT_DIR}/${CLIENT_CREATE_NAME}-macos.mobileconfig" \
            "${OUT_DIR}/${CLIENT_CREATE_NAME}.sswan" \
            "${OUT_DIR}/${CLIENT_CREATE_NAME}-linux.sh" \
            "${OUT_DIR}/${CLIENT_CREATE_NAME}-windows.ps1"; then
            CLEANUP_FAILED=1
        fi
        if ! rm -rf -- "${OUT_DIR}/${CLIENT_CREATE_NAME}"; then
            CLEANUP_FAILED=1
        fi
        if (( CLEANUP_FAILED )); then
            echo "Warning: Failed to remove all partial client files for '${CLIENT_CREATE_NAME}'." >&2
        else
            echo "Removed partial files for '${CLIENT_CREATE_NAME}' after client creation failed." >&2
        fi
    fi

    exit "$STATUS"
}

case "${1:-}" in
    add)
        [[ -z "${2:-}" ]] && { echo "Usage: $0 add <client-name>"; exit 1; }
        add_client "$2"
        ;;
    revoke)
        [[ -z "${2:-}" ]] && { echo "Usage: $0 revoke <client-name>"; exit 1; }
        revoke_client "$2"
        ;;
    list)
        list_clients
        ;;
    profiles)
        [[ -z "${2:-}" ]] && { echo "Usage: $0 profiles <client-name>"; exit 1; }
        show_client_profiles "$2"
        ;;
    *)
        echo "Usage: $0 {add <name> | revoke <name> | list | profiles <name>}"
        exit 1
        ;;
esac
HELPER_EOF

# Inject VPN_DOMAIN into the helper script and make executable
sed -i "s|__VPN_DOMAIN_PLACEHOLDER__|${VPN_DOMAIN}|g" /usr/local/bin/pq-vpn-client
chmod +x /usr/local/bin/pq-vpn-client

# Generate the initial client using the newly installed helper
/usr/local/bin/pq-vpn-client add "${INITIAL_CLIENT}"

txn_set_stage "persisting-firewall"
if ! netfilter-persistent save; then
    echo "Error: Could not save firewall rules; the installation will be rolled back." >&2
    echo "Inspect firewall persistence before retrying setup." >&2
    installer_log_event ERROR "Firewall rules could not be persisted; installation aborted."
    exit 1
fi

txn_set_stage "committing"
printf 'committed\n' > "${INSTALL_TXN_DIR}/status"
INSTALL_TXN_ACTIVE=0
if ! txn_remove_directory; then
    echo "Warning: Setup completed, but the committed recovery data could not be removed." >&2
fi
cleanup_install_build
trap - EXIT INT TERM

ui_header "INSTALLATION SUCCESSFUL" "Hybrid post-quantum IKEv2 VPN server is ready"
installer_log_event INFO "First-time installation completed successfully."
printf '  %bKey exchange%b  ECP-384 + ML-KEM-768; classical fallback disabled\n' \
    "$UI_BOLD" "$UI_RESET"
printf '  %bClient profiles%b %s/\n' "$UI_BOLD" "$UI_RESET" \
    "/root/ikev2-client-profiles/${INITIAL_CLIENT}"
printf '  %bInstalled files%b %s/%s-ios.mobileconfig\n' "$UI_BOLD" "$UI_RESET" \
    "/root/ikev2-client-profiles/${INITIAL_CLIENT}" "$INITIAL_CLIENT"
printf '                  %s/%s-mac.mobileconfig\n' \
    "/root/ikev2-client-profiles/${INITIAL_CLIENT}" "$INITIAL_CLIENT"
printf '                  %s/%s-android.sswan\n' \
    "/root/ikev2-client-profiles/${INITIAL_CLIENT}" "$INITIAL_CLIENT"
printf '                  %s/%s-linux.sh\n' \
    "/root/ikev2-client-profiles/${INITIAL_CLIENT}" "$INITIAL_CLIENT"
printf '                  %s/%s-windows.ps1\n\n' \
    "/root/ikev2-client-profiles/${INITIAL_CLIENT}" "$INITIAL_CLIENT"
printf '  %bNext step%b  Transfer the client profiles to your devices.\n' "$UI_BOLD" "$UI_RESET"
printf '  %bManage%b     pq-vpn-client {add|revoke|list|profiles}\n' "$UI_BOLD" "$UI_RESET"
printf '  %bLog%b        %s\n\n' "$UI_BOLD" "$UI_RESET" "$INSTALL_LOG"
printf '  Run this installer again to open the control panel.\n'

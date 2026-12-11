#!/system/bin/sh
# Bettbox-TProxy root daemon controller.
# Installed to /data/adb/bettbox/bettbox-proxy.sh by the app (via su).
# Subcommands: start | stop | restart | status | boot | check | rules
#
# Architecture (ports recognized from the user's config redir-port /
# tproxy-port, passed via proxy.conf; never hardcoded, 0 = not set):
#   both set    : TCP nat REDIRECT -> redir-port, UDP MARK+TPROXY -> tproxy-port
#   redir only  : TCP+DNS proxied, UDP direct
#   tproxy only : TCP+UDP MARK+TPROXY -> tproxy-port
#   neither     : refuse to start, write no rules (avoid black-holing)
#   DNS  -> nat OUTPUT REDIRECT 53        -> mihomo dns listen (1053)
# The mihomo daemon runs as root, detached from the app process, so
# swiping the app away from recents does not stop the proxy.

BASE=${BETTBOX_BASE:-/data/adb/bettbox}
BIN=$BASE/mihomo
CONF=$BASE/config.yaml
PROXY_CONF=$BASE/proxy.conf
PID_FILE=$BASE/run/mihomo.pid
LOG_FILE=$BASE/logs/mihomo.log
AUTOSTART_FLAG=$BASE/autostart
STARTUP_LOG=$BASE/logs/startup.log

# Defaults; overridden by proxy.conf (written by the app from the
# ports recognized in the user's config). 0 = not configured.
REDIR_PORT=0
TPROXY_PORT=0
DNS_PORT=1053
APP_UID=""
BYPASS_UIDS=""
ONLY_UIDS=""
ONLY_MODE=0
MIXED_PORT=7890
CONTROLLER_PORT=9090
ENABLE_IPV6=1
ENABLE_UDP_TPROXY=1
HAS_OWNER=1
ROUTING_MARK=666
TPROXY_MARK=1
ROUTE_TABLE=100
[ -f "$PROXY_CONF" ] && . "$PROXY_CONF"

# Derive takeover mode from the recognized ports.
HAS_REDIR=0;  [ "$REDIR_PORT" -gt 0 ] 2>/dev/null && HAS_REDIR=1
HAS_TPROXY=0; [ "$TPROXY_PORT" -gt 0 ] 2>/dev/null && HAS_TPROXY=1
# ENABLE_UDP_TPROXY=0 is appended by the app when the kernel lacks the
# TPROXY target (probe degrade).
USE_TPROXY=0
[ "$HAS_TPROXY" = "1" ] && [ "$ENABLE_UDP_TPROXY" = "1" ] && USE_TPROXY=1
TCP_TPROXY=0
[ "$HAS_REDIR" = "0" ] && [ "$USE_TPROXY" = "1" ] && TCP_TPROXY=1

PRIVATE_V4="0.0.0.0/8 10.0.0.0/8 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4"
PRIVATE_V6="::1/128 fe80::/10 fc00::/7 ff00::/8"

# Rule diagnostics: when IPT_DIAG=1 (applying rules), every failed
# iptables/ip command is logged with its full argv + stderr to stdout
# (start-failure alert) and startup.log, instead of a bare
# "applying IPv4 rules failed". IPT_TRY=1 marks a first-choice variant
# that has a compatible fallback, so its failure is not logged as an
# error unless the fallback also fails. Cleanup/probe paths keep
# IPT_DIAG=0 because failures there are expected.
IPT_DIAG=0
IPT_TRY=0
LAST_RULE_ERROR=""
rule_failed() {
    LAST_RULE_ERROR="$1 :: $2"
    log "ERROR: rule failed: $LAST_RULE_ERROR"
    event "FAILED: rule failed: $LAST_RULE_ERROR"
}
ipt() {
    out=$(iptables -w 5 "$@" 2>&1); rc=$?
    if [ $rc -ne 0 ] && [ "$IPT_DIAG" = "1" ] && [ "$IPT_TRY" != "1" ]; then
        rule_failed "iptables $*" "$out"
    fi
    return $rc
}
ipt6() {
    out=$(ip6tables -w 5 "$@" 2>&1); rc=$?
    if [ $rc -ne 0 ] && [ "$IPT_DIAG" = "1" ] && [ "$IPT_TRY" != "1" ]; then
        rule_failed "ip6tables $*" "$out"
    fi
    return $rc
}
run_ip() {
    out=$(ip "$@" 2>&1); rc=$?
    if [ $rc -ne 0 ] && [ "$IPT_DIAG" = "1" ] && [ "$IPT_TRY" != "1" ]; then
        rule_failed "ip $*" "$out"
    fi
    return $rc
}

log() { echo "[bettbox-proxy] $*"; }

# Timestamped event log read by the dashboard "startup log" widget.
event() {
    mkdir -p "$BASE/logs" 2>/dev/null
    if [ -f "$STARTUP_LOG" ]; then
        size=$(wc -c < "$STARTUP_LOG" 2>/dev/null || echo 0)
        if [ "$size" -gt 262144 ]; then
            tail -c 65536 "$STARTUP_LOG" > "$STARTUP_LOG.tmp" 2>/dev/null && mv "$STARTUP_LOG.tmp" "$STARTUP_LOG"
        fi
    fi
    echo "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) $*" >> "$STARTUP_LOG" 2>/dev/null
}

daemon_pid() {
    [ -f "$PID_FILE" ] && cat "$PID_FILE" 2>/dev/null
}

daemon_alive() {
    pid=$(daemon_pid)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] && grep -q mihomo "/proc/$pid/cmdline" 2>/dev/null
}

# ---------------------------------------------------------------- rules ---
clear_rules() {
    IPT_DIAG=0
    # IPv4
    while ipt -t nat -C OUTPUT -j BETTBOX_NAT; do ipt -t nat -D OUTPUT -j BETTBOX_NAT; done
    while ipt -t mangle -C OUTPUT -p udp -j BETTBOX_MANGLE; do ipt -t mangle -D OUTPUT -p udp -j BETTBOX_MANGLE; done
    while ipt -t mangle -C OUTPUT -j BETTBOX_MANGLE; do ipt -t mangle -D OUTPUT -j BETTBOX_MANGLE; done
    while ipt -t mangle -C PREROUTING -j BETTBOX_PRE; do ipt -t mangle -D PREROUTING -j BETTBOX_PRE; done
    while ipt -t filter -C INPUT -j BETTBOX_IN; do ipt -t filter -D INPUT -j BETTBOX_IN; done
    ipt -t filter -F BETTBOX_IN; ipt -t filter -X BETTBOX_IN
    ipt -t nat -F BETTBOX_NAT;    ipt -t nat -X BETTBOX_NAT
    ipt -t nat -F BETTBOX_NAT_P;  ipt -t nat -X BETTBOX_NAT_P
    ipt -t mangle -F BETTBOX_MANGLE; ipt -t mangle -X BETTBOX_MANGLE
    ipt -t mangle -F BETTBOX_MANGLE_P; ipt -t mangle -X BETTBOX_MANGLE_P
    ipt -t mangle -F BETTBOX_PRE; ipt -t mangle -X BETTBOX_PRE
    while ip rule del fwmark $TPROXY_MARK/$TPROXY_MARK table $ROUTE_TABLE 2>/dev/null; do :; done
    ip route flush table $ROUTE_TABLE 2>/dev/null
    # IPv6
    while ipt6 -t nat -C OUTPUT -j BETTBOX_NAT6; do ipt6 -t nat -D OUTPUT -j BETTBOX_NAT6; done
    while ipt6 -t mangle -C OUTPUT -p udp -j BETTBOX_MANGLE6; do ipt6 -t mangle -D OUTPUT -p udp -j BETTBOX_MANGLE6; done
    while ipt6 -t mangle -C OUTPUT -j BETTBOX_MANGLE6; do ipt6 -t mangle -D OUTPUT -j BETTBOX_MANGLE6; done
    while ipt6 -t mangle -C PREROUTING -j BETTBOX_PRE6; do ipt6 -t mangle -D PREROUTING -j BETTBOX_PRE6; done
    while ipt6 -t filter -C INPUT -j BETTBOX_IN6; do ipt6 -t filter -D INPUT -j BETTBOX_IN6; done
    while ipt6 -t filter -C OUTPUT -j BETTBOX_OUT6; do ipt6 -t filter -D OUTPUT -j BETTBOX_OUT6; done
    ipt6 -t filter -F BETTBOX_IN6; ipt6 -t filter -X BETTBOX_IN6
    ipt6 -t filter -F BETTBOX_OUT6; ipt6 -t filter -X BETTBOX_OUT6
    ipt6 -t nat -F BETTBOX_NAT6;    ipt6 -t nat -X BETTBOX_NAT6
    ipt6 -t nat -F BETTBOX_NAT6_P;  ipt6 -t nat -X BETTBOX_NAT6_P
    ipt6 -t mangle -F BETTBOX_MANGLE6; ipt6 -t mangle -X BETTBOX_MANGLE6
    ipt6 -t mangle -F BETTBOX_MANGLE6_P; ipt6 -t mangle -X BETTBOX_MANGLE6_P
    ipt6 -t mangle -F BETTBOX_PRE6; ipt6 -t mangle -X BETTBOX_PRE6
    while ip -6 rule del fwmark $TPROXY_MARK/$TPROXY_MARK table $ROUTE_TABLE 2>/dev/null; do :; done
    ip -6 route flush table $ROUTE_TABLE 2>/dev/null
    return 0
}


# --- rule compatibility helpers (ColorOS/Android kernel variants) ---
# Each tries the preferred form, then a compatible fallback, and only
# fails (with the diagnostic above) when every form fails. Optional
# protections degrade to a loud WARN instead of aborting the start.
new_chain() { # cmd table chain
    IPT_TRY=1; $1 -t $2 -N $3; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    # Chain may already exist (stale from a crashed run): flush+reuse.
    IPT_TRY=1; $1 -t $2 -F $3; rc=$?; IPT_TRY=0
    if [ $rc -eq 0 ]; then
        log "WARN: chain $3 already existed, flushed and reused"
        event "WARN: chain $3 already existed, flushed and reused"
        return 0
    fi
    $1 -t $2 -N $3
}
add_mark_return() { # cmd table chain
    IPT_TRY=1; $1 -t $2 -A $3 -m mark --mark $ROUTING_MARK -j RETURN; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    $1 -t $2 -A $3 --mark $ROUTING_MARK -j RETURN
}
add_owner_return() { # cmd table chain uid (non-essential bypass)
    [ "$HAS_OWNER" = "1" ] || return 0
    IPT_TRY=1; $1 -t $2 -A $3 -m owner --uid-owner "$4" -j RETURN; rc=$?; IPT_TRY=0
    if [ $rc -ne 0 ]; then
        HAS_OWNER=0
        log "WARN: xt_owner rule failed on this kernel; per-app bypass disabled"
        event "WARN: xt_owner rule failed; per-app bypass/only lists disabled"
    fi
    return 0
}
add_daemon_uid_return() { # cmd table chain
    # The daemon runs as root. routing-mark exemption only covers
    # sockets mihomo marks; DNS/DoH/provider/health-check sockets that
    # miss the mark would be REDIRECT/TPROXYed back into the core and
    # loop (rules applied but no network). Exempt uid 0 as a backstop,
    # except port 53 so system DNS (netd) is still hijacked to the
    # core DNS. Trade-off: other root processes also bypass.
    [ "$HAS_OWNER" = "1" ] || return 0
    for proto in tcp udp; do
        IPT_TRY=1; $1 -t $2 -A $3 -p $proto ! --dport 53 -m owner --uid-owner 0 -j RETURN; rc=$?; IPT_TRY=0
        if [ $rc -ne 0 ]; then
            log "WARN: uid-0 daemon bypass rule failed ($proto); relying on routing-mark only"
            event "WARN: uid-0 daemon bypass failed ($proto); routing-mark only"
            return 0
        fi
    done
    return 0
}
add_redirect() { # cmd chain proto dport-or-empty to-port
    if [ -n "$4" ]; then match="-p $3 --dport $4"; else match="-p $3"; fi
    IPT_TRY=1; $1 -t nat -A $2 $match -j REDIRECT --to-ports $5; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    $1 -t nat -A $2 $match -j REDIRECT --to-port $5
}
add_reject853() { # cmd chain; private-DNS block, optional
    IPT_TRY=1; $1 -t nat -A $2 -p tcp --dport 853 -j REJECT --reject-with tcp-reset; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    IPT_TRY=1; $1 -t nat -A $2 -p tcp --dport 853 -j DROP; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    log "WARN: cannot block tcp/853 in nat on this kernel; disable Android Private DNS manually"
    event "WARN: tcp/853 block unsupported; disable Android Private DNS manually"
    return 0
}
add_multiport() { # cmd table chain proto ports-csv target
    IPT_TRY=1; $1 -t $2 -A $3 -p $4 -m multiport --dports $5 -j $6; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    log "WARN: multiport unsupported, falling back to per-port rules ($5)"
    old_ifs=$IFS; IFS=,
    for port in $5; do
        IFS=$old_ifs
        $1 -t $2 -A $3 -p $4 --dport $port -j $6 || return 1
        IFS=,
    done
    IFS=$old_ifs
    return 0
}
add_mark_target() { # cmd chain proto
    IPT_TRY=1; $1 -t mangle -A $2 -p $3 -j MARK --set-xmark $TPROXY_MARK/$TPROXY_MARK; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    log "WARN: MARK --set-xmark unsupported, falling back to --set-mark"
    event "WARN: MARK --set-xmark unsupported; using --set-mark"
    $1 -t mangle -A $2 -p $3 -j MARK --set-mark $TPROXY_MARK
}
add_tproxy() { # cmd chain proto port on-ip
    IPT_TRY=1; $1 -t mangle -A $2 -p $3 -m mark --mark $TPROXY_MARK/$TPROXY_MARK \
        -j TPROXY --on-port $4 --on-ip $5 --tproxy-mark $TPROXY_MARK/$TPROXY_MARK; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    log "WARN: TPROXY --tproxy-mark form failed, retrying without it"
    event "WARN: TPROXY --tproxy-mark form failed; retrying without it"
    $1 -t mangle -A $2 -p $3 -m mark --mark $TPROXY_MARK/$TPROXY_MARK \
        -j TPROXY --on-port $4 --on-ip $5
}
ip_rule_add() { # family-args... (tolerates already-existing rule)
    IPT_TRY=1; run_ip "$@" rule add fwmark $TPROXY_MARK/$TPROXY_MARK table $ROUTE_TABLE pref 100; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    if ip "$@" rule show 2>/dev/null | grep -q "fwmark.*lookup $ROUTE_TABLE"; then
        log "WARN: ip rule fwmark $TPROXY_MARK table $ROUTE_TABLE already exists, reusing"
        return 0
    fi
    run_ip "$@" rule add fwmark $TPROXY_MARK/$TPROXY_MARK table $ROUTE_TABLE pref 100
}
ip_route_add_local() { # family-args... dest
    dest=$1; shift
    IPT_TRY=1; run_ip "$@" route add local $dest dev lo table $ROUTE_TABLE; rc=$?; IPT_TRY=0
    [ $rc -eq 0 ] && return 0
    if ip "$@" route show table $ROUTE_TABLE 2>/dev/null | grep -q "local $dest"; then
        log "WARN: local route $dest table $ROUTE_TABLE already exists, reusing"
        return 0
    fi
    run_ip "$@" route add local $dest dev lo table $ROUTE_TABLE
}

# $1 = ipt|ipt6, $2 = chain, $3 = private cidrs
add_bypass_rules() {
    cmd=$1; chain=$2; cidrs=$3
    # daemon's own outbound traffic (mihomo routing-mark)
    add_mark_return $cmd nat $chain || return 1
    add_daemon_uid_return $cmd nat $chain
    if [ -n "$APP_UID" ]; then
        add_owner_return $cmd nat $chain "$APP_UID"
    fi
    for uid in $BYPASS_UIDS; do
        add_owner_return $cmd nat $chain "$uid"
    done
    for cidr in $cidrs; do
        $cmd -t nat -A $chain -d "$cidr" -j RETURN || return 1
    done
    return 0
}

apply_rules_v4() {
    IPT_DIAG=1; LAST_RULE_ERROR=""
    if [ "$USE_TPROXY" = "1" ]; then
        # policy routing for marked traffic -> lo -> PREROUTING TPROXY
        ip_rule_add || return 1
        ip_route_add_local 0.0.0.0/0 || return 1
        # TPROXY needs relaxed rp_filter
        for f in /proc/sys/net/ipv4/conf/all/rp_filter /proc/sys/net/ipv4/conf/default/rp_filter /proc/sys/net/ipv4/conf/lo/rp_filter; do
            [ -w "$f" ] && echo 0 > "$f" 2>/dev/null
        done
    fi

    new_chain ipt nat BETTBOX_NAT || return 1
    new_chain ipt nat BETTBOX_NAT_P || return 1
    add_bypass_rules ipt BETTBOX_NAT "$PRIVATE_V4" || return 1
    add_redirect ipt BETTBOX_NAT_P udp 53 $DNS_PORT || return 1
    add_redirect ipt BETTBOX_NAT_P tcp 53 $DNS_PORT || return 1
    add_reject853 ipt BETTBOX_NAT_P
    if [ "$HAS_REDIR" = "1" ]; then
        add_redirect ipt BETTBOX_NAT_P tcp "" $REDIR_PORT || return 1
    fi
    if [ "$ONLY_MODE" = "1" ]; then
        # Allow-list mode: only listed uids enter the proxy. An empty list
        # (or missing xt_owner) means nothing is proxied, never everything.
        if [ "$HAS_OWNER" = "1" ]; then
            for uid in $ONLY_UIDS; do
                ipt -t nat -A BETTBOX_NAT -m owner --uid-owner "$uid" -j BETTBOX_NAT_P || return 1
            done
        fi
        ipt -t nat -A BETTBOX_NAT -j RETURN || return 1
    else
        ipt -t nat -A BETTBOX_NAT -j BETTBOX_NAT_P || return 1
    fi
    ipt -t nat -I OUTPUT 1 -j BETTBOX_NAT || return 1
    # daemon binds dual-stack (allow-lan) for IPv6 redirect; keep LAN out.
    # Protect only the ports that are actually configured/listening.
    in_tcp="$DNS_PORT,$MIXED_PORT"
    [ "$HAS_REDIR" = "1" ] && in_tcp="$REDIR_PORT,$in_tcp"
    [ "$HAS_TPROXY" = "1" ] && in_tcp="$TPROXY_PORT,$in_tcp"
    in_udp="$DNS_PORT,$MIXED_PORT"
    [ "$HAS_TPROXY" = "1" ] && in_udp="$TPROXY_PORT,$in_udp"
    new_chain ipt filter BETTBOX_IN || return 1
    ipt -t filter -A BETTBOX_IN -i lo -j RETURN || return 1
    add_multiport ipt filter BETTBOX_IN tcp $in_tcp DROP || return 1
    add_multiport ipt filter BETTBOX_IN udp $in_udp DROP || return 1
    ipt -t filter -I INPUT 1 -j BETTBOX_IN || return 1

    [ "$USE_TPROXY" = "1" ] || return 0
    new_chain ipt mangle BETTBOX_MANGLE || return 1
    add_mark_return ipt mangle BETTBOX_MANGLE || return 1
    add_daemon_uid_return ipt mangle BETTBOX_MANGLE
    if [ -n "$APP_UID" ]; then
        add_owner_return ipt mangle BETTBOX_MANGLE "$APP_UID"
    fi
    for uid in $BYPASS_UIDS; do
        add_owner_return ipt mangle BETTBOX_MANGLE "$uid"
    done
    for cidr in $PRIVATE_V4; do
        ipt -t mangle -A BETTBOX_MANGLE -d "$cidr" -j RETURN || return 1
    done
    # DNS already handled by nat REDIRECT; do not mark it.
    # IMS/VoWiFi and mDNS stay direct (calls / LAN discovery).
    add_multiport ipt mangle BETTBOX_MANGLE udp 500,4500,5353 RETURN || return 1
    ipt -t mangle -A BETTBOX_MANGLE -p udp --dport 53 -j RETURN || return 1
    ipt -t mangle -A BETTBOX_MANGLE -p tcp --dport 53 -j RETURN || return 1
    ipt -t mangle -A BETTBOX_MANGLE -p tcp --dport 853 -j RETURN || return 1
    new_chain ipt mangle BETTBOX_MANGLE_P || return 1
    add_mark_target ipt BETTBOX_MANGLE_P udp || return 1
    if [ "$TCP_TPROXY" = "1" ]; then
        # tproxy-only mode: TCP is taken over by TPROXY as well.
        add_mark_target ipt BETTBOX_MANGLE_P tcp || return 1
    fi
    if [ "$ONLY_MODE" = "1" ]; then
        if [ "$HAS_OWNER" = "1" ]; then
            for uid in $ONLY_UIDS; do
                ipt -t mangle -A BETTBOX_MANGLE -m owner --uid-owner "$uid" -j BETTBOX_MANGLE_P || return 1
            done
        fi
        ipt -t mangle -A BETTBOX_MANGLE -j RETURN || return 1
    else
        ipt -t mangle -A BETTBOX_MANGLE -j BETTBOX_MANGLE_P || return 1
    fi
    if [ "$TCP_TPROXY" = "1" ]; then
        ipt -t mangle -I OUTPUT 1 -j BETTBOX_MANGLE || return 1
    else
        ipt -t mangle -I OUTPUT 1 -p udp -j BETTBOX_MANGLE || return 1
    fi

    new_chain ipt mangle BETTBOX_PRE || return 1
    add_tproxy ipt BETTBOX_PRE udp $TPROXY_PORT 127.0.0.1 || return 1
    if [ "$TCP_TPROXY" = "1" ]; then
        add_tproxy ipt BETTBOX_PRE tcp $TPROXY_PORT 127.0.0.1 || return 1
    fi
    ipt -t mangle -I PREROUTING 1 -j BETTBOX_PRE || return 1
    return 0
}

apply_rules_v6() {
    [ "$ENABLE_IPV6" = "1" ] || return 0
    IPT_DIAG=1; LAST_RULE_ERROR=""
    if [ "$USE_TPROXY" = "1" ]; then
        ip_rule_add -6 || return 1
        ip_route_add_local ::/0 -6 || return 1
    fi

    new_chain ipt6 nat BETTBOX_NAT6 || return 1
    new_chain ipt6 nat BETTBOX_NAT6_P || return 1
    add_bypass_rules ipt6 BETTBOX_NAT6 "$PRIVATE_V6" || return 1
    add_redirect ipt6 BETTBOX_NAT6_P udp 53 $DNS_PORT || return 1
    add_redirect ipt6 BETTBOX_NAT6_P tcp 53 $DNS_PORT || return 1
    add_reject853 ipt6 BETTBOX_NAT6_P
    if [ "$HAS_REDIR" = "1" ]; then
        add_redirect ipt6 BETTBOX_NAT6_P tcp "" $REDIR_PORT || return 1
    fi
    if [ "$ONLY_MODE" = "1" ]; then
        if [ "$HAS_OWNER" = "1" ]; then
            for uid in $ONLY_UIDS; do
                ipt6 -t nat -A BETTBOX_NAT6 -m owner --uid-owner "$uid" -j BETTBOX_NAT6_P || return 1
            done
        fi
        ipt6 -t nat -A BETTBOX_NAT6 -j RETURN || return 1
    else
        ipt6 -t nat -A BETTBOX_NAT6 -j BETTBOX_NAT6_P || return 1
    fi
    ipt6 -t nat -I OUTPUT 1 -j BETTBOX_NAT6 || return 1
    in_tcp="$DNS_PORT,$MIXED_PORT"
    [ "$HAS_REDIR" = "1" ] && in_tcp="$REDIR_PORT,$in_tcp"
    [ "$HAS_TPROXY" = "1" ] && in_tcp="$TPROXY_PORT,$in_tcp"
    in_udp="$DNS_PORT,$MIXED_PORT"
    [ "$HAS_TPROXY" = "1" ] && in_udp="$TPROXY_PORT,$in_udp"
    new_chain ipt6 filter BETTBOX_IN6 || return 1
    ipt6 -t filter -A BETTBOX_IN6 -i lo -j RETURN || return 1
    add_multiport ipt6 filter BETTBOX_IN6 tcp $in_tcp DROP || return 1
    add_multiport ipt6 filter BETTBOX_IN6 udp $in_udp DROP || return 1
    ipt6 -t filter -I INPUT 1 -j BETTBOX_IN6 || return 1

    [ "$USE_TPROXY" = "1" ] || return 0
    new_chain ipt6 mangle BETTBOX_MANGLE6 || return 1
    add_mark_return ipt6 mangle BETTBOX_MANGLE6 || return 1
    add_daemon_uid_return ipt6 mangle BETTBOX_MANGLE6
    if [ -n "$APP_UID" ]; then
        add_owner_return ipt6 mangle BETTBOX_MANGLE6 "$APP_UID"
    fi
    for uid in $BYPASS_UIDS; do
        add_owner_return ipt6 mangle BETTBOX_MANGLE6 "$uid"
    done
    for cidr in $PRIVATE_V6; do
        ipt6 -t mangle -A BETTBOX_MANGLE6 -d "$cidr" -j RETURN || return 1
    done
    # IMS/VoWiFi and mDNS stay direct (calls / LAN discovery)
    add_multiport ipt6 mangle BETTBOX_MANGLE6 udp 500,4500,5353 RETURN || return 1
    ipt6 -t mangle -A BETTBOX_MANGLE6 -p udp --dport 53 -j RETURN || return 1
    ipt6 -t mangle -A BETTBOX_MANGLE6 -p tcp --dport 53 -j RETURN || return 1
    ipt6 -t mangle -A BETTBOX_MANGLE6 -p tcp --dport 853 -j RETURN || return 1
    new_chain ipt6 mangle BETTBOX_MANGLE6_P || return 1
    add_mark_target ipt6 BETTBOX_MANGLE6_P udp || return 1
    if [ "$TCP_TPROXY" = "1" ]; then
        add_mark_target ipt6 BETTBOX_MANGLE6_P tcp || return 1
    fi
    if [ "$ONLY_MODE" = "1" ]; then
        if [ "$HAS_OWNER" = "1" ]; then
            for uid in $ONLY_UIDS; do
                ipt6 -t mangle -A BETTBOX_MANGLE6 -m owner --uid-owner "$uid" -j BETTBOX_MANGLE6_P || return 1
            done
        fi
        ipt6 -t mangle -A BETTBOX_MANGLE6 -j RETURN || return 1
    else
        ipt6 -t mangle -A BETTBOX_MANGLE6 -j BETTBOX_MANGLE6_P || return 1
    fi
    if [ "$TCP_TPROXY" = "1" ]; then
        ipt6 -t mangle -I OUTPUT 1 -j BETTBOX_MANGLE6 || return 1
    else
        ipt6 -t mangle -I OUTPUT 1 -p udp -j BETTBOX_MANGLE6 || return 1
    fi

    new_chain ipt6 mangle BETTBOX_PRE6 || return 1
    add_tproxy ipt6 BETTBOX_PRE6 udp $TPROXY_PORT ::1 || return 1
    if [ "$TCP_TPROXY" = "1" ]; then
        add_tproxy ipt6 BETTBOX_PRE6 tcp $TPROXY_PORT ::1 || return 1
    fi
    ipt6 -t mangle -I PREROUTING 1 -j BETTBOX_PRE6 || return 1
    return 0
}


# IPv6 fallback when ip6tables nat/mangle takeover is unavailable
# (ColorOS: nat table does not exist). Letting v6 go direct leaks and,
# when the v6 route is broken, apps preferring v6 hang with "no
# network". Instead fast-fail global v6 in the filter table so apps
# fall back to proxied IPv4. Private/link-local/loopback and the
# daemon/app/bypass uids stay untouched; tcp/853 (Private DNS) is
# covered by the same reject.
apply_ipv6_block() {
    IPT_DIAG=1
    new_chain ipt6 filter BETTBOX_OUT6 || return 1
    add_mark_return ipt6 filter BETTBOX_OUT6 || return 1
    add_daemon_uid_return ipt6 filter BETTBOX_OUT6
    if [ -n "$APP_UID" ]; then add_owner_return ipt6 filter BETTBOX_OUT6 "$APP_UID"; fi
    for uid in $BYPASS_UIDS; do add_owner_return ipt6 filter BETTBOX_OUT6 "$uid"; done
    for cidr in $PRIVATE_V6; do
        ipt6 -t filter -A BETTBOX_OUT6 -d "$cidr" -j RETURN || return 1
    done
    # IMS/VoWiFi stays direct
    add_multiport ipt6 filter BETTBOX_OUT6 udp 500,4500 RETURN || return 1
    IPT_TRY=1; ipt6 -t filter -A BETTBOX_OUT6 -j REJECT --reject-with icmp6-adm-prohibited; rc=$?; IPT_TRY=0
    if [ $rc -ne 0 ]; then
        ipt6 -t filter -A BETTBOX_OUT6 -j REJECT || ipt6 -t filter -A BETTBOX_OUT6 -j DROP || return 1
    fi
    ipt6 -t filter -I OUTPUT 1 -j BETTBOX_OUT6 || return 1
    event "IPv6 takeover unavailable; global IPv6 fast-fail blocked (filter REJECT) so apps fall back to proxied IPv4"
    log "IPv6 blocked via filter REJECT (nat/mangle takeover unavailable); apps fall back to IPv4"
    return 0
}

clear_partial_v6() {
    IPT_DIAG=0
    while ipt6 -t nat -C OUTPUT -j BETTBOX_NAT6; do ipt6 -t nat -D OUTPUT -j BETTBOX_NAT6; done
    while ipt6 -t mangle -C OUTPUT -p udp -j BETTBOX_MANGLE6; do ipt6 -t mangle -D OUTPUT -p udp -j BETTBOX_MANGLE6; done
    while ipt6 -t mangle -C OUTPUT -j BETTBOX_MANGLE6; do ipt6 -t mangle -D OUTPUT -j BETTBOX_MANGLE6; done
    while ipt6 -t mangle -C PREROUTING -j BETTBOX_PRE6; do ipt6 -t mangle -D PREROUTING -j BETTBOX_PRE6; done
    while ipt6 -t filter -C INPUT -j BETTBOX_IN6; do ipt6 -t filter -D INPUT -j BETTBOX_IN6; done
    ipt6 -t filter -F BETTBOX_IN6; ipt6 -t filter -X BETTBOX_IN6
    ipt6 -t nat -F BETTBOX_NAT6; ipt6 -t nat -X BETTBOX_NAT6
    ipt6 -t nat -F BETTBOX_NAT6_P; ipt6 -t nat -X BETTBOX_NAT6_P
    ipt6 -t mangle -F BETTBOX_MANGLE6; ipt6 -t mangle -X BETTBOX_MANGLE6
    ipt6 -t mangle -F BETTBOX_MANGLE6_P; ipt6 -t mangle -X BETTBOX_MANGLE6_P
    ipt6 -t mangle -F BETTBOX_PRE6; ipt6 -t mangle -X BETTBOX_PRE6
    while ip -6 rule del fwmark $TPROXY_MARK/$TPROXY_MARK table $ROUTE_TABLE 2>/dev/null; do :; done
    ip -6 route flush table $ROUTE_TABLE 2>/dev/null
    return 0
}

# Full IPv6 handling: takeover if possible, else block. Never leaves
# partial chains and never silently leaks.
apply_ipv6() {
    [ "$ENABLE_IPV6" = "1" ] || return 0
    if apply_rules_v6; then return 0; fi
    event "WARN: IPv6 takeover rules failed ($LAST_RULE_ERROR); falling back to IPv6 block"
    log "WARN: IPv6 takeover failed; falling back to IPv6 block"
    clear_partial_v6
    if apply_ipv6_block; then return 0; fi
    event "WARN: IPv6 block also failed; IPv6 may leak direct"
    log "WARN: IPv6 block failed; IPv6 may leak direct"
    return 1
}

rules_present() {
    IPT_DIAG=0
    ipt -t nat -C OUTPUT -j BETTBOX_NAT || return 1
    [ "$USE_TPROXY" = "1" ] || return 0
    ipt -t mangle -C PREROUTING -j BETTBOX_PRE
}

# -------------------------------------------------------------- daemon ---

# ------------------------------------------------------- listen ports --
# Internal listener ports (external-controller / mixed / DNS) must never
# kill the start just because another app (e.g. official Bettbox's
# embedded core on 9090) holds them. The preferred controller port is
# the one in the user's config (external-controller: ...:9091); when a
# preferred port is occupied by another process we pick the next free
# port upward, rewrite the daemon config, record the actual ports in
# run/*.port for the app, and say so in the startup log / start output.
# User-specified redir/tproxy ports are NOT moved: rules and the config
# must agree, so an occupied redir/tproxy port stays a clear error.
port_in_use() {
    hex=$(printf '%04X' "$1" 2>/dev/null) || return 1
    grep -qiE ":$hex [0-9A-F]+:[0-9A-F]+ 0A" /proc/net/tcp /proc/net/tcp6 2>/dev/null && return 0
    grep -qi ":$hex " /proc/net/udp /proc/net/udp6 2>/dev/null && return 0
    return 1
}

# pick_free_port <preferred> <reserved-space-list>; echoes chosen port.
pick_free_port() {
    cand=$1; reserved=" $2 "; tries=0
    [ "$cand" -gt 0 ] 2>/dev/null || cand=9090
    while [ $tries -lt 2000 ]; do
        case "$reserved" in *" $cand "*) ;; *)
            port_in_use "$cand" || { echo "$cand"; return 0; } ;;
        esac
        cand=$((cand + 1)); [ "$cand" -gt 65535 ] && cand=20000
        tries=$((tries + 1))
    done
    echo "$1"
}

conf_controller_port() {
    sed -n "s/^external-controller:[[:space:]]*['\"]*[^:'\" ]*:\([0-9][0-9]*\).*/\1/p" "$CONF" 2>/dev/null | head -n 1
}

conf_top_port() {
    sed -n "s/^$1:[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$CONF" 2>/dev/null | head -n 1
}

# Rewrite a top-level "key: value" line in the daemon config.
conf_set_top() {
    if grep -q "^$1:" "$CONF" 2>/dev/null; then
        sed "s|^$1:.*|$1: $2|" "$CONF" > "$CONF.tmp" && cat "$CONF.tmp" > "$CONF" && rm -f "$CONF.tmp"
    else
        printf '%s: %s\n' "$1" "$2" >> "$CONF"
    fi
}

resolve_listen_ports() {
    mkdir -p "$BASE/run"
    pref_controller=$(conf_controller_port)
    [ -n "$pref_controller" ] || pref_controller=$CONTROLLER_PORT
    [ "$pref_controller" -gt 0 ] 2>/dev/null || pref_controller=9090
    pref_mixed=$(conf_top_port mixed-port)
    [ -n "$pref_mixed" ] || pref_mixed=$MIXED_PORT
    [ "$pref_mixed" -gt 0 ] 2>/dev/null || pref_mixed=7890
    reserved="$REDIR_PORT $TPROXY_PORT"
    ACTUAL_CONTROLLER_PORT=$(pick_free_port "$pref_controller" "$reserved $pref_mixed $DNS_PORT")
    ACTUAL_MIXED_PORT=$(pick_free_port "$pref_mixed" "$reserved $ACTUAL_CONTROLLER_PORT $DNS_PORT")
    actual_dns=$(pick_free_port "$DNS_PORT" "$reserved $ACTUAL_CONTROLLER_PORT $ACTUAL_MIXED_PORT")
    if [ "$ACTUAL_CONTROLLER_PORT" != "$pref_controller" ]; then
        event "WARN: external-controller port $pref_controller already in use by another process; daemon controller moved to 127.0.0.1:$ACTUAL_CONTROLLER_PORT"
        log "WARN: port $pref_controller (external-controller) already in use; using $ACTUAL_CONTROLLER_PORT instead"
    fi
    if [ "$ACTUAL_MIXED_PORT" != "$pref_mixed" ]; then
        event "WARN: mixed-port $pref_mixed already in use by another process; daemon mixed-port moved to $ACTUAL_MIXED_PORT"
        log "WARN: port $pref_mixed (mixed-port) already in use; using $ACTUAL_MIXED_PORT instead"
    fi
    if [ "$actual_dns" != "$DNS_PORT" ]; then
        event "WARN: DNS port $DNS_PORT already in use by another process; daemon DNS moved to $actual_dns"
        log "WARN: port $DNS_PORT (DNS) already in use; using $actual_dns instead"
        DNS_PORT=$actual_dns
        sed "s|^\([[:space:]]*listen:\).*|\1 0.0.0.0:$DNS_PORT|" "$CONF" > "$CONF.tmp" && cat "$CONF.tmp" > "$CONF" && rm -f "$CONF.tmp"
    fi
    conf_set_top external-controller "127.0.0.1:$ACTUAL_CONTROLLER_PORT"
    conf_set_top mixed-port "$ACTUAL_MIXED_PORT"
    CONTROLLER_PORT=$ACTUAL_CONTROLLER_PORT
    MIXED_PORT=$ACTUAL_MIXED_PORT
    echo "$ACTUAL_CONTROLLER_PORT" > "$BASE/run/controller.port"
    echo "$ACTUAL_MIXED_PORT" > "$BASE/run/mixed.port"
    echo "$DNS_PORT" > "$BASE/run/dns.port"
    log "controller 127.0.0.1:$ACTUAL_CONTROLLER_PORT mixed-port $ACTUAL_MIXED_PORT dns $DNS_PORT"
}

actual_ports_line() {
    c=$(cat "$BASE/run/controller.port" 2>/dev/null)
    m=$(cat "$BASE/run/mixed.port" 2>/dev/null)
    [ -n "$c" ] && echo "CONTROLLER_PORT=$c"
    [ -n "$m" ] && echo "ACTUAL_MIXED_PORT=$m"
}

start_daemon() {
    mkdir -p "$BASE/run" "$BASE/logs"
    if daemon_alive; then
        log "daemon already running pid=$(daemon_pid)"
        return 0
    fi
    [ -x "$BIN" ] || { log "ERROR: $BIN missing or not executable"; return 1; }
    [ -f "$CONF" ] || { log "ERROR: $CONF missing"; return 1; }
    resolve_listen_ports
    if ! "$BIN" -t -d "$BASE" -f "$CONF" > "$BASE/run/config-test.log" 2>&1; then
        # Surface the concrete yaml error in the start alert/startup
        # log so users can report it without digging for the file.
        detail=$(sed -n 's/.*msg="\([^"]*\)".*/\1/p' "$BASE/run/config-test.log" | head -n 1)
        [ -n "$detail" ] || detail=$(tail -n 1 "$BASE/run/config-test.log")
        log "ERROR: config test failed: $detail (see $BASE/run/config-test.log)"
        return 1
    fi
    # Port precheck: user-specified redir/tproxy ports are never moved,
    # so refuse clearly if another process holds them. Internal ports
    # (controller/mixed/DNS) were already moved to free ones above.
    check_ports=""
    [ "$HAS_REDIR" = "1" ] && check_ports="$REDIR_PORT $check_ports"
    [ "$HAS_TPROXY" = "1" ] && check_ports="$TPROXY_PORT $check_ports"
    for port in $check_ports; do
        hex=$(printf '%04X' $port)
        if grep -qiE ":$hex [0-9A-F]+:[0-9A-F]+ 0A" /proc/net/tcp /proc/net/tcp6 2>/dev/null \
            || grep -qi ":$hex " /proc/net/udp /proc/net/udp6 2>/dev/null; then
            log "ERROR: port $port already in use by another process"
            return 1
        fi
    done
    rotate_log
    # Detach fully from the app process group so recents-swipe / app kill
    # cannot take the daemon down with it.
    if command -v setsid >/dev/null 2>&1; then
        setsid "$BIN" -d "$BASE" -f "$CONF" >> "$LOG_FILE" 2>&1 < /dev/null &
    else
        nohup "$BIN" -d "$BASE" -f "$CONF" >> "$LOG_FILE" 2>&1 < /dev/null &
    fi
    echo $! > "$PID_FILE"
    i=0
    while [ $i -lt 50 ]; do
        daemon_alive || { log "ERROR: daemon exited early, see $LOG_FILE"; return 1; }
        # Configured listener up? /proc/net/tcp{,6} state 0A = LISTEN.
        # Redir listens on TCP; tproxy-only mode listens on tproxy-port.
        listen_port=$REDIR_PORT
        [ "$HAS_REDIR" = "1" ] || listen_port=$TPROXY_PORT
        if grep -qi ":$(printf '%04X' $listen_port) " /proc/net/tcp /proc/net/tcp6 2>/dev/null \
            && grep -qi ":$(printf '%04X' $DNS_PORT) " /proc/net/udp /proc/net/udp6 2>/dev/null \
            && grep -qi ":$(printf '%04X' $ACTUAL_CONTROLLER_PORT) " /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            log "daemon started pid=$(daemon_pid) controller=127.0.0.1:$ACTUAL_CONTROLLER_PORT"
            return 0
        fi
        i=$((i + 1)); sleep 0.2 2>/dev/null || sleep 1
    done
    log "ERROR: daemon did not open configured port $listen_port / DNS $DNS_PORT / controller $ACTUAL_CONTROLLER_PORT in time; see $LOG_FILE"
    stop_daemon
    return 1
}

stop_daemon() {
    pid=$(daemon_pid)
    if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
        kill "$pid" 2>/dev/null
        i=0
        while [ -d "/proc/$pid" ] && [ $i -lt 25 ]; do i=$((i + 1)); sleep 0.2 2>/dev/null || sleep 1; done
        [ -d "/proc/$pid" ] && kill -9 "$pid" 2>/dev/null
    fi
    # sweep any stray daemon from this base dir
    for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
        if grep -q "$BIN" "/proc/$p/cmdline" 2>/dev/null; then kill "$p" 2>/dev/null; fi
    done
    rm -f "$PID_FILE"
    return 0
}

# ---------------------------------------------------------------- cmds ---
start_watchdog() {
    mkdir -p "$BASE/run"
    touch "$BASE/run/desired"
    wpid=$(cat "$BASE/run/watchdog.pid" 2>/dev/null)
    if [ -n "$wpid" ] && [ -d "/proc/$wpid" ]; then return 0; fi
    if command -v setsid >/dev/null 2>&1; then
        setsid "$0" watchdog >> "$BASE/run/watchdog.log" 2>&1 < /dev/null &
    else
        nohup "$0" watchdog >> "$BASE/run/watchdog.log" 2>&1 < /dev/null &
    fi
    echo $! > "$BASE/run/watchdog.pid"
}

rotate_log() {
    for f in "$LOG_FILE" "$BASE/run/watchdog.log" "$BASE/run/boot.log"; do
        if [ -f "$f" ]; then
            size=$(wc -c < "$f" 2>/dev/null || echo 0)
            if [ "$size" -gt 5242880 ]; then
                tail -c 1048576 "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
            fi
        fi
    done
}

# Signature of the current network attachment: default routes plus
# global addresses. Compared by the watchdog so Wi-Fi/mobile switches
# rewrite the iptables rules without a manual restart.
net_signature() {
    {
        ip route show default 2>/dev/null
        ip -6 route show default 2>/dev/null
        ip -o addr show scope global 2>/dev/null | awk '{print $2, $4}'
    } | sort | cksum 2>/dev/null | awk '{print $1"-"$2}'
}

cmd_watchdog() {
    # Crash recovery: while the user wants the proxy on, keep daemon+rules up.
    # Also network-change aware: when the default route / local IPs
    # change (Wi-Fi <-> mobile, reconnect), rewrite the rules in place.
    last_net_sig=$(net_signature)
    while [ -f "$BASE/run/desired" ]; do
        rotate_log
        sleep 10
        [ -f "$BASE/run/desired" ] || break
        if [ "$HAS_REDIR" = "0" ] && [ "$HAS_TPROXY" = "0" ]; then
            event "FAILED: watchdog: no redir-port/tproxy-port in config, clearing rules and stopping watchdog"
            log "ERROR: no redir-port/tproxy-port in config; no rules written"
            clear_rules
            rm -f "$BASE/run/desired"
            return 1
        fi
        if [ ! -x "$BIN" ]; then
            event "FAILED: watchdog: core $BIN missing, clearing rules and stopping watchdog"
            log "ERROR: core $BIN missing, clearing rules"
            clear_rules
            rm -f "$BASE/run/desired"
            return 1
        fi
        net_sig=$(net_signature)
        if [ -n "$net_sig" ] && [ "$net_sig" != "$last_net_sig" ]; then
            last_net_sig=$net_sig
            if daemon_alive; then
                event "watchdog: network changed (default route/local IP), rewriting iptables rules"
                log "watchdog: network changed, rewriting rules"
                clear_rules
                if apply_rules_v4; then
                    apply_ipv6 || log "watchdog: IPv6 handling failed after network change"
                    event "watchdog: rules rewritten after network change"
                else
                    event "FAILED: watchdog: rules rewrite after network change failed, will retry"
                    log "watchdog: rules rewrite failed, retry in 10s"
                    clear_rules
                fi
                continue
            fi
        fi
        if ! daemon_alive || ! rules_present; then
            event "watchdog: daemon/rules down, restarting"
            log "watchdog: daemon/rules down, restarting"
            clear_rules
            if start_daemon && apply_rules_v4; then
                apply_ipv6 || log "watchdog: IPv6 handling failed"
            else
                log "watchdog: restart failed, retry in 10s"
                clear_rules
            fi
        fi
    done
}

# Post-apply connectivity self-check. Rules that black-hole traffic
# must not stay up: verify DNS listen socket, controller listen
# socket, and (best-effort, when wget exists) an end-to-end HTTP 204
# through the transparent path / mixed-port. Returns nonzero with
# SELF_CHECK_FAIL set to the failing item.
SELF_CHECK_FAIL=""
self_check() {
    SELF_CHECK_FAIL=""
    if ! grep -qi ":$(printf '%04X' $DNS_PORT) " /proc/net/udp /proc/net/udp6 2>/dev/null; then
        SELF_CHECK_FAIL="DNS listen udp/$DNS_PORT not up"
        return 1
    fi
    if ! grep -qi ":$(printf '%04X' $CONTROLLER_PORT) " /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
        SELF_CHECK_FAIL="controller 127.0.0.1:$CONTROLLER_PORT not listening"
        return 1
    fi
    if command -v wget >/dev/null 2>&1; then
        ok=0; attempt=1
        while [ $attempt -le 2 ]; do
            if command -v timeout >/dev/null 2>&1; then
                http_proxy="http://127.0.0.1:$MIXED_PORT" timeout 8 wget -q -O /dev/null http://connectivitycheck.gstatic.com/generate_204 2>/dev/null && ok=1
            else
                http_proxy="http://127.0.0.1:$MIXED_PORT" wget -q -O /dev/null http://connectivitycheck.gstatic.com/generate_204 2>/dev/null && ok=1
            fi
            [ "$ok" = "1" ] && break
            attempt=$((attempt + 1)); sleep 2
        done
        if [ "$ok" != "1" ]; then
            SELF_CHECK_FAIL="outbound connectivity via core failed (generate_204 through mixed-port $MIXED_PORT)"
            return 1
        fi
        event "self-check ok: DNS udp/$DNS_PORT, controller $CONTROLLER_PORT, outbound generate_204"
    else
        event "self-check ok: DNS udp/$DNS_PORT, controller $CONTROLLER_PORT (wget missing, outbound check skipped)"
    fi
    return 0
}

cmd_start() {
    event "start requested (kernel $(cat $BASE/mihomo-version.txt 2>/dev/null))"
    if daemon_alive && rules_present; then
        event "already running pid=$(daemon_pid)"
        start_watchdog
        log "already running pid=$(daemon_pid)"
        actual_ports_line
        echo "RUNNING $(daemon_pid)"
        return 0
    fi
    if [ ! -x "$BIN" ]; then
        # No core (APK does not bundle one): never write rules pointing at
        # a missing daemon, that would black-hole traffic.
        event "FAILED: core $BIN missing or not executable; download it in the app or import a local arm64 binary. No iptables rules written."
        log "ERROR: $BIN missing or not executable; no rules written"
        return 1
    fi
    if [ "$HAS_REDIR" = "0" ] && [ "$HAS_TPROXY" = "0" ]; then
        # No ports in the user's config: never invent ports and never
        # write rules that would black-hole traffic.
        event "FAILED: no redir-port/tproxy-port in config (or both 0); add them to the config top level. No iptables rules written."
        log "ERROR: no redir-port/tproxy-port in config; no rules written"
        return 1
    fi
    if [ "$HAS_REDIR" = "0" ] && [ "$USE_TPROXY" = "0" ]; then
        event "FAILED: tproxy-only mode (tproxy-port=$TPROXY_PORT) but kernel TPROXY target unavailable; add redir-port to the config. No iptables rules written."
        log "ERROR: tproxy-only mode but TPROXY unavailable; no rules written"
        return 1
    fi
    if [ "$HAS_TPROXY" = "0" ]; then
        event "WARN: only redir-port=$REDIR_PORT configured: TCP+DNS proxied, UDP goes direct"
        log "WARN: redir-only mode: UDP direct"
    elif [ "$HAS_REDIR" = "0" ]; then
        event "WARN: only tproxy-port=$TPROXY_PORT configured: TCP+UDP via TPROXY"
        log "WARN: tproxy-only mode: TCP+UDP via TPROXY"
    elif [ "$USE_TPROXY" = "0" ]; then
        event "WARN: kernel TPROXY unavailable: TCP via redir-port=$REDIR_PORT, UDP goes direct"
        log "WARN: TPROXY unavailable: UDP direct"
    fi
    clear_rules
    echo "STAGE:startingDaemon"
    start_daemon || { event "FAILED: daemon start failed (see logs/mihomo.log)"; clear_rules; return 1; }
    echo "STAGE:applyingRules"
    if ! apply_rules_v4; then
        event "FAILED: applying IPv4 rules failed, rolled back: $LAST_RULE_ERROR"
        log "ERROR: applying IPv4 rules failed, rolling back: $LAST_RULE_ERROR"
        clear_rules; stop_daemon
        return 1
    fi
    apply_ipv6 || log "WARN: IPv6 handling failed; IPv6 may leak direct"
    echo "STAGE:selfCheck"
    if ! self_check; then
        event "FAILED: self-check failed ($SELF_CHECK_FAIL); rolling back rules and stopping daemon so network is restored"
        log "ERROR: self-check failed: $SELF_CHECK_FAIL; rolling back to restore network"
        clear_rules; stop_daemon
        return 1
    fi
    start_watchdog
    if [ "$HAS_REDIR" = "1" ] && [ "$USE_TPROXY" = "1" ]; then
        mode_desc="TCP->$REDIR_PORT REDIRECT UDP->$TPROXY_PORT TPROXY"
    elif [ "$HAS_REDIR" = "1" ]; then
        mode_desc="TCP->$REDIR_PORT REDIRECT UDP direct"
    else
        mode_desc="TCP+UDP->$TPROXY_PORT TPROXY"
    fi
    event "rules applied: $mode_desc DNS->$DNS_PORT controller->127.0.0.1:$CONTROLLER_PORT pid=$(daemon_pid)"
    log "transparent proxy up: $mode_desc dns->$DNS_PORT controller->127.0.0.1:$CONTROLLER_PORT"
    actual_ports_line
    echo "RUNNING $(daemon_pid)"
    return 0
}

cmd_stop() {
    event "stop requested"
    rm -f "$BASE/run/desired"
    wpid=$(cat "$BASE/run/watchdog.pid" 2>/dev/null)
    [ -n "$wpid" ] && kill "$wpid" 2>/dev/null
    rm -f "$BASE/run/watchdog.pid"
    clear_rules
    stop_daemon
    event "stopped, rules cleared"
    log "stopped, rules cleared"
    echo "STOPPED"
    return 0
}

cmd_status() {
    actual_ports_line
    if daemon_alive && rules_present; then
        echo "RUNNING $(daemon_pid)"
    elif daemon_alive; then
        echo "DAEMON_ONLY $(daemon_pid)"
    else
        echo "STOPPED"
    fi
    return 0
}

cmd_boot() {
    # Called from /data/adb/service.d/bettbox.sh (late_start service).
    event "boot autostart triggered (service.d)"
    [ -f "$AUTOSTART_FLAG" ] || { event "autostart flag off, skip"; log "autostart flag off, skip"; return 0; }
    if [ "$HAS_REDIR" = "0" ] && [ "$HAS_TPROXY" = "0" ]; then
        event "FAILED: boot autostart: no redir-port/tproxy-port in config (or both 0); add them to the config top level. No iptables rules written."
        log "ERROR: boot autostart: no redir-port/tproxy-port in config; no rules written"
        return 1
    fi
    if [ ! -x "$BIN" ]; then
        event "FAILED: boot autostart: core $BIN missing or not executable; open the app to download/import it. No iptables rules written."
        log "ERROR: boot autostart: $BIN missing; no rules written"
        return 1
    fi
    # wait for boot completed (max ~120s)
    i=0
    while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ $i -lt 60 ]; do
        i=$((i + 1)); sleep 2
    done
    # wait for a default route / network (max ~60s), best-effort
    i=0
    while [ $i -lt 30 ]; do
        ip route show default 2>/dev/null | grep -q . && break
        ip -6 route show default 2>/dev/null | grep -q . && break
        i=$((i + 1)); sleep 2
    done
    sleep 2
    cmd_start
}

cmd_check() {
    IPT_DIAG=0
    echo "uid=$(id -u)"
    echo "redir-port=$REDIR_PORT tproxy-port=$TPROXY_PORT dns-port=$DNS_PORT"
    echo "iptables=$(command -v iptables || echo missing)"
    echo "ip6tables=$(command -v ip6tables || echo missing)"
    ipt -t mangle -N BETTBOX_PROBE && echo "mangle=ok" || echo "mangle=fail"
    # TPROXY target is only valid on PREROUTING, probe there with a
    # mark that never matches real traffic, then remove it again.
    if ipt -t mangle -I PREROUTING 1 -p udp -m mark --mark 0x7fffffff/0x7fffffff \
        -j TPROXY --on-port 1 --on-ip 127.0.0.1 --tproxy-mark 1/1; then
        echo "tproxy=ok"
        ipt -t mangle -D PREROUTING -p udp -m mark --mark 0x7fffffff/0x7fffffff \
            -j TPROXY --on-port 1 --on-ip 127.0.0.1 --tproxy-mark 1/1
    else
        echo "tproxy=fail"
    fi
    if [ -n "$APP_UID" ] && ipt -t mangle -A BETTBOX_PROBE -m owner --uid-owner "$APP_UID" -j RETURN; then
        echo "xt_owner=ok"
    else
        echo "xt_owner=unknown-or-fail"
    fi
    # Feature probes for the exact matches/targets the rules use, so a
    # ColorOS kernel gap is visible before start. Rules fall back where
    # possible (per-port, --set-mark, DROP) and log the concrete
    # failing command when they cannot. comment/addrtype/conntrack/
    # socket/iprange are not used by our rules.
    ipt -t mangle -A BETTBOX_PROBE -p udp -m multiport --dports 500,4500 -j RETURN \
        && echo "multiport=ok" || echo "multiport=fail(per-port fallback)"
    ipt -t mangle -A BETTBOX_PROBE -p udp -j MARK --set-xmark 1/1 \
        && echo "mark_set_xmark=ok" || echo "mark_set_xmark=fail(--set-mark fallback)"
    ipt -t mangle -F BETTBOX_PROBE; ipt -t mangle -X BETTBOX_PROBE
    if ipt -t nat -N BETTBOX_PROBE_NAT; then
        ipt -t nat -A BETTBOX_PROBE_NAT -p tcp --dport 853 -j REJECT --reject-with tcp-reset \
            && echo "nat_reject=ok" || echo "nat_reject=fail(DROP/skip fallback)"
        ipt -t nat -F BETTBOX_PROBE_NAT; ipt -t nat -X BETTBOX_PROBE_NAT
    else
        echo "nat_reject=unknown"
    fi
    if ipt6 -t nat -N BETTBOX_PROBE6; then echo "ip6_nat=ok"; ipt6 -t nat -X BETTBOX_PROBE6; else echo "ip6_nat=fail"; fi
    [ -x "$BIN" ] && "$BIN" -v 2>/dev/null | head -1
    return 0
}

cmd_rules() {
    # Reapply iptables from current proxy.conf without touching the
    # daemon (config hot-reload path: access lists / IPv6 / mixed port).
    daemon_alive || { echo "RULES_SKIP daemon not running"; return 0; }
    if [ "$HAS_REDIR" = "0" ] && [ "$HAS_TPROXY" = "0" ]; then
        event "FAILED: rules reapply: no redir-port/tproxy-port in config; keeping existing rules"
        echo "RULES_FAIL no redir-port/tproxy-port in config"
        return 1
    fi
    clear_rules
    if ! apply_rules_v4; then
        event "FAILED: rules reapply v4 failed: $LAST_RULE_ERROR"
        clear_rules
        return 1
    fi
    apply_ipv6 || log "rules reapply: IPv6 handling failed"
    event "rules reapplied"
    echo "RULES_OK"
    return 0
}

case "$1" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_stop; cmd_start ;;
    status)  cmd_status ;;
    boot)    cmd_boot ;;
    check)   cmd_check ;;
    watchdog) cmd_watchdog ;;
    rules) cmd_rules ;;
    *) echo "usage: $0 {start|stop|restart|status|boot|check|rules}" >&2; exit 2 ;;
esac

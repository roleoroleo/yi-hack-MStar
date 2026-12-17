#!/bin/sh
#
# yi-tls-bridge supervisor.
#
# The stock cloudAPI (CyaSSL 3.3.0) cannot validate the certificate chain Yi
# uses since 2026-11-23. yi-tls-bridge sits in between and keeps verification
# on both legs:
#   cloudAPI --TLS (cert from a per-camera CA)--> 127.0.0.1:443 (bridge)
#   bridge   --TLS (full chain + hostname check)--> real Yi API host
#
# The bridge also answers DNS on 127.0.0.1:53: the API host resolves to
# 127.0.0.1, names in the blocklist get NXDOMAIN, the rest is forwarded to
# the DHCP nameservers (saved in /tmp/resolv.conf.upstream).
#
# Usage:
#   yi-tls-bridge.sh start           from system.sh (no-op unless enabled)
#   yi-tls-bridge.sh hint <args...>  from the cloudAPI wrapper: learns the API
#                                    host from -url and starts the supervisor
#
# Generated keys live in $KEYDIR. The CA key never touches the flash: the
# bridge creates it in memory, signs one server certificate and wipes it.

CONF_FILE="/home/yi-hack/etc/system.conf"
BIN=/home/yi-hack/bin/yi-tls-bridge
SHARE=/home/yi-hack/share/yi-tls-bridge
KEYDIR=/home/yi-hack/etc/yi-tls-bridge
SD_OVERRIDE=/tmp/sd/yi-hack/yi-api-roots.pem
CA_BUNDLES="/home/app/ca/gd_bundle-g2-g1.crt /home/app/ca/ca.crt"

LOG=/tmp/yi-tls-bridge.log
LOCK=/tmp/yi-tls-bridge.lock
FAILED=/tmp/yi-tls-bridge.failed
HINT=/tmp/yi-tls-bridge.host
RESOLV=/tmp/resolv.conf
UPRESOLV=/tmp/resolv.conf.upstream

get_config()
{
    grep -w "^$1" $CONF_FILE | cut -d "=" -f2
}

log()
{
    echo "{\"ts\":$(date +%s),\"level\":\"$1\",\"event\":\"$2\",\"detail\":\"supervisor\"}" >> $LOG
}

enabled()
{
    [ "$(get_config TLS_BRIDGE)" = "yes" ] && [ "$(get_config DISABLE_CLOUD)" != "yes" ] \
        && [ "$(get_config PROXYCHAINSNG)" != "yes" ] && [ -x $BIN ]
}

valid_host()
{
    echo "$1" | grep -Eq '^api(\.[a-z0-9-]+)?\.xiaoyi\.com(\.tw)?$'
}

# Undo the CA bundle change, e.g. after TLS_BRIDGE was switched off.
remove_ca()
{
    for F in $CA_BUNDLES; do
        [ -f "$F.orig" ] && cp "$F.orig" "$F" && rm -f "$F.orig"
    done
}

# Append the camera's own CA to the bundles cloudAPI reads (idempotent).
install_ca()
{
    MARKER="$(sed -n 2p $KEYDIR/local-ca.crt)"
    for F in $CA_BUNDLES; do
        [ -f "$F" ] || continue
        grep -qF "$MARKER" "$F" && continue
        [ -f "$F.orig" ] || cp "$F" "$F.orig"
        cp "$F.orig" "$F.new"
        printf '\n' >> "$F.new"
        cat $KEYDIR/local-ca.crt >> "$F.new"
        mv "$F.new" "$F"
    done
    sync
}

ensure_keys()
{
    if [ -s $KEYDIR/server.key ] && [ -s $KEYDIR/server.crt ] && [ -s $KEYDIR/local-ca.crt ] \
        && [ "$(cat $KEYDIR/host 2>/dev/null)" = "$1" ]; then
        return 0
    fi
    log info generating_keys
    rm -rf $KEYDIR
    mkdir -p $KEYDIR && chmod 700 $KEYDIR || return 1
    $BIN -G $KEYDIR -u "$1" >> $LOG 2>&1 || { rm -rf $KEYDIR; return 1; }
    echo "$1" > $KEYDIR/host
    sync
}

snapshot_upstream()
{
    grep '^nameserver' $RESOLV 2>/dev/null | grep -v '127\.0\.0\.1' > $UPRESOLV.new
    if [ -s $UPRESOLV.new ]; then mv $UPRESOLV.new $UPRESOLV; else rm -f $UPRESOLV.new; fi
}

point_dns_to_bridge()
{
    [ "$(cat $RESOLV 2>/dev/null)" = "nameserver 127.0.0.1" ] && return 0
    snapshot_upstream
    [ -s $UPRESOLV ] || return 1
    echo "nameserver 127.0.0.1" > $RESOLV.new && mv $RESOLV.new $RESOLV
}

restore_dns()
{
    [ -s $UPRESOLV ] && cp $UPRESOLV $RESOLV.new && mv $RESOLV.new $RESOLV
}

block_ips()
{
    grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' $SHARE/blocked-ips | while read -r ip; do
        route -n 2>/dev/null | grep -q "^$ip " && continue
        route add -host "$ip" reject 2>/dev/null || log warn "route_block_failed_$ip"
    done
}

trim_log()
{
    # BusyBox here has no wc: take the size from ls.
    set -- $(ls -ln $LOG 2>/dev/null)
    if [ -n "$5" ] && [ "$5" -gt 32768 ]; then
        tail -c 16384 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
    fi
}

current_host()
{
    H="$(cat $HINT 2>/dev/null)"
    [ -n "$H" ] || H="$(cat $KEYDIR/host 2>/dev/null)"
    valid_host "$H" && echo "$H"
}

supervise()
{
    fails=0
    block_ips
    while true; do
        trim_log
        HOST="$(current_host)"
        if [ -z "$HOST" ]; then
            sleep 5 # waiting for the first cloudAPI call to tell us the region
            continue
        fi
        if ! ensure_keys "$HOST"; then
            log error genkeys_failed
            sleep 60
            continue
        fi
        install_ca
        snapshot_upstream
        if [ ! -s $UPRESOLV ]; then
            log warn no_upstream_dns
            sleep 10
            continue
        fi
        ROOTS=$SHARE/yi-api-roots.pem
        [ -s $SD_OVERRIDE ] && ROOTS=$SD_OVERRIDE
        started=$(date +%s)
        $BIN -c $KEYDIR/server.crt -k $KEYDIR/server.key -a $ROOTS -u "$HOST" \
            -r $UPRESOLV -d -b $SHARE/blocklist >> $LOG 2>&1 &
        bpid=$!
        sleep 2
        while kill -0 $bpid 2>/dev/null; do
            point_dns_to_bridge
            if [ "$(current_host)" != "$HOST" ]; then
                log info api_host_changed
                kill $bpid
                break
            fi
            sleep 3
        done
        restore_dns
        if [ $(( $(date +%s) - started )) -lt 30 ]; then fails=$((fails + 1)); else fails=0; fi
        if [ $fails -ge 3 ]; then
            # Never leave the camera without DNS; retry after the next reboot.
            log fatal giving_up_dns_restored
            touch $FAILED
            rmdir $LOCK
            exit 1
        fi
        sleep 5
    done
}

start()
{
    if ! enabled; then
        remove_ca
        return 0
    fi
    [ -f $FAILED ] && return 0
    mkdir $LOCK 2>/dev/null || return 0
    # exec-redirects in a subshell: a redirect on the function call itself makes
    # ash keep a copy of the caller's stdout in a high fd, which the background
    # job would inherit, and cloudAPI's caller would wait for EOF forever.
    ( exec </dev/null >/dev/null 2>&1; supervise ) &
}

case "$1" in
    start)
        start
        ;;
    hint)
        shift
        while [ $# -gt 1 ]; do
            if [ "$1" = "-url" ]; then
                H="${2#https://}"
                H="${H%%/*}"
                H="${H%%:*}"
                if valid_host "$H" && [ "$(cat $HINT 2>/dev/null)" != "$H" ]; then
                    echo "$H" > $HINT
                fi
                break
            fi
            shift
        done
        start
        ;;
    *)
        echo "usage: $0 start | hint <cloudAPI arguments>" >&2
        exit 2
        ;;
esac

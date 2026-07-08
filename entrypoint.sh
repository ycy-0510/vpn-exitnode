#!/bin/sh
set -eu

# SPLIT_TUNNEL=1 (default): keep the container's default route on the clean host
# network (eth0) so Tailscale's own control / DERP / peerapi / DNS traffic stays
# directly reachable — this is what makes exit-node MagicDNS work. Only client
# traffic *forwarded from the tailnet* is policy-routed out the Forti VPN (ppp0).
# SPLIT_TUNNEL=0: legacy full-tunnel — openfortivpn owns the default route and
# everything (including Tailscale's own traffic) egresses through the VPN, which
# hides the node behind the VPN's NAT and breaks exit-node MagicDNS.
SPLIT="${SPLIT_TUNNEL:-1}"
TS_STATE=/var/lib/tailscale/tailscaled.state
TS_SOCK=/var/run/tailscale/tailscaled.sock

start_tailscaled() {
    tailscaled --state="$TS_STATE" --socket="$TS_SOCK" ${TS_TAILSCALED_ARGS:-} &
    i=0
    until tailscale status >/dev/null 2>&1 || tailscale status 2>&1 | grep -qi 'logged\|needs'; do
        i=$((i + 1))
        [ "$i" -gt 60 ] && echo "tailscaled did not come up" && exit 1
        sleep 1
    done
}

# ---- device nodes (in case they are not mapped in) ----
mkdir -p /dev/net
[ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200
[ -c /dev/ppp ]     || mknod /dev/ppp     c 108 0

# ---- forwarding (also set via compose sysctls; this is a fallback) ----
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true

# ---- NAT: client traffic leaving through the Forti tunnel is masqueraded ----
iptables -t nat -C POSTROUTING -o ppp0 -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -o ppp0 -j MASQUERADE
# PPP links have a smaller MTU; clamp MSS or many HTTPS sites will hang
iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
    iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

if [ "$SPLIT" != "1" ]; then
    # Legacy full-tunnel: also masquerade out eth0 so the exit node still works
    # over the host network while the VPN is down.
    iptables -t nat -C POSTROUTING -o eth0 -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
fi

# ---- tailscaled ----
mkdir -p /var/lib/tailscale /var/run/tailscale
start_tailscaled

tailscale up \
    ${TS_LOGIN_SERVER:+--login-server="$TS_LOGIN_SERVER"} \
    ${TS_AUTHKEY:+--authkey="$TS_AUTHKEY"} \
    --hostname="${TS_HOSTNAME:-forti-exit}" \
    --advertise-exit-node \
    --accept-dns=$([ "${TS_ACCEPT_DNS:-1}" = "1" ] && echo true || echo false) \
    ${TS_EXTRA_ARGS:-}

# ---- split-tunnel policy routing ----
# Mark traffic forwarded in from the tailnet (exit clients) that is destined to
# a non-tailnet address, and route only that via ppp0 (table 100). Tailscale's
# own traffic is locally originated (not marked) and keeps using the eth0
# default route, so the node stays directly reachable and MagicDNS works.
if [ "$SPLIT" = "1" ]; then
    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1 || true
    ip rule add fwmark 0x1 table 100 2>/dev/null || true
    iptables -t mangle -C PREROUTING -i tailscale0 ! -d 100.64.0.0/10 -j MARK --set-mark 0x1 2>/dev/null || \
        iptables -t mangle -A PREROUTING -i tailscale0 ! -d 100.64.0.0/10 -j MARK --set-mark 0x1
    # Keep table 100's default pointed at ppp0 whenever the tunnel is up. When
    # ppp0 goes down the route disappears, so marked client traffic is dropped
    # (kill switch) instead of leaking out the host network.
    ( while true; do
        if ip link show ppp0 >/dev/null 2>&1; then
            sysctl -w net.ipv4.conf.ppp0.rp_filter=0 >/dev/null 2>&1 || true
            ip route replace default dev ppp0 table 100 2>/dev/null || true
        fi
        sleep 5
      done ) &
fi

# ---- ensure the exit node advertises the DNS-proxy service ----
# Exit-node MagicDNS ("Use Tailscale DNS") only works if this node advertises the
# peerapi-dns-proxy service so clients know it can resolve for them. Bringing
# accept-dns / the VPN up after the initial registration can leave it
# unadvertised. Run in the background: wait until the VPN tunnel is up and the
# network is stable, then (if still missing) restart tailscaled and re-assert so
# it re-registers Hostinfo cleanly.
# ---- optional DNS forwarder for exit-node clients (legacy/alternative) ----
# Not needed in SPLIT_TUNNEL mode (the node serves DNS over peerapi directly).
# Kept as an opt-in for pointing Headscale's resolver at this node's IP.
if [ "${DNS_SERVE:-0}" = "1" ]; then
    ts_ip=""
    n=0
    while [ -z "$ts_ip" ] && [ "$n" -lt 15 ]; do
        ts_ip=$(tailscale ip -4 2>/dev/null | head -1)
        [ -z "$ts_ip" ] && { n=$((n + 1)); sleep 1; }
    done
    if [ -n "$ts_ip" ]; then
        dnsmasq --keep-in-foreground --no-resolv --no-hosts \
            --listen-address="$ts_ip" --bind-interfaces \
            --server="${DNS_UPSTREAM:-1.1.1.1}" &
        echo "dnsmasq: serving ${ts_ip}:53 -> ${DNS_UPSTREAM:-1.1.1.1}"
    fi
fi

# ---- openfortivpn config ----
# Mount your own file at /etc/openfortivpn/user.conf to override env-based
# generation. (The apk package ships a commented-out /etc/openfortivpn/config,
# so that path cannot be used to detect a user-provided file.)
if [ -f /etc/openfortivpn/user.conf ]; then
    CONF=/etc/openfortivpn/user.conf
else
    CONF=/run/openfortivpn.conf
    umask 077
    {
        echo "host = ${VPN_HOST:?VPN_HOST is required}"
        echo "port = ${VPN_PORT:-443}"
        echo "username = ${VPN_USERNAME:?VPN_USERNAME is required}"
        echo "password = ${VPN_PASSWORD:?VPN_PASSWORD is required}"
        [ -n "${VPN_TRUSTED_CERT:-}" ] && echo "trusted-cert = ${VPN_TRUSTED_CERT}"
        echo "set-dns = ${VPN_SET_DNS:-0}"
        # In split-tunnel mode openfortivpn must NOT touch the default route;
        # we policy-route the exit traffic ourselves.
        echo "set-routes = $([ "$SPLIT" = "1" ] && echo 0 || echo 1)"
    } > "$CONF"
fi

# Auto-reconnect in the background; container exits (and restarts) only on hard
# failure. Set VPN_EXTRA_ARGS=-vv in .env for verbose pppd/openfortivpn output.
openfortivpn -c "$CONF" --persistent="${VPN_RECONNECT_SECONDS:-30}" ${VPN_EXTRA_ARGS:-} &
OFV_PID=$!
trap 'kill "$OFV_PID" 2>/dev/null || true' TERM INT

# Once the tunnel is up, restart tailscaled so it re-registers the
# peerapi-dns-proxy service in its Hostinfo. tailscaled only advertises that
# service when it starts with accept-dns already effective; enabling accept-dns
# via `tailscale up` after the initial start does not retrigger it, and without
# it clients don't know this node can resolve DNS, so exit-node MagicDNS fails.
if [ "${TS_ACCEPT_DNS:-1}" = "1" ]; then
    n=0
    while ! ip link show ppp0 >/dev/null 2>&1 && [ "$n" -lt 60 ]; do n=$((n + 1)); sleep 2; done
    sleep 8
    echo "restarting tailscaled so it advertises the DNS-proxy service"
    pkill tailscaled 2>/dev/null || true
    sleep 3
    start_tailscaled
    sleep 8    # let tailscaled fully initialise before re-asserting, so the
               # Hostinfo it registers includes the peerapi-dns-proxy service
    tailscale up \
        ${TS_LOGIN_SERVER:+--login-server="$TS_LOGIN_SERVER"} \
        --hostname="${TS_HOSTNAME:-forti-exit}" \
        --advertise-exit-node --accept-dns=true \
        ${TS_EXTRA_ARGS:-} >/dev/null 2>&1 || true
fi

wait "$OFV_PID"

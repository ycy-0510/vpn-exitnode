FROM alpine:3.22

# openfortivpn is only packaged in edge/testing, not in the release repos
RUN apk add --no-cache \
    ppp \
    tailscale \
    iptables \
    ip6tables \
    iproute2 \
    ca-certificates \
    dnsmasq \
    && apk add --no-cache openfortivpn \
       --repository=https://dl-cdn.alpinelinux.org/alpine/edge/testing

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s \
    CMD ip link show ppp0 >/dev/null 2>&1 && tailscale status >/dev/null 2>&1 || exit 1

ENTRYPOINT ["/entrypoint.sh"]

# forti-exit: FortiClient VPN + Tailscale Exit Node

A single Docker container that runs:

- **openfortivpn** — open-source client for Fortinet SSL VPN (compatible with
  FortiClient's SSL VPN mode), establishing a `ppp0` tunnel
- **tailscaled** — joins your tailnet and advertises itself as an exit node

Any Tailscale device that selects this node as its exit node has its outbound
traffic routed through the Forti VPN, and (with "Use Tailscale DNS") resolves
DNS through it as well.

```
                         ┌─────────────── forti-exit container ───────────────┐
 phone/laptop ──WG──▶ tailscale0 ──(policy route, marked)──▶ ppp0 ──▶ FortiGate ──▶ Internet
      │                    │                                                     │
      │  DNS via           │  tailscaled's own control / DERP / peerapi / DNS    │
      └─ peerapi ─────────▶┴──────────────────────────────────▶ eth0 (host net) ─┘
        /dns-query                                              (clean, directly reachable)
```

## Split-tunnel design (why it's built this way)

By default (`SPLIT_TUNNEL=1`) the container keeps its **default route on the
clean host network (`eth0`)**. Only client traffic *forwarded in from the
tailnet* is policy-routed out the VPN (`ppp0`); `tailscaled`'s own traffic
(control plane, DERP, peerapi, DNS resolution) stays on the host network.

This matters for **exit-node DNS**. When a client turns on "Use Tailscale DNS"
and picks this exit node, Tailscale sends the client's DNS to the exit node's
**peerapi `/dns-query`** service, which resolves on the client's behalf. For
that to work the node must be **directly reachable** on the tailnet. If the
node's own Tailscale traffic went through the Forti VPN, the node would sit
behind the VPN's carrier-grade NAT, its only usable endpoint would be
unreachable for inbound, and exit-node MagicDNS would silently fail — while
plain web egress still worked. Keeping Tailscale on `eth0` avoids that.

Set `SPLIT_TUNNEL=0` for legacy full-tunnel behaviour (openfortivpn owns the
default route, everything egresses through the VPN, exit-node MagicDNS does not
work).

## Installation

### 0. Prerequisites

- A **Linux host** (x86-64 or arm64) — a VPS, NAS, mini-PC, or Raspberry Pi.
  This cannot run on the Docker Desktop VM (macOS/Windows) because pppd needs
  the host kernel's PPP support. See Caveats.
- **Docker Engine + Compose plugin**. If not installed:
  `curl -fsSL https://get.docker.com | sudo sh` then, to run without sudo,
  `sudo usermod -aG docker "$USER"` and re-login.
- A **FortiGate SSL VPN** account (host, username, password).
- A **Tailscale or Headscale** auth key.

### 1. Get the files onto the host

```sh
git clone <this-repo> vpn-exitnode && cd vpn-exitnode
# or: rsync -av ./ user@host:vpn-exitnode/
```

### 2. Load the PPP line-discipline module on the host (once)

```sh
sudo modprobe ppp_async
echo ppp_async | sudo tee /etc/modules-load.d/ppp.conf   # persist across reboots
grep ppp /proc/tty/ldiscs                                # should print a "ppp" line
```

The container cannot load kernel modules itself; without this pppd fails with
`Couldn't set tty to PPP discipline: Operation not permitted`.

### 3. Configure `.env`

```sh
cp .env.example .env
```

Fill in at least:

```sh
VPN_HOST=vpn.example.com          # FortiGate host, no https:// prefix
VPN_USERNAME=your-username
VPN_PASSWORD=your-password
TS_AUTHKEY=tskey-auth-xxxx        # or hskey-auth-... for Headscale
#TS_LOGIN_SERVER=https://headscale.example.com   # only for Headscale
```

DNS defaults (`TS_ACCEPT_DNS=1`, `VPN_SET_DNS=0`, `SPLIT_TUNNEL=1`) are already
correct for a working exit node with "Use Tailscale DNS" — leave them unless
you know you want otherwise. See the DNS and Split-tunnel sections.

### 4. Start

`docker-compose.yml` pulls the prebuilt multi-arch image from GHCR by default:

```sh
# the image is private by default — log in once (any account with read access):
echo "$GHCR_TOKEN" | docker login ghcr.io -u <github-user> --password-stdin
docker compose up -d          # pulls ghcr.io/ycy-0510/vpn-exitnode:latest
docker compose logs -f
```

To build locally instead, edit `docker-compose.yml` (comment `image:`,
uncomment `build:`) and run `docker compose up -d --build`.

Healthy startup shows openfortivpn `Tunnel is up and running`, then a
`restarting tailscaled so it advertises the DNS-proxy service` line. If the
FortiGate uses a **self-signed certificate**, the first run fails and logs a
sha256 digest — put it in `VPN_TRUSTED_CERT` in `.env` and `docker compose up -d`
again.

### 5. Approve the exit node

Clients cannot see the node until its `0.0.0.0/0` route is approved:

- **Tailscale (official)**: [admin console](https://login.tailscale.com/admin/machines)
  → find the node → **Edit route settings** → approve **Use as exit node**.
- **Headscale**: `headscale nodes list-routes`, then
  `headscale nodes approve-routes --identifier <ID> --routes "0.0.0.0/0,::/0"`.

### 6. Use it from a client

On the phone/laptop's Tailscale app: pick this node as the **exit node**, and
turn on **Use Tailscale DNS**.

### 7. Verify

Open <https://ifconfig.me> on the client — you should see the FortiGate egress
IP, and domain names should resolve. On the host you can also check:

```sh
docker exec forti-exit ip route | grep default    # via eth0 (split-tunnel)
docker exec forti-exit tailscale status            # node online, offers exit node
```

## DNS

With `TS_ACCEPT_DNS=1` (default) and `VPN_SET_DNS=0` (default), Tailscale fully
owns DNS: `tailscaled` runs the peerapi DNS proxy and resolves exit-node
clients' queries using your tailnet's configured resolver (e.g. a Pi-hole /
AdGuard node), so ad-blocking/filtering is preserved.

`tailscaled` only advertises the `peerapi-dns-proxy` service when it starts with
`accept-dns` already effective. Because that only becomes true after the VPN is
up, the entrypoint **restarts `tailscaled` once, after `ppp0` comes up**, so it
re-registers the service. Without this, clients don't learn the node can
resolve DNS and MagicDNS fails. This is automatic and survives restarts.

Don't let openfortivpn rewrite `/etc/resolv.conf` (`VPN_SET_DNS=1`) while
Tailscale owns DNS — the two fight over the file and break resolution.

## Using Headscale

The container runs stock `tailscaled`, so a self-hosted Headscale works out of
the box. In `.env`:

```sh
TS_LOGIN_SERVER=https://headscale.example.com
TS_AUTHKEY=$(headscale preauthkeys create --user <user> --reusable --expiration 24h)
```

`tailscale up` uses a **bool** for `--accept-dns` (`true`/`false`); the
entrypoint converts `TS_ACCEPT_DNS=1/0` for you.

## Impact on the host

The container has its own network namespace; the VPN does not touch the host's
routing, DNS, or firewall. In split-tunnel mode the container's default route
stays on `eth0`, so its own traffic (and the host's) uses the normal network —
only forwarded exit-node client traffic goes through the Forti VPN. If the VPN
drops, that client traffic is dropped (kill switch) rather than leaking out the
host network.

## Caveats

- **Must run on a Linux host** (VPS, NAS, Raspberry Pi, etc.). pppd needs both
  the PPP core (`ppp_generic`, usually built in) and the async serial line
  discipline (`ppp_async`, a loadable module). The container cannot auto-load
  kernel modules (no `CAP_SYS_MODULE`), so **`ppp_async` must be loaded on the
  host** — otherwise pppd fails with
  `Couldn't set tty to PPP discipline: Operation not permitted`:

  ```sh
  sudo modprobe ppp_async
  echo ppp_async | sudo tee /etc/modules-load.d/ppp.conf   # persist across reboots
  ```

  Verify with `grep ppp /proc/tty/ldiscs` — you should see a `ppp` line.
- Only FortiGate's **SSL VPN** mode is supported; IPsec-only gateways will not
  connect.
- If login requires **SAML/SSO or OTP**, unattended reconnection with plain
  credentials will not work.
- Self-signed certificate: the first start fails and logs the certificate's
  sha256 digest; put it in `VPN_TRUSTED_CERT` in `.env` and restart.
- Tailscale identity is persisted in the `tailscale-state` volume, so
  rebuilding the container does not require re-authentication.
- After an **unclean host crash**, Docker's bridge can come up broken and the
  container may be network-isolated even though it "started". `docker compose
  restart` does not fix it; run `docker compose down && docker compose up -d` to
  rebuild the network. (A normal reboot is fine.)
- Editing `entrypoint.sh` requires **`docker compose build`** to take effect;
  `--force-recreate` alone reuses the old image (the script is `COPY`d in).

## Files

| File | Purpose |
|---|---|
| `Dockerfile` | Alpine + openfortivpn + tailscale + iproute2 + dnsmasq |
| `entrypoint.sh` | Device nodes, split-tunnel policy routing, MSS clamp, tailscaled (+ DNS-proxy re-register), openfortivpn |
| `docker-compose.yml` | `NET_ADMIN`, `/dev/net/tun`, ppp device cgroup rule, ip_forward sysctls, state volume |
| `.env.example` | All tunable settings |

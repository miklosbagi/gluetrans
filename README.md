# GlueTrans Peer Port updater
[![GlueTrans PR Check Latest](https://github.com/miklosbagi/gluetrans/actions/workflows/pr-check.yml/badge.svg)](https://github.com/miklosbagi/gluetrans/actions/workflows/pr-check.yml)

[![Docker Pulls](https://badgen.net/docker/pulls/miklosbagi/gluetrans?icon=docker&label=Docker%20Pulls)](https://hub.docker.com/r/miklosbagi/gluetrans/)

Gluetun VPN Peer Port updater for Transmission.
Supported providers:
- Private Internet Access
- ProtonVPN

Supported gluetun versions: v3.35 through v3.41.3 (and minor versions), see tests passing/failing above for latest.
(please note that there's no CI test for v3.35 as that version did not support protonvpn peer port back that time, but was tested and working with PIA).

> [!NOTE]
> Gluetun v3.41.0 introduced new Control Server HTTP API endpoints. Gluetrans automatically detects and uses the correct endpoints:
> - **v3.41.0+**: Uses new API (`/v1/portforward`, `/v1/vpn/status`)
> - **v3.40.0 and older**: Uses old API (`/v1/openvpn/portforwarded`, `/v1/openvpn/status`)
>
> The script automatically tries the new endpoint first and falls back to the old one if needed. If you use a **bind-mounted** Gluetun `config.toml` for control auth (Gluetun v3.38–v3.40.0 or fine-grained routes), that file’s routes must match your Gluetun version (see [Gluetun `config.toml`](#gluetun-configtoml-optional)).

> [!WARNING]
> Breaking change ahead: starting from gluetun 3.40.0+ versions, control server requires authentication. You can read more about this in [gluetun control server documentation](https://github.com/qdm12/gluetun-wiki/blob/main/setup/advanced/control-server.md#authentication).<br>
> Gluetrans, from version 0.3.5 and above provides support for this change, but an API key must be provided. The usual setup is:
> 1. **Gluetun v3.41.0+:** set `HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE` on gluetun (JSON with `"auth":"apikey"` — see [wiki](https://github.com/qdm12/gluetun-wiki/blob/main/setup/advanced/control-server.md#configuration) and [issue #92](https://github.com/miklosbagi/gluetrans/issues/92)); no `config.toml` mount required for the default case.
> 2. Set `GLUETUN_CONTROL_API_KEY` on gluetrans to the **same** key.
> 3. **Gluetun v3.38–v3.40.0:** use a bind-mounted `config.toml` instead (that env var exists only from v3.41.0); see [Docker-compose examples](#docker-compose-examples) and [optional `config.toml`](#gluetun-configtoml-optional).

> [!IMPORTANT]
> **PIA changed its OpenVPN servers in December 2026.** It retired UDP ports 1197/1198 and now only accepts AES-256-GCM (see [gluetun#3571](https://github.com/qdm12/gluetun/issues/3571)). Older gluetun releases (v3.41.2 and earlier) still default to the old port and cipher, which shows up as `TLS handshake failed` or `AUTH_FAILED,Data channel cipher negotiation failed (no shared cipher)` in gluetun's log, and gluetrans waits forever for a port. The server list bundled in each gluetun image is also out of date. Fix:
> 1. Use gluetun **v3.41.3** or newer if you can.
> 2. Set the port and cipher on gluetun (the CI tests use these on every gluetun version from v3.38):
>    - `OPENVPN_ENDPOINT_PORT: "8080"` (gluetun v3.38 only knows the older name, `VPN_ENDPOINT_PORT`)
>    - `OPENVPN_CIPHERS: "aes-256-gcm"`
> 3. Refresh gluetun's server list once (with `/gluetun` mounted): `docker run --rm -v ./data/gluetun:/gluetun qmcgaw/gluetun:v3.41.3 update -enduser -minratio 0.1 -providers "private internet access"`

## What does it do?
1. Waits for gluetun to report healthy
1. Checks gluetun's VPN Peer Port (via control server), and keep trying until it gets a valid port
   1. If port can't be retrieved in x tries, it instructs gluetun to pick a new server: it stops the VPN, starts it again and waits for it to come back (from v0.3.10, see below).
1. Checks Transmission's current Peer Port
   1. If transmission port can't be retrieved in x tries, it instructs gluetun to pick a new server.
1. If there is a difference between the two ports, it instructs Transmission to update its Peer Port.
1. Tests that transmission peer port is open, and updates it when things go sideways.

It keeps trying until you have a valid peer port.
## Environment variables
Mandatory:
- `GLUETUN_CONTROL_ENDPOINT`: Full Control Server URL with port, e.g.: `http://gluetun:8000`.
- `GLUETUN_CONTROL_API_KEY`: API key for the control server. This is requried from gluetun versions newer than v3.40.0.
- `GLUETUN_HEALTH_ENDPOINT`: Full Health URL with port, `http://gluetun:9999` by default.
- `TRANSMISSION_ENDPOINT` : Full Transmission RPC URL with port, service path, e.g.: `http://transmission:9091/transmission/rpc`.
- `TRANSMISSION_USER`: Username for transmission RPC auth.
- `TRANSMISSION_PASS`: Password for transmission RPC auth.

Optional:
- `PEERPORT_CHECK_INTERVAL`: how often peer port should be validated. Default: 15, in seconds.
- `GLUETUN_PICK_NEW_SERVER_AFTER`: pick a new server after X number of failures in detecting a working peer port. Default: 10, in number of retries.
- `FORCED_COUNTRY_JUMP`: jump to a new country every X minutes. Default: 0 (means: disabled). Example: 120 (jump to new country every 2 hours).
- `SANITIZE_LOGS`: sanitize logs. Default: 0 (means disabled). Set to 1 to omit potentially sensitive information from logs.
- `DEBUG`: keep sensitive environment variables visible. Default: 0 (means disabled, credentials removed from env after startup). Set to 1 for debugging purposes to keep credentials visible in container environment.

## Vanilla usage
Export the necessary variables, for example:
```
export GLUETUN_CONTROL_ENDPOINT=http://gluetun:8000
export GLUETUN_CONTROL_API_KEY=your-secret-api-key
export GLUETUN_HEALTH_ENDPOINT=http://gluetun:8080
export TRANSMISSION_ENDPOINT=http://transmission:9091/transmission/rpc
export TRANSMISSION_USER=transmission
export TRANSMISSION_PASS=transmission
```

Run the script:
```
./entrypoint.sh
```

Script logs to stdout, you can redirect it to a file if you want to with `./entrypoint.sh > /path/to/logfile.log`

## Docker pull
```
docker run \
-e GLUETUN_CONTROL_ENDPOINT=http://gluetun:8000 \
-e GLUETUN_CONTROL_API_KEY=your-secret-api-key \
-e GLUETUN_HEALTH_ENDPOINT=http://gluetun:8080 \
-e TRANSMISSION_ENDPOINT=http://transmission:9091/transmission/rpc \
-e TRANSMISSION_USER=transmission \
-e TRANSMISSION_PASS=transmission \
miklosbagi/gluetrans:latest
```

## Docker build for local testing
- Clone this repo, and `cd` into it
- If this is not the first time you build, remove the old image with `docker rmi gluetrans:local`
- Build the image with `docker build -t gluetrans:local .`
- Run with:
```
docker run \
-e GLUETUN_CONTROL_ENDPOINT=http://gluetun:8000 \
-e GLUETUN_HEALTH_ENDPOINT=http://gluetun:8080 \
-e GLUETUN_CONTROL_API_KEY=your-secret-api-key \
-e TRANSMISSION_ENDPOINT=http://transmission:9091/transmission/rpc \
-e TRANSMISSION_USER=transmission \
-e TRANSMISSION_PASS=transmission \
gluetrans:local
```

## Docker-compose examples
### PiaVPN (gluetun + transmission + piavpn)
Please note that `data` directory will be created if this gets executed as is.
Also, please note that we test against versions, not :latest, as that's like a weather report.

```
services:
  gluetun:
    image: qmcgaw/gluetun:v3.41.3
    volumes:
      - ./data/gluetun:/gluetun
    cap_add:
      - NET_ADMIN
    ports:
      - 8000:8000 # Control server
      - 9091:9091 # Transmission UI
    environment:
      VPN_SERVICE_PROVIDER: "private internet access"
      OPENVPN_USER: My OpenVPN Username
      OPENVPN_PASSWORD: My OpenVPN Password
      SERVER_REGIONS: "FI Helsinki,France,Norway,SE Stockholm,Serbia"
      VPN_PORT_FORWARDING: on
      VPN_PORT_FORWARDING_PROVIDER: "private internet access"
      # PIA only offers UDP 8080/853/123/53 and AES-256-GCM since December 2026 (see note at the top)
      OPENVPN_ENDPOINT_PORT: "8080"
      OPENVPN_CIPHERS: "aes-256-gcm"
      # Control server API key (Gluetun v3.41.0+); same key as GLUETUN_CONTROL_API_KEY on gluetrans
      HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE: '{"auth":"apikey","apikey":"secret-apikey-for-gluetrans"}'
    restart: unless-stopped
    # for ubuntu-latest, you may need:
    devices:
      - /dev/net/tun:/dev/net/tun

  transmission:
    image: linuxserver/transmission:4.0.6
    environment:
      USER: My Transmission Username
      PASS: My Transmission Password
      #PEERPORT: # this is what we do here, so skip it.
    volumes:
      - ./data/transmission:/config
      - ./data/transmission_downloads:/downloads
    network_mode: "service:gluetun" # go through gluetun's VPN
    restart: unless-stopped
    depends_on:
      - gluetun

  gluetrans:
    image: miklosbagi/gluetrans:latest
    environment:
      GLUETUN_CONTROL_ENDPOINT: http://localhost:8000
      GLUETUN_HEALTH_ENDPOINT: http://localhost:9999
      # Same API key as Gluetun HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE
      GLUETUN_CONTROL_API_KEY: "secret-apikey-for-gluetrans"
      TRANSMISSION_ENDPOINT: http://localhost:9091/transmission/rpc
      TRANSMISSION_USER: My Transmission Username
      TRANSMISSION_PASS: My Transmission Password
      PEERPORT_CHECK_INTERVAL: 30 # optional, default: 15, in seconds
      GLUETUN_PICK_NEW_SERVER_AFTER: 15 # optional, default: 10, in number of retries
      FORCED_COUNTRY_JUMP: 0 # optional, default: 0 (means: disabled). Example: 120 (jump to new country every 2 hours)
    network_mode: "service:gluetun" # go through gluetun's VPN
    depends_on:
      - gluetun
```

### ProtonVPN (gluetun + transmission + protonvpn) (gluetun v3.36 and above only)
Please note that `data` directory will be created if this gets executed as is.
Also, please note that we test against versions, not :latest, as that's like a weather report.

```
services:
  gluetun:
    image: qmcgaw/gluetun:v3.41.3
    volumes:
      - ./data/gluetun:/gluetun
    cap_add:
      - NET_ADMIN
    ports:
      - 8000:8000 # Control server
      - 9091:9091 # Transmission UI
    environment:
      VPN_SERVICE_PROVIDER: "protonvpn"
      OPENVPN_USER: My OpenVPN Username
      OPENVPN_PASSWORD: My OpenVPN Password
      SERVER_COUNTRIES: "Romania,Poland,Netherlands,Moldova"
      VPN_PORT_FORWARDING: on
      VPN_PORT_FORWARDING_PROVIDER: "protonvpn"
      HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE: '{"auth":"apikey","apikey":"secret-apikey-for-gluetrans"}'
    restart: unless-stopped
    # for ubuntu-latest, you may need:
    devices:
      - /dev/net/tun:/dev/net/tun

  transmission: ...same as with piavpn above...
  gluetrans: ....same as with piavpn above...
```

Please note that the PIA example above is the reference layout. **CI smoke tests** use **Private Internet Access** with Gluetun; see [`test/docker-compose-build.yaml`](test/docker-compose-build.yaml) (Gluetun v3.41.0+ with `HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE`) or [`test/docker-compose-build-legacy-gluetun.yaml`](test/docker-compose-build-legacy-gluetun.yaml) (v3.38–v3.40.0 with `config.toml`) and [`test/README.md`](test/README.md).

### Gluetun `config.toml` (optional)

**Gluetun v3.41.0 and newer:** you can configure control-server API key auth with **`HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE`** on the gluetun service (JSON string), as in the [compose examples](#docker-compose-examples) above — no bind-mounted `config.toml` is required unless you want [separate roles per route](https://github.com/qdm12/gluetun-wiki/blob/main/setup/advanced/control-server.md#configuration).

**Gluetun v3.38–v3.40.0:** use a bind-mounted `config.toml` at `/gluetun/auth/config.toml`; the `HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE` environment variable is not available before v3.41.0.

Use the snippet below that matches your Gluetun version’s HTTP routes (Gluetun validates routes at startup).

<details>
<summary><b>Gluetun v3.41.0 and newer</b> (new API endpoints)</summary>

```toml
[[roles]]
name = "gluetrans"
routes = ["GET /v1/portforward", "GET /v1/vpn/status", "PUT /v1/vpn/status"]
auth = "apikey"
apikey = "secret-apikey-for-gluetrans"
```
</details>

<details>
<summary><b>Gluetun v3.40.0 and older</b> (old API endpoints)</summary>

```toml
[[roles]]
name = "gluetrans"
routes = ["GET /v1/openvpn/portforwarded", "GET /v1/openvpn/status", "PUT /v1/openvpn/status"]
auth = "apikey"
apikey = "secret-apikey-for-gluetrans"
```
</details>

**Why separate configs?** When you use a file instead of `HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE`, Gluetun validates the listed routes at startup. The gluetrans script still picks new vs old HTTP paths automatically; the file must list paths that exist on your Gluetun version.

## Debug
`docker logs -f gluetrans` should reveal what's happening.

### Ideal scenario
```
GlueTrans starting...
Jan 26 17:43:11 [gt] waiting for gluetun to establish connection...
Jan 26 17:43:16 [gt] waiting for gluetun to establish connection...
Jan 26 17:43:21 [gt] gluetun is active, country details: Europe/Berlin,
Jan 26 17:43:21 [gt] monitoring...
Jan 26 17:45:43 [gt] country jump timer: 0 minute(s) left on this server.
Jan 26 17:45:43 [gt] port change detected: gluetun is 49198, transmission is 56864, Port is open: Yes updating...
Jan 26 17:45:48 [gt] success: transmission port updated successfully.
Jan 26 17:46:18 [gt] country jump timer: 0 minute(s) left on this server.
Jan 26 17:46:19 [gt] heartbeat: gluetun & transmission ports match (49198), Port is open: Yes
Jan 26 17:46:49 [gt] country jump timer: 0 minute(s) left on this server.
Jan 26 17:46:49 [gt] countryjump: forcing gluetun to pick a new server after 1 minute(s).
Jan 26 17:46:49 [gt] asking gluetun to disconnect from Europe/Berlin,
Jan 26 17:47:04 [gt] gluetun is active, country details: Europe/Paris,
...
```
Please note that this data is sanitized.

### Self-healing scenario
```
GlueTrans starting...
Oct 10 10:10:11 [gt] waiting for gluetun to become active...
Oct 10 10:10:17 [gt] gluetun is active, country details: "123.123.1.12,UK,Belgrade,CODE Test DataCenterHost Inc."
Oct 10 10:10:17 [gt] monitoring...
Oct 10 10:10:47 [gt] gluetun returned {"port":0}, retrying (1 / 15)...
Oct 10 10:11:17 [gt] transmission returned '', retrying (1/15)...
Oct 10 10:11:47 [gt] transmission returned '', retrying (2/15)...
...
Oct 10 10:14:38 [gt] gluetun returned {"port":0}, retrying (15 / 15)...
Oct 10 10:11:38 [gt] gluetun port check failed 15 times, instructing gluetun to pick a new server.
Oct 10 10:15:17 [gt] gluetun is active, country details: "123.123.1.12,UK,Berlin,CODE Test DataCenterHost Inc."
Oct 10 10:15:47 [gt] gluetun returned {"port":0}, retrying (1 / 15)...
Oct 10 10:16:48 [gt] port change detected: gluetun is 12345, transmission is 0, updating...
Oct 10 10:16:54 [gt] success: transmission port updated successfully.
Oct 10 10:17:23 [gt] country jump timer: 14 minutes left on this server.
Oct 10 10:17:24 [gt] heartbeat: gluetun & transmission ports match (12345), Port is open: Yes
...
```
Please note that this data is sanitized.

## Known issues
- Transmission w/o RPC auth is not supported
- `waiting for gluetun to establish connection...` forever: check two things. `GLUETUN_HEALTH_ENDPOINT` must be gluetun's own health server, normally `http://localhost:9999` when gluetrans shares gluetun's network (not an IP like `8.8.8.8`). And gluetun itself must be connected: look for `Initialization Sequence Completed` in gluetun's log. With PIA, see the December 2026 note at the top.
- Gluetrans before v0.3.10 stopped the VPN when picking a new server (or on `FORCED_COUNTRY_JUMP`) and relied on gluetun to start it again. From gluetun v3.39, a VPN stopped through the control server stays stopped, so the tunnel went down for good. v0.3.10 starts it again explicitly and logs `gluetun start request: running`. Upgrade, or set `FORCED_COUNTRY_JUMP: 0` until you can.
- If you see that the third server you'd expect is still not returning a valid peer port, please check the logs of gluetun, as it might be that the server is not healthy, or the port is not open. If it keeps returning 0 as port, please stop and start it again, there is a known bug
- You probably want to avoid running this against gluetun:latest in case you see one of the build checks marked as failing. Fixing to a specific known to work version is rarely a bad idea.

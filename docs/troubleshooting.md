# Troubleshooting

Use this page when the current repo shape gets in your way: missing main-stack variables, bootstrap vs routed Dockhand confusion, stuck Sablier routes, or media-stack drift.

Read [Architecture](architecture.md) first if you do not know which stack you are actually debugging.

---

## Try It Now

```bash title="Check the bootstrap and main stacks first"
# 1. Pods stack
$ docker compose -f docker-compose.pods.yml ps
NAME                    IMAGE                  STATUS
homelab-pods-dockhand-1 fnsys/dockhand:v1.0.28 Up

# 2. Main stack foundation
$ docker compose ps traefik sablier whoami
NAME                IMAGE                   STATUS
homelab-traefik-1   traefik:3.6.9           Up (healthy)
homelab-sablier-1   sablierapp/sablier:1.8.1 Up
homelab-whoami-1    traefik/whoami:v1.10.4  Up
```

Those two commands tell you whether you are debugging:

- only the bootstrap control plane
- only the main stack
- or both

---

## Dockhand Works On `:3000` But Not On `docker.${DOMAIN}`

This is the normal bootstrap state.

```bash title="Check whether you are still in bootstrap mode"
$ curl -I http://localhost:3000
HTTP/1.1 200 OK
```

If that works but `https://docker.${DOMAIN}` does not, the main **Traefik** stack is not up yet.

Fix:

1. deploy the main stack
2. verify `traefik` is healthy
3. verify both stacks share `traefik_public`

---

## `docker compose --profile dev config` Fails Immediately

The usual reason is missing required variables.

```bash title="Render the main stack and read the first failure"
$ docker compose --profile dev config
required variable ... is missing a value
```

Run the bootstrap script first:

```bash title="Prepare local env"
$ ./setup-dev.sh
```

It generates app keys and writes dummy `OPENVPN_USER`, `OPENVPN_PASSWORD`, and `DUMBASSETS_PIN` values so the full stack can render. Those OpenVPN values are only placeholders; replace them before running Gluetun-backed media automation. `DUMBASSETS_SESSION_SECRET` is generated like the other app keys.

The current repo still expects this local value for Paperless:

- `PAPERLESS_ADMIN_PASSWORD`

In CI, `setup-dev.sh` fills `PAPERLESS_ADMIN_PASSWORD`. Locally, set `PAPERLESS_ADMIN_PASSWORD` in `.env`, direnv, or Dockhand unless you already export it.

For production ACME renders, use `docker compose --profile prod config` and set `DOMAIN`, `ACME_EMAIL`, and `CF_DNS_API_TOKEN`.

If you only want the control plane, use `docker-compose.pods.yml` instead of fighting the full stack.

---

## Sablier Shows "Starting..." Forever

This means one of three things:

1. the container is crashing
2. the route points at the wrong internal port
3. the Sablier group name does not match between the service and the middleware

```bash title="Inspect a stuck Sablier-managed route"
# 1. Check Sablier itself
$ docker compose logs sablier --tail 20
INFO[0001] Successfully registered provider: Docker

# 2. Check the target service
$ docker compose ps keep
NAME              IMAGE                               STATUS
homelab-keep-1    ghcr.io/karakeep-app/karakeep:...  Up

# 3. Check the target logs
$ docker compose logs keep --tail 50
...
```

Then compare:

- `sablier.group=keep` in `services/karakeep.yml`
- `group: keep` in `config/traefik/dyn/keep.yml`

If those do not match, the wake flow is broken.

---

## 502 / Bad Gateway

The issue is usually network attachment or a wrong port.

```bash title="Check network attachment and route target"
# 1. Verify traefik_public exists
$ docker network ls
NETWORK ID     NAME            DRIVER    SCOPE
...            traefik_public  bridge    local

# 2. Check the service is attached to traefik_public
$ docker compose ps immich-server
NAME                    IMAGE                               STATUS
homelab-immich-server-1 ghcr.io/immich-app/immich-server... Up (healthy)

# 3. Check the service logs
$ docker compose logs immich-server --tail 30
...
```

If the app is supposed to be routed by **Traefik**, it usually needs `traefik_public`.

Missing that network is the common failure mode.

---

## AdGuard Cannot Bind Port 53

The default dev port is `1053`. If you changed it to `53`, you may be fighting the host resolver.

```bash title="Check port 53 conflicts"
$ sudo lsof -i :53
COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
systemd   123 root   12u  IPv4  12345      0t0  UDP localhost:53
```

Fix one of these ways:

- keep `ADGUARD_DNS_PORT=1053`
- or stop the host resolver that already owns port `53`

```bash title="Keep the non-conflicting dev port"
$ printf '%s\n' 'ADGUARD_DNS_PORT=1053' >> .env
```

---

## Production Browser Shows A Certificate Warning

Local development should use the mkcert-backed HTTPS default, for example:

```bash title="Check the local route"
$ curl https://whoami.localhost.me
Hostname: homelab-whoami-1
```

If this is production and you still get a bad cert, check:

1. `CF_DNS_API_TOKEN`
2. `ACME_EMAIL`
3. DNS resolution to the correct host
4. `docker compose logs traefik --tail 100`

---

## Home Assistant Hangs Or Shows "Retrying"

In the current repo, **Home Assistant** runs in `network_mode: host` so LAN discovery can use the host network. **Traefik** reaches it through the file provider at `http://host.docker.internal:8123/`.

```bash title="Check the Home Assistant route path"
# 1. Bring up Traefik and Home Assistant
$ docker compose --profile infra up -d
$ docker compose --profile service up -d ha

# 2. Verify the dynamic route file exists
$ ls config/traefik/dyn/ha.yml

# 3. Check that Traefik can serve the HA manifest
$ curl https://ha.${DOMAIN:-localhost.me}/manifest.json
```

If step 3 hangs instead of failing quickly, check whether the Home Assistant
backend is reachable from the **Traefik** container:

```bash title="Check Traefik-to-Home Assistant reachability"
$ docker compose exec traefik wget -O- http://host.docker.internal:8123/manifest.json
```

If that fails, compare these pieces:

- `network_mode: host` in `home-assistant/docker-compose.yml`
- `config/traefik/dyn/ha.yml`
- `extra_hosts: [host.docker.internal:host-gateway]` on Traefik

The HA router intentionally does **not** use the shared `startup-retry@file`
middleware. Home Assistant is not Sablier-managed, and retrying a dead host
backend hides the real failure behind a long browser "Retrying" loop.

If the browser loads the shell but then falls back to "Retrying", assume the reverse-proxy path is still wrong before you blame Home Assistant itself.

---

## Media Stack Does Not Match Older Docs Or Muscle Memory

Yes. The current repo changed here.

Current facts:

- the active qBittorrent service name is `torrent`
- `gluetun` has `apps`, `dev`, and `prod` profiles
- `gluetun` is active for `torrent`, `sonarr`, `radarr`, `flaresolverr`, and `byparr`
- `gluetun` joins `media` and `traefik_public`
- `gluetun` carries `torrent`, `sonarr`, `radarr`, `flaresolverr`, and `byparr` aliases on `media`
- `torrent`, `sonarr`, `radarr`, `flaresolverr`, and `byparr` share `network_mode: service:gluetun`
- `torrent`, `sonarr`, and `radarr` route through Docker labels on `gluetun`
- `bazarr` is directly attached to `media` and `traefik_public`
- `prowlarr` is directly attached to `media` and `traefik_public`
- `prowlarr` has no profile
- **Seerr** is still routed through a file-provider **Sablier** route
- `setup-dev.sh` writes local placeholders for `OPENVPN_USER` and `OPENVPN_PASSWORD`

Use commands that match the current service names.

```bash title="Check the current media services"
$ docker compose ps gluetun torrent sonarr radarr flaresolverr byparr prowlarr bazarr seerr jellyfin
NAME                IMAGE                                 STATUS
homelab-gluetun-1   qmcgaw/gluetun:...                    Up
homelab-torrent-1   lscr.io/linuxserver/qbittorrent:...  Up
homelab-sonarr-1    lscr.io/linuxserver/sonarr:...       Up
homelab-radarr-1    lscr.io/linuxserver/radarr:...       Up
homelab-flaresolverr-1 ghcr.io/flaresolverr/flaresolverr:... Up
homelab-byparr-1    ghcr.io/thephaseless/byparr:...       Up
homelab-prowlarr-1  lscr.io/linuxserver/prowlarr:...     Up
homelab-bazarr-1    lscr.io/linuxserver/bazarr:...       Up
homelab-seerr-1     ghcr.io/seerr-team/seerr:...         Up
homelab-jellyfin-1  linuxserver/jellyfin:...             Up
```

If `torrent`, `sonarr`, `radarr`, `flaresolverr`, or `byparr` cannot reach the network, debug `gluetun` first.

---

## Jellyfin Does Not Start: `/dev/dri` Is Missing

`jellyfin` maps `/dev/dri` for VAAPI hardware transcoding. When the host has no `/dev/dri`, Docker refuses to create the container:

```text
error gathering device information while adding custom device "/dev/dri": no such file or directory
```

This happens in two places:

- a dev machine without a GPU
- the production VM when the Radeon 680M passthrough from Proxmox is broken

### Dev machine without a GPU

Remove the mapping with a local override file. Docker Compose loads `docker-compose.override.yml` automatically. Do not commit it.

```bash title="Drop the GPU mapping locally"
$ cat > docker-compose.override.yml <<'YAML'
services:
  jellyfin:
    devices: !reset []
YAML
```

Jellyfin then runs without hardware acceleration. Set **Dashboard → Playback → Transcoding → Hardware acceleration** to **None** in that instance.

### Production VM

Production layout:

- Proxmox host `pve` binds the iGPU (`0000:05:00.0`, `1002:1681`) to `vfio-pci` at boot through `/etc/modprobe.d/vfio-680m.conf` and `/etc/modules-load.d/vfio.conf`.
- VM 100 has `machine: q35` and `hostpci0: 0000:05:00.0,pcie=1,romfile=vbios_680m.bin`.
- `/usr/share/kvm/vbios_680m.bin` is the vBIOS image from the host's ACPI `VFCT` table.
- The VM's NixOS config (`jakob1379/nix-config`, `nixos/hosts/vm/base.nix`) sets `hardware.enableRedistributableFirmware = true` for the `amdgpu` firmware.

Do not change these settings without a replacement:

- `romfile`: without it the guest logs `amdgpu: Unable to locate a BIOS ROM`.
- `q35` and `pcie=1`: on the default `i440fx` machine type the GPU sits on the root bus, and the guest reads QEMU's VGA BIOS instead of the AMD vBIOS.

Find which layer broke:

```bash title="Check the GPU from the VM out to the host"
# 1. VM: the render node must exist
$ ls /dev/dri
by-path  card0  card1  renderD128

# 2. VM: amdgpu must initialise
$ sudo dmesg | grep -iE 'amdgpu.*(vbios|fatal|Initialized)'
amdgpu 0000:01:00.0: amdgpu: Fetched VBIOS from ROM BAR
[drm] Initialized amdgpu ...

# 3. Host: vfio-pci must own the GPU, and VM 100 must have the passthrough
$ lspci -nnk -s 05:00.0 | grep driver
	Kernel driver in use: vfio-pci
$ qm config 100 | grep -E 'machine|hostpci'
hostpci0: 0000:05:00.0,pcie=1,romfile=vbios_680m.bin
machine: q35
```

Common causes:

- **`amdgpu` in the VM reports `Fatal error during GPU init` after a host kernel or BIOS update.** Proxmox cannot reset this GPU, so the guest can find it in a bad state. Reboot the host first. If that does not fix it, read the vBIOS from `/sys/firmware/acpi/tables/VFCT` again, because a BIOS update can change it.
- **The host driver is `amdgpu`, not `vfio-pci`.** The modprobe files are missing or the initramfs is old. Run `update-initramfs -u -k all` and reboot the host.
- **`/dev/dri` exists in the VM but there is no `renderD128`.** The NixOS generation has no `amdgpu` firmware. Check that the running generation comes from a `nix-config` commit with `enableRedistributableFirmware`.

To bring Jellyfin back before you fix the GPU, take out the GPU in this order:

1. Remove the `devices` line from `jellyfin` in `services/media.yml`, then redeploy through Dockhand.
2. Set Jellyfin hardware acceleration to **None**.
3. Optional: on the host, run `qm set 100 --delete hostpci0`, then stop and start VM 100. Keep `q35`. The VM network interface is `enp6s18` on `q35`.

`/root/vm100.conf.pre-q35` on `pve` has the VM config from before the passthrough. Restore it only as a last resort. It changes the machine type back to `i440fx`, which renames the network interface to `ens18`.

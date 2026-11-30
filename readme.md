# AdGuard Home in an Alpine LXC on Proxmox VE

A single script that creates a small unprivileged Alpine Linux container on a
Proxmox VE host and installs [AdGuard Home](https://github.com/AdguardTeam/AdGuardHome)
in it. The container idles at roughly 50-100 MB of RAM.

Originally forked from haris2887's script.

## What it does

- Picks the newest Alpine template that Proxmox offers (no hard-coded version)
  and downloads it to a storage that actually allows templates.
- Lets you choose the container storage, bridge, and static IP or DHCP. It
  checks those choices before creating anything.
- Installs AdGuard Home from Alpine's community package (`adguardhome`).
  Alpine's service runs it under `supervise-daemon`, which restarts it if it
  ever exits. Updates come through `apk upgrade`.
- Sets the container to start on boot, first in the boot order, so DNS comes
  up before the other guests.

## How to run

Run as root on the Proxmox host:

```sh
curl -fsSLO https://raw.githubusercontent.com/kjames2001/Adguardd-Proxomx/MainBranch/install.sh
chmod +x install.sh && ./install.sh && rm install.sh
```

Answer the prompts (press Enter to accept a default), then open
`http://<container-ip>:3000` to finish AdGuard Home's setup wizard.

### Unattended

Every prompt can be set with an environment variable. Anything left unset uses
its default. See the header of `install.sh` for the full list.

```sh
CTID=120 CT_IP=192.168.1.53/24 CT_GW=192.168.1.1 CT_STORAGE=local-lvm ./install.sh
```

## After installing

- Give the container a static IP, or a DHCP reservation. Clients will use this
  address for DNS, so it must not change.
- Point clients at it: set your router's DHCP DNS option to the container's IP.
  You can add the router as a second DNS server as a fallback.
- Update: `pct exec <ctid> -- apk upgrade`
- Logs: `pct exec <ctid> -- cat /var/log/messages`

## Changes from the original version

- Fixed the install URL. It pointed at a branch that does not exist.
- Replaced the hard-coded `alpine-3.14` template, which Proxmox no longer
  offers, with automatic lookup of the latest one.
- Template storage is now detected instead of assuming `local`.
- Removed the custom OpenRC script. Its `start()` was missing line
  continuations, so `--pidfile` ran as a separate command, and it never passed
  `-s run` or wrote a pidfile. That bug made the service appear to "keep
  stopping". The Alpine package's service replaces it.

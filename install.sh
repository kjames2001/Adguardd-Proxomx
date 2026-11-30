#!/usr/bin/env bash
# Create an Alpine Linux LXC on Proxmox VE and install AdGuard Home in it.
#
# Interactive by default. Every prompt can be pre-answered with an environment
# variable for unattended runs, e.g.:
#   CTID=120 CT_IP=192.168.1.53/24 CT_GW=192.168.1.1 ./install.sh
#
# Variables (default in brackets):
#   CTID          container ID                        [next free ID]
#   CT_HOSTNAME   hostname                            [adguard]
#   CT_CORES      CPU cores                           [1]
#   CT_MEMORY     RAM in MB                           [512]
#   CT_SWAP       swap in MB                          [256]
#   CT_DISK       root disk in GB                     [2]
#   CT_IP         static IP with CIDR, or "dhcp"      [dhcp]
#   CT_GW         gateway (static IP only)
#   CT_DNS        DNS server the container itself uses [1.1.1.1]
#   CT_BRIDGE     network bridge                      [vmbr0]
#   CT_STORAGE    storage for the root disk           [first storage that allows containers]
#   TPL_STORAGE   storage for the template            [first storage that allows templates]

set -euo pipefail

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

# ask VAR "Prompt" "default"  -> keeps $VAR if already set, otherwise prompts
ask() {
    local var=$1 prompt=$2 def=${3:-} val=""
    if [ -n "${!var:-}" ]; then return; fi
    if [ -t 0 ]; then
        read -r -p "$prompt${def:+ [$def]}: " val
    fi
    printf -v "$var" '%s' "${val:-$def}"
}

[ "$(id -u)" -eq 0 ] || die "run as root on the Proxmox host"
command -v pct >/dev/null && command -v pveam >/dev/null || die "pct/pveam not found; run this on a Proxmox VE host"

# Storages that can hold container disks / templates
storages_with() { pvesm status --content "$1" 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}'; }
ROOT_STORES=$(storages_with rootdir)
TPL_STORES=$(storages_with vztmpl)
[ -n "$ROOT_STORES" ] || die "no active storage allows container disks (content 'rootdir')"
[ -n "$TPL_STORES" ]  || die "no active storage allows templates (content 'vztmpl'); enable it in Datacenter > Storage"
BRIDGES=$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | tr '\n' ' ')

echo "Container storages: $(echo $ROOT_STORES)"
echo "Template storages:  $(echo $TPL_STORES)"
echo "Bridges:            $BRIDGES"

ask CTID        "Container ID"                        "$(pvesh get /cluster/nextid)"
ask CT_HOSTNAME "Hostname"                            "adguard"
ask CT_CORES    "CPU cores"                           "1"
ask CT_MEMORY   "Memory (MB)"                         "512"
ask CT_SWAP     "Swap (MB)"                           "256"
ask CT_DISK     "Disk size (GB)"                      "2"
ask CT_IP       "IP address with CIDR (e.g. 192.168.1.53/24), or dhcp" "dhcp"
if [ "$CT_IP" != "dhcp" ]; then
    ask CT_GW   "Gateway (e.g. 192.168.1.1)"          ""
fi
ask CT_DNS      "DNS server for the container itself" "1.1.1.1"
ask CT_BRIDGE   "Bridge"                              "vmbr0"
ask CT_STORAGE  "Storage for the container disk"      "$(echo "$ROOT_STORES" | head -n1)"
ask TPL_STORAGE "Storage for the template"            "$(echo "$TPL_STORES" | head -n1)"

# Validation
[[ "$CTID" =~ ^[0-9]+$ ]] || die "container ID must be a number"
pct status "$CTID" >/dev/null 2>&1 && die "container $CTID already exists"
for n in CT_CORES CT_MEMORY CT_SWAP CT_DISK; do
    [[ "${!n}" =~ ^[0-9]+$ ]] || die "$n must be a number"
done
if [ "$CT_IP" = "dhcp" ]; then
    NET0="name=eth0,bridge=$CT_BRIDGE,ip=dhcp"
else
    [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "IP must look like 192.168.1.53/24"
    [[ "${CT_GW:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "a gateway is required with a static IP"
    NET0="name=eth0,bridge=$CT_BRIDGE,ip=$CT_IP,gw=$CT_GW"
fi
ip link show "$CT_BRIDGE" >/dev/null 2>&1 || die "bridge $CT_BRIDGE not found"
echo "$ROOT_STORES" | grep -qx "$CT_STORAGE"  || die "storage $CT_STORAGE cannot hold containers"
echo "$TPL_STORES"  | grep -qx "$TPL_STORAGE" || die "storage $TPL_STORAGE cannot hold templates"

# Latest Alpine template
info "Looking up the latest Alpine template"
pveam update >/dev/null
TEMPLATE=$(pveam available --section system | awk '{print $2}' \
    | grep -E '^alpine-[0-9.]+-default_[0-9]+_amd64\.tar\.(xz|gz|zst)$' | sort -V | tail -n1)
[ -n "$TEMPLATE" ] || die "no Alpine template found in 'pveam available'"
if ! pveam list "$TPL_STORAGE" | grep -q "$TEMPLATE"; then
    info "Downloading $TEMPLATE to $TPL_STORAGE"
    pveam download "$TPL_STORAGE" "$TEMPLATE"
fi

info "Creating container $CTID ($CT_HOSTNAME) from $TEMPLATE"
pct create "$CTID" "$TPL_STORAGE:vztmpl/$TEMPLATE" \
    --hostname "$CT_HOSTNAME" --ostype alpine --unprivileged 1 \
    --cores "$CT_CORES" --memory "$CT_MEMORY" --swap "$CT_SWAP" \
    --rootfs "$CT_STORAGE:$CT_DISK" --net0 "$NET0" --nameserver "$CT_DNS" \
    --features nesting=1 --onboot 1 --startup order=1 \
    --description "AdGuard Home (https://github.com/kjames2001/Adguardd-Proxomx)"
pct start "$CTID"

info "Waiting for network"
online=0
for _ in $(seq 1 30); do
    if pct exec "$CTID" -- ping -c1 -W2 dl-cdn.alpinelinux.org >/dev/null 2>&1; then online=1; break; fi
    sleep 2
done
[ "$online" = 1 ] || die "container has no internet access; check IP/gateway/DNS"

info "Installing AdGuard Home from the Alpine community repository"
pct exec "$CTID" -- sh -euc '
    # adguardhome lives in the community repo; make sure it is enabled
    sed -i -E "s|^#[[:space:]]*(.*/community)$|\1|" /etc/apk/repositories
    grep -qE "^[^#].*/community$" /etc/apk/repositories || \
        sed -n "s|/main$|/community|p" /etc/apk/repositories | head -n1 >> /etc/apk/repositories
    apk update
    apk upgrade
    apk add adguardhome ca-certificates tzdata
    rc-update add adguardhome default
    rc-service adguardhome start
'
# Alpine's adguardhome service runs under supervise-daemon, which restarts it if it exits.

sleep 3
pct exec "$CTID" -- rc-service adguardhome status >/dev/null \
    || die "adguardhome did not start; check: pct exec $CTID -- cat /var/log/messages"

if [ "$CT_IP" = "dhcp" ]; then
    ADDR=$(pct exec "$CTID" -- ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)
else
    ADDR=${CT_IP%/*}
fi

cat <<EOF

AdGuard Home is running in container $CTID.
  Setup wizard: http://$ADDR:3000
  Config:       /var/lib/adguardhome/AdGuardHome.yaml (inside the container)
  Update:       pct exec $CTID -- apk upgrade
  Service:      pct exec $CTID -- rc-service adguardhome {status|restart}

In the wizard keep the DNS listener on port 53, then point your router's DHCP
DNS option (or the router's upstream DNS) at $ADDR.
EOF

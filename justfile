# Shows available recipes
default:
    @{{ just_executable() }} --list --justfile {{ justfile() }}

# Applies all host configuration (VPS SOCKS5 servers, Docker DNS, sysctl, /etc/hosts, fallback DNS, fail2ban, nut, socks5 tunnels + mihomo)
install-all *extra_args:
    ansible-playbook -i inventory/hosts playbook.yml {{ extra_args }}
# Alias for install-all — nas-host has no separate setup/install stages, unlike mash-playbook/mdad
setup-all *extra_args: (install-all extra_args)

# Dry-run — shows what would change without applying it
check *extra_args:
    ansible-playbook -i inventory/hosts playbook.yml --check --diff {{ extra_args }}

# Runs the playbook with the given list of comma-separated tags and optional arguments
run-tags tags *extra_args:
    ansible-playbook -i inventory/hosts playbook.yml --tags={{ tags }} {{ extra_args }}

# Configures /etc/docker/daemon.json upstream DNS (restarts docker — see README)
docker-dns *extra_args: (run-tags "docker-dns" extra_args)

# Configures sysctl UDP buffers for LiveKit
sysctl *extra_args: (run-tags "sysctl" extra_args)

# Configures the /etc/hosts split-DNS safety net
hosts *extra_args: (run-tags "hosts" extra_args)

# Configures fallback DNS resolvers (resolv.conf.tail + live file; restarts the runner only if idle)
dns-fallback *extra_args: (run-tags "dns-fallback" extra_args)

# Configures fail2ban jails (sshd, nextcloud, synapse)
fail2ban *extra_args: (run-tags "fail2ban" extra_args)

# Configures UPS monitoring via NUT (also purges the legacy PowerPanel/pwrstatd — they cannot share the USB device)
nut *extra_args: (run-tags "nut" extra_args)

# Configures zram (compressed swap in RAM: zram-tools, zstd, 25% RAM, priority 100)
zram *extra_args: (run-tags "zram" extra_args)

# Configures journald disk limits (SystemMaxUse=1G, 30-day retention)
journald *extra_args: (run-tags "journald" extra_args)

# Sets up self-healing SSH tunnels NAS->every VPS in [proxy_servers] (matrix-socks5-tunnel@<host>) + the compat alias unit — see README
socks5-tunnel *extra_args: (run-tags "socks5-tunnel" extra_args)

# Configures mihomo failover on the NAS: dockerd HTTP proxy (127.0.0.1:7890), bridge SOCKS5 listener (172.21.0.1:44135), fallback group [tunnels..., DIRECT] — see README
socks5-mihomo *extra_args: (run-tags "socks5-mihomo" extra_args)

# Self-provisions the SOCKS5 proxy server on the VPS (Docker + 3proxy container, loopback-only port, retires the legacy Amnezia container) — see README
socks5-server *extra_args: (run-tags "socks5-server" extra_args)

# Installs the SOCKS5 port guard on the VPS (iptables DOCKER-USER: allow loopback/docker networks + per-host whitelist, drop everything else to TCP/44135) — see README
socks5-guard *extra_args: (run-tags "socks5-guard" extra_args)

# Full socks5 role in one go: server + guard on every VPS, tunnels and mihomo on the NAS (each host skips its disabled half) — see README
socks5 *extra_args: (run-tags "socks5-tunnel,socks5-mihomo,socks5-server,socks5-guard" extra_args)

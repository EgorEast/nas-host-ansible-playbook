# Shows available recipes
default:
    @{{ just_executable() }} --list --justfile {{ justfile() }}

# Applies all host configuration (VPS SOCKS5 server, Docker DNS, sysctl, /etc/hosts, fallback DNS, fail2ban, nut, socks5 tunnel)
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

# Sets up the self-healing SSH tunnel NAS->VPS to the socks5-proxy container (used by the Matrix bridges) — see README
socks5-tunnel *extra_args: (run-tags "socks5-tunnel" extra_args)

# Self-provisions the SOCKS5 proxy server on the VPS (Docker + 3proxy container, loopback-only port, retires the legacy Amnezia container) — see README
socks5-server *extra_args: (run-tags "socks5-server" extra_args)

# Both halves of the socks5 role in one go: server on the VPS + tunnel on the NAS (each host skips its disabled half) — see README
socks5 *extra_args: (run-tags "socks5-tunnel,socks5-server" extra_args)

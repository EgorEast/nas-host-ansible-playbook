# nas-host

Ansible-роль для хостовых настроек NAS. MASH/MDAD ставят Docker-контейнеры,
но не трогают уровень ОС. Всё что нужно на самом хосте — здесь.

## Что делает

- **`/etc/docker/daemon.json`** — фиксирует upstream DNS для контейнеров.
  Без этого после ребута контейнеры получают пустой resolv.conf и твои домены перестают резолвиться → федерация, LiveKit, push ломаются с `server misbehaving`.
- **`/etc/sysctl.d/99-livekit.conf`** — UDP-буферы 16MB для Element Call.
- **`/etc/hosts`** — split-DNS страховка. Основной split-DNS на роутере, здесь дубль на случай его перезапуска.
- **Fallback DNS** — `/etc/resolv.conf.tail` с `1.1.1.1`/`9.9.9.9`
  (`options timeout:2 attempts:2`) плюс тот же блок в живом `/etc/resolv.conf`:
  dhcpcd оставляет единственный nameserver — роутер, и транзиентный сбой его
  DNS валит резолв в CI. Раннер-контейнер читает resolv.conf при старте, поэтому
  плейбук перезапускает его только когда API подтверждает отсутствие активных
  задач; иначе печатает ручную команду `docker restart mash-forgejo-runner`.
- **fail2ban** — защита от брутфорса. Три jail: SSH, Nextcloud, Synapse. LAN whitelisted.
- **UPS мониторинг (NUT)** — CyberPower BR700ELCD (в `lsusb` виден как
  `0764:0501 Cyber Power System CP1500 AVR UPS` — это название из usb-id
  базы, фактическая модель проверяется `upsc cyberpower@localhost ups.model`).
  Драйвер `usbhid-ups`, `MODE=standalone`, upsd слушает только `127.0.0.1`,
  локальный upsmon следит за состоянием. События UPS (ONBATT / LOWBATT /
  COMMBAD / COMMOK) логируются в journald и пушатся в ntfy через
  `/usr/local/bin/nut-notify`. Плюс udev-правило
  `/etc/udev/rules.d/90-ups-usb.rules` запрещает USB autosuspend для UPS
  (VID 0764/PID 0501) — без него интерфейс UPS флапает disconnect'ами.
  Опционально (`nas_nut_manage`), выключено по умолчанию — не у всех хостов
  есть UPS. Тег `nut`.
- **SOCKS5 tunnel** (`matrix-socks5-tunnel.service`) — самолечащийся
  SSH-туннель к SOCKS5-прокси на VPS. ОДНО соединение NAS<->VPS
  (keepalive + `Restart=always` — при обрыве туннель сам перезапускается
  вместо тихого зависания), слушает `172.21.0.1:44135` (Docker bridge
  gateway), так что контейнеры ходят в прокси напрямую. Потребители —
  мосты Matrix (telegram/whatsapp) в mdad. Опционально
  (`nas_socks5_tunnel_manage`), выключено по умолчанию. Тег `socks5-tunnel`.

## Что НЕ делает

- **`/etc/fstab`** — `nofail,x-systemd.device-timeout=30s` для `/mnt/data` правь руками. Автоматизация fstab через ansible слишком рискованна на живой системе.
- **BIOS, SMART тесты** — разово, см. страницу 18.

**⚠️ PowerPanel (pwrstatd) и NUT не могут работать одновременно** — оба
демона держат USB HID-устройство UPS. История: раньше UPS обслуживался
PowerPanel, затем он был полностью заменён на NUT (пороги 20 %/300 с
перенесены в `ups.conf`). Тег `nut` при запуске сам удаляет pwrstatd —
`apt purge` пакета `powerpanel` плюс остатки от его post-install.sh
(`/etc/pwrstatd*`, юнит `/etc/systemd/system/pwrstatd.service`). Не
ставь PowerPanel обратно, пока работает NUT.

## Секреты (ansible-vault)

Пароль пользователя upsmon для upsd хранится в
`inventory/host_vars/nas/vars.yml` зашифрованным через ansible-vault.
Соглашение: зашифрованное значение лежит в переменной с префиксом
`secret_` (`secret_nas_nut_upsmon_password`), а обычная переменная роли
(`nas_nut_upsmon_password`) на неё лишь ссылается:

```yaml
nas_nut_upsmon_password: "{{ secret_nas_nut_upsmon_password }}"

secret_nas_nut_upsmon_password: !vault |
  $ANSIBLE_VAULT;1.1;AES256
  ...
```

Так по имени переменной сразу видно, что она из vault, а не открытым
текстом — удобно при grep по инвентарю.

Зашифровать пароль (не появится в истории шелла благодаря `read -s`):

```bash
read -s -p "upsmon password: " UPSMON_PASS; echo
ansible-vault encrypt_string --ask-vault-pass "$UPSMON_PASS" --name secret_nas_nut_upsmon_password
unset UPSMON_PASS
```

Вставь результат (`secret_nas_nut_upsmon_password: !vault |...`) в
`inventory/host_vars/nas/vars.yml`. Дальше при каждом запуске плейбука,
пока в переменных есть `!vault`, нужен флаг `--ask-vault-pass` (или
`--vault-password-file`):

```bash
ansible-playbook -i inventory/hosts playbook.yml --ask-vault-pass
```

Пустой пароль — тег `nut` упадёт с понятной ошибкой, ничего не применит.

## Бэкапы (postgres_backup, mash + mdad)

Бэкап БД для сервисов mash/mdad настраивается **не здесь**, а в приватных
`inventory/host_vars/*/vars.yml` самих плейбуков (`mash-playbook`,
`matrix-docker-ansible-deploy`) — роль `postgres_backup`
(docker-postgres-backup-local, только Postgres, без файлов сервисов) там
уже включена и пишет в `/mnt/data/backups/{mash,matrix}-postgres` на
RAID1. Расписание — каждый день в 04:00, retention 7 ежедневных + 4
недельных + 6 месячных дампов. Роль сама создаёт нужные каталоги с
правильными правами — ручной подготовки на хосте не требуется.

## Использование

`inventory/` — отдельный **приватный** git-репозиторий, в `.gitignore`
этого (публичного) репозитория целиком. Все реальные домены/IP/порты —
только там, наружу через nas-host они не уходят.

Первый запуск на новой машине (URL приватного inventory-репозитория —
свой, не хранится в этом публичном репозитории):

```bash
cd ~/playbooks/nas-host
git clone <URL твоего приватного inventory-репозитория> inventory
```

Если разворачиваешь плейбук с нуля (без готового inventory-репозитория) —
создай `inventory/hosts` (INI, группа `[nas]`) и
`inventory/host_vars/nas/vars.yml` по переменным ниже — так же, как
устроены inventory в mash-playbook и matrix-docker-ansible-deploy.

```bash
# Dry-run — покажет что изменится, ничего не применит:
ansible-playbook -i inventory/hosts playbook.yml --check --diff

# Применить всё:
ansible-playbook -i inventory/hosts playbook.yml

# Точечно:
ansible-playbook -i inventory/hosts playbook.yml --tags docker-dns
ansible-playbook -i inventory/hosts playbook.yml --tags sysctl
ansible-playbook -i inventory/hosts playbook.yml --tags hosts
ansible-playbook -i inventory/hosts playbook.yml --tags dns-fallback
ansible-playbook -i inventory/hosts playbook.yml --tags fail2ban
ansible-playbook -i inventory/hosts playbook.yml --tags nut
ansible-playbook -i inventory/hosts playbook.yml --tags socks5-tunnel
```

Те же команды короче через [`just`](https://github.com/casey/just) (см. `justfile`, рецепты как в
mash-playbook/mdad — `setup-all` там же, что и `install-all`, отдельных стадий
setup/install в nas-host нет):

```bash
just check                # dry-run всего
just install-all          # применить всё (алиас: just setup-all)
just docker-dns           # точечно, по тегу
just sysctl
just hosts
just dns-fallback
just fail2ban
just nut
just socks5-tunnel
# extra_args пробрасываются как есть, например:
just nut --ask-vault-pass
just socks5-tunnel --ask-vault-pass
```

**⚠️ Осторожно с `docker-dns`**: изменение `daemon.json` триггерит `systemd restart docker`, кладёт все контейнеры на ~1 минуту. Если не хочешь автоматом:

```bash
# Записать файл, docker не рестартить (руками потом):
ansible-playbook -i inventory/hosts playbook.yml --tags docker-dns --skip-tags never
ssh root@nas 'systemctl restart docker'   # в удобное время
```

## SOCKS5 tunnel

Единый SSH-туннель к SOCKS5-прокси на VPS для мостов Matrix (telegram,
whatsapp). Мосты в matrix-docker-ansible-deploy ходят в
`socks5://...@172.21.0.1:44135` и привязаны к юниту через systemd
(`matrix_bridge_mautrix_*_systemd_required_services_list_custom:
[matrix-socks5-tunnel.service]` в host_vars matrix-плейбука) — туннель
поднимается раньше мостов и уносит их с собой при рестарте.

Включение — в `inventory/host_vars/nas/vars.yml`:

```yaml
nas_socks5_tunnel_manage: true
nas_socks5_tunnel_vps_host: "proxy.lightnode.ru"   # имя из split-DNS роутера, указывает на VPS с прокси
```

Потом `just socks5-tunnel --ask-vault-pass`. При первом запуске роль:

- генерирует Ed25519-ключ `nas_socks5_tunnel_key_path`
  (`/root/.ssh/id_ed25519_socks5_tunnel`), если его ещё нет; существующий
  (например, от ручной настройки) переиспользуется как есть
- читает публичную часть ключа и добавляет её на VPS в
  `~/.ssh/authorized_keys` с опциями `restrict,port-forwarding`, если
  её там ещё нет — такой ключ годится только на форвардинг портов,
  команды по нему выполнить нельзя
- добавляет правило `ufw allow from 172.21.0.0/16 to any port 44135 proto tcp`
  — Docker-контейнеры пускают к слушателю туннеля (если ufw установлен)
- останавливает, выключает и удаляет ручной юнит
  `amnezia-socks5-tunnel.service` (если был), заменяя его рольным
  `matrix-socks5-tunnel.service`

**⚠️ Авторизация ключа выполняется на управляющей машине** (машина, с
которой запускается ansible), а не на NAS: ключ туннеля ограничен
`restrict,port-forwarding` и выполнить команду не может, а root на NAS
рабочего ключа к VPS не имеет. Нужен обычный SSH-доступ с управляющей
машины на VPS под своим админским ключом (`ssh root@<vps>` работает
без пароля) — иначе шаг упадёт с `Permission denied`.

**⚠️ Управляющая машина должна резолвить зону lightnode.ru**: имя
`nas_socks5_tunnel_vps_host` известно только split-DNS роутера
(dnsmasq), публичные резолверы его не отдают. Настрой systemd-resolved
управляющей машины один раз — доменная зона `~lightnode.ru` ходит в
роутер, всё остальное остаётся на текущих резолверах (см. раздел
«Настройка управляющей машины» ниже). Авторизация ключа идёт по имени
`nas_socks5_tunnel_vps_host` — без хардкода IP в переменных.

### Настройка управляющей машины (один раз)

Управляющая машина резолвит зону `lightnode.ru` через роутер, не делая
его глобальным резолвером — `/etc/systemd/resolved.conf.d/router-dns.conf`:

```ini
[Resolve]
DNS=192.168.8.1
Domains=~lightnode.ru
```

`systemctl restart systemd-resolved` и проверка: `resolvectl query
proxy.lightnode.ru` отдаёт адрес, `resolvectl query ya.ru` продолжает
резолвиться через публичные резолверы.

### Смена прокси-сервера

`proxy.lightnode.ru` — единое имя всей прокси-инфраструктуры: ОДНА
запись в OpenWrt Hosts обслуживает туннель для ОБЕИХ мостов (telegram и
whatsapp). Туннель держит ОДНО ssh-соединение и сам не переподключается
к новому серверу — смена сервера это:

1. правь запись `proxy.lightnode.ru` в OpenWrt Hosts (dnsmasq) на IP
   нового сервера;
2. на новом сервере: поставь SOCKS5 (Amnezia) с теми же кредами и портом
   44135 и добавь в `/root/.ssh/authorized_keys` строку
   `restrict,port-forwarding <содержимое /root/.ssh/id_ed25519_socks5_tunnel.pub с NAS>`;
3. `systemctl restart matrix-socks5-tunnel`.

Запись `tgp.lightnode.ru` устарела — можно удалить: telegram-мост больше
не использует mtproxy (MTProxy-контейнер остаётся только как прокси для
телефона, телефон ссылается на него tg://proxy-ссылкой по сырому IP —
DNS ему не нужен).

Свойства схемы: ssh матчит known_hosts по имени хоста, так что смена IP
не даёт mismatch'а; первая встреча с новым сервером закрывается
`StrictHostKeyChecking=accept-new`; а если запись в Hosts неправильная
или временно битая — получишь чистую ошибку авторизации/соединения в
`journalctl -u matrix-socks5-tunnel` (лечится правкой записи), а не
локап NAS.

## Проверки после применения

```bash
# DNS в контейнерах:
docker exec matrix-synapse cat /etc/resolv.conf | grep ExtServers
# должно быть: # ExtServers: [<твои nas_docker_dns>]

# sysctl:
sysctl net.core.rmem_max net.core.wmem_max
# оба должны быть 16777216

# /etc/hosts:
grep 'nas-host:' /etc/hosts
# должен быть блок BEGIN/END

# fail2ban:
fail2ban-client status
# должно быть: Jail list: sshd, nextcloud, synapse

# Кто забанен сейчас (по jail):
fail2ban-client status sshd
fail2ban-client status nextcloud

# Разбанить IP (если случайно себя):
fail2ban-client set sshd unbanip 1.2.3.4

# UPS (NUT):
upsc cyberpower@localhost
# должно быть ups.status: OL (On Line), не нулевые
# battery.charge и battery.runtime

systemctl status nut-driver@cyberpower nut-server nut-monitor
# все должны быть active (running)

# События UPS (история пропаж питания и проблем связи):
journalctl -t nut
# ONBATT — UPS переключался на батарею, LOWBATT — низкий заряд,
# COMMBAD/COMMOK — потеря/восстановление связи с UPS

# SOCKS5 tunnel:
ss -tlnp sport = :44135
# должен быть LISTEN на 172.21.0.1:44135

systemctl status matrix-socks5-tunnel
# должно быть active (running); при рестартах смотри journalctl -u matrix-socks5-tunnel
```

## Переменные

Два слоя, чтобы плейбук можно было публиковать не спалив свою инфраструктуру:

- **`roles/nas-host/defaults/main.yml`** — безопасные общие дефолты
  (публичные DNS, generic bantime/maxretry). Не содержит ничьих
  реальных доменов/IP/портов — коммитится как есть в публичный
  nas-host репозиторий.
- **`inventory/hosts`** — адрес и порт SSH хоста `nas` (формат INI,
  как в mash-playbook/mdad).
- **`inventory/host_vars/nas/vars.yml`** — остальные реальные данные
  (DNS, домены, fail2ban whitelist).

Оба живут в отдельном приватном git-репозитории `inventory/` (см.
«Использование» выше), в публичный nas-host не попадают.

Переменные (переопределяй в `inventory/host_vars/nas/vars.yml` или
через `-e "имя=значение"`):

- `nas_docker_dns` — список upstream DNS-серверов
- `nas_lan_ip` — IP NAS в LAN (обнови при смене DHCP)
- `nas_lightnode_domains` — список доменов для /etc/hosts
- `nas_udp_buffer_size` — размер UDP-буферов LiveKit
- `nas_fail2ban_ignoreip` — сети/IP не банить никогда (LAN, VPN)
- `nas_fail2ban_bantime` — длительность бана (`1h`, `24h`)
- `nas_fail2ban_findtime` — окно наблюдения (`10m`)
- `nas_fail2ban_maxretry` — порог по умолчанию
- `nas_fail2ban_sshd_port` — порт системного SSH (в дефолтах `22`)
- `nas_fail2ban_nextcloud_log` — путь к `nextcloud.log` на хосте
- `nas_nut_manage` — включить мониторинг UPS через NUT (по умолчанию `false`)
- `nas_nut_ups_name` — имя UPS в `/etc/nut/ups.conf` (`cyberpower`; обращение `upsc <имя>@localhost`)
- `nas_nut_vendorid` / `nas_nut_productid` — USB VID:PID UPS (`0764`/`0501`)
- `nas_nut_pollinterval` — период опроса драйвера, сек (`15`)
- `nas_nut_offdelay` / `nas_nut_ondelay` — задержка отключения/включения выходных розеток UPS при shutdown, сек (`120`/`180`; `ondelay` должен быть больше `offdelay`, иначе UPS не включится обратно)
- `nas_nut_upsmon_password` — пароль пользователя upsmon для upsd (в host_vars ссылается на `secret_nas_nut_upsmon_password` из ansible-vault, см. «Секреты» выше)
- `nas_nut_ntfy_url` — URL ntfy-топика для уведомлений о событиях UPS (пусто — не пушить, в journald пишется всегда)
- `nas_nut_ntfy_netrc_file` — путь к netrc с учёткой ntfy (по умолчанию `/root/.netrc`; файл рендерится тегом `nut` из шаблона `netrc.j2`)
- `nas_nut_ntfy_manage` — управлять netrc-файлом тегом `nut` (по умолчанию `true`; при `false` существующий файл не трогается)
- `nas_nut_ntfy_machine` / `nas_nut_ntfy_login` / `nas_nut_ntfy_password` — учётка ntfy для netrc (пароль в host_vars ссылается на `secret_nas_nut_ntfy_password` из ansible-vault, см. «Секреты» выше)
- `nas_socks5_tunnel_manage` — включить туннель к SOCKS5-прокси на VPS (по умолчанию `false`)
- `nas_socks5_tunnel_vps_host` — VPS с прокси и SSH (имя из split-DNS роутера или IP; пусто — тег упадёт с понятной ошибкой)
- `nas_socks5_tunnel_vps_user` / `nas_socks5_tunnel_vps_ssh_port` — SSH-учётка и порт на VPS (`root`, `22`)
- `nas_socks5_tunnel_local_address` — локальный адрес слушателя (`172.21.0.1` — Docker bridge gateway)
- `nas_socks5_tunnel_local_port` — локальный порт слушателя (`44135`)
- `nas_socks5_tunnel_target` — SOCKS5-эндпоинт на VPS, куда форвардит туннель (`127.0.0.1:44135`)
- `nas_socks5_tunnel_key_path` — путь к SSH-ключу туннеля (`/root/.ssh/id_ed25519_socks5_tunnel`)
- `nas_socks5_tunnel_unit_name` — имя systemd-юнита (`matrix-socks5-tunnel.service`; на это имя ссылаются мосты в matrix-плейбуке)
- `nas_socks5_tunnel_legacy_unit_path` — ручной юнит для миграции (`/etc/systemd/system/amnezia-socks5-tunnel.service`; останавливается и удаляется при первом запуске)

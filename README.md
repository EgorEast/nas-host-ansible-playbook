# nas-host

Ansible-плейбук для хостовых настроек NAS и VPS с SOCKS5-прокси.
MASH/MDAD ставят Docker-контейнеры, но не трогают уровень ОС. Две роли:

- **`nas-host`** — уровень ОС на NAS: Docker daemon, sysctl,
  `/etc/hosts`, fallback DNS, fail2ban, UPS (NUT).
- **`socks5`** — SOCKS5 на обеих сторонах: сервер (контейнер 3proxy на
  VPS) и самолечащийся SSH-туннель с NAS. Плейбук вешает роль на оба
  плея, на каждом хосте выполняется только включённая флагом половина
  (`socks5_server_manage` / `socks5_tunnel_manage`). Подробности — в
  разделе «SOCKS5 (роль socks5)».

## Структура плейбуков

В `playbook.yml` два плея, VPS идёт первым — сервер готов раньше, чем
туннель на NAS поднимется:

1. **VPS (`proxy_servers`)** — роль `socks5`, серверная половина:
   Docker (если его нет), конфиг 3proxy, контейнер `socks5-proxy`
   (порт публикуется только на loopback), удаление legacy
   amnezia-контейнера.
2. **NAS (`nas_servers`)** — роль `nas-host` (уровень ОС) + роль
   `socks5`, туннельная половина: юнит `matrix-socks5-tunnel.service`.

Обе половины роли `socks5` по умолчанию выключены (`socks5_server_manage`
/ `socks5_tunnel_manage: false`) и включаются в host_vars
соответствующего хоста — на каждом хосте выполняется только включённая.

## Что делает роль nas-host

- **`/etc/docker/daemon.json`** — фиксирует upstream DNS для контейнеров.
  Без этого после ребута контейнеры получают пустой resolv.conf и твои домены перестают резолвиться → федерация, LiveKit, push ломаются с `server misbehaving`.
- **`/etc/sysctl.d/99-livekit.conf`** — UDP-буферы 16MB для Element Call.
- **`/etc/hosts`** — split-DNS страховка. Основной split-DNS на роутере, здесь дубль на случай его перезапуска.
- **Fallback DNS** — `/etc/resolv.conf.tail` с `1.1.1.1`/`9.9.9.9`
  (`options timeout:2 attempts:2`) плюс тот же блок в живом `/etc/resolv.conf`:
  dhcpcd оставляет единственный nameserver — роутер, и транзиентный сбой его
  DNS валит резолв в CI. Раннер-контейнер читает resolv.conf при старте, поэтому
  плейбук перезапускает его только когда конфиг DNS реально изменился И API
  подтверждает отсутствие активных задач; иначе печатает ручную команду
  `docker restart mash-forgejo-runner`.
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

Пароль SOCKS5-прокси хранится так же: `secret_socks5_server_password`
за vault, `socks5_server_password: "{{ secret_socks5_server_password }}"`
в host_vars **proxy-хоста**. Он ДОЛЖЕН совпадать с паролем мостов в
matrix-плейбуке (`secret_matrix_bridge_socks5_password`) — иначе мосты
через туннель не авторизуются.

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
создай `inventory/hosts` (INI, группы `[nas_servers]` и, если нужен
SOCKS5-сервер на VPS, `[proxy_servers]`) и
`inventory/host_vars/<host>/vars.yml` по переменным ниже — так же, как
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
ansible-playbook -i inventory/hosts playbook.yml --tags socks5-server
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
just socks5-server
just socks5              # обе половины роли: сервер на VPS + туннель на NAS
# extra_args пробрасываются как есть, например:
just nut --ask-vault-pass
just socks5-tunnel --ask-vault-pass
just socks5-server --ask-vault-pass
just socks5 --ask-vault-pass
```

**⚠️ Осторожно с `docker-dns`**: изменение `daemon.json` триггерит `systemd restart docker`, кладёт все контейнеры на ~1 минуту. Если не хочешь автоматом:

```bash
# Записать файл, docker не рестартить (руками потом):
ansible-playbook -i inventory/hosts playbook.yml --tags docker-dns --skip-tags never
ssh root@nas 'systemctl restart docker'   # в удобное время
```

## SOCKS5 (роль socks5)

SOCKS5-прокси для мостов Matrix (telegram, whatsapp) обслуживается
ролью `socks5` на обеих сторонах (см. «Структура плейбуков» выше):

- **сервер** — на VPS: контейнер `socks5-proxy` (3proxy), тег
  `socks5-server`, включается `socks5_server_manage` в host_vars
  proxy-хоста — см. «Сервер на VPS» ниже;
- **туннель** — на NAS: юнит `matrix-socks5-tunnel.service`, тег
  `socks5-tunnel`, включается `socks5_tunnel_manage` в host_vars
  nas-хоста — см. «Туннель на NAS» ниже.

Мосты в matrix-docker-ansible-deploy ходят в
`socks5://...@172.21.0.1:44135` и привязаны к юниту через systemd
(`matrix_bridge_mautrix_*_systemd_required_services_list_custom:
[matrix-socks5-tunnel.service]` в host_vars matrix-плейбука) — туннель
поднимается раньше мостов и уносит их с собой при рестарте.

### Туннель на NAS (тег socks5-tunnel)

Единый SSH-туннель к SOCKS5-прокси на VPS (серверная половина роли —
контейнер `socks5-proxy`, см. «Сервер на VPS» ниже) для мостов Matrix.

Включение — в `inventory/host_vars/nas/vars.yml`:

```yaml
socks5_tunnel_manage: true
socks5_tunnel_vps_host: "proxy.lightnode.ru"   # имя из split-DNS роутера, указывает на VPS с прокси
```

Потом `just socks5-tunnel --ask-vault-pass`. При первом запуске роль:

- генерирует Ed25519-ключ `socks5_tunnel_key_path`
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
`socks5_tunnel_vps_host` известно только split-DNS роутера
(dnsmasq), публичные резолверы его не отдают. Настрой systemd-resolved
управляющей машины один раз — доменная зона `~lightnode.ru` ходит в
роутер, всё остальное остаётся на текущих резолверах (см. раздел
«Настройка управляющей машины» ниже). Авторизация ключа идёт по имени
`socks5_tunnel_vps_host` — без хардкода IP в переменных.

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
2. запусти плейбук (`just install-all --ask-vault-pass`) — серверная
   половина роли `socks5` (тег `socks5-server`) сама поставит на VPS
   Docker (если нет) и SOCKS5 с теми же кредами и портом 44135, удалит
   legacy-контейнер Amnezia, а туннельная половина (тег
   `socks5-tunnel`) переавторизует ключ туннеля в `authorized_keys`
   нового сервера — ноль ручных команд (см. «Сервер на VPS» выше);
3. туннель переподключается сам: keepalive (`ServerAliveInterval=30`,
   `CountMax=3`) замечает мёртвый сервер за ~90 секунд, `Restart=always`
   перезапускает юнит, ssh устанавливает новое соединение с новым IP
   (known_hosts матчится по имени, new host key принимается через
   `StrictHostKeyChecking=accept-new`). Хочешь мгновенно —
   `ssh root@nas.lan -p 49222 systemctl restart matrix-socks5-tunnel`.

Запись `tgp.lightnode.ru` устарела — можно удалить: telegram-мост больше
не использует mtproxy (MTProxy-контейнер остаётся только как прокси для
телефона, телефон ссылается на него tg://proxy-ссылкой по сырому IP —
DNS ему не нужен).

### Сервер на VPS (3proxy, тег socks5-server)

Плея `proxy_servers` в `playbook.yml` (идёт ПЕРЕД NAS-плеем — VPS
готов раньше, чем туннель поднимется) сама разворачивает SOCKS5 на
VPS. Что делает тег `socks5-server`:

- проверяет наличие Docker и, если его нет (свежий сервер), ставит
  `docker.io` через apt (Debian/Ubuntu) и включает сервис; на других
  дистрибутивах падает с понятной ошибкой;
- рендерит внутренний конфиг 3proxy из шаблона в
  `/opt/socks5-proxy/3proxy.cfg` (owner `65535:65535`, mode `0440` —
  образ chroot'ится под непривилегированным юзером; пароль — из
  vault-переменной `secret_socks5_server_password`);
- удаляет legacy-контейнер `amnezia-socks5proxy` (ручная настройка
  через Amnezia-приложение) — его порт конфликтует с нашим; файлы
  `/opt/amnezia/...` на хосте НЕ трогаются;
- поднимает контейнер `socks5-proxy` из stock-образа Docker Hub
  (`3proxy/3proxy:0.9.5`): порт публикуется ТОЛЬКО на
  `127.0.0.1:44135`, конфиг монтируется read-only,
  `--restart always`; при смене конфига контейнер рестартует сам;
- проводит приёмочные проверки: слушатель на loopback
  (`ss -tlnp sport = :44135`) и функциональный curl через
  `127.0.0.1:44135` с кредами из vault (ожидался HTTP 3xx).

Включение — в `inventory/host_vars/proxy/vars.yml`:

```yaml
socks5_server_manage: true
socks5_server_password: "{{ secret_socks5_server_password }}"
```

**⚠️ Пароль ДОЛЖЕН совпадать с паролем мостов в matrix-плейбуке**
(`secret_matrix_bridge_socks5_password` в host_vars
`matrix.lightnode.ru`) — иначе мосты через туннель не авторизуются.

**⚠️ Красеплой SOCKS5 через Amnezia-приложение теперь конфликтует**:
приложение пересоздаёт контейнер `amnezia-socks5proxy` с публикацией
`0.0.0.0:44135` — порт уже занят `socks5-proxy`, контейнер упадёт с
ошибкой bind. Восстановление — просто запусти плейбук снова: он
удалит чужой контейнер и вернёт свой (`socks5-proxy`). Разворачивать
SOCKS5 через приложение больше не нужно — плейбук делает это сам.

**⚠️ Порт публикуется только на `127.0.0.1`**: снаружи VPS (интернет,
сканеры) прокси недоступен в принципе — connection refused. Вход
возможен только через ssh-туннель с NAS (см. «Туннель на NAS») или
локально на самом VPS.

### Проверки SOCKS5 server

```bash
# На VPS: слушатель и контейнер
ss -tlnp sport = :44135
# должен быть LISTEN на 127.0.0.1:44135 (и только на нём)

docker ps --filter name=socks5-proxy
# должно быть Up; docker logs socks5-proxy — без ошибок

# Контейнер переживает рестарт:
docker restart socks5-proxy
# через несколько секунд — curl с кредами через 127.0.0.1:44135
# должен вернуть 3xx снова
```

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

# Снапшоты состояния UPS (tag nut-status, каждые 30 с):
journalctl -t nut-status

# SOCKS5 tunnel:
ss -tlnp sport = :44135
# должен быть LISTEN на 172.21.0.1:44135

systemctl status matrix-socks5-tunnel
# должно быть active (running); при рестартах смотри journalctl -u matrix-socks5-tunnel

# SOCKS5 server (на VPS) — см. раздел «Проверки SOCKS5 server»:
ss -tlnp sport = :44135
# на VPS должен быть LISTEN на 127.0.0.1:44135 (и только на нём)
```

## Переменные

Два слоя, чтобы плейбук можно было публиковать не спалив свою инфраструктуру:

- **`roles/nas-host/defaults/main.yml`** и
  **`roles/socks5/defaults/main.yml`** — безопасные общие дефолты
  (публичные DNS, generic bantime/maxretry, generic порт/имена
  контейнеров). Не содержат ничьих реальных доменов/IP/портов —
  коммитятся как есть в публичный nas-host репозиторий.
- **`inventory/hosts`** — адреса и порты SSH хостов `nas` и `proxy`
  (формат INI, как в mash-playbook/mdad).
- **`inventory/host_vars/nas/vars.yml`** — остальные реальные данные
  NAS (DNS, домены, fail2ban whitelist).
- **`inventory/host_vars/proxy/vars.yml`** — данные VPS с SOCKS5
  (пароль прокси за ansible-vault).

Оба живут в отдельном приватном git-репозитории `inventory/` (см.
«Использование» выше), в публичный nas-host не попадают.

Переменные (переопределяй в `inventory/host_vars/<host>/vars.yml` или
через `-e "имя=значение"`).

Роль `nas-host` (`roles/nas-host/defaults/main.yml`):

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
- `nas_fail2ban_manage` — включать fail2ban (по умолчанию `true`; выключай в host_vars хостов, где fail2ban с NAS-специфичными jail'ами не нужен)
- `nas_nut_manage` — включить мониторинг UPS через NUT (по умолчанию `false`)
- `nas_nut_ups_name` — имя UPS в `/etc/nut/ups.conf` (`cyberpower`; обращение `upsc <имя>@localhost`)
- `nas_nut_vendorid` / `nas_nut_productid` — USB VID:PID UPS (`0764`/`0501`)
- `nas_nut_pollinterval` — период быстрого цикла опроса драйвера, сек (`5`; CyberPower `0764:0501` отказывает быстрым USB-запросам — классовый баг, nut#3808)
- `nas_nut_pollonly` — только polling, без USB Interrupt In (`true`; снижает агрессивность опроса)
- `nas_nut_pollfreq` — период полного опроса всех переменных, сек (`30`; обычно несколько × `pollinterval`)
- `nas_nut_maxretry` — число попыток запуска драйвера до отказа (`3`; глобальная опция upsdrvctl, NUT 2.8.1 отвергает её внутри секции драйвера)
- `nas_nut_offdelay` / `nas_nut_ondelay` — задержка отключения/включения выходных розеток UPS при shutdown, сек (`120`/`180`; `ondelay` должен быть больше `offdelay`, иначе UPS не включится обратно)
- `nas_nut_upsmon_password` — пароль пользователя upsmon для upsd (в host_vars ссылается на `secret_nas_nut_upsmon_password` из ansible-vault, см. «Секреты» выше)
- `nas_nut_ntfy_url` — URL ntfy-топика для уведомлений о событиях UPS (пусто — не пушить, в journald пишется всегда)
- `nas_nut_ntfy_netrc_file` — путь к netrc с учёткой ntfy (по умолчанию `/root/.netrc`; файл рендерится тегом `nut` из шаблона `netrc.j2`)
- `nas_nut_ntfy_manage` — управлять netrc-файлом тегом `nut` (по умолчанию `true`; при `false` существующий файл не трогается)
- `nas_nut_ntfy_machine` / `nas_nut_ntfy_login` / `nas_nut_ntfy_password` — учётка ntfy для netrc (пароль в host_vars ссылается на `secret_nas_nut_ntfy_password` из ansible-vault, см. «Секреты» выше)

Роль `socks5` (`roles/socks5/defaults/main.yml`; каждая половина
включается своим флагом в host_vars соответствующего хоста):

- `socks5_server_manage` — включить самостоятельную развёртку SOCKS5 на VPS (по умолчанию `false`; играется на hosts: `proxy_servers`)
- `socks5_server_user` — учётка SOCKS5 (`proxy_user`; та же, на которую ссылаются мосты в matrix-плейбуке)
- `socks5_server_password` — пароль SOCKS5 (в host_vars ссылается на `secret_socks5_server_password` из ansible-vault; ДОЛЖЕН совпадать с `secret_matrix_bridge_socks5_password` в matrix-плейбуке, см. «Секреты» выше)
- `socks5_server_port` — порт SOCKS5 (`44135`; совпадает с портом туннеля на NAS)
- `socks5_server_bind_ip` — адрес публикации порта (`127.0.0.1` — ТОЛЬКО loopback, наружу прокси не торчит)
- `socks5_server_config_path` — путь к внутреннему конфигу 3proxy на хосте (`/opt/socks5-proxy/3proxy.cfg`)
- `socks5_server_container_name` — имя контейнера (`socks5-proxy`)
- `socks5_server_image` — образ 3proxy (`3proxy/3proxy:0.9.5`; при смене тега контейнер пересоздаётся)
- `socks5_server_dns` — upstream DNS для 3proxy (`1.1.1.1`, `8.8.8.8`)
- `socks5_server_legacy_container_name` — legacy-контейнер Amnezia (`amnezia-socks5proxy`; удаляется идемпотентно, файлы `/opt/amnezia` не трогаются)
- `socks5_tunnel_manage` — включить туннель к SOCKS5-прокси на VPS (по умолчанию `false`)
- `socks5_tunnel_vps_host` — VPS с прокси и SSH (имя из split-DNS роутера или IP; пусто — тег упадёт с понятной ошибкой)
- `socks5_tunnel_vps_user` / `socks5_tunnel_vps_ssh_port` — SSH-учётка и порт на VPS (`root`, `22`)
- `socks5_tunnel_local_address` — локальный адрес слушателя (`172.21.0.1` — Docker bridge gateway)
- `socks5_tunnel_local_port` — локальный порт слушателя (`44135`)
- `socks5_tunnel_target` — SOCKS5-эндпоинт на VPS, куда форвардит туннель (`127.0.0.1:44135`)
- `socks5_tunnel_key_path` — путь к SSH-ключу туннеля (`/root/.ssh/id_ed25519_socks5_tunnel`)
- `socks5_tunnel_unit_name` — имя systemd-юнита (`matrix-socks5-tunnel.service`; на это имя ссылаются мосты в matrix-плейбуке)
- `socks5_tunnel_legacy_unit_path` — ручной юнит для миграции (`/etc/systemd/system/amnezia-socks5-tunnel.service`; останавливается и удаляется при первом запуске)

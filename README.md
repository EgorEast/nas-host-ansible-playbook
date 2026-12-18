# nas-host

Ansible-плейбук для хостовых настроек NAS и VPS с SOCKS5-прокси.
MASH/MDAD ставят Docker-контейнеры, но не трогают уровень ОС. Две роли:

- **`nas-host`** — уровень ОС на NAS: Docker daemon, sysctl,
  `/etc/hosts`, fallback DNS, fail2ban, UPS (NUT).
- **`socks5`** — SOCKS5 на обеих сторонах: серверная половина (контейнер
  3proxy на свежем VPS; сейчас на всех трёх VPS выключена — там вручную
  настроен AmneziaVPN SOCKS5 на `127.0.0.1:44135`), guard порта SOCKS5
  на VPS (iptables в `DOCKER-USER`: только loopback/docker-сети + whitelist
  из host_vars), самолечащиеся SSH-туннели с NAS (по одному на VPS) и
  mihomo-failover (`socks5-failover`: туннели → `DIRECT`) как единая
  точка входа для мостов Matrix и dockerd. Плейбук вешает роль на оба
  плея, на каждом хосте выполняется только включённая флагом половина
  (`socks5_server_manage` / `socks5_guard_manage` /
  `socks5_tunnel_manage` / `socks5_mihomo_manage`). Подробности — в
  разделе «SOCKS5 (роль socks5)».

## Структура плейбуков

В `playbook.yml` два плея, VPS идёт первым — серверы готовы раньше, чем
туннели на NAS поднимутся:

1. **VPS (`proxy_servers`)** — роль `socks5`, серверная половина:
   Docker (если его нет), конфиг 3proxy, контейнер `socks5-proxy`
   (порт публикуется только на loopback), удаление legacy
   amnezia-контейнера, а также guard порта SOCKS5 (iptables
   `DOCKER-USER`, тег `socks5-guard`). Хостов в группе несколько
   (`socks5-1`, `socks5-2`, `socks5-3`) — пароль общий (берётся из
   host_vars VPS-хостов). Сейчас на всех трёх VPS серверная половина
   выключена (`socks5_server_manage: false`, `socks5_guard_manage: true`):
   SOCKS5 на `127.0.0.1:44135` настроен вручную через AmneziaVPN, роль
   держит guard и поднимает к ним туннели с NAS.
2. **NAS (`nas_servers`)** — роль `nas-host` (уровень ОС) + роль
   `socks5`: ssh-туннели `matrix-socks5-tunnel@<vps>.service` на каждый
   хост `proxy_servers`, compat-алиас `matrix-socks5-tunnel.service` (на
   это имя ссылаются мосты) и `mihomo.service` (fallback + слушатели
   44135 для мостов и 7890 для dockerd).

Обе половины роли `socks5` по умолчанию выключены (`socks5_server_manage`
/ `socks5_guard_manage` / `socks5_tunnel_manage` /
`socks5_mihomo_manage: false`) и включаются в host_vars соответствующего
хоста — на каждом хосте выполняется только включённая.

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
в host_vars **каждого VPS-хоста** (`inventory/host_vars/socks5-N/vars.yml`
— у `socks5-1`, `socks5-2`, `socks5-3` и любого нового свой). Он ДОЛЖЕН совпадать с
паролем мостов в matrix-плейбуке (`secret_matrix_bridge_socks5_password`)
— иначе мосты через mihomo не авторизуются. На NAS mihomo берёт пароль
из hostvars хостов `proxy_servers` (все VPS должны иметь одинаковый
пароль — роль упадёт с понятной ошибкой, если они разойдутся).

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
ansible-playbook -i inventory/hosts playbook.yml --tags socks5-mihomo
ansible-playbook -i inventory/hosts playbook.yml --tags socks5-server
ansible-playbook -i inventory/hosts playbook.yml --tags socks5-guard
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
just socks5-mihomo
just socks5-server
just socks5-guard
just socks5              # вся роль: сервер и guard на VPS + туннели и mihomo на NAS
# extra_args пробрасываются как есть, например:
just nut --ask-vault-pass
just socks5-tunnel --ask-vault-pass
just socks5-mihomo --ask-vault-pass
just socks5-server --ask-vault-pass
just socks5-guard --ask-vault-pass
just socks5 --ask-vault-pass
```

**⚠️ Осторожно с `docker-dns`**: изменение `daemon.json` триггерит `systemd restart docker`, кладёт все контейнеры на ~1 минуту. Если не хочешь автоматом:

```bash
# Записать файл, docker не рестартить (руками потом):
ansible-playbook -i inventory/hosts playbook.yml --tags docker-dns --skip-tags never
ssh root@nas 'systemctl restart docker'   # в удобное время
```

## SOCKS5 (роль socks5)

SOCKS5-прокси для мостов Matrix (telegram, whatsapp) и docker pull
обслуживается ролью `socks5` на обеих сторонах (см. «Структура плейбуков»
выше). Архитектура — цепочка с failover:

```
мосты Matrix (172.21.0.1:44135, SOCKS5 + пароль) ─┐
dockerd/containerd (127.0.0.1:7890, HTTP, без кредов) ─┤
                                                      ▼
                                       mihomo (NAS), fallback-группа socks5-failover
                                                      │  порядок: socks5-1 → socks5-2 → … → DIRECT
                         ┌────────────────────────────┼────────────────────────────┐
                         ▼                            ▼                            ▼
        ssh-туннель 127.0.0.1:45101      ssh-туннель 127.0.0.1:45102        (если все мертвы)
        matrix-socks5-tunnel@socks5-1    matrix-socks5-tunnel@socks5-2          DIRECT
                         ▼                            ▼
        VPS socks5-1 127.0.0.1:44135      VPS socks5-2 127.0.0.1:44135
        (AmneziaVPN SOCKS5)               (AmneziaVPN SOCKS5)
```

- **сервер** — на VPS из группы `proxy_servers`: сейчас на всех трёх
  (`socks5-1`, `socks5-2`, `socks5-3`) SOCKS5 настроен вручную через
  AmneziaVPN и слушает `127.0.0.1:44135`, серверная половина роли
  выключена (`socks5_server_manage: false`). Для свежего VPS она умеет
  ставить свой контейнер `socks5-proxy` (3proxy), тег `socks5-server`,
  `socks5_server_manage: true` — см. «Сервер на VPS»;
- **туннели** — на NAS: по одному systemd-инстансу
  `matrix-socks5-tunnel@<inventory_hostname>.service` на каждый хост
  группы `proxy_servers`, тег `socks5-tunnel`, включается
  `socks5_tunnel_manage` — см. «Туннели и mihomo на NAS»;
- **mihomo** — на NAS: единая точка входа с fallback-группой, тег
  `socks5-mihomo`, включается `socks5_mihomo_manage` — там же;
- **guard порта** — на VPS: iptables в `DOCKER-USER`, пускает к
  TCP/44135 только loopback/docker-сети + whitelist из host_vars, тег
  `socks5-guard`, включается `socks5_guard_manage` — см. «Guard порта
  SOCKS5 на VPS».

Имена VPS нейтральные: `socks5-1`, `socks5-2`, … (`ansible_host` —
`socks5-N.lightnode.ru` из split-DNS роутера). `proxy.lightnode.ru`
больше не используется: у каждого сервера своё имя, а переключение между
ними делает mihomo, а не смена DNS-записи.

Мосты в matrix-docker-ansible-deploy ходят в
`socks5h://proxy_user:<пароль>@172.21.0.1:44135` и привязаны к юниту
`matrix-socks5-tunnel.service` через systemd
(`matrix_bridge_mautrix_*_systemd_required_services_list_custom:
[matrix-socks5-tunnel.service]` в host_vars matrix-плейбука). Имя юнита
сохранено (compat-алиас, см. ниже), пароль и URL мостов не меняются —
matrix-плейбук трогать не нужно. UFW на NAS пускает
`172.21.0.0/16` к порту 44135.

### Туннели и mihomo на NAS (теги socks5-tunnel / socks5-mihomo)

Включение — в `inventory/host_vars/nas/vars.yml`:

```yaml
socks5_tunnel_manage: true
socks5_mihomo_manage: true
```

Список VPS берётся из группы `[proxy_servers]` в `inventory/hosts`
(адрес/порт/юзер SSH — из `ansible_host`/`ansible_port`/`ansible_user`
каждого хоста; `socks5_tunnel_vps_host` удалена). Туннель i (0-based)
слушает только `127.0.0.1:{{ socks5_tunnel_backend_base_port + i }}`
(45101, 45102, …) — его единственный потребитель локальный mihomo.

Что делает тег `socks5-tunnel`:

- генерирует один Ed25519-ключ `socks5_tunnel_key_path`
  (`/root/.ssh/id_ed25519_socks5_tunnel`), если его ещё нет; существующий
  переиспользуется как есть;
- читает публичную часть ключа и добавляет её на КАЖДЫЙ VPS группы в
  `~/.ssh/authorized_keys` с опциями `restrict,port-forwarding` (ключ
  годится только на форвардинг портов, команды по нему выполнить нельзя).
  Шаг идёт РАНЬШЕ любых изменений на NAS: битый DNS/SSH любого VPS валит
  прогон до того, как будет тронут текущий туннель;
- добавляет/проверяет правило `ufw allow from 172.21.0.0/16 to any port
  44135 proto tcp comment 'matrix-socks5-tunnel'` (теперь это слушатель
  mihomo, через который ходят мосты; если ufw не установлен — пропуск);
- останавливает/выключает/удаляет ручной юнит
  `amnezia-socks5-tunnel.service`, если был;
- на месте старого единого `matrix-socks5-tunnel.service` (ssh с
  `-L 172.21.0.1:44135`) ставит **compat-алиас**: `Type=oneshot`,
  `RemainAfterExit=yes`, без `ExecStart`, `Requires=mihomo.service` —
  имя нужно мостам в matrix-плейбуке, реальную работу делают инстансы
  туннелей + mihomo. Старый ssh-юнит останавливается до перезаписи,
  чтобы освободить порт 44135;
- рендерит `/etc/matrix-socks5-tunnel/<vps>.env` (0600, каталог 0700) на
  каждый VPS и шаблонный юнит `matrix-socks5-tunnel@.service`
  (`Restart=always`, `RestartSec=10`, keepalive `ServerAliveInterval=30`
  `CountMax=3`, `StrictHostKeyChecking=accept-new`); включает и
  стартует каждый инстанс, а инстансы VPS, убранных из `proxy_servers`,
  останавливает/выключает и чистит их env-файлы;
- ждёт `systemctl is-active` и слушатель на `127.0.0.1:<порт>` каждого
  инстанса.

Что делает тег `socks5-mihomo`:

- проверяет версию бинарника `/usr/local/bin/mihomo`; если его нет или
  версия не `socks5_mihomo_version` (`v1.19.35`) — скачивает релиз
  `mihomo-linux-amd64-<версия>.gz` с GitHub, распаковывает и атомарно
  подменяет бинарник (при ошибке скачивания падает с инструкцией для
  ручного скачивания, а не продолжает молча);
- рендерит `/etc/mihomo/config.yaml` (0600, каталог 0700, `no_log` —
  внутри пароль), см. «Конфиг mihomo» ниже;
- ставит юнит `mihomo.service` (`Type=simple`, `ExecStart=<бинарник> -d
  /etc/mihomo`, `Restart=on-failure`, `RestartSec=5`,
  `After=network-online.target docker.service`), валидирует конфиг
  `mihomo -t` ДО рестарта, включает/стартует (или рестартует при
  изменении конфига/юнита/бинарника) и запускает compat-алиас
  `matrix-socks5-tunnel.service`;
- кладёт под управление роли drop-in'ы
  `/etc/systemd/system/{docker,containerd}.service.d/http-proxy.conf`:
  `HTTP_PROXY`/`HTTPS_PROXY=http://127.0.0.1:7890`, `NO_PROXY` — локалка
  и приватные сети; без `After`/`Wants=mihomo.service` (иначе цикл с
  `mihomo.service`, у которого `After=docker.service`);
- при изменении drop-in'ов делает `daemon-reload` и **последовательный**
  рестарт: сначала `containerd`, потом `docker`;
- рендерит в `config.yaml` внешний контроллер mihomo
  (`external-controller: 0.0.0.0:9090`, `secret: <vault-секрет>`) и
  веб-панель metacubexd (`external-ui: ui`,
  `external-ui-url: .../metacubexd/releases/latest/download/compressed-dist.tgz`
  — mihomo сам скачивает и распаковывает её в `/etc/mihomo/ui`);
- при активном ufw пускает к порту 9090 только docker-подсети
  (`172.16.0.0/12` — оттуда ходит Traefik) и LAN-источники из
  `socks5_mihomo_controller_ufw_allow_sources_custom` (в host_vars NAS
  это `192.168.8.0/24`); остальное режется default-deny;
- проверяет `systemctl is-active mihomo`, слушатели
  `127.0.0.1:7890`, `172.21.0.1:44135` и контроллер `:9090`, а также
  функционально: HTTP-прокси dockerd отвечает без пароля,
  SOCKS5-слушатель мостов отвечает с кредами и не пропускает соединения
  без авторизации, API контроллера отвечает с Bearer-секретом и отдаёт
  401 без него.

**Порядок загрузки:** `docker` → `mihomo` (`After=docker.service`) →
юниты мостов (`Require` compat-алиас → `Requires=mihomo.service`).
Пока mihomo не стартовал, docker не может тянуть образы, но загрузка не
зависает (цикла зависимостей нет).

**⚠️ Не перезапускай containerd и docker одной командой**:
`systemctl restart containerd docker` на этом хосте (systemd 257) вешает
multi-queue рестарт в дедлок. Только раздельно:
`systemctl restart containerd && systemctl restart docker`. Роль делает
именно так (два отдельных handler'а подряд).

**⚠️ Первая миграция перезапускает docker/containerd**: ручные drop-in'ы
(с `After=mihomo.service`) отличаются от рольных, поэтому первый прогон
`just socks5-mihomo` перезапишет их и перезапустит containerd и docker
(контейнеры кратковременно встанут). Дальше шаблон стабилен — рестартов
нет. Конфиг `config.yaml` тоже перезаписывается (mode 600), старый
ручной конфиг заменится.

### Конфиг mihomo

`/etc/mihomo/config.yaml` (пароль — из hostvars VPS-хостов):

```yaml
mixed-port: 7890                 # HTTP+SOCKS на 127.0.0.1 (dockerd, без пароля)
bind-address: 127.0.0.1
allow-lan: false
ipv6: false
mode: rule
log-level: warning
external-controller: 0.0.0.0:9090   # HTTP API + веб-панель (см. ниже)
secret: "<vault-секрет>"             # Authorization: Bearer <secret>
external-ui: "ui"                    # каталог /etc/mihomo/ui (metacubexd)
external-ui-url: "https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz"
listeners:
  - name: matrix-bridges
    type: socks
    listen: 172.21.0.1            # Docker bridge gateway
    port: 44135
    users:                        # собственные креды слушателя (мосты)
      - username: "proxy_user"
        password: "<пароль>"
proxies:                         # по одному на VPS, имя = inventory hostname
  - name: socks5-1
    type: socks5
    server: 127.0.0.1
    port: 45101                  # socks5_tunnel_backend_base_port + индекс
    username: "proxy_user"
    password: "<пароль>"
proxy-groups:
  - name: socks5-failover
    type: fallback
    proxies: [socks5-1, DIRECT]  # туннели по порядку списка, DIRECT последним
    url: https://cp.cloudflare.com/generate_204
    interval: 30
rules:
  - MATCH,socks5-failover
```

Схема проверена по документации и исходникам mihomo v1.19.35
(`wiki.metacubex.one/en/config/inbound/listeners/socks/`, `docs/config.yaml`):
`listeners[].users` (username/password) задаёт креды конкретного
socks-слушателя и игнорирует глобальный `authentication`, поэтому
глобальную авторизацию не включаем — mixed-port на loopback остаётся
без пароля (dockerd), а SOCKS5-слушатель мостов требует креды всегда.
Docker-порт отдаёт `mixed-port` (отдельный listener на 7890 был бы
конфликтом bind'а того же порта); `listen: 172.21.0.1` у listener'а
работает независимо от `allow-lan` (тот управляет только
`port`/`socks-port`/`mixed-port`).

### Веб-панель mihomo (metacubexd) и Traefik/Authentik

mihomo отдаёт HTTP-API и веб-панель **metacubexd** на
`0.0.0.0:9090` (`socks5_mihomo_controller_*`, `socks5_mihomo_external_ui*`):

- `socks5_mihomo_controller_enabled: true`;
- `socks5_mihomo_controller_address: "0.0.0.0"` — Traefik-контейнер ходит
  к хосту по LAN-IP NAS (`192.168.8.180`), поэтому loopback-bind не
  подходит; `0.0.0.0` не ломается при смене LAN-IP;
- `socks5_mihomo_controller_port: 9090`;
- `socks5_mihomo_controller_secret: "{{ secret_socks5_mihomo_controller_secret }}"`
  — секрет `Authorization: Bearer` из vault
  (`inventory/host_vars/nas/vars.yml`);
- `socks5_mihomo_external_ui: "ui"` и `socks5_mihomo_external_ui_url`
  (metacubexd `compressed-dist.tgz`; mihomo распаковывает его в
  `/etc/mihomo/ui`, панель — `http://<host>:9090/ui/`).

**Файрвол.** NAS за домашним роутером (порт 9090 наружу не
пробрасывается), но ufw на NAS активен, поэтому роль добавляет правила
только для docker-подсети (Traefik; дефолт
`socks5_mihomo_controller_ufw_allow_sources_default: ["172.16.0.0/12"]`)
и LAN (`socks5_mihomo_controller_ufw_allow_sources_custom: ["192.168.8.0/24"]`
в host_vars NAS). При выключенном/отсутствующем ufw правила не трогаются.

**Traefik (mdad, playbook-managed-traefik).** Штатная точка расширения
mdad — `traefik_configuration_extension_yaml` (включить file-provider на
каталог `/config/` с `watch: true`) и `aux_file_definitions` (положить
динамический конфиг в `{{ traefik_config_dir_path }}/mihomo.yml`, т.е.
`/matrix/traefik/config/mihomo.yml`; `matrix-traefik` монтирует
`/matrix/traefik/config` → `/config` read-only). В `inventory/` mdad эти
переменные не вносились (только чтение); живой NAS настроен под этот
сценарий, а для декларативного сохранения добавь в
`inventory/host_vars/matrix.lightnode.ru/vars.yml` mdad:

```yaml
traefik_configuration_extension_yaml: |
  providers:
    file:
      directory: /config/
      watch: true
      filename: ""

aux_file_definitions:
  - dest: "{{ traefik_config_dir_path }}/mihomo.yml"
    content: |
      http:
        middlewares:
          mihomo-auth:
            forwardAuth:
              address: http://mash-authentik-server:9000/outpost.goauthentik.io/auth/traefik
              trustForwardHeader: true
              authResponseHeaders:
                - X-authentik-username
                - X-authentik-groups
                - X-authentik-email
                - X-authentik-name
                - X-authentik-jwt
        routers:
          mihomo-authentik-outpost:
            rule: 'Host(`mihomo.lightnode.ru`) && PathPrefix(`/outpost.goauthentik.io`)'
            entryPoints: [web-secure]
            priority: 1500
            service: mihomo-authentik-outpost
            tls:
              certResolver: default
          mihomo:
            rule: 'Host(`mihomo.lightnode.ru`)'
            entryPoints: [web-secure]
            priority: 1000
            service: mihomo-controller
            # Включить после создания Proxy Provider в Authentik UI:
            # middlewares: [mihomo-auth]
            tls:
              certResolver: default
        services:
          mihomo-controller:
            loadBalancer:
              servers:
                - url: "http://192.168.8.180:9090"
          mihomo-authentik-outpost:
            loadBalancer:
              servers:
                - url: "http://mash-authentik-server:9000"
```

Пояснения:

- **Outpost Authentik**: отдельного контейнера-outpost на NAS нет;
  встроенный outpost работает внутри `mash-authentik-server` (сеть
  `traefik`, DNS-имя `mash-authentik-server`, порт 9000). Существующие
  forward-auth сервисы (searxng, libretranslate, syncthing) используют
  ровно этот URL — `http://mash-authentik-server:9000/outpost.goauthentik.io/auth/traefik`.
- **Роутер `mihomo-authentik-outpost`** (приоритет 1500) отдаёт
  `/outpost.goauthentik.io/*` на `mihomo.lightnode.ru` в
  `mash-authentik-server:9000` — нужен для OAuth-callback'а Authentik.
- **Middleware `mihomo-auth`** определён, но в роутере `mihomo`
  **закомментирован**: Proxy Provider для `mihomo.lightnode.ru` в
  Authentik ещё не создан, а без него outpost отвечает 404 (fail-closed).
  После создания провайдера раскомментируй `middlewares` в
  `/matrix/traefik/config/mihomo.yml` (и в `aux_file_definitions`
  mdad) — file-provider подхватит изменение сам, без рестарта.
- **Сертификат**: `certResolver: default` (тот же ACME-резолвер mdad).
  Пока в DNS нет `mihomo.lightnode.ru`, Traefik отдаёт для SNI
  self-signed default-сертификат и ACME ругается NXDOMAIN — это
  ожидаемо до добавления DNS.
- **DNS**: добавить в OpenWrt Hosts (split-DNS `lightnode.ru`) запись
  `mihomo.lightnode.ru` → `192.168.8.180` (и/или публичную A-запись,
  если она нужна для ACME HTTP-01, как у остальных сервисов).

#### Чек-лист Authentik UI (создаёт пользователь)

1. **Admin interface → Applications → Providers → Create →
   Proxy Provider**. Укажи:
   - Name: `mihomo` (slug сгенерируется или `mihomo`);
   - Authorization flow: стандартный (например,
     `default-authentication-flow`);
   - Mode: **Forward auth (single application)**;
   - External host: `https://mihomo.lightnode.ru` (схема https
     обязательна);
   - Internal host: не заполнять (forward-auth режим);
   - Cookie domain: пусто; подпись/сертификат — не нужны.
2. **Applications → Create**:
   - Name: `Mihomo`; Slug: `mihomo`;
   - Provider: выбрать созданный `mihomo`;
   - при желании ограничить доступ — назначить группу/policy на
     application (иначе войти сможет любой аутентифицированный
     пользователь Authentik).
3. **Applications → Outposts → `authentik Embedded Outpost` (embedded)**:
   убедиться, что провайдер `mihomo` выбран в списке провайдеров
   (в свежих версиях Authentik forward-auth провайдеры подключаются к
   embedded-outpost автоматически; если чекбокс есть — отметить и
   сохранить).
4. Проверить, что outpost отвечает для нового хоста:
   `curl -ksS -o /dev/null -w '%{http_code}\n' --resolve mihomo.lightnode.ru:443:192.168.8.180 https://mihomo.lightnode.ru/outpost.goauthentik.io/ping`
   → `204`; без входа запрос к `https://mihomo.lightnode.ru/ui/` должен
   отдавать `302` на `https://auth.lightnode.ru/...` (после включения
   middleware). Если middleware ещё закомментирован — раскомментировать
   `middlewares: [mihomo-auth]` в `/matrix/traefik/config/mihomo.yml`
   (Traefik перечитает файл сам).

**Проверки (без вывода секрета):**

```bash
# на NAS: API отвечает с секретом и 401 без него
secret=$(sed -n 's/^secret: "\(.*\)"$/\1/p' /etc/mihomo/config.yaml)
curl -sS -H "Authorization: Bearer $secret" http://127.0.0.1:9090/version
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9090/version   # 401
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9090/ui/        # 200
unset secret

# из Traefik-контейнера (LAN-IP NAS):
docker exec matrix-traefik wget -q -S -O /dev/null http://192.168.8.180:9090/ui/

# через Traefik (pre-DNS, Host/SNI через --resolve на 127.0.0.1):
curl -ksS -o /dev/null -w '%{http_code}\n' \
  --resolve mihomo.lightnode.ru:443:127.0.0.1 https://mihomo.lightnode.ru/ui/
```

### Добавление VPS и поведение при сбоях (rotation)

- **Один VPS в `[proxy_servers]`:** пока он жив — трафик идёт через него;
  умер — fallback-группа уходит на `DIRECT` (прямой выход NAS), ошибок
  нет.
- **Несколько VPS:** порядок в группе = приоритет. mihomo health-check'ит
  `https://cp.cloudflare.com/generate_204` каждые 30 с и берёт первый
  живой по порядку; все мертвы — `DIRECT`; восстановился более
  приоритетный — возвращается на него. Отдельной «ротации» нет:
  добавление/удаление сервера — это просто правка списка.
- **Добавить сервер `socks5-N`:**
  1. строка в `inventory/hosts`: `socks5-N ansible_host=socks5-N.lightnode.ru ansible_user=root ansible_port=22`
     (порядок строк в `[proxy_servers]` = приоритет failover: первый живой
     сверху; имя хоста должно совпадать с записью в OpenWrt Hosts);
  2. `inventory/host_vars/socks5-N/vars.yml` с
     `socks5_server_password: "{{ secret_socks5_server_password }}"`
     (тот же пароль, что у мостов, плюс `secret_socks5_server_password`
     за vault — обязателен на каждом VPS, иначе mihomo не соберёт конфиг);
  3. запись `socks5-N.lightnode.ru` в OpenWrt Hosts (dnsmasq);
  4. серверная половина выбирается по состоянию VPS. Сейчас все три
     существующих VPS (`socks5-1`, `socks5-2`, `socks5-3`) идут по второму
     варианту — AmneziaVPN:
     - **свежий сервер** — `socks5_server_manage: true`: роль сама поставит
       Docker (если нет), конфиг 3proxy и контейнер `socks5-proxy` на
       `127.0.0.1:44135` (при необходимости удалит контейнер Amnezia
       `amnezia-socks5proxy`);
     - **уже работающий SOCKS5 (AmneziaVPN)** — `socks5_server_manage: false`:
       роль серверную половину не трогает, только туннель и mihomo.
       SOCKS5 должен слушать `127.0.0.1:44135` с общими кредами
       `proxy_user`/пароль; включать `true` на таком хосте нельзя —
       роль снесёт контейнер Amnezia и поставит свой 3proxy (только
       после осознанного перепровижининга сервера с нуля);
  5. `just socks5 --ask-vault-pass` — серверная половина (где включена)
     поднимет 3proxy, туннельная авторизует ключ и добавит инстанс
     `matrix-socks5-tunnel@socks5-N`, mihomo перегенерирует конфиг с новым
     прокси в fallback-группе (порядок прокси = порядок в `[proxy_servers]`).
- **Удалить сервер:** убрать строку из `[proxy_servers]` и запустить
  плейбук — роль остановит/выключит инстанс и удалит его env-файл.

### Настройка управляющей машины (один раз)

Управляющая машина резолвит зону `lightnode.ru` через роутер, не делая
его глобальным резолвером — `/etc/systemd/resolved.conf.d/router-dns.conf`:

```ini
[Resolve]
DNS=192.168.8.1
Domains=~lightnode.ru
```

`systemctl restart systemd-resolved` и проверка: `resolvectl query
socks5-1.lightnode.ru` отдаёт адрес, `resolvectl query ya.ru` продолжает
резолвиться через публичные резолверы.

**⚠️ Авторизация ключа выполняется на управляющей машине** (машина, с
которой запускается ansible), а не на NAS: ключ туннеля ограничен
`restrict,port-forwarding` и выполнить команду не может, а root на NAS
рабочего ключа к VPS не имеет. Нужен обычный SSH-доступ с управляющей
машины на каждый VPS под своим админским ключом (`ssh root@socks5-N.lightnode.ru`
работает без пароля) — иначе шаг упадёт с `Permission denied`.

### Сервер на VPS (3proxy, тег socks5-server)

Плея `proxy_servers` в `playbook.yml` (идёт ПЕРЕД NAS-плеем — VPS
готовы раньше, чем туннели поднимутся) сама разворачивает SOCKS5 на
каждом VPS группы. Что делает тег `socks5-server`:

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

Включение — в `inventory/host_vars/socks5-N/vars.yml` каждого VPS. Сейчас
на всех трёх (`socks5-1`, `socks5-2`, `socks5-3`) стоит AmneziaVPN и
серверная половина роли выключена:

```yaml
socks5_server_manage: false  # true — только для свежего VPS без Amnezia
socks5_server_password: "{{ secret_socks5_server_password }}"
```

**⚠️ Пароль ДОЛЖЕН совпадать с паролем мостов в matrix-плейбуке**
(`secret_matrix_bridge_socks5_password` в host_vars
`matrix.lightnode.ru`) — иначе мосты через mihomo не авторизуются.
На всех VPS группы `proxy_servers` пароль должен быть одинаковым:
mihomo берёт его из hostvars хостов группы.

**⚠️ Красеплой SOCKS5 через Amnezia-приложение конфликтует с рольным
3proxy**: если `socks5_server_manage: true`, приложение пересоздаёт
контейнер `amnezia-socks5proxy` с публикацией `0.0.0.0:44135` — порт уже
занят `socks5-proxy`, контейнер упадёт с ошибкой bind. Восстановление —
запустить плейбук снова: он удалит чужой контейнер и вернёт свой
(`socks5-proxy`). На существующих VPS (`socks5-1`, `socks5-2`,
`socks5-3`) наоборот: серверная половина выключена, а Amnezia-контейнер
`amnezia-socks5proxy` занимает `127.0.0.1:44135` — роль его не трогает.

**⚠️ Порт публикуется только на `127.0.0.1`**: снаружи VPS (интернет,
сканеры) прокси недоступен в принципе — connection refused. Вход
возможен только через ssh-туннель с NAS (см. «Туннели и mihomo на NAS»)
или локально на самом VPS.

### Guard порта SOCKS5 на VPS (тег socks5-guard)

Amnezia-контейнер публикует SOCKS5 на `0.0.0.0:44135`, поэтому порт
виден снаружи. Guard ставит правила iptables в цепочку `DOCKER-USER`
(Docker пропускает `FORWARD` через неё первой — внешний трафик к
опубликованному порту отсекается до `DOCKER`-цепочки) и применяет их
oneshot-юнитом `socks5-guard.service` (`After=docker.service
network-online.target`, `RemainAfterExit=yes`) через идемпотентный
скрипт `/usr/local/sbin/socks5-guard.sh`:

- `RELATED,ESTABLISHED` — `ACCEPT` (живые соединения не рвутся);
- `ACCEPT` на TCP/44135 из каждого источника
  `socks5_guard_allow_sources_default` (`127.0.0.0/8` — локальная нога
  `docker-proxy`/туннель, `172.16.0.0/12` — docker-сети) и
  `socks5_guard_allow_sources_custom` (per-host whitelist из host_vars);
- `DROP` всего остального на TCP/44135;
- `RETURN` в конце цепочки.

Включение — в `inventory/host_vars/socks5-N/vars.yml` каждого VPS:

```yaml
socks5_guard_manage: true
socks5_guard_allow_sources_custom:
  - "95.139.92.86/32"   # статический домашний IP (прямой доступ к SOCKS5)
```

Без `socks5_guard_manage` guard на хосте не трогается; пустой итоговый
`socks5_guard_allow_sources` валит прогон с ошибкой (иначе guard закрыл
бы доступ и локальному docker-proxy, и туннелю с NAS). При изменении
скрипта или юнита роль делает `daemon-reload` и рестартует oneshot —
правила переприменяются идемпотентно (`iptables -C ... || iptables -I
...`). Порт и пути настраиваются `socks5_guard_port`
(`44135`), `socks5_guard_script_path`
(`/usr/local/sbin/socks5-guard.sh`), `socks5_guard_unit_name`
(`socks5-guard.service`).

**IPv6:** отдельный блок включается только если у хоста есть глобальный
IPv6 (`ip -6 addr show scope global` непуст). Тогда те же правила
ставятся в `ip6tables` (`DOCKER-USER` + переход из `FORWARD`) с
разрешением `::1/128` и `fc00::/7` и `DROP` остального на порт;
отдельного whitelist для IPv6 нет. Сейчас глобального IPv6 на VPS нет —
блок не срабатывает.

**Удаление вручную:**

```bash
systemctl disable --now socks5-guard.service
iptables -F DOCKER-USER && iptables -A DOCKER-USER -j RETURN
ip6tables -F DOCKER-USER && ip6tables -A DOCKER-USER -j RETURN  # если создавались v6-правила
rm -f /etc/systemd/system/socks5-guard.service /usr/local/sbin/socks5-guard.sh
systemctl daemon-reload
```

Проверка: `iptables -S DOCKER-USER` содержит `ACCEPT` для whitelist'а и
`-p tcp -m tcp --dport 44135 -j DROP`, `systemctl is-active
socks5-guard.service` — `active`, `systemctl is-enabled` — `enabled`.
Снаружи порт 44135 должен быть недоступен с неразрешённых адресов
(connect блокируется/таймаутится) и отвечать с разрешённых.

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
`journalctl -u matrix-socks5-tunnel@socks5-1` (лечится правкой записи),
а не локап NAS. При этом mihomo health-check'ом уведёт трафик на
следующий VPS или DIRECT.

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

# SOCKS5 tunnels (инстансы по одному на VPS):
ss -tlnp | grep -E '127\.0\.0\.1:4510[0-9]'
# LISTEN на 127.0.0.1:45101 (socks5-1), 45102 (socks5-2), ...
systemctl status 'matrix-socks5-tunnel@*'
# все инстансы active (running); логи — journalctl -u matrix-socks5-tunnel@socks5-1

# mihomo (NAS): слушатели для мостов и dockerd + active:
ss -tlnp sport = :44135
# LISTEN на 172.21.0.1:44135 (SOCKS5 для мостов, с паролем)
ss -tlnp sport = :7890
# LISTEN на 127.0.0.1:7890 (HTTP для dockerd, без пароля)
ss -tlnp sport = :9090
# LISTEN на *:9090 (контроллер mihomo + metacubexd, за ufw и Traefik)
systemctl status mihomo
# active (running); лог — journalctl -u mihomo

# compat-алиас (на него ссылаются мосты в matrix-плейбуке):
systemctl status matrix-socks5-tunnel
# active (exited), Requires=mihomo.service

# Функциональная проверка через мостовой порт (с кредами):
curl -sS --socks5-hostname "proxy_user:<пароль>@172.21.0.1:44135" \
  https://cp.cloudflare.com/generate_204 -o /dev/null -w '%{http_code}\n'
# 204; без кредов — отказ авторизации (curl завершится ошибкой, не 2xx/3xx)

# HTTP-прокси для dockerd без пароля:
curl -sS --proxy http://127.0.0.1:7890 \
  https://cp.cloudflare.com/generate_204 -o /dev/null -w '%{http_code}\n'
# 204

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
- **`inventory/hosts`** — адреса и порты SSH хостов `nas` и
  `socks5-1`, `socks5-2`, … (группа `[proxy_servers]`, формат INI, как в
  mash-playbook/mdad).
- **`inventory/host_vars/nas/vars.yml`** — остальные реальные данные
  NAS (DNS, домены, fail2ban whitelist).
- **`inventory/host_vars/socks5-N/vars.yml`** — данные каждого VPS с
  SOCKS5 (пароль прокси за ansible-vault, один и тот же на всех).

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
- `socks5_tunnel_manage` — включить ssh-туннели ко ВСЕМ VPS из группы `proxy_servers` (по умолчанию `false`; на NAS)
- `socks5_tunnel_backend_base_port` — базовый локальный порт туннелей (`45101`; тунель i слушает `127.0.0.1:<base + i>`, потребитель — mihomo)
- `socks5_tunnel_local_address` — локальный адрес слушателей туннелей (`127.0.0.1` — только loopback)
- `socks5_tunnel_vps_user` / `socks5_tunnel_vps_ssh_port` — фолбэк SSH-учётки/порта, если у хоста в inventory/hosts не заданы `ansible_user`/`ansible_port` (`root`, `22`)
- `socks5_tunnel_target` — SOCKS5-эндпоинт на VPS, куда форвардит туннель (`127.0.0.1:44135`)
- `socks5_tunnel_key_path` — путь к SSH-ключу туннелей, один на все VPS (`/root/.ssh/id_ed25519_socks5_tunnel`)
- `socks5_tunnel_env_dir` — каталог EnvironmentFile инстансов (`/etc/matrix-socks5-tunnel/<vps>.env`, mode 0700/0600)
- `socks5_tunnel_unit_template` — шаблонный юнит инстанса (`matrix-socks5-tunnel@.service`; инстанс = `matrix-socks5-tunnel@<inventory_hostname>.service`)
- `socks5_tunnel_unit_name` — compat-алиас на прежнем имени (`matrix-socks5-tunnel.service`; на него ссылаются мосты в matrix-плейбуке: `Type=oneshot`, `RemainAfterExit=yes`, `Requires=mihomo.service`, без `ExecStart`)
- `socks5_tunnel_legacy_unit_paths` — ручные юниты для миграции (`/etc/systemd/system/amnezia-socks5-tunnel.service`, `/etc/systemd/system/socks5-tunnel-socks1.service`; останавливаются, выключаются и удаляются при первом запуске)
- `socks5_mihomo_manage` — включить mihomo-failover на NAS (по умолчанию `false`; включай в host_vars nas-хоста вместе с `socks5_tunnel_manage`)
- `socks5_mihomo_version` — пиннутая версия бинарника mihomo (`v1.19.35`; при расхождении роль качает релиз `mihomo-linux-amd64-<версия>.gz` с GitHub)
- `socks5_mihomo_release_base_url` — базовый URL релизов GitHub (`https://github.com/MetaCubeX/mihomo/releases/download`)
- `socks5_mihomo_binary_path` — путь к бинарнику (`/usr/local/bin/mihomo`)
- `socks5_mihomo_config_dir` / `socks5_mihomo_config_path` — каталог и файл конфига (`/etc/mihomo`, `/etc/mihomo/config.yaml`; 0700/0600, `no_log` — внутри пароль)
- `socks5_mihomo_unit_name` — имя systemd-юнита (`mihomo.service`; `After=docker.service`)
- `socks5_mihomo_docker_port` — loopback HTTP-порт для dockerd/containerd (`7890`, `mixed-port`, без пароля)
- `socks5_mihomo_bridge_address` — адрес SOCKS5-слушателя для мостов Matrix (`172.21.0.1` — Docker bridge gateway)
- `socks5_mihomo_bridge_port` — SOCKS5-порт для мостов Matrix (`44135`, с теми же кредами `proxy_user:<пароль>` через `listeners[].users` — URL мостов не меняется)
- `socks5_mihomo_healthcheck_url` / `socks5_mihomo_healthcheck_interval` — health-check fallback-группы (`https://cp.cloudflare.com/generate_204`, `30` с)
- `socks5_mihomo_group_name` — имя fallback-группы в config.yaml (`socks5-failover`; прокси по порядку списка + `DIRECT` последним)
- `socks5_mihomo_docker_no_proxy` — значение `NO_PROXY` в drop-in'ах docker/containerd (`localhost,127.0.0.1,::1,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12`)

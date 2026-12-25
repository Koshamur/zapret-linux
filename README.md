# zapret-linux

[![License: MIT](https://img.shields.io/badge/license-MIT-green?style=flat-square)](LICENSE.txt)
[![Platform: Linux](https://img.shields.io/badge/platform-Linux-1f6feb?style=flat-square&logo=linux&logoColor=white)](#требования)
[![Engine: zapret2 1.0.9](https://img.shields.io/badge/engine-zapret2%201.0.9-blue?style=flat-square)](https://github.com/bol-van/zapret2)
[![Shell: Bash 5+](https://img.shields.io/badge/shell-Bash%205%2B-4eaa25?style=flat-square&logo=gnubash&logoColor=white)](#требования)
[![Upstream: Flowseal 2.0.0](https://img.shields.io/badge/upstream-Flowseal%202.0.0-orange?style=flat-square)](https://github.com/Flowseal/zapret-discord-youtube)

**Linux-порт [Flowseal/zapret-discord-youtube](https://github.com/Flowseal/zapret-discord-youtube) (2.0.0): обход DPI-блокировок Discord и YouTube на официальном движке zapret2 1.0.9 (`nfqws2`) и nftables — без WinDivert и AUR-пакета `zapret2`.**

Ориентирован на Arch Linux / Omarchy (Hyprland, nftables, systemd), но должен работать
на любом дистрибутиве с `nfqws2`-совместимым ядром Linux, nftables и bash.

> [!NOTE]
> Это неофициальный порт. Проект не связан с Flowseal и bol-van; сторонние компоненты
> сохраняют свои лицензии — см. [LICENSE.txt](LICENSE.txt).

> [!WARNING]
> Проект изменяет правила nftables, параметры sysctl и (по команде) `/etc/hosts`, требует
> прав root. Используйте на свой риск.

## Возможности

- **24 стратегии Flowseal** в `strategies/*.args` — по одному аргументу `nfqws2` на строку,
  с проверкой через `nfqws2 --dry-run`.
- **`zapretctl`** — единый CLI и интерактивное меню, аналог `service.bat`.
- **systemd-служба и standalone-режим** — `zapret-linux.service` или фоновый процесс без systemd.
- **nftables + NFQUEUE 300** — таблица `inet zapret_linux` вместо WinDivert.
- **Гибкие фильтры** — Game Filter (TCP/UDP и диапазоны портов), YouTube WS,
  IPSet (`none` / `any` / `loaded`), замена активных фейков.
- **Обновления** — `update-lists`, `update-hosts`, `check-updates` из данных Flowseal.
- **Тесты стратегий** — `standard` (HTTP/TLS/ping) и `dpi` (DPI checkers, 16–20 КБ)
  с отчётом и выбором лучшей стратегии.
- **Диагностика** — проверка ядра, nftables, процессов, DNS/hosts и конфликтов.

## Содержание

- [Возможности](#возможности)
- [Что это и чем отличается от Windows-версии](#что-это-и-чем-отличается-от-windows-версии)
- [Требования](#требования)
- [Установка](#установка)
- [Быстрый старт](#быстрый-старт)
- [Интерактивное меню](#интерактивное-меню)
- [CLI-команды](#cli-команды)
- [Тесты стратегий](#тесты-стратегий)
- [Диагностика](#диагностика)
- [Удаление](#удаление)
- [Решение проблем](#решение-проблем)
- [Структура проекта](#структура-проекта)
- [Благодарности и лицензия](#благодарности-и-лицензия)

## Что это и чем отличается от Windows-версии

| Windows (оригинал) | zapret-linux |
|---|---|
| `winws2.exe` (zapret2) + WinDivert | `bin/nfqws2` (статический, zapret2 1.0.9) + nftables |
| `service.bat` (меню, установка через `sc`) | `zapretctl` (меню + CLI) + systemd-юнит `zapret-linux.service` |
| 24 файла `general*.bat` | 24 файла `strategies/general*.args` (один аргумент на строку) |
| Переменные `%GameFilterTCP%` и т.п. в bat | Плейсхолдеры `%GameFilterTCP%`, `%GameFilterUDP%`, `%YoutubeWSOptions%`, `%YoutubeWSProfile%` в `.args` |
| Lua-скрипты и списки из комплекта | Те же `lua/*.lua`, `lists/*`, `bin/*.bin` (фейки) |
| `utils/test zapret.ps1` | `utils/test-zapret.sh` |
| Изменение hosts, ipset-списков | `update-hosts`, `update-lists` (те же данные Flowseal) |
| WinDivert-драйвер, `sc`, реестр, сброс кэша ARP/DNS через Windows API | Не нужны: вместо этого nftables, systemd, `resolvectl` |

Правила nftables (таблица `inet zapret_linux`, очередь NFQUEUE `300`) повторяют логику
zapret2/Flowseal:

- `postrouting` (priority 101): TCP-порты `80,443,2053,2083,2087,2096,8443` (20 пакетов),
  UDP-порты `443,19294-19344,50000-50100` (5 пакетов) + порты Game Filter;
- `prerouting` (priority -101): обратные порты (10 TCP / 3 UDP пакетов), сброс
  `ICMP/ICMPv6 time-exceeded`, относящихся к десинхронизированным соединениям;
- `output` (priority -401): `notrack` для соединений с меткой `0x40000000`;
- метки `0x40000000` / `0x20000000`, `net.netfilter.nf_conntrack_tcp_be_liberal = 1`.

## Требования

- root для запуска/остановки/тестов (nftables, NFQUEUE, systemd);
- `bash` 5+, `nft` (nftables), `curl`, `ip` (iproute2), `sha256sum`, `awk`/`gawk`, `sed`,
  `grep`, `pgrep` (procps-ng), `timeout` (coreutils);
- `ping` (iputils) — для проверок задержки в стандартных тестах (необязательно);
- `jq` или `python3` — для DPI-тестов (`suite.v2.json`) (необязательно);
- `systemd` (`systemctl`) — для режима службы; без него работает standalone-режим;
- модули ядра `nfnetlink_queue` и `nf_conntrack` (загружаются установщиком и при старте).

Проверено на Arch Linux: nftables 1.1.7, systemd-resolved, Hyprland/Omarchy.

## Установка

```bash
cd zapret-linux
sudo ./install.sh
```

Что делает установщик:

1. Останавливает ранее запущенный zapret-linux и удаляет старую таблицу `inet zapret_linux`.
2. Копирует проект в `/opt/zapret-linux` (путь можно переопределить `ZAPRET_INSTALL_DIR=...`).
   При повторной установке сохраняются: `lists/*-user.txt`, `lists/ipset-all.txt`,
   `lists/ipset-all.txt.backup`, `utils/game_filter.enabled`, `utils/youtube_ws.enabled`,
   `utils/check_updates.enabled`, `config/active_strategy`, а также уже заменённые
   `bin/ACTIVE_DISCORD_UDP.bin` и `bin/ACTIVE_GAME_UDP.bin`.
3. Создаёт симлинк `/usr/local/bin/zapretctl -> /opt/zapret-linux/zapretctl`.
4. Пишет `/etc/sysctl.d/90-zapret-linux.conf` (`net.netfilter.nf_conntrack_tcp_be_liberal = 1`)
   и `/etc/modules-load.d/zapret-linux.conf` (`nfnetlink_queue`, `nf_conntrack`).
5. Устанавливает `/etc/systemd/system/zapret-linux.service` с подставленным путём
   (юнит включается через `systemctl enable`, но не запускается).
6. Ничего не запускает автоматически.

После установки:

```bash
sudo -v                 # кэшировать пароль sudo для меню
zapretctl menu          # интерактивное меню (само запросит sudo при необходимости)
# или сразу установить стратегию и запустить службу:
sudo zapretctl install-service general
```

> **Важно:** после установки в `/opt/zapret-linux` стратегии синхронизируются из исходного
> каталога (`install.sh` перезаписывает `strategies/*.args`). Свои стратегии кладите в
> исходный `strategies/` перед установкой.

## Быстрый старт

```bash
zapretctl list                          # список стратегий с номерами
sudo zapretctl start general            # запустить (стратегия по имени или номеру)
sudo zapretctl start 5                  # то же для стратегии №5
sudo zapretctl status                   # состояние службы/процесса/nftables/настроек
sudo zapretctl restart                  # перезапустить активную стратегию
sudo zapretctl stop                     # остановить
```

`start` работает так:

- если systemd-юнит установлен и systemd доступен — выполняется `systemctl restart zapret-linux.service`;
- иначе запускается standalone-процесс `nfqws2` в фоне (`setsid`), PID-файл
  `/run/zapret-linux/nfqws2.pid`, лог `/run/zapret-linux/nfqws2.log`.

`install-service [стратегия]` генерирует `/etc/systemd/system/zapret-linux.service`,
проверяет стратегию через `nfqws2 --dry-run`, сохраняет `config/active_strategy`,
делает `daemon-reload`, `enable` и запускает службу.

## Интерактивное меню

`zapretctl menu` (или `zapretctl` без аргументов в терминале) — аналог `service.bat`:

```
  ZAPRET SERVICE MANAGER v2.0.0-linux
  Стратегия: general (ALT5)
  Служба: active | nfqws2: запущен (PID ...)
  ----------------------------------------
  :: СЛУЖБА
     1. Установить/Переустановить службу   (выбор стратегии по номеру/имени)
     2. Удалить службу
     3. Проверить статус
  :: НАСТРОЙКИ
     4. Game Filter            [disabled | enabled (TCP) | ...]
     5. IPSet Filter           [none | loaded | any]  (переключение loaded -> none -> any -> loaded)
     6. Auto-Update Check      [enabled | disabled]
     7. YouTube WS             [ws-disorder | ws-fake | disabled | ws-disorder2]
     8. Replace Active Fakes
  :: ОБНОВЛЕНИЯ
     9. Update IPSet List
     10. Update Hosts File
     11. Check for Updates
  :: ИНСТРУМЕНТЫ
     12. Run Diagnostics
     13. Run Tests
  ----------------------------------------
     0. Выход
```

Если меню запущено без root в интерактивном терминале, оно перезапустится через `sudo`.

## CLI-команды

```
zapretctl [команда] [аргументы]

Служба и запуск:
  menu                          Интерактивное меню
  list                          Список стратегий (general*.args) с номерами
  start [стратегия]             Запустить стратегию (номер или имя; по умолчанию активная)
  stop                          Остановить zapret-linux
  restart [стратегия]           Перезапустить (при необходимости со сменой стратегии)
  status                        Состояние службы, процесса, nftables и настроек
  install-service [стратегия]   Установить/переустановить systemd-службу и запустить её
  uninstall-service             Остановить и удалить systemd-службу
  show [стратегия]              Показать итоговую команду запуска nfqws2

Настройки:
  game [status|disabled|all|tcp|udp|range <tcp|udp|all> <порты>]
  ipset [status|any|none|loaded|toggle]
  youtube-ws [status|disabled|ws-fake|ws-disorder|ws-disorder2]
  update-check [status|on|off|toggle]
  replace-fakes [тип номер]     Замена ACTIVE_*_UDP.bin (без аргументов — интерактивное меню)

Обновления:
  update-lists                  Скачать свежий ipset-all.txt (Flowseal)
  update-hosts [--force|--remove]
  check-updates [--soft]

Инструменты:
  diagnostics                   Диагностика системы
  test-zapret [опции]           Тесты стратегий (utils/test-zapret.sh)
  version                       Версия порта
```

Без аргументов в неинтерактивном режиме (pipe/редирект) выводится справка.

### Стратегии

Файлы `strategies/<имя>.args` — по одному аргументу `nfqws2` на строку.
Пустые строки и строки, начинающиеся с `#`, игнорируются. `zapretctl` сам добавляет
`--chdir=<корень> --qnum=300 --fwmark=0x40000000` и подставляет плейсхолдеры:

| Плейсхолдер | Значение |
|---|---|
| `%GameFilterTCP%` | TCP-диапазон Game Filter или `12` (Game Filter выключен / только UDP) |
| `%GameFilterUDP%` | UDP-диапазон Game Filter или `12` |
| `%YoutubeWSOptions%` | доп. опции WSSIZE (пусто при `youtube-ws disabled`) |
| `%YoutubeWSProfile%` | профиль `GooglevideoWS` (пусто при `youtube-ws disabled`) |

Посмотреть итоговую команду: `zapretctl show "general (ALT5)"`.
Проверить аргументы без запуска: `bin/nfqws2 --dry-run ...` (это же делает `install-service`).

### Game Filter

Режимы: `disabled` (по умолчанию), `all`, `tcp`, `udp`. Хранится в
`utils/game_filter.enabled` (`mode=...`, `tcp=<диапазон>`, `udp=<диапазон>`).

- при `disabled` в стратегии подставляется `12` (порт, не входящий в базовые списки);
- при `all/tcp/udp` в таблицу nftables добавляются отдельные правила для портов Game Filter
  (очередь 300, счётчики пакетов 20/10/5/3), а в `nfqws2` — профили `GameFilter TCP/UDP`.

Примеры:

```bash
sudo zapretctl game all
sudo zapretctl game range tcp 1024-1934,1936-65535
sudo zapretctl game range udp 1024-65535
sudo zapretctl game tcp
sudo zapretctl game disabled
```

Допустимы отдельные порты и диапазоны через запятую, `1-65535`.
Изменения вступают в силу после `zapretctl restart`.

### YouTube WS

Режимы в `utils/youtube_ws.enabled` (по умолчанию `ws-disorder`, если файла нет):

- `disabled` — без YouTube WS-профиля и без `--lua-init=@lua/wssize-retry.lua`;
- `ws-disorder` — `--ipcache-hostname=1 --lua-init=@lua/wssize-retry.lua` +
  `multidisorder:pos=1,midsld-1:ip_id=zero`;
- `ws-fake` — плюс `--blob=gz:0x00000000` и `fake:blob=gz:...` +
  `multidisorder:pos=1,midsld:ip_id=zero`;
- `ws-disorder2` — `multidisorder:pos=1,sld+2,midsld+2,endhost-3:ip_id=zero`.

Профиль `GooglevideoWS` (TCP 443, `googlevideo.com`, TLS ClientHello) добавляется
через `%YoutubeWSProfile%`. После смены режима — `zapretctl restart`.

### IPSet

Файлы: `lists/ipset-all.txt` (рабочий) и `lists/ipset-all.txt.backup` (последний полный список).

- `none` (по умолчанию) — `ipset-all.txt` содержит только `203.0.113.113/32` (заглушка);
- `any` — `ipset-all.txt` пуст (фильтр по списку фактически отключён);
- `loaded` — используется полный список (из `.backup` или после `update-lists`).

```bash
zapretctl ipset status
sudo zapretctl ipset any | none | loaded | toggle
sudo zapretctl update-lists        # скачать свежий список Flowseal и включить режим loaded
```

Переключение `loaded -> none -> any -> loaded` совпадает с `service.bat`.
Бэкап копируется и переживает переключения. Изменения применяются после `zapretctl restart`.

### Обновление hosts

```bash
sudo zapretctl update-hosts           # скачать .service/hosts и обновить блок в /etc/hosts
sudo zapretctl update-hosts --force   # перезаписать блок, даже если содержимое не изменилось
sudo zapretctl update-hosts --remove  # удалить управляемый блок
```

Управляемый блок обрамляется маркерами:

```
# >>> zapret-linux hosts begin >>>
...
# <<< zapret-linux hosts end <<<
```

Перед изменением создаётся бэкап `/etc/hosts.zapret-linux.bak`. Повторный запуск
идемпотентен. Удаление блока сохраняет остальные записи `/etc/hosts`.

### Проверка обновлений

- `zapretctl check-updates` — сравнивает базовую версию (`2.0.0`) с
  `.service/version.txt` Flowseal и печатает ссылку на релиз, если версия новее;
- `zapretctl update-check [on|off|status|toggle]` — включает/выключает автоматическую проверку
  при старте меню (`utils/check_updates.enabled`). Отключить проверку в одном запуске
  можно переменной `ZAPRET_NO_UPDATE_CHECK=1`.

## Тесты стратегий

```bash
sudo zapretctl test-zapret --type standard --configs all
# или напрямую:
sudo /opt/zapret-linux/utils/test-zapret.sh --type dpi --configs "general (ALT5),general"
```

Без `--type`/`--configs` (в терминале) параметры запрашиваются интерактивно:
тип теста (стандартные / DPI checkers) и выбор стратегий (`all`, номера `1,3,5`,
диапазоны `2-7`, `0` = все, или имена стратегий).

### Режимы

- **`standard`** — по целям из `utils/targets.txt`: HTTP (`--http1.1`), TLS 1.2
  (`--tlsv1.2 --tls-max 1.2`), TLS 1.3 (`--tlsv1.3 --tls-max 1.3`) и `ping` (1 пакет, таймаут 1 с).
  Статусы: `OK`, `SSL` (ошибка DNS/сертификата), `UNSUP` (curl не поддерживает протокол),
  `ERROR`, `Timeout`.
- **`dpi`** — DPI checkers (TCP 16–20KB freeze): POST-запрос `Range: bytes=0-65535` с
  64KB случайных данных по HTTPS к целям из `suite.v2.json` (hyperion-cs), статусы
  `OK`, `FAIL`, `UNSUPPORTED`, `LIKELY_BLOCKED` (заморозка 16–20KB).

На время DPI-тестов IPSet временно переключается в `any`, а после завершения
(включая прерывание) восстанавливается. Запущенный zapret останавливается на время тестов
и восстанавливается после них.

Цели `utils/targets.txt` задаются в формате:

```
DiscordMain = "https://discord.com"
YouTubeShort = "https://youtu.be"
GoogleDNS8888 = "PING:8.8.8.8"
```

Параметры (переменные окружения):

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `TEST_CURL_TIMEOUT` | 4 | таймаут curl в standard, сек |
| `TEST_MAX_PARALLEL` | 8–16 (2×CPU) | параллельных целей в standard |
| `MONITOR_TIMEOUT` | 5 | таймаут curl в dpi, сек |
| `MONITOR_RANGE` | 65536 | размер POST-диапазона в dpi, байт |
| `MONITOR_MAX_PARALLEL` | 8–16 (2×CPU) | параллельных целей в dpi |
| `MONITOR_HOST` | — | проверить только указанный хост вместо `suite.v2.json` |
| `DPI_SUITE_URL` | hyperion-cs `suite.v2.json` | URL списка целей DPI |

Результаты:

- отчёт: `utils/test results/test_results_<ГГГГ-ММ-ДД_ЧЧ-ММ-СС>.txt` (в `/opt/zapret-linux`,
  поэтому запускайте через `sudo`);
- в консоль выводится аналитика по каждой стратегии и **лучшая стратегия**
  (в standard — по числу HTTP OK, затем Ping OK; в dpi — по числу OK).

## Диагностика

```bash
sudo zapretctl diagnostics
```

Проверяет: права root, наличие `nfqws2` и утилит (`nft`, `curl`, `ip`, `sha256sum`, `ping`,
`jq`/`python3`, `systemctl`), модули ядра `nfnetlink_queue`/`nf_conntrack`, таблицу
`inet zapret_linux` и число queue-правил, процессы `nfqws2`, состояние службы,
`tcp_timestamps`, `nf_conntrack_tcp_be_liberal`, конфликтующие процессы
(`nfqws`/`nfqws2`/`winws`/`goodbyedpi`) и таблицы nftables, прокси-переменные окружения,
активные VPN-интерфейсы, DNS (`systemd-resolved`/`/etc/resolv.conf`), записи
`youtube.com`/`youtu.be` и управляемый блок в `/etc/hosts`, наличие списков и Lua-файлов,
взаимодействие с `firewalld`/`ufw`.

## Удаление

```bash
sudo ./uninstall.sh            # из исходного каталога
# или:
sudo /opt/zapret-linux/uninstall.sh
sudo ./uninstall.sh -y         # без подтверждения
```

Удаляет службу (disable --now), таблицу `inet zapret_linux`, симлинк, файлы sysctl и
modules-load, каталог `/opt/zapret-linux`. Управляемый блок в `/etc/hosts` и бэкап
`/etc/hosts.zapret-linux.bak` остаются; удалить блок можно так:

```bash
sudo sed -i '/^# >>> zapret-linux hosts begin >>>$/,/^# <<< zapret-linux hosts end <<<$/d' /etc/hosts
```

(или заранее `sudo zapretctl update-hosts --remove`).

## Решение проблем

- **Служба не стартует.** `sudo journalctl -u zapret-linux.service -n 50 --no-pager`;
  при standalone — `/run/zapret-linux/nfqws2.log`. Проверьте `zapretctl show <стратегия>` и
  `bin/nfqws2 --dry-run ...`.
- **Конфликт очереди 300.** Не запускайте одновременно другие zapret/byedpi/winws —
  диагностика покажет конфликтующие процессы и таблицы nftables.
- **Нет доступа к Discord/YouTube.** Выберите другую стратегию (`zapretctl list`,
  `zapretctl test-zapret`), проверьте IPSet-режим (`loaded` против `none`),
  отключите сторонний DNS-over-HTTPS в браузере, проверьте VPN.
- **Записи youtube в hosts.** Удалите их: `echo '127.0.0.1 localhost'` и т.п. вручную или
  проверьте `zapretctl diagnostics`.
- **`nf_conntrack_tcp_be_liberal` = 0.** Выполните `sudo sysctl -w net.netfilter.nf_conntrack_tcp_be_liberal=1`
  или перезапустите zapret (он выставляет параметр при старте).
- **systemd недоступен** (контейнер/чрут) — `start` автоматически использует standalone-режим.
- **Нет nftables-правил.** Проверьте `sudo nft list table inet zapret_linux`; если таблица
  отсутствует при запущенном `nfqws2` — перезапустите `zapretctl restart`.

## Структура проекта

```
zapret-linux/
├── .github/
│   ├── workflows/checks.yml      # CI: bash -n + ShellCheck
│   └── ISSUE_TEMPLATE/bug_report.yml
├── .gitattributes                # LF, бинарные файлы, vendor-разметка Lua
├── .gitignore                    # runtime-состояние и пользовательские файлы
├── zapretctl                     # главный CLI/меню (bash)
├── install.sh / uninstall.sh     # установка/удаление (root)
├── lib/common.sh                 # общие функции (nfqws2-аргументы, nftables, ipset, ...)
├── systemd/zapret-linux.service  # шаблон systemd-юнита (@ROOT@)
├── strategies/*.args             # 24 стратегии (порт general*.bat)
├── bin/                          # nfqws2 (zapret2 1.0.9) + фейки *.bin
├── lua/                          # lua-скрипты zapret2/Flowseal
├── lists/                        # списки доменов/IP и ipset-all.txt(.backup)
├── utils/
│   ├── test-zapret.sh            # тесты (порт test zapret.ps1)
│   ├── targets.txt               # цели стандартных тестов
│   ├── hosts.flowseal            # копия hosts Flowseal (справочно)
│   └── check_updates.enabled     # флаг автопроверки обновлений (опционально)
├── config/.gitkeep               # active_strategy создаётся при выборе стратегии
├── LICENSE.txt                   # MIT и атрибуция сторонних компонентов
└── README.md
```

Пользовательские и runtime-файлы (`config/active_strategy`, `lists/*-user.txt`,
`utils/game_filter.enabled`, `utils/youtube_ws.enabled`, `utils/test results/`) перечислены
в `.gitignore` и в репозиторий не попадают.

## Благодарности и лицензия

Проект распространяется под лицензией **MIT** — см. [LICENSE.txt](LICENSE.txt).

- [bol-van/zapret](https://github.com/bol-van/zapret) и
  [bol-van/zapret2](https://github.com/bol-van/zapret2) — движок `nfqws2`, Lua-скрипты
  и бинарные фейки.
- [Flowseal/zapret-discord-youtube](https://github.com/Flowseal/zapret-discord-youtube) —
  Windows-сборка, 24 стратегии, списки, hosts и логика тестирования.
- [hyperion-cs/dpi-checkers](https://github.com/hyperion-cs/dpi-checkers) — цели для
  DPI-тестов (`suite.v2.json`).

WinDivert в Linux-версии не используется и не распространяется.

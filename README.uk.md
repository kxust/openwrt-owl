# openwrt-owl — OpenWrt Low-power режим під час блекаутів

[English](README.md) | **Українська**

Невеликий демон на BusyBox `ash` (`owld` під `procd`) та AI-скіл для роутерів під **OpenWrt `22.03`–`25.12+`** (`opkg` і `apk`). **openwrt-owl** (*OpenWrt Low-power*) під час зникнення світла й роботи від ДБЖ знижує споживання роутера на **30–40%** без втрати активного Wi-Fi та без записів у флеш-пам’ять.

Базовий набір на роутері займає `~60 КіБ` без стиснення (`~20 КіБ` у стисненому JFFS2 на flash; сам `owld` — `~56 КіБ`), не потребує сторонніх пакетів на кшталт `jq` чи `python`, бере менше `1 МБ` RAM і зберігає всі робочі файли лише в `/tmp/owl/` (`0700`). Опційні безкоштовні Telegram-сповіщення (`owl-notify.sh`: напряму роутер → Telegram або через Cloudflare Workers Free Tier із інтерактивним меню, автозвітами за день/тиждень/місяць і приватним SVG Web-дашбордом) додають `~5 КіБ` у JFFS2 лише за потреби.

## Замір споживання на практиці

Приклад роботи дводіапазонного AC-роутера від USB Mini-UPS (вихід `USB-A1`):

| Звичайний режим (`3,8 Вт`) | Режим `aggressive` (`2,5 Вт`, −34%) |
| :---: | :---: |
| ![Споживання у звичайному режимі: 3.8 Вт](docs/images/power-normal.jpg) | ![Споживання в режимі aggressive: 2.5 Вт](docs/images/power-eco.jpg) |

У `aggressive` (і в `smart` під час простою) споживання знизилось із `3,8 Вт` до `2,5 Вт`. Залежно від заліза (Wi-Fi 5 або Wi-Fi 6/6E, `cpufreq`, порти `2.5GbE`, USB/PoE) економія зазвичай складає **30–40%** (до ~`1,5–3,0 Вт` на потужніших ARM-роутерах).

## Як це працює і які є режими

Раз на `30 с` (налаштовується) `owld` паралельно пінгує 2–3 пристрої в локальній мережі, які **живляться напряму від 230 В** без ДБЖ (`canary_ip` / `canary_mac` — розумні розетки, реле, побутова техніка). Також можна використовувати дротовий LAN-порт без ДБЖ (`canary_sw_port` / `canary_net_iface`), USB-ДБЖ через NUT (`nut_ups`) або датчик напруги `hwmon` (`hwmon_volt_file`). Якщо відповіді немає `3` цикли поспіль (`90 с` антидребезг), роутер переходить у режим енергозбереження. Щойно світло з’являється (`1` успішна перевірка), усе повертається назад. Якщо детекторів не задано, демон лишається у `NORMAL`.

Що відбувається при підтвердженому блекауті:
- **Stage 1** спрацьовує одразу: гасить світлодіоди (або залишає лише індикатор живлення блимати раз на `5 с`), переводить ARM `cpufreq` на `schedutil`/`ondemand`, за явного ввімкнення знижує швидкість `>= 2500 Мбіт/с` портів через `ethtool` (за замовчуванням вимкнено; штатні й переназначені WAN-порти захищені автоматично) і запускає ваші хуки в `/etc/owl.d/owl-on.sh` (наприклад, пауза торрентів, Samba чи USB/PoE).
- **Stage 2** керує діапазонами 5 і 6 ГГц через `ubus` залежно від обраного профілю, залишаючи **2,4 ГГц увімкненим завжди**:

| Профіль | LED, CPU і хуки | Wi-Fi 5 / 6 ГГц | Wi-Fi 2,4 ГГц | Коли підходить |
| :--- | :--- | :--- | :--- | :--- |
| `smart` *(за замовчуванням)* | Одразу (~90 с) | Вимикається через `4` хв простою (`0` клієнтів або `< 500 кбіт/с`) | Завжди працює | Оптимум на щодень: економить 30–40%, не перериває дзвінки й завантаження |
| `comfort` | Одразу (~90 с) | Не вимикається ніколи | Завжди працює | Коли важлива повна швидкість або різні SSID на 2,4 і 5 ГГц |
| `aggressive` | Одразу (~90 с) | Вимикається одразу (~90 с) | Завжди працює | Максимальний час від батареї з першої хвилини |

Перехоплення фізичної кнопки (`--button`) **вимкнено за замовчуванням (`none`)**. За бажання його можна ввімкнути для `wps` або `rfkill`: коротке натискання (`<= 3 с`) перемикає між штатним (`FORCE_NORMAL`) та економним (`FORCE_OWL`) режимами в RAM і тримає вибір, доки не зміниться стан канарок (`ONLINE <-> OFFLINE`), після чого автоматично повертає керування в `AUTO`; довге натискання (`> 3 с`) викликає штатний скрипт кнопки (`.orig` або `/rom/etc/rc.button/<btn>`).

Опційні безкоштовні Telegram-сповіщення ([`telegram-notifications.md`](.agents/skills/openwrt-owl/references/telegram-notifications.md)) працюють у двох zero-flash режимах: **напряму роутер → Telegram** (без сторонніх акаунтів) або **Cloudflare Workers Free Tier** (автодеплой через Cloudflare REST API на Python 3 без Node.js, через Wrangler або вручну в Cloudflare Dashboard) із детекцією розряду ДБЖ (`> 11 хв`), прогнозом залишку автономності під час блекауту, персональним вимкненням сповіщень (`/notify`), перемикачами автозвітів за день/тиждень/місяць (`/reports`), тихими годинами (`/quiet`), інтерактивним меню й живим HMAC-підписаним SVG Web-дашбордом з експортом PNG/CSV.

## Що варто перевірити до початку

Якщо плануєте `smart` або `aggressive` із вимкненням 5/6 ГГц:
1. На 2,4 і 5/6 ГГц мають бути однакові SSID, пароль і VLAN (`allow_vlan_mismatch=0` пропустить радіо, якщо мережі немає на 2,4 ГГц).
2. На 5 ГГц краще поставити не-DFS канал (`36–48`), щоб діапазон повертався за кілька секунд без 60-секундної перевірки радарів.
3. Оберіть 2–3 пристрої-«канарки», які ввімкнені напряму в розетку **230 В** (не через ДБЖ), сидять на **2,4 ГГц або кабелі** (не на 5/6 ГГц), відповідають на `ping` і не рандомізують MAC-адресу. Для них бажано мати Static DHCP.

## Способи встановлення

### Варіант 1: Через AI-скіл `openwrt-owl` (найпростіше)

Скіл лежить у [`.agents/skills/openwrt-owl/`](.agents/skills/openwrt-owl/SKILL.md) (також продубльований у [`.claude/skills/openwrt-owl/`](.claude/skills/openwrt-owl/SKILL.md)) і працює в Antigravity, Claude Code, Codex, Cursor, Copilot чи Gemini CLI.

Відкрийте репозиторій в інструменті та напишіть запит на зразок:
> `Налаштуй openwrt-owl на моєму OpenWrt роутері root@192.168.1.1`

Агент прожене read-only діагностику ([`probe_router.sh`](.agents/skills/openwrt-owl/scripts/probe_router.sh)), локально на ПК підставить виробників за префіксом MAC із [`iot-oui.tsv`](.agents/skills/openwrt-owl/scripts/iot-oui.tsv) (нічого не відправляючи в інтернет), по черзі спитає про канарки (зі Static DHCP у плані за замовчуванням), профіль, LED, кнопку, опційні безкоштовні Telegram-сповіщення (напряму або через Cloudflare Worker + інтерактивне меню й SVG-графіки) і порти/хуки, покаже таблицю змін на підтвердження, заллє файли без потреби в SFTP, зробить 60-секундний тестовий прогін і лише після цього увімкне службу.

### Варіант 2: Вручну по SSH

*(Спершу клонуйте або завантажте цей репозиторій. Якщо заходите на роутер за паролем `root`, а не за SSH-ключем, просто приберіть `-o BatchMode=yes` у командах нижче.)*

1. Передайте й установіть файли (`install.sh` за замовчуванням не чіпає кнопки; за потреби додайте `--button wps|rfkill|both|auto`, а для опційних Telegram-сповіщень — `--with-notify` за інструкцією [`telegram-notifications.md`](.agents/skills/openwrt-owl/references/telegram-notifications.md)):
   ```sh
   tar -C openwrt -cf - . | ssh -o BatchMode=yes root@<ROUTER_IP> 'umask 077 && rm -rf /tmp/owl-pkg && mkdir -m 700 /tmp/owl-pkg && tar -C /tmp/owl-pkg -xf - && sh /tmp/owl-pkg/install.sh; rc=$?; rm -rf /tmp/owl-pkg; exit $rc'
   ```
   У Windows PowerShell зручніше використати legacy SCP (`scp -O`) замість пайпу `tar` (передавайте папку `openwrt` без хвоста `/.`, щоб Dropbear не відхилив `.`):
   ```powershell
   ssh root@<ROUTER_IP> 'umask 077 && rm -rf /tmp/owl-pkg && mkdir -m 700 /tmp/owl-pkg'
   scp -O -r openwrt root@<ROUTER_IP>:/tmp/owl-pkg/
   ssh root@<ROUTER_IP> 'chmod -R go-rwx /tmp/owl-pkg && sh /tmp/owl-pkg/openwrt/install.sh; rc=$?; rm -rf /tmp/owl-pkg; exit $rc'
   ```

2. Пропишіть ваші детектори 230 В та параметри (для `canary_ip` варто попередньо закріпити їм статичні адреси в `/etc/config/dhcp`):
   ```sh
   uci add_list owl.main.canary_ip='192.168.1.50'
   uci add_list owl.main.canary_mac='dc:4f:22:xx:xx:xx'
   uci add_list owl.main.canary_ip='192.168.1.51'
   uci set owl.main.profile='smart'
   uci set owl.main.manage_leds='1'
   uci set owl.main.power_led_heartbeat='0'
   uci commit owl
   ```

3. Перевірте конфіг і протестуйте роботу з 60-секундним автовідкатом:
   ```sh
   /usr/sbin/owld --check-config
   umask 077 && ([ -d /tmp/owl ] && [ ! -L /tmp/owl ] || { rm -rf /tmp/owl && mkdir -m 700 /tmp/owl; }) && touch /tmp/owl/deadman.armed || exit 1
   (trap '' HUP; sleep 60; [ -f /tmp/owl/deadman.armed ] && /usr/sbin/owld --restore; rm -f /tmp/owl/deadman.armed) </dev/null >/dev/null 2>&1 &
   /usr/sbin/owld --test-owl

   # Коли переконаєтесь, що 2,4 ГГц і LED поводяться нормально — відкотіться:
   rm -f /tmp/owl/deadman.armed
   /usr/sbin/owld --restore
   ```

4. Увімкніть автозапуск і стартуйте демон:
   ```sh
   uci set owl.main.enabled='1'
   uci commit owl
   /etc/init.d/owl enable
   /etc/init.d/owl start
   ```

Для перевірки стану: `/usr/sbin/owld --status` та `logread -e owl`.

## Відкат налаштувань і видалення

### Повернути попередній стан роутера (без видалення)

Оскільки Wi-Fi, світлодіоди, CPU і порти змінюються лише в RAM:
```sh
/usr/sbin/owld --restore
```
А щоб зупинити й вимкнути автоматику, лишивши файли:
```sh
/etc/init.d/owl stop
/etc/init.d/owl disable
uci set owl.main.enabled='0' && uci commit owl
```
Звичайне перезавантаження роутера теж одразу скидає `/tmp/owl` і повертає все як було.

### Повністю видалити профіль з роутера

#### Варіант 1: Через AI-скіл (найпростіше)
Відкрийте репозиторій в редакторі/CLI та напишіть:
> `Акуратно видали openwrt-owl з мого OpenWrt роутера root@192.168.1.1`

Агент спершу проінспектує лише файли `openwrt-owl`, покаже на підтвердження точний план (що буде видалено/відновлено, а які ваші файли залишаться недоторканими), окремо запитає про Static DHCP-записи з міткою `owl_managed='1'`, виконає `--uninstall` і перевірить роботу Wi-Fi та `dnsmasq`.

#### Варіант 2: Вручну по SSH
*(Якщо заходите за паролем `root`, приберіть `-o BatchMode=yes`; додайте `--remove-dhcp`, щоб також прибрати Static DHCP-записи, створені скілом із міткою `owl_managed='1'`.)*

- **Linux / macOS / Git Bash:**
  ```sh
  ssh -o BatchMode=yes root@<ROUTER_IP> 'sh -s -- --uninstall' < openwrt/install.sh
  ```
- **Windows PowerShell:**
  ```powershell
  Get-Content -Raw openwrt/install.sh | ssh root@<ROUTER_IP> "tr -d '\r' | sh -s -- --uninstall"
  ```

Ця команда зупиняє та вимикає сервіс, виконує `--restore`, повертає резервні або стокові `/rom` скрипти кнопок (лише якщо вони належать `openwrt-owl`), видаляє `/usr/sbin/owld`, `/etc/init.d/owl`, `/etc/config/owl`, `/etc/owl.d/owl-notify.sh`, `/etc/owl.d/notify.conf`, автозгенеровані рядки виклику `owl-notify.sh` у `/etc/owl.d/owl-{on,off}.sh` і запис `owl-notify.sh heartbeat` із cron, чистить `/etc/sysupgrade.conf` і стирає `/tmp/owl`.

Дві речі користувача не чіпаються автоматично, якщо ви самі цього не попросите:
- Будь-які ваші власні команди/скрипти в `/etc/owl.d/` (зберігаються разом із записом `/etc/owl.d` у `/etc/sysupgrade.conf`).
- Статичні DHCP-прив’язки у `/etc/config/dhcp` (ваші власні записи не чіпаються ніколи; створені скілом записи з `owl_managed='1'` видаляються лише з `--remove-dhcp`).

### Видалити AI-скіл із ПК

Просто видаліть папку репозиторію або каталоги `.agents/skills/openwrt-owl/` та `.claude/skills/openwrt-owl/`. Якщо ви копіювали скіл у глобальний профіль редактора чи CLI, видаліть `~/.agents/skills/openwrt-owl` і/або `~/.claude/skills/openwrt-owl` (на Windows — у `%USERPROFILE%\.agents\...` та `%USERPROFILE%\.claude\...`).

## Сумісність і деталі

Працює на **OpenWrt `22.03`, `23.05`, `24.10`, `25.12` і новіших збірках** (`opkg` і `apk`), на `MIPS`, `ARM`, `x86`, `swconfig`, `DSA`, Wi-Fi 5/6/6E/7 (пропускаючи MLO `*-mld*`) та дротових роутерах. Старіші за `22.03` версії й прошивки без `netifd` не підтримуються. На MediaTek Filogic із увімкненим `WED` і апаратним offload трафік може обходити лічильники байтів на Wi-Fi — у такому разі краще перевірити `smart` через `--test-owl` або використовувати `aggressive`.

<details>
<summary>Опції UCI та структура файлів</summary>

| Опція (`/etc/config/owl`) | Дефолт | Призначення |
| :--- | :--- | :--- |
| `enabled` | `0` | Головний перемикач (`1` запускає службу `procd`). |
| `profile` | `smart` | `smart`, `comfort` або `aggressive`. |
| `poll_interval` / `outage_cycles` / `recovery_cycles` | `30` / `3` / `1` | Інтервал перевірок (с), к-ть невдач до Eco (`90 с`), к-ть успіхів до повернення (`30 с`). |
| `traffic_threshold_kbps` / `idle_minutes` | `500` / `4` | Поріг простою у `smart` (`0` клієнтів або `< 500 кбіт/с` за `4` хв). |
| `allow_vlan_mismatch` | `0` | `0` пропускає 5/6 ГГц радіо, якщо його мережі немає на 2,4 ГГц. |
| `canary_ip` / `canary_mac` | *(список)* | Пристрої на 230 В без ДБЖ для `ping`; MAC шукаються через DHCP-лізи й `ip neigh`. |
| `canary_sw_port` / `canary_net_iface` | *(список)* | Дротовий LAN-порт без ДБЖ (`swconfig` або `DSA`). |
| `nut_ups` / `hwmon_volt_file` / `hwmon_min_mv` | `''` / `''` / `0` | Опційний NUT `upsc` (`ups@localhost`) або поріг мВ у `hwmon`. |
| `manage_leds` / `power_led_heartbeat` | `1` / `0` | Гасити LED (`1`); опційно блимати індикатором живлення раз на 5 с. |
| `downshift_2500m` / `downshift_speed` / `protected_port` | `0` / `1000` / *(список)* | Опційне зниження швидкості `>= 2500 Мбіт/с` портів через `ethtool` (WAN і кастомний WAN захищені автоматично). |
| `manage_cpufreq` | `1` | Переводить ARM/SoC на `schedutil`/`ondemand` (ігнорує `intel_pstate`). |

Файли:
- [`openwrt/`](openwrt/) — демон ([`owld`](openwrt/usr/sbin/owld)), init-скрипт ([`owl`](openwrt/etc/init.d/owl)), UCI ([`owl`](openwrt/etc/config/owl)), кнопка ([`wps`](openwrt/etc/rc.button/wps)), [`install.sh`](openwrt/install.sh), [`examples/`](openwrt/examples/).
- [`docs/images/`](docs/images/) — фото замірів споживання.
- [`.agents/skills/openwrt-owl/`](.agents/skills/openwrt-owl/SKILL.md) та [`.claude/skills/openwrt-owl/`](.claude/skills/openwrt-owl/SKILL.md) — AI-скіл і його дзеркало (включно з [`templates/cloudflare-worker/`](.agents/skills/openwrt-owl/templates/cloudflare-worker/worker.js)).
- [`tests/`](tests/) — автотести ([`run_tests.sh`](tests/run_tests.sh) для `owld`/інсталятора/зонда/нотифікатора, [`test_worker.mjs`](tests/test_worker.mjs) для Cloudflare Worker і дашборду, [`check_repo.py`](tests/check_repo.py) для статичних/LF/паритетних перевірок).
- [`.github/workflows/check-skills.yml`](.github/workflows/check-skills.yml) — CI-пайплайн із перевірками паритету, `sh -n`, `shellcheck -s dash`, `node --check`, `tests/check_repo.py`, `tests/run_tests.sh` і `tests/test_worker.mjs`.

</details>

---

*Примітка: скрипт тримає всі робочі зміни в `/tmp` і не чіпає критичні розділи на кшталт завантажувача, `ART` чи драйверів ядра, тому звичайне перезавантаження повертає роутер у попередній стан. Утім, ви використовуєте ці скрипти й скіл на власний ризик — я не несу відповідальності за можливі збої мережі, помилки налаштування або «окирпичення» обладнання.*

Ліцензія: [MIT](LICENSE).

# Локальний Pi Agent у Docker (OrbStack + Splash + M5 Pro)

Модульний комплект для розгортання та відтворення ізольованого середовища розробки на базі **Pi Coding Agent**, локального рушія **Splash** (модель за замовчуванням `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`, контекст **128K**) та контейнерів **OrbStack** із підтримкою Python (`uv`), Docker-outside-of-Docker (DooD) та паралельних субагентів.

## Системні вимоги

* **Залізо:** Mac на базі Apple Silicon (оптимізовано під **M5 Pro, 48 ГБ ОЗП**).
* **ОС:** macOS 26.4 або новіша.
* **Встановлене ПЗ на Mac:**
  * [OrbStack](https://orbstack.dev)
  * Консольний [Splash CLI](https://github.com/incoai/splash) (`brew install incoai/tap/splash`)

---

## Структура файлів (`~/pi-setup/`)

```text
~/pi-setup/
├── install-pi-stack.sh    # Головний інсталятор: змінні налаштувань, конфіги, Docker-образ, аліас
├── install-plugins.sh     # Модуль плагінів: копіює plugins/extensions + реєструє plugins/packages.txt
├── install-profiles.sh    # Модуль профілів субагентів (skills): копіює plugins/skills
├── install-agents.sh      # Модуль кастомних агентів (agents): активні — з реєстру plugins/agents.txt → ~/.pi-docker/agent/agents/
├── toggle-agent.sh        # Увімкнути/вимкнути каталожного агента: list / enable <name>|--all / disable <name>|--all
├── plugins/               # Джерело плагінів (редагуйте тут, не у скриптах!)
│   ├── extensions/        # Локальні розширення Pi (.ts)
│   │   ├── safety-gate.ts
│   │   ├── speed-meter.ts
│   │   ├── webfetch.ts    # Інструмент webfetch (аналог Claude Code WebFetch)
│   │   └── websearch.ts   # Інструмент websearch (Brave API + фолбек DuckDuckGo)
│   ├── skills/            # Профілі субагентів — skills (кожен — каталог із SKILL.md)
│   │   ├── reviewer/SKILL.md
│   │   ├── tester/SKILL.md
│   │   └── architect/SKILL.md
│   ├── agents/            # Кастомні агенти — типи субагентів для виклику через Agent
│   │   └── *.md           # ~162 агенти (python-pro, code-reviewer, security-auditor,
│   │                      #   devops-engineer тощо); frontmatter: name + description + tools
│   ├── agents.txt         # Реєстр активних за замовчуванням агентів (по одному імені на рядок)
│   └── packages.txt       # npm-пакети Pi для реєстрації (по одному на рядок)
├── uninstall-pi-stack.sh  # Повне видалення середовища (Docker-образ, конфіги, бекапи, аліас)
├── list-models.sh         # Список моделей, які підтримує Splash (з GitHub, з кешем)
├── models-catalog.conf    # Каталог моделей: контекст та індивідуальні flags запуску
├── lib/
│   └── common.sh          # Спільні константи інсталяторів (SETUP_DIR, PI_HOME, IMAGE_NAME)
├── .env.example           # Шаблон API-ключів: скопіюй у .env, заповни, перезапусти інсталятор
├── pid.sh                 # Робочий скрипт запуску агента в проєкті (генерується автоматично)
└── README.md              # Ця документація

~/.pi-docker/              # Постійне сховище налаштувань, сесій та плагінів Pi між запусками
├── models.conf            # Обрана модель + її flags (генерується, читається pid.sh)
├── secrets.env            # API-ключі (chmod 600; генерується з .env інсталятором)
└── agent/
    ├── models.json        # Підключення до Splash (http://localhost:8000/v1, контекст 128K)
    ├── settings.json      # Модель, провайдер та масив packages (npm-пакети)
    ├── extensions/        # Встановлені розширення (+ *.bak — бекапи ваших кастомізацій)
    ├── skills/            # Встановлені профілі субагентів (+ *.bak)
    └── agents/            # Активні агенти *.md + деактивовані *.md.disabled (перемикає toggle-agent.sh)
```

---

## Встановлення та відтворення з нуля

1. Надайте права на виконання всім скриптам та запустіть головний інсталятор:
   ```bash
   chmod +x ~/pi-setup/*.sh
   ~/pi-setup/install-pi-stack.sh
   ```
   *(Головний скрипт оновить список моделей з GitHub, **запропонує вибрати модель з інтерактивного меню**, збере Docker-образ і викличе `install-plugins.sh`, `install-profiles.sh` та `install-agents.sh`).*

   Опції запуску:
   ```bash
   ~/pi-setup/install-pi-stack.sh --model qwen36   # одразу обрати модель з каталогу
   ~/pi-setup/install-pi-stack.sh --model OWNER/REPO:VARIANT  # довільна модель
   ~/pi-setup/install-pi-stack.sh --yes            # без запитань (дефолт Qwen4-35B-A3B); скорочено -y
   ~/pi-setup/install-pi-stack.sh --config-only    # лише конфіги, без збірки Docker
   ~/pi-setup/install-pi-stack.sh -h               # довідка по аргументах
   ```
   Дефолтна модель, якщо нічого не вказати: **`unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`** (128K контексту).

2. Оновіть конфігурацію оболонки:
   ```bash
   source ~/.zshrc
   ```

---

## Плагіни: як додавати та оновлювати

### Локальні розширення та профілі — без перезбірки образу

1. Відредагуйте файл у **`~/pi-setup/plugins/`** (або покладіть новий):
   * розширення — `plugins/extensions/ваш-плагін.ts`;
   * профіль субагента (skill) — `plugins/skills/ім'я/SKILL.md`;
   * кастомний агент — `plugins/agents/ім'я.md` (frontmatter: `name`, `description`, `tools`);
   * npm-пакет — новий рядок у `plugins/packages.txt` (формат як аргумент `pi install`, наприклад `npm:@foo/bar`).
2. Запустіть `~/pi-setup/install-plugins.sh` (та/або `install-profiles.sh` / `install-agents.sh`).

Поведінка інсталяції агентів (`install-agents.sh`):
* **За замовчуванням активними є лише агенти з реєстру `plugins/agents.txt`** (формат як `packages.txt`: `#` — коментар, порожні рядки ігноруються; за замовчуванням — 10 агентів). Це не роздуває системний промпт усіма ~162 типами.
* Решта каталожних агентів, що вже лежать у `~/.pi-docker/agent/agents/`, **деактивовуються** перейменуванням у `<name>.md.disabled` (не видаляються — pi файли `.md.disabled` не сканує). Власні кастомізації користувача (файли без відповідника в `plugins/agents/`) не чіпаються.
* Якщо `agents.txt` немає — попередження та встановлення **всіх** агентів (старта поведінка).
* Є прапорець `--dry-run`: лише показує, що би зроблено, без змін на диску.
* Якщо цільовий файл уже існує **і відрізняється** — ваша копія зберігається як `*.bak` (бекапи видаляються разом із `~/.pi-docker` при деінсталяції).
* Якщо у `~/.pi-docker/agent/` є файли, яких немає в `plugins/` («сироти») — скрипт перелічить їх і **запитає**, чи видалити (у неінтерактивному режимі лишає). Файли `.md.disabled` сиротами не є.
* **Глобальні правила** — `plugins/AGENTS.md` (конвенції поведінки + роль Orchestrator) копіюється в `~/.pi-docker/agent/AGENTS.md` разом з агентами, тож відновлюються після повного видалення (`uninstall-pi-stack.sh`) та повторної інсталяції. Якщо існуючий файл відрізняється — попередню копію зберігає скрипт як `AGENTS.md.bak`.
* Якщо `plugins/AGENTS.md` немає — лише попередження ⚠️, інсталяція агентів не падає.

**Увімкнути/вимкнути окремого агента** — `toggle-agent.sh` (у корені `~/pi-setup/`):
```bash
~/pi-setup/toggle-agent.sh list                  # три секції: ✅ активні / ⛔ деактивовані / 📦 доступні в каталозі
~/pi-setup/toggle-agent.sh enable python-pro     # увімкнути агента з каталогу
~/pi-setup/toggle-agent.sh disable code-reviewer # деактивувати (→ code-reviewer.md.disabled)
~/pi-setup/toggle-agent.sh enable --all          # увімкнути всіх каталожних агентів
~/pi-setup/toggle-agent.sh disable --all         # деактивувати всіх активних каталожних агентів
```
Власні (некаталожні) агенти та `.md.bak`-файли скрипт ніколи не чіпає.

### npm-пакети (`@tintinweb/pi-subagents`, `pi-smart-compact`) — тільки через перезбірку образу

> ⚠️ Pi та плагіни встановлюються **всередину Docker-образу як root** під час збірки
> (`RUN npm install -g @earendil-works/pi-coding-agent @tintinweb/pi-subagents pi-smart-compact`).
> Тому **не запускайте `pi install` / `pi update` для npm-пакетів усередині контейнера**:
> там користувач `node` не має прав на `/usr/local/lib/node_modules` (EACCES), а контейнер
> `--rm` у будь-якому разі втратив би результат. `install-plugins.sh` лише **реєструє**
> пакети з `plugins/packages.txt` у масив `packages` файла `settings.json` (ідемпотентно).
>
> ℹ️ Пакет pi: канонічне ім'я — **`@earendil-works/pi-coding-agent`**; `@mariozechner/pi-coding-agent` застаріле (deprecated),
> а peerDeps `pi-subagents` вимагають саме earendil-works.

**`pi-smart-compact`** — другий npm-пакет у списку: контекст-менеджмент (архівування застарілого tool-output
під тиском контексту, EESV-компактація з верифікацією, anchors/handoff; команда `/smart-compact`).
Вимоги пакета: Pi ≥1.6.1 та Node ≥22.19 — образ на `node:22-bookworm-slim`, тому при перезбірці
слідкуйте, щоб патч Node був свіжий (`node -v` у контейнері). Опційна memory-частина (Mnemopi/Hindsight)
не встановлюється — compact/cleanup працюють і без неї.

**Оновити версію npm-пакета:** відредагуйте версію/список у Dockerfile-кроці `install-pi-stack.sh`
(або просто запустіть інсталятор повторно для актуальних версій) → образ перебудується → `/reload` або новий `pid`.
Для одноразового тесту без перезбірки: `pid -e npm:@tintinweb/pi-subagents@<версія>`.

### Застосування змін у активній сесії

* `.ts`-розширення з `extensions/` — гарячий **`/reload`** у чаті Pi.
* npm-пакети — підхоплюються на старті сесії (новий `pid`).

---

## Project-агенти (`project-agents.ts` → команда `/project-agents`)

Два рівні агентів у стеці Pi:

| Рівень | Джерело істини | Ефект |
|---|---|---|
| **Глобальний** (дефолти для всіх проєктів) | реєстр `plugins/agents.txt` (10 імен) → `install-agents.sh` копіює в `~/.pi-docker/agent/agents/`; решта каталожних агентів деактивовані (`*.md.disabled`) | активні скрізь; перемикання — `toggle-agent.sh` |
| **Project-кастомізація** (для одного проєкту) | манифест `<проєкт>/.pi/agents.txt` + розширення `project-agents.ts` | додаткові неактивні агенти стають доступні **тільки цьому проєкту**, глобальний список не чіпається |

Механізм: pi-subagents сканує `<проєкт>/.pi/agents/*.md` з **найвищим пріоритетом**
(project-агент того ж `name` перекриває global) і бачить **тільки `*.md`** — тому
`*.md.disabled` для нього невидимі (це і є деактивація). Каталог перечитується при
кожному виклику `Agent` — `/reload` не обов'язковий.

`project-agents.ts` (zero-dependency, копіюється `install-plugins.sh` разом з іншими
розширеннями):

1. На `session_start` читає `<проєкт>/.pi/agents.txt` (формат як `agents.txt`:
   по одному імені на рядок, `#` — коментар) і **матеріалізує** кожне ім'я: копіює
   `AGENTS_DIR/<name>.md` (або `<name>.md.disabled`, якщо активного немає) у
   `<проєкт>/.pi/agents/<name>.md`. Іменується за frontmatter `name:` агента.
   Ідемпотентно: ціль, що дорівнює джерелу, не переписується; інакше — перезаписується.
   Відрізна ціль перед перезаписом зберігається як `<name>.md.bak`; якщо бекап не вдалося — перезапис скасовується.
   Глобальний `AGENTS_DIR` і `plugins/agents.txt` **не змінюються** — лише читання.
2. Реєструє команду `/project-agents`:

```text
/project-agents                # інтерактивне меню: List / Add / Remove (пікер з пошуком)
/project-agents list           # project-агенти з манифесту + доступні неактивні (*.md.disabled)
/project-agents add            # пошуковий список неактивних агентів (друк — фільтр, ↑↓, Enter)
/project-agents add <name>     # додати конкретного агента у манифест + матеріалізувати (швидкий шлях)
/project-agents remove         # пошуковий вибір агентів проєкту (позначки ✅/⚠️ матеріалізації)
/project-agents remove <name>  # прибрати з манифесту + видалити зматеріалізований файл (швидкий шлях)
```

Інтерактивний вибір (меню, `add`, `remove` без імені) реалізовано через pi-tui
`SelectList` у `ctx.ui.custom()`: друк — фільтр (від початку імені), ↑↓ — навігація,
Enter — вибір, Esc — скасування. Фільтр підключено ручно, бо `SelectList.handleInput`
(pi-tui 1.9.1) реагує лише на keybinding-и і ігнорує друковані символи — тому
власний стан фільтра + `setFilter()` у `handleInput` кастом-компонента.

У неінтерактивному режимі (print/json) `add`/`remove` без імені повертають помилку
з підказкою, а меню тихо закривається — вкажіть `<name>` явно.

**Git:** комітьте лише манифест `.pi/agents.txt` (джерело істини проєктних агентів);
згенерований каталог `.pi/agents/` ігнорується (`.gitignore`) — відновлюється
матеріалізацією на кожному `session_start`.

---

## Як змінити модель, вікно контексту або таймаут

### Моделі: каталог `~/pi-setup/models-catalog.conf`

Кожна модель має **індивідуальні flags запуску** (`--activations` тощо — узгоджено з docs incoai/splash):

```bash
# ім'я|model_id|контекст_K|контекст_lang_K|ОЗП_ГБ|flags|нотатка
"qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|128|128|27|--activations bf16|Дефолт..."
```

> ℹ️ **Поле `контекст_K`** має бути цілим числом (в K токенів) або `auto`.
> Некоректні значення (напр. `128k`, `12a`) інсталятор і `pid.sh` автоматично
> замінюють на `auto` — для `models.json` Pi береться дефолт `MAX_CONTEXT_K` (128K),
> а `splash serve` запускається без `--max-context` (планувальник пам'яті Splash).
>
> Обрана модель та її flags зберігаються в **`~/.pi-docker/models.conf`** —
> `pid.sh` читає цей файл під час **кожного** запуску, тому зміна моделі
> (`install-pi-stack.sh --model ...`) не потребує ручних правок `pid.sh`.

> ⚠️ Не додавайте глобальний `--activations auto` в `pid.sh`: для Qwen4-35B-A3B та Inkling-2-Mini
> Splash свідомо дефолтить `bf16` (int8-шляхи не дають виграшу на prefill і псують якість токенів).

### Покрокова зміна моделі
1. Перевірте, що є у Splash: `~/pi-setup/list-models.sh` (тягнеться з GitHub, кеш 24 год).
2. Запустіть інсталятор з новою моделлю (Docker-образ уже закешований, оновлення конфігів — кілька секунд):
   ```bash
   pkill -TERM -f "server.server.*splash" 2>/dev/null; pkill -TERM -f "splash serve-native" 2>/dev/null
   ~/pi-setup/install-pi-stack.sh --model qwen36
   ```
3. При наступному виклику **`pid`** Splash автоматично підніметься з новою моделлю та її flags.

### Інші параметри (порт, таймаут простою, дефолт контексту, пороги компактації)
винесені на початок файлу **`~/pi-setup/install-pi-stack.sh`** (`SPLASH_PORT`, `IDLE_DELAY_SEC`, `MAX_CONTEXT_K`, `COMPACTION_RESERVE_PCT`, `COMPACTION_KEEP_RECENT_PCT`, `MAX_OUTPUT_TOKENS`) — після зміни запустіть інсталятор повторно.

---

## Щоденне використання

1. Перейдіть у директорію вашого проєкту та запустіть агент:
   ```bash
   cd ~/projects/my-python-app
   pid
   ```
2. **Паралельна робота в кількох проєктах:** відкрийте нову вкладку терміналу, перейдіть в інший репозиторій і запустіть `pid` ще раз — новий контейнер підключиться до вже запущеного Splash без дублювання моделі в пам'яті.
3. **Запуск паралельних субагентів (опційно):** делегування завдань субагентам
   (паралельні хвилі, ланцюжки code → test → review, quality-gates) вже
   описане у глобальних правилах `AGENTS.md` — оркестратор робить це
   автоматично. За потреби можна задати явно:
   > *«Запусти паралельно двох субагентів: першого як `code-reviewer` для
   > аудиту `src/api/`, а другого як `test-automator` для написання тестів
   > у `tests/`».*

### Життєвий цикл інфраструктури (`pid`)
* **Автозапуск:** Якщо OrbStack або консольний Splash не активні, `pid` підніме сервер у фоні на `http://localhost:8000` і дочекається готовності моделі.
* **Розумне звільнення ОЗП:** Після закриття останнього контейнера Pi вмикається таймер на **180 секунд** (`IDLE_DELAY_SEC`). Якщо не відкрити `pid` знову, скрипт коректно завершить обидва процеси Splash (`server.server` та `splash serve-native`) сигналом `SIGTERM`, збереже KV-кеш на диск і звільнить ~27 ГБ ОЗП.

---

## Обслуговування та корисні команди

* **Оновити або додати розширення/профілі** (без перезбірки Docker-образу — див. розділ «Плагіни»):
  ```bash
  ~/pi-setup/install-plugins.sh
  ```
* **Оновити профілі субагентів (skills):**
  ```bash
  ~/pi-setup/install-profiles.sh
  ```
* **Оновити кастомних агентів** (активними стануть лише з реєстру `plugins/agents.txt`):
  ```bash
  ~/pi-setup/install-agents.sh
  ~/pi-setup/install-agents.sh --dry-run   # лише перегляд змін, без запису
  ```
* **Увімкнути/вимкнути окремого агента без перезбірки** (див. розділ «Плагіни»):
  ```bash
  ~/pi-setup/toggle-agent.sh list
  ~/pi-setup/toggle-agent.sh enable docker-expert
  ~/pi-setup/toggle-agent.sh disable docker-expert
  ```
* **Список підтримуваних моделей Splash** (тягнеться з GitHub, кеш 24 год):
  ```bash
  ~/pi-setup/list-models.sh              # таблиця: модель | GGUF ID | MLX ID
  ~/pi-setup/list-models.sh --format ids # лише GGUF ID для --model
  ```
* **Логи сервера Splash наживо (швидкість, TTFT, кеш):**
  ```bash
  tail -f /tmp/splash-server.log
  ```
* **Лог автоматичного вимкнення після простою:**
  ```bash
  cat /tmp/splash-shutdown.log
  ```
* **Коректно зупинити Splash негайно (не чекаючи 180 секунд):**
  ```bash
  pkill -TERM -f "server.server.*splash" 2>/dev/null; pkill -TERM -f "splash serve-native" 2>/dev/null
  ```
* **Перезавантажити .ts-плагіни в активному чаті Pi:** `/reload`

---

## Видалення середовища (`uninstall-pi-stack.sh`)

Повне видалення Pi Agent зі всіма компонентами. Виконує 7 кроків з підтвердженням:

```bash
chmod +x ~/pi-setup/uninstall-pi-stack.sh
~/pi-setup/uninstall-pi-stack.sh
```

**Що видаляє:**

| # | Крок | Що видаляє |
|---|---|---|
| 1 | Зупинка процесів | Контейнери Pi Agent, сервер Splash, PID-файли автозупинки |
| 2 | Docker-образ | `pi-python-dev` |
| 3 | Конфіги Pi | `~/.pi-docker/` (models.json, settings.json, extensions, skills, **бекапи `*.bak`**) |
| 4 | Збірка | `~/.pi-docker-build/` (Dockerfile) |
| 5 | Інсталятор | `~/pi-setup/` (pid.sh, інші скрипти) |
| 6 | Аліас | `alias pid=...` + коментар з `~/.zshrc` |
| 7 | Docker system prune | Опціонально — очищує зупинені контейнери та кеш |

> ⚠️ `brew uninstall incoai/tap/splash` та OrbStack **не видаляються** автоматично — залишайте їх для можливих майбутніх встановлень.

Після видалення: `source ~/.zshrc` для застосування змін оболонки.

---

## Вбудований захист (`safety-gate.ts`) та моніторинг

* **Жорстка заборона (без запиту):** читання/зміна будь-яких `.env`-файлів (`.env`, `.env.*`, `*.env`; окрім `.env.example`/`.sample`/`.template`), `.ssh`, `.aws`, `*.pem`, `*.key`, `secrets.*`, `prod.*` — і через read/write/edit, і через bash (читання через `cat`/`rg`/`xxd`/`strings` тощо та запис на `.env`); а також дамп змінних середовища (`printenv`/`env` як команда). Зміни в БД через MCP у неінтерактивному режимі блокуються.
* **Підтвердження (`Yes / No`):** `git push`, `git reset --hard`, клієнти БД (`psql`, `mysql`, `sqlite3`), деструктивні SQL-запити (`DROP`, `TRUNCATE`, `DELETE`, `ALTER`), міграції `alembic`, `rm -rf` та видалення Docker-ресурсів.
* **Індикатор швидкості (`speed-meter.ts`):** виводить актуальну швидкість генерації (`⚡ tok/s`) та час відгуку (`TTFT`) у статус-барі Pi.

---

## Контекст-менеджмент (`pi-smart-compact`)

npm-пакет (деталі встановлення — у розділі «npm-пакети» вище): команда `/smart-compact` — архівування застарілого tool-output під тиском контексту та EESV-компактація з верифікацією; дефолтний пресет pressure-first (компактація, коли сесія idle на ~80% контексту), зміни пресету — `/smart-compact settings`.

---

## Інструмент веб-доступу (`webfetch.ts`)

Реєструє інструмент `webfetch` — завантаження вмісту URL як тексту (HTML → текст з витягнутим `<title>`).

* Zero-dependency: вбудований `fetch` (Node 18+), таймаут 30с, ліміт тіла 5 МБ, обрізка виводу (дефолт 50k символів, параметр `max_length`)
* Бінарні відповіді (зображення, архіви) повертає як опис, не вміст
* Валідація схеми: лише `http`/`https`
* Закриває розрив сумісності: ~37 кастомних агентів у `plugins/agents/` заявляють інструмент `WebFetch`, якого в Pi немає вбудовано

---

## API-ключі та секрети (`.env` → `secrets.env`)

API-ключі для інструментів (`websearch.ts` — Brave Search, та будь-яких інших) налаштовуються через файл `.env` у каталозі інсталятора (`~/pi-setup/`):

1. `cp .env.example .env`
2. Заповніть значення: `BRAVE_API_KEY=...` (безкоштовний ключ — [brave.com/search/api](https://brave.com/search/api/))
3. Запустіть `install-pi-stack.sh` (або `--config-only` — перезбірка образу не потрібна)

Що робить інсталятор із `.env`:

* Парсить рядок-за-рядком (саме `KEY=VALUE`, без `source`/`eval`), перевіряє імена (валідний shell-identifier) і значення (безпечний charset)
* Валідні змінні записує у `~/.pi-docker/secrets.env` (chmod 600), кожен рядок як `export KEY='...'`
* `pid.sh` читає імена з `secrets.env` і прокидає їх у контейнер (`docker -e NAME`) — **нові ключі з `.env` прокинуться автоматично** після повторного запуску інсталятора
* `.env` нікуди не копіюється і не комітиться (`.gitignore`); `safety-gate.ts` блокує агентам читання/запис `*.env` — ключі бачить лише процес запуску, не агент

Як додати нову змінну: допишіть рядок `KEY=VALUE` у `.env` і повторіть інсталятор. Заборонені імена — `PATH`, `HOME`, `USER`, `SHELL` тощо та все на префікс `LD_`/`DYLD_`: інсталятор відхилить їх з попередженням (деталі — у коментарях `.env.example`).

Якщо `.env` відсутній — `secrets.env` не змінюється (видалення `.env` не вбиває вже налаштовані ключі).

---

## Інструмент пошуку (`websearch.ts`)

Реєструє інструмент `websearch` — пошук у вебі, повертає список (заголовок, URL, уривок). Два провайдери:

1. **Brave Search API** — рекомендовано: безкоштовний ключ (2000 запитів/міс) на [brave.com/search/api](https://brave.com/search/api/). Додайте `BRAVE_API_KEY` (або `WEBSEARCH_API_KEY`) у `.env` та повторіть інсталятор (див. розділ «API-ключі та секрети» вище) — інструмент використає його автоматично
2. **DuckDuckGo Lite** — фолбек без ключа: парсинг HTML видачі, реклама відфільтровується. ⚠️ Може повертати challenge (HTTP 202) замість результатів — DDG не любить частих запитів; для надійного пошуку краще ключ Brave

Якщо Brave є, але тимчасово недоступний (напр. 429) — автоматичний фолбек на DuckDuckGo з позначкою у відповіді.

Обмеження: таймаут 30с, ліміт відповіді 2 МБ, `max_results` 1–20 (дефолт 10). Закриває розрив сумісності для ~36 агентів, які заявляють `WebSearch`.
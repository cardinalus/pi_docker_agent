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
├── install-agents.sh      # Модуль агентів: завантажує з GitHub (VoltAgent/awesome-claude-code-subagents) за реєстром plugins/agents.txt → ~/.pi-docker/agent/agents/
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
│   ├── agents.txt         # Реєстр агентів за замовчуванням (category/agent-name, по одному на рядок)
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
    └── agents/            # Активні агенти *.md (завантажуються install-agents.sh з GitHub)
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
   * npm-пакет — новий рядок у `plugins/packages.txt` (формат як аргумент `pi install`, наприклад `npm:@foo/bar`).
2. Запустіть `~/pi-setup/install-plugins.sh` (та/або `install-profiles.sh` / `install-agents.sh`).

Поведінка інсталяції агентів (`install-agents.sh`):
* Активні агенти **завантажуються з GitHub** (VoltAgent/awesome-claude-code-subagents) згідно з реєстром `plugins/agents.txt` (формат рядка: `category/agent-name`; `#` — коментар, порожні рядки ігноруються; за замовчуванням — 10 агентів). Це не роздуває системний промпт усіма типами.
* **Ідемпотентно**: агент, який уже лежить у `~/.pi-docker/agent/agents/` (дефолтний або власний), не перевстановлюється — лише пропускається. Бекапів, перейменувань у `.md.disabled` та питань про «сиріт» немає.
* Невдале завантаження окремого агента (мережа/404/невалідний frontmatter) — лише попередження, решта прогону не переривається; ненульовий код повертається лише якщо відсутній сам реєстр `agents.txt`.
* Якщо задано змінну середовища `GITHUB_TOKEN` — завантаження йдуть з `Authorization: Bearer` (токен передається через временний config-файл curl, не світиться в `ps`). Якщо токен невалідний (raw.githubusercontent.com віддає 404) — скрипт автоматично повторює без авторизації.
* **Глобальні правила** — `plugins/AGENTS.md` (конвенції поведінки + роль Orchestrator) копіюється в `~/.pi-docker/agent/AGENTS.md` разом з агентами, тож відновлюються після повного видалення (`uninstall-pi-stack.sh`) та повторної інсталяції. Якщо файл уже існує — пропускається (локальні кастомізації не перевстановлюються, за аналогією з агентами).
* Якщо `plugins/AGENTS.md` немає — лише попередження ⚠️, інсталяція агентів не падає.

Щоб додати або прибрати агента за замовчуванням — відредагуйте `plugins/agents.txt` і запустіть `~/pi-setup/install-agents.sh`.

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
| **Глобальний** (дефолти для всіх проєктів) | реєстр `plugins/agents.txt` (10 імен) → `install-agents.sh` завантажує з GitHub у `~/.pi-docker/agent/agents/` | активні скрізь; склад — за реєстром `agents.txt` |
| **Project-кастомізація** (для одного проєкту) | каталог `<проєкт>/.pi/agents/*.md` + розширення `project-agents.ts` | додаткові агенти з каталогу VoltAgent стають доступні **тільки цьому проєкту**, глобальний список не чіпається |

Механізм: pi-subagents сканує `<проєкт>/.pi/agents/*.md` з **найвищим пріоритетом**
(project-агент того ж `name` перекриває global). Каталог перечитується при
кожному виклику `Agent` — `/reload` не обов'язковий.

`project-agents.ts` (zero-dependency, копіюється `install-plugins.sh` разом з іншими
розширеннями) реєструє команду `/project-agents`. Жодних манифестів, бекапів чи
матеріалізації на `session_start` немає — project-агент це сам файл у `.pi/agents/`:

```text
/project-agents                        # інтерактивне меню: List / Add / Remove (пікер з пошуком)
/project-agents list                   # встановлені project-агенти (<проєкт>/.pi/agents/*.md)
/project-agents add                    # інтерактивно: категорія → агент → завантаження raw .md
/project-agents add <каталог>/<агент>  # швидке встановлення (напр. add 01-core-development/api-designer)
/project-agents remove                 # пошуковий вибір встановлених агентів та видалення
/project-agents remove <агент>         # швидке видалення
```

Джерело агентів — каталог **VoltAgent/awesome-claude-code-subagents** на GitHub:
перелік категорій та агентів береться з `api.github.com` (contents API), а сам
`.md` — з `raw.githubusercontent.com` (гілка `main`). `add` ідемпотентний: якщо
`<проєкт>/.pi/agents/<агент>.md` уже існує — повідомляє і пропускає, нічого не
перезаписуючи. `remove` видаляє лише project-локальні файли — глобальний каталог
агентів `~/.pi-docker/agent/agents/` не чіпається.

**Rate limit GitHub API:** без авторизації — 60 запитів/год; якщо задано змінну
середовища `GITHUB_TOKEN`, запити йдуть з `Authorization: Bearer` — ліміт 5000
запитів/год. На 403/429 команда показує зрозуміле повідомлення з порадою.

Інтерактивний вибір (меню, `add`, `remove` без імені) реалізовано через pi-tui
`SelectList` у `ctx.ui.custom()`: друк — фільтр (від початку імені), ↑↓ — навігація,
Enter — вибір, Esc — скасування. Фільтр підключено ручно, бо `SelectList.handleInput`
(pi-tui 1.9.1) реагує лише на keybinding-и і ігнорує друковані символи — тому
власний стан фільтра + `setFilter()` у `handleInput` кастом-компонента.

У неінтерактивному режимі (print/json) `add`/`remove` без імені повертають помилку
з підказкою, а меню тихо закривається — вкажіть `<каталог>/<агент>` / `<агент>` явно.

**Git:** джерело істини project-агентів — сам каталог `.pi/agents/`: кожен `*.md`
самодостатній, комітьте потрібні файли у репозиторій проєкту. Манифестів,
бекапів та ігнорованих згенерованих каталогів більше немає.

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
* **Оновити набір агентів** (завантажаться лише записи реєстру `plugins/agents.txt`; уже встановлені пропускаються):
  ```bash
  ~/pi-setup/install-agents.sh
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

> ℹ️ **Project-агенти не видаляються:** `uninstall-pi-stack.sh` НЕ чіпає каталоги `<проєкт>/.pi/agents/` — це дані конкретного проєкту, і uninstaller не може їх перелічити. Якщо потрібне повне очищення, видали `.pi/agents/` вручну в потрібних репо (після uninstall або ні — при повторній інсталяції ці агенти знову працюватимуть).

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
* Закриває розрив сумісності: частина агентів каталогу VoltAgent заявляють інструмент `WebFetch`, якого в Pi немає вбудовано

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
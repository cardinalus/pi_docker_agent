# Локальний Pi Agent у Docker (OrbStack + Splash + M5 Pro)

Модульний комплект для розгортання та відтворення ізольованого середовища розробки на базі **Pi Coding Agent**, локального рушія **Splash** (модель за замовчуванням `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`, контекст **128K**) та контейнерів **OrbStack** із підтримкою Python (`uv`), Docker-in-Docker (DooD) та паралельних субагентів.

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
├── install-plugins.sh     # Модуль плагінів: safety-gate, speed-meter, @tintinweb/pi-subagents
├── install-profiles.sh    # Модуль профілів субагентів (Skills): reviewer, tester, architect
├── uninstall-pi-stack.sh  # Повне видалення середовища (Docker-образ, конфіги, аліас)
├── list-models.sh         # Список моделей, які підтримує Splash (з GitHub, з кешем)
├── models-catalog.conf    # Каталог моделей: контекст та індивідуальні flags запуску
├── pid.sh                 # Робочий скрипт запуску агента в проєкті (генерується автоматично)
└── README.md              # Ця документація

~/.pi-docker/              # Постійне сховище налаштувань, сесій та плагінів Pi між запусками
├── models.conf            # Обрана модель + її flags (генерується, читається pid.sh)
└── agent/
    ├── models.json        # Підключення до Splash (http://localhost:8000/v1, контекст 128K)
    ├── settings.json      # Модель та провайдер за замовчуванням
    ├── extensions/        # Локальні плагіни (safety-gate.ts, speed-meter.ts)
    └── skills/            # Профілі субагентів (reviewer, tester, architect)
```

---

## Встановлення та відтворення з нуля

1. Надайте права на виконання всім скриптам та запустіть головний інсталятор:
   ```bash
   chmod +x ~/pi-setup/*.sh
   ~/pi-setup/install-pi-stack.sh
   ```
   *(Головний скрипт оновить список моделей з GitHub, **запропонує вибрати модель з інтерактивного меню**, збере Docker-образ і викличе `install-plugins.sh` та `install-profiles.sh`).*

   Опції запуску:
   ```bash
   ~/pi-setup/install-pi-stack.sh --model qwen36   # одразу обрати модель з каталогу
   ~/pi-setup/install-pi-stack.sh --model OWNER/REPO:VARIANT  # довільна модель
   ~/pi-setup/install-pi-stack.sh --yes            # без запитань (дефолт Qwen4-35B-A3B)
   ~/pi-setup/install-pi-stack.sh --config-only    # лише конфіги, без збірки Docker
   ```
   Дефолтна модель, якщо нічого не вказати: **`unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`** (128K контексту).

2. Оновіть конфігурацію оболонки:
   ```bash
   source ~/.zshrc
   ```

---

## Як змінити модель, вікно контексту або таймаут

### Моделі: каталог `~/pi-setup/models-catalog.conf`

Кожна модель має **індивідуальні flags запуску** (`--activations` тощо — узгоджено з docs incoai/splash):

```bash
# ім'я|model_id|контекст_K|контекст_lang_K|ОЗП_ГБ|flags|нотатка
"qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|128|128|27|--activations bf16|Дефолт..."
```

> ℹ️ **Поле `контекст_K`** має бути цілим числом (в K токенів) або `auto`.
> Некоректні значення (напр. `128k`, `12a`) інсталятор і `pid.sh` automatisch
> замінюють на `auto` — для `models.json` Pi береться дефолт `MAX_CONTEXT_K` (128K),
> а `splash serve` запускається без `--max-context` (планувальник пам'яті Splash).
>
> Обрана модель та її flags зберігаються в **`~/.pi-docker/models.conf`** —
> `pid.sh` читає цей файл під час **кожного** запуску, тому зміна моделі
> (`install-pi-stack.sh --model ...`) не потребує ручних правок `pid.sh`.

> ⚠️ Не додавайте глобальний `--activations auto` в `pid.sh`: для Qwen4-35B-A3B та Inkling-2-Mini
> Splash свідомо дефолтить `bf16` (int8-шляхи не дають виграшу на prefill і псують якість токенів).

### Покрокова зміна моделі:
1. Перевірте, що є у Splash: `~/pi-setup/list-models.sh` (тягнеться з GitHub, кеш 24 год).
2. Запустіть інсталятор з новою моделлю (Docker-образ уже закешований, оновлення конфігів — кілька секунд):
   ```bash
   pkill -TERM -f "server.server.*splash" 2>/dev/null; pkill -TERM -f "splash serve-native" 2>/dev/null
   ~/pi-setup/install-pi-stack.sh --model qwen36
   ```
3. При наступному виклику **`pid`** Splash автоматично підніметься з новою моделлю та її flags.

### Інші параметри (порт, таймаут простою, дефолт контексту для нових моделей):
винесені на початок файлу **`~/pi-setup/install-pi-stack.sh`** (`SPLASH_PORT`, `IDLE_DELAY_SEC`, `MAX_CONTEXT_K`) — після зміни запустіть інсталятор повторно.

---

## Щоденне використання

1. Перейдіть у директорію вашого проєкту та запустіть агент:
   ```bash
   cd ~/projects/my-python-app
   pid
   ```
2. **Паралельна робота в кількох проєктах:** відкрийте нову вкладку терміналу, перейдіть в інший репозиторій і запустіть `pid` ще раз — новий контейнер підключиться до вже запущеного Splash без дублювання моделі в пам'яті.
3. **Запуск паралельних субагентів усередині проєкту:**
   > *«Запусти паралельно двох субагентів: першого за профілем `reviewer` для аудиту `src/api/`, а другого за профілем `tester` для написання тестів у `tests/`».*

### Життєвий цикл інфраструктури (`pid`)
* **Автозапуск:** Якщо OrbStack або консольний Splash не активні, `pid` підніме сервер у фоні на `http://localhost:8000` і дочекається готовності моделі.
* **Розумне звільнення ОЗП:** Після закриття останнього контейнера Pi вмикається таймер на **180 секунд** (`IDLE_DELAY_SEC`). Якщо не відкрити `pid` знову, скрипт коректно завершить обидва процеси Splash (`server.server` та `splash serve-native`) сигналом `SIGTERM`, збереже KV-кеш на диск і звільнить ~27 ГБ ОЗП.

---

## Обслуговування та корисні команди

* **Оновити або додати плагіни** (без перезбірки Docker-образу):
  ```bash
  ~/pi-setup/install-plugins.sh
  ```
* **Оновити профілі субагентів:**
  ```bash
  ~/pi-setup/install-profiles.sh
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
* **Перезавантажити плагіни в активному чаті Pi:** `/reload`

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
| 3 | Конфіги Pi | `~/.pi-docker/` (models.json, settings.json, extensions, skills) |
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
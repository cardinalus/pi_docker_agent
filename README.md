# Локальний Pi Agent у Docker (OrbStack + Splash + M5 Pro)

Модульний комплект для розгортання та відтворення ізольованого середовища розробки на базі **Pi Coding Agent**, локального рушія **Splash** (модель за замовчуванням `unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M`, контекст **256K**) та контейнерів **OrbStack** із підтримкою Python (`uv`), Docker-in-Docker (DooD) та паралельних субагентів.

## Системні вимоги

* **Залізо:** Mac на базі Apple Silicon (оптимізовано під **M5 Pro, 48 ГБ ОЗП**).
* **ОС:** macOS 26.4 або новіша.
* **Встановлене ПЗ на Mac:**
  * [OrbStack](https://orbstack.dev)
  * Консольний [Splash CLI](https://github.com) (`brew install incoai/tap/splash`)

---

## Структура файлів (`~/pi-setup/`)

```text
~/pi-setup/
├── install-pi-stack.sh    # Головний інсталятор: змінні налаштувань, конфіги, Docker-образ, аліас
├── install-plugins.sh     # Модуль плагінів: safety-gate, speed-meter, @tintinweb/pi-subagents
├── install-profiles.sh    # Модуль профілів субагентів (Skills): reviewer, tester, architect
├── uninstall-pi-stack.sh  # Повне видалення середовища (Docker-образ, конфіги, аліас)
├── pid.sh                 # Робочий скрипт запуску агента в проєкті (генерується автоматично)
└── README.md              # Ця документація

~/.pi-docker/              # Постійне сховище налаштувань, сесій та плагінів Pi між запусками
└── agent/
    ├── models.json        # Підключення до Splash (http://localhost:8000/v1, контекст 256K)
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
   *(Головний скрипт автоматично збере Docker-образ і викличе `install-plugins.sh` та `install-profiles.sh`).*

2. Оновіть конфігурацію оболонки:
   ```bash
   source ~/.zshrc
   ```

---

## Як змінити модель, вікно контексту або таймаут

Усі ключові параметри винесені на початок файлу **`~/pi-setup/install-pi-stack.sh`**:

```bash
DEFAULT_MODEL="unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"
DEFAULT_MODEL_NAME="Qwen3.6 35B-A3B (Splash M5 Pro)"
MAX_CONTEXT_K=256        # Розмір вікна контексту в K (128, 192, 256)
SPLASH_PORT=8000
IDLE_DELAY_SEC=180
```

### Покрокова зміна параметрів:
1. Відкрийте `~/pi-setup/install-pi-stack.sh` та змініть потрібні змінні (`DEFAULT_MODEL`, `MAX_CONTEXT_K` тощо).
2. Коректно зупиніть поточний сервер Splash (якщо він зараз активний):
   ```bash
   pkill -TERM -f "server.server.*splash" 2>/dev/null; pkill -TERM -f "splash serve-native" 2>/dev/null
   ```
3. Застосуйте нову конфігурацію (оскільки Docker-образ уже закешований, оновлення конфігів триватиме кілька секунд):
   ```bash
   ~/pi-setup/install-pi-stack.sh
   ```
4. При наступному виклику **`pid`** Splash автоматично підніметься з новими параметрами.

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

* **Жорстка заборона (без запиту):** читання/зміна `.env` (окрім `.env.example`), `.ssh`, `.aws`, `*.pem`, `*.key`, `secrets.*`, `prod.*`, а також вивід змінних середовища (`printenv`/`env`).
* **Підтвердження (`Yes / No`):** `git push`, `git reset --hard`, клієнти БД (`psql`, `mysql`, `sqlite3`), деструктивні SQL-запити (`DROP`, `TRUNCATE`, `DELETE`, `ALTER`), міграції `alembic`, `rm -rf` та видалення Docker-ресурсів.
* **Індикатор швидкості (`speed-meter.ts`):** виводить актуальну швидкість генерації (`⚡ tok/s`) та час відгуку (`TTFT`) у статус-барі Pi.
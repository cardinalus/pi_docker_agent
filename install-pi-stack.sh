#!/usr/bin/env bash
set -euo pipefail

# Спільні константи (SETUP_DIR, PI_HOME, BUILD_DIR, IMAGE_NAME, PATH) —
# у lib/common.sh. SCRIPT_DIR — щоб знайти lib/ при запуску з будь-якого cwd.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ ! -f "$SCRIPT_DIR/lib/common.sh" ]; then
  echo "❌ Не знайдено $SCRIPT_DIR/lib/common.sh (спільні константи)." >&2
  echo "   Переконайтесь, що каталог lib/ лежить поряд зі скриптом, і повторіть." >&2
  exit 1
fi
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

# ==========================================
# Аргументи запуску
# ==========================================
SELECTED_MODEL=""     # --model <ім'я|id|OWNER/REPO:VARIANT>
ASSUME_YES=0          # --yes: без запитань, дефолтна модель
CONFIG_ONLY=0         # --config-only: лише конфіги + pid.sh, без збірки Docker

usage() {
  cat << USAGE
Використання: install-pi-stack.sh [опції]

  --model NAME|ID     Модель з каталогу (qwen4, qwen36, qwen38, inkling, flash,
                      flint, ornith) або повний ID OWNER/REPO:VARIANT
  --yes               Без запитань: дефолтна модель Qwen4-35B-A3B
  --config-only       Згенерувати конфіги та pid.sh, пропустивши збірку Docker
  -h, --help          Ця довідка
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --model) SELECTED_MODEL="${2:?--model вимагає значення}"; shift 2 ;;
    --model=*) SELECTED_MODEL="${1#*=}"; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --config-only) CONFIG_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "❌ Невідома опція: $1" >&2; usage; exit 1 ;;
  esac
done

# ==========================================
# ОСНОВНІ НАЛАШТУВАННЯ (редагувати тут)
# ==========================================
# Дефолт (використовується, якщо каталог недоступний або модель невідома):
DEFAULT_MODEL="unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"
DEFAULT_MODEL_NAME="Qwen4 35B-A3B (Splash M5 Pro)"
# Контекст для Pi (models.json), якщо для моделі не вказано інший у каталозі:
MAX_CONTEXT_K=128
# Пороги компактації — у % від вікна обраної моделі (обчислення біля
# MAX_CONTEXT_TOKENS нижче). Абсолютні значення не підходять: для моделі
# з контекстом, меншим за резерв, компактація спрацьовує безперервно.
# 20%/15% — рідші компакти, ніж за старих фіксованих 45000/30000
# (тригер ~80% вікна замість ~66%; база після компакту ~15% замість ~23%).
COMPACTION_RESERVE_PCT=20
COMPACTION_KEEP_RECENT_PCT=15
# Ліміт генерації на відповідь (maxTokens у models.json); далі кліпиться
# від (вікно − reserve), щоб генерація вміщалась навіть на межі компактації
MAX_OUTPUT_TOKENS=16384
SPLASH_PORT=8000
IDLE_DELAY_SEC=180

# Канонічний перелік моделей та їх flags запуску — у models-catalog.conf
# ==========================================

CATALOG_FILE="$SETUP_DIR/models-catalog.conf"
MODEL_FLAGS=""
MODEL_CTX="auto"
MODEL_RAM_GB=0

echo "🚀 Починаю розгортання середовища Pi Agent + Splash + OrbStack..."
mkdir -p "$SETUP_DIR" "$PI_HOME/agent/extensions" "$BUILD_DIR"

if ! command -v splash >/dev/null 2>&1; then
  echo "⚠️ Увага: консольний 'splash' не знайдено в PATH."
  echo "Встановіть його командою: brew install incoai/tap/splash"
fi

# 1/9. Копіювання допоміжних файлів у SETUP_DIR
echo "1/9. Копіювання допоміжних файлів у $SETUP_DIR..."
for f in models-catalog.conf list-models.sh install-plugins.sh install-profiles.sh install-agents.sh uninstall-pi-stack.sh README.md; do
  if [ -f "$SCRIPT_DIR/$f" ]; then
    if [ "$SCRIPT_DIR/$f" != "$SETUP_DIR/$f" ]; then
      cp "$SCRIPT_DIR/$f" "$SETUP_DIR/$f"
    fi
    case "$f" in *.sh) chmod +x "$SETUP_DIR/$f" ;; esac
  fi
done

# Каталог плагінів (розширення, профілі, список npm-пакетів)
if [ -d "$SCRIPT_DIR/plugins" ]; then
  if [ "$SCRIPT_DIR/plugins" != "$SETUP_DIR/plugins" ]; then
    rm -rf "$SETUP_DIR/plugins"
    cp -R "$SCRIPT_DIR/plugins" "$SETUP_DIR/plugins"
  else
    # Запуск прямо з ~/pi-setup: копіювання на самих себе спочатку видалило
    # єдину копію plugins/ (rm -rf), а потім cp впав би з неіснуючого джерела
    echo "   ℹ️  plugins/ уже лежить у $SETUP_DIR — копіювання пропущено."
  fi
fi

# Спільні константи: копіюємо до SETUP_DIR, щоб uninstall міг source-ити
# lib/common.sh і звідти (у т.ч. після перезапуску з tmp-копії).
# Порівнюємо шляхи: якщо джерело == призначення, cp на себе впав би з помилкою.
mkdir -p "$SETUP_DIR/lib"
if [ "$SCRIPT_DIR/lib/common.sh" != "$SETUP_DIR/lib/common.sh" ]; then
  cp "$SCRIPT_DIR/lib/common.sh" "$SETUP_DIR/lib/common.sh"
fi

# Завантаження каталогу моделей (нечинковий: якщо файлу немає — дефолтна модель)
MODELS_CATALOG=()
if [ -f "$CATALOG_FILE" ]; then
  # shellcheck source=/dev/null
  . "$CATALOG_FILE"
fi

catalog_entry_field() { printf '%s' "$1" | cut -d'|' -f"$2"; }
# Екранування для вставки рядка у JSON-значення (захист від " у назвах моделей)
json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

catalog_find() { # $1 = ім'я або id; друкує запис або повертає 1
  local entry e id nm
  for e in ${MODELS_CATALOG[@]+"${MODELS_CATALOG[@]}"}; do
    id="$(catalog_entry_field "$e" 2)"; nm="$(catalog_entry_field "$e" 1)"
    if [ "$id" = "$1" ] || [ "$nm" = "$1" ]; then printf '%s' "$e"; return 0; fi
  done
  return 1
}

# 2/9. Вибір моделі
echo "2/9. Вибір моделі..."

MENU_IDS=()
MENU_LABELS=()
menu_add() { # id, підпис — без дублікатів
  local existing
  for existing in ${MENU_IDS[@]+"${MENU_IDS[@]}"}; do
    [ "$existing" = "$1" ] && return 0
  done
  MENU_IDS+=("$1"); MENU_LABELS+=("$2")
}

# Свіжий список з GitHub (онлайн: кеш 24 год у list-models.sh)
LIST_TSV=""
if [ -x "$SETUP_DIR/list-models.sh" ]; then
  LIST_TSV="$("$SETUP_DIR/list-models.sh" --refresh --format tsv 2>/dev/null || true)"
fi

# 1) Спершу записи каталогу (містять індивідуальні flags)
if [ ${#MODELS_CATALOG[@]} -gt 0 ]; then
  local_entry=""
  for local_entry in "${MODELS_CATALOG[@]}"; do
    menu_add "$(catalog_entry_field "$local_entry" 2)" \
      "$(catalog_entry_field "$local_entry" 1) | $(catalog_entry_field "$local_entry" 2) | $(catalog_entry_field "$local_entry" 7)"
  done
fi
# 2) Додатково — моделі зі свіжого GitHub-списку, яких немає в каталозі
if [ -n "$LIST_TSV" ]; then
  while IFS=$'\t' read -r fam_name gguf_id _mlx; do
    [ -n "$gguf_id" ] || continue
    menu_add "$gguf_id" "$fam_name | $gguf_id | (не в каталозі: контекст auto, flags за замовчуванням)"
  done << LISTEOF
$LIST_TSV
LISTEOF
fi

# Визначаємо, який запис буде дефолтом (перший у каталозі або --model)
DEFAULT_ENTRY="$(catalog_find qwen4 2>/dev/null || true)"
[ -z "$DEFAULT_ENTRY" ] && [ ${#MENU_IDS[@]} -gt 0 ] && DEFAULT_ENTRY="|${MENU_IDS[0]}|||0||"

SELECTED_ENTRY=""

if [ -n "$SELECTED_MODEL" ]; then
  # Явний вибір через --model
  if SELECTED_ENTRY="$(catalog_find "$SELECTED_MODEL" || true)" && [ -n "$SELECTED_ENTRY" ]; then
    :
  # Обмежений charset (захист 1 з 2): ID модели потрапляє у models.conf як
  # значення під лапками, який pid.sh source-ить як shell-код — тому забороняємо
  # $ ` ( ) " \ ; та пробіли, інакше це ін'єкція виконання при кожному запуску pid.
  # Слешів у OWNER/REPO/variant не буває — формати HF/GGUF такі; подвійний слеш відкидається.
  elif printf '%s' "$SELECTED_MODEL" | grep -qE '^[A-Za-z0-9._@+-]+/[A-Za-z0-9._-]+:[A-Za-z0-9._+-]+$'; then
    # Довільний ID OWNER/REPO:VARIANT поза каталогом
    SELECTED_ENTRY="custom|$SELECTED_MODEL|auto|auto|0||Модель із --model"
  else
    echo "❌ Модель '$SELECTED_MODEL' не знайдена в каталозі ($(basename "$CATALOG_FILE"))"
    echo "   і не є ID у форматі OWNER/REPO:VARIANT. Перевір: $SETUP_DIR/list-models.sh" >&2
    exit 1
  fi
elif [ "$ASSUME_YES" -eq 1 ] || [ ! -t 0 ]; then
  # --yes або неінтерактивний запуск: дефолт без запитань
  SELECTED_ENTRY="$DEFAULT_ENTRY"
  echo "   Обрано дефолт без запитань."
else
  # Інтерактивне меню
  echo "📋 Доступні моделі Splash:"
  i=1
  while [ "$i" -le ${#MENU_IDS[@]} ]; do
    idx=$((i - 1))
    marker=""
    [ "${MENU_IDS[$idx]}" = "$(catalog_entry_field "$DEFAULT_ENTRY" 2)" ] && marker=" ← дефолт"
    printf "  %2d) %s%s\n" "$i" "${MENU_LABELS[$idx]}" "$marker"
    i=$((i + 1))
  done
  if [ ${#MENU_IDS[@]} -eq 0 ]; then
    echo "   ⚠️ Каталог і GitHub-список недоступні — використовується дефолт $DEFAULT_MODEL"
    SELECTED_ENTRY="$DEFAULT_ENTRY"
  else
    printf "Введіть номер моделі [Enter = дефолт]: "
    read -r CHOICE || CHOICE=""
    if [ -z "$CHOICE" ]; then
      SELECTED_ENTRY="$DEFAULT_ENTRY"
    elif printf '%s' "$CHOICE" | grep -qE '^[0-9]+$' && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le ${#MENU_IDS[@]} ]; then
      sel_id="${MENU_IDS[$((CHOICE - 1))]}"
      if SELECTED_ENTRY="$(catalog_find "$sel_id" || true)" && [ -n "$SELECTED_ENTRY" ]; then
        :
      else
        SELECTED_ENTRY="custom|$sel_id|auto|auto|0||Модель із GitHub-списку"
      fi
    else
      echo "❌ Невірний вибір '$CHOICE' — використовую дефолт."
      SELECTED_ENTRY="$DEFAULT_ENTRY"
    fi
  fi
fi

# Застосовуємо обраний запис до змінних генерації
if [ -n "$SELECTED_ENTRY" ]; then
  DEFAULT_MODEL="$(catalog_entry_field "$SELECTED_ENTRY" 2)"
  MODEL_FLAGS="$(catalog_entry_field "$SELECTED_ENTRY" 6)"
  MODEL_CTX="$(catalog_entry_field "$SELECTED_ENTRY" 3)"
  MODEL_RAM_GB="$(catalog_entry_field "$SELECTED_ENTRY" 5)"
  case "$MODEL_CTX" in ''|*[!0-9]*) MODEL_CTX="auto" ;; esac
  # Читабельна назва: сімейство з GitHub-списку, інакше ім'я з каталогу
  FAMILY_NAME="$(printf '%s\n' "$LIST_TSV" | awk -F'\t' -v id="$DEFAULT_MODEL" '$2 == id { print $1; exit }')"
  [ -n "$FAMILY_NAME" ] || FAMILY_NAME="$(catalog_entry_field "$SELECTED_ENTRY" 1)"
  [ -n "$FAMILY_NAME" ] || FAMILY_NAME="$DEFAULT_MODEL"
  DEFAULT_MODEL_NAME="$FAMILY_NAME (Splash M5 Pro)"
  case "$MODEL_RAM_GB" in ''|*[!0-9]*) MODEL_RAM_GB=0 ;; esac
  if [ "$MODEL_RAM_GB" -ge 44 ]; then
    echo "⚠️ Увага: для цієї моделі потрібно ~${MODEL_RAM_GB} ГБ ОЗП — можливий обмін на SSD і сповільнення."
  fi
fi

# Контекстне вікно для models.json (Pi вимагає число; "auto" → дефолт MAX_CONTEXT_K)
CTX_FOR_PI_K="$MAX_CONTEXT_K"
[ "$MODEL_CTX" != "auto" ] && CTX_FOR_PI_K="$MODEL_CTX"
# Захист від контексту "0" у каталозі (санітизер вище пропускає "0" — це цифри):
# інакше вікно 0, резерви 0 і models.json з нульовим контекстом
[ "$CTX_FOR_PI_K" -lt 1 ] && CTX_FOR_PI_K="$MAX_CONTEXT_K"
MAX_CONTEXT_TOKENS=$((CTX_FOR_PI_K * 1024))
# Пороги компактації — від відсотка вікна обраної моделі (COMPACTION_*_PCT)
RESERVE_TOKENS=$((MAX_CONTEXT_TOKENS * COMPACTION_RESERVE_PCT / 100))
KEEP_RECENT_TOKENS=$((MAX_CONTEXT_TOKENS * COMPACTION_KEEP_RECENT_PCT / 100))
# maxTokens: дефолт MAX_OUTPUT_TOKENS, але не більше (вікно − резерв компактації);
# підлога 1024 — для хибно малих вікон із каталогу
MAX_OUTPUT_FOR_PI=$((MAX_CONTEXT_TOKENS - RESERVE_TOKENS))
[ "$MAX_OUTPUT_FOR_PI" -gt "$MAX_OUTPUT_TOKENS" ] && MAX_OUTPUT_FOR_PI="$MAX_OUTPUT_TOKENS"
[ "$MAX_OUTPUT_FOR_PI" -lt 1024 ] && MAX_OUTPUT_FOR_PI=1024

echo "📦 Модель: $DEFAULT_MODEL | Контекст: ${CTX_FOR_PI_K}K ($MAX_CONTEXT_TOKENS токенів) | Flags: ${MODEL_FLAGS:-—}"

# --- Read-merge settings.json: інсталятор НЕ має перетирати налаштування
# користувача (packages, keybindings, кастомні моделі) при повторному запуску
# та при --config-only. Та сама ідея, що й реєстрація npm-пакетів у
# install-plugins.sh, але node тут на хості: docker-образу на цьому кроці
# ще може не існувати (збірка — крок 5).
_PI_MERGE_JS='
const fs = require("fs");
const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const merge = (base, over) => {
  if (!isObj(over)) return over;
  const out = Object.assign({}, isObj(base) ? base : {});
  for (const k of Object.keys(over)) {
    out[k] = isObj(out[k]) && isObj(over[k]) ? merge(out[k], over[k]) : over[k];
  }
  return out;
};
const target = process.argv[1];
// Без цільового шляху краще впасти, ніж тихо перезаписати не туди
if (typeof target !== "string" || target === "") process.exit(2);
const incoming = JSON.parse(fs.readFileSync(0, "utf8"));
let cur = {};
if (fs.existsSync(target)) cur = JSON.parse(fs.readFileSync(target, "utf8"));
process.stdout.write(JSON.stringify(merge(cur, incoming), null, 2) + "\n");
'

merge_json_into() { # $1 = шлях до JSON-файлу; новий об'єкт у stdin (deep-merge зверху)
  local target="$1" incoming tmp
  incoming="$(cat)"
  mkdir -p "$(dirname "$target")"
  if [ ! -f "$target" ]; then
    printf '%s\n' "$incoming" > "$target"
    return 0
  fi
  if ! command -v node >/dev/null 2>&1; then
    # Немає node на хості — не чим мерджити: перезапис з бекапом, щоб не втратити дані
    cp "$target" "$target.bak"
    printf '%s\n' "$incoming" > "$target"
    echo "   ⚠️  node не знайдено — '$target' перезаписано (бекап: $target.bak)." >&2
    return 0
  fi
  tmp="$(mktemp)"
  # На пошкодженому (malformed) JSON node падає з ненульовим кодом → бекап старому, пишемо новий
  if printf '%s\n' "$incoming" | node -e "$_PI_MERGE_JS" "$target" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    mv "$tmp" "$target"
  else
    rm -f "$tmp"
    cp "$target" "$target.bak"
    printf '%s\n' "$incoming" > "$target"
    echo "   ⚠️  '$target' — невалідний JSON або помилка мерджу — перезаписано (бекап: $target.bak)." >&2
  fi
}

# 3/9. Конфігурація моделі та налаштувань Pi за замовчуванням
echo "3/9. Налаштування моделі за замовчуванням (localhost:$SPLASH_PORT)..."
cat << EOF | merge_json_into "$PI_HOME/agent/settings.json"
{
  "defaultProvider": "splash",
  "defaultModel": "$(json_escape "$DEFAULT_MODEL")",
  "compaction": {
    "enabled": true,
    "reserveTokens": $RESERVE_TOKENS,
    "keepRecentTokens": $KEEP_RECENT_TOKENS
  }
}
EOF

cat << EOF > "$PI_HOME/agent/models.json"
{
  "providers": {
    "splash": {
      "baseUrl": "http://localhost:${SPLASH_PORT}/v1",
      "api": "openai-completions",
      "apiKey": "splash",
      "compat": {
        "supportsDeveloperRole": false,
        "supportsReasoningEffort": false
      },
      "models": [
        {
          "id": "$(json_escape "$DEFAULT_MODEL")",
          "name": "$(json_escape "$DEFAULT_MODEL_NAME")",
          "contextWindow": $MAX_CONTEXT_TOKENS,
          "maxTokens": $MAX_OUTPUT_FOR_PI
        }
      ]
    }
  }
}
EOF

# Файл runtime-конфігурації для pid.sh: модель + її індивідуальні flags
# (джерело істини для splash serve; змінюється без регенерації pid.sh)
cat > "$PI_HOME/models.conf" << EOF
# Згенеровано install-pi-stack.sh $(date '+%Y-%m-%d %H:%M')
# Не редагуйте вручну: змініть каталог models-catalog.conf та перевстановіть,
# або скористайтесь switch-model.sh (у майбутньому)
# Захист 2 з 2 (defense-in-depth): models.conf source-иться як shell-код,
# тому навіть якщо ID прийшов не через --model (напр. з GitHub-списку),
# прибираємо символи, що розривають лапки або запускають підстановки
SPLASH_MODEL="$(printf '%s' "$DEFAULT_MODEL" | tr -d '"\\$`')"
# Назва/flags читаються як shell-код у pid.sh — прибираємо лапки, зворотний слеш,
# $ та backtick: перші розривають кав'ячки в models.conf, інші два запускають
# підстановки/команди при source (імені може прийти з GitHub-списку — не довіряємо)
SPLASH_MODEL_NAME="$(printf '%s' "$DEFAULT_MODEL_NAME" | tr -d '"\\$`')"
SPLASH_CONTEXT_K="$MODEL_CTX"
SPLASH_EXTRA_ARGS="$(printf '%s' "$MODEL_FLAGS" | tr -d '"')"
EOF

# --- API-ключі: .env → $PI_HOME/secrets.env (chmod 600) ---------------------
# .env лежить у вихідному каталозі (SCRIPT_DIR) і НАМИСНЕ не копіюється у
# SETUP_DIR: секретний файл не тиражуємо по диску. Парсинг — рядок-за-рядком,
# БЕЗ source/eval: .env — це дані, а не код (на відміну від models.conf), тож
# жоден невалідний чи підозрілий рядок не може виконатись і не ламає запуск.
parse_env_to_secrets() { # $1 = джерело (.env), $2 = призначення (secrets.env);
  # у stdout друкує ЛИШЕ імена змінних (значення — ніколи: виводу не буває в логах)
  local src="$1" dst="$2"
  local line key val names="" lineno=0 tmp
  tmp="$(mktemp)"
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line="${line%$'\r'}"   # терпимо CRLF (файл міг відкритись редактором з іншої ОС)
    # Знімаємо провідні пробіли (bash 3.2-шлях без ${var:1}); порожні рядки і
    # коментарі — пропускаємо мовчки
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      ''|'#'*) continue ;;
    esac
    # Приймаємо лише KEY=VALUE (знімання лапок — окремим кроком нижче)
    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
    else
      # Рядок НЕ друкуємо: у ньому може бути значення. Тільки номер.
      echo "⚠️  .env:$lineno — невалідний рядок (очікувався формат KEY=VALUE), пропущено" >&2
      continue
    fi
    # Зняти зовнішні лапки, якщо вони парні (KEY="VALUE" / KEY='VALUE')
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\')  val="${val#\'}"; val="${val%\'}" ;;
    esac
    # Deny-list: ці імена ламають роботу контейнера/хоста, якщо переписати їх
    # через -e (LD_*/DYLD_ — ще й підміну бібліотек; BASH_ENV/ENV — виконання
    # коду кожним non-interactive bash; readonly-імена — вб'ють source у pid.sh
    # під set -e)
    case "$key" in
      PATH|HOME|USER|LOGNAME|SHELL|PWD|OLDPWD|IFS|SHLVL|TERM|HOSTNAME|PAGER|EDITOR|VISUAL|_|BASH_ENV|ENV|UID|EUID|PPID|SHELLOPTS|BASHOPTS|RANDOM|SECONDS|LINENO)
        echo "⚠️  .env:$lineno — $key у deny-list (системна змінна), пропущено" >&2
        continue ;;
      LD_*|DYLD_*)
        echo "⚠️  .env:$lineno — $key у deny-list (префікс LD_/DYLD_), пропущено" >&2
        continue ;;
    esac
    if [ -z "$val" ]; then
      echo "⚠️  .env:$lineno — $key має порожнє значення, пропущено (заповніть у .env)" >&2
      continue
    fi
    # Allow-list charset: API-ключі — base64/hex/URL-подібні. З таким набором
    # значення не може розірвати одинарні лапки запису нижче і не містить
    # $ ` \\ ; — тому жодна підстановка/команда не виконається, а escaping
    # не потрібен (тому нижче пишемо просто export KEY='значення')
    case "$val" in
      *[!A-Za-z0-9._:/+=@%,-]*)
        # Показуємо ТІЛЬКИ ім'я змінної — значення потенційно секретне
        echo "⚠️  .env:$lineno — $key: значення з забороненими символами, пропущено" >&2
        continue ;;
    esac
    printf "export %s='%s'\n" "$key" "$val" >> "$tmp"
    names="${names:+$names, }$key"
  done < "$src"
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    return 1   # жодної валідної змінної — секрети не перезаписуємо
  fi
  mkdir -p "$(dirname "$dst")"
  # chmod ДО mv: файл у кінцевому шляху ніколи не існує з відкритими правами
  chmod 600 "$tmp"
  mv "$tmp" "$dst"
  printf '%s' "$names"
}

SECRETS_SRC="$SCRIPT_DIR/.env"
SECRETS_DST="$PI_HOME/secrets.env"
# .env — єдине джерело істини: secrets.env перегенеровується ЦІЛКОМ при
# кожному інсталяторі. Видалили ключ з .env → він зникне з secrets.env при
# наступній перевстановці (це навмисно: інакше старі секрести лишались би
# нескінченно після відкликання ключа)
# PI_HOME може ще не існувати (перший запуск) — функції потрібен каталог призначення
mkdir -p "$PI_HOME"
echo "🔑 API-ключі (.env → $SECRETS_DST)..."
if [ -f "$SECRETS_SRC" ]; then
  # Присвоєння з if: ненульовий код parse_env_to_secrets не вбиває set -e
  if SECRET_NAMES="$(parse_env_to_secrets "$SECRETS_SRC" "$SECRETS_DST")"; then
    echo "✅ З .env підхоплено: $SECRET_NAMES"
  else
    echo "⚠️  .env є, але в ньому немає жодної валідної змінної — секрети не змінено"
    if [ -f "$SECRETS_DST" ]; then
      echo "   （залишено існуючий secrets.env）"
    fi
  fi
else
  # Ідемпотентність: .env видалили — уже налаштовані секрети лишаються чинними
  echo "ℹ️  .env не знайдено — секрети не оновлено"
  if [ -f "$SECRETS_DST" ]; then
    echo "   （залишено існуючий secrets.env）"
  fi
fi

# 4/9. Створення скрипту запуску pid.sh
echo "4/9. Створення скрипту запуску $SETUP_DIR/pid.sh..."
cat << 'EOF' > "$SETUP_DIR/pid.sh"
#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

IMAGE_NAME="__IMAGE_NAME__"
PI_HOME="$HOME/.pi-docker"
MODELS_CONF="$PI_HOME/models.conf"
if [ ! -f "$MODELS_CONF" ]; then
  echo "❌ $MODELS_CONF не знайдено. Запустіть install-pi-stack.sh повторно."
  exit 1
fi
# . "$MODELS_CONF" визначає: SPLASH_MODEL, SPLASH_MODEL_NAME, SPLASH_CONTEXT_K, SPLASH_EXTRA_ARGS
. "$MODELS_CONF"

# API-ключі та інші секрети: окремий файл 600. Ключі прокидаються в оточення
# КОНТЕЙНЕРА (їх читає websearch.ts), а доступ агентів до самого secrets.env
# блокує safety-gate (regex на *.env). Імена змінних читаються з файлу — нові
# ключі з .env прокинуться автоматично, без редагування pid.sh.
SECRETS_ENV="$PI_HOME/secrets.env"
DOCKER_ENV_ARGS=()
if [ -f "$SECRETS_ENV" ]; then
  # source: кладе змінні в оточення pid.sh (bare -e NAME прокидає ЛИШЕ задані);
  # sed витягує імена тих самих export-рядків у масив аргументів docker.
  # sed -n s/// портативний між BSD (macOS) і GNU.
  . "$SECRETS_ENV"
  while IFS= read -r _name; do
    DOCKER_ENV_ARGS+=(-e "$_name")
  done < <(sed -n "s/^export \([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p" "$SECRETS_ENV")
fi

SPLASH_PORT=__SPLASH_PORT__
SPLASH_LOG="/tmp/splash-server.log"
SHUTDOWN_PID_FILE="/tmp/splash-shutdown.pid"
SHUTDOWN_LOG="/tmp/splash-shutdown.log"
IDLE_DELAY_SEC=__IDLE_DELAY_SEC__

cancel_scheduled_shutdown() {
  if [ -f "$SHUTDOWN_PID_FILE" ]; then
    OLD_PID=$(cat "$SHUTDOWN_PID_FILE" 2>/dev/null || true)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
      kill "$OLD_PID" 2>/dev/null || true
    fi
    rm -f "$SHUTDOWN_PID_FILE"
  fi
}

cleanup() {
  ACTIVE_CONTAINERS=$(docker ps -q --filter "label=pi-agent-session=true" 2>/dev/null || true)

  if [ -z "$ACTIVE_CONTAINERS" ]; then
    if lsof -iTCP:"$SPLASH_PORT" -sTCP:LISTEN >/dev/null 2>&1 || pgrep -f "splash serve-native" >/dev/null 2>&1; then
      cancel_scheduled_shutdown
      echo -e "\n⏳ Контейнер Pi зупинено. Splash автоматично вимкнеться через ${IDLE_DELAY_SEC}с (якщо не запустити Pi знову)."

      nohup env PATH="$PATH" bash -c "
        sleep $IDLE_DELAY_SEC
        if [ -z \"\$(docker ps -q --filter 'label=pi-agent-session=true' 2>/dev/null)\" ]; then
          PORT_PIDS=\$(lsof -t -iTCP:$SPLASH_PORT -sTCP:LISTEN 2>/dev/null || true)
          for p in \$PORT_PIDS; do
            pkill -TERM -P \$p 2>/dev/null || true
            kill -TERM \$p 2>/dev/null || true
          done
          pkill -TERM -f 'splash serve-native' 2>/dev/null || true
          echo \"\$(date): Splash коректно зупинено після простою.\" >> '$SHUTDOWN_LOG'
        fi
        rm -f '$SHUTDOWN_PID_FILE'
      " >/dev/null 2>&1 &

      echo $! > "$SHUTDOWN_PID_FILE"
    fi
  else
    echo -e "\nℹ️ Інша сесія Pi Agent ще активна — Splash залишається працювати."
  fi
}

_CLEANED=0

cleanup_guarded() {
  [ "$_CLEANED" -eq 1 ] && return 0
  _CLEANED=1
  cleanup
}

trap 'cleanup_guarded; exit 130' INT TERM
trap cleanup_guarded EXIT
cancel_scheduled_shutdown

# Перевірка та запуск OrbStack
if ! docker info >/dev/null 2>&1; then
  echo "⏳ Запуск OrbStack..."
  open -a OrbStack
  while ! docker info >/dev/null 2>&1; do sleep 1; done
fi

# Перевірка та фоновий запуск консольного Splash
if ! curl -s "http://localhost:${SPLASH_PORT}/v1/models" >/dev/null 2>&1; then
  if ! command -v splash >/dev/null 2>&1; then
    echo "❌ Консольний 'splash' не знайдено. Встановіть його: brew install incoai/tap/splash"
    exit 1
  fi

  # Нечіткі значення (помилкові записи в models.conf) → auto, а не падіння арифметики
  case "$SPLASH_CONTEXT_K" in ''|*[!0-9]*) SPLASH_CONTEXT_K="auto" ;; esac
  echo "🚀 Запускаю Splash ($SPLASH_MODEL, контекст $SPLASH_CONTEXT_K) у фоні на порту $SPLASH_PORT..."
  # Індивідуальні flags моделі з models.conf (безпечне розкриття під set -u)
  SPLASH_MODEL_ARGS=()
  if [ -n "$SPLASH_EXTRA_ARGS" ]; then
    # read -ra: розкриття без glob-розширення і без зламаних лапок
    read -ra SPLASH_MODEL_ARGS <<< "$SPLASH_EXTRA_ARGS"
  fi
  SPLASH_CONTEXT_ARGS=()
  if [ "$SPLASH_CONTEXT_K" != "auto" ]; then
    SPLASH_CONTEXT_TOKENS=$((SPLASH_CONTEXT_K * 1024))
    SPLASH_CONTEXT_ARGS=(--max-context "$SPLASH_CONTEXT_TOKENS")
  fi

  # Глобальні flags однакові для всіх моделей; --activations НЕ передаємо
  # глобально — він індивідуальний (у каталозі) і має залишитись дефолтним
  # для сімейств, де Splash сам обрав bf16 (Qwen4-35B-A3B, Inkling-2-Mini)
  nohup splash serve \
    --host 127.0.0.1 \
    --port "$SPLASH_PORT" \
    --model "$SPLASH_MODEL" \
    --language-only \
    --kv-format int8 \
    --persistent-cache \
    --idle-release off \
    ${SPLASH_MODEL_ARGS[@]+"${SPLASH_MODEL_ARGS[@]}"} \
    ${SPLASH_CONTEXT_ARGS[@]+"${SPLASH_CONTEXT_ARGS[@]}"} > "$SPLASH_LOG" 2>&1 &

  echo -n "⏳ Очікування готовності моделі на M5 Pro"
  MAX_RETRIES=60
  COUNT=0

  while ! curl -s "http://localhost:${SPLASH_PORT}/v1/models" >/dev/null 2>&1; do
    sleep 1
    echo -n "."
    COUNT=$((COUNT + 1))
    if [ "$COUNT" -ge "$MAX_RETRIES" ]; then
      echo -e "\n❌ Помилка: Splash не запустився за $MAX_RETRIES секунд."
      echo "Останні рядки логу ($SPLASH_LOG):"
      tail -n 15 "$SPLASH_LOG"
      exit 1
    fi
  done
  echo -e "\n✅ Splash готовий до роботи!"
else
  # Сервер на порту вже відповідає — переконатись, що це саме Splash, а не чужий сервіс
  if ! pgrep -f "splash serve" >/dev/null 2>&1; then
    echo "❌ Порт $SPLASH_PORT зайнятий іншим сервісом (не Splash)."
    echo "   Звільніть порт або змініть SPLASH_PORT у install-pi-stack.sh."
    exit 1
  fi
fi

# Запуск контейнера з Pi Agent у режимі --net=host
# Захист docker.sock: якщо сокет ще не створений (OrbStack щойно стартував),
# контейнер запускається без DooD замість падіння скрипта
DOCKER_SOCK="/var/run/docker.sock"
DOCKER_EXTRA_ARGS=()
if [ -S "$DOCKER_SOCK" ]; then
  # GID групи сокета (BSD-синтаксис stat у macOS); пустий, якщо не визначити
  DOCKER_GID="$(stat -f '%g' "$DOCKER_SOCK" 2>/dev/null || true)"
  DOCKER_EXTRA_ARGS=(-v "$DOCKER_SOCK:$DOCKER_SOCK")
  if [[ "$DOCKER_GID" =~ ^[0-9]+$ ]]; then
    DOCKER_EXTRA_ARGS=(--group-add "$DOCKER_GID" "${DOCKER_EXTRA_ARGS[@]}")
  fi
else
  echo "⚠️ Увага: $DOCKER_SOCK не знайдено — контейнер буде запущено без доступу до Docker-демона хоста."
fi

# Прокидуємо API-ключі в контейнер: websearch.ts читає BRAVE_API_KEY /
# WEBSEARCH_API_KEY з оточення контейнера; повний перелік — динамічний
# (DOCKER_ENV_ARGS з secrets.env, див. на початку скрипта). Bare -e NAME:
# docker прокидає змінну ЛИШЕ якщо вона задана; немає secrets.env — масив
# порожній, і запуск без ключів не ламається.
docker run -it --rm \
  --net=host \
  --label "pi-agent-session=true" \
  ${DOCKER_ENV_ARGS[@]+"${DOCKER_ENV_ARGS[@]}"} \
  ${DOCKER_EXTRA_ARGS[@]+"${DOCKER_EXTRA_ARGS[@]}"} \
  -v "$(pwd):$(pwd)" \
  -w "$(pwd)" \
  -v "$PI_HOME:/home/node/.pi" \
  "$IMAGE_NAME" "$@"
EOF

# Підставляємо значення змінних у згенерований pid.sh через заміни bash
# (без sed: портативно між BSD/GNU та без ризиків delimітера)
# (модель та її flags більше не підставляються — pid.sh читає models.conf)
_pid_content=$(cat "$SETUP_DIR/pid.sh")
_pid_content=${_pid_content//__IMAGE_NAME__/$IMAGE_NAME}
_pid_content=${_pid_content//__SPLASH_PORT__/$SPLASH_PORT}
_pid_content=${_pid_content//__IDLE_DELAY_SEC__/$IDLE_DELAY_SEC}
printf '%s\n' "$_pid_content" > "$SETUP_DIR/pid.sh"

chmod +x "$SETUP_DIR/pid.sh"

if [ "$CONFIG_ONLY" -eq 1 ]; then
  echo "🛑 --config-only: збірку Docker, плагіни та аліас пропущено."
  exit 0
fi

# 5/9. Збірка Docker-образу
echo "5/9. Збірка Docker-образу ($IMAGE_NAME)..."
if ! docker info >/dev/null 2>&1; then
  echo "⏳ Запускаю OrbStack для збірки образу..."
  open -a OrbStack
  while ! docker info >/dev/null 2>&1; do sleep 1; done
fi

cat << 'EOF' > "$BUILD_DIR/Dockerfile"
FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    ripgrep \
    fd-find \
    python3 \
    python3-venv \
    python3-pip \
    build-essential \
    && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /bin/
COPY --from=docker:cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker:cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose

# Пакети встановлюються сюди як root: у runtime-контейнері користувач 'node'
# не має прав на запис /usr/local/lib/node_modules, а контейнер --rm
# втрачає будь-що, встановлене всередині.
# Увага: @mariozechner/pi-coding-agent застарілий (deprecated) — тільки @earendil-works/*.
# NPM_CACHE_BUST — cache-bust для цього шару: скрипт передає унікальне значення
# при кожному запуску, тож pi оновлюється до latest замість використання
# закешованого шару. ВАЖЛИВО: ARG мусить стояти саме перед цим RUN — інакше
# інвалідуватиметься і весь ланцюг шарів попереду (apt/uv) і збірка сповільниться.
ARG NPM_CACHE_BUST
RUN npm install -g @earendil-works/pi-coding-agent @tintinweb/pi-subagents pi-smart-compact


USER node
WORKDIR /workspace

ENTRYPOINT ["pi"]
EOF

# Унікальне значення на кожен запуск: інвалідує лише npm-шар (див. коментар у Dockerfile).
NPM_CACHE_BUST="$(date +%s)"
docker build --build-arg "NPM_CACHE_BUST=$NPM_CACHE_BUST" -t "$IMAGE_NAME" "$BUILD_DIR"

# 6/9. Виклик модуля встановлення плагінів
echo "6/9. Запуск встановлення плагінів..."
if [ -x "$SETUP_DIR/install-plugins.sh" ]; then
  "$SETUP_DIR/install-plugins.sh"
else
  echo "⚠️ Скрипт $SETUP_DIR/install-plugins.sh не знайдено або не має прав +x, пропускаю."
fi

# 7/9. Виклик модуля встановлення профілів субагентів (skills)
echo "7/9. Запуск встановлення профілів субагентів..."
if [ -x "$SETUP_DIR/install-profiles.sh" ]; then
  "$SETUP_DIR/install-profiles.sh"
else
  echo "⚠️ Скрипт $SETUP_DIR/install-profiles.sh не знайдено або не має прав +x, пропускаю."
fi

# 8/9. Виклик модуля встановлення кастомних агентів (agents)
echo "8/9. Запуск встановлення кастомних агентів..."
if [ -x "$SETUP_DIR/install-agents.sh" ]; then
  "$SETUP_DIR/install-agents.sh"
else
  echo "⚠️ Скрипт $SETUP_DIR/install-agents.sh не знайдено або не має прав +x, пропускаю."
fi

# 9/9. Перевірка аліасу в ~/.zshrc
echo "9/9. Перевірка аліасу в ~/.zshrc..."
ALIAS_LINE='alias pid="$HOME/pi-setup/pid.sh"'
if ! grep -Fq "$ALIAS_LINE" "$HOME/.zshrc" 2>/dev/null; then
  echo "" >> "$HOME/.zshrc"
  echo "# Pi Agent у контейнері з автозапуском Splash" >> "$HOME/.zshrc"
  echo "$ALIAS_LINE" >> "$HOME/.zshrc"
  echo "✅ Аліас 'pid' додано в ~/.zshrc"
else
  echo "ℹ️ Аліас 'pid' вже присутній у ~/.zshrc"
fi

echo ""
echo "🎉 Розгортання повністю завершено! Виконайте 'source ~/.zshrc' та запустіть 'pid' у проєкті."
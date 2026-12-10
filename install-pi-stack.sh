#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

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
SPLASH_PORT=8000
IDLE_DELAY_SEC=180

# Канонічний перелік моделей та їх flags запуску — у models-catalog.conf
SETUP_DIR="$HOME/pi-setup"
PI_HOME="$HOME/.pi-docker"
BUILD_DIR="$HOME/.pi-docker-build"
IMAGE_NAME="pi-python-dev"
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

# 1/8. Копіювання допоміжних файлів у SETUP_DIR
echo "1/9. Копіювання допоміжних файлів у $SETUP_DIR..."
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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
  rm -rf "$SETUP_DIR/plugins"
  cp -R "$SCRIPT_DIR/plugins" "$SETUP_DIR/plugins"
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

# 2/8. Вибір моделі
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
  elif printf '%s' "$SELECTED_MODEL" | grep -qE '^[^/[:space:]]+/[^/[:space:]]+:[^/[:space:]]+$'; then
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
MAX_CONTEXT_TOKENS=$((CTX_FOR_PI_K * 1024))

echo "📦 Модель: $DEFAULT_MODEL | Контекст: ${CTX_FOR_PI_K}K ($MAX_CONTEXT_TOKENS токенів) | Flags: ${MODEL_FLAGS:-—}"

# 3/8. Конфігурація моделі та налаштувань Pi за замовчуванням
echo "3/9. Налаштування моделі за замовчуванням (localhost:$SPLASH_PORT)..."
cat << EOF > "$PI_HOME/agent/settings.json"
{
  "defaultProvider": "splash",
  "defaultModel": "$(json_escape "$DEFAULT_MODEL")",
  "compaction": {
    "enabled": true,
    "reserveTokens": 45000,
    "keepRecentTokens": 30000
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
          "maxTokens": 16384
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
SPLASH_MODEL="$DEFAULT_MODEL"
# Назва/flags читаються як shell-код у pid.sh — прибираємо лапки та слеші, щоб не зламати source
SPLASH_MODEL_NAME="$(printf '%s' "$DEFAULT_MODEL_NAME" | tr -d '"\\')"
SPLASH_CONTEXT_K="$MODEL_CTX"
SPLASH_EXTRA_ARGS="$(printf '%s' "$MODEL_FLAGS" | tr -d '"')"
EOF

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
  echo "⚠️ Увага: $DOCKER_SOCK не знайдено — контейнер буде запущено без підтримки Docker-in-Docker."
fi

docker run -it --rm \
  --net=host \
  --label "pi-agent-session=true" \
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

# 5/8. Збірка Docker-образу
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
# Увага: @mariozechner/pi-coding-agent задепреейчено — тільки @earendil-works/*.
RUN npm install -g @earendil-works/pi-coding-agent @tintinweb/pi-subagents


USER node
WORKDIR /workspace

ENTRYPOINT ["pi"]
EOF

docker build -t "$IMAGE_NAME" "$BUILD_DIR"

# 6/8. Виклик модуля встановлення плагінів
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
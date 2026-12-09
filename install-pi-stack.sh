#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

# ==========================================
# ОСНОВНІ НАЛАШТУВАННЯ (редагувати тут)
# ==========================================
DEFAULT_MODEL="unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"
DEFAULT_MODEL_NAME="Qwen4 35B-A3B (Splash M5 Pro)"
MAX_CONTEXT_K=128        # Розмір вікна контексту в K (128, 192, 256)
SPLASH_PORT=8000
IDLE_DELAY_SEC=180

SETUP_DIR="$HOME/pi-setup"
PI_HOME="$HOME/.pi-docker"
BUILD_DIR="$HOME/.pi-docker-build"
IMAGE_NAME="pi-python-dev"
# ==========================================

MAX_CONTEXT_TOKENS=$((MAX_CONTEXT_K * 1024))

echo "🚀 Починаю розгортання середовища Pi Agent + Splash + OrbStack..."
echo "📦 Модель: $DEFAULT_MODEL | Контекст: ${MAX_CONTEXT_K}K ($MAX_CONTEXT_TOKENS токенів)"
mkdir -p "$SETUP_DIR" "$PI_HOME/agent/extensions" "$BUILD_DIR"

if ! command -v splash >/dev/null 2>&1; then
  echo "⚠️ Увага: консольний 'splash' не знайдено в PATH."
  echo "Встановіть його командою: brew install incoai/tap/splash"
fi

# 1. Конфігурація моделі та налаштувань Pi за замовчуванням
echo "1/6. Налаштування моделі за замовчуванням (localhost:$SPLASH_PORT)..."
cat << EOF > "$PI_HOME/agent/settings.json"
{
  "defaultProvider": "splash",
  "defaultModel": "$DEFAULT_MODEL",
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
          "id": "$DEFAULT_MODEL",
          "name": "$DEFAULT_MODEL_NAME",
          "contextWindow": $MAX_CONTEXT_TOKENS,
          "maxTokens": 16384
        }
      ]
    }
  }
}
EOF

# 2. Генерація скрипту щоденного запуску pid.sh
echo "2/6. Створення скрипту запуску $SETUP_DIR/pid.sh..."
cat << 'EOF' > "$SETUP_DIR/pid.sh"
#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

IMAGE_NAME="__IMAGE_NAME__"
PI_HOME="$HOME/.pi-docker"
MODEL="__DEFAULT_MODEL__"
MAX_CONTEXT="__MAX_CONTEXT_K__K"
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

trap cleanup EXIT INT TERM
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

  echo "🚀 Запускаю Splash ($MODEL, контекст $MAX_CONTEXT) у фоні на порту $SPLASH_PORT..."
  nohup splash serve \
    --host 127.0.0.1 \
    --port "$SPLASH_PORT" \
    --model "$MODEL" \
    --language-only \
    --max-context "$MAX_CONTEXT" \
    --kv-format int8 \
    --activations auto \
    --persistent-cache \
    --idle-release off > "$SPLASH_LOG" 2>&1 &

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

# Підставляємо значення змінних у згенерований pid.sh
sed -i '' \
  -e "s|__IMAGE_NAME__|$IMAGE_NAME|g" \
  -e "s|__DEFAULT_MODEL__|$DEFAULT_MODEL|g" \
  -e "s|__MAX_CONTEXT_K__|$MAX_CONTEXT_K|g" \
  -e "s|__SPLASH_PORT__|$SPLASH_PORT|g" \
  -e "s|__IDLE_DELAY_SEC__|$IDLE_DELAY_SEC|g" \
  "$SETUP_DIR/pid.sh"

chmod +x "$SETUP_DIR/pid.sh"

# 3. Збірка Docker-образу
echo "3/6. Збірка Docker-образу ($IMAGE_NAME)..."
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

RUN npm install -g @mariozechner/pi-coding-agent

USER node
WORKDIR /workspace

ENTRYPOINT ["pi"]
EOF

docker build -t "$IMAGE_NAME" "$BUILD_DIR"

# 4. Виклик модуля встановлення плагінів
echo "4/6. Запуск встановлення плагінів..."
if [ -x "$SETUP_DIR/install-plugins.sh" ]; then
  "$SETUP_DIR/install-plugins.sh"
else
  echo "⚠️ Скрипт $SETUP_DIR/install-plugins.sh не знайдено або не має прав +x, пропускаю."
fi

# 5. Виклик модуля встановлення профілів субагентів
echo "5/6. Запуск встановлення профілів субагентів..."
if [ -x "$SETUP_DIR/install-profiles.sh" ]; then
  "$SETUP_DIR/install-profiles.sh"
else
  echo "⚠️ Скрипт $SETUP_DIR/install-profiles.sh не знайдено або не має прав +x, пропускаю."
fi

# 6. Перевірка аліасу в ~/.zshrc
echo "6/6. Перевірка аліасу в ~/.zshrc..."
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
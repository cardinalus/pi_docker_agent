#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

SETUP_DIR="$HOME/pi-setup"
PI_HOME="$HOME/.pi-docker"
BUILD_DIR="$HOME/.pi-docker-build"
IMAGE_NAME="pi-python-dev"
PID_SHELL_RC="$HOME/.zshrc"

echo "========================================="
echo "🗑  Pi Agent — повне видалення середовища"
echo "========================================="
echo ""

# ----- Підтвердження -----
echo "Буде видалено:"
echo "  📁 $SETUP_DIR/          (скрипти та конфігурація запуску)"
echo "  📁 $PI_HOME/            (налаштування, плагіни, профілі субагентів)"
echo "  📁 $BUILD_DIR/          (тимчасові файли збірки Docker-образу)"
echo "  🐳 Docker-образ '$IMAGE_NAME'"
echo "  🔌 Аліас 'pid' у $PID_SHELL_RC"
echo "  🧹 Тимчасові файли (/tmp/splash-*)"
echo ""
read -p "Продовжити? (yes/no): " confirm
if [[ "$confirm" != "yes" ]]; then
  echo "❌ Скасовано."
  exit 0
fi

# ----- 1. Зупинка активних процесів -----
echo ""
echo "1/7. Зупинка активних процесів..."

# Кінець усіх контейнерів Pi Agent
ACTIVE_CONTAINERS=$(docker ps -q --filter "label=pi-agent-session=true" 2>/dev/null || true)
if [[ -n "$ACTIVE_CONTAINERS" ]]; then
  echo "  ⏹  Зупиняю контейнери Pi Agent..."
  echo "$ACTIVE_CONTAINERS" | xargs docker stop
else
  echo "  ℹ️  Активних контейнерів Pi Agent не знайдено."
fi

# Зупинка Splash
if pgrep -f "splash serve" >/dev/null 2>&1; then
  echo "  ⏹  Зупиняю сервер Splash..."
  pkill -TERM -f "server\.server.*splash" 2>/dev/null || true
  pkill -TERM -f "splash serve" 2>/dev/null || true
  pkill -TERM -f "splash serve-native" 2>/dev/null || true
  sleep 2
else
  echo "  ℹ️  Splash не запущений."
fi

# Видалення PID файлів автозупинки
for f in /tmp/splash-shutdown.pid /tmp/splash-shutdown.log /tmp/splash-server.log; do
  rm -f "$f" 2>/dev/null || true
done
echo "  ✅ Тимчасові файли очищено."

# ----- 2. Видалення Docker-образу -----
echo ""
echo "2/7. Видалення Docker-образу '$IMAGE_NAME'..."
if docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  docker rmi "$IMAGE_NAME" --force
  echo "  ✅ Образ видалено."
else
  echo "  ℹ️  Образ не знайдено."
fi

# ----- 3. Видалення директорії конфігурацій Pi -----
echo ""
echo "3/7. Видалення $PI_HOME..."
if [[ -d "$PI_HOME" ]]; then
  rm -rf "$PI_HOME"
  echo "  ✅ $PI_HOME видалено."
else
  echo "  ℹ️  Директорія не знайдена."
fi

# ----- 4. Видалення директорії збірки -----
echo ""
echo "4/7. Видалення $BUILD_DIR..."
if [[ -d "$BUILD_DIR" ]]; then
  rm -rf "$BUILD_DIR"
  echo "  ✅ $BUILD_DIR видалено."
else
  echo "  ℹ️  Директорія не знайдена."
fi

# ----- 5. Видалення директорії pi-setup -----
echo ""
echo "5/7. Видалення $SETUP_DIR..."
if [[ -d "$SETUP_DIR" ]]; then
  rm -rf "$SETUP_DIR"
  echo "  ✅ $SETUP_DIR видалено."
else
  echo "  ℹ️  Директорія не знайдена."
fi

# ----- 6. Видалення аліасу з .zshrc -----
echo ""
echo "6/7. Видалення аліасу 'pid' з $PID_SHELL_RC..."
if [[ -f "$PID_SHELL_RC" ]] && grep -q 'alias pid="$HOME/pi-setup/pid.sh"' "$PID_SHELL_RC" 2>/dev/null; then
  # Видаляємо 3 рядки: порожній, коментар, сам аліас
  sed -i '' '/# Pi Agent у контейнері з автозапуском Splash/d' "$PID_SHELL_RC"
  sed -i '' '/alias pid="$HOME\/pi-setup\/pid.sh"/d' "$PID_SHELL_RC"
  # Прибираємо додаткові порожні рядки (замінюємо 2+ порожні на один)
  perl -i -0pe 's/\n{3,}/\n\n/g' "$PID_SHELL_RC"
  echo "  ✅ Аліус видалено."
else
  echo "  ℹ️  Аліас не знайдено (або вже видалено)."
fi

# ----- 7. Очистка Docker (необов'язково, на вибір) -----
echo ""
echo "7/7. Додаткова очистка Docker?"
echo "  (видалить всі зупинені контейнери, необов'язкові образи та кеш)"
read -p "  Виконати docker system prune? (yes/no): " prune_confirm
if [[ "$prune_confirm" == "yes" ]]; then
  docker system prune -f
  echo "  ✅ Docker-кеш очищено."
else
  echo "  ℹ️  Пропущено."
fi

echo ""
echo "========================================="
echo "🎉 Pi Agent успішно видалено!"
echo ""
echo "  Застосуйте зміни оболонки:"
echo "    source $PID_SHELL_RC"
echo "========================================="

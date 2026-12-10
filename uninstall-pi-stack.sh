#!/usr/bin/env bash
set -euo pipefail

# SETUP_DIR потрібен ДО source lib/common.sh: захист від перезапуску
# з tmp-копії порівнює шлях скрипта саме з ним.
SETUP_DIR="$HOME/pi-setup"

# Спільні константи (PI_HOME, BUILD_DIR, IMAGE_NAME, SESSION_LABEL, PATH).
# При перезапуску з tmp-копії lib/ поруч із скриптом немає, але батьківський
# процес уже экспортував константи в оточення — тому source робимо,
# лише якщо вони ще не успадковані.
if [ -z "${IMAGE_NAME:-}" ]; then
  _common_sh=""
  _script_dir="$(cd "$(dirname "$0")" && pwd 2>/dev/null || true)"
  if [ -f "${_script_dir:-}/lib/common.sh" ]; then
    _common_sh="${_script_dir}/lib/common.sh"
  elif [ -f "$SETUP_DIR/lib/common.sh" ]; then
    _common_sh="$SETUP_DIR/lib/common.sh"
  else
    echo "❌ Не знайдено lib/common.sh (поруч зі скриптом та в $SETUP_DIR/lib/)." >&2
    echo "   Повторіть запуск install-pi-stack.sh — він копіює lib/ до SETUP_DIR." >&2
    exit 1
  fi
  # shellcheck source=lib/common.sh
  . "$_common_sh"
fi

PID_SHELL_RC="$HOME/.zshrc"

# Динамічний підрахунок кастомних агентів для тексту підтвердження —
# щоб число не застаріло при додаванні/видаленні агентів
agents_desc="профілі"
if [[ -d "$PI_HOME/agent/agents" ]]; then
  n_agents=$(find "$PI_HOME/agent/agents" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$n_agents" -gt 0 ]]; then
    # Українська плюралізація: 1 агент / 2-4 агенти / 5+ агентів (11-14 — виключення)
    m100=$((n_agents % 100)); m10=$((n_agents % 10))
    if (( m100 >= 11 && m100 <= 14 )); then word="агентів"
    elif (( m10 == 1 )); then word="агент"
    elif (( m10 >= 2 && m10 <= 4 )); then word="агенти"
    else word="агентів"; fi
    agents_desc="профілі та $n_agents кастомних $word"
  fi
fi

# Захист від самовидалення: якщо скрипт запущено зсередини $SETUP_DIR,
# крок 5 видалить сам файл, з якого bash читає команди далі — полетить виконання.
# Тому перезапускаємо копію себе у тимчасовому файлі поза SETUP_DIR.
# [ -f "$0" ]: не робимо цього для source/пайпу ($0 = "bash" — копіювати нічого).
if [ "${PI_UNINSTALL_RELAUNCHED:-0}" != "1" ] && [ -f "${0:-}" ]; then
  _script_dir="$(cd "$(dirname "$0")" && pwd 2>/dev/null || true)"
  if [ "${_script_dir:-}" = "$SETUP_DIR" ]; then
    _tmp_self="$(mktemp "${TMPDIR:-/tmp}/pi-uninstall.XXXXXX")"
    cp "$0" "$_tmp_self"
    echo "ℹ️ Скрипт запущено зсередини $SETUP_DIR — перезапуск із копії..."
    PI_UNINSTALL_RELAUNCHED=1 exec bash "$_tmp_self"
  fi
fi

# Прибрати тимчасову копію себе при будь-якому завершенні (навіть при помилці)
case "${0##*/}" in
  pi-uninstall.*) trap 'rm -f "$0" 2>/dev/null || true' EXIT ;;
esac

echo "========================================="
echo "🗑  Pi Agent — повне видалення середовища"
echo "========================================="
echo ""

# ----- Підтвердження -----
echo "Буде видалено:"
echo "  📁 $SETUP_DIR/          (скрипти, конфігурація запуску, каталог моделей)"
echo "  📁 $PI_HOME/            (налаштування, плагіни, $agents_desc, бекапи .bak)"
echo "  📁 $BUILD_DIR/          (тимчасові файли збірки Docker-образу)"
echo "  🐳 Docker-образ '$IMAGE_NAME'"
echo "  🔌 Аліас 'pid' у $PID_SHELL_RC"
echo "  🧹 Тимчасові файли (splash-логи, PID-файли автозупинки, кеш моделей)"
echo ""
if ! read -r -p "Продовжити? (yes/no): " confirm; then
  echo "❌ Скасовано (stdin закрито — неінтерактивний запуск)."
  exit 0
fi
if [[ "$confirm" != "yes" ]]; then
  echo "❌ Скасовано."
  exit 0
fi

# ----- 1. Зупинка активних процесів -----
echo ""
echo "1/7. Зупинка активних процесів..."

# Кінець усіх контейнерів Pi Agent
ACTIVE_CONTAINERS=$(docker ps -q --filter "label=$SESSION_LABEL" 2>/dev/null || true)
if [[ -n "$ACTIVE_CONTAINERS" ]]; then
  echo "  ⏹  Зупиняю контейнери Pi Agent..."
  # || echo: контейнер міг зупинитись паралельно — не обриваємо видалення під set -e
  echo "$ACTIVE_CONTAINERS" | xargs docker stop || echo "  ⚠️  Деякі контейнери не зупинено — продовжую видалення."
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

# Видалення PID файлів автозупинки та кешу list-models.sh
rm -f /tmp/splash-shutdown.pid /tmp/splash-shutdown.log /tmp/splash-server.log 2>/dev/null || true
rm -f "${TMPDIR:-/tmp}"/splash-models-cache* /tmp/splash-models-cache* 2>/dev/null || true
echo "  ✅ Тимчасові файли очищено."

# ----- 2. Видалення Docker-образу -----
echo ""
echo "2/7. Видалення Docker-образу '$IMAGE_NAME'..."
if docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  # образ міг бути задіяний іншим контейнером — не перериваємо видалення у разі помилки
  if docker rmi "$IMAGE_NAME" --force; then
    echo "  ✅ Образ видалено."
  else
    echo "  ⚠️  Образ не вдалося видалити (можливо, задіяний іншим контейнером) — продовжую."
  fi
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
if [[ -f "$PID_SHELL_RC" ]] && grep -qF 'alias pid="$HOME/pi-setup/pid.sh"' "$PID_SHELL_RC" 2>/dev/null; then
  # Видаляємо блок, доданий інсталятором: [порожній рядок] + коментар + аліас.
  # awk замість grep -vF, бо grep не бачить порожній рядок ПЕРЕД коментарем
  # (інсталятор пише саме таку трійку) — без цього у .zshrc лишається сміттєвий рядок
  _PI_COMMENT='# Pi Agent у контейнері з автозапуском Splash'
  _PI_ALIAS='alias pid="$HOME/pi-setup/pid.sh"'
  TMP_RC="$(mktemp)"
  awk -v comment_line="$_PI_COMMENT" -v alias_line="$_PI_ALIAS" '
    { line[NR] = $0 }
    END {
      i = 1
      while (i <= NR) {
        # Трійка інсталятора: порожній рядок + коментар + аліас
        if (line[i] == "" && line[i+1] == comment_line && line[i+2] == alias_line) { i += 3; continue }
        # Пара без порожнього рядка (старіші версії інсталятора)
        if (line[i] == comment_line && line[i+1] == alias_line) { i += 2; continue }
        # Окремі рядки блоку (якщо колись розійшлись)
        if (line[i] == comment_line || line[i] == alias_line) { i++; continue }
        print line[i]
        i++
      }
    }
  ' "$PID_SHELL_RC" > "$TMP_RC"
  # mktemp створює файл із mode 600 — повертаємо звичайні права для .zshrc
  chmod 644 "$TMP_RC"
  mv "$TMP_RC" "$PID_SHELL_RC"
  echo "  ✅ Аліас видалено."
else
  echo "  ℹ️  Аліас не знайдено (або вже видалено)."
fi

# ----- 7. Очистка Docker (необов'язково, на вибір) -----
echo ""
echo "7/7. Додаткова очистка Docker?"
echo "  (видалить всі зупинені контейнери, необов'язкові образи та кеш)"
prune_confirm="no"
read -r -p "  Виконати docker system prune? (yes/no): " prune_confirm || true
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

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Спільні константи (PI_HOME, PATH) — у lib/ поряд зі скриптом
if [ ! -f "$SCRIPT_DIR/lib/common.sh" ]; then
  echo "❌ Не знайдено $SCRIPT_DIR/lib/common.sh (спільні константи)." >&2
  echo "   Переконайтесь, що каталог lib/ лежить поряд зі скриптом, і повторіть." >&2
  exit 1
fi
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

AGENTS_DIR="$PI_HOME/agent/agents"
AGENTS_SRC="$SCRIPT_DIR/plugins/agents"
# Реєстр агентів, активних за замовчуванням (install-agents.sh читає його при
# встановленні). toggle enable/disable тримає його в синхроні з дисковим станом.
AGENT_REGISTRY="$SCRIPT_DIR/plugins/agents.txt"

usage() {
  cat <<EOF
Використання:
  $(basename "$0") list              три секції: активні / деактивовані / доступні в каталозі
  $(basename "$0") enable <name>     увімкнути каталожного агента (копія .md у $AGENTS_DIR)
  $(basename "$0") enable --all      увімкнути всіх каталожних агентів
  $(basename "$0") disable <name>    деактивувати (перейменувати .md → .md.disabled)
  $(basename "$0") disable --all     деактивувати всіх активних каталожних агентів

ℹ️  enable/disable автоматично синхронізують реєстр plugins/agents.txt.

Каталог агентів: $AGENTS_SRC
Встановлені агенти: $AGENTS_DIR

ℹ️  Власні агенти (яких немає в каталозі plugins/agents/) не чіпаються —
   керуйте ними самостійно. Файли .md.bak ніколи не змінюються.
EOF
}

if [ ! -d "$AGENTS_SRC" ]; then
  echo "❌ Каталог агентів не знайдено: $AGENTS_SRC" >&2
  exit 1
fi
mkdir -p "$AGENTS_DIR"

# Агент є в каталозі репо?
is_catalog() { [ -f "$AGENTS_SRC/$1.md" ]; }

# Garantувати, що ім'я є в реєстрі (точковий збіг рядка, без дублікатів).
registry_add() {
  local name="$1"
  if [ ! -f "$AGENT_REGISTRY" ]; then
    printf '%s\n' "# Реєстр кастомних агентів, активних за замовчуванням (по одному імені на рядок)." > "$AGENT_REGISTRY"
  fi
  if grep -qx "$name" "$AGENT_REGISTRY"; then
    return 0
  fi
  # Файл може не завершуватись newline — інакше приписка склеїться з останнім рядком.
  if [ -s "$AGENT_REGISTRY" ] && [ "$(tail -c 1 "$AGENT_REGISTRY" | wc -l)" -eq 0 ]; then
    printf '\n' >> "$AGENT_REGISTRY"
  fi
  printf '%s\n' "$name" >> "$AGENT_REGISTRY"
  echo "   📜 Записано в реєстр: $name"
}

# Прибрати ім'я з реєстру (no-op, якщо його там немає).
registry_remove() {
  local name="$1" tmp
  [ -f "$AGENT_REGISTRY" ] || return 0
  grep -qx "$name" "$AGENT_REGISTRY" || return 0
  tmp="$(mktemp)"
  grep -vx "$name" "$AGENT_REGISTRY" > "$tmp" || true
  mv "$tmp" "$AGENT_REGISTRY"
  echo "   📜 Прибрано з реєстру: $name"
}

cmd_list() {
  echo "📋 Стан кастомних агентів"
  echo ""

  echo "✅ Активні (каталожні, $AGENTS_DIR/*.md):"
  local found=0 name f
  shopt -s nullglob
  for f in "$AGENTS_DIR"/*.md; do
    name="$(basename "$f" .md)"
    if is_catalog "$name"; then
      echo "   ✅ $name"
      found=$((found + 1))
    fi
  done
  shopt -u nullglob
  [ "$found" -eq 0 ] && echo "   (немає)"

  echo ""
  echo "⛔ Деактивовані (каталожні, $AGENTS_DIR/*.md.disabled):"
  found=0
  shopt -s nullglob
  for f in "$AGENTS_DIR"/*.md.disabled; do
    name="$(basename "$f" .md.disabled)"
    # Захисний фільтр: якщо агент одночасно активний (.md існує) — не показуємо двічі
    if is_catalog "$name" && [ ! -e "$AGENTS_DIR/$name.md" ]; then
      echo "   ⛔ $name"
      found=$((found + 1))
    fi
  done
  shopt -u nullglob
  [ "$found" -eq 0 ] && echo "   (немає)"

  echo ""
  echo "📦 Доступні в каталозі (не встановлені): $AGENTS_SRC"
  found=0
  shopt -s nullglob
  for f in "$AGENTS_SRC"/*.md; do
    name="$(basename "$f" .md)"
    if [ ! -e "$AGENTS_DIR/$name.md" ] && [ ! -e "$AGENTS_DIR/$name.md.disabled" ]; then
      echo "   📦 $name"
      found=$((found + 1))
    fi
  done
  shopt -u nullglob
  [ "$found" -eq 0 ] && echo "   (немає)"

  # Інформаційно: власні (некаталожні) активні агенти — не наші, не чіпаємо
  local custom=0
  shopt -s nullglob
  for f in "$AGENTS_DIR"/*.md; do
    name="$(basename "$f" .md)"
    is_catalog "$name" || custom=$((custom + 1))
  done
  shopt -u nullglob
  if [ "$custom" -gt 0 ]; then
    echo ""
    echo "   ℹ️  Плюс $custom власних (некаталожних) активних агентів — не чіпаються."
  fi
}

cmd_enable() {
  local name="$1"
  if ! is_catalog "$name"; then
    echo "❌ Агента '$name' немає в каталозі $AGENTS_SRC." >&2
    exit 1
  fi
  local dst="$AGENTS_DIR/$name.md"
  local dis="$AGENTS_DIR/$name.md.disabled"
  if [ -f "$dst" ]; then
    echo "⚠️  Агент '$name' уже активний ($dst існує)." >&2
    registry_add "$name"
    exit 1
  fi
  # Спершу копіюємо з каталогу; .disabled видаляємо лише після успішного cp.
  # Якщо .disabled відрізняється від джерела (кастомізація) — зберігаємо .bak.
  cp "$AGENTS_SRC/$name.md" "$dst"
  if [ -f "$dis" ]; then
    if ! cmp -s "$AGENTS_SRC/$name.md" "$dis"; then
      cp "$dis" "$dis.bak"
      echo "   💾 Збережено кастомізацію: $name.md.disabled.bak"
    fi
    rm -f "$dis"
    echo "   ⛔→🗑  Деактивацію прибрано: $name.md.disabled"
  fi
  registry_add "$name"
  echo "✅ Увімкнено: $name"
}

cmd_enable_all() {
  local enabled=0 skipped=0 name f
  shopt -s nullglob
  for f in "$AGENTS_SRC"/*.md; do
    name="$(basename "$f" .md)"
    local dst="$AGENTS_DIR/$name.md"
    local dis="$AGENTS_DIR/$name.md.disabled"
    if [ -f "$dst" ]; then
      echo "   ℹ️  '$name' уже активний — пропущено."
      skipped=$((skipped + 1))
      continue
    fi
    # Спершу копіюємо з каталогу; .disabled видаляємо лише після успішного cp.
    # Якщо .disabled відрізняється від джерела (кастомізація) — зберігаємо .bak.
    cp "$f" "$dst"
    if [ -f "$dis" ]; then
      if ! cmp -s "$f" "$dis"; then
        cp "$dis" "$dis.bak"
        echo "   💾 Збережено кастомізацію: $name.md.disabled.bak"
      fi
      rm -f "$dis"
      echo "   ⛔→🗑  Деактивацію прибрано: $name.md.disabled"
    fi
    echo "✅ Увімкнено: $name"
    enabled=$((enabled + 1))
  done
  # Синхронізація реєстру: увімкнено весь каталог — у реєстрі лишаються всі імена.
  local cf
  for cf in "$AGENTS_SRC"/*.md; do
    registry_add "$(basename "$cf" .md)"
  done
  shopt -u nullglob
  echo "✅ Увімкнено каталожних агентів: $enabled (пропущено вже активних: $skipped)"
}

cmd_disable() {
  local name="$1"
  if ! is_catalog "$name"; then
    echo "❌ Агент '$name' не з каталогу — це власна кастомізація, керуйте нею самостійно." >&2
    exit 1
  fi
  local dst="$AGENTS_DIR/$name.md"
  local dis="$AGENTS_DIR/$name.md.disabled"
  if [ -f "$dst" ]; then
    mv "$dst" "$dis"
    registry_remove "$name"
    echo "⛔ Деактивовано: $name → $name.md.disabled"
  elif [ -f "$dis" ]; then
    registry_remove "$name"
    echo "ℹ️  Агент '$name' уже деактивований — нічого не змінено."
  else
    echo "ℹ️  Агент '$name' не встановлено в $AGENTS_DIR — нічого не змінено."
  fi
}

cmd_disable_all() {
  local disabled=0 name f
  shopt -s nullglob
  for f in "$AGENTS_DIR"/*.md; do
    name="$(basename "$f" .md)"
    # Власні (некаталожні) .md не чіпаємо
    is_catalog "$name" || continue
    mv "$f" "$f.disabled"
    echo "   ⛔ Деактивовано: $name → $name.md.disabled"
    disabled=$((disabled + 1))
  done
  # Синхронізація реєстру: жоден каталожний агент лишається активним за замовчуванням.
  local cf
  for cf in "$AGENTS_SRC"/*.md; do
    registry_remove "$(basename "$cf" .md)"
  done
  shopt -u nullglob
  echo "⛔ Деактивовано каталожних агентів: $disabled"
}

if [ $# -lt 1 ]; then
  usage >&2
  exit 1
fi

case "$1" in
  list)
    [ $# -eq 1 ] || { usage >&2; exit 1; }
    cmd_list
    ;;
  enable)
    [ $# -eq 2 ] || { usage >&2; exit 1; }
    if [ "$2" = "--all" ]; then
      cmd_enable_all
    else
      cmd_enable "$2"
    fi
    ;;
  disable)
    [ $# -eq 2 ] || { usage >&2; exit 1; }
    if [ "$2" = "--all" ]; then
      cmd_disable_all
    else
      cmd_disable "$2"
    fi
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    echo "❌ Невідома підкоманда: $1" >&2
    usage >&2
    exit 1
    ;;
esac
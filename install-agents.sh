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

echo "🤖 Встановлення кастомних агентів у $AGENTS_DIR..."

if [ ! -d "$AGENTS_SRC" ]; then
  echo "❌ Каталог агентів не знайдено: $AGENTS_SRC" >&2
  exit 1
fi

mkdir -p "$AGENTS_DIR"

# Копіювання агента з бекапом існуючого — щоб повторний запуск
# не втратив кастомізації користувача
install_agent() {
  local name="$1" src="$2" dst="$AGENTS_DIR/$1.md"
  if [ -f "$dst" ] && ! cmp -s "$src" "$dst"; then
    cp "$dst" "$dst.bak"
    echo "  ⚠️  Існуючий агент '$name' збережено як $name.md.bak"
  fi
  cp "$src" "$dst"
  echo "  ✅ Агент '$name'"
}

shopt -s nullglob
agent_files=("$AGENTS_SRC"/*.md)
shopt -u nullglob
if [ ${#agent_files[@]} -eq 0 ]; then
  echo "  ⚠️ У $AGENTS_SRC немає .md-агентів — пропускаю."
  exit 0
fi

for f in "${agent_files[@]}"; do
  name="$(basename "$f" .md)"
  # Мінімальна валідація frontmatter: name + description
  if ! grep -q '^name:' "$f" || ! grep -q '^description:' "$f"; then
    echo "  ⚠️ У агента '$name' немає коректного frontmatter (name/description) — пропускаю."
    continue
  fi
  install_agent "$name" "$f"
done

# Сироти: .md-агенти в AGENTS_DIR, яких немає в AGENTS_SRC — запитуємо
orphans=()
for f in "$AGENTS_DIR"/*.md; do
  [ -e "$f" ] || continue
  base="$(basename "$f")"
  [ -f "$AGENTS_SRC/$base" ] || orphans+=("$base")
done
if [ ${#orphans[@]} -gt 0 ]; then
  echo ""
  echo "  🗑  Знайдено агентів, яких немає у $AGENTS_SRC:"
  for o in "${orphans[@]}"; do echo "       - $o"; done
  remove_orphans="no"
  if [ -t 0 ]; then
    read -r -p "  Видалити їх? (yes/no): " remove_orphans || remove_orphans="no"
  else
    echo "  (неінтерактивний запуск — лишаю без змін)"
  fi
  if [[ "$remove_orphans" == "yes" ]]; then
    for o in "${orphans[@]}"; do
      rm -f "$AGENTS_DIR/$o" "$AGENTS_DIR/$o.bak"
      echo "     🗑  Видалено: $o"
    done
  else
    echo "     ℹ️  Залишено."
  fi
fi

echo "✅ Кастомні агенти встановлено."
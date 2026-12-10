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

SKILLS_DIR="$PI_HOME/agent/skills"
SKILLS_SRC="$SCRIPT_DIR/plugins/skills"

echo "🎭 Створення профілів субагентів у $SKILLS_DIR..."

if [ ! -d "$SKILLS_SRC" ]; then
  echo "❌ Каталог профілів не знайдено: $SKILLS_SRC" >&2
  exit 1
fi

mkdir -p "$SKILLS_DIR"

# Копіювання профілю з бекапом існуючого — щоб повторний запуск
# не втратив кастомізації користувача
install_skill() {
  local name="$1" src="$2" dir="$SKILLS_DIR/$1"
  mkdir -p "$dir"
  if [ -f "$dir/SKILL.md" ] && ! cmp -s "$src" "$dir/SKILL.md"; then
    cp "$dir/SKILL.md" "$dir/SKILL.md.bak"
    echo "  ⚠️  Існуючий профіль '$name' збережено як $dir/SKILL.md.bak"
  fi
  cp "$src" "$dir/SKILL.md"
  echo "  ✅ Профіль '$name'"
}

shopt -s nullglob
skill_dirs=("$SKILLS_SRC"/*/)
shopt -u nullglob
if [ ${#skill_dirs[@]} -eq 0 ]; then
  echo "  ⚠️ У $SKILLS_SRC немає профілів — пропускаю."
  exit 0
fi

for dir in "${skill_dirs[@]}"; do
  name="$(basename "$dir")"
  if [ ! -f "$dir/SKILL.md" ]; then
    echo "  ⚠️ У профілі '$name' немає SKILL.md — пропускаю."
    continue
  fi
  install_skill "$name" "$dir/SKILL.md"
done

# Сироти: каталоги профілів у SKILLS_DIR, яких немає в SKILLS_SRC — запитуємо
orphans=()
for dir in "$SKILLS_DIR"/*/; do
  [ -d "$dir" ] || continue
  name="$(basename "$dir")"
  [ -d "$SKILLS_SRC/$name" ] || orphans+=("$name")
done
if [ ${#orphans[@]} -gt 0 ]; then
  echo ""
  echo "  🗑  Знайдено профілі, яких немає у $SKILLS_SRC:"
  for o in "${orphans[@]}"; do echo "       - $o"; done
  remove_orphans="no"
  if [ -t 0 ]; then
    read -r -p "  Видалити їх? (yes/no): " remove_orphans || remove_orphans="no"
  else
    echo "  (неінтерактивний запуск — лишаю без змін)"
  fi
  if [[ "$remove_orphans" == "yes" ]]; then
    for o in "${orphans[@]}"; do
      rm -rf "$SKILLS_DIR/$o"
      echo "     🗑  Видалено: $o"
    done
  else
    echo "     ℹ️  Залишено."
  fi
fi

echo "✅ Профілі субагентів встановлено."
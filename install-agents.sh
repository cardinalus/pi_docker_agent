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

PLUGINS_SRC="$SCRIPT_DIR/plugins"
AGENTS_DIR="$PI_HOME/agent/agents"
AGENTS_SRC="$SCRIPT_DIR/plugins/agents"
AGENT_REGISTRY="$SCRIPT_DIR/plugins/agents.txt"
# Глобальні правила агента: plugins/AGENTS.md → батьківський каталог
# AGENTS_DIR, тобто $PI_HOME/agent/AGENTS.md (корінь agent-каталогу pi).
AGENTS_MD_SRC="$PLUGINS_SRC/AGENTS.md"
AGENTS_MD_DST="$(dirname "$AGENTS_DIR")/AGENTS.md"

usage() {
  cat <<EOF
Використання: $(basename "$0") [--dry-run]

Встановлює кастомних агентів з plugins/agents/ у $AGENTS_DIR
та глобальні правила plugins/AGENTS.md у $AGENTS_MD_DST.
За замовчуванням активними є лише агенти з реєстру plugins/agents.txt;
решта каталожних агентів деактивовані (*.md.disabled) — вмикати через
toggle-agent.sh.

  --dry-run, -n  лише показати, що би зроблено, без змін на диску
  -h, --help     ця довідка
EOF
}

DRY_RUN="no"
for arg in "$@"; do
  case "$arg" in
    --dry-run|-n) DRY_RUN="yes" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "❌ Невідомий аргумент: $arg" >&2; usage >&2; exit 1 ;;
  esac
done

echo "🤖 Встановлення кастомних агентів у $AGENTS_DIR..."
if [ "$DRY_RUN" = "yes" ]; then
  echo "  ℹ️  Режим --dry-run: змін на диску не буде."
fi

if [ ! -d "$AGENTS_SRC" ]; then
  echo "❌ Каталог агентів не знайдено: $AGENTS_SRC" >&2
  exit 1
fi

if [ "$DRY_RUN" = "yes" ]; then
  echo "  [dry-run] створено б каталог $AGENTS_DIR (за потреби)"
else
  mkdir -p "$AGENTS_DIR"
fi

# ---------------------------------------------------------------
# Реєстр активних за замовчуванням (plugins/agents.txt).
# Формат як packages.txt: '#' — коментар, порожні рядки ігноруються.
# Сумісність з bash 3.2: без assoc-масивів — лише індексований масив
# та лінійний пошук.
# ---------------------------------------------------------------
REGISTRY_FOUND="no"
registry_names=()
if [ -f "$AGENT_REGISTRY" ]; then
  REGISTRY_FOUND="yes"
  # shellcheck disable=SC2162  # read у циклі: останній рядок без \n не губиться
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"                       # зрізаємо коментар
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [ -n "$line" ] && registry_names+=("$line")
  done < "$AGENT_REGISTRY"
  echo "  ℹ️  Реєстр активних агентів: $AGENT_REGISTRY (${#registry_names[@]} імен)"
else
  echo "  ⚠️  Реєстр не знайдено ($AGENT_REGISTRY) — встановлено всі агенти (старта поведінка)."
fi

in_registry() {
  local name="$1" n
  for n in ${registry_names[@]+"${registry_names[@]}"}; do
    [ "$n" = "$name" ] && return 0
  done
  return 1
}

# Копіювання агента з бекапом існуючого — щоб повторний запуск
# не втратив кастомізації користувача. У dry-run лише друкує.
install_agent() {
  local name="$1" src="$2" dst="$AGENTS_DIR/$1.md"
  if [ -f "$dst" ] && ! cmp -s "$src" "$dst"; then
    if [ "$DRY_RUN" = "yes" ]; then
      echo "  [dry-run] існуючий агент '$name' зберігся б як $name.md.bak"
    else
      cp "$dst" "$dst.bak"
      echo "  ⚠️  Існуючий агент '$name' збережено як $name.md.bak"
    fi
  fi
  if [ "$DRY_RUN" = "yes" ]; then
    echo "  [dry-run] скопійовано агент '$name'"
    [ -f "$dst.disabled" ] && echo "  [dry-run] прибрано б застарілу деактивацію: $name.md.disabled"
  else
    cp "$src" "$dst"
    echo "  ✅ Агент '$name'"
    # Застаріла деактивація (toggle disable + повторний інсталятор) — прибираємо,
    # інакше toggle list показує агента одночасно активним і деактивованим.
    # Якщо .disabled відрізняється від джерела (кастомізація) — зберігаємо .bak.
    if [ -f "$dst.disabled" ]; then
      if ! cmp -s "$src" "$dst.disabled"; then
        cp "$dst.disabled" "$dst.disabled.bak"
        echo "  💾 Збережено кастомізацію: $name.md.disabled.bak"
      fi
      rm -f "$dst.disabled"
      echo "  ⛔ Прибрано застарілу деактивацію: $name.md.disabled"
    fi
  fi
  installed_count=$((installed_count + 1))
}

# Валідація frontmatter + встановлення одного агента; повертає 1, якщо невалідний
validate_and_install() {
  local name="$1" src="$2"
  if ! grep -q '^name:' "$src" || ! grep -q '^description:' "$src"; then
    echo "  ⚠️  У агента '$name' немає коректного frontmatter (name/description) — пропускаю."
    return 1
  fi
  install_agent "$name" "$src"
}

installed_count=0
disabled_count=0

if [ "$REGISTRY_FOUND" = "yes" ]; then
  # -------------------------------------------------------------
  # 1. Інсталяція лише агентів з реєстру
  # -------------------------------------------------------------
  if [ ${#registry_names[@]} -eq 0 ]; then
    echo "  ⚠️  Реєстр порожній — не встановлено жодного агента."
  fi
  for name in ${registry_names[@]+"${registry_names[@]}"}; do
    src="$AGENTS_SRC/$name.md"
    if [ ! -f "$src" ]; then
      echo "  ⚠️  Агент '$name' із реєстру не знайдено в $AGENTS_SRC — пропускаю."
      continue
    fi
    validate_and_install "$name" "$src" || true
  done
else
  # -------------------------------------------------------------
  # 1b. Стара поведінка: інсталювати всі .md з каталогу
  # -------------------------------------------------------------
  shopt -s nullglob
  agent_files=("$AGENTS_SRC"/*.md)
  shopt -u nullglob
  if [ ${#agent_files[@]} -eq 0 ]; then
    echo "  ⚠️  У $AGENTS_SRC немає .md-агентів — пропускаю."
    exit 0
  fi
  for f in "${agent_files[@]}"; do
    name="$(basename "$f" .md)"
    validate_and_install "$name" "$f" || true
  done
fi

# ---------------------------------------------------------------
# 2. Міграція-деактивація: решта каталожних агентів у AGENTS_DIR
#    (які мають відповідник у plugins/agents/, але НЕ з реєстру)
#    перейменовуються у <name>.md.disabled — pi їх не сканує.
#    Власні кастомізації користувача (без відповідника) не чіпаємо.
#    Файли .md.disabled та .md.bak ніколи не торкаємо.
# ---------------------------------------------------------------
if [ "$REGISTRY_FOUND" = "yes" ]; then
  shopt -s nullglob
  for f in "$AGENTS_DIR"/*.md; do
    name="$(basename "$f" .md)"
    # Не каталожний агент — власна кастомізація, лишаємо активним
    [ -f "$AGENTS_SRC/$name.md" ] || continue
    if in_registry "$name"; then
      continue  # лише що встановлений активний агент
    fi
    if [ "$DRY_RUN" = "yes" ]; then
      echo "  [dry-run] деактивовано б: $name.md → $name.md.disabled"
    else
      mv "$f" "$f.disabled"
      echo "  ⛔ Деактивовано: $name → $name.md.disabled"
    fi
    disabled_count=$((disabled_count + 1))
  done
  shopt -u nullglob
fi

# ---------------------------------------------------------------
# 3. Сироти: .md-агенти в AGENTS_DIR без відповідника в AGENTS_SRC —
#    запитуємо. .md.disabled файли сюди не потрапляють (glob *.md
#    їх не бачить) — вони деактивовані каталожні, а не сироти.
# ---------------------------------------------------------------
orphans=()
shopt -s nullglob
for f in "$AGENTS_DIR"/*.md; do
  base="$(basename "$f")"
  [ -f "$AGENTS_SRC/$base" ] || orphans+=("$base")
done
shopt -u nullglob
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
  if [ "$remove_orphans" = "yes" ]; then
    for o in "${orphans[@]}"; do
      if [ "$DRY_RUN" = "yes" ]; then
        echo "     [dry-run] видалено б: $o (+ $o.bak)"
      else
        rm -f "$AGENTS_DIR/$o" "$AGENTS_DIR/$o.bak"
        echo "     🗑  Видалено: $o"
      fi
    done
  else
    echo "     ℹ️  Залишено."
  fi
fi

# ---------------------------------------------------------------
# 4. Глобальні правила (AGENTS.md)
#    plugins/AGENTS.md → $PI_HOME/agent/AGENTS.md (батьківський
#    каталог AGENTS_DIR). Це глобальні правила агента (конвенції
#    поведінки + роль Orchestrator), які pi читає з кореня
#    agent-каталогу: після uninstall-pi-stack.sh (rm -rf $PI_HOME)
#    вони відновлюються повторною інсталяцією разом з агентами.
# ---------------------------------------------------------------
AGENTS_MD_STATUS="missing"
if [ ! -f "$AGENTS_MD_SRC" ]; then
  echo "  ⚠️  $AGENTS_MD_SRC не знайдено — глобальні правила пропущено."
elif [ "$DRY_RUN" = "yes" ]; then
  if [ -f "$AGENTS_MD_DST" ] && ! cmp -s "$AGENTS_MD_SRC" "$AGENTS_MD_DST"; then
    echo "  [dry-run] існуючий AGENTS.md зберігся б як AGENTS.md.bak і був би замінений"
  elif [ -f "$AGENTS_MD_DST" ]; then
    echo "  [dry-run] AGENTS.md вже актуальний"
  else
    echo "  [dry-run] скопійовано глобальні правила: $AGENTS_MD_SRC → $AGENTS_MD_DST"
  fi
  AGENTS_MD_STATUS="dry-run"
elif [ -f "$AGENTS_MD_DST" ]; then
  if cmp -s "$AGENTS_MD_SRC" "$AGENTS_MD_DST"; then
    echo "  ✅ AGENTS.md вже актуальний"
    AGENTS_MD_STATUS="up-to-date"
  else
    cp "$AGENTS_MD_DST" "$AGENTS_MD_DST.bak"
    echo "  ⚠️  Існуючий AGENTS.md збережено як AGENTS.md.bak"
    cp "$AGENTS_MD_SRC" "$AGENTS_MD_DST"
    echo "  ✅ Глобальні правила оновлено: $AGENTS_MD_DST"
    AGENTS_MD_STATUS="backed-up"
  fi
else
  mkdir -p "$(dirname "$AGENTS_MD_DST")"
  cp "$AGENTS_MD_SRC" "$AGENTS_MD_DST"
  echo "  ✅ Глобальні правила встановлено: $AGENTS_MD_DST"
  AGENTS_MD_STATUS="installed"
fi

# ---------------------------------------------------------------
# 5. Підсумок
# ---------------------------------------------------------------
echo ""
if [ "$DRY_RUN" = "yes" ]; then
  echo "📊 Підсумок (dry-run — фактичний стан на диску не змінено):"
else
  echo "📊 Підсумок:"
fi
echo "   ✅ Активно встановлено агентів: $installed_count"
if [ "$REGISTRY_FOUND" = "yes" ]; then
  echo "   ⛔ Деактивовано (.md.disabled) за цим прогоном: $disabled_count"
fi
echo "   📦 Каталог агентів: $AGENTS_SRC"
echo "   📂 Встановлено до: $AGENTS_DIR"
if [ "$AGENTS_MD_STATUS" = "missing" ]; then
  echo "   ⚠️ Глобальні правила: джерело не знайдено — пропущено"
elif [ "$AGENTS_MD_STATUS" = "dry-run" ]; then
  echo "   📜 Глобальні правила: [dry-run] змін не буде (див. вище)"
elif [ "$AGENTS_MD_STATUS" = "up-to-date" ]; then
  echo "   📜 Глобальні правила: вже актуальні ($AGENTS_MD_DST)"
elif [ "$AGENTS_MD_STATUS" = "backed-up" ]; then
  echo "   📜 Глобальні правила: встановлено $AGENTS_MD_DST (попередню копію збережено як AGENTS.md.bak)"
else
  echo "   📜 Глобальні правила: встановлено $AGENTS_MD_DST"
fi
echo "   ℹ️  Перемикати агентами: ./toggle-agent.sh list|enable|disable"
if [ "$REGISTRY_FOUND" = "yes" ]; then
  echo "✅ Кастомні агенти встановлено (активні — з реєстру $AGENT_REGISTRY)."
else
  echo "✅ Кастомні агенти встановлено (усі — реєстр не знайдено)."
fi
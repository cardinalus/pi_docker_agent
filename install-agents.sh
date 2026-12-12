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
AGENT_REGISTRY="$SCRIPT_DIR/plugins/agents.txt"
# Джерело агентів: каталог VoltAgent/awesome-claude-code-subagents на GitHub.
# Формат URL: <RAW_BASE>/<category>/<name>.md (напр. .../categories/02-language-specialists/python-pro.md)
RAW_BASE="https://raw.githubusercontent.com/VoltAgent/awesome-claude-code-subagents/main/categories"
# Глобальні правила агента: plugins/AGENTS.md → батьківський каталог
# AGENTS_DIR, тобто $PI_HOME/agent/AGENTS.md (корінь agent-каталогу pi).
AGENTS_MD_SRC="$SCRIPT_DIR/plugins/AGENTS.md"
AGENTS_MD_DST="$(dirname "$AGENTS_DIR")/AGENTS.md"

usage() {
  cat <<EOF
Використання: $(basename "$0")

Завантажує агентів, перелічених у реєстрі $AGENT_REGISTRY
(формат рядка: category/agent-name), з GitHub
(VoltAgent/awesome-claude-code-subagents) у $AGENTS_DIR
та копіює глобальні правила plugins/AGENTS.md у $AGENTS_MD_DST
(лише якщо файл ще не існує — локальні кастомізації не перевстановлюються).

Ідемпотентно: агент, який уже лежить у $AGENTS_DIR (дефолтний
або власний), НЕ перевстановлюється — лише пропускається.

  -h, --help  ця довідка
EOF
}

for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
    *) echo "❌ Невідомий аргумент: $arg" >&2; usage >&2; exit 1 ;;
  esac
done

if [ ! -f "$AGENT_REGISTRY" ]; then
  echo "❌ Реєстр агентів не знайдено: $AGENT_REGISTRY" >&2
  echo "   Відновіть файл plugins/agents.txt (копія ~/pi-setup) і повторіть." >&2
  exit 1
fi

# Authorization для curl, якщо задано GITHUB_TOKEN (необов'язково —
# підвищує rate-limit api.github.com/raw; без токена теж працює).
# Заголовок передається через временний --config-файл (chmod 600), а не
# через -H у аргументах — інакше токен видимий в ps іншим локальним
# користувачам під час завантажень.
CURL_CONFIG=()
CURL_CONFIG_FILE=""
if [ -n "${GITHUB_TOKEN:-}" ]; then
  CURL_CONFIG_FILE="$(mktemp)"
  chmod 600 "$CURL_CONFIG_FILE"
  printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" > "$CURL_CONFIG_FILE"
  trap 'rm -f "$CURL_CONFIG_FILE"' EXIT
  CURL_CONFIG=(--config "$CURL_CONFIG_FILE")
fi

echo "🤖 Встановлення агентів з GitHub у $AGENTS_DIR..."
mkdir -p "$AGENTS_DIR"

# ---------------------------------------------------------------
# Парсинг реєстру: '#' — коментар, порожні рядки/пробіли ігноруються.
# Рядок = category/agent-name або category/agent-name.md.
# Сумісність з bash 3.2: без assoc-масивів — лише індексований масив.
# ---------------------------------------------------------------
registry_entries=()
# shellcheck disable=SC2162  # read у циклі: останній рядок без \n не губиться
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%%#*}"                       # зрізаємо коментар
  line="$(printf '%s' "$line" | tr -d '[:space:]')"
  [ -z "$line" ] && continue
  line="${line%.md}"                       # нормалізація: без розширення .md
  registry_entries+=("$line")
done < "$AGENT_REGISTRY"

echo "  ℹ️  Реєстр агентів: $AGENT_REGISTRY (${#registry_entries[@]} записів)"

installed_count=0
skipped_count=0
failed_count=0

for entry in ${registry_entries[@]+"${registry_entries[@]}"}; do
  case "$entry" in
    */*) : ;;
    *)
      echo "  ⚠️  Некоректний запис у реєстрі: '$entry' (очікувався формат category/name) — пропускаю."
      failed_count=$((failed_count + 1))
      continue
      ;;
  esac
  name="${entry##*/}"
  dst="$AGENTS_DIR/$name.md"

  # Ключова ідемпотентність: дефолтні та власні агенти ніколи не
  # перевстановлюються — лише пропуск, якщо файл уже є.
  if [ -f "$dst" ]; then
    echo "  ⏭  Агент '$name' уже встановлено — пропускаю."
    skipped_count=$((skipped_count + 1))
    continue
  fi

  # Завантаження у тимчасовий файл у тому ж каталозі: у разі невдачі
  # (мережа, 404) на диску не залишається часткового файлу.
  tmp="$dst.tmp.$$"
  download_ok=0
  if curl -fsSL ${CURL_CONFIG[@]+"${CURL_CONFIG[@]}"} "$RAW_BASE/$entry.md" -o "$tmp"; then
    download_ok=1
  elif [ -n "$CURL_CONFIG_FILE" ]; then
    # raw.githubusercontent.com повертає 404 на недійсний Bearer-токен:
    # повторюємо без авторизації, щоб невалідний GITHUB_TOKEN не ламав установку.
    rm -f "$tmp"
    if curl -fsSL "$RAW_BASE/$entry.md" -o "$tmp"; then
      download_ok=1
    fi
  fi
  if [ "$download_ok" -eq 0 ]; then
    rm -f "$tmp"
    echo "  ⚠️  Не вдалося завантажити '$entry' з $RAW_BASE/$entry.md — пропускаю."
    failed_count=$((failed_count + 1))
    continue
  fi

  # Валідація frontmatter: наявні рядки name: та description:.
  if ! grep -q '^name:' "$tmp" || ! grep -q '^description:' "$tmp"; then
    rm -f "$tmp"
    echo "  ⚠️  У агента '$name' немає коректного frontmatter (name/description) — пропускаю."
    failed_count=$((failed_count + 1))
    continue
  fi

  mv "$tmp" "$dst"
  echo "  ✅ Агент '$name' ($entry)"
  installed_count=$((installed_count + 1))
done

# ---------------------------------------------------------------
# Глобальні правила (AGENTS.md)
# plugins/AGENTS.md → $PI_HOME/agent/AGENTS.md (батьківський
# каталог AGENTS_DIR). Перезаписується без бекапу.
# ---------------------------------------------------------------
if [ ! -f "$AGENTS_MD_SRC" ]; then
  echo "  ⚠️  $AGENTS_MD_SRC не знайдено — глобальні правила пропущено."
elif [ -f "$AGENTS_MD_DST" ]; then
  # Ідемпотентність за аналогією з агентами: якщо файл уже існує — не
  # перевстановлюємо, щоб зберегти локальні кастомізації користувача.
  echo "  ⏭  Глобальні правила вже існують — пропускаю (локальну копію збережено): $AGENTS_MD_DST"
else
  mkdir -p "$(dirname "$AGENTS_MD_DST")"
  cp "$AGENTS_MD_SRC" "$AGENTS_MD_DST"
  echo "  ✅ Глобальні правила встановлено: $AGENTS_MD_DST"
fi

# ---------------------------------------------------------------
# Підсумок. Невдалі завантаження — лише попередження (exit 0);
# non-zero лишається лише за відсутності реєстру (вище).
# ---------------------------------------------------------------
echo ""
echo "📊 Підсумок:"
echo "   ✅ Встановлено агентів: $installed_count"
echo "   ⏭  Пропущено (вже встановлені): $skipped_count"
if [ "$failed_count" -gt 0 ]; then
  echo "   ⚠️  Не вдалося: $failed_count (див. попередження вище)"
fi
echo "   📂 Встановлено до: $AGENTS_DIR"

if [ "$failed_count" -gt 0 ]; then
  echo "⚠️  Агентів встановлено з попередженнями ($failed_count не вдалося) — повторіть за потреби."
else
  echo "✅ Агентів встановлено згідно з реєстром $AGENT_REGISTRY."
fi
exit 0
#!/usr/bin/env bash
# ==========================================
# Виводить список моделей, які підтримує Splash (https://github.com/incoai/splash)
# Джерело: README репозиторію, секція "## Models" (таблиця Model | GGUF | MLX)
# ==========================================
set -euo pipefail

RAW_URL="https://raw.githubusercontent.com/incoai/splash/main/README.md"
CACHE_FILE="${TMPDIR:-/tmp}/splash-models-cache.txt"
CACHE_TTL_SEC=86400  # 24 години

FORMAT="table"   # table | ids | tsv | json
FORCE=0

usage() {
  cat << USAGE
Використання: $(basename "$0") [опції]

Опції:
  --format table|ids|tsv|json  Формат виводу (за замовчуванням: table)
  --refresh                    Ігнорувати кеш і оновити з GitHub
  -h, --help                   Ця довідка

Приклади:
  $(basename "$0")                 # таблиця: модель | GGUF ID | MLX ID
  $(basename "$0") --format ids    # лише GGUF ID (зручно для --model)
  $(basename "$0") --format tsv    # TSV: назва\tGGUF\tMLX (для парсингу)
  $(basename "$0") --format json   # JSON-масив об'єктів
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --format) FORMAT="${2:?--format вимагає значення: table|ids|tsv|json}"; shift 2 ;;
    --format=*) FORMAT="${1#*=}"; shift ;;
    --refresh) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "❌ Невідома опція: $1" >&2; usage; exit 1 ;;
  esac
done

case "$FORMAT" in table|ids|tsv|json) ;; *) echo "❌ Невідомий формат: $FORMAT (table|ids|tsv|json)" >&2; exit 1 ;; esac

# --- Отримання README (спочатку валідний кеш, потім мережа, потім старий кеш) ---
readme=""
if [ "$FORCE" -eq 0 ] && [ -f "$CACHE_FILE" ]; then
  age=$(( $(date +%s) - $(date -r "$CACHE_FILE" +%s) ))
  if [ "$age" -lt "$CACHE_TTL_SEC" ]; then
    readme=$(cat "$CACHE_FILE")
  fi
fi

if [ -z "$readme" ]; then
  fetched=$(curl -fsSL --max-time 15 "$RAW_URL" 2>/dev/null || true)
  if [ -n "$fetched" ]; then
    readme="$fetched"
    printf '%s\n' "$readme" > "$CACHE_FILE" || true
  elif [ -f "$CACHE_FILE" ]; then
    readme=$(cat "$CACHE_FILE")
    echo "⚠️ Мережа недоступна — використовую застарілий кеш ($CACHE_FILE)" >&2
  fi
fi

if [ -z "$readme" ]; then
  echo "❌ Не вдалося отримати README зі Splash і кеш відсутній." >&2
  echo "   Перевір інтернет і запусти: $(basename "$0") --refresh" >&2
  exit 1
fi

# --- Парсинг таблиці моделей з секції "## Models" ---
# Рядок таблиці має вигляд: | Name | [`OWNER/REPO:VARIANT`](url) | [`OWNER/REPO`](url) |
parse_table() {
  printf '%s\n' "$readme" | awk '
    /^## Models/            { in_sec = 1; next }
    /^## /                  { in_sec = 0 }
    in_sec && /^\|/ {
      line = $0
      # пропускаємо заголовок та роздільник
      if (line ~ /^\|[ :-]*\|/ || line ~ /\| *-+ *\|/) next
      if (line ~ /^\| *Model *\|/) next
      # розділяємо клітинки
      n = split(line, cells, "|")
      # cells[1] порожній, cells[2]=name, cells[3]=gguf, cells[4]=mlx
      if (n < 4) next
      name = cells[2]; gguf = cells[3]; mlx = cells[4]
      gsub(/^ +| +$/, "", name)
      gsub(/^ +| +$/, "", gguf)
      gsub(/^ +| +$/, "", mlx)
      if (name == "" || name == "Model") next
      # витягуємо текст посилання з [`text`](url) -> text
      gsub(/^[^`]*`/, "", gguf); gsub(/`\].*$/, "", gguf)
      gsub(/^[^`]*`/, "", mlx);  gsub(/`\].*$/, "", mlx)
      print name "\t" gguf "\t" mlx
    }
  '
}

MODELS=$(parse_table)

if [ -z "$MODELS" ]; then
  echo "❌ Не вдалося розпарсити таблицю моделей — структура README Splash могла змінитися." >&2
  echo "   Очікувалась секція '## Models' з таблицею | Model | GGUF example | MLX example |" >&2
  exit 1
fi

# --- Виведення у вибраному форматі ---
case "$FORMAT" in
  table)
    printf "%-45s %-58s %s\n" "MODEL" "GGUF ID (--model)" "MLX ID"
    printf '%.0s-' {1..140}; echo
    printf '%s\n' "$MODELS" | awk -F'\t' '{ printf "%-45s %-58s %s\n", $1, $2, $3 }'
    COUNT=$(printf '%s\n' "$MODELS" | wc -l | tr -d ' ')
    echo
    echo "Знайдено моделей: $COUNT"
    ;;
  ids)
    printf '%s\n' "$MODELS" | awk -F'\t' '{ print $2 }'
    ;;
  tsv)
    printf '%s\n' "$MODELS"
    ;;
  json)
    printf '%s\n' "$MODELS" | awk -F'\t' '
      BEGIN { printf "[\n" }
      {
        gsub(/"/, "\\\"", $1); gsub(/"/, "\\\"", $2); gsub(/"/, "\\\"", $3)
        printf "%s  {\"model\": \"%s\", \"gguf\": \"%s\", \"mlx\": \"%s\"}\n", (NR > 1 ? "," : ""), $1, $2, $3
      }
      END { print "]" }
    '
    ;;
esac
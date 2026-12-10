#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Спільні константи (PI_HOME, IMAGE_NAME, PATH) — у lib/ поряд зі скриптом
if [ ! -f "$SCRIPT_DIR/lib/common.sh" ]; then
  echo "❌ Не знайдено $SCRIPT_DIR/lib/common.sh (спільні константи)." >&2
  echo "   Переконайтесь, що каталог lib/ лежить поряд зі скриптом, і повторіть." >&2
  exit 1
fi
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

PLUGIN_SRC="$SCRIPT_DIR/plugins"
EXT_SRC="$PLUGIN_SRC/extensions"
PKG_LIST="$PLUGIN_SRC/packages.txt"

EXT_DST="$PI_HOME/agent/extensions"

if [ ! -d "$EXT_SRC" ]; then
  echo "❌ Каталог плагінів не знайдено: $EXT_SRC" >&2
  exit 1
fi

echo "🔌 Починаю встановлення плагінів та розширень Pi Agent..."
mkdir -p "$EXT_DST"

# ---------------------------------------------------------------
# 1. Розширення (.ts): копіювання з бекапом існуючих файлів
# ---------------------------------------------------------------
echo "  -> Копіювання розширень з $EXT_SRC..."
shopt -s nullglob
ts_files=("$EXT_SRC"/*.ts)
shopt -u nullglob
if [ ${#ts_files[@]} -eq 0 ]; then
  echo "  ⚠️ У $EXT_SRC немає .ts-файлів — пропускаю."
fi
for f in ${ts_files[@]+"${ts_files[@]}"}; do
  name="$(basename "$f")"
  if [ -f "$EXT_DST/$name" ] && ! cmp -s "$f" "$EXT_DST/$name"; then
    cp "$EXT_DST/$name" "$EXT_DST/$name.bak"
    echo "     ⚠️  '$name' відрізняється — копію збережено як $name.bak"
  fi
  cp "$f" "$EXT_DST/$name"
  echo "     ✅ $name"
done

# ---------------------------------------------------------------
# 2. Сироти: файли в EXT_DST, яких немає в EXT_SRC — запитуємо
# ---------------------------------------------------------------
orphans=()
for f in "$EXT_DST"/*.ts; do
  [ -e "$f" ] || continue
  base="$(basename "$f")"
  [ -f "$EXT_SRC/$base" ] || orphans+=("$base")
done
if [ ${#orphans[@]} -gt 0 ]; then
  echo ""
  echo "  🗑  Знайдено розширення, яких немає у $EXT_SRC:"
  for o in "${orphans[@]}"; do echo "       - $o"; done
  remove_orphans="no"
  if [ -t 0 ]; then
    read -r -p "  Видалити їх? (yes/no): " remove_orphans || remove_orphans="no"
  else
    echo "  (неінтерактивний запуск — лишаю без змін)"
  fi
  if [[ "$remove_orphans" == "yes" ]]; then
    for o in "${orphans[@]}"; do
      rm -f "$EXT_DST/$o" "$EXT_DST/$o.bak"
      echo "     🗑  Видалено: $o"
    done
  else
    echo "     ℹ️  Залишено."
  fi
fi

# ---------------------------------------------------------------
# 3. Реєстрація npm-пакетів у global settings Pi.
#    Самі пакети встановлено в образ як root (див. Dockerfile в
#    install-pi-stack.sh): `pi install npm:...` у runtime-контейнері
#    падає з EACCES (user 'node' не пише у /usr/local/lib/node_modules),
#    і контейнер --rm у будь-якому разі втратив би результат npm install -g.
#    Тому лише записуємо пакети у settings.json (ідемпотентно).
# ---------------------------------------------------------------
if [ -f "$PKG_LIST" ]; then
  # Пакети: непорожні рядки без коментарів
  # (|| [ -n "$line" ]: останній рядок без \n не губиться)
  pkg_lines=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"                       # зрізаємо коментар
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [ -n "$line" ] && pkg_lines+=("$line")
  done < "$PKG_LIST"

  if [ ${#pkg_lines[@]} -gt 0 ]; then
    echo "  -> Реєстрація npm-пакетів: ${pkg_lines[*]}"
    if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
      echo "❌ Docker-образ '$IMAGE_NAME' не знайдено." >&2
      echo "   Спершу запустіть install-pi-stack.sh (він збере образ) і повторіть спробу." >&2
      exit 1
    fi
    # Пакети передаємо через аргументи контейнеру — без вставки в код
    docker run --rm \
      --entrypoint node \
      -v "$PI_HOME:/home/node/.pi" \
      "$IMAGE_NAME" -e '
        const fs = require("fs");
        const path = "/home/node/.pi/agent/settings.json";
        const pkgs = process.argv.slice(1);
        let settings = {};
        try { settings = JSON.parse(fs.readFileSync(path, "utf8")); }
        catch (e) { if (e.code !== "ENOENT") throw e; }
        settings.packages = Array.isArray(settings.packages) ? settings.packages : [];
        const sourceOf = (p) => (typeof p === "string" ? p : p.source);
        for (const pkg of pkgs) {
          if (!settings.packages.some((p) => sourceOf(p) === pkg)) {
            settings.packages.push(pkg);
            console.log("Додано до settings.json: " + pkg);
          } else {
            console.log("Пакет уже зареєстрований: " + pkg);
          }
        }
        fs.writeFileSync(path, JSON.stringify(settings, null, 2) + "\n");
      ' -- "${pkg_lines[@]}"
  fi
else
  echo "  ⚠️ $PKG_LIST не знайдено — реєстрацію npm-пакетів пропущено."
fi

echo "✅ Усі плагіни та розширення успішно встановлені!"
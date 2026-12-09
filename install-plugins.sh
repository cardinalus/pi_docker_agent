#!/usr/bin/env bash
set -euo pipefail

PI_HOME="$HOME/.pi-docker"
IMAGE_NAME="pi-python-dev"

echo "🔌 Починаю встановлення плагінів та розширень Pi Agent..."
mkdir -p "$PI_HOME/agent/extensions"

# 1. Локальний плагін безпеки (safety-gate.ts)
echo "  -> Створення плагіна безпеки (safety-gate.ts)..."
cat << 'EOF' > "$PI_HOME/agent/extensions/safety-gate.ts"
import type { ExtensionAPI } from "@mariozechner/pi-coding-agent";

const FORBIDDEN_PATHS = [
  /(^|\/)\.env(\.|$)/i,
  /\.env(\.[a-z0-9]+)?$/i,          // будь-які *.env та .env.* (app.env, .env.local тощо)
  /(^|\/)\.ssh(\/|$)/i,
  /(^|\/)\.aws(\/|$)/i,
  /\.(pem|key|p12|pfx)$/i,
  /(^|\/)secrets?\.(json|ya?ml)$/i,
  /(^|\/)prod(uction)?\.(ya?ml|json|toml|ini)$/i,
];

const FORBIDDEN_BASH = [
  // читання секретів через будь-яку з цих утиліт (включно з secrets.*/prod.*)
  /\b(cat|less|more|head|tail|bat|grep|rg|sed|awk|cp|mv|base64|xxd|od|strings)\b[^\n]*(\.env(\.[a-z0-9]+)?|\.ssh|\.aws|\.(pem|key)|secrets?\.(json|ya?ml)|prod(uction)?\.(ya?ml|json|toml|ini))\b/i,
  // env/printenv як команда-дамп (env, env | grep, printenv, "env" у sh -c);
  // НЕ чіпаємо: шляхи (/usr/bin/env), легітимні env VAR=1 cmd, згадки "env" у тексті
  /(^|[\s|;>&("])(sudo\s+)?(printenv|env)\s*(\||["';]|$)/i,
  // запис на .env: echo > .env, tee .env, cp/mv/rsync на .env
  /(\>|tee\b|cp\b|mv\b|rsync\b)[^\n]*\.env(\.[a-z0-9]+)?(\s|$)/i,
];

const CONFIRM_BASH = [
  { regex: /\bgit\s+push\b/i, label: "Відправка змін у віддалений репозиторій (git push)" },
  { regex: /\bgit\s+reset\s+--hard\b/i, label: "Жорсткий скид Git (git reset --hard)" },
  { regex: /\b(psql|mysql|sqlite3|pgcli)\b/i, label: "Прямий запуск клієнта бази даних" },
  { regex: /\b(DROP|TRUNCATE|DELETE\s+FROM|ALTER\s+TABLE)\b/i, label: "Деструктивний SQL-запит" },
  { regex: /\balembic\s+(upgrade|downgrade)\b/i, label: "Запуск міграцій БД (Alembic)" },
  { regex: /\brm\s+-rf\b/i, label: "Рекурсивне видалення файлів (rm -rf)" },
  { regex: /\bdocker\s+(rm|rmi|system\s+prune|volume\s+rm)\b/i, label: "Видалення Docker-ресурсів" },
];

function isProtectedPath(filePath: string): boolean {
  if (/\.env\.(example|sample|template)$/i.test(filePath)) {
    return false;
  }
  return FORBIDDEN_PATHS.some((regex) => regex.test(filePath));
}

export default function (pi: ExtensionAPI) {
  pi.on("tool_call", async (event, ctx) => {
    if (event.toolName === "read" || event.toolName === "write" || event.toolName === "edit") {
      const targetPath = String(event.input.path || event.input.file_path || "");
      if (isProtectedPath(targetPath)) {
        return {
          block: true,
          reason: `Доступ до файлу '${targetPath}' заборонено політикою безпеки. Використовуй .env.example або запитай структуру змінних у користувача.`,
        };
      }
    }

    if (event.toolName === "bash") {
      const cmd = String(event.input.command || "");
      const sanitizedCmd = cmd.replace(/\.env\.(example|sample|template)\b/gi, "");

      for (const regex of FORBIDDEN_BASH) {
        if (regex.test(sanitizedCmd)) {
          return {
            block: true,
            reason: "Команду заблоковано: пряме читання секретів, ключів або файлів .env заборонено.",
          };
        }
      }

      for (const rule of CONFIRM_BASH) {
        if (rule.regex.test(cmd)) {
          if (!ctx.hasUI) {
            return { block: true, reason: `Заблоковано правилом безпеки: ${rule.label}` };
          }
          const approved = await ctx.ui.confirm(
            `⚠️ Потрібне підтвердження (${rule.label})`,
            `Агент хоче виконати команду:\n\n  ${cmd}\n\nДозволити виконання?`
          );
          if (!approved) {
            return {
              block: true,
              reason: "Користувач відхилив виконання цієї команди. Запропонуй безпечнішу альтернативу.",
            };
          }
          break;
        }
      }
    }

    if (event.toolName.includes("sql") || event.toolName.includes("postgres")) {
      const query = JSON.stringify(event.input);
      if (/\b(INSERT|UPDATE|DELETE|DROP|ALTER|TRUNCATE|CREATE)\b/i.test(query)) {
        if (!ctx.hasUI) {
          // print/JSON-режим: confirm неможливий — блокуємо замість падіння розширення
          return { block: true, reason: "Заблоковано правилом безпеки: зміни в БД через MCP потребують інтерактивного підтвердження." };
        }
        const approved = await ctx.ui.confirm(
          "⚠️ Зміна даних у БД через MCP",
          `Агент хоче виконати запит:\n\n  ${query}\n\nДозволити?`
        );
        if (!approved) {
          return { block: true, reason: "Користувач заборонив зміну даних у БД." };
        }
      }
    }
  });
}
EOF

# 2. Локальний індикатор швидкості (speed-meter.ts)
echo "  -> Створення плагіна вимірювання швидкості (speed-meter.ts)..."
cat << 'EOF' > "$PI_HOME/agent/extensions/speed-meter.ts"
import type { ExtensionAPI } from "@mariozechner/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  let startTime = 0;
  let firstTokenTime = 0;
  let outputTokens = 0;

  pi.on("message_start", async (event, ctx) => {
    if (event.message.role === "assistant") {
      startTime = performance.now();
      firstTokenTime = 0;
      outputTokens = 0;
      ctx.ui.setStatus("speed", "⚡ генерація...");
    }
  });

  pi.on("message_update", async (event, ctx) => {
    if (event.message.role === "assistant") {
      const now = performance.now();
      if (firstTokenTime === 0) {
        firstTokenTime = now;
      }

      const usageTokens = event.message.usage?.output;
      if (typeof usageTokens === "number" && usageTokens > 0) {
        outputTokens = usageTokens;
      } else {
        outputTokens += 1;
      }

      const decodeSec = (now - firstTokenTime) / 1000;
      if (decodeSec > 0.1 && outputTokens > 1) {
        const tps = (outputTokens / decodeSec).toFixed(1);
        ctx.ui.setStatus("speed", `⚡ ${tps} tok/s`);
      }
    }
  });

  pi.on("message_end", async (event, ctx) => {
    if (event.message.role === "assistant" && startTime > 0) {
      const endTime = performance.now();
      const usageTokens = event.message.usage?.output || outputTokens;
      const ttftMs = firstTokenTime > 0 ? Math.round(firstTokenTime - startTime) : 0;
      const decodeSec = firstTokenTime > 0 ? (endTime - firstTokenTime) / 1000 : (endTime - startTime) / 1000;

      if (decodeSec > 0 && usageTokens > 0) {
        const tps = (usageTokens / decodeSec).toFixed(1);
        ctx.ui.setStatus("speed", `⚡ ${tps} tok/s · TTFT ${ttftMs}ms`);
      }
    }
  });
}
EOF

# 3. Встановлення зовнішніх npm-пакетів Pi всередині контейнера
echo "  -> Встановлення пакету субагентів (@tintinweb/pi-subagents)..."
if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  echo "❌ Docker-образ '$IMAGE_NAME' не знайдено." >&2
  echo "   Спершу запустіть install-pi-stack.sh (він збере образ) і повторіть спробу." >&2
  exit 1
fi
docker run --rm \
  -v "$PI_HOME:/home/node/.pi" \
  "$IMAGE_NAME" install npm:@tintinweb/pi-subagents

echo "✅ Усі плагіни та розширення успішно встановлені!"
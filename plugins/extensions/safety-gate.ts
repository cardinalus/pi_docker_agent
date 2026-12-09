import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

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

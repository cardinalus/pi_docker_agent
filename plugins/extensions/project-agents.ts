/**
 * project-agents.ts — встановлення project-агентів із каталогу VoltAgent
 * (github.com/VoltAgent/awesome-claude-code-subagents) у `<cwd>/.pi/agents/`.
 *
 * Механізм (discovery pi-subagents):
 *   * агенти читаються з `<cwd>/.pi/agents/*.md` з найвищим пріоритетом —
 *     project-агент того ж name перекриває global;
 *   * каталог перечитується при кожному виклику Agent — /reload не потрібен.
 *
 * Це розширення реєструє ОДНУ команду /project-agents з трьома підкомандами:
 *   * `list`   — перелік агентів, встановлених у `<cwd>/.pi/agents/*.md`
 *                (ім'я з frontmatter `name:`, якщо воно є, інакше — базове
 *                ім'я файла);
 *   * `add`    — інтерактивне встановлення:
 *                  1. категорії: GET api.github.com/.../contents/categories —
 *                     JSON-масив, фільтр type=="dir" — пікер категорій;
 *                  2. агенти категорії: GET .../contents/categories/{category} —
 *                     фільтр type=="file" && name.endsWith(".md") &&
 *                     name !== "README.md" — пікер агентів (.md зрізано);
 *                  3. завантаження raw з raw.githubusercontent.com (global fetch);
 *                  4. запис у `<cwd>/.pi/agents/<agent>.md` (mkdir -p).
 *                     Ідемпотентно: якщо файл уже існує — повідомляємо і
 *                     пропускаємо (нічого не перезаписуємо).
 *                Швидкий шлях: `add <каталог>/<агент>` — без пікерів (працює
 *                навіть у неінтерактивному режимі).
 *   * `remove` — пікер по встановлених файлах `<cwd>/.pi/agents/*.md` і видалення
 *                вибраного. ТІЛЬКИ project-локальні (кастомні) агенти — глобальний
 *                каталог агентів (getAgentDir()/agents) НЕ чіпається взагалі.
 *
 * Мережа: global fetch (Node 18+; доступний у розширеннях pi — див. docs
 * extensions.md: приклади async factory та tool_result використовують fetch).
 * GitHub API без авторизації лімітований 60 req/год: на 403/429 показуємо
 * зрозуміле повідомлення із порадою встановити GITHUB_TOKEN (якщо змінна
 * середовища задана — автоматично додаємо її як Authorization: Bearer).
 * Усі мережеві/FS-помилки ловляться і репортяться через notify — розширення
 * не падає.
 *
 * Zero-dependency (окрім імпортів з @earendil-works/pi-coding-agent та
 * @earendil-works/pi-tui): install-plugins.sh копіює одиночний .ts-файл без
 * node_modules. Завантажується через jiti — build-крок не потрібен (сумісно
 * з Node 22).
 *
 * Сумісність реєстрації: install-plugins.sh копіює plugins/extensions/*.ts
 * як є у ~/.pi/agent/extensions/ — збережено ім'я файла та сигнатуру
 * default-експорту factory (pi: ExtensionAPI), тож reinstall працює без змін.
 */

import * as fs from "node:fs";
import * as path from "node:path";
import type { ExtensionAPI, ExtensionCommandContext } from "@earendil-works/pi-coding-agent";
import { CONFIG_DIR_NAME, DynamicBorder, parseFrontmatter } from "@earendil-works/pi-coding-agent";
import { Container, type SelectItem, SelectList, Text } from "@earendil-works/pi-tui";

/**
 * Поля frontmatter, які нас цікавлять. Значення — `unknown`, бо
 * parseFrontmatter запускає справжній YAML-парсер: може з'явитися будь-який
 * скаляр чи колекція. Type alias (не interface) — щоб підхопити implicit
 * index signature, який вимагає generic-параметр parseFrontmatter.
 */
type AgentFrontmatter = {
	name?: unknown;
	description?: unknown;
};

/** Встановлений агент: файл у `<cwd>/.pi/agents/` + його представлення. */
interface AgentInfo {
	/** Ім'я файла, напр. "api-designer.md". */
	fileName: string;
	/** Ім'я агента: frontmatter `name:` або базове ім'я файла. */
	agentName: string;
	description: string;
}

/** Запис відповіді GitHub contents API (нам потрібні лише name і type). */
interface GitHubEntry {
	name?: string;
	type?: string;
}

/** API категорій каталогу VoltAgent. */
const CATEGORIES_API =
	"https://api.github.com/repos/VoltAgent/awesome-claude-code-subagents/contents/categories";

/** Базовий URL raw-файлів каталогу (гілка main). */
const RAW_BASE =
	"https://raw.githubusercontent.com/VoltAgent/awesome-claude-code-subagents/main/categories";

/** Таймаут мережевих запитів (інакше команда може зависнути без Esc-скасування). */
const FETCH_TIMEOUT_MS = 30_000;

/** Максимальна довжина опису агента в рядках SelectList / list (щоб не розпирав колонку). */
const MAX_DESC_LEN = 80;

/**
 * Загальний інтерактивний вибір через пошуковий SelectList (pi-tui): друковані
 * символи — фільтр, ↑↓ — навігація, Enter — вибір, Esc — скасування.
 * Повертає value вибраного елемента або undefined (скасовано).
 */
async function pickFromList(
	ctx: ExtensionCommandContext,
	title: string,
	items: SelectItem[],
): Promise<string | undefined> {
	return await ctx.ui.custom<string | undefined>((tui, theme, _kb, done) => {
		const container = new Container();
		container.addChild(new DynamicBorder((str: string) => theme.fg("accent", str)));
		container.addChild(new Text(theme.fg("accent", theme.bold(title))));

		// Ручний стан фільтра: SelectList.handleInput (pi-tui 1.9.1) реагує ЛИШЕ на
		// keybinding-и (↑↓/PageUp/PageDown/Enter/Esc) і ігнорує друковані символи —
		// setFilter() в рантаймі ніхто не викликає. Тому друковані клавіші та
		// Backspace обробляємо тут самі; решту кейів форвардимо SelectList-у.
		let filter = "";

		const selectList = new SelectList(items, Math.min(items.length, 12), {
			selectedPrefix: (text) => theme.fg("accent", text),
			selectedText: (text) => theme.fg("accent", text),
			description: (text) => theme.fg("muted", text),
			scrollInfo: (text) => theme.fg("dim", text),
			noMatch: (text) => theme.fg("warning", text),
		});
		selectList.onSelect = (item) => done(item.value);
		selectList.onCancel = () => done(undefined);
		container.addChild(selectList);

		container.addChild(new Text(theme.fg("dim", "typing — пошук (від початку імені) • ↑↓ — навігація • enter — вибір • esc — скасувати")));
		container.addChild(new DynamicBorder((str: string) => theme.fg("accent", str)));

		return {
			// PageUp/PageDown гортають список, а не fullscreen-транскрипт.
			capturesViewportInput: selectList.capturesViewportInput,
			render(width: number) {
				return container.render(width);
			},
			invalidate() {
				container.invalidate();
			},
			handleInput(data: string) {
				// Backspace (DEL / BS) — стирати останній символ фільтра.
				if (data === "\x7f" || data === "\x08") {
					filter = filter.slice(0, -1);
					selectList.setFilter(filter);
				} else if (/^[\x20-\x7e]+$/.test(data)) {
					// Друковані символи (у т.ч. paste) — дописувати у фільтр.
					filter += data;
					selectList.setFilter(filter);
				} else {
					// Arrow keys / Enter / Esc / PageUp/PageDown — кейстинги SelectList-а.
					selectList.handleInput(data);
				}
				tui.requestRender();
			},
		};
	});
}

function errMessage(err: unknown): string {
	return err instanceof Error ? err.message : String(err);
}

/** Каталог project-агентів поточного проєкту: `<cwd>/.pi/agents`. */
function projectAgentsDir(cwd: string): string {
	return path.join(cwd, CONFIG_DIR_NAME, "agents");
}

/**
 * Валідатор імені (захист від path traversal): ім'я не може бути порожнім,
 * містити `/` або `\`, або мати `..`-сегмент. Застосовується до імен із
 * GitHub API (зовнішнє джерело) та аргументів команд перед будь-яким
 * path.join() чи побудовою URL.
 */
function isValidAgentName(name: string): boolean {
	if (name.length === 0) return false;
	if (name.includes("/") || name.includes("\\")) return false;
	return !name.split(/[/\\]/).includes("..");
}

/** Зчитати frontmatter файла; будь-яка помилка (відсутній блок, пошкоджений YAML) — порожній об'єкт. */
function readAgentFrontmatter(filePath: string): AgentFrontmatter {
	try {
		let content = fs.readFileSync(filePath, "utf-8");
		// Знімаємо початковий UTF-8 BOM: завантажувач pi (parseAgentFrontmatter у
		// pi-subagents) його теж знімає — без цього файл з BOM парситься як {}
		// і ми хибно рапортуємо ім'я за базой файла.
		if (content.charCodeAt(0) === 0xfeff) content = content.slice(1);
		const { frontmatter } = parseFrontmatter<AgentFrontmatter>(content);
		return frontmatter;
	} catch {
		return {};
	}
}

/** Зібрати AgentInfo з імені файла та шляху до нього. */
function agentInfo(fileName: string, filePath: string): AgentInfo {
	const baseName = fileName.slice(0, -".md".length);
	const fm = readAgentFrontmatter(filePath);
	const agentName = typeof fm.name === "string" && fm.name.trim() ? fm.name.trim() : baseName;
	const description =
		typeof fm.description === "string" && fm.description.trim() ? fm.description.trim() : "(без опису)";
	return { fileName, agentName, description };
}

/** Усі встановлені project-агенти: `<cwd>/.pi/agents/*.md`, відсортовані за іменем. */
function listInstalledAgents(cwd: string): AgentInfo[] {
	const dir = projectAgentsDir(cwd);
	let entries: fs.Dirent[];
	try {
		entries = fs.readdirSync(dir, { withFileTypes: true });
	} catch {
		return [];
	}
	const result: AgentInfo[] = [];
	for (const entry of entries) {
		if (!entry.name.endsWith(".md")) continue;
		if (!entry.isFile() && !entry.isSymbolicLink()) continue;
		result.push(agentInfo(entry.name, path.join(dir, entry.name)));
	}
	result.sort((a, b) => a.agentName.localeCompare(b.agentName));
	return result;
}

/**
 * GitHub API headers: Accept + User-Agent (вимагається GitHub API) і, якщо
 * задано GITHUB_TOKEN, — Authorization: Bearer (ліміт 60→5000 req/год).
 */
function githubHeaders(): Record<string, string> {
	const headers: Record<string, string> = {
		Accept: "application/vnd.github+json",
		"User-Agent": "pi-project-agents-extension",
	};
	const token = process.env.GITHUB_TOKEN?.trim();
	if (token) headers.Authorization = `Bearer ${token}`;
	return headers;
}

/** Повідомлення про rate limit (403/429) — з порадою щодо GITHUB_TOKEN. */
function rateLimitMessage(): string {
	return process.env.GITHUB_TOKEN?.trim()
		? "GitHub API: перевищено rate limit навіть із GITHUB_TOKEN (ліміт 5000 req/год) — спробуйте пізніше."
		: "GitHub API: перевищено rate limit (60 запитів/год без авторизації). Встановіть змінну середовища GITHUB_TOKEN (personal access token GitHub) — ліміт зростає до 5000 req/год.";
}

/**
 * GET JSON-ендпоінт GitHub API з таймаутом і авторизацією з GITHUB_TOKEN.
 * Кидє Error із людським повідомленням — викликач ловить і репортить notify.
 */
async function fetchGitHubJson(url: string): Promise<unknown> {
	let res: Response;
	try {
		res = await fetch(url, { headers: githubHeaders(), signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
	} catch (err) {
		throw new Error(`помилка запиту до GitHub (${url}): ${errMessage(err)}`);
	}
	if (res.status === 403 || res.status === 429) {
		throw new Error(rateLimitMessage());
	}
	if (!res.ok) {
		throw new Error(`GitHub API повернув HTTP ${res.status} для ${url}`);
	}
	try {
		return await res.json();
	} catch (err) {
		throw new Error(`не вдалося розпарсити JSON-відповідь GitHub API (${url}): ${errMessage(err)}`);
	}
}

/** Фільтрувати відповідь contents API до записів { name, type }. */
function asEntries(data: unknown): GitHubEntry[] {
	if (!Array.isArray(data)) {
		throw new Error("GitHub API повернув очікуваний масив записів — отримано не масив");
	}
	return data.filter((e): e is GitHubEntry => typeof e === "object" && e !== null);
}

/** Категорії каталогу (записи type=="dir" у /contents/categories). */
async function fetchCategories(): Promise<string[]> {
	const data = await fetchGitHubJson(CATEGORIES_API);
	return asEntries(data)
		.filter((e) => e.type === "dir" && typeof e.name === "string" && e.name.length > 0)
		.map((e) => e.name as string);
}

/** Агенти категорії: type=="file", *.md, крім README.md; імена без .md. */
async function fetchAgents(category: string): Promise<string[]> {
	if (!isValidAgentName(category)) {
		throw new Error(`некоректна назва категорії: '${category}'`);
	}
	const data = await fetchGitHubJson(`${CATEGORIES_API}/${encodeURIComponent(category)}`);
	return asEntries(data)
		.filter(
			(e) =>
				e.type === "file" &&
				typeof e.name === "string" &&
				e.name.endsWith(".md") &&
				e.name !== "README.md",
		)
		.map((e) => (e.name as string).slice(0, -".md".length));
}

/** Завантажити raw-файл агента: categories/{category}/{agent}.md (гілка main). */
async function fetchAgentMarkdown(category: string, agent: string): Promise<string> {
	if (!isValidAgentName(category) || !isValidAgentName(agent)) {
		throw new Error(`некоректні категорія/агент: '${category}/${agent}'`);
	}
	const url = `${RAW_BASE}/${encodeURIComponent(category)}/${encodeURIComponent(agent)}.md`;
	let res: Response;
	try {
		res = await fetch(url, { signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
	} catch (err) {
		throw new Error(`помилка завантаження ${url}: ${errMessage(err)}`);
	}
	if (!res.ok) {
		throw new Error(`raw.githubusercontent.com повернув HTTP ${res.status} для ${url}`);
	}
	return await res.text();
}

// ---------------------------------------------------------------------
// Підкоманди
// ---------------------------------------------------------------------

/** /project-agents list — встановлені project-агенти. */
function cmdList(ctx: ExtensionCommandContext): void {
	const dir = projectAgentsDir(ctx.cwd);
	const agents = listInstalledAgents(ctx.cwd);
	const lines: string[] = [`📋 Project-агенти (${dir}):`];
	if (agents.length === 0) {
		lines.push("  ℹ️ Немає встановлених агентів — додайте: /project-agents add");
	} else {
		for (const a of agents) {
			// Якщо pi реєструє агента за frontmatter `name:` (відрізняється від
			// імені файла) — показуємо обидва, щоб remove-аргумент був зрозумілим.
			const nameNote = a.fileName !== `${a.agentName}.md` ? ` [файл: ${a.fileName}]` : "";
			const desc =
				a.description.length > MAX_DESC_LEN ? `${a.description.slice(0, MAX_DESC_LEN - 1)}…` : a.description;
			lines.push(`  ✅ ${a.agentName}${nameNote} — ${desc}`);
		}
	}
	ctx.ui.notify(lines.join("\n"), "info");
}

/**
 * /project-agents add [каталог/агент] — встановити агента з каталогу VoltAgent.
 * Без аргумента: інтерактивні пікери (каталог → агент). З аргументом — швидкий
 * шлях `<каталог>/<агент>` (напр. `add 01-core-development/api-designer`),
 * який також працює у неінтерактивному режимі.
 */
async function cmdAdd(ctx: ExtensionCommandContext, arg: string): Promise<void> {
	let category = "";
	let agent = "";

	if (arg) {
		// Швидкий шлях: <каталог>/<агент[.md]>.
		const slash = arg.indexOf("/");
		if (slash <= 0 || slash === arg.length - 1) {
			ctx.ui.notify(
				`❌ Формат: /project-agents add <каталог>/<агент> (напр. add 01-core-development/api-designer), або bez аргумента — інтерактивний вибір.`,
				"error",
			);
			return;
		}
		category = arg.slice(0, slash);
		agent = arg.slice(slash + 1).replace(/\.md$/i, "");
		if (!isValidAgentName(category) || !isValidAgentName(agent)) {
			ctx.ui.notify(`❌ Некоректні категорія/агент: ${arg}`, "error");
			return;
		}
	} else {
		if (!ctx.hasUI) {
			ctx.ui.notify("❌ У неінтерактивному режимі вкажіть: /project-agents add <каталог>/<агент>", "error");
			return;
		}

		// Крок 1: категорії.
		let categories: string[];
		try {
			categories = await fetchCategories();
		} catch (err) {
			ctx.ui.notify(`❌ Не вдалося отримати категорії каталогу VoltAgent: ${errMessage(err)}`, "error");
			return;
		}
		if (categories.length === 0) {
			ctx.ui.notify("ℹ️ Каталог VoltAgent не повернув жодної категорії — спробуйте пізніше.", "info");
			return;
		}
		const pickedCategory = await pickFromList(
			ctx,
			`📦 Каталог VoltAgent — оберіть категорію (${categories.length})`,
			categories.map((c) => ({ value: c, label: c })),
		);
		if (!pickedCategory) {
			ctx.ui.notify("ℹ️ Додавання скасовано.", "info");
			return;
		}
		category = pickedCategory;

		// Крок 2: агенти категорії.
		let agents: string[];
		try {
			agents = await fetchAgents(category);
		} catch (err) {
			ctx.ui.notify(`❌ Не вдалося отримати агентів категорії '${category}': ${errMessage(err)}`, "error");
			return;
		}
		if (agents.length === 0) {
			ctx.ui.notify(`ℹ️ У категорії '${category}' немає .md-агентів.`, "info");
			return;
		}
		const pickedAgent = await pickFromList(
			ctx,
			`📦 Агенти «${category}» — оберіть агента (${agents.length})`,
			agents.map((a) => ({ value: a, label: a })),
		);
		if (!pickedAgent) {
			ctx.ui.notify("ℹ️ Додавання скасовано.", "info");
			return;
		}
		agent = pickedAgent;
		// Імена з API — зовнішнє джерело: валідуємо перед побудовою шляху.
		if (!isValidAgentName(agent)) {
			ctx.ui.notify(`❌ Некоректне ім'я агента з каталогу: '${agent}'`, "error");
			return;
		}
	}

	// Крок 3/4: ідемпотентна перевірка, завантаження, запис.
	const dir = projectAgentsDir(ctx.cwd);
	const target = path.join(dir, `${agent}.md`);
	if (fs.existsSync(target)) {
		ctx.ui.notify(`ℹ️ Агент '${agent}' уже встановлено: ${target} — пропуск (файл не перезаписується).`, "info");
		return;
	}

	let content: string;
	try {
		content = await fetchAgentMarkdown(category, agent);
	} catch (err) {
		ctx.ui.notify(`❌ Не вдалося завантажити '${category}/${agent}.md': ${errMessage(err)}`, "error");
		return;
	}

	try {
		fs.mkdirSync(dir, { recursive: true });
		fs.writeFileSync(target, content, "utf-8");
	} catch (err) {
		ctx.ui.notify(`❌ Не вдалося записати ${target}: ${errMessage(err)}`, "error");
		return;
	}
	ctx.ui.notify(
		`✅ Встановлено агента '${agent}' з каталогу VoltAgent (каталог: ${category}) → ${target}. ` +
			`pi-subagents перечитує ${dir} перед кожним викликом Agent — агент доступний одразу, без /reload.`,
		"info",
	);
}

/**
 * /project-agents remove [агент] — видалити встановленого project-агента.
 * Без аргумента: пошуковий пікер по файлах `<cwd>/.pi/agents/*.md`. З аргументом:
 * базове ім'я файла (з або без .md). Глобальний каталог агентів не чіпається —
 * видаляються ЛИШЕ project-локальні файли.
 */
async function cmdRemove(ctx: ExtensionCommandContext, arg: string): Promise<void> {
	const dir = projectAgentsDir(ctx.cwd);
	let fileName = "";

	if (arg) {
		const baseName = arg.replace(/\.md$/i, "");
		if (!isValidAgentName(baseName)) {
			ctx.ui.notify(`❌ Некоректне ім'я агента: ${arg}`, "error");
			return;
		}
		fileName = `${baseName}.md`;
	} else {
		if (!ctx.hasUI) {
			ctx.ui.notify("❌ У неінтерактивному режимі вкажіть: /project-agents remove <агент>", "error");
			return;
		}
		const agents = listInstalledAgents(ctx.cwd);
		if (agents.length === 0) {
			ctx.ui.notify(`ℹ️ У проєкті немає встановлених агентів (${dir}).`, "info");
			return;
		}
		const picked = await pickFromList(
			ctx,
			`🗑 Видалити project-агента (${agents.length} встановлено)`,
			agents.map((a) => ({
				value: a.fileName,
				label: a.agentName,
				description:
					a.description.length > MAX_DESC_LEN ? `${a.description.slice(0, MAX_DESC_LEN - 1)}…` : a.description,
			})),
		);
		if (!picked) {
			ctx.ui.notify("ℹ️ Видалення скасовано.", "info");
			return;
		}
		fileName = picked;
	}

	const target = path.join(dir, fileName);
	if (!fs.existsSync(target)) {
		ctx.ui.notify(`ℹ️ Файл агента не знайдено: ${target} (вже видалений?).`, "info");
		return;
	}
	try {
		fs.unlinkSync(target);
	} catch (err) {
		ctx.ui.notify(`❌ Не вдалося видалити ${target}: ${errMessage(err)}`, "error");
		return;
	}
	ctx.ui.notify(
		`✅ Видалено ${target} — агент більше не доступний для spawn (каталог перечитується перед кожним викликом Agent).`,
		"info",
	);
}

/** Інтерактивне меню при вході в `/project-agents` без підкоманди. */
async function cmdMenu(ctx: ExtensionCommandContext): Promise<void> {
	if (!ctx.hasUI) {
		cmdUsage(ctx);
		return;
	}
	const items: SelectItem[] = [
		{ value: "list", label: "📋 List — встановлені агенти", description: "Показати агентів у .pi/agents/" },
		{ value: "add", label: "📦 Add — додати агента", description: "Каталог VoltAgent: категорія → агент → завантаження" },
		{ value: "remove", label: "🗑 Remove — прибрати агента", description: "Видалити встановлений project-агент" },
	];
	const picked = await pickFromList(ctx, "⚙️ /project-agents — оберіть дію", items);
	if (!picked) {
		ctx.ui.notify("ℹ️ Скасовано.", "info");
		return;
	}
	switch (picked) {
		case "list":
			cmdList(ctx);
			break;
		case "add":
			await cmdAdd(ctx, "");
			break;
		case "remove":
			await cmdRemove(ctx, "");
			break;
	}
}

function cmdUsage(ctx: ExtensionCommandContext, unknownSub?: string): void {
	const lines = [
		"ℹ️ /project-agents — project-агенти з каталогу VoltAgent (awesome-claude-code-subagents)",
		"  /project-agents               — інтерактивне меню (без аргументів)",
		"  /project-agents list          — встановлені агенти (.pi/agents/*.md)",
		"  /project-agents add           — інтерактивно: категорія → агент (друк — фільтр, ↑↓, Enter)",
		"  /project-agents add <каталог>/<агент> — швидке встановлення (напр. add 01-core-development/api-designer)",
		"  /project-agents remove        — пошуковий вибір та видалення",
		"  /project-agents remove <агент> — швидке видалення",
		"",
		"Джерело: api.github.com + raw.githubusercontent.com (VoltAgent/awesome-claude-code-subagents).",
		"Ліміт GitHub API без авторизації — 60 req/год; для вищого ліміту встановіть GITHUB_TOKEN.",
	];
	if (unknownSub) lines.unshift(`⚠️ Невідома підкоманда: ${unknownSub}`);
	ctx.ui.notify(lines.join("\n"), "info");
}

export default function (pi: ExtensionAPI) {
	// -----------------------------------------------------------------
	// Команда /project-agents: list / add [каталог/агент] / remove [агент]
	// -----------------------------------------------------------------
	pi.registerCommand("project-agents", {
		description: "Project-агенти з каталогу VoltAgent: list / add / remove",
		handler: async (args, ctx) => {
			const [sub = "", ...rest] = args.trim().split(/\s+/);
			const arg = rest[0] ?? "";
			switch (sub) {
				case "":
					// /project-agents без підкоманди — інтерактивне меню-вибір.
					await cmdMenu(ctx);
					break;
				case "list":
					cmdList(ctx);
					break;
				case "add":
					await cmdAdd(ctx, arg);
					break;
				case "remove":
					await cmdRemove(ctx, arg);
					break;
				default:
					cmdUsage(ctx, sub);
			}
		},
	});
}
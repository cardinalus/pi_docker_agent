/**
 * project-agents.ts — per-project кастомізація субагентів для Pi.
 *
 * Проблема: глобальний набір агентів (каталог ~162 типів у plugins/agents/,
 * активні за замовчуванням — лише 13 з реєстру plugins/agents.txt) однаковий
 * для всіх проєктів. Якомусь проєкту потрібні додаткові каталожні агенти,
 * які глобально деактивовані (*.md.disabled), — не чіпаючи глобальний список.
 *
 * Механізм (discovery pi-subagents):
 *   * агенти читаються з `<cwd>/.pi/agents/*.md` з найвищим пріоритетом —
 *     project-агент того ж name перекриває global;
 *   * скануються ТІЛЬКИ `*.md` — файли `*.md.disabled` невидимі
 *     (це і є механізм деактивації);
 *   * каталог перечитується при кожному виклику Agent — reload не потрібен.
 *
 * Тому це розширення:
 *   1. На session_start читає манифест `<cwd>/.pi/agents.txt` (по одному імені
 *      на рядок; '#' — коментар, порожні рядки ігноруються — той самий формат,
 *      що й plugins/agents.txt) і матеріалізує кожне ім'я: копіює
 *      `AGENTS_DIR/<name>.md` (або `<name>.md.disabled`, якщо активного немає)
 *      у `<cwd>/.pi/agents/<name>.md`. Цільовий файл іменується за frontmatter
 *      `name:` агента — саме за ним pi реєструє агента. Ідемпотентно: якщо ціль
 *      уже дорівнює джерелу — не переписує; якщо відрізняється — попередньо
 *      зберігає стару копію як `<name>.md.bak` і лише потім перезаписує
 *      (джерело authoritative; конвенція .bak — як в install-agents.sh).
 *   Імена агентів валідуються (без `/`, `\`, `..`-сегментів) — захист від
 *   path traversal через манифест або аргументи команди.
 *   2. Реєструє команду /project-agents: list / add [name] / remove <name>.
 *
 * Глобальний AGENTS_DIR (getAgentDir()/agents) НЕ змінюється — лише читається
 * як джерело. Глобальний реєстр plugins/agents.txt не чіпається.
 *
 * Zero-dependency (окрім імпортів з @earendil-works/pi-coding-agent):
 * install-plugins.sh копіює одиночний .ts-файл без node_modules.
 * Завантажується через jiti — build-крок не потрібен (сумісно з Node 22).
 */

import * as fs from "node:fs";
import * as path from "node:path";
import type { ExtensionAPI, ExtensionCommandContext } from "@earendil-works/pi-coding-agent";
import { CONFIG_DIR_NAME, DynamicBorder, getAgentDir, parseFrontmatter } from "@earendil-works/pi-coding-agent";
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

/** Ідентичність агента: базове ім'я файлу (манифест/AGENTS_DIR) + frontmatter name (реєстрація в pi). */
interface AgentInfo {
	baseName: string;
	agentName: string;
	description: string;
}

type MaterializeOutcome =
	| { status: "materialized"; info: AgentInfo; updated: boolean; backedUp: boolean }
	| { status: "error"; reason: string };

/** Ліміт рядків у notify для списку неактивних агентів (їх може бути ~150). */
const MAX_LISTED_DISABLED = 40;

/** Максимальна довжина опису агента в рядках SelectList (щоб не розпирав колонку). */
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

/** Інтерактивний вибір неактивного агента для `/project-agents add` (baseName або undefined). */
async function pickAgentFromList(ctx: ExtensionCommandContext): Promise<string | undefined> {
	const disabled = listDisabledAgents();
	const items: SelectItem[] = disabled.map((a) => ({
		value: a.baseName,
		label: a.agentName,
		description: a.description.length > MAX_DESC_LEN ? `${a.description.slice(0, MAX_DESC_LEN - 1)}…` : a.description,
	}));
	return await pickFromList(ctx, `📦 Додати project-агента (${items.length} неактивних)`, items);
}

/**
 * Елементи пошукового вибору агентів ПРОЄКТУ (джерело — манифест
 * `<cwd>/.pi/agents.txt`): label — ім'я агента з джерела в AGENTS_DIR (або з
 * frontmatter зматеріалізованого файла, якщо джерело зникло — тоді опис
 * "(джерело не знайдено)"); у label — позначка стану: " ✅" файл
 * зматеріалізовано в `<cwd>/.pi/agents/`, " ⚠️ не зматеріалізовано" — ще ні.
 * value — ім'я з манифесту (саме воно знадобиться команді remove).
 */
function listProjectAgents(ctx: ExtensionCommandContext): SelectItem[] {
	const names = readManifest(ctx.cwd);
	const items: SelectItem[] = [];
	const dir = projectAgentsDir(ctx.cwd);
	for (const name of names) {
		const source = findSource(name);
		let label: string;
		let description: string;
		let materializedPath: string;
		if (source) {
			label = source.info.agentName;
			description = source.info.description;
			materializedPath = path.join(dir, `${source.info.agentName}.md`);
		} else {
			// Джерело в AGENTS_DIR зникло — fallback на frontmatter уже
			// зматеріалізованого файла (якщо він лишився з попередньої сесії).
			materializedPath = path.join(dir, `${name}.md`);
			if (fs.existsSync(materializedPath)) {
				const fm = readAgentFrontmatter(materializedPath);
				label = typeof fm.name === "string" && fm.name.trim() ? fm.name.trim() : name;
				description = typeof fm.description === "string" && fm.description.trim() ? fm.description.trim() : "(без опису)";
			} else {
				label = name;
				description = "(джерело не знайдено)";
			}
		}
		label += fs.existsSync(materializedPath) ? " ✅" : " ⚠️ не зматеріалізовано";
		items.push({
			value: name,
			label,
			description: description.length > MAX_DESC_LEN ? `${description.slice(0, MAX_DESC_LEN - 1)}…` : description,
		});
	}
	items.sort((a, b) => a.label.localeCompare(b.label));
	return items;
}

function errMessage(err: unknown): string {
	return err instanceof Error ? err.message : String(err);
}

/** Глобальний каталог агентів. getAgentDir() НЕ кешуємо на рівні модуля — викликаємо lazy. */
function globalAgentsDir(): string {
	return path.join(getAgentDir(), "agents");
}

/** Каталог project-агентів поточного проєкту: `<cwd>/.pi/agents`. */
function projectAgentsDir(cwd: string): string {
	return path.join(cwd, CONFIG_DIR_NAME, "agents");
}

/** Шлях до манифесту проєкту: `<cwd>/.pi/agents.txt`. */
function manifestPath(cwd: string): string {
	return path.join(cwd, CONFIG_DIR_NAME, "agents.txt");
}

/** Зчитати frontmatter файла; будь-яка помилка (відсутній блок, пошкоджений YAML) — порожній об'єкт. */
function readAgentFrontmatter(filePath: string): AgentFrontmatter {
	try {
		const { frontmatter } = parseFrontmatter<AgentFrontmatter>(fs.readFileSync(filePath, "utf-8"));
		return frontmatter;
	} catch {
		return {};
	}
}

/** Зібрати AgentInfo з базового імені та файла джерела. */
function agentInfo(baseName: string, filePath: string): AgentInfo {
	const fm = readAgentFrontmatter(filePath);
	const agentName = typeof fm.name === "string" && fm.name.trim() ? fm.name.trim() : baseName;
	const description = typeof fm.description === "string" && fm.description.trim() ? fm.description.trim() : "(без опису)";
	return { baseName, agentName, description };
}

/**
 * Знайти джерело агента в глобальному AGENTS_DIR: спершу активний `<name>.md`,
 * інакше деактивований `<name>.md.disabled`. undefined — агента немає в каталозі.
 */
function findSource(baseName: string): { filePath: string; info: AgentInfo } | undefined {
	// Defense in depth: валідатор імені (див. isValidAgentName) — join() не вийде за межі каталогів.
	if (!isValidAgentName(baseName)) return undefined;
	const dir = globalAgentsDir();
	for (const suffix of [".md", ".md.disabled"]) {
		const filePath = path.join(dir, `${baseName}${suffix}`);
		try {
			if (!fs.statSync(filePath).isFile()) continue;
		} catch {
			continue;
		}
		return { filePath, info: agentInfo(baseName, filePath) };
	}
	return undefined;
}

/** Усі неактивні каталожні агенти (AGENTS_DIR/*.md.disabled), відсортовані за іменем. */
function listDisabledAgents(): AgentInfo[] {
	const dir = globalAgentsDir();
	let entries: fs.Dirent[];
	try {
		entries = fs.readdirSync(dir, { withFileTypes: true });
	} catch {
		return [];
	}
	const result: AgentInfo[] = [];
	for (const entry of entries) {
		if (!entry.name.endsWith(".md.disabled")) continue;
		if (!entry.isFile() && !entry.isSymbolicLink()) continue;
		const baseName = entry.name.slice(0, -".md.disabled".length);
		result.push(agentInfo(baseName, path.join(dir, entry.name)));
	}
	result.sort((a, b) => a.baseName.localeCompare(b.baseName));
	return result;
}

/** Прочитати манифест проєкту. Сумісність з парсером install-agents.sh: '#' — коментар, trim, дедуплікація. */
function readManifest(cwd: string): string[] {
	const p = manifestPath(cwd);
	let content: string;
	try {
		content = fs.readFileSync(p, "utf-8");
	} catch {
		return [];
	}
	const names: string[] = [];
	for (const rawLine of content.split(/\r?\n/)) {
		const line = rawLine.split("#")[0].trim();
		if (!line) continue;
		// Асиметрія з normalizeAgentName не допускається: рядок "foo.md" у манифесті
		// має працювати так само, як "foo". Недійсні імена (порожні після нормалізації
		// або path-traversal) — тихо пропускаємо.
		const name = normalizeAgentName(line);
		if (!name || !isValidAgentName(name)) continue;
		if (!names.includes(name)) names.push(name);
	}
	return names;
}

/** Дописати ім'я в манифест проєкту (створивши файл/каталог, якщо потрібно). */
function appendToManifest(cwd: string, name: string): void {
	const p = manifestPath(cwd);
	fs.mkdirSync(path.dirname(p), { recursive: true });
	let content = "";
	try {
		content = fs.readFileSync(p, "utf-8");
	} catch {
		// манифесту ще немає — почнемо з нуля
	}
	if (content.length > 0 && !content.endsWith("\n")) content += "\n";
	fs.writeFileSync(p, `${content}${name}\n`, "utf-8");
}

/** Видалити рядок з манифесту. true — рядок було знайдено і видалено. */
function removeFromManifest(cwd: string, name: string): boolean {
	const p = manifestPath(cwd);
	let content: string;
	try {
		content = fs.readFileSync(p, "utf-8");
	} catch {
		return false;
	}
	const lines = content.split(/\r?\n/);
	// Порівнюємо з НОРМАЛІЗОВАНИМ рядком — так само, як readManifest(): запис "foo.md" у
	// манифесті має зніматися командою `remove foo` так само, як і "foo". Інакше readManifest
	// знаходить ім'я (includes проходить), а filter його не видаляє → хибний "✅ Прибрано"
	// і зомбі-агент, що ре-матеріалізується на наступному session_start.
	const kept = lines.filter((line) => normalizeAgentName(line.split("#")[0].trim()) !== name);
	if (kept.length === lines.length) return false;
	fs.writeFileSync(p, kept.join("\n"), "utf-8");
	return true;
}

/**
 * Матеріалізувати агента в `<cwd>/.pi/agents/<frontmatter-name>.md`.
 * Джерело: AGENTS_DIR/<baseName>.md, інакше AGENTS_DIR/<baseName>.md.disabled.
 * Ідемпотентно: ціль, що вже дорівнює джерелу, не переписується; інакше —
 * попередньо зберігається як `<name>.md.bak`, і лише потім перезаписується
 * (джерело authoritative). Глобальний AGENTS_DIR не пишеться.
 */
function materializeAgent(cwd: string, baseName: string): MaterializeOutcome {
	// Defense in depth: guard проти path traversal до join() (манифест — shared git-артефакт).
	if (!isValidAgentName(baseName)) {
		return { status: "error", reason: `некоректне ім'я агента: '${baseName}' — пропущено` };
	}
	const source = findSource(baseName);
	if (!source) {
		return {
			status: "error",
			reason: `агент '${baseName}' не знайдено в ${globalAgentsDir()} (ні як .md, ні як .md.disabled) — пропущено`,
		};
	}

	let content: string;
	try {
		content = fs.readFileSync(source.filePath, "utf-8");
	} catch (err) {
		return { status: "error", reason: `не вдалося прочитати джерело ${source.filePath}: ${errMessage(err)}` };
	}

	// Defense in depth: ім'я з frontmatter джерела теж перевіряємо перед join().
	if (!isValidAgentName(source.info.agentName)) {
		return {
			status: "error",
			reason: `некоректне ім'я у frontmatter джерела ${source.filePath}: '${source.info.agentName}' — пропущено`,
		};
	}

	const dstDir = projectAgentsDir(cwd);
	const dst = path.join(dstDir, `${source.info.agentName}.md`);
	try {
		let existing: string | undefined;
		try {
			existing = fs.readFileSync(dst, "utf-8");
		} catch {
			// цілі ще немає — будемо писати
		}
		if (existing === content) {
			return { status: "materialized", info: source.info, updated: false, backedUp: false };
		}
		fs.mkdirSync(dstDir, { recursive: true });
		let backedUp = false;
		if (existing !== undefined) {
			// Ціль відрізняється від джерела — там може бути user-кастомізація.
			// Зберігаємо копію перед перезаписом (конвенція install-agents.sh / toggle-agent.sh):
			// `<name>.md.bak` невидимий для discovery pi (сканує лише *.md) — не перешкоджає.
			try {
				fs.writeFileSync(`${dst}.bak`, existing, "utf-8");
				backedUp = true;
			} catch (err) {
				// Не зміглися зробити бекап — не перезаписуємо, щоб не втратити кастомізації без recovery.
				return {
					status: "error",
					reason: `не вдалося зробити резервну копію ${dst}.bak: ${errMessage(err)} — перезапис скасовано, щоб не втратити існуючий вміст`,
				};
			}
		}
		fs.writeFileSync(dst, content, "utf-8");
		return { status: "materialized", info: source.info, updated: existing !== undefined, backedUp };
	} catch (err) {
		return { status: "error", reason: `не вдалося записати ${dst}: ${errMessage(err)}` };
	}
}

/**
 * Видалити зматеріалізовані файли агентів в проєкті. Файл вважається "нашого" агента,
 * якщо його базове ім'я або frontmatter `name` входить у namesToMatch (туди входять
 * ім'я з манифесту ТА frontmatter name джерела — вони можуть відрізнятися).
 * Працює навіть, якщо джерело в AGENTS_DIR вже зникло.
 */
function removeMaterializedFiles(
	cwd: string,
	namesToMatch: Set<string>,
): { removed: string[]; failed: Array<{ file: string; reason: string }> } {
	const dir = projectAgentsDir(cwd);
	let entries: fs.Dirent[];
	try {
		entries = fs.readdirSync(dir, { withFileTypes: true });
	} catch {
		return { removed: [], failed: [] };
	}
	const removed: string[] = [];
	const failed: Array<{ file: string; reason: string }> = [];
	for (const entry of entries) {
		if (!entry.name.endsWith(".md")) continue;
		if (!entry.isFile() && !entry.isSymbolicLink()) continue;
		const fmName = readAgentFrontmatter(path.join(dir, entry.name)).name;
		const fileBase = entry.name.slice(0, -".md".length);
		const matches =
			namesToMatch.has(fileBase) || (typeof fmName === "string" && namesToMatch.has(fmName.trim()));
		if (!matches) continue;
		try {
			fs.unlinkSync(path.join(dir, entry.name));
			removed.push(entry.name);
		} catch (err) {
			// Помилку unlink НЕ проковгуємо — інакше notify бреше "вже видалено", хоча
			// файл існує (zombie-агент). Збираємо для звіту в cmdRemove.
			failed.push({ file: entry.name, reason: errMessage(err) });
		}
	}
	return { removed, failed };
}

/** Нормалізувати введене ім'я: дозволити "<name>.md" / "<name>.md.disabled". */
function normalizeAgentName(raw: string): string {
	return raw.replace(/\.md(\.disabled)?$/i, "").trim();
}

/**
 * Валідатор імені агента (захист від path traversal): ім'я не може бути порожнім,
 * містити `/` або `\`, або мати `..`-сегмент. Застосовується до імен із манифесту
 * (shared git-артефакт), аргументів команд та імен з frontmatter — перед будь-яким
 * path.join().
 */
function isValidAgentName(name: string): boolean {
	if (name.length === 0) return false;
	if (name.includes("/") || name.includes("\\")) return false;
	return !name.split(/[/\\]/).includes("..");
}

export default function (pi: ExtensionAPI) {
	// -----------------------------------------------------------------
	// session_start: матеріалізувати project-агентів з манифесту.
	// Уся поведінка в try/catch — помилка матеріалізації не вбиває сесію.
	// -----------------------------------------------------------------
	pi.on("session_start", async (_event, ctx) => {
		try {
			const names = readManifest(ctx.cwd);
			if (names.length === 0) return; // порожній/відсутній манифест — тихо

			let updated = 0;
			let upToDate = 0;
			const errors: string[] = [];
			const backupWarnings: string[] = [];
			for (const name of names) {
				const outcome = materializeAgent(ctx.cwd, name);
				if (outcome.status === "materialized") {
					if (outcome.updated) {
						updated += 1;
						if (outcome.backedUp) {
							const file = `${projectAgentsDir(ctx.cwd)}/${outcome.info.agentName}.md`;
							backupWarnings.push(`⚠️ ${file} відрізнявся від джерела — стару копію збережено як ${file}.bak`);
						}
					} else {
						upToDate += 1;
					}
				} else {
					errors.push(outcome.reason);
				}
			}

			// Notify лише якщо щось реально переписано; якщо всі актуальні (updated==0,
			// upToDate>0) — тихий прохід без notify, щоб не спамити на кожному resume.
			if (updated > 0) {
				ctx.ui.notify(
					`📦 Оновлено project-агентів: ${updated} (без змін: ${upToDate}) → ${projectAgentsDir(ctx.cwd)}`,
					"info",
				);
			}
			for (const warning of backupWarnings) {
				ctx.ui.notify(warning, "warning");
			}
			for (const reason of errors) {
				ctx.ui.notify(`⚠️ ${reason}`, "warning");
			}
		} catch (err) {
			ctx.ui.notify(`❌ project-agents: помилка матеріалізації: ${errMessage(err)}`, "error");
		}
	});

	// -----------------------------------------------------------------
	// Команда /project-agents: list / add [name] / remove <name>
	// -----------------------------------------------------------------
	pi.registerCommand("project-agents", {
		description: "Project-агенти: list / add [name] / remove <name>",
		handler: async (args, ctx) => {
			const [sub = "", ...rest] = args.trim().split(/\s+/);
			const rawName = rest[0] ?? "";
			const name = normalizeAgentName(rawName);
			switch (sub) {
				case "":
					// /project-agents без підкоманди — інтерактивне меню-вибір.
					await cmdMenu(ctx);
					break;
				case "list":
					cmdList(ctx);
					break;
				case "add":
					await cmdAdd(ctx, name, rawName);
					break;
				case "remove":
					await cmdRemove(ctx, name, rawName);
					break;
				default:
					cmdUsage(ctx, sub);
			}
		},
	});
}

function cmdUsage(ctx: ExtensionCommandContext, unknownSub?: string): void {
	const lines = [
		"ℹ️ /project-agents — project-агенти (манифест `.pi/agents.txt`)",
		"  /project-agents            — інтерактивне меню (без аргументів)",
		"  /project-agents list           — project-агенти + доступні неактивні",
		"  /project-agents add [name]     — додати агента (без імені — пошуковий список: друкуй для фільтра)",
		"  /project-agents remove <name>  — прибрати агента (без імені — пошуковий вибір з агентів проєкту)",
	];
	if (unknownSub) lines.unshift(`⚠️ Невідома підкоманда: ${unknownSub}`);
	ctx.ui.notify(lines.join("\n"), "info");
}

/**
 * Інтерактивне меню при вході в `/project-agents` без підкоманди:
 * пошуковий вибір дії (list / add / remove) замість ручного ввод.
 */
async function cmdMenu(ctx: ExtensionCommandContext): Promise<void> {
	const items: SelectItem[] = [
		{ value: "list", label: "📋 List — агенти проєкту + неактивні", description: "Показати манифест та доступні неактивні агенти" },
		{ value: "add", label: "📦 Add — додати агента", description: "Пошуковий список неактивних агентів" },
		{ value: "remove", label: "🗑 Remove — прибрати агента", description: "Пошуковий вибір з агентів проєкту" },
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
			await cmdAdd(ctx, "", "");
			break;
		case "remove":
			await cmdRemove(ctx, "", "");
			break;
	}
}

function cmdList(ctx: ExtensionCommandContext): void {
	const manifest = readManifest(ctx.cwd);
	const manifestFile = manifestPath(ctx.cwd);

	const lines: string[] = [`📋 Project-агенти (манифест ${manifestFile}):`];
	if (manifest.length === 0) {
		lines.push("  ℹ️ Манифест порожній або відсутній — додати: /project-agents add <name>");
	} else {
		for (const name of manifest) {
			const source = findSource(name);
			if (!source) {
				lines.push(`  ⚠️ ${name} — джерело не знайдено в ${globalAgentsDir()}`);
				continue;
			}
			const target = path.join(projectAgentsDir(ctx.cwd), `${source.info.agentName}.md`);
			const isMaterialized = fs.existsSync(target);
			const mark = isMaterialized ? "✅" : "⚠️";
			const note = isMaterialized ? "" : " — не зматеріалізовано (застосуйте /reload або нову сесію)";
			lines.push(`  ${mark} ${source.info.agentName} — ${source.info.description}${note}`);
		}
	}
	ctx.ui.notify(lines.join("\n"), "info");

	const disabled = listDisabledAgents();
	const head = `ℹ️ Доступні неактивні агенти (${globalAgentsDir()}/*.md.disabled): ${disabled.length}`;
	if (disabled.length === 0) {
		ctx.ui.notify(`${head}\n  (немає)`, "info");
		return;
	}
	const shown = disabled.slice(0, MAX_LISTED_DISABLED);
	const lines2 = shown.map((a) => `  📦 ${a.agentName} — ${a.description}`);
	if (disabled.length > shown.length) {
		lines2.push(`  … і ще ${disabled.length - shown.length} — додавайте явно: /project-agents add <name>`);
	}
	ctx.ui.notify(`${head}\n${lines2.join("\n")}`, "info");
}

async function cmdAdd(ctx: ExtensionCommandContext, name: string, rawName: string): Promise<void> {
	// Валідація після нормалізації: порожнє ім'я — це інтерактивний вибір (нижче),
	// але path-traversal імена ("../evil", "a/b") відхиляємо до будь-яких записів.
	if (name !== "" && !isValidAgentName(name)) {
		ctx.ui.notify(`❌ Некоректне ім'я агента: ${rawName || name}`, "error");
		return;
	}
	if (!name) {
		if (!ctx.hasUI) {
			ctx.ui.notify("❌ У неінтерактивному режимі вкажіть: /project-agents add <name>", "error");
			return;
		}
		const disabled = listDisabledAgents();
		if (disabled.length === 0) {
			ctx.ui.notify(`ℹ️ Немає неактивних агентів (${globalAgentsDir()}/*.md.disabled — порожньо).`, "info");
			return;
		}
		const picked = await pickAgentFromList(ctx);
		if (!picked) {
			ctx.ui.notify("ℹ️ Додавання скасовано.", "info");
			return;
		}
		name = picked;
	}

	const source = findSource(name);
	if (!source) {
		ctx.ui.notify(`❌ Агента '${name}' немає в ${globalAgentsDir()} (ні як .md, ні як .md.disabled).`, "error");
		return;
	}

	const manifest = readManifest(ctx.cwd);
	if (manifest.includes(name)) {
		ctx.ui.notify(`ℹ️ Агент '${name}' уже в манифесті — лише ре-матеріалізую.`, "info");
	} else {
		try {
			appendToManifest(ctx.cwd, name);
		} catch (err) {
			ctx.ui.notify(`❌ Не вдалося дописати в манифест ${manifestPath(ctx.cwd)}: ${errMessage(err)}`, "error");
			return;
		}
		ctx.ui.notify(`✅ Додано '${name}' у манифест ${manifestPath(ctx.cwd)} (закомітьте його — це джерело істини).`, "info");
	}

	const outcome = materializeAgent(ctx.cwd, name);
	if (outcome.status === "materialized") {
		ctx.ui.notify(`📦 Матеріалізовано: ${projectAgentsDir(ctx.cwd)}/${outcome.info.agentName}.md`, "info");
		if (outcome.backedUp) {
			const file = `${projectAgentsDir(ctx.cwd)}/${outcome.info.agentName}.md`;
			ctx.ui.notify(`⚠️ ${file} відрізнявся від джерела — стару копію збережено як ${file}.bak`, "warning");
		}
	} else {
		ctx.ui.notify(`⚠️ ${outcome.reason}`, "warning");
	}
}

async function cmdRemove(ctx: ExtensionCommandContext, name: string, rawName: string): Promise<void> {
	if (name !== "" && !isValidAgentName(name)) {
		ctx.ui.notify(`❌ Некоректне ім'я агента: ${rawName || name}`, "error");
		return;
	}
	if (!name) {
		if (!ctx.hasUI) {
			ctx.ui.notify("❌ Вкажіть агента: /project-agents remove <name>", "error");
			return;
		}
		const items = listProjectAgents(ctx);
		if (items.length === 0) {
			ctx.ui.notify("ℹ️ У проєкті немає агентів — додайте: /project-agents add", "info");
			return;
		}
		const picked = await pickFromList(ctx, `🗑 Видалити project-агента (${items.length} в проєкті)`, items);
		if (!picked) {
			ctx.ui.notify("ℹ️ Видалення скасовано.", "info");
			return;
		}
		name = picked;
	}

	const manifest = readManifest(ctx.cwd);
	if (!manifest.includes(name)) {
		ctx.ui.notify(`ℹ️ Агента '${name}' немає в манифесті ${manifestPath(ctx.cwd)}.`, "info");
		return;
	}

	let manifestUpdated: boolean;
	try {
		manifestUpdated = removeFromManifest(ctx.cwd, name);
	} catch (err) {
		ctx.ui.notify(`❌ Не вдалося оновити манифест ${manifestPath(ctx.cwd)}: ${errMessage(err)}`, "error");
		return;
	}
	if (!manifestUpdated) {
		// Defense in depth: readManifest() вище знайшов це ім'я, тож false — аномалія
		// (наприклад, файл манифесту змінився між читаннями). Не видаляємо файли і не
		// репортимо успіх — інакше зомбі-агент лишається в проєкті без жодного сигналу.
		ctx.ui.notify(`❌ Не вдалося оновити манифест ${manifestPath(ctx.cwd)}: рядок '${name}' не знайдено — видалення скасовано.`, "error");
		return;
	}

	// Зматеріалізований файл може мати frontmatter name, що відрізняється від імені
	// в манифесті — тому в множину входять обидва імені.
	const namesToMatch = new Set<string>([name]);
	const source = findSource(name);
	if (source) namesToMatch.add(source.info.agentName);
	const { removed, failed } = removeMaterializedFiles(ctx.cwd, namesToMatch);
	if (failed.length > 0) {
		for (const f of failed) {
			ctx.ui.notify(
				`❌ Не вдалося видалити ${path.join(projectAgentsDir(ctx.cwd), f.file)}: ${f.reason} — агент може лишитись активним; спробуйте видалити файл вручну.`,
				"error",
			);
		}
		if (removed.length === 0) {
			ctx.ui.notify(`ℹ️ Прибрано '${name}' з манифесту, але жоден файл не видалено (див. помилки вище).`, "info");
			return;
		}
	}
	if (removed.length > 0) {
		ctx.ui.notify(`✅ Прибрано '${name}' з манифесту та видалено: ${removed.join(", ")}`, "info");
	} else {
		// "вже був видалений" — ЛИШЕ коли немає жодної помилки unlink (інакше брехливий
		// репорт для zombie-агента, файл який існує).
		ctx.ui.notify(`✅ Прибрано '${name}' з манифесту (файл в ${projectAgentsDir(ctx.cwd)} не знайдено — вже був видалений).`, "info");
	}
}
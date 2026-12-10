/**
 * websearch.ts — інструмент websearch для Pi (веб-пошук без власного API).
 *
 * Провайдери (у порядку пріоритету):
 *   1. Brave Search API — якщо задано BRAVE_API_KEY (або WEBSEARCH_API_KEY)
 *   2. DuckDuckGo Lite (html.duckduckgo.com) — фолбек без ключа; може
 *      блокувати частих автоматичних запитів (немає SLA)
 *
 * Zero-dependency: вбудований fetch (Node 22; AbortSignal.any потребує 20.3+), без npm-пакетів,
 * бо install-plugins.sh копіює одиночний .ts-файл без node_modules.
 * (Спільний код з webfetch.ts свідомо продубльовано з тієї ж причини.)
 *
 * Закриває розрив сумісності: ~36 кастомних агентів у plugins/agents/
 * заявляють tool "WebSearch", якого в Pi немає вбудовано.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

const TIMEOUT_MS = 30_000;
const MAX_BODY_BYTES = 2 * 1024 * 1024; // 2 МБ — для пошуку більше не треба
const DEFAULT_MAX_RESULTS = 10;
const MAX_RESULTS_CAP = 20;
// Chrome-UA, а не «чесний» ботовий: DuckDuckGo частіше повертає
// повноцісну видачу браузерам і частіше кидає challenge простим клієнтам.
// Brave API User-Agent не налаштовує — там автентифікація через токен.
const USER_AGENT =
	"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36";

interface SearchResult {
	title: string;
	url: string;
	snippet: string;
}

const PARAMETERS = Type.Object({
	query: Type.String({
		description: "Пошуковий запит",
	}),
	max_results: Type.Optional(
		Type.Number({
			description: `Максимальна кількість результатів (1-${MAX_RESULTS_CAP}, за замовчуванням ${DEFAULT_MAX_RESULTS})`,
		}),
	),
});

/** Ключ Brave: BRAVE_API_KEY має пріоритет над WEBSEARCH_API_KEY. */
function braveKey(): string | undefined {
	return process.env.BRAVE_API_KEY?.trim() || process.env.WEBSEARCH_API_KEY?.trim() || undefined;
}

/**
 * Код символу → безпечний рядок.
 * Відкидаємо control-символи (захист від ін'єкції &#7; у markdown-вивід)
 * та коди поза Unicode (захист від сміття на кшталт &#99999999;).
 */
function safeChar(code: number): string {
	if (!Number.isFinite(code) || code > 0x10ffff || code < 0) return "";
	if (code < 0x20 && code !== 0x09 && code !== 0x0a && code !== 0x0d) return "";
	if (code === 0x7f) return "";
	// Сурогати (0xD800–0xDFFF) окремо не є символами — lone surrogate
	// дає malformed string у подальшому JSON-виводі
	if (code >= 0xd800 && code <= 0xdfff) return "";
	return String.fromCharCode(code);
}

/**
 * Декодування HTML-сутностей для заголовків/сніпетів.
 * Порядок важливий: спершу numeric-посилання, потім іменовані — тоді
 * "&amp;#39;" дає literal "&#39;", а не подвійне декодування в "'".
 */
function decodeEntities(s: string): string {
	return s
		.replace(/&#(\d+);/g, (_, d) => safeChar(Number(d)))
		.replace(/&#x([0-9a-fA-F]+);/g, (_, h) => safeChar(parseInt(h, 16)))
		.replace(/&amp;/g, "&")
		.replace(/&lt;/g, "<")
		.replace(/&gt;/g, ">")
		.replace(/&quot;/g, '"')
		.replace(/&apos;/g, "'")
		.replace(/&nbsp;/g, " ");
}

/** Теги → текст (для заголовків і сніпетів із розміткою). */
function stripTags(s: string): string {
	return decodeEntities(s.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim());
}

/**
 * Fetch з таймаутом + скасуванням від pi + перевіркою статусу +
 * стрімовим читанням тіла з жорстким лімітом (захист від chunked-відповідей
 * без content-length, які arrayBuffer() буферизує цілком).
 */
async function fetchLimitedBytes(
	url: string,
	init: RequestInit,
	signal: AbortSignal | undefined,
): Promise<{ res: Response; bytes: Uint8Array }> {
	const timeoutSignal = AbortSignal.timeout(TIMEOUT_MS);
	const combined = signal ? AbortSignal.any([signal, timeoutSignal]) : timeoutSignal;

	let res: Response;
	try {
		res = await fetch(url, { ...init, signal: combined });
	} catch (err) {
		if (signal?.aborted) throw new Error("Операцію скасовано");
		if (combined.aborted) throw new Error(`Таймаут ${TIMEOUT_MS / 1000}с: ${url}`);
		throw new Error(`Помилка мережі: ${err instanceof Error ? err.message : String(err)}`);
	}
	if (!res.ok) {
		// Консумуємо/скасовуємо тіло, щоб не тримати сокет до GC
		await res.body?.cancel().catch(() => {});
		throw new Error(`HTTP ${res.status} ${res.statusText}: ${url}`);
	}

	if (!res.body) {
		return { res, bytes: new Uint8Array() };
	}
	const reader = res.body.getReader();
	const chunks: Uint8Array[] = [];
	let total = 0;
	for (;;) {
		const { done, value } = await reader.read();
		if (done) break;
		total += value.byteLength;
		if (total > MAX_BODY_BYTES) {
			await reader.cancel().catch(() => {});
			throw new Error(`Відповідь завелика: понад ${MAX_BODY_BYTES} байтів`);
		}
		chunks.push(value);
	}
	const bytes = new Uint8Array(total);
	let offset = 0;
	for (const c of chunks) {
		bytes.set(c, offset);
		offset += c.byteLength;
	}
	return { res, bytes };
}

/** Brave Search API: https://api.search.brave.com/res/v1/web/search */
async function searchBrave(
	query: string,
	maxResults: number,
	signal: AbortSignal | undefined,
): Promise<SearchResult[]> {
	const key = braveKey();
	if (!key) throw new Error("BRAVE_API_KEY не задано");

	const url = `https://api.search.brave.com/res/v1/web/search?q=${encodeURIComponent(query)}&count=${Math.min(maxResults, MAX_RESULTS_CAP)}`;
	const { bytes } = await fetchLimitedBytes(
		url,
		{
			headers: {
				Accept: "application/json",
				"X-Subscription-Token": key,
			},
		},
		signal,
	);
	const text = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
	const data = JSON.parse(text) as {
		web?: { results?: Array<{ title?: string; url?: string; description?: string }> };
	};
	const results = data.web?.results ?? [];
	return results.slice(0, maxResults).map((r) => ({
		title: stripTags(r.title ?? ""),
		url: r.url ?? "",
		snippet: stripTags(r.description ?? ""),
	}));
}

/** Розкодувати редірект-посилання DuckDuckGo (uddg=...) у справжній URL. */
function decodeDdgUrl(href: string): string {
	try {
		const normalized = href.startsWith("//") ? `https:${href}` : href;
		const u = new URL(normalized, "https://duckduckgo.com");
		const uddg = u.searchParams.get("uddg");
		if (uddg) {
			const decoded = decodeURIComponent(uddg);
			// Лишаємо лише http(s) — захист від javascript: тощо
			if (/^https?:\/\//i.test(decoded)) return decoded;
		}
	} catch {
		// падаємо нижче на сире посилання
	}
	return /^https?:\/\//i.test(href) ? href : "";
}

/** DuckDuckGo Lite: парсинг HTML видачі без ключа. */
async function searchDuckDuckGo(
	query: string,
	maxResults: number,
	signal: AbortSignal | undefined,
): Promise<SearchResult[]> {
	const url = `https://html.duckduckgo.com/html/?q=${encodeURIComponent(query)}`;
	const { bytes } = await fetchLimitedBytes(
		url,
		{
			headers: {
				"User-Agent": USER_AGENT,
				Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
				"Accept-Language": "uk,en;q=0.8",
			},
		},
		signal,
	);
	const html = new TextDecoder("utf-8", { fatal: false }).decode(bytes);

	// Органічні результати: <a ... class="result__a" ...>заголовок</a>
	// Спонсорські (badge--s / result--ad) пропускаємо.
	// Кавички будь-якого стилю (' або ") — реальний DDG використовує ",
	// але толерантність до ' захищає від дрібних змін у розмітці
	const titleRe = /<a\b[^>]*class=['"][^'"]*result__a[^'"]*['"][^>]*>[\s\S]*?<\/a>/g;
	const snippetRe = /<a\b[^>]*class=['"][^'"]*result__snippet[^'"]*['"][^>]*>[\s\S]*?<\/a>/g;

	const results: SearchResult[] = [];
	let m: RegExpExecArray | null;
	while ((m = titleRe.exec(html)) !== null && results.length < maxResults) {
		const tag = m[0];
		if (/badge--s|result--ad/.test(tag)) continue; // реклама

		const hrefMatch = tag.match(/href=['"]([^'"]*)['"]/);
		const url = hrefMatch ? decodeDdgUrl(decodeEntities(hrefMatch[1])) : "";
		if (!url) continue;

		const title = stripTags(tag.replace(/<[^>]+>/g, " "));

		// Сніпет — перший result__snippet після позиції заголовка
		let snippet = "";
		snippetRe.lastIndex = m.index;
		const s = snippetRe.exec(html);
		if (s && s.index - m.index < 2000) {
			snippet = stripTags(s[0].replace(/<[^>]+>/g, " "));
		}

		results.push({ title, url, snippet });
	}
	return results;
}

export default function websearchExtension(pi: ExtensionAPI) {
	pi.registerTool({
		name: "websearch",
		label: "WebSearch",
		description:
			"Пошук у вебі: повертає список результатів (заголовок, URL, уривок) " +
			"для заданого запиту. Джерело: Brave Search API (якщо задано BRAVE_API_KEY) " +
			"або DuckDuckGo. Для читання конкретної сторінки використовуй webfetch.",
		promptSnippet: "Пошук у вебі за запитом",
		promptGuidelines: [
			"Використовуй websearch коли потрібно знайти інформацію в вебі за запитом (новини, документація, ціни, люди, організації).",
			"Після websearch для деталей відкривай потрібну сторінку через webfetch.",
		],
		parameters: PARAMETERS,

		async execute(_toolCallId, params, signal) {
			// Скасування від pi — коректний кінець, а не «помилка мережі»
			if (signal?.aborted) throw new Error("Операцію скасовано");

			const query = params.query.trim();
			if (!query) throw new Error("Порожній пошуковий запит");

			const maxResults = params.max_results
				? Math.max(1, Math.min(Math.floor(params.max_results), MAX_RESULTS_CAP))
				: DEFAULT_MAX_RESULTS;

			// Brave (якщо є ключ) → фолбек на DuckDuckGo при будь-якій помилці,
			// КРІМ скасування — воно має поширюватися вгору, а не фолбекитись
			let results: SearchResult[];
			let source: string;
			let fallbackNote = "";
			if (braveKey()) {
				try {
					results = await searchBrave(query, maxResults, signal);
					source = "brave";
				} catch (err) {
					if (signal?.aborted) throw new Error("Операцію скасовано");
					fallbackNote = `\n[Brave недоступний: ${err instanceof Error ? err.message : String(err)} — фолбек на DuckDuckGo]`;
					results = await searchDuckDuckGo(query, maxResults, signal);
					source = "duckduckgo";
				}
			} else {
				results = await searchDuckDuckGo(query, maxResults, signal);
				source = "duckduckgo";
			}

			if (results.length === 0) {
				const text = `Нічого не знайдено за запитом «${query}» (джерело: ${source}).${fallbackNote}`;
				return {
					content: [{ type: "text" as const, text }],
					details: { query, source, count: 0, fallbackNote: fallbackNote || undefined },
				};
			}

			const lines = results.map((r, i) => {
				const snip = r.snippet ? `\n   ${r.snippet}` : "";
				return `${i + 1}. [${r.title}](${r.url})${snip}`;
			});
			const text = `🔍 Результати для «${query}» (джерело: ${source}, ${results.length} шт.):${fallbackNote}\n\n${lines.join("\n\n")}`;

			return {
				content: [{ type: "text" as const, text }],
				details: { query, source, count: results.length, fallbackNote: fallbackNote || undefined },
			};
		},
	});
}
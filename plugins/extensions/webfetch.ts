/**
 * webfetch.ts — інструмент webfetch для Pi (аналог Claude Code WebFetch).
 *
 * Навігає LLM завантажувати вміст URL і повертати текст.
 * Zero-dependency: використовує вбудований fetch (Node 22; AbortSignal.any потребує 20.3+), без npm-пакетів,
 * бо install-plugins.sh копіює одиночний .ts-файл без node_modules.
 * (Спільний код з websearch.ts свідомо продубльовано з тієї ж причини.)
 *
 * Закриває розрив сумісності: ~37 кастомних агентів у plugins/agents/
 * заявляють tool "WebFetch", якого в Pi немає вбудовано.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

// Обмеження захисту від величезних/повільних відповідей
const MAX_BODY_BYTES = 5 * 1024 * 1024; // 5 МБ
const DEFAULT_MAX_CHARS = 50_000;
const MAX_LENGTH_CAP = DEFAULT_MAX_CHARS * 2;
const TIMEOUT_MS = 30_000;
const USER_AGENT =
	"Mozilla/5.0 (compatible; PiCodingAgent/1.0; +https://pi.dev)";

interface FetchDetails {
	url: string;
	status: number;
	contentType: string;
	html: boolean;
	truncated: boolean;
	totalChars: number;
	binary: boolean;
}

const PARAMETERS = Type.Object({
	url: Type.String({
		description: "URL для завантаження (http/https)",
	}),
	max_length: Type.Optional(
		Type.Number({
			description: `Максимальна кількість символів у результаті (дефолт ${DEFAULT_MAX_CHARS}, стеля ${MAX_LENGTH_CAP})`,
		}),
	),
});

/** HTML → текст: прибираємо службові теги, лишаємо змістовний текст. */
function htmlToText(html: string): string {
	let t = html
		// Службові блоки — повністю видаляємо (вміст не для людини)
		.replace(/<script[\s\S]*?<\/script>/gi, " ")
		.replace(/<style[\s\S]*?<\/style>/gi, " ")
		.replace(/<noscript[\s\S]*?<\/noscript>/gi, " ")
		.replace(/<svg[\s\S]*?<\/svg>/gi, " ")
		.replace(/<!--[\s\S]*?-->/g, " ")
		// Блочні теги → перенос рядка, щоб структура збереглась
		.replace(/<\/(p|div|li|h[1-6]|tr|section|article|header|footer|blockquote|pre|dd|dt)>/gi, "\n")
		.replace(/<br\s*\/?>/gi, "\n")
		// Усі рештки тегів — прибираємо
		.replace(/<[^>]+>/g, " ")
		// Базові HTML-сутності
		.replace(/&amp;/g, "&")
		.replace(/&lt;/g, "<")
		.replace(/&gt;/g, ">")
		.replace(/&quot;/g, '"')
		.replace(/&#0?39;|&apos;/g, "'")
		.replace(/&nbsp;/g, " ")
		// Згортання пробілів
		.replace(/[ \t\r]+/g, " ")
		.replace(/\n[ \t]*/g, "\n")
		.replace(/\n{3,}/g, "\n\n")
		.trim();
	return t;
}

/** Витягнути <title> для заголовка результату (якщо є). */
function extractTitle(html: string): string | undefined {
	const m = html.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
	if (!m) return undefined;
	return m[1]
		.replace(/<[^>]+>/g, " ")
		.replace(/&amp;/g, "&")
		.replace(/\s+/g, " ")
		.trim()
		.slice(0, 200);
}

/**
 * Прочитати тіло відповіді стрітом із жорстким лімітом.
 * Захист від chunked-відповідей без content-length: лічимо байти
 * по мірі читання й скасовуємо потік на перевищенні, а не буферизуємо все.
 */
async function readBodyLimited(res: Response, maxBytes: number): Promise<Uint8Array> {
	if (!res.body) {
		// Відповідь без тіла (напр. 204) — arrayBuffer безпечний
		const buf = await res.arrayBuffer();
		if (buf.byteLength > maxBytes) {
			throw new Error(`Тіло завелике: ${buf.byteLength} байтів (ліміт ${maxBytes})`);
		}
		return new Uint8Array(buf);
	}
	const reader = res.body.getReader();
	const chunks: Uint8Array[] = [];
	let total = 0;
	for (;;) {
		const { done, value } = await reader.read();
		if (done) break;
		total += value.byteLength;
		if (total > maxBytes) {
			await reader.cancel().catch(() => {});
			throw new Error(`Тіло завелике: понад ${maxBytes} байтів`);
		}
		chunks.push(value);
	}
	const out = new Uint8Array(total);
	let offset = 0;
	for (const c of chunks) {
		out.set(c, offset);
		offset += c.byteLength;
	}
	return out;
}

export default function webfetchExtension(pi: ExtensionAPI) {
	pi.registerTool({
		name: "webfetch",
		label: "WebFetch",
		description:
			"Завантажує вміст URL та повертає його як текст (HTML перетворюється на текст). " +
			"Використовуй для читання сторінок, документації, API-відповідей.",
		promptSnippet: "Завантажити текст вебсторінки за URL",
		promptGuidelines: [
			"Використовуй webfetch коли потрібно отримати вміст URL (сторінка, документація, JSON-ендпоінт).",
		],
		parameters: PARAMETERS,

		async execute(_toolCallId, params, signal) {
			// Скасування від pi — коректний кінець, а не «помилка мережі»
			if (signal?.aborted) throw new Error("Операцію скасовано");

			const url = params.url.trim();

			// Валідація схеми — запобігаємо file://, javascript:// тощо
			let parsed: URL;
			try {
				parsed = new URL(url);
			} catch {
				throw new Error(`Невалідний URL: ${url}`);
			}
			if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
				throw new Error(`Підтримуються лише http/https, отримано: ${parsed.protocol}`);
			}

			const maxChars = params.max_length && params.max_length > 0
				? Math.max(1, Math.min(Math.floor(params.max_length), MAX_LENGTH_CAP))
				: DEFAULT_MAX_CHARS;

			// Об'єднаний сигнал: таймаут + скасування від pi
			const timeoutSignal = AbortSignal.timeout(TIMEOUT_MS);
			const combined = signal
				? AbortSignal.any([signal, timeoutSignal])
				: timeoutSignal;

			let res: Response;
			try {
				// redirect: "follow" — свідомо: інструмент працює всередині
				// локального Docker і має бути доступом до localhost-сервісів
				// (dev-сервери, локальна документація). Якщо колись знадобиться,
				// блокування link-local/metadata-діапазонів додається тут.
				res = await fetch(parsed.toString(), {
					headers: {
						"User-Agent": USER_AGENT,
						Accept: "text/html,application/xhtml+xml,application/json,text/plain;q=0.9,*/*;q=0.8",
						"Accept-Language": "uk,en;q=0.8",
					},
					signal: combined,
					redirect: "follow",
				});
			} catch (err) {
				if (signal?.aborted) throw new Error("Операцію скасовано");
				if (combined.aborted) {
					throw new Error(`Таймаут ${TIMEOUT_MS / 1000}с при завантаженні ${url}`);
				}
				throw new Error(`Помилка мережі: ${err instanceof Error ? err.message : String(err)}`);
			}

			if (!res.ok) {
				// Консумуємо/скасовуємо тіло, щоб не тримати сокет до GC
				await res.body?.cancel().catch(() => {});
				throw new Error(`HTTP ${res.status} ${res.statusText} для ${url}`);
			}

			// Стрімове читання з лімітом — ловить і chunked-обхід content-length
			const bytes = await readBodyLimited(res, MAX_BODY_BYTES);

			const contentType = (res.headers.get("content-type") ?? "").toLowerCase();

			// Бінарні дані (зображення, архіви) — повертаємо опис, не вміст
			if (contentType && !/text\/|json|xml|javascript|html|markdown|csv/.test(contentType)) {
				const summary = `[бінарні дані: ${contentType}, ${bytes.byteLength} байтів]`;
				const details: FetchDetails = {
					url,
					status: res.status,
					contentType,
					html: false,
					truncated: false,
					totalChars: 0,
					binary: true,
				};
				return {
					content: [{ type: "text" as const, text: summary }],
					details,
				};
			}

			// utf-8; для не-UTF8 сторінок можлива часткова деградація — acceptable
			const raw = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
			const isHtml = /html/.test(contentType) || /^\s*<(?:!doctype|html)/i.test(raw);
			const title = isHtml ? extractTitle(raw) : undefined;
			const text = isHtml ? htmlToText(raw) : raw.trim();

			const truncated = text.length > maxChars;
			const body = truncated ? text.slice(0, maxChars) : text;
			const header = title ? `# ${title}\n\n` : "";
			const footer = truncated
				? `\n\n[... обрізано: ${text.length - maxChars} з ${text.length} символів]`
				: "";

			const details: FetchDetails = {
				url,
				status: res.status,
				contentType: contentType || "unknown",
				html: isHtml,
				truncated,
				totalChars: text.length,
				binary: false,
			};
			return {
				content: [{ type: "text" as const, text: `${header}${body}${footer}` }],
				details,
			};
		},
	});
}
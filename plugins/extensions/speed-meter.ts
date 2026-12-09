import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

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

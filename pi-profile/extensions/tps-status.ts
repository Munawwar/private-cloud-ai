import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

/**
 * Displays per-turn throughput (tok/s), TTFT, and prompt cache hit % in Pi's footer status line.
 * 100% local, zero dependencies, zero prompt token overhead.
 */
export default function tpsStatusExtension(pi: ExtensionAPI) {
  let reqStartMs: number | null = null;
  let firstTokenMs: number | null = null;
  let lastStatusUpdateMs = 0;

  pi.on("session_start", async (_event, ctx) => {
    reqStartMs = null;
    firstTokenMs = null;
    if (ctx.hasUI) {
      ctx.ui.setStatus("tps", undefined);
    }
  });

  pi.on("before_provider_request", (_event, ctx) => {
    reqStartMs = Date.now();
    firstTokenMs = null;
    lastStatusUpdateMs = 0;
    if (ctx.hasUI) {
      ctx.ui.setStatus("tps", "prefill…");
    }
  });

  pi.on("message_update", async (event, ctx) => {
    if (!ctx.hasUI) return;
    const now = Date.now();
    if (firstTokenMs === null) {
      firstTokenMs = now;
      if (reqStartMs !== null) {
        const ttft = ((firstTokenMs - reqStartMs) / 1000).toFixed(1);
        ctx.ui.setStatus("tps", `streaming… (TTFT ${ttft}s)`);
        lastStatusUpdateMs = now;
      }
      return;
    }

    if (now - lastStatusUpdateMs >= 750) {
      lastStatusUpdateMs = now;
      const out = (event.message as any)?.usage?.output ?? 0;
      const elapsedSec = Math.max((now - firstTokenMs) / 1000, 0.1);
      if (out > 0) {
        ctx.ui.setStatus("tps", `${(out / elapsedSec).toFixed(1)} tok/s…`);
      }
    }
  });

  pi.on("message_end", async (event, ctx) => {
    if (!ctx.hasUI) return;
    const msg = event.message as any;
    if (!msg || msg.role !== "assistant") return;

    const endMs = Date.now();
    const usage = msg.usage ?? {};
    const outTokens: number = usage.output ?? 0;
    const inTokens: number = usage.input ?? 0;
    const cacheRead: number = usage.cacheRead ?? 0;

    if (outTokens <= 0) {
      reqStartMs = null;
      firstTokenMs = null;
      return;
    }

    const parts: string[] = [];

    if (firstTokenMs !== null) {
      const decodeSec = Math.max((endMs - firstTokenMs) / 1000, 0.05);
      parts.push(`${(outTokens / decodeSec).toFixed(1)} tok/s`);
    } else if (reqStartMs !== null) {
      const wallSec = Math.max((endMs - reqStartMs) / 1000, 0.05);
      parts.push(`${(outTokens / wallSec).toFixed(1)} tok/s`);
    }

    if (reqStartMs !== null && firstTokenMs !== null) {
      const ttftSec = Math.max((firstTokenMs - reqStartMs) / 1000, 0);
      parts.push(`TTFT ${ttftSec.toFixed(1)}s`);
    }

    const totalIn = inTokens + cacheRead;
    if (totalIn > 0 && cacheRead > 0) {
      const pct = Math.round((cacheRead / totalIn) * 100);
      parts.push(`cache ${pct}%`);
    }

    ctx.ui.setStatus("tps", parts.join(" · "));
    reqStartMs = null;
    firstTokenMs = null;
  });
}

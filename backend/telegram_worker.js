export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") {
      return new Response(null, { headers: corsHeaders() });
    }
    const url = new URL(request.url);
    if (request.method !== "POST" || url.pathname !== "/publish") {
      return json({ ok: false, error: "Not found" }, 404);
    }
    const expected = env.TAJ_MAHAL_APP_KEY;
    const supplied = request.headers.get("Authorization") || "";
    if (!expected || supplied !== `Bearer ${expected}`) {
      return json({ ok: false, error: "Unauthorized" }, 401);
    }
    if (!env.TELEGRAM_BOT_TOKEN || !env.TELEGRAM_CHAT_ID) {
      return json({ ok: false, error: "Telegram server settings are incomplete" }, 503);
    }
    let body;
    try {
      body = await request.json();
    } catch (_) {
      return json({ ok: false, error: "Invalid JSON" }, 400);
    }
    const text = typeof body.text === "string" ? body.text.trim() : "";
    const photos = Array.isArray(body.photos) ? body.photos : [];
    if (!text) return json({ ok: false, error: "Post text is required" }, 400);
    if (photos.length > 10) return json({ ok: false, error: "Maximum 10 photos per post" }, 400);
    if (photos.some(p => !p || typeof p.base64 !== "string" || p.base64.length > 14_000_000)) {
      return json({ ok: false, error: "Invalid photo payload or photo too large" }, 400);
    }

    const api = `https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}`;
    async function telegram(method, form) {
      const response = await fetch(`${api}/${method}`, { method: "POST", body: form });
      const result = await response.json();
      if (!response.ok || !result.ok) {
        const description = result && result.description ? result.description : "Telegram request failed";
        throw new Error(description);
      }
      return result.result;
    }

    try {
      if (photos.length === 0) {
        const form = new FormData();
        form.set("chat_id", env.TELEGRAM_CHAT_ID);
        form.set("text", text);
        form.set("disable_web_page_preview", "true");
        await telegram("sendMessage", form);
      } else {
        const media = [];
        const form = new FormData();
        form.set("chat_id", env.TELEGRAM_CHAT_ID);
        for (let i = 0; i < photos.length; i++) {
          const photo = photos[i];
          const binary = Uint8Array.from(atob(photo.base64), c => c.charCodeAt(0));
          const mime = typeof photo.mimeType === "string" && photo.mimeType.startsWith("image/")
            ? photo.mimeType : "image/jpeg";
          const name = typeof photo.name === "string" ? photo.name.replace(/[^a-zA-Z0-9._-]/g, "_") : `photo_${i + 1}.jpg`;
          const field = `photo_${i}`;
          form.set(field, new File([binary], name, { type: mime }));
          if (photos.length === 1) {
            form.set("photo", new File([binary], name, { type: mime }));
            if (text.length <= 1024) form.set("caption", text);
          } else {
            const item = { type: "photo", media: `attach://${field}` };
            if (i === 0 && text.length <= 1024) item.caption = text;
            media.push(item);
          }
        }
        if (photos.length === 1) {
          await telegram("sendPhoto", form);
        } else {
          form.set("media", JSON.stringify(media));
          await telegram("sendMediaGroup", form);
        }
        if (text.length > 1024) {
          const message = new FormData();
          message.set("chat_id", env.TELEGRAM_CHAT_ID);
          message.set("text", text);
          await telegram("sendMessage", message);
        }
      }
      return json({ ok: true, published: true });
    } catch (error) {
      return json({ ok: false, error: String(error && error.message || "Telegram publish failed") }, 502);
    }
  }
};

function corsHeaders() {
  return {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type, Authorization"
  };
}
function json(value, status = 200) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", ...corsHeaders() }
  });
}

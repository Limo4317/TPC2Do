// Supabase Edge Function "deepl" – optional DeepL translation for TPC2Do.
// Setup: supabase secrets set DEEPL_API_KEY=xxxx   (Free keys end with ":fx")
//        supabase functions deploy deepl
// Without the secret the app silently falls back to MyMemory / Lingva.
import { createClient } from "jsr:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, s = 200) =>
  new Response(JSON.stringify(o), { status: s, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const key = Deno.env.get("DEEPL_API_KEY");
    if (!key) return json({ error: "not_configured" }, 503);

    // only signed-in users (the anon key alone is not enough)
    const userClient = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
      global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    });
    const { data, error } = await userClient.auth.getUser();
    if (error || !data?.user) return json({ error: "Not signed in." }, 401);

    const b = await req.json().catch(() => ({}));
    const text = String(b.text ?? ""), source = String(b.source ?? ""), target = String(b.target ?? "");
    if (!text || text.length > 5000) return json({ error: "Invalid text." }, 400);
    if (!/^[A-Z]{2}$/.test(source) || !/^[A-Z]{2}(-[A-Z]{2})?$/.test(target)) return json({ error: "Invalid language." }, 400);

    const host = key.endsWith(":fx") ? "api-free.deepl.com" : "api.deepl.com";
    const r = await fetch(`https://${host}/v2/translate`, {
      method: "POST",
      headers: { Authorization: `DeepL-Auth-Key ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({ text: [text], source_lang: source, target_lang: target }),
    });
    if (r.status === 456 || r.status === 429) return json({ error: "quota" }, 429);
    if (!r.ok) return json({ error: "DeepL error " + r.status }, 502);
    const j = await r.json();
    return json({ text: j?.translations?.[0]?.text ?? "" });
  } catch (e) {
    return json({ error: String(e?.message ?? e) }, 500);
  }
});

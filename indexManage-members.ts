// Supabase Edge Function "manage-members" – managed team accounts (multiple teams per owner) for TPC2Do.
// The owner of a team (any account except managed accounts) creates accounts for employees of that team. The browser of the manager builds the
// employee's key bundle (password + shared team recovery code) and the derived login password; this function
// never sees a real password or a private key. It only needs the service role to create/delete auth users.
// Deploy: supabase functions deploy manage-members      (SUPABASE_* secrets are provided automatically)
import { createClient } from "jsr:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, s = 200) =>
  new Response(JSON.stringify(o), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const MAX_MEMBERS = 100;
const okBundle = (x: any) =>
  x && typeof x === "object" && x.v === 1 && typeof x.pub === "string" && typeof x.pw === "string" && typeof x.rc === "string" &&
  typeof x.salt === "string" && typeof x.rsalt === "string" && JSON.stringify(x).length < 6000;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!, anon = Deno.env.get("SUPABASE_ANON_KEY")!, svc = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const userClient = createClient(url, anon, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
    const { data: u, error: ue } = await userClient.auth.getUser();
    if (ue || !u?.user) return json({ error: "Not signed in." }, 401);
    const me = u.user.id;
    const admin = createClient(url, svc, { auth: { persistSession: false, autoRefreshToken: false } });
    const b = await req.json().catch(() => ({}));

    // managed accounts cannot own teams; joined (existing) accounts keep all their rights
    const { data: asManaged } = await admin.from("team_members").select("member_id").eq("member_id", me).eq("managed", true).limit(1);
    if (asManaged && asManaged.length) return json({ error: "Managed accounts cannot manage a team." }, 403);
    const ownsTeam = async (tid: unknown) => {
      if (typeof tid !== "string" || !/^[0-9a-f-]{36}$/i.test(tid)) return false;
      const { data } = await admin.from("teams").select("id").eq("id", tid).eq("owner_id", me).maybeSingle();
      return !!data;
    };
    const mine = async (id: unknown) => {                      // a managed account that belongs to one of my teams
      if (typeof id !== "string") return false;
      const { data } = await admin.from("team_members").select("team_id,teams!inner(owner_id)").eq("member_id", id).eq("managed", true).eq("teams.owner_id", me).limit(1);
      return !!(data && data.length);                         // joined (existing) accounts are never touched here
    };

    switch (b.action) {
      case "create": {
        const username = String(b.username ?? "").trim(), email = String(b.email ?? "").trim().toLowerCase();
        if (!/^[A-Za-z0-9_.-]{3,20}$/.test(username)) return json({ error: "Invalid account name (3–20 letters, digits, . _ -)." }, 400);
        if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || email.length > 200) return json({ error: "Invalid e-mail address." }, 400);
        if (typeof b.auth_password !== "string" || !b.auth_password.startsWith("v1.") || b.auth_password.length > 100) return json({ error: "Invalid password." }, 400);
        if (!okBundle(b.bundle) || b.bundle.pub !== b.pubkey || !/^[A-Za-z0-9+/=]{20,200}$/.test(String(b.pubkey))) return json({ error: "Invalid key data." }, 400);
        if (!(await ownsTeam(b.team_id))) return json({ error: "Not your team." }, 403);
        const { count } = await admin.from("team_members").select("member_id", { count: "exact", head: true }).eq("team_id", b.team_id);
        if ((count ?? 0) >= MAX_MEMBERS) return json({ error: "Team limit reached." }, 400);

        const { data: dup, error: dupErr } = await admin.from("profiles").select("id,username").ilike("username", username);
        if (dupErr) return json({ error: "Could not check the account name: " + dupErr.message }, 500);
        if ((dup ?? []).some((p) => String(p.username).toLowerCase() === username.toLowerCase())) return json({ error: "This account name is already taken." }, 400);

        const created = await admin.auth.admin.createUser({ email, password: b.auth_password, email_confirm: true, user_metadata: { username } });
        if (created.error || !created.data?.user) return json({ error: created.error?.message ?? "Could not create the account." }, 400);
        const id = created.data.user.id;
        const rollback = async (msg: string) => { await admin.auth.admin.deleteUser(id); return json({ error: msg }, 400); };

        const { data: prof, error: pe } = await admin.from("profiles").select("username").eq("id", id).maybeSingle();
        if (pe) return await rollback("Could not read the new profile: " + pe.message);
        if (!prof) {
          const ins = await admin.from("profiles").insert({ id, username });
          if (ins.error) return await rollback(ins.error.code === "23505" ? "This account name is already taken." : "Could not create the profile: " + ins.error.message);
        } else if (String(prof.username).toLowerCase() !== username.toLowerCase()) {
          const up = await admin.from("profiles").update({ username }).eq("id", id);   // the sign-up trigger may have picked another name
          if (up.error) return await rollback(up.error.code === "23505" ? "This account name is already taken." : "Could not set the account name: " + up.error.message);
        }
        const k = await admin.from("user_keys").insert({ user_id: id, bundle: b.bundle });
        if (k.error) return await rollback(k.error.message);
        const p = await admin.from("profiles").update({ pubkey: b.pubkey }).eq("id", id);
        if (p.error) return await rollback(p.error.message);
        const t = await admin.from("team_members").insert({ team_id: b.team_id, member_id: id, manager_id: me, managed: true });
        if (t.error) return await rollback(t.error.message);
        return json({ ok: true, member_id: id });
      }
      case "bundle": {
        if (!(await mine(b.member_id))) return json({ error: "Not your team member." }, 403);
        const { data } = await admin.from("user_keys").select("bundle").eq("user_id", b.member_id).maybeSingle();
        const { data: au } = await admin.auth.admin.getUserById(b.member_id);
        if (!data || !au?.user) return json({ error: "No key data." }, 404);
        return json({ bundle: data.bundle, email: au.user.email });
      }
      case "reset": {
        if (!(await mine(b.member_id))) return json({ error: "Not your team member." }, 403);
        if (typeof b.auth_password !== "string" || !b.auth_password.startsWith("v1.") || b.auth_password.length > 100) return json({ error: "Invalid password." }, 400);
        if (!okBundle(b.bundle)) return json({ error: "Invalid key data." }, 400);
        const { data: old } = await admin.from("user_keys").select("bundle").eq("user_id", b.member_id).maybeSingle();
        if (!old || old.bundle?.pub !== b.bundle.pub) return json({ error: "Key mismatch." }, 400);   // same key pair, only re-wrapped
        const a = await admin.auth.admin.updateUserById(b.member_id, { password: b.auth_password });
        if (a.error) return json({ error: a.error.message }, 400);
        const k = await admin.from("user_keys").update({ bundle: b.bundle, updated_at: new Date().toISOString() }).eq("user_id", b.member_id);
        if (k.error) return json({ error: k.error.message }, 400);
        return json({ ok: true });
      }
      case "remove": {
        if (!(await mine(b.member_id))) return json({ error: "Not your team member." }, 403);
        const d = await admin.auth.admin.deleteUser(b.member_id);
        if (d.error) return json({ error: d.error.message }, 400);
        return json({ ok: true });
      }
      default:
        return json({ error: "Unknown action." }, 400);
    }
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) }, 500);
  }
});
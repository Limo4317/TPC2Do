-- =====================================================================
-- TPC2Do – database schema for Supabase (complete, all features)
-- Supabase dashboard → SQL Editor → New query → paste everything → Run
--
-- This is the ONLY file needed for a new installation.
-- (Already running an older version? Then run the missing migration files in order instead.)
-- You may delete the SQL editor snippets after running them; tables and functions stay in the database.
-- =====================================================================

-- ---------- Tabellen -------------------------------------------------

create table public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  username   text not null,
  avatar     text,                                     -- Profilbild als kleine Data-URL (JPEG/PNG/WebP)
  created_at timestamptz not null default now(),
  constraint username_format check (username ~ '^[A-Za-z0-9_.-]{3,24}$'),
  constraint avatar_format check (avatar is null or (length(avatar) <= 80000 and avatar ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$'))
);
create unique index profiles_username_lower_idx on public.profiles (lower(username));

create table public.lists (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title       text not null default 'Neue Liste',
  columns     jsonb not null default '[]'::jsonb,      -- eigene Spalten: [{id,name,type}]
  link_role   text not null default 'none' check (link_role in ('none','view','edit')),
  share_token uuid not null default gen_random_uuid(), -- geheimer Token für den Teilen-Link
  link_subs   boolean not null default false,          -- Beitritt per Link gibt auch die verknüpften Unterlisten frei
  public_view boolean not null default false,          -- (Beta) schreibgeschützte Ansicht ohne Login unter #/view/<token>
  created_at  timestamptz not null default now()
);
create unique index lists_share_token_idx on public.lists (share_token);
create index lists_owner_idx on public.lists (owner_id);

create table public.list_members (
  list_id uuid not null references public.lists(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role    text not null check (role in ('view','edit')),
  primary key (list_id, user_id)
);
create index list_members_user_idx on public.list_members (user_id);

create table public.tasks (
  id          uuid primary key default gen_random_uuid(),
  list_id     uuid not null references public.lists(id) on delete cascade,
  done        boolean not null default false,
  title       text not null default '',
  notes       text not null default '',
  sub_list_id uuid references public.lists(id) on delete set null,
  data        jsonb not null default '{}'::jsonb,       -- Werte der eigenen Spalten {spaltenId: wert}
  position    double precision not null default 0,
  created_at  timestamptz not null default now(),
  done_at     timestamptz
);
create index tasks_list_idx on public.tasks (list_id, done, position);

-- ---------- Profil automatisch beim Registrieren anlegen --------------

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username)
  values (new.id, coalesce(new.raw_user_meta_data->>'username', 'user_' || substr(new.id::text, 1, 8)));
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- Hilfsfunktionen für die Rechte ---------------------------

create or replace function public.is_list_owner(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.lists l where l.id = lid and l.owner_id = auth.uid());
$$;

create or replace function public.is_list_member(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid());
$$;

create or replace function public.can_view_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid());
$$;

create or replace function public.can_edit_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m
                 where m.list_id = lid and m.user_id = auth.uid() and m.role = 'edit');
$$;

-- ---------- RPCs (Funktionen, die der Client aufruft) ----------------

-- Ist der Konto-Name noch frei? (auch ohne Login aufrufbar, für die Registrierung)
create or replace function public.username_available(uname text) returns boolean
language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.profiles where lower(username) = lower(trim(uname)));
$$;

-- Alle (auch verschachtelten) verknüpften Unterlisten einer Liste, die dem Aufrufer gehören
create or replace function public.owned_sublists(lid uuid) returns setof uuid
language sql stable security definer set search_path = public as $$
  with recursive s(id) as (
    select t.sub_list_id from public.tasks t where t.list_id = lid and t.sub_list_id is not null
    union
    select t.sub_list_id from public.tasks t join s on t.list_id = s.id where t.sub_list_id is not null
  )
  select l.id from s join public.lists l on l.id = s.id where l.owner_id = auth.uid() and l.id <> lid;
$$;

-- Liste mit einem Konto (per Konto-Name) teilen – nur Besitzer; optional inkl. Unterlisten
create or replace function public.share_with_username(lid uuid, uname text, r text, subs boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare target uuid; sid uuid;
begin
  if not public.is_list_owner(lid) then
    raise exception 'Nur der Besitzer kann diese Liste teilen.';
  end if;
  if r not in ('view','edit') then
    raise exception 'Ungültige Berechtigung.';
  end if;
  select id into target from public.profiles where lower(username) = lower(trim(uname));
  if target is null then
    raise exception 'Konto "%" wurde nicht gefunden.', trim(uname);
  end if;
  if target = auth.uid() then
    raise exception 'Das ist dein eigenes Konto.';
  end if;
  insert into public.list_members (list_id, user_id, role) values (lid, target, r)
  on conflict (list_id, user_id) do update set role = excluded.role;
  if subs then
    for sid in select public.owned_sublists(lid) loop
      insert into public.list_members (list_id, user_id, role) values (sid, target, r)
      on conflict (list_id, user_id) do update
        set role = case when public.list_members.role = 'edit' or excluded.role = 'edit' then 'edit' else 'view' end;
    end loop;
  end if;
end $$;

-- Über Teilen-Link beitreten (Berechtigung = link_role der Liste, nie eine Herabstufung)
create or replace function public.join_list_by_token(tok uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare l public.lists%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Nicht angemeldet.';
  end if;
  select * into l from public.lists where share_token = tok and link_role <> 'none';
  if not found then
    raise exception 'Link ungültig oder Freigabe deaktiviert.';
  end if;
  if l.owner_id <> auth.uid() then
    insert into public.list_members (list_id, user_id, role) values (l.id, auth.uid(), l.link_role)
    on conflict (list_id, user_id) do update
      set role = case when public.list_members.role = 'edit' or excluded.role = 'edit' then 'edit' else 'view' end;
    if l.link_subs then          -- verknüpfte Unterlisten des Besitzers ebenfalls (mit derselben Berechtigung)
      insert into public.list_members (list_id, user_id, role)
        select s.id, auth.uid(), l.link_role
        from (with recursive s(id) as (
                select t.sub_list_id from public.tasks t where t.list_id = l.id and t.sub_list_id is not null
                union
                select t.sub_list_id from public.tasks t join s on t.list_id = s.id where t.sub_list_id is not null)
              select x.id from s join public.lists x on x.id = s.id where x.owner_id = l.owner_id and x.id <> l.id) s
      on conflict (list_id, user_id) do update
        set role = case when public.list_members.role = 'edit' or excluded.role = 'edit' then 'edit' else 'view' end;
    end if;
  end if;
  return l.id;
end $$;

-- Eigene Spalten ändern (Besitzer + Bearbeiter)
create or replace function public.set_list_columns(lid uuid, cols jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_edit_list(lid) then
    raise exception 'Keine Berechtigung zum Bearbeiten.';
  end if;
  if jsonb_typeof(cols) <> 'array' then
    raise exception 'Ungültige Spalten.';
  end if;
  update public.lists set columns = cols where id = lid;
end $$;

-- Teilen-Token auslesen / neu erzeugen – nur Besitzer
create or replace function public.get_share_token(lid uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare t uuid;
begin
  if not public.is_list_owner(lid) then
    raise exception 'Nur der Besitzer kann den Link sehen.';
  end if;
  select share_token into t from public.lists where id = lid;
  return t;
end $$;

create or replace function public.rotate_share_token(lid uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare t uuid := gen_random_uuid();
begin
  if not public.is_list_owner(lid) then
    raise exception 'Nur der Besitzer kann den Link ändern.';
  end if;
  update public.lists set share_token = t where id = lid;
  return t;
end $$;

-- Anmeldung per Konto-Name: liefert die E-Mail zu einem Konto-Namen (nötig, weil Supabase nur mit E-Mail anmeldet).
-- Hinweis: Wer einen Konto-Namen kennt, kann damit die zugehörige E-Mail abfragen.
create or replace function public.login_email(uname text) returns text
language sql stable security definer set search_path = public, auth as $$
  select u.email::text from public.profiles p join auth.users u on u.id = p.id
  where lower(p.username) = lower(trim(uname)) limit 1;
$$;

-- (Beta) Öffentliche, schreibgeschützte Ansicht einer Liste anhand ihres Tokens (ohne Login)
create or replace function public.get_public_list(tok uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('title', l.title, 'columns', l.columns,
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'done', t.done, 'title', t.title, 'notes', t.notes, 'data', t.data)
                       order by t.done, t.position) from public.tasks t where t.list_id = l.id), '[]'::jsonb))
  from public.lists l where l.share_token = tok and l.public_view;
$$;

-- Funktionsrechte: nur angemeldete Nutzer (username_available auch anonym)
revoke all on function public.is_list_owner(uuid), public.is_list_member(uuid), public.can_view_list(uuid), public.can_edit_list(uuid),
  public.username_available(text), public.share_with_username(uuid, text, text, boolean), public.owned_sublists(uuid),
  public.join_list_by_token(uuid), public.set_list_columns(uuid, jsonb),
  public.get_share_token(uuid), public.rotate_share_token(uuid), public.login_email(text), public.get_public_list(uuid)
  from public, anon, authenticated;

grant execute on function public.is_list_owner(uuid), public.is_list_member(uuid), public.can_view_list(uuid), public.can_edit_list(uuid),
  public.share_with_username(uuid, text, text, boolean), public.owned_sublists(uuid), public.join_list_by_token(uuid),
  public.set_list_columns(uuid, jsonb), public.get_share_token(uuid), public.rotate_share_token(uuid)
  to authenticated;
grant execute on function public.username_available(text), public.login_email(text), public.get_public_list(uuid) to anon, authenticated;

-- ---------- Row Level Security ---------------------------------------

alter table public.profiles     enable row level security;
alter table public.lists        enable row level security;
alter table public.list_members enable row level security;
alter table public.tasks        enable row level security;

-- profiles: angemeldete Nutzer sehen Konto-Namen (nötig zum Teilen), ändern nur ihren eigenen
create policy profiles_select on public.profiles for select to authenticated using (true);
create policy profiles_update on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

-- lists
create policy lists_select on public.lists for select to authenticated
  using (owner_id = auth.uid() or public.is_list_member(id));
create policy lists_insert on public.lists for insert to authenticated with check (owner_id = auth.uid());
create policy lists_update on public.lists for update to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy lists_delete on public.lists for delete to authenticated using (owner_id = auth.uid());

-- list_members (Einfügen nur über die RPCs oben)
create policy members_select on public.list_members for select to authenticated
  using (user_id = auth.uid() or public.is_list_owner(list_id));
create policy members_update on public.list_members for update to authenticated
  using (public.is_list_owner(list_id)) with check (public.is_list_owner(list_id));
create policy members_delete on public.list_members for delete to authenticated
  using (public.is_list_owner(list_id) or user_id = auth.uid());

-- tasks
create policy tasks_select on public.tasks for select to authenticated using (public.can_view_list(list_id));
create policy tasks_insert on public.tasks for insert to authenticated with check (public.can_edit_list(list_id));
create policy tasks_update on public.tasks for update to authenticated
  using (public.can_edit_list(list_id)) with check (public.can_edit_list(list_id));
create policy tasks_delete on public.tasks for delete to authenticated using (public.can_edit_list(list_id));

-- ---------- Tabellenrechte (Spalten-Rechte verstecken den share_token) --

revoke all on public.profiles, public.lists, public.list_members, public.tasks from anon, authenticated;

grant select on public.profiles to authenticated;
grant update (username, avatar) on public.profiles to authenticated;

grant select (id, owner_id, title, columns, link_role, link_subs, public_view, created_at) on public.lists to authenticated;
grant insert (id, owner_id, title, columns, link_role) on public.lists to authenticated;
grant update (title, columns, link_role, link_subs, public_view) on public.lists to authenticated;
grant delete on public.lists to authenticated;

grant select on public.list_members to authenticated;
grant update (role) on public.list_members to authenticated;
grant delete on public.list_members to authenticated;

grant select, insert, update, delete on public.tasks to authenticated;


-- Live updates (Realtime) for tasks (not for lists: share_token must not leak via Realtime)
do $$ begin
  alter publication supabase_realtime add table public.tasks;
exception when duplicate_object then null;
end $$;

-- ---------------------------------------------------------------------
-- Verknüpfte Konten: zwei eigene Konten teilen automatisch alle Listen (beide dürfen bearbeiten).
-- Verknüpfen läuft über ein kurzlebiges Token: Konto B meldet sich in der App kurz an und erzeugt es,
-- Konto A löst es ein. So werden Passwörter nie an eigene Funktionen geschickt.
-- ---------------------------------------------------------------------
create table if not exists public.account_links (
  user_id   uuid not null references public.profiles(id) on delete cascade,
  linked_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, linked_id)
);
alter table public.account_links enable row level security;
drop policy if exists account_links_select on public.account_links;
create policy account_links_select on public.account_links for select to authenticated using (user_id = auth.uid());
revoke all on public.account_links from anon, authenticated;
grant select on public.account_links to authenticated;

create table if not exists public.link_tokens (
  token      uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  expires_at timestamptz not null default now() + interval '5 minutes'
);
alter table public.link_tokens enable row level security;     -- keine Policy, kein Grant: nur über Funktionen erreichbar
revoke all on public.link_tokens from anon, authenticated;

create or replace function public.make_link_token() returns uuid
language plpgsql security definer set search_path = public as $$
declare t uuid;
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  delete from public.link_tokens where user_id = auth.uid() or expires_at < now();
  insert into public.link_tokens (user_id) values (auth.uid()) returning token into t;
  return t;
end $$;

-- gegenseitig alle eigenen Listen als "bearbeiten"-Mitglied eintragen
create or replace function public.link_sync_lists(a uuid, b uuid) returns void
language sql security definer set search_path = public as $$
  insert into public.list_members (list_id, user_id, role)
    select l.id, b, 'edit' from public.lists l where l.owner_id = a
  on conflict (list_id, user_id) do update set role = 'edit';
  insert into public.list_members (list_id, user_id, role)
    select l.id, a, 'edit' from public.lists l where l.owner_id = b
  on conflict (list_id, user_id) do update set role = 'edit';
$$;

create or replace function public.link_accounts(tok uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare other uuid;
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  select user_id into other from public.link_tokens where token = tok and expires_at > now();
  if other is null then raise exception 'Der Verknüpfungs-Code ist ungültig oder abgelaufen.'; end if;
  if other = auth.uid() then raise exception 'Das ist dasselbe Konto.'; end if;
  delete from public.link_tokens where token = tok;
  insert into public.account_links (user_id, linked_id) values (auth.uid(), other), (other, auth.uid()) on conflict do nothing;
  perform public.link_sync_lists(auth.uid(), other);
  return other;
end $$;

create or replace function public.my_links() returns table (id uuid, username text, avatar text)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar from public.account_links k join public.profiles p on p.id = k.linked_id where k.user_id = auth.uid();
$$;

-- Verknüpfung lösen: auch die dadurch entstandenen gegenseitigen Mitgliedschaften entfernen
create or replace function public.unlink_account(other uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.account_links where user_id = auth.uid() and linked_id = other) then return; end if;
  delete from public.account_links where (user_id = auth.uid() and linked_id = other) or (user_id = other and linked_id = auth.uid());
  delete from public.list_members m using public.lists l where m.list_id = l.id
    and ((l.owner_id = other and m.user_id = auth.uid()) or (l.owner_id = auth.uid() and m.user_id = other));
end $$;

-- neue Listen eines verknüpften Kontos sofort für alle Verknüpften eintragen
create or replace function public.link_new_list() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.list_members (list_id, user_id, role)
    select new.id, k.linked_id, 'edit' from public.account_links k where k.user_id = new.owner_id
  on conflict (list_id, user_id) do nothing;
  return new;
end $$;
drop trigger if exists link_new_list on public.lists;
create trigger link_new_list after insert on public.lists for each row execute function public.link_new_list();

revoke all on function public.make_link_token(), public.link_sync_lists(uuid, uuid), public.link_accounts(uuid), public.my_links(), public.unlink_account(uuid), public.link_new_list() from public, anon, authenticated;
grant execute on function public.make_link_token(), public.link_accounts(uuid), public.my_links(), public.unlink_account(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- Runde 11: Admin-Rolle, volle Rechte für verknüpfte Konten, verschlüsselte Listen
-- ---------------------------------------------------------------------
alter table public.list_members drop constraint if exists list_members_role_check;
alter table public.list_members add constraint list_members_role_check check (role in ('view','comment','edit','admin'));
alter table public.lists add column if not exists enc jsonb;           -- Ende-zu-Ende-Verschlüsselung: Salt, Prüfwert, verschlüsselter Titel/Spalten (nie der Schlüssel)

-- Besitzer = eigene Liste ODER Liste eines verknüpften Kontos (volle Rechte: teilen, löschen, ...)
create or replace function public.is_list_owner(lid uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  return exists (select 1 from public.lists l where l.id = lid
    and (l.owner_id = auth.uid()
         or exists (select 1 from public.account_links k where k.user_id = auth.uid() and k.linked_id = l.owner_id)));
end $$;

-- Verwalten = Besitzer oder Admin-Mitglied (teilen, umbenennen, Spalten, Link; Löschen bleibt dem Besitzer)
create or replace function public.can_manage_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid() and m.role = 'admin');
$$;

create or replace function public.can_edit_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m
                 where m.list_id = lid and m.user_id = auth.uid() and m.role in ('edit','admin'));
$$;

create or replace function public.role_max(a text, b text) returns text
language sql immutable set search_path = public as $$
  select case when a = 'admin' or b = 'admin' then 'admin' when a = 'edit' or b = 'edit' then 'edit' else 'view' end;
$$;

create or replace function public.owned_sublists(lid uuid) returns setof uuid
language sql stable security definer set search_path = public as $$
  with recursive s(id) as (
    select t.sub_list_id from public.tasks t where t.list_id = lid and t.sub_list_id is not null
    union
    select t.sub_list_id from public.tasks t join s on t.list_id = s.id where t.sub_list_id is not null
  )
  select l.id from s join public.lists l on l.id = s.id where public.can_manage_list(l.id) and l.id <> lid;
$$;

create or replace function public.share_with_username(lid uuid, uname text, r text, subs boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare target uuid; sid uuid;
begin
  if not public.can_manage_list(lid) then
    raise exception 'Nur Besitzer oder Admins können diese Liste teilen.';
  end if;
  if r not in ('view','edit','admin') then
    raise exception 'Ungültige Berechtigung.';
  end if;
  select id into target from public.profiles where lower(username) = lower(trim(uname));
  if target is null then
    raise exception 'Konto "%" wurde nicht gefunden.', trim(uname);
  end if;
  if target = auth.uid() then
    raise exception 'Das ist dein eigenes Konto.';
  end if;
  if exists (select 1 from public.lists where id = lid and owner_id = target) then
    raise exception 'Das ist der Besitzer der Liste.';
  end if;
  insert into public.list_members (list_id, user_id, role) values (lid, target, r)
  on conflict (list_id, user_id) do update set role = excluded.role;
  if subs then
    for sid in select public.owned_sublists(lid) loop
      insert into public.list_members (list_id, user_id, role) values (sid, target, r)
      on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    end loop;
  end if;
end $$;

create or replace function public.join_list_by_token(tok uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare l public.lists%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Nicht angemeldet.';
  end if;
  select * into l from public.lists where share_token = tok and link_role <> 'none';
  if not found then
    raise exception 'Link ungültig oder Freigabe deaktiviert.';
  end if;
  if l.owner_id <> auth.uid() then
    insert into public.list_members (list_id, user_id, role) values (l.id, auth.uid(), l.link_role)
    on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    if l.link_subs then          -- verknüpfte Unterlisten des Besitzers ebenfalls (mit derselben Berechtigung)
      insert into public.list_members (list_id, user_id, role)
        select s.id, auth.uid(), l.link_role
        from (with recursive s(id) as (
                select t.sub_list_id from public.tasks t where t.list_id = l.id and t.sub_list_id is not null
                union
                select t.sub_list_id from public.tasks t join s on t.list_id = s.id where t.sub_list_id is not null)
              select x.id from s join public.lists x on x.id = s.id where x.owner_id = l.owner_id and x.id <> l.id) s
      on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    end if;
  end if;
  return l.id;
end $$;

create or replace function public.get_share_token(lid uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare t uuid;
begin
  if not public.can_manage_list(lid) then
    raise exception 'Nur Besitzer oder Admins können den Link sehen.';
  end if;
  select share_token into t from public.lists where id = lid;
  return t;
end $$;

create or replace function public.rotate_share_token(lid uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare t uuid := gen_random_uuid();
begin
  if not public.can_manage_list(lid) then
    raise exception 'Nur Besitzer oder Admins können den Link ändern.';
  end if;
  update public.lists set share_token = t where id = lid;
  return t;
end $$;

-- Verschlüsselte Listen: der Server speichert nur Chiffretext (Salt/Prüfwert/Titel/Spalten in "enc")
create or replace function public.enable_list_enc(lid uuid, e jsonb, ph_title text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if jsonb_typeof(e) <> 'object' or not (e ? 'v') then raise exception 'Ungültige Verschlüsselungsdaten.'; end if;
  update public.lists set enc = e, title = coalesce(nullif(ph_title, ''), '🔒'), columns = '[]'::jsonb, public_view = false where id = lid;
end $$;

create or replace function public.set_list_enc(lid uuid, e jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_edit_list(lid) then raise exception 'Keine Berechtigung zum Bearbeiten.'; end if;
  if jsonb_typeof(e) <> 'object' or not (e ? 'v') then raise exception 'Ungültige Verschlüsselungsdaten.'; end if;
  if not exists (select 1 from public.lists where id = lid and enc is not null) then raise exception 'Liste ist nicht verschlüsselt.'; end if;
  update public.lists set enc = e where id = lid;
end $$;

create or replace function public.disable_list_enc(lid uuid, new_title text, cols jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if jsonb_typeof(cols) <> 'array' then raise exception 'Ungültige Spalten.'; end if;
  update public.lists set enc = null, title = coalesce(nullif(new_title, ''), 'Liste'), columns = cols where id = lid;
end $$;

-- öffentliche Ansicht: nie für verschlüsselte Listen
create or replace function public.get_public_list(tok uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('title', l.title, 'columns', l.columns,
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'done', t.done, 'title', t.title, 'notes', t.notes, 'data', t.data)
                       order by t.done, t.position) from public.tasks t where t.list_id = l.id), '[]'::jsonb))
  from public.lists l where l.share_token = tok and l.public_view and l.enc is null;
$$;

-- Rechte (Policies) auf can_manage/is_list_owner umstellen
drop policy if exists lists_update on public.lists;
create policy lists_update on public.lists for update to authenticated
  using (public.can_manage_list(id)) with check (public.can_manage_list(id));
drop policy if exists lists_delete on public.lists;
create policy lists_delete on public.lists for delete to authenticated using (public.is_list_owner(id));
drop policy if exists members_select on public.list_members;
create policy members_select on public.list_members for select to authenticated
  using (user_id = auth.uid() or public.can_manage_list(list_id));
drop policy if exists members_update on public.list_members;
create policy members_update on public.list_members for update to authenticated
  using (public.can_manage_list(list_id)) with check (public.can_manage_list(list_id));
drop policy if exists members_delete on public.list_members;
create policy members_delete on public.list_members for delete to authenticated
  using (public.can_manage_list(list_id) or user_id = auth.uid());

revoke all on function public.can_manage_list(uuid), public.role_max(text, text), public.enable_list_enc(uuid, jsonb, text),
  public.set_list_enc(uuid, jsonb), public.disable_list_enc(uuid, text, jsonb) from public, anon, authenticated;
grant execute on function public.can_manage_list(uuid), public.role_max(text, text), public.enable_list_enc(uuid, jsonb, text),
  public.set_list_enc(uuid, jsonb), public.disable_list_enc(uuid, text, jsonb) to authenticated;
revoke all on function public.get_public_list(uuid) from public;
grant execute on function public.get_public_list(uuid) to anon, authenticated;
grant select (id, owner_id, title, columns, link_role, link_subs, public_view, enc, created_at) on public.lists to authenticated;

-- Der frühere Google-Sheets/Apps-Script-Sync ist entfernt. Falls du ihn je installiert hattest: remigration.sql ausführen.

-- ---------- Runde 12: automatische Ende-zu-Ende-Verschlüsselung ----------

alter table public.profiles add column if not exists pubkey text;
alter table public.profiles drop constraint if exists pubkey_format;
alter table public.profiles add constraint pubkey_format check (pubkey is null or (length(pubkey) <= 200 and pubkey ~ '^[A-Za-z0-9+/=]+$'));

-- privater Schlüssel jedes Kontos, verpackt mit Passwort und Wiederherstellungscode (der Server kann ihn nicht lesen)
create table if not exists public.user_keys (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  bundle     jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.user_keys enable row level security;
drop policy if exists user_keys_select on public.user_keys;
drop policy if exists user_keys_insert on public.user_keys;
drop policy if exists user_keys_update on public.user_keys;
create policy user_keys_select on public.user_keys for select to authenticated using (user_id = auth.uid());
create policy user_keys_insert on public.user_keys for insert to authenticated with check (user_id = auth.uid());
create policy user_keys_update on public.user_keys for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke all on public.user_keys from anon, authenticated;
grant select, insert, update on public.user_keys to authenticated;

-- Listenschlüssel, je Mitglied mit dessen öffentlichem Schlüssel verpackt
create table if not exists public.list_keys (
  list_id uuid not null references public.lists(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  wrapped text not null check (length(wrapped) <= 2000),
  primary key (list_id, user_id)
);
alter table public.list_keys enable row level security;
drop policy if exists list_keys_select on public.list_keys;
create policy list_keys_select on public.list_keys for select to authenticated using (user_id = auth.uid());
revoke all on public.list_keys from anon, authenticated;
grant select on public.list_keys to authenticated;

create or replace function public.list_keys_cleanup() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from public.list_keys where list_id = old.list_id and user_id = old.user_id;
  return old;
end $$;
drop trigger if exists list_keys_cleanup on public.list_members;
create trigger list_keys_cleanup after delete on public.list_members for each row execute function public.list_keys_cleanup();

create or replace function public.set_my_pubkey(pk text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.profiles set pubkey = pk where id = auth.uid() and pubkey is null;
end $$;

-- Notausgang: neues Schlüsselpaar (alte verschlüsselte Listen werden für dieses Konto unlesbar)
create or replace function public.reset_my_keys(pk text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.list_keys where user_id = auth.uid();
  delete from public.user_keys where user_id = auth.uid();
  update public.profiles set pubkey = pk where id = auth.uid();
end $$;

create or replace function public.put_list_key(lid uuid, uid uuid, wrapped text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  if not exists (select 1 from public.lists l where l.id = lid and (l.owner_id = uid or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = uid))) then
    raise exception 'Kein Mitglied dieser Liste.'; end if;
  if uid <> auth.uid() and not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  insert into public.list_keys (list_id, user_id, wrapped) values (lid, uid, wrapped)
  on conflict (list_id, user_id) do update set wrapped = excluded.wrapped;
end $$;

create or replace function public.create_enc_list(e jsonb, wrapped text) returns uuid
language plpgsql security definer set search_path = public as $$
declare nid uuid;
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  if jsonb_typeof(e) <> 'object' or (e->>'v') <> '2' then raise exception 'Ungültige Verschlüsselungsdaten.'; end if;
  insert into public.lists (owner_id, title, enc) values (auth.uid(), '🔒', e) returning id into nid;
  insert into public.list_keys (list_id, user_id, wrapped) values (nid, auth.uid(), wrapped);
  return nid;
end $$;

-- bestehende (unverschlüsselte oder alt verschlüsselte) Liste auf das neue Verfahren umstellen
create or replace function public.convert_list_enc(lid uuid, e jsonb, wrapped text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if jsonb_typeof(e) <> 'object' or (e->>'v') <> '2' then raise exception 'Ungültige Verschlüsselungsdaten.'; end if;
  update public.lists set enc = e, title = '🔒', columns = '[]'::jsonb where id = lid;
  insert into public.list_keys (list_id, user_id, wrapped) values (lid, auth.uid(), wrapped)
  on conflict (list_id, user_id) do update set wrapped = excluded.wrapped;
end $$;

-- Mitglieder, für die noch kein Listenschlüssel hinterlegt ist (der Verwaltende verpackt ihn beim nächsten Öffnen)
create or replace function public.keyless_members() returns table (list_id uuid, user_id uuid, pubkey text)
language sql stable security definer set search_path = public as $$
  select l.id, u.uid, p.pubkey
  from public.lists l
  cross join lateral (select l.owner_id as uid union select m.user_id from public.list_members m where m.list_id = l.id) u
  join public.profiles p on p.id = u.uid
  where l.enc is not null and (l.enc->>'v') = '2' and p.pubkey is not null and u.uid <> auth.uid()
    and public.can_manage_list(l.id)
    and not exists (select 1 from public.list_keys k where k.list_id = l.id and k.user_id = u.uid);
$$;

-- öffentliche Ansicht: auch für verschlüsselte Listen (der Schlüssel steckt im Link hinter dem #, der Server sieht ihn nie)
create or replace function public.get_public_list(tok uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('title', l.title, 'columns', l.columns, 'enc', l.enc,
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'done', t.done, 'title', t.title, 'notes', t.notes, 'data', t.data)
                       order by t.done, t.position) from public.tasks t where t.list_id = l.id), '[]'::jsonb))
  from public.lists l where l.share_token = tok and l.public_view;
$$;

revoke all on function public.set_my_pubkey(text), public.reset_my_keys(text), public.put_list_key(uuid, uuid, text), public.create_enc_list(jsonb, text),
  public.convert_list_enc(uuid, jsonb, text), public.keyless_members() from public;
grant execute on function public.set_my_pubkey(text), public.reset_my_keys(text), public.put_list_key(uuid, uuid, text), public.create_enc_list(jsonb, text),
  public.convert_list_enc(uuid, jsonb, text), public.keyless_members() to authenticated;
revoke all on function public.get_public_list(uuid) from public;
grant execute on function public.get_public_list(uuid) to anon, authenticated;

-- Runde 12b (siehe migration_round12b.sql)

create or replace function public.disable_list_enc(lid uuid, new_title text, cols jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if jsonb_typeof(cols) <> 'array' then raise exception 'Ungültige Spalten.'; end if;
  update public.lists set enc = null, title = coalesce(nullif(new_title, ''), 'Liste'), columns = cols where id = lid;
  delete from public.list_keys where list_id = lid;
end $$;

create or replace function public.convert_list_enc(lid uuid, e jsonb, wrapped text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if jsonb_typeof(e) <> 'object' or (e->>'v') <> '2' then raise exception 'Ungültige Verschlüsselungsdaten.'; end if;
  update public.lists set enc = e, title = '🔒', columns = '[]'::jsonb where id = lid;
  delete from public.list_keys where list_id = lid and user_id <> auth.uid();
  insert into public.list_keys (list_id, user_id, wrapped) values (lid, auth.uid(), wrapped)
  on conflict (list_id, user_id) do update set wrapped = excluded.wrapped;
end $$;

revoke all on function public.disable_list_enc(uuid, text, jsonb), public.convert_list_enc(uuid, jsonb, text) from public, anon;
grant execute on function public.disable_list_enc(uuid, text, jsonb), public.convert_list_enc(uuid, jsonb, text) to authenticated;

-- Runde 13b (siehe migration_round13b.sql)

create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  kind       text not null check (kind in ('shared','assigned','done')),
  list_id    uuid references public.lists(id) on delete cascade,
  task_id    uuid,
  actor_id   uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  read_at    timestamptz
);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);

alter table public.notifications enable row level security;
drop policy if exists notif_select on public.notifications;
drop policy if exists notif_update on public.notifications;
drop policy if exists notif_delete on public.notifications;
create policy notif_select on public.notifications for select to authenticated using (user_id = auth.uid());
create policy notif_update on public.notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy notif_delete on public.notifications for delete to authenticated using (user_id = auth.uid());
revoke all on public.notifications from anon, authenticated;
grant select, delete on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;

-- Liste mit mir geteilt -> Benachrichtigung (nicht beim Beitritt per Link, nicht zwischen verknüpften Konten)
create or replace function public.notify_member_added() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or new.user_id = auth.uid() then return new; end if;
  if exists (select 1 from public.account_links a where a.user_id = auth.uid() and a.linked_id = new.user_id) then return new; end if;
  if exists (select 1 from public.notifications n where n.user_id = new.user_id and n.kind = 'shared'
             and n.actor_id is not distinct from auth.uid() and n.created_at > now() - interval '30 seconds') then return new; end if;
  insert into public.notifications (user_id, kind, list_id, actor_id) values (new.user_id, 'shared', new.list_id, auth.uid());
  return new;
end $$;
drop trigger if exists trg_notify_member_added on public.list_members;
create trigger trg_notify_member_added after insert on public.list_members
  for each row execute function public.notify_member_added();

-- Aufgabe zugewiesen (der Client ruft das auf, weil der Server die verschlüsselten Daten nicht lesen kann)
create or replace function public.notify_assign(lid uuid, tid uuid, uid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_edit_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if uid is null or uid = auth.uid() then return; end if;
  if not (exists (select 1 from public.lists l where l.id = lid and l.owner_id = uid)
          or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = uid)) then
    raise exception 'Diese Person hat keinen Zugriff auf die Liste.';
  end if;
  if exists (select 1 from public.notifications n where n.user_id = uid and n.kind = 'assigned' and n.task_id = tid
             and n.actor_id is not distinct from auth.uid() and n.read_at is null) then return; end if;
  insert into public.notifications (user_id, kind, list_id, task_id, actor_id) values (uid, 'assigned', lid, tid, auth.uid());
  delete from public.notifications where user_id = uid and created_at < now() - interval '90 days';
end $$;

-- Zugewiesene Aufgabe erledigt -> Besitzer der Liste benachrichtigen
create or replace function public.notify_done(lid uuid, tid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare o uuid;
begin
  if not public.can_edit_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  select owner_id into o from public.lists where id = lid;
  if o is null or o = auth.uid() then return; end if;
  if exists (select 1 from public.notifications n where n.user_id = o and n.kind = 'done' and n.task_id = tid and n.read_at is null) then return; end if;
  insert into public.notifications (user_id, kind, list_id, task_id, actor_id) values (o, 'done', lid, tid, auth.uid());
end $$;

revoke all on function public.notify_assign(uuid, uuid, uuid), public.notify_done(uuid, uuid), public.notify_member_added() from public, anon;
grant execute on function public.notify_assign(uuid, uuid, uuid), public.notify_done(uuid, uuid) to authenticated;

-- Live (Realtime) nur für die eigene Zeile (RLS gilt auch für Realtime)
do $$ begin
  alter publication supabase_realtime add table public.notifications;
exception when duplicate_object then null; when undefined_object then null;
end $$;

-- Runde 13d (siehe migration_round13d.sql)

-- ---------- Lokales Abhaken ------------------------------------------
-- Besitzer/Verwalter erlauben es pro Liste; Betrachter ("Ansicht") dürfen dann für sich selbst abhaken,
-- ohne die Liste zu verändern. tick_reset merkt sich Zurücksetzungen ('*' = alles, sonst je Aufgaben-ID).
alter table public.lists add column if not exists local_tick boolean not null default false;
alter table public.lists add column if not exists tick_reset jsonb not null default '{}'::jsonb;

create table if not exists public.member_ticks (
  list_id uuid not null references public.lists(id) on delete cascade,
  task_id uuid not null references public.tasks(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  done_at timestamptz not null default now(),
  primary key (task_id, user_id)
);
create index if not exists member_ticks_list_idx on public.member_ticks (list_id);
alter table public.member_ticks enable row level security;
drop policy if exists mt_select on public.member_ticks;
create policy mt_select on public.member_ticks for select to authenticated
  using (user_id = auth.uid() or public.can_manage_list(list_id));
revoke all on public.member_ticks from anon, authenticated;
grant select on public.member_ticks to authenticated;      -- Schreiben nur über die Funktionen unten

create or replace function public.set_member_tick(tid uuid, val boolean) returns void
language plpgsql security definer set search_path = public as $$
declare lid uuid;
begin
  select t.list_id into lid from public.tasks t join public.lists l on l.id = t.list_id where t.id = tid and l.local_tick;
  if lid is null or not public.can_view_list(lid) then raise exception 'Lokales Abhaken ist für diese Liste nicht erlaubt.'; end if;
  if val then
    insert into public.member_ticks (list_id, task_id, user_id) values (lid, tid, auth.uid()) on conflict do nothing;
  else
    delete from public.member_ticks where task_id = tid and user_id = auth.uid();
  end if;
end $$;

-- Zurücksetzen: tid/uid optional (null = alle Aufgaben / alle Personen)
create or replace function public.reset_member_ticks(lid uuid, tid uuid default null, uid uuid default null) returns void
language plpgsql security definer set search_path = public as $$
declare k text := coalesce(tid::text, '*');
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  delete from public.member_ticks where list_id = lid and (tid is null or task_id = tid) and (uid is null or user_id = uid);
  if uid is null then                                      -- für Personen ohne Konto (Browser-Speicher) gilt die Zurücksetzung über tick_reset
    update public.lists set tick_reset = tick_reset || jsonb_build_object(k, extract(epoch from clock_timestamp())::bigint::text || substr(md5(random()::text), 1, 4)) where id = lid;
  end if;
end $$;

revoke all on function public.set_member_tick(uuid, boolean), public.reset_member_ticks(uuid, uuid, uuid) from public, anon;
grant execute on function public.set_member_tick(uuid, boolean), public.reset_member_ticks(uuid, uuid, uuid) to authenticated;

create or replace function public.get_public_list(tok uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('title', l.title, 'columns', l.columns, 'enc', l.enc, 'local_tick', l.local_tick, 'tick_reset', l.tick_reset,
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'done', t.done, 'title', t.title, 'notes', t.notes, 'data', t.data)
                       order by t.done, t.position) from public.tasks t where t.list_id = l.id), '[]'::jsonb))
  from public.lists l where l.share_token = tok and l.public_view;
$$;
revoke all on function public.get_public_list(uuid) from public;
grant execute on function public.get_public_list(uuid) to anon, authenticated;

-- ---------- Anmeldung per GitHub / Twitch / Spotify (OAuth) ---------------------------
-- Profil automatisch anlegen, mit eindeutigem Benutzernamen aus dem OAuth-Profil.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare base text; cand text; n int := 0;
begin
  base := new.raw_user_meta_data->>'username';
  if base is null then
    base := coalesce(new.raw_user_meta_data->>'user_name', new.raw_user_meta_data->>'preferred_username', new.raw_user_meta_data->>'name', new.raw_user_meta_data->>'full_name', 'user');
  end if;
  base := regexp_replace(base, '[^A-Za-z0-9_.-]', '', 'g');
  if length(base) < 3 then base := 'user_' || substr(new.id::text, 1, 6); end if;
  base := substr(base, 1, 20); cand := base;
  while exists (select 1 from public.profiles where lower(username) = lower(cand)) loop
    n := n + 1; cand := base || n::text;
    if n > 50 then cand := 'user_' || substr(replace(new.id::text, '-', ''), 1, 12); exit; end if;
  end loop;
  insert into public.profiles (id, username) values (new.id, cand);
  return new;
end $$;

-- Spalten-Rechte (die Tabelle lists hat nur Spalten-Rechte): neue Spalten freigeben
grant select (local_tick, tick_reset) on public.lists to authenticated;
grant update (local_tick) on public.lists to authenticated;

-- Runde 14 (siehe migration_round14.sql)

-- ---------- Kommentare zu Aufgaben -----------------------------------
-- body ist bei verschlüsselten Listen ein Geheimtext (e1:…), der Server kann ihn nicht lesen.
create table if not exists public.task_comments (
  id         uuid primary key default gen_random_uuid(),
  task_id    uuid not null references public.tasks(id) on delete cascade,
  list_id    uuid not null references public.lists(id) on delete cascade,
  author_id  uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 12000),
  created_at timestamptz not null default now(),
  edited_at  timestamptz
);
create index if not exists task_comments_task_idx on public.task_comments (task_id, created_at);
create index if not exists task_comments_list_idx on public.task_comments (list_id);
alter table public.task_comments enable row level security;
drop policy if exists tc_select on public.task_comments;
drop policy if exists tc_insert on public.task_comments;
drop policy if exists tc_delete on public.task_comments;
create policy tc_select on public.task_comments for select to authenticated using (public.can_view_list(list_id));
create policy tc_insert on public.task_comments for insert to authenticated
  with check (author_id = auth.uid() and public.can_edit_list(list_id)
              and exists (select 1 from public.tasks t where t.id = task_id and t.list_id = task_comments.list_id));
create policy tc_delete on public.task_comments for delete to authenticated
  using (author_id = auth.uid() or public.can_manage_list(list_id));
revoke all on public.task_comments from anon, authenticated;
grant select, delete on public.task_comments to authenticated;
grant insert (task_id, list_id, body) on public.task_comments to authenticated;

do $$ begin
  alter publication supabase_realtime add table public.task_comments;
exception when duplicate_object then null; when undefined_object then null;
end $$;

-- ---------- Erwähnungen (@name) --------------------------------------
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('shared','assigned','done','mention','team_invite','reply','request','login'));

create or replace function public.notify_mention(lid uuid, tid uuid, uid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_edit_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if uid is null or uid = auth.uid() then return; end if;
  if not (exists (select 1 from public.lists l where l.id = lid and l.owner_id = uid)
          or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = uid)) then
    raise exception 'Diese Person hat keinen Zugriff auf die Liste.';
  end if;
  if not exists (select 1 from public.tasks t where t.id = tid and t.list_id = lid) then raise exception 'Aufgabe nicht gefunden.'; end if;
  if exists (select 1 from public.notifications n where n.user_id = uid and n.kind = 'mention' and n.task_id = tid
             and n.actor_id is not distinct from auth.uid() and n.read_at is null) then return; end if;
  insert into public.notifications (user_id, kind, list_id, task_id, actor_id) values (uid, 'mention', lid, tid, auth.uid());
end $$;
revoke all on function public.notify_mention(uuid, uuid, uuid) from public, anon;
grant execute on function public.notify_mention(uuid, uuid, uuid) to authenticated;

-- ---------- Team-Konten (gemanagte Konten) ---------------------------
-- Angelegt/geändert werden sie nur von der Edge Function "manage-members" (Service-Rolle).
create table if not exists public.team_members (
  member_id  uuid primary key references auth.users(id) on delete cascade,
  manager_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists team_members_manager_idx on public.team_members (manager_id);
alter table public.team_members enable row level security;
drop policy if exists tm_select on public.team_members;
create policy tm_select on public.team_members for select to authenticated using (manager_id = auth.uid() or member_id = auth.uid());
revoke all on public.team_members from anon, authenticated;
grant select on public.team_members to authenticated;

-- Runde 18 (siehe migration_round18.sql): Zeilen-Besitz
alter table public.tasks add column if not exists created_by uuid default auth.uid() references auth.users(id) on delete set null;
alter table public.lists add column if not exists own_rows boolean not null default false;

-- Spalten-Rechte (die Tabelle lists hat nur Spalten-Rechte)
grant select (own_rows) on public.lists to authenticated;
grant update (own_rows) on public.lists to authenticated;     -- die Update-Policy erlaubt das nur Verwaltern

create or replace function public.tasks_own_rows_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare own boolean;
begin
  if auth.uid() is null then                       -- Service-Rolle / Kaskaden: nicht einschränken
    if tg_op = 'DELETE' then return old; end if; return new;
  end if;
  select l.own_rows into own from public.lists l where l.id = old.list_id;
  if coalesce(own, false) and old.created_by is not null and old.created_by <> auth.uid()
     and not public.can_manage_list(old.list_id) then
    raise exception 'Diese Zeile gehört einer anderen Person. Nur sie und Admins dürfen sie bearbeiten.';
  end if;
  if tg_op = 'UPDATE' and new.created_by is distinct from old.created_by and not public.can_manage_list(old.list_id) then
    raise exception 'Den Besitzer einer Zeile dürfen nur Admins ändern.';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;

drop trigger if exists tasks_own_rows_guard_trg on public.tasks;
create trigger tasks_own_rows_guard_trg before update or delete on public.tasks
  for each row execute function public.tasks_own_rows_guard();

-- Admins können den Besitzer einer Zeile ändern (null = niemand, alle dürfen bearbeiten)
create or replace function public.set_row_owner(tid uuid, uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare lid uuid;
begin
  select list_id into lid from public.tasks where id = tid;
  if lid is null or not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if uid is not null
     and not exists (select 1 from public.lists l where l.id = lid and l.owner_id = uid)
     and not exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = uid) then
    raise exception 'Diese Person hat keinen Zugriff auf die Liste.';
  end if;
  update public.tasks set created_by = uid where id = tid;
end $$;
revoke all on function public.set_row_owner(uuid, uuid) from public, anon;
grant execute on function public.set_row_owner(uuid, uuid) to authenticated;

-- Runde 18b (siehe migration_round18b.sql): Rechte für die Edge Functions (service_role)
grant usage on schema public to service_role;
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- Runde 19 (siehe migration_round19.sql): Teams ausbauen, feine Rechte

-- ---------- Mitglieder: gemanagt oder eingeladen ----------------------
alter table public.team_members add column if not exists managed boolean not null default true;   -- false = bestehendes Konto, das beigetreten ist

-- ---------- Einladungen -----------------------------------------------
create table if not exists public.team_invites (
  id         uuid primary key default gen_random_uuid(),
  manager_id uuid not null references auth.users(id) on delete cascade,
  invitee_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (manager_id, invitee_id)
);
alter table public.team_invites enable row level security;
drop policy if exists ti_select on public.team_invites;
create policy ti_select on public.team_invites for select to authenticated using (manager_id = auth.uid() or invitee_id = auth.uid());
revoke all on public.team_invites from anon, authenticated;
grant select on public.team_invites to authenticated;

-- ---------- Listen des Teams ------------------------------------------
create table if not exists public.team_lists (
  list_id    uuid primary key references public.lists(id) on delete cascade,
  manager_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists team_lists_manager_idx on public.team_lists (manager_id);
alter table public.team_lists enable row level security;
drop policy if exists tl_select on public.team_lists;
create policy tl_select on public.team_lists for select to authenticated
  using (manager_id = auth.uid()
         or exists (select 1 from public.team_members m where m.member_id = auth.uid() and m.manager_id = team_lists.manager_id));
revoke all on public.team_lists from anon, authenticated;
grant select on public.team_lists to authenticated;

-- ---------- Feine Rechte pro Mitglied und Liste -----------------------
-- perms = null: normales Mitglied (Rolle view/edit/admin wie bisher).
-- perms = {check, add_rows, edit, delete_rows, add_cols, comment, mention}: eingeschränkt (die Rolle ist dann 'view' oder 'edit').
alter table public.list_members add column if not exists perms jsonb;

create or replace function public.has_perm(lid uuid, flag text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare p jsonb;
begin
  if auth.uid() is null or public.can_manage_list(lid) then return true; end if;
  select m.perms into p from public.list_members m where m.list_id = lid and m.user_id = auth.uid();
  if p is null then return true; end if;                 -- nicht eingeschränkt
  return coalesce((p ->> flag)::boolean, false);
end $$;

create or replace function public.tasks_perm_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare lid uuid; p jsonb; o jsonb; n jsonb; can_add boolean; own boolean;
begin
  lid := case when tg_op = 'DELETE' then old.list_id else new.list_id end;
  if auth.uid() is null or public.can_manage_list(lid) then
    if tg_op = 'DELETE' then return old; end if; return new;
  end if;
  select m.perms into p from public.list_members m where m.list_id = lid and m.user_id = auth.uid();
  if p is null then                                      -- nicht eingeschränkt
    if tg_op = 'DELETE' then return old; end if; return new;
  end if;
  can_add := coalesce((p ->> 'add_rows')::boolean, false);
  if tg_op = 'INSERT' then
    if not can_add then raise exception 'Du darfst in dieser Liste keine Zeilen hinzufügen.'; end if;
    return new;
  end if;
  own := can_add and old.created_by is not null and old.created_by = auth.uid();   -- eigene Zeilen darf man ändern/löschen
  if tg_op = 'DELETE' then
    if own or coalesce((p ->> 'delete_rows')::boolean, false) then return old; end if;
    raise exception 'Du darfst diese Zeile nicht löschen.';
  end if;
  if own or coalesce((p ->> 'edit')::boolean, false) then return new; end if;
  o := to_jsonb(old) - 'done' - 'done_at' - 'position';
  n := to_jsonb(new) - 'done' - 'done_at' - 'position';
  if o = n and new.done is distinct from old.done and coalesce((p ->> 'check')::boolean, false) then return new; end if;   -- nur abhaken
  raise exception 'Du darfst diese Aufgabe nicht ändern.';
end $$;
drop trigger if exists tasks_perm_guard_trg on public.tasks;
create trigger tasks_perm_guard_trg before insert or update or delete on public.tasks
  for each row execute function public.tasks_perm_guard();

-- Kommentare / Erwähnungen
drop policy if exists tc_insert on public.task_comments;
create policy tc_insert on public.task_comments for insert to authenticated
  with check (author_id = auth.uid() and public.can_edit_list(list_id) and public.has_perm(list_id, 'comment')
              and exists (select 1 from public.tasks t where t.id = task_id and t.list_id = task_comments.list_id));

create or replace function public.notify_mention(lid uuid, tid uuid, uid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_edit_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if not public.has_perm(lid, 'mention') then raise exception 'Du darfst in dieser Liste niemanden erwähnen.'; end if;
  if uid is null or uid = auth.uid() then return; end if;
  if not (exists (select 1 from public.lists l where l.id = lid and l.owner_id = uid)
          or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = uid)) then
    raise exception 'Diese Person hat keinen Zugriff auf die Liste.';
  end if;
  if not exists (select 1 from public.tasks t where t.id = tid and t.list_id = lid) then raise exception 'Aufgabe nicht gefunden.'; end if;
  if exists (select 1 from public.notifications n where n.user_id = uid and n.kind = 'mention' and n.task_id = tid
             and n.actor_id is not distinct from auth.uid() and n.read_at is null) then return; end if;
  insert into public.notifications (user_id, kind, list_id, task_id, actor_id) values (uid, 'mention', lid, tid, auth.uid());
end $$;

-- Spalten: eingeschränkte Mitglieder dürfen nur neue Spalten hinzufügen
create or replace function public.set_list_columns(lid uuid, cols jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare p jsonb; oldc jsonb; e jsonb;
begin
  if not public.can_edit_list(lid) then
    raise exception 'Keine Berechtigung zum Bearbeiten.';
  end if;
  if jsonb_typeof(cols) <> 'array' then
    raise exception 'Ungültige Spalten.';
  end if;
  if not public.can_manage_list(lid) then
    select m.perms into p from public.list_members m where m.list_id = lid and m.user_id = auth.uid();
    if p is not null then
      if not coalesce((p ->> 'add_cols')::boolean, false) then raise exception 'Du darfst in dieser Liste keine Spalten ändern.'; end if;
      select l.columns into oldc from public.lists l where l.id = lid;
      for e in select * from jsonb_array_elements(coalesce(oldc, '[]'::jsonb)) loop
        if not exists (select 1 from jsonb_array_elements(cols) c where (c - 'w') = (e - 'w')) then
          raise exception 'Du darfst nur neue Spalten hinzufügen, bestehende bleiben unverändert.';
        end if;
      end loop;
    end if;
  end if;
  update public.lists set columns = cols where id = lid;
end $$;

-- ---------- Team verwalten (alles über Funktionen) --------------------
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('shared','assigned','done','mention','team_invite','reply','request','login'));

create or replace function public.team_invite(uname text) returns void
language plpgsql security definer set search_path = public as $$
declare target uuid; me uuid := auth.uid();
begin
  if me is null then raise exception 'Nicht angemeldet.'; end if;
  if exists (select 1 from public.team_members where member_id = me) then raise exception 'Mitglieder eines Teams können kein Team verwalten.'; end if;
  select id into target from public.profiles where lower(username) = lower(trim(uname));
  if target is null then raise exception 'Konto "%" wurde nicht gefunden.', trim(uname); end if;
  if target = me then raise exception 'Das ist dein eigenes Konto.'; end if;
  if exists (select 1 from public.team_members where member_id = target) then raise exception 'Dieses Konto gehört schon zu einem Team.'; end if;
  if exists (select 1 from public.team_members where manager_id = target) then raise exception 'Dieses Konto verwaltet selbst ein Team.'; end if;
  insert into public.team_invites (manager_id, invitee_id) values (me, target) on conflict do nothing;
  if not exists (select 1 from public.notifications n where n.user_id = target and n.kind = 'team_invite' and n.actor_id = me and n.read_at is null) then
    insert into public.notifications (user_id, kind, actor_id) values (target, 'team_invite', me);
  end if;
end $$;

create or replace function public.team_cancel_invite(inv uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.team_invites where id = inv and manager_id = auth.uid();
end $$;

create or replace function public.team_respond(inv uuid, accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare r public.team_invites; me uuid := auth.uid();
begin
  select * into r from public.team_invites where id = inv and invitee_id = me;
  if r.id is null then raise exception 'Einladung nicht gefunden.'; end if;
  if accept then
    if exists (select 1 from public.team_members where member_id = me) then raise exception 'Du gehörst schon zu einem Team.'; end if;
    if exists (select 1 from public.team_members where manager_id = me) then raise exception 'Du verwaltest selbst ein Team.'; end if;
    insert into public.team_members (member_id, manager_id, managed) values (me, r.manager_id, false);
    delete from public.team_invites where invitee_id = me;          -- weitere Einladungen erledigen sich damit
  else
    delete from public.team_invites where id = inv;
  end if;
  delete from public.notifications where user_id = me and kind = 'team_invite' and actor_id = r.manager_id;
end $$;

-- Zugriff auf alle Team-Listen eines Mitglieds entziehen
create or replace function public.team_revoke_lists(mgr uuid, mid uuid) returns void
language sql security definer set search_path = public as $$
  delete from public.list_members m using public.team_lists t
   where t.manager_id = mgr and m.list_id = t.list_id and m.user_id = mid;
$$;
revoke all on function public.team_revoke_lists(uuid, uuid) from public, anon, authenticated;

create or replace function public.team_leave() returns void
language plpgsql security definer set search_path = public as $$
declare r public.team_members;
begin
  select * into r from public.team_members where member_id = auth.uid();
  if r.member_id is null then return; end if;
  if r.managed then raise exception 'Gemanagte Konten können das Team nicht selbst verlassen.'; end if;
  perform public.team_revoke_lists(r.manager_id, r.member_id);
  delete from public.team_members where member_id = r.member_id;
end $$;

create or replace function public.team_remove_joined(mid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r public.team_members;
begin
  select * into r from public.team_members where member_id = mid and manager_id = auth.uid();
  if r.member_id is null then raise exception 'Kein Mitglied deines Teams.'; end if;
  if r.managed then raise exception 'Gemanagte Konten werden über "Entfernen" gelöscht.'; end if;
  perform public.team_revoke_lists(r.manager_id, r.member_id);
  delete from public.team_members where member_id = mid;
end $$;

create or replace function public.team_list_set(lid uuid, on_ boolean) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if not public.is_list_owner(lid) or not exists (select 1 from public.lists where id = lid and owner_id = me) then
    raise exception 'Nur der Besitzer kann eine Liste zum Team hinzufügen.';
  end if;
  if exists (select 1 from public.team_members where member_id = me) then raise exception 'Mitglieder eines Teams können kein Team verwalten.'; end if;
  if on_ then
    if exists (select 1 from public.lists where id = lid and enc is not null) then
      raise exception 'Verschlüsselte Listen bitte über den normalen Teilen-Dialog teilen.';
    end if;
    insert into public.team_lists (list_id, manager_id) values (lid, me) on conflict do nothing;
  else
    delete from public.list_members m using public.team_members tm
     where m.list_id = lid and m.user_id = tm.member_id and tm.manager_id = me;      -- Team-Zugriff entziehen
    delete from public.team_lists where list_id = lid and manager_id = me;
  end if;
end $$;

create or replace function public.team_set_perms(lid uuid, mid uuid, p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); clean jsonb := '{}'::jsonb; k text; anyw boolean := false; rl text;
begin
  if not exists (select 1 from public.team_lists t where t.list_id = lid and t.manager_id = me)
     or not exists (select 1 from public.lists l where l.id = lid and l.owner_id = me) then
    raise exception 'Das ist keine Team-Liste von dir.';
  end if;
  if not exists (select 1 from public.team_members tm where tm.member_id = mid and tm.manager_id = me) then
    raise exception 'Kein Mitglied deines Teams.';
  end if;
  if p is null then
    delete from public.list_members where list_id = lid and user_id = mid;     -- kein Zugriff
    return;
  end if;
  foreach k in array array['check','add_rows','edit','delete_rows','add_cols','comment','mention'] loop
    clean := clean || jsonb_build_object(k, coalesce((p ->> k)::boolean, false));
    if coalesce((p ->> k)::boolean, false) then anyw := true; end if;
  end loop;
  rl := case when anyw then 'edit' else 'view' end;
  insert into public.list_members (list_id, user_id, role, perms) values (lid, mid, rl, clean)
  on conflict (list_id, user_id) do update set role = excluded.role, perms = excluded.perms;
end $$;

revoke all on function public.has_perm(uuid, text), public.team_invite(text), public.team_cancel_invite(uuid), public.team_respond(uuid, boolean),
  public.team_leave(), public.team_remove_joined(uuid), public.team_list_set(uuid, boolean), public.team_set_perms(uuid, uuid, jsonb) from public, anon;
grant execute on function public.has_perm(uuid, text), public.team_invite(text), public.team_cancel_invite(uuid), public.team_respond(uuid, boolean),
  public.team_leave(), public.team_remove_joined(uuid), public.team_list_set(uuid, boolean), public.team_set_perms(uuid, uuid, jsonb) to authenticated;

-- Runde 20 (siehe migration_round20.sql): mehrere Teams, automatisches Teilen
-- ---------- Teams -------------------------------------------------------
create table if not exists public.teams (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references auth.users(id) on delete cascade,
  name       text not null check (char_length(name) between 1 and 60),
  created_at timestamptz not null default now()
);
create index if not exists teams_owner_idx on public.teams (owner_id);
alter table public.teams enable row level security;

alter table public.team_members add column if not exists team_id uuid references public.teams(id) on delete cascade;
alter table public.team_invites add column if not exists team_id uuid references public.teams(id) on delete cascade;
alter table public.team_lists   add column if not exists team_id uuid references public.teams(id) on delete cascade;
alter table public.team_lists   add column if not exists auto_add boolean not null default false;
alter table public.team_lists   add column if not exists default_perms jsonb;

-- Bestehende Daten: ein Team pro bisherigem Verwalter
insert into public.teams (owner_id, name)
select x.mid, 'Team'
  from (select manager_id as mid from public.team_members
        union select manager_id from public.team_invites
        union select manager_id from public.team_lists) x
 where not exists (select 1 from public.teams t where t.owner_id = x.mid);
update public.team_members m set team_id = (select t.id from public.teams t where t.owner_id = m.manager_id order by t.created_at limit 1) where m.team_id is null;
update public.team_invites m set team_id = (select t.id from public.teams t where t.owner_id = m.manager_id order by t.created_at limit 1) where m.team_id is null;
update public.team_lists   m set team_id = (select t.id from public.teams t where t.owner_id = m.manager_id order by t.created_at limit 1) where m.team_id is null;
alter table public.team_members alter column team_id set not null;
alter table public.team_invites alter column team_id set not null;
alter table public.team_lists   alter column team_id set not null;

alter table public.team_members drop constraint if exists team_members_pkey;
alter table public.team_members add primary key (team_id, member_id);
create index if not exists team_members_member_idx on public.team_members (member_id);
create index if not exists team_members_team_idx on public.team_members (team_id);
alter table public.team_invites drop constraint if exists team_invites_manager_id_invitee_id_key;
alter table public.team_invites drop constraint if exists team_invites_team_invitee_key;
alter table public.team_invites add constraint team_invites_team_invitee_key unique (team_id, invitee_id);
create index if not exists team_lists_team_idx on public.team_lists (team_id);

-- manager_id bleibt als Kopie des Team-Besitzers erhalten und wird immer aus dem Team gesetzt
create or replace function public.team_fill_owner() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  select t.owner_id into new.manager_id from public.teams t where t.id = new.team_id;
  return new;
end $$;
drop trigger if exists team_members_fill_owner on public.team_members;
create trigger team_members_fill_owner before insert on public.team_members for each row execute function public.team_fill_owner();
drop trigger if exists team_invites_fill_owner on public.team_invites;
create trigger team_invites_fill_owner before insert on public.team_invites for each row execute function public.team_fill_owner();
drop trigger if exists team_lists_fill_owner on public.team_lists;
create trigger team_lists_fill_owner before insert on public.team_lists for each row execute function public.team_fill_owner();

-- ---------- Lesezugriff -------------------------------------------------
drop policy if exists teams_select on public.teams;
create policy teams_select on public.teams for select to authenticated
  using (owner_id = auth.uid()
         or exists (select 1 from public.team_members m where m.team_id = teams.id and m.member_id = auth.uid())
         or exists (select 1 from public.team_invites i where i.team_id = teams.id and i.invitee_id = auth.uid()));
revoke all on public.teams from anon, authenticated;
grant select on public.teams to authenticated;

drop policy if exists tl_select on public.team_lists;
create policy tl_select on public.team_lists for select to authenticated
  using (manager_id = auth.uid()
         or exists (select 1 from public.team_members m where m.member_id = auth.uid() and m.team_id = team_lists.team_id));
grant select on public.team_lists to authenticated;

-- ---------- Hilfsfunktionen ---------------------------------------------
create or replace function public.is_managed_acct(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.team_members where member_id = u and managed);
$$;

create or replace function public.team_clean_perms(p jsonb) returns jsonb
language plpgsql immutable as $$
declare clean jsonb := '{}'::jsonb; k text;
begin
  foreach k in array array['check','add_rows','edit','delete_rows','add_cols','comment','mention'] loop
    clean := clean || jsonb_build_object(k, coalesce((p ->> k)::boolean, false));
  end loop;
  return clean;
end $$;

create or replace function public.team_role_of(clean jsonb) returns text
language sql immutable as $$
  select case when exists (select 1 from jsonb_each_text(clean) e where e.value = 'true') then 'edit' else 'view' end;
$$;

-- Zugriff auf alle Listen eines Teams entziehen (nur für dieses Mitglied)
drop function if exists public.team_revoke_lists(uuid, uuid);
create or replace function public.team_revoke_lists(tid uuid, mid uuid) returns void
language sql security definer set search_path = public as $$
  delete from public.list_members m using public.team_lists t
   where t.team_id = tid and m.list_id = t.list_id and m.user_id = mid;
$$;
revoke all on function public.team_revoke_lists(uuid, uuid) from public, anon, authenticated;

-- Neue Mitglieder bekommen automatisch Zugriff auf Team-Listen mit "auto_add"
create or replace function public.team_member_autoadd() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record; c jsonb;
begin
  for r in select list_id, default_perms from public.team_lists where team_id = new.team_id and auto_add loop
    c := public.team_clean_perms(r.default_perms);
    insert into public.list_members (list_id, user_id, role, perms) values (r.list_id, new.member_id, public.team_role_of(c), c)
    on conflict (list_id, user_id) do nothing;
  end loop;
  return new;
end $$;
drop trigger if exists team_members_autoadd on public.team_members;
create trigger team_members_autoadd after insert on public.team_members for each row execute function public.team_member_autoadd();

-- ---------- Teams verwalten ---------------------------------------------
drop function if exists public.team_invite(text);
drop function if exists public.team_leave();
drop function if exists public.team_remove_joined(uuid);
drop function if exists public.team_list_set(uuid, boolean);

create or replace function public.team_create(nm text) returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); id uuid; n text := btrim(coalesce(nm, ''));
begin
  if me is null then raise exception 'Nicht angemeldet.'; end if;
  if public.is_managed_acct(me) then raise exception 'Gemanagte Konten können kein Team besitzen.'; end if;
  if char_length(n) < 1 or char_length(n) > 60 then raise exception 'Der Teamname braucht 1–60 Zeichen.'; end if;
  if (select count(*) from public.teams where owner_id = me) >= 20 then raise exception 'Du kannst höchstens 20 Teams besitzen.'; end if;
  insert into public.teams (owner_id, name) values (me, n) returning teams.id into id;
  return id;
end $$;

create or replace function public.team_rename(tid uuid, nm text) returns void
language plpgsql security definer set search_path = public as $$
declare n text := btrim(coalesce(nm, ''));
begin
  if char_length(n) < 1 or char_length(n) > 60 then raise exception 'Der Teamname braucht 1–60 Zeichen.'; end if;
  update public.teams set name = n where id = tid and owner_id = auth.uid();
  if not found then raise exception 'Das ist nicht dein Team.'; end if;
end $$;

create or replace function public.team_delete(tid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.teams where id = tid and owner_id = auth.uid()) then raise exception 'Das ist nicht dein Team.'; end if;
  if exists (select 1 from public.team_members where team_id = tid and managed) then
    raise exception 'Bitte zuerst die gemanagten Konten dieses Teams entfernen.';
  end if;
  delete from public.list_members m using public.team_lists l, public.team_members tm
   where l.team_id = tid and m.list_id = l.list_id and tm.team_id = tid and m.user_id = tm.member_id;
  delete from public.teams where id = tid;
end $$;

create or replace function public.team_invite(tid uuid, uname text) returns void
language plpgsql security definer set search_path = public as $$
declare target uuid; me uuid := auth.uid();
begin
  if me is null then raise exception 'Nicht angemeldet.'; end if;
  if not exists (select 1 from public.teams where id = tid and owner_id = me) then raise exception 'Das ist nicht dein Team.'; end if;
  select id into target from public.profiles where lower(username) = lower(btrim(uname));
  if target is null then raise exception 'Konto "%" wurde nicht gefunden.', btrim(uname); end if;
  if target = me then raise exception 'Das ist dein eigenes Konto.'; end if;
  if public.is_managed_acct(target) then raise exception 'Dieses Konto ist ein gemanagtes Konto und kann nicht eingeladen werden.'; end if;
  if exists (select 1 from public.team_members where team_id = tid and member_id = target) then raise exception 'Dieses Konto ist schon in diesem Team.'; end if;
  insert into public.team_invites (team_id, manager_id, invitee_id) values (tid, me, target) on conflict do nothing;
  if not exists (select 1 from public.notifications n where n.user_id = target and n.kind = 'team_invite' and n.actor_id = me and n.read_at is null) then
    insert into public.notifications (user_id, kind, actor_id) values (target, 'team_invite', me);
  end if;
end $$;

create or replace function public.team_respond(inv uuid, accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare r public.team_invites; me uuid := auth.uid();
begin
  select * into r from public.team_invites where id = inv and invitee_id = me;
  if r.id is null then raise exception 'Einladung nicht gefunden.'; end if;
  if accept then
    insert into public.team_members (team_id, member_id, managed) values (r.team_id, me, false) on conflict do nothing;
  end if;
  delete from public.team_invites where id = inv;
  if not exists (select 1 from public.team_invites i where i.invitee_id = me and i.manager_id = r.manager_id) then
    delete from public.notifications where user_id = me and kind = 'team_invite' and actor_id = r.manager_id;
  end if;
end $$;

create or replace function public.team_leave(tid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r public.team_members;
begin
  select * into r from public.team_members where team_id = tid and member_id = auth.uid();
  if r.member_id is null then return; end if;
  if r.managed then raise exception 'Gemanagte Konten können das Team nicht selbst verlassen.'; end if;
  perform public.team_revoke_lists(tid, r.member_id);
  delete from public.team_members where team_id = tid and member_id = r.member_id;
end $$;

create or replace function public.team_remove_joined(tid uuid, mid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r public.team_members;
begin
  if not exists (select 1 from public.teams where id = tid and owner_id = auth.uid()) then raise exception 'Das ist nicht dein Team.'; end if;
  select * into r from public.team_members where team_id = tid and member_id = mid;
  if r.member_id is null then raise exception 'Kein Mitglied dieses Teams.'; end if;
  if r.managed then raise exception 'Gemanagte Konten werden über "Entfernen" gelöscht.'; end if;
  perform public.team_revoke_lists(tid, mid);
  delete from public.team_members where team_id = tid and member_id = mid;
end $$;

-- Liste zum Team hinzufügen (teilt sie sofort mit den gewählten Mitgliedern) oder aus dem Team nehmen
create or replace function public.team_list_set(lid uuid, tid uuid, on_ boolean, mids uuid[] default null, p jsonb default null, auto boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); clean jsonb; m uuid; cur public.team_lists;
begin
  if me is null then raise exception 'Nicht angemeldet.'; end if;
  if not exists (select 1 from public.teams where id = tid and owner_id = me) then raise exception 'Das ist nicht dein Team.'; end if;
  if not exists (select 1 from public.lists where id = lid and owner_id = me) then raise exception 'Nur der Besitzer kann eine Liste zum Team hinzufügen.'; end if;
  select * into cur from public.team_lists where list_id = lid;
  if on_ then
    if cur.list_id is not null and cur.team_id <> tid then raise exception 'Diese Liste gehört schon zu einem anderen Team.'; end if;
    clean := public.team_clean_perms(p);
    insert into public.team_lists (list_id, team_id, manager_id, auto_add, default_perms) values (lid, tid, me, coalesce(auto, false), clean)
    on conflict (list_id) do update set auto_add = excluded.auto_add, default_perms = excluded.default_perms;
    for m in select member_id from public.team_members where team_id = tid and (mids is null or member_id = any(mids)) loop
      insert into public.list_members (list_id, user_id, role, perms) values (lid, m, public.team_role_of(clean), clean)
      on conflict (list_id, user_id) do nothing;                      -- bestehende Freigaben bleiben unverändert
    end loop;
  else
    delete from public.list_members x using public.team_members tm
     where x.list_id = lid and x.user_id = tm.member_id and tm.team_id = tid;
    delete from public.team_lists where list_id = lid and team_id = tid;
  end if;
end $$;

-- Einstellungen einer Team-Liste (Auto-Hinzufügen und Standard-Rechte)
create or replace function public.team_list_auto(lid uuid, auto boolean, p jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.team_lists set auto_add = coalesce(auto, false), default_perms = public.team_clean_perms(p)
   where list_id = lid and team_id in (select id from public.teams where owner_id = auth.uid());
  if not found then raise exception 'Das ist keine Team-Liste von dir.'; end if;
end $$;

create or replace function public.team_set_perms(lid uuid, mid uuid, p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); clean jsonb; tid uuid;
begin
  select t.team_id into tid from public.team_lists t
   where t.list_id = lid and t.team_id in (select id from public.teams where owner_id = me);
  if tid is null or not exists (select 1 from public.lists l where l.id = lid and l.owner_id = me) then
    raise exception 'Das ist keine Team-Liste von dir.';
  end if;
  if not exists (select 1 from public.team_members tm where tm.member_id = mid and tm.team_id = tid) then
    raise exception 'Kein Mitglied dieses Teams.';
  end if;
  if p is null then
    delete from public.list_members where list_id = lid and user_id = mid;     -- kein Zugriff
    return;
  end if;
  clean := public.team_clean_perms(p);
  insert into public.list_members (list_id, user_id, role, perms) values (lid, mid, public.team_role_of(clean), clean)
  on conflict (list_id, user_id) do update set role = excluded.role, perms = excluded.perms;
end $$;

revoke all on function public.is_managed_acct(uuid), public.team_clean_perms(jsonb), public.team_role_of(jsonb) from public, anon;
grant execute on function public.team_clean_perms(jsonb), public.team_role_of(jsonb) to authenticated;
revoke all on function public.team_create(text), public.team_rename(uuid, text), public.team_delete(uuid), public.team_invite(uuid, text),
  public.team_respond(uuid, boolean), public.team_leave(uuid), public.team_remove_joined(uuid, uuid),
  public.team_list_set(uuid, uuid, boolean, uuid[], jsonb, boolean), public.team_list_auto(uuid, boolean, jsonb),
  public.team_set_perms(uuid, uuid, jsonb) from public, anon;
grant execute on function public.team_create(text), public.team_rename(uuid, text), public.team_delete(uuid), public.team_invite(uuid, text),
  public.team_respond(uuid, boolean), public.team_leave(uuid), public.team_remove_joined(uuid, uuid),
  public.team_list_set(uuid, uuid, boolean, uuid[], jsonb, boolean), public.team_list_auto(uuid, boolean, jsonb),
  public.team_set_perms(uuid, uuid, jsonb) to authenticated;
grant execute on function public.is_managed_acct(uuid) to authenticated;


-- =====================================================================
-- Runde 22: Stummschalten + Melden von Konten
-- =====================================================================

create table if not exists public.user_blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index if not exists user_blocks_blocked_idx on public.user_blocks (blocked_id);
alter table public.user_blocks enable row level security;   -- nur über die Funktionen unten zugänglich

create table if not exists public.user_reports (
  id          uuid primary key default gen_random_uuid(),
  reporter_id uuid references auth.users(id) on delete set null,
  reported_id uuid references auth.users(id) on delete cascade,
  list_id     uuid references public.lists(id) on delete set null,
  reason      text not null check (reason in ('spam','harassment','illegal','other')),
  details     text check (details is null or length(details) <= 1000),
  created_at  timestamptz not null default now(),
  handled_at  timestamptz
);
create index if not exists user_reports_open_idx on public.user_reports (created_at desc) where handled_at is null;
alter table public.user_reports enable row level security;  -- nur über die Funktionen unten zugänglich

-- App-Admins (dürfen Meldungen lesen). Eintragen NACH der Registrierung, z. B.:
--   insert into public.app_admins (user_id) select id from public.profiles where lower(username) = 'limo4317' on conflict do nothing;
create table if not exists public.app_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);
alter table public.app_admins enable row level security;

insert into public.app_admins (user_id)
  select id from public.profiles where lower(username) = 'limo4317'
  on conflict do nothing;

create or replace function public.is_app_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.app_admins where user_id = auth.uid())
$$;

create or replace function public.my_blocks() returns table (id uuid, username text)
language sql stable security definer set search_path = public as $$
  select b.blocked_id, p.username from public.user_blocks b
  join public.profiles p on p.id = b.blocked_id
  where b.blocker_id = auth.uid() order by lower(p.username)
$$;

create or replace function public.block_user(uid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  if uid = auth.uid() then raise exception 'Das ist dein eigenes Konto.'; end if;
  insert into public.user_blocks (blocker_id, blocked_id) values (auth.uid(), uid) on conflict do nothing;
  -- aus allen Listen dieser Person austreten
  delete from public.list_members m using public.lists l
   where m.list_id = l.id and l.owner_id = uid and m.user_id = auth.uid();
end $$;

create or replace function public.unblock_user(uid uuid) returns void
language sql security definer set search_path = public as $$
  delete from public.user_blocks where blocker_id = auth.uid() and blocked_id = uid
$$;

create or replace function public.report_user(uid uuid, lid uuid, reason text, details text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  if uid = auth.uid() then raise exception 'Das ist dein eigenes Konto.'; end if;
  if reason not in ('spam','harassment','illegal','other') then raise exception 'Ungültiger Grund.'; end if;
  -- Missbrauchsschutz: höchstens 10 Meldungen pro Tag und Konto
  if (select count(*) from public.user_reports where reporter_id = auth.uid() and created_at > now() - interval '1 day') >= 10 then
    raise exception 'Zu viele Meldungen heute.';
  end if;
  insert into public.user_reports (reporter_id, reported_id, list_id, reason, details)
  values (auth.uid(), uid, lid, reason, nullif(left(trim(coalesce(details,'')), 1000), ''));
end $$;

create or replace function public.admin_reports() returns table (id uuid, reported text, reporter text, reason text, details text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_app_admin() then raise exception 'Keine Berechtigung.'; end if;
  return query
    select r.id, pr.username, pe.username, r.reason, r.details, r.created_at
    from public.user_reports r
    left join public.profiles pr on pr.id = r.reported_id
    left join public.profiles pe on pe.id = r.reporter_id
    where r.handled_at is null order by r.created_at desc limit 200;
end $$;

create or replace function public.admin_handle_report(rid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_app_admin() then raise exception 'Keine Berechtigung.'; end if;
  update public.user_reports set handled_at = now() where id = rid;
end $$;

-- Stummgeschaltete Konten können dir weder Listen teilen noch Benachrichtigungen schicken
create or replace function public.enforce_block_member() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and new.user_id <> auth.uid() and exists (
    select 1 from public.user_blocks where blocker_id = new.user_id and blocked_id = auth.uid()
  ) then
    raise exception 'Diese Person nimmt keine Listen von dir an.';
  end if;
  if new.user_id = auth.uid() and exists (
    select 1 from public.user_blocks b join public.lists l on l.owner_id = b.blocked_id
    where b.blocker_id = auth.uid() and l.id = new.list_id
  ) then
    raise exception 'Du hast den Besitzer dieser Liste stummgeschaltet.';
  end if;
  return new;
end $$;
drop trigger if exists list_members_block on public.list_members;
create trigger list_members_block before insert on public.list_members
  for each row execute function public.enforce_block_member();

create or replace function public.enforce_block_notif() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.actor_id is not null and exists (
    select 1 from public.user_blocks where blocker_id = new.user_id and blocked_id = new.actor_id
  ) then return null; end if;
  return new;
end $$;
drop trigger if exists notifications_block on public.notifications;
create trigger notifications_block before insert on public.notifications
  for each row execute function public.enforce_block_notif();

revoke all on function public.is_app_admin(), public.my_blocks(), public.block_user(uuid), public.unblock_user(uuid),
  public.report_user(uuid, uuid, text, text), public.admin_reports(), public.admin_handle_report(uuid) from public, anon;
grant execute on function public.is_app_admin(), public.my_blocks(), public.block_user(uuid), public.unblock_user(uuid),
  public.report_user(uuid, uuid, text, text), public.admin_reports(), public.admin_handle_report(uuid) to authenticated;


-- ===================================================================== 
-- Runde 23: Papierkorb (20 Tage) + Verlauf pro Zeile
-- =====================================================================
-- ---------- Papierkorb -------------------------------------------------
create table if not exists public.trash (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('list','task')),
  list_id    uuid not null,                 -- die Liste selbst bzw. die Liste der gelöschten Zeile
  item_id    uuid not null,
  owner_id   uuid,                          -- Besitzer der Liste
  deleted_by uuid,
  deleted_at timestamptz not null default now(),
  payload    jsonb not null                 -- Liste: {list, tasks, members, keys}; Zeile: {task}
);
create index if not exists trash_owner_idx   on public.trash (owner_id, deleted_at desc);
create index if not exists trash_deleter_idx on public.trash (deleted_by, deleted_at desc);
create index if not exists trash_age_idx     on public.trash (deleted_at);
alter table public.trash enable row level security;
drop policy if exists trash_select on public.trash;
create policy trash_select on public.trash for select to authenticated
  using (owner_id = auth.uid() or deleted_by = auth.uid());

-- Löschen einer Liste: Liste samt Zeilen, Mitgliedern und Schlüsseln sichern (vor dem Kaskaden-Löschen)
create or replace function public.trash_on_list_delete() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return old; end if;              -- Konto-Löschung / Admin-Eingriffe landen nicht im Papierkorb
  perform set_config('tpc.trash_list', old.id::text, true);   -- die Zeilen dieser Liste nicht einzeln sichern
  insert into public.trash (kind, list_id, item_id, owner_id, deleted_by, payload)
  values ('list', old.id, old.id, old.owner_id, auth.uid(), jsonb_build_object(
    'list',    to_jsonb(old),
    'tasks',   coalesce((select jsonb_agg(to_jsonb(t)) from public.tasks t where t.list_id = old.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(to_jsonb(m)) from public.list_members m where m.list_id = old.id), '[]'::jsonb),
    'keys',    coalesce((select jsonb_agg(to_jsonb(k)) from public.list_keys k where k.list_id = old.id), '[]'::jsonb)));
  return old;
end $$;
drop trigger if exists lists_trash on public.lists;
create trigger lists_trash before delete on public.lists
  for each row execute function public.trash_on_list_delete();

create or replace function public.trash_on_task_delete() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or current_setting('tpc.trash_list', true) = old.list_id::text then return old; end if;
  insert into public.trash (kind, list_id, item_id, owner_id, deleted_by, payload)
  values ('task', old.list_id, old.id, (select l.owner_id from public.lists l where l.id = old.list_id), auth.uid(),
          jsonb_build_object('task', to_jsonb(old)));
  return old;
end $$;
drop trigger if exists tasks_trash on public.tasks;
create trigger tasks_trash before delete on public.tasks
  for each row execute function public.trash_on_task_delete();

-- Liste des Papierkorbs (räumt abgelaufene Einträge auf)
create or replace function public.trash_list()
returns table (id uuid, kind text, list_id uuid, deleted_at timestamptz, by_name text, data jsonb, n integer)
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet.'; end if;
  delete from public.trash tr where tr.deleted_at < now() - interval '20 days';
  delete from public.task_history th where th.changed_at < now() - interval '30 days';
  return query
    select r.id, r.kind, r.list_id, r.deleted_at, p.username,
           case when r.kind = 'list' then (r.payload->'list') - 'share_token' else r.payload->'task' end,
           case when r.kind = 'list' then jsonb_array_length(r.payload->'tasks') else null end
    from public.trash r left join public.profiles p on p.id = r.deleted_by
    where r.owner_id = auth.uid() or r.deleted_by = auth.uid()
    order by r.deleted_at desc limit 300;
end $$;

create or replace function public.trash_restore(tid uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare r public.trash;
begin
  select * into r from public.trash where id = tid and (owner_id = auth.uid() or deleted_by = auth.uid());
  if not found then raise exception 'Eintrag nicht gefunden.'; end if;
  if r.kind = 'list' then
    if r.owner_id is distinct from auth.uid() then raise exception 'Nur der Besitzer kann die Liste wiederherstellen.'; end if;
    if exists (select 1 from public.lists where id = r.list_id) then raise exception 'Diese Liste existiert bereits.'; end if;
    insert into public.lists select (jsonb_populate_record(null::public.lists, r.payload->'list')).*;
    insert into public.tasks select (jsonb_populate_record(null::public.tasks, x)).*
      from jsonb_array_elements(r.payload->'tasks') x on conflict (id) do nothing;
    insert into public.list_members select (jsonb_populate_record(null::public.list_members, x)).*
      from jsonb_array_elements(r.payload->'members') x
      where exists (select 1 from auth.users u where u.id = (x->>'user_id')::uuid)
      on conflict do nothing;
    insert into public.list_keys select (jsonb_populate_record(null::public.list_keys, x)).*
      from jsonb_array_elements(r.payload->'keys') x
      where exists (select 1 from auth.users u where u.id = (x->>'user_id')::uuid)
      on conflict do nothing;
  else
    if not exists (select 1 from public.lists where id = r.list_id) then raise exception 'Stell zuerst die Liste wieder her.'; end if;
    if not public.can_edit_list(r.list_id) then raise exception 'Keine Berechtigung für diese Liste.'; end if;
    insert into public.tasks select (jsonb_populate_record(null::public.tasks, r.payload->'task')).* on conflict (id) do nothing;
  end if;
  delete from public.trash where id = tid;
  return r.list_id;
end $$;

create or replace function public.trash_delete(tid uuid) returns void
language sql security definer set search_path = public as $$
  delete from public.trash where id = tid and (owner_id = auth.uid() or deleted_by = auth.uid())
$$;

-- ---------- Verlauf pro Zeile -------------------------------------------
create table if not exists public.task_history (
  id         bigint generated always as identity primary key,
  task_id    uuid not null,
  list_id    uuid not null references public.lists(id) on delete cascade,
  changed_by uuid,
  changed_at timestamptz not null default now(),
  old        jsonb not null                  -- Stand VOR der Änderung: {title, notes, done, data}
);
create index if not exists task_history_task_idx on public.task_history (task_id, changed_at desc);
create index if not exists task_history_age_idx  on public.task_history (changed_at);
alter table public.task_history enable row level security;
grant select on public.task_history to authenticated;   -- Verlauf lesen (RLS filtert auf sichtbare Listen)
drop policy if exists task_history_select on public.task_history;
create policy task_history_select on public.task_history for select to authenticated
  using (public.can_view_list(list_id));

create or replace function public.task_history_log() returns trigger
language plpgsql security definer set search_path = public as $$
declare last_at timestamptz; last_by uuid;
begin
  if auth.uid() is null then return null; end if;
  select h.changed_at, h.changed_by into last_at, last_by
    from public.task_history h where h.task_id = new.id order by h.changed_at desc limit 1;
  -- Änderungsserien (gleiche Person, < 5 Minuten) werden zu einem Eintrag zusammengefasst
  if last_at is not null and last_by is not distinct from auth.uid() and last_at > now() - interval '5 minutes' then return null; end if;
  insert into public.task_history (task_id, list_id, changed_by, old)
  values (new.id, new.list_id, auth.uid(),
          jsonb_build_object('title', old.title, 'notes', old.notes, 'done', old.done, 'data', old.data));
  delete from public.task_history
   where task_id = new.id
     and id not in (select h.id from public.task_history h where h.task_id = new.id order by h.changed_at desc limit 15);
  return null;
end $$;
drop trigger if exists tasks_history on public.tasks;
create trigger tasks_history after update on public.tasks
  for each row when (old.title is distinct from new.title or old.notes is distinct from new.notes
                     or old.done is distinct from new.done or old.data is distinct from new.data)
  execute function public.task_history_log();

revoke all on function public.trash_list(), public.trash_restore(uuid), public.trash_delete(uuid) from public, anon;
grant execute on function public.trash_list(), public.trash_restore(uuid), public.trash_delete(uuid) to authenticated;

-- Runde 39: Ablaufdatum für den Einladungslink (mehrfach ausführbar)
alter table public.lists add column if not exists link_expires timestamptz;
grant select (link_expires) on public.lists to authenticated;
grant update (link_expires) on public.lists to authenticated;   -- die Update-Policy erlaubt das nur Verwaltern

create or replace function public.join_list_by_token(tok uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare l public.lists%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Nicht angemeldet.';
  end if;
  select * into l from public.lists where share_token = tok and link_role <> 'none';
  if not found then
    raise exception 'Link ungültig oder Freigabe deaktiviert.';
  end if;
  if l.owner_id <> auth.uid() then
    if l.link_expires is not null and l.link_expires < now()
       and not exists (select 1 from public.list_members m where m.list_id = l.id and m.user_id = auth.uid()) then
      raise exception 'Link ungültig oder Freigabe deaktiviert.';
    end if;
    if l.link_expires is not null and l.link_expires < now() then
      return l.id;                  -- schon Mitglied: öffnen, aber keine neuen Rechte
    end if;
    insert into public.list_members (list_id, user_id, role) values (l.id, auth.uid(), l.link_role)
    on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    if l.link_subs then          -- verknüpfte Unterlisten des Besitzers ebenfalls (mit derselben Berechtigung)
      insert into public.list_members (list_id, user_id, role)
        select s.id, auth.uid(), l.link_role
        from (with recursive s(id) as (
                select t.sub_list_id from public.tasks t where t.list_id = l.id and t.sub_list_id is not null
                union
                select t.sub_list_id from public.tasks t join s on t.list_id = s.id where t.sub_list_id is not null)
              select x.id from s join public.lists x on x.id = s.id where x.owner_id = l.owner_id and x.id <> l.id) s
      on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    end if;
  end if;
  return l.id;
end $$;

-- Runde 40: Antworten und Reaktionen, Besitzerwechsel, Konto löschen mit 14 Tagen (mehrfach ausführbar)

-- ---------- Antworten auf Kommentare ----------------------------------
alter table public.task_comments add column if not exists parent_id uuid references public.task_comments(id) on delete set null;
grant insert (parent_id) on public.task_comments to authenticated;

create or replace function public.task_comments_parent_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.parent_id is not null and not exists (select 1 from public.task_comments c where c.id = new.parent_id and c.task_id = new.task_id) then
    raise exception 'Antwort passt nicht zu dieser Aufgabe.';
  end if;
  return new;
end $$;
revoke all on function public.task_comments_parent_check() from public, anon, authenticated;
drop trigger if exists task_comments_parent on public.task_comments;
create trigger task_comments_parent before insert on public.task_comments for each row execute function public.task_comments_parent_check();

-- ---------- Reaktionen (nur ein Kürzel, kein Text) ---------------------
create table if not exists public.comment_reactions (
  comment_id uuid not null references public.task_comments(id) on delete cascade,
  list_id    uuid not null references public.lists(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind       text not null check (kind in ('up','heart','check','eyes','star')),
  primary key (comment_id, user_id, kind)
);
create index if not exists comment_reactions_list_idx on public.comment_reactions (list_id);
alter table public.comment_reactions enable row level security;
drop policy if exists cr_select on public.comment_reactions;
drop policy if exists cr_insert on public.comment_reactions;
drop policy if exists cr_delete on public.comment_reactions;
create policy cr_select on public.comment_reactions for select to authenticated using (public.can_view_list(list_id));
create policy cr_insert on public.comment_reactions for insert to authenticated
  with check (user_id = auth.uid() and public.can_view_list(list_id)
              and exists (select 1 from public.task_comments c where c.id = comment_id and c.list_id = comment_reactions.list_id));
create policy cr_delete on public.comment_reactions for delete to authenticated using (user_id = auth.uid());
revoke all on public.comment_reactions from anon, authenticated;
grant select, delete on public.comment_reactions to authenticated;
grant insert (comment_id, list_id, kind) on public.comment_reactions to authenticated;
do $$ begin
  alter publication supabase_realtime add table public.comment_reactions;
exception when duplicate_object then null; when undefined_object then null;
end $$;

-- ---------- Liste an ein Mitglied übergeben ----------------------------
create or replace function public.transfer_list(lid uuid, uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); l public.lists%rowtype; k text;
begin
  select * into l from public.lists where id = lid for update;
  if not found or me is null or l.owner_id <> me then raise exception 'Nur der Besitzer kann die Liste übergeben.'; end if;
  if not exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = uid) then
    raise exception 'Die Person muss zuerst Mitglied der Liste sein.';
  end if;
  if exists (select 1 from public.team_lists t where t.list_id = lid) then
    raise exception 'Bitte die Liste zuerst aus dem Team entfernen.';
  end if;
  select wrapped into k from public.list_keys where list_id = lid and user_id = uid;
  if l.enc is not null and k is null then
    raise exception 'Die Person hat noch keinen Schlüssel für diese Liste. Sie muss sie einmal öffnen.';
  end if;
  delete from public.list_members where list_id = lid and user_id = uid;       -- entfernt auch den Schlüssel
  update public.lists set owner_id = uid where id = lid;
  if k is not null then
    insert into public.list_keys (list_id, user_id, wrapped) values (lid, uid, k) on conflict (list_id, user_id) do update set wrapped = excluded.wrapped;
  end if;
  insert into public.list_members (list_id, user_id, role) values (lid, me, 'admin')
    on conflict (list_id, user_id) do update set role = 'admin';
end $$;
revoke all on function public.transfer_list(uuid, uuid) from public, anon;
grant execute on function public.transfer_list(uuid, uuid) to authenticated;

-- ---------- Konto löschen mit 14 Tagen Bedenkzeit ----------------------
create table if not exists public.account_deletions (
  user_id      uuid primary key references auth.users(id) on delete cascade,
  requested_at timestamptz not null default now()
);
alter table public.account_deletions enable row level security;
revoke all on public.account_deletions from anon, authenticated;    -- nur über die Funktionen

create or replace function public.account_deletion_state() returns timestamptz
language sql stable security definer set search_path = public as $$
  select requested_at from public.account_deletions where user_id = auth.uid();
$$;

create or replace function public.account_deletion_request() returns timestamptz
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); t timestamptz;
begin
  if me is null then raise exception 'Nicht angemeldet.'; end if;
  if exists (select 1 from public.team_members m where m.managed and (m.member_id = me or m.manager_id = me)) then
    raise exception 'Team-Konten: bitte zuerst das Team auflösen bzw. vom Team-Leiter löschen lassen.';
  end if;
  insert into public.account_deletions (user_id) values (me) on conflict (user_id) do nothing;
  select requested_at into t from public.account_deletions where user_id = me;
  return t;
end $$;

create or replace function public.account_deletion_cancel() returns void
language sql security definer set search_path = public as $$
  delete from public.account_deletions where user_id = auth.uid();
$$;

-- endgültiges Löschen eines fälligen Kontos (intern)
create or replace function public.account_purge_one(u uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.account_deletions d where d.user_id = u and d.requested_at < now() - interval '14 days') then
    return false;
  end if;
  delete from auth.users where id = u;                       -- Listen, Schlüssel, Kommentare hängen per Kaskade daran
  delete from public.trash where owner_id = u;               -- nichts im Papierkorb zurücklassen
  return true;
end $$;
revoke all on function public.account_purge_one(uuid) from public, anon, authenticated;

create or replace function public.account_purge_due() returns integer
language plpgsql security definer set search_path = public as $$
declare r record; n integer := 0;
begin
  for r in select user_id from public.account_deletions where requested_at < now() - interval '14 days' loop
    if public.account_purge_one(r.user_id) then n := n + 1; end if;
  end loop;
  return n;
end $$;
revoke all on function public.account_purge_due() from public, anon, authenticated;

create or replace function public.account_deletion_run_if_due() returns boolean
language sql security definer set search_path = public as $$
  select public.account_purge_one(auth.uid());
$$;

revoke all on function public.account_deletion_state(), public.account_deletion_request(), public.account_deletion_cancel(), public.account_deletion_run_if_due() from public, anon;
grant execute on function public.account_deletion_state(), public.account_deletion_request(), public.account_deletion_cancel(), public.account_deletion_run_if_due() to authenticated;

-- täglich um 03:17 Uhr (UTC) aufräumen; ohne pg_cron wird beim nächsten Anmelden gelöscht
do $$ begin
  create extension if not exists pg_cron;
  perform cron.schedule('tpc2do-account-purge', '17 3 * * *', 'select public.account_purge_due()');
exception when others then
  raise notice 'pg_cron nicht verfügbar: %', sqlerrm;
end $$;

-- Runde 41: befristeter Zugriff, Zugriffsanfragen, Meldung bei Antworten (mehrfach ausführbar)
alter table public.list_members add column if not exists expires_at timestamptz;
grant select (expires_at) on public.list_members to authenticated;

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('shared','assigned','done','mention','team_invite','reply','request','login'));

-- ---------- abgelaufener Zugriff zählt nicht mehr ----------------------
create or replace function public.is_list_member(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid() and (m.expires_at is null or m.expires_at > now()));
$$;

create or replace function public.can_view_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid() and (m.expires_at is null or m.expires_at > now()));
$$;

create or replace function public.can_edit_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m
                 where m.list_id = lid and m.user_id = auth.uid() and (m.expires_at is null or m.expires_at > now()) and m.role in ('edit','admin'));
$$;

create or replace function public.can_manage_list(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_list_owner(lid)
      or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid() and (m.expires_at is null or m.expires_at > now()) and m.role = 'admin');
$$;

create or replace function public.join_list_by_token(tok uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare l public.lists%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Nicht angemeldet.';
  end if;
  select * into l from public.lists where share_token = tok and link_role <> 'none';
  if not found then
    raise exception 'Link ungültig oder Freigabe deaktiviert.';
  end if;
  if l.owner_id <> auth.uid() then
    if exists (select 1 from public.list_members m where m.list_id = l.id and m.user_id = auth.uid() and m.expires_at <= now()) then
      raise exception 'Zugriff abgelaufen.';
    end if;
    if l.link_expires is not null and l.link_expires < now()
       and not exists (select 1 from public.list_members m where m.list_id = l.id and m.user_id = auth.uid()) then
      raise exception 'Link ungültig oder Freigabe deaktiviert.';
    end if;
    if l.link_expires is not null and l.link_expires < now() then
      return l.id;                  -- schon Mitglied: öffnen, aber keine neuen Rechte
    end if;
    insert into public.list_members (list_id, user_id, role) values (l.id, auth.uid(), l.link_role)
    on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    if l.link_subs then          -- verknüpfte Unterlisten des Besitzers ebenfalls (mit derselben Berechtigung)
      insert into public.list_members (list_id, user_id, role)
        select s.id, auth.uid(), l.link_role
        from (with recursive s(id) as (
                select t.sub_list_id from public.tasks t where t.list_id = l.id and t.sub_list_id is not null
                union
                select t.sub_list_id from public.tasks t join s on t.list_id = s.id where t.sub_list_id is not null)
              select x.id from s join public.lists x on x.id = s.id where x.owner_id = l.owner_id and x.id <> l.id) s
      on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role);
    end if;
  end if;
  return l.id;
end $$;

create or replace function public.share_with_username(lid uuid, uname text, r text, subs boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare target uuid; sid uuid;
begin
  if not public.can_manage_list(lid) then
    raise exception 'Nur Besitzer oder Admins können diese Liste teilen.';
  end if;
  if r not in ('view','comment','edit','admin') then
    raise exception 'Ungültige Berechtigung.';
  end if;
  select id into target from public.profiles where lower(username) = lower(trim(uname));
  if target is null then
    raise exception 'Konto "%" wurde nicht gefunden.', trim(uname);
  end if;
  if target = auth.uid() then
    raise exception 'Das ist dein eigenes Konto.';
  end if;
  if exists (select 1 from public.lists where id = lid and owner_id = target) then
    raise exception 'Das ist der Besitzer der Liste.';
  end if;
  insert into public.list_members (list_id, user_id, role) values (lid, target, r)
  on conflict (list_id, user_id) do update set role = excluded.role, expires_at = null;
  if subs then
    for sid in select public.owned_sublists(lid) loop
      insert into public.list_members (list_id, user_id, role) values (sid, target, r)
      on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role), expires_at = null;
    end loop;
  end if;
end $$;

create or replace function public.member_set_expiry(lid uuid, uid uuid, days integer) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if uid = auth.uid() then raise exception 'Den eigenen Zugriff kann man nicht ändern.'; end if;
  if days is not null and (days < 1 or days > 365) then raise exception 'Ungültige Dauer.'; end if;
  update public.list_members m set expires_at = case when days is null then null else now() + make_interval(days => days) end
   where m.list_id = lid and m.user_id = uid;
end $$;
revoke all on function public.member_set_expiry(uuid, uuid, integer) from public, anon;
grant execute on function public.member_set_expiry(uuid, uuid, integer) to authenticated;

-- ---------- Zugriffsanfragen -------------------------------------------
create table if not exists public.access_requests (
  list_id    uuid not null references public.lists(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  declined   boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (list_id, user_id)
);
alter table public.access_requests enable row level security;
revoke all on public.access_requests from anon, authenticated;       -- nur über die Funktionen

create or replace function public.access_request(tok uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); l public.lists%rowtype; expired boolean; n integer;
begin
  if me is null then raise exception 'Nicht angemeldet.'; end if;
  select * into l from public.lists where share_token = tok;
  if not found then raise exception 'Link ungültig oder Freigabe deaktiviert.'; end if;
  select exists (select 1 from public.list_members m where m.list_id = l.id and m.user_id = me and m.expires_at <= now()) into expired;
  if l.owner_id = me or (not expired and exists (select 1 from public.list_members m where m.list_id = l.id and m.user_id = me)) then return; end if;
  if l.link_role = 'none' and not expired then raise exception 'Link ungültig oder Freigabe deaktiviert.'; end if;
  insert into public.access_requests (list_id, user_id) values (l.id, me) on conflict do nothing;
  get diagnostics n = row_count;
  if n > 0 then
    insert into public.notifications (user_id, kind, list_id, actor_id) values (l.owner_id, 'request', l.id, me);
  end if;
end $$;

create or replace function public.access_requests_of(lid uuid) returns table (user_id uuid, username text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.user_id, p.username, r.created_at from public.access_requests r join public.profiles p on p.id = r.user_id
   where r.list_id = lid and not r.declined and public.can_manage_list(lid) order by r.created_at;
$$;

create or replace function public.access_request_answer(lid uuid, uid uuid, ok boolean, r text default 'view') returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_manage_list(lid) then raise exception 'Keine Berechtigung.'; end if;
  if not exists (select 1 from public.access_requests a where a.list_id = lid and a.user_id = uid and not a.declined) then return; end if;
  if ok then
    if r not in ('view','edit') then raise exception 'Ungültige Berechtigung.'; end if;
    insert into public.list_members (list_id, user_id, role) values (lid, uid, r)
      on conflict (list_id, user_id) do update set role = excluded.role, expires_at = null;
    delete from public.access_requests a where a.list_id = lid and a.user_id = uid;
  else
    update public.access_requests a set declined = true where a.list_id = lid and a.user_id = uid;
  end if;
end $$;
revoke all on function public.access_request(uuid), public.access_requests_of(uuid), public.access_request_answer(uuid, uuid, boolean, text) from public, anon;
grant execute on function public.access_request(uuid), public.access_requests_of(uuid), public.access_request_answer(uuid, uuid, boolean, text) to authenticated;

-- ---------- Meldung, wenn jemand auf deinen Kommentar antwortet --------
create or replace function public.task_comments_reply_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare who uuid;
begin
  if new.parent_id is null then return new; end if;
  select author_id into who from public.task_comments where id = new.parent_id;
  if who is null or who = new.author_id then return new; end if;
  if not (exists (select 1 from public.lists l where l.id = new.list_id and l.owner_id = who)
          or exists (select 1 from public.list_members m where m.list_id = new.list_id and m.user_id = who
                     and (m.expires_at is null or m.expires_at > now()))) then return new; end if;
  if not exists (select 1 from public.notifications n where n.user_id = who and n.kind = 'reply' and n.task_id = new.task_id
                 and n.actor_id = new.author_id and n.read_at is null) then
    insert into public.notifications (user_id, kind, list_id, task_id, actor_id) values (who, 'reply', new.list_id, new.task_id, new.author_id);
  end if;
  return new;
end $$;
revoke all on function public.task_comments_reply_notify() from public, anon, authenticated;
drop trigger if exists task_comments_reply on public.task_comments;
create trigger task_comments_reply after insert on public.task_comments for each row execute function public.task_comments_reply_notify();

-- Runde 44: Geraeteliste, Anmelde-Hinweis, Zugriffsprotokoll, Webhook. Mehrfach ausfuehrbar.
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('shared','assigned','done','mention','team_invite','reply','request','login'));

create table if not exists public.user_devices (
  user_id    uuid not null references auth.users(id) on delete cascade,
  device_id  text not null check (length(device_id) between 8 and 64),
  label      text not null default '' check (length(label) <= 80),
  created_at timestamptz not null default now(),
  last_seen  timestamptz not null default now(),
  primary key (user_id, device_id)
);
alter table public.user_devices enable row level security;
drop policy if exists dev_select on public.user_devices;
drop policy if exists dev_delete on public.user_devices;
create policy dev_select on public.user_devices for select to authenticated using (user_id = auth.uid());
create policy dev_delete on public.user_devices for delete to authenticated using (user_id = auth.uid());
revoke all on public.user_devices from anon, authenticated;
grant select, delete on public.user_devices to authenticated;

create or replace function public.register_device(did text, label text) returns void
language plpgsql security definer set search_path = public as $$
declare known boolean; others boolean;
begin
  if auth.uid() is null or length(coalesce(did,'')) not between 8 and 64 then return; end if;
  select exists(select 1 from user_devices d where d.user_id = auth.uid() and d.device_id = did) into known;
  select exists(select 1 from user_devices d where d.user_id = auth.uid() and d.device_id <> did) into others;
  insert into user_devices (user_id, device_id, label) values (auth.uid(), did, left(coalesce(register_device.label,''), 80))
    on conflict (user_id, device_id) do update set last_seen = now(), label = excluded.label;
  delete from user_devices d where d.user_id = auth.uid() and d.device_id not in
    (select x.device_id from user_devices x where x.user_id = auth.uid() order by x.last_seen desc limit 30);
  if others and not known and not exists(select 1 from notifications n where n.user_id = auth.uid() and n.kind = 'login' and n.created_at > now() - interval '10 minutes') then
    insert into notifications (user_id, kind, actor_id) values (auth.uid(), 'login', auth.uid());
  end if;
end $$;
revoke all on function public.register_device(text, text) from public, anon;
grant execute on function public.register_device(text, text) to authenticated;

create table if not exists public.list_access_log (
  list_id uuid not null references public.lists(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  day     date not null default current_date,
  last_at timestamptz not null default now(),
  hits    int not null default 1,
  primary key (list_id, user_id, day)
);
alter table public.list_access_log enable row level security;
revoke all on public.list_access_log from anon, authenticated;

create or replace function public.log_access(lid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.can_view_list(lid) then return; end if;
  insert into list_access_log (list_id, user_id) values (lid, auth.uid())
    on conflict (list_id, user_id, day) do update set last_at = now(), hits = list_access_log.hits + 1;
  delete from list_access_log a where a.list_id = lid and a.day < current_date - 90;
end $$;
revoke all on function public.log_access(uuid) from public, anon;
grant execute on function public.log_access(uuid) to authenticated;

create or replace function public.get_access_log(lid uuid) returns table (username text, last_at timestamptz, hits bigint)
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.can_manage_list(lid) then raise exception 'not allowed'; end if;
  return query select p.username::text, max(a.last_at), sum(a.hits)::bigint from list_access_log a
    left join profiles p on p.id = a.user_id where a.list_id = lid group by a.user_id, p.username order by 2 desc limit 100;
end $$;
revoke all on function public.get_access_log(uuid) from public, anon;
grant execute on function public.get_access_log(uuid) to authenticated;

create table if not exists public.list_webhooks (
  list_id    uuid primary key references public.lists(id) on delete cascade,
  url        text not null check (length(url) <= 500 and url ~ '^https://[A-Za-z0-9.-]+\.[A-Za-z]{2,}(:443)?/'),
  created_by uuid references auth.users(id) on delete set null,
  last_fired timestamptz
);
alter table public.list_webhooks enable row level security;
drop policy if exists hook_all on public.list_webhooks;
create policy hook_all on public.list_webhooks for all to authenticated
  using (public.can_manage_list(list_id)) with check (public.can_manage_list(list_id));
revoke all on public.list_webhooks from anon, authenticated;
grant select, insert, update, delete on public.list_webhooks to authenticated;

do $$ begin create extension if not exists pg_net; exception when others then raise notice 'pg_net not available: webhooks stay off'; end $$;

create or replace function public.fire_list_webhook() returns trigger
language plpgsql security definer set search_path = public as $$
declare lid uuid; target text;
begin
  if tg_op = 'DELETE' then lid := old.list_id; else lid := new.list_id; end if;
  begin
    update list_webhooks set last_fired = now() where list_id = lid and (last_fired is null or last_fired < now() - interval '30 seconds') returning url into target;
    if target is not null then
      perform net.http_post(url := target, body := case
        when target ~ '^https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/' then jsonb_build_object('content', 'TPC2Do: a list has changed')
        else jsonb_build_object('source', 'TPC2Do', 'list_id', lid, 'event', lower(tg_op), 'at', now()) end);
    end if;
  exception when others then null;          -- a webhook must never block saving a task
  end;
  return null;
end $$;
revoke all on function public.fire_list_webhook() from public, anon, authenticated;
drop trigger if exists tasks_webhook on public.tasks;
create trigger tasks_webhook after insert or update or delete on public.tasks for each row execute function public.fire_list_webhook();

-- Runde 45: Rolle "comment", API-Schluessel, Kalender-Abo, Alter des Backups. Mehrfach ausfuehrbar.
alter table public.list_members drop constraint if exists list_members_role_check;
alter table public.list_members add constraint list_members_role_check check (role in ('view','comment','edit','admin'));

create or replace function public.role_max(a text, b text) returns text
language sql immutable set search_path = public as $$
  select case when a = 'admin' or b = 'admin' then 'admin' when a = 'edit' or b = 'edit' then 'edit' when a = 'comment' or b = 'comment' then 'comment' else 'view' end;
$$;

create or replace function public.share_with_username(lid uuid, uname text, r text, subs boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare target uuid; sid uuid;
begin
  if not public.can_manage_list(lid) then
    raise exception 'Nur Besitzer oder Admins können diese Liste teilen.';
  end if;
  if r not in ('view','comment','edit','admin') then
    raise exception 'Ungültige Berechtigung.';
  end if;
  select id into target from public.profiles where lower(username) = lower(trim(uname));
  if target is null then
    raise exception 'Konto "%" wurde nicht gefunden.', trim(uname);
  end if;
  if target = auth.uid() then
    raise exception 'Das ist dein eigenes Konto.';
  end if;
  if exists (select 1 from public.lists where id = lid and owner_id = target) then
    raise exception 'Das ist der Besitzer der Liste.';
  end if;
  insert into public.list_members (list_id, user_id, role) values (lid, target, r)
  on conflict (list_id, user_id) do update set role = excluded.role, expires_at = null;
  if subs then
    for sid in select public.owned_sublists(lid) loop
      insert into public.list_members (list_id, user_id, role) values (sid, target, r)
      on conflict (list_id, user_id) do update set role = public.role_max(public.list_members.role, excluded.role), expires_at = null;
    end loop;
  end if;
end $$;

create or replace function public.can_comment(lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.can_edit_list(lid)
      or exists (select 1 from public.list_members m where m.list_id = lid and m.user_id = auth.uid() and (m.expires_at is null or m.expires_at > now()) and m.role = 'comment');
$$;
revoke all on function public.can_comment(uuid) from public, anon;
grant execute on function public.can_comment(uuid) to authenticated;
drop policy if exists tc_insert on public.task_comments;
create policy tc_insert on public.task_comments for insert to authenticated
  with check (author_id = auth.uid() and public.can_comment(list_id) and public.has_perm(list_id, 'comment')
              and exists (select 1 from public.tasks t where t.id = task_id and t.list_id = task_comments.list_id));

-- API-Schluessel: nur eigene, unverschluesselte Listen. Gespeichert wird nur der Hash.
create table if not exists public.api_keys (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  name       text not null check (length(name) <= 40),
  hash       text not null unique,
  created_at timestamptz not null default now(),
  last_used  timestamptz
);
alter table public.api_keys enable row level security;
drop policy if exists ak_select on public.api_keys;
drop policy if exists ak_delete on public.api_keys;
create policy ak_select on public.api_keys for select to authenticated using (user_id = auth.uid());
create policy ak_delete on public.api_keys for delete to authenticated using (user_id = auth.uid());
revoke all on public.api_keys from anon, authenticated;
grant select (id, user_id, name, created_at, last_used), delete on public.api_keys to authenticated;

create or replace function public.api_key_create(name text) returns text
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  if auth.uid() is null then raise exception 'not allowed'; end if;
  if (select count(*) from api_keys a where a.user_id = auth.uid()) >= 5 then raise exception 'Maximal 5 Schluessel.'; end if;
  k := 'tpc_' || replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  insert into api_keys (user_id, name, hash) values (auth.uid(), left(coalesce(api_key_create.name, 'Script'), 40), encode(sha256(convert_to(k, 'UTF8')), 'hex'));
  return k;
end $$;

create or replace function public.api_user(key text) returns uuid
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  update api_keys a set last_used = now() where a.hash = encode(sha256(convert_to(coalesce(key, ''), 'UTF8')), 'hex') returning a.user_id into u;
  if u is null then raise exception 'invalid key'; end if;
  return u;
end $$;

create or replace function public.api_lists(key text) returns table (id uuid, title text)
language plpgsql security definer set search_path = public as $$
declare u uuid := public.api_user(key);
begin return query select l.id, l.title::text from lists l where l.owner_id = u and l.enc is null order by 2; end $$;

create or replace function public.api_tasks(key text, lid uuid) returns table (id uuid, title text, done boolean)
language plpgsql security definer set search_path = public as $$
declare u uuid := public.api_user(key);
begin
  if not exists (select 1 from lists l where l.id = lid and l.owner_id = u and l.enc is null) then raise exception 'unknown list'; end if;
  return query select t.id, t.title::text, t.done from tasks t where t.list_id = lid order by t.position limit 1000;
end $$;

create or replace function public.api_add(key text, lid uuid, title text) returns uuid
language plpgsql security definer set search_path = public as $$
declare u uuid := public.api_user(key); nid uuid := gen_random_uuid();
begin
  if not exists (select 1 from lists l where l.id = lid and l.owner_id = u and l.enc is null) then raise exception 'unknown list'; end if;
  if length(trim(coalesce(api_add.title, ''))) = 0 then raise exception 'empty title'; end if;
  if (select count(*) from tasks t where t.list_id = lid) >= 5000 then raise exception 'list is full'; end if;
  insert into tasks (id, list_id, title, position) values (nid, lid, left(trim(api_add.title), 500), coalesce((select max(t.position) from tasks t where t.list_id = lid), 0) + 1);
  return nid;
end $$;

create or replace function public.api_done(key text, tid uuid, value boolean default true) returns boolean
language plpgsql security definer set search_path = public as $$
declare u uuid := public.api_user(key);
begin
  update tasks t set done = value, done_at = case when value then now() end
   where t.id = tid and exists (select 1 from lists l where l.id = t.list_id and l.owner_id = u and l.enc is null);
  return found;
end $$;

revoke all on function public.api_user(text) from public, anon, authenticated;
revoke all on function public.api_key_create(text) from public, anon;
grant execute on function public.api_key_create(text) to authenticated;
revoke all on function public.api_lists(text), public.api_tasks(text, uuid), public.api_add(text, uuid, text), public.api_done(text, uuid, boolean) from public;
grant execute on function public.api_lists(text), public.api_tasks(text, uuid), public.api_add(text, uuid, text), public.api_done(text, uuid, boolean) to anon, authenticated;

-- Kalender-Abo: geheimer Link, nur fuer unverschluesselte Listen
create table if not exists public.calendar_feeds (
  list_id uuid primary key references public.lists(id) on delete cascade,
  token   uuid not null unique default gen_random_uuid()
);
alter table public.calendar_feeds enable row level security;
drop policy if exists cf_all on public.calendar_feeds;
create policy cf_all on public.calendar_feeds for all to authenticated using (public.can_manage_list(list_id)) with check (public.can_manage_list(list_id));
revoke all on public.calendar_feeds from anon, authenticated;
grant select, delete on public.calendar_feeds to authenticated;
grant insert (list_id) on public.calendar_feeds to authenticated;

do $$ begin create domain public."text/calendar" as text; exception when duplicate_object then null; end $$;

create or replace function public.calendar_feed(tok uuid) returns public."text/calendar"
language plpgsql stable security definer set search_path = public as $$
declare l lists%rowtype; dc text; t record; d text; s text; nl text := chr(13) || chr(10); o text;
begin
  select x.* into l from lists x join calendar_feeds f on f.list_id = x.id where f.token = tok and x.enc is null;
  if not found then raise exception 'unknown calendar'; end if;
  select c->>'id' into dc from jsonb_array_elements(coalesce(l.columns, '[]'::jsonb)) c where c->>'type' = 'due' limit 1;
  o := 'BEGIN:VCALENDAR' || nl || 'VERSION:2.0' || nl || 'PRODID:-//TPC2Do//EN' || nl;
  if dc is not null then
    for t in select k.id, k.title, k.data from tasks k where k.list_id = l.id and not k.done order by k.position limit 1000 loop
      d := t.data->>dc;
      continue when d is null or d !~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])';
      s := regexp_replace(coalesce(t.title, ''), '<[^>]*>', '', 'g');
      s := replace(replace(replace(replace(replace(s, '\', '\\'), ';', '\;'), ',', '\,'), chr(13), ''), chr(10), '\n');
      o := o || 'BEGIN:VEVENT' || nl || 'UID:' || t.id || '@tpc2do' || nl || 'DTSTAMP:' || to_char(now() at time zone 'utc', 'YYYYMMDD"T"HH24MISS"Z"') || nl
             || 'DTSTART;VALUE=DATE:' || replace(left(d, 10), '-', '') || nl || 'SUMMARY:' || left(s, 200) || nl || 'END:VEVENT' || nl;
    end loop;
  end if;
  return o || 'END:VCALENDAR' || nl;
end $$;
revoke all on function public.calendar_feed(uuid) from public;
grant execute on function public.calendar_feed(uuid) to anon, authenticated;

-- Alter des Server-Backups: den Zeitstempel setzt der Backup-Workflow
create table if not exists public.backup_status (id int primary key default 1 check (id = 1), at timestamptz not null default now());
alter table public.backup_status enable row level security;
revoke all on public.backup_status from anon, authenticated;
create or replace function public.backup_age() returns timestamptz
language sql stable security definer set search_path = public as $$ select at from backup_status where id = 1 $$;
revoke all on function public.backup_age() from public, anon;
grant execute on function public.backup_age() to authenticated;

-- ===== Runde 46 =====
-- Runde 46: Zeilen fuer Personen verbergen, Geraet einzeln abmelden, Team-Labels/-Vorlagen, Datenbankgroesse. Mehrfach ausfuehrbar.

-- Zeilen sichtbar nur fuer bestimmte Personen (zusaetzlich zu den Listenrechten, serverseitig)
alter table public.tasks add column if not exists visible_to uuid[];
grant select (visible_to), insert (visible_to), update (visible_to) on public.tasks to authenticated;
drop policy if exists tasks_visible on public.tasks;
create policy tasks_visible on public.tasks as restrictive for select to authenticated
  using (visible_to is null or auth.uid() = any(visible_to) or created_by = auth.uid() or public.can_manage_list(list_id));

create or replace function public.tasks_visible_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and new.visible_to is distinct from (case when tg_op = 'UPDATE' then old.visible_to else null end)
     and not public.can_manage_list(new.list_id) then
    raise exception 'Nur Besitzer oder Admins koennen die Sichtbarkeit aendern.';
  end if;
  return new;
end $$;
drop trigger if exists tasks_visible_guard on public.tasks;
create trigger tasks_visible_guard before insert or update on public.tasks for each row execute function public.tasks_visible_guard();

create or replace function public.can_see_task(tid uuid, lid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select t.visible_to is null or auth.uid() = any(t.visible_to) or t.created_by = auth.uid() from public.tasks t where t.id = tid), true)
      or public.can_manage_list(lid);
$$;
revoke all on function public.can_see_task(uuid, uuid) from public, anon;
grant execute on function public.can_see_task(uuid, uuid) to authenticated;
drop policy if exists th_visible on public.task_history;
create policy th_visible on public.task_history as restrictive for select to authenticated using (public.can_see_task(task_id, list_id));
drop policy if exists tc_visible on public.task_comments;
create policy tc_visible on public.task_comments as restrictive for select to authenticated using (public.can_see_task(task_id, list_id));

-- Oeffentliche Ansicht und Kalender-Abo zeigen verborgene Zeilen nicht
do $do$
declare r record; src text;
begin
  for r in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.prokind = 'f' loop
    src := pg_get_functiondef(r.oid);
    if src ~ 'from (public\.)?tasks t where t\.list_id = l\.id\)' or src ~ 'where k\.list_id = l\.id and not k\.done order by' then
      src := regexp_replace(src, '(from (public\.)?tasks t where t\.list_id = l\.id)\)', '\1 and t.visible_to is null)', 'g');
      src := replace(src, 'where k.list_id = l.id and not k.done order by', 'where k.list_id = l.id and not k.done and k.visible_to is null order by');
      execute src;
    end if;
  end loop;
end $do$;

-- Ein einzelnes Geraet abmelden
alter table public.user_devices add column if not exists session_id uuid;
create or replace function public.register_device(did text, label text) returns void
language plpgsql security definer set search_path = public as $$
declare known boolean; others boolean; sid uuid;
begin
  if auth.uid() is null or length(coalesce(did,'')) not between 8 and 64 then return; end if;
  begin sid := (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'session_id')::uuid; exception when others then sid := null; end;
  select exists(select 1 from user_devices d where d.user_id = auth.uid() and d.device_id = did) into known;
  select exists(select 1 from user_devices d where d.user_id = auth.uid() and d.device_id <> did) into others;
  insert into user_devices (user_id, device_id, label, session_id) values (auth.uid(), did, left(coalesce(register_device.label,''), 80), sid)
    on conflict (user_id, device_id) do update set last_seen = now(), label = excluded.label, session_id = excluded.session_id;
  delete from user_devices d where d.user_id = auth.uid() and d.device_id not in
    (select x.device_id from user_devices x where x.user_id = auth.uid() order by x.last_seen desc limit 30);
  if others and not known and not exists(select 1 from notifications n where n.user_id = auth.uid() and n.kind = 'login' and n.created_at > now() - interval '10 minutes') then
    insert into notifications (user_id, kind, actor_id) values (auth.uid(), 'login', auth.uid());
  end if;
end $$;
revoke all on function public.register_device(text, text) from public, anon;
grant execute on function public.register_device(text, text) to authenticated;

create or replace function public.device_logout(did text) returns boolean
language plpgsql security definer set search_path = public as $$
declare sid uuid;
begin
  if auth.uid() is null then raise exception 'not allowed'; end if;
  select d.session_id into sid from user_devices d where d.user_id = auth.uid() and d.device_id = did;
  delete from user_devices d where d.user_id = auth.uid() and d.device_id = did;
  if sid is null then return false; end if;
  delete from auth.sessions s where s.id = sid and s.user_id = auth.uid();
  return true;
end $$;
revoke all on function public.device_logout(text) from public, anon;
grant execute on function public.device_logout(text) to authenticated;

-- Teamweite Labels und Vorlagen (Inhalt ist fuer das Team lesbar und NICHT Ende-zu-Ende-verschluesselt)
create table if not exists public.team_shared (
  id         uuid primary key default gen_random_uuid(),
  team_id    uuid not null references public.teams(id) on delete cascade,
  kind       text not null check (kind in ('label','template')),
  name       text not null check (char_length(name) between 1 and 60),
  data       jsonb not null default '{}'::jsonb check (pg_column_size(data) < 60000),
  created_by uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (team_id, kind, name)
);
alter table public.team_shared enable row level security;
create or replace function public.in_team(tid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.teams t where t.id = tid and t.owner_id = auth.uid())
      or exists(select 1 from public.team_members m where m.team_id = tid and m.member_id = auth.uid());
$$;
revoke all on function public.in_team(uuid) from public, anon;
grant execute on function public.in_team(uuid) to authenticated;
drop policy if exists ts_select on public.team_shared;
drop policy if exists ts_insert on public.team_shared;
drop policy if exists ts_delete on public.team_shared;
create policy ts_select on public.team_shared for select to authenticated using (public.in_team(team_id));
create policy ts_insert on public.team_shared for insert to authenticated with check (created_by = auth.uid() and public.in_team(team_id));
create policy ts_delete on public.team_shared for delete to authenticated
  using (created_by = auth.uid() or exists(select 1 from public.teams t where t.id = team_id and t.owner_id = auth.uid()));
revoke all on public.team_shared from anon, authenticated;
grant select, insert, delete on public.team_shared to authenticated;

-- Datenbankgroesse und vorhandene Funktionen (Statusseite, Selbst-Hosting-Pruefung)
create or replace function public.db_stats() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then null else jsonb_build_object(
    'bytes', pg_database_size(current_database()),
    'lists', (select count(*) from lists l where l.owner_id = auth.uid()),
    'rows', (select count(*) from tasks t join lists l on l.id = t.list_id where l.owner_id = auth.uid())) end;
$$;
create or replace function public.app_functions() returns setof text
language sql stable security definer set search_path = public as $$
  select p.proname::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and auth.uid() is not null group by 1;
$$;
revoke all on function public.db_stats(), public.app_functions() from public, anon;
grant execute on function public.db_stats(), public.app_functions() to authenticated;

notify pgrst, 'reload schema';

-- ===== Runde 48 =====
-- Runde 48: Gaeste ohne Konto duerfen in eine oeffentliche Liste schreiben und nur eigene Eintraege aendern. Mehrfach ausfuehrbar.

alter table public.lists add column if not exists guest_write boolean default false;
grant select (guest_write), update (guest_write) on public.lists to authenticated;   -- die Update-Policy erlaubt das nur Verwaltern

-- Wem eine Gastzeile gehoert: nur ein Hash des Geraete-Schluessels, fuer Clients nicht lesbar
create table if not exists public.guest_rows (
  task_id    uuid primary key references public.tasks(id) on delete cascade,
  list_id    uuid not null references public.lists(id) on delete cascade,
  key_hash   text not null,
  created_at timestamptz not null default now()
);
create index if not exists guest_rows_list_idx on public.guest_rows (list_id, key_hash);
alter table public.guest_rows enable row level security;
revoke all on public.guest_rows from anon, authenticated;

-- Liste, in die ueber diesen oeffentlichen Link gerade geschrieben werden darf (sonst null)
create or replace function public.guest_list(tok uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select l.id from public.lists l where l.share_token = tok and l.public_view and l.guest_write and l.enc is null;
$$;
revoke all on function public.guest_list(uuid) from public, anon, authenticated;

create or replace function public.guest_save(tok uuid, secret text, tid uuid, p_title text, p_link text, p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare lid uuid := public.guest_list(tok); h text; txt text; lnk text := btrim(coalesce(p_link, '')); who text := btrim(coalesce(p_name, '')); id_ uuid := tid;
begin
  if lid is null then raise exception 'g_closed'; end if;
  txt := btrim(coalesce(p_title, ''));
  if length(coalesce(secret, '')) < 32 or length(txt) not between 1 and 200 or length(who) > 40
     or (lnk <> '' and (length(lnk) > 500 or lnk !~* '^https?://[^[:space:]<>"]+$')) then
    raise exception 'g_input';
  end if;
  if lnk <> '' then txt := txt || E'\n' || lnk; end if;
  h := encode(sha256(convert_to(secret, 'UTF8')), 'hex');
  perform pg_advisory_xact_lock(hashtext(lid::text));      -- Grenzen auch bei gleichzeitigen Anfragen einhalten
  if id_ is null then
    if (select count(*) from guest_rows g where g.list_id = lid and g.key_hash = h) >= 20
       or (select count(*) from guest_rows g where g.list_id = lid) >= 300 then raise exception 'g_limit'; end if;
    if (select count(*) from guest_rows g where g.list_id = lid and g.created_at > now() - interval '1 minute') >= 10 then raise exception 'g_rate'; end if;
    insert into tasks (list_id, title, data, position, created_by)
      values (lid, txt, case when who = '' then '{}'::jsonb else jsonb_build_object('_guest', who) end,
              coalesce((select max(position) from tasks where list_id = lid), 0) + 1, null)
      returning id into id_;
    insert into guest_rows (task_id, list_id, key_hash) values (id_, lid, h);
  else
    update tasks t set title = txt, data = case when who = '' then t.data - '_guest' else t.data || jsonb_build_object('_guest', who) end
     where t.id = id_ and t.list_id = lid and not t.done and t.visible_to is null
       and exists (select 1 from guest_rows g where g.task_id = t.id and g.key_hash = h);
    if not found then raise exception 'g_notyours'; end if;
  end if;
  return id_;
end $$;

create or replace function public.guest_delete(tok uuid, secret text, tid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare lid uuid := public.guest_list(tok);
begin
  if lid is null then raise exception 'g_closed'; end if;
  delete from tasks t where t.id = tid and t.list_id = lid and not t.done and t.visible_to is null
     and exists (select 1 from guest_rows g where g.task_id = t.id and g.key_hash = encode(sha256(convert_to(coalesce(secret, ''), 'UTF8')), 'hex'));
  if not found then raise exception 'g_notyours'; end if;
end $$;

create or replace function public.guest_mine(tok uuid, secret text) returns setof uuid
language sql stable security definer set search_path = public as $$
  select g.task_id from guest_rows g
   where g.list_id = public.guest_list(tok) and g.key_hash = encode(sha256(convert_to(coalesce(secret, ''), 'UTF8')), 'hex');
$$;

-- Diese drei duerfen bewusst auch ohne Anmeldung aufgerufen werden (Zugriff nur ueber den oeffentlichen Link)
revoke all on function public.guest_save(uuid, text, uuid, text, text, text), public.guest_delete(uuid, text, uuid), public.guest_mine(uuid, text) from public;
grant execute on function public.guest_save(uuid, text, uuid, text, text, text), public.guest_delete(uuid, text, uuid), public.guest_mine(uuid, text) to anon, authenticated;

create or replace function public.get_public_list(tok uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('title', l.title, 'columns', l.columns, 'enc', l.enc, 'local_tick', l.local_tick, 'tick_reset', l.tick_reset,
    'guest_write', coalesce(l.guest_write, false) and l.enc is null,
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'done', t.done, 'title', t.title, 'notes', t.notes, 'data', t.data)
                       order by t.done, t.position) from public.tasks t where t.list_id = l.id and t.visible_to is null), '[]'::jsonb))
  from public.lists l where l.share_token = tok and l.public_view;
$$;
revoke all on function public.get_public_list(uuid) from public;
grant execute on function public.get_public_list(uuid) to anon, authenticated;

-- ===== Runde 50 =====
-- Runde 50: Gast-Formular nach den Spalten der Liste, Ereignisse fuer Webhooks. Mehrfach ausfuehrbar. Braucht Migration48.

drop function if exists public.guest_save(uuid, text, uuid, text, text, text);

-- p_values: {spaltenId: "Wert"}; erlaubt sind nur sichtbare Spalten der Liste mit einfachen Typen
create or replace function public.guest_save(tok uuid, secret text, tid uuid, p_values jsonb, p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare lid uuid := public.guest_list(tok); h text; who text := btrim(coalesce(p_name, '')); id_ uuid := tid;
  cols jsonb; c jsonb; k text; v text; typ text; ttl text := ''; nts text := null; d jsonb := '{}'::jsonb; used text[] := '{}';
begin
  if lid is null then raise exception 'g_closed'; end if;
  if length(coalesce(secret, '')) < 32 or length(who) > 40 or jsonb_typeof(p_values) is distinct from 'object'
     or length(p_values::text) > 6000 then raise exception 'g_input'; end if;
  select coalesce(l.columns, '[]'::jsonb) into cols from lists l where l.id = lid;
  if not exists (select 1 from jsonb_array_elements(cols) x where x->>'type' = 'task') then
    cols := '[{"id":"task","type":"task"}]'::jsonb || cols;
  end if;
  for c in select * from jsonb_array_elements(cols) loop
    k := c->>'id'; typ := c->>'type';
    continue when typ not in ('task', 'notes', 'text', 'link', 'number', 'date', 'due', 'select', 'place');
    continue when typ <> 'task' and (coalesce(c->>'hidden', 'false') = 'true' or c->>'pub' = 'false');
    v := btrim(coalesce(p_values->>k, ''));
    if length(v) > 500 then raise exception 'g_input'; end if;
    used := used || k;
    if typ = 'task' then ttl := v;
    elsif typ = 'notes' then nts := v;
    elsif v = '' then continue;
    elsif typ = 'link' then
      if v !~* '^https?://[^[:space:]<>"]+$' then raise exception 'g_input'; end if;
      d := d || jsonb_build_object(k, v);
    elsif typ = 'number' then
      if v !~ '^-?[0-9]{1,12}([.][0-9]{1,6})?$' then raise exception 'g_input'; end if;
      d := d || jsonb_build_object(k, v::numeric);
    elsif typ in ('date', 'due') then
      if v !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then raise exception 'g_input'; end if;
      d := d || jsonb_build_object(k, v);
    elsif typ = 'select' then
      if not coalesce(c->'opts', '[]'::jsonb) ? v then raise exception 'g_input'; end if;
      d := d || jsonb_build_object(k, v);
    else d := d || jsonb_build_object(k, v);
    end if;
  end loop;
  if ttl = '' then raise exception 'g_input'; end if;
  if who <> '' then d := d || jsonb_build_object('_guest', who); end if;
  h := encode(sha256(convert_to(secret, 'UTF8')), 'hex');
  perform pg_advisory_xact_lock(hashtext(lid::text));
  if id_ is null then
    if (select count(*) from guest_rows g where g.list_id = lid and g.key_hash = h) >= 20
       or (select count(*) from guest_rows g where g.list_id = lid) >= 300 then raise exception 'g_limit'; end if;
    if (select count(*) from guest_rows g where g.list_id = lid and g.created_at > now() - interval '1 minute') >= 10 then raise exception 'g_rate'; end if;
    insert into tasks (list_id, title, notes, data, position, created_by)
      values (lid, ttl, coalesce(nts, ''), d, coalesce((select max(position) from tasks where list_id = lid), 0) + 1, null)
      returning id into id_;
    insert into guest_rows (task_id, list_id, key_hash) values (id_, lid, h);
  else
    -- Werte, die der Gast nicht sehen darf (ausgeblendete Spalten), bleiben erhalten
    update tasks t set title = ttl, notes = coalesce(nts, t.notes), data = (t.data - used - '_guest') || d
     where t.id = id_ and t.list_id = lid and not t.done and t.visible_to is null
       and exists (select 1 from guest_rows g where g.task_id = t.id and g.key_hash = h);
    if not found then raise exception 'g_notyours'; end if;
  end if;
  return id_;
end $$;
revoke all on function public.guest_save(uuid, text, uuid, jsonb, text) from public;
grant execute on function public.guest_save(uuid, text, uuid, jsonb, text) to anon, authenticated;

-- ---------- Webhook: welche Ereignisse gemeldet werden ----------
alter table public.list_webhooks add column if not exists events text[] not null default '{change}';
alter table public.list_webhooks add column if not exists due_sent date;

create or replace function public.post_list_webhook(target text, lid uuid, ev text, n int) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(url := target, body := case
    when target ~ '^https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/' then jsonb_build_object('content', case ev
        when 'added' then 'TPC2Do: a new row was added to a list'
        when 'done' then 'TPC2Do: a row was ticked off'
        when 'due' then 'TPC2Do: ' || n || ' row(s) due today'
        else 'TPC2Do: a list has changed' end)
    else jsonb_build_object('source', 'TPC2Do', 'list_id', lid, 'event', ev, 'count', n, 'at', now()) end);
end $$;
revoke all on function public.post_list_webhook(text, uuid, text, int) from public, anon, authenticated;

create or replace function public.fire_list_webhook() returns trigger
language plpgsql security definer set search_path = public as $$
declare lid uuid; target text; ev text := 'change';
begin
  if tg_op = 'DELETE' then lid := old.list_id; else lid := new.list_id; end if;
  if tg_op = 'INSERT' then ev := 'added';
  elsif tg_op = 'UPDATE' then if new.done and not old.done then ev := 'done'; end if;
  end if;
  begin
    update list_webhooks set last_fired = now()
     where list_id = lid and (ev = any(events) or 'change' = any(events)) and (last_fired is null or last_fired < now() - interval '30 seconds')
     returning url into target;
    if target is not null then
      if not exists (select 1 from list_webhooks w where w.list_id = lid and ev = any(w.events)) then ev := 'change'; end if;
      perform post_list_webhook(target, lid, ev, 1);
    end if;
  exception when others then null;          -- a webhook must never block saving a task
  end;
  return null;
end $$;
revoke all on function public.fire_list_webhook() from public, anon, authenticated;

-- "heute faellig": nur unverschluesselte Listen, einmal am Tag (pg_cron)
create or replace function public.fire_due_webhooks() returns void
language plpgsql security definer set search_path = public as $$
declare w record; n int; today text := to_char(now() at time zone 'Europe/Berlin', 'YYYY-MM-DD');
begin
  for w in select h.list_id, h.url, l.columns from list_webhooks h join lists l on l.id = h.list_id
            where 'due' = any(h.events) and l.enc is null and h.due_sent is distinct from current_date loop
    begin
      select count(*) into n from tasks t where t.list_id = w.list_id and not t.done
         and exists (select 1 from jsonb_array_elements(coalesce(w.columns, '[]'::jsonb)) c where c->>'type' = 'due' and left(t.data->>(c->>'id'), 10) = today);
      if n > 0 then perform post_list_webhook(w.url, w.list_id, 'due', n); end if;
      update list_webhooks set due_sent = current_date where list_id = w.list_id;
    exception when others then null;
    end;
  end loop;
end $$;
revoke all on function public.fire_due_webhooks() from public, anon, authenticated;

do $$ begin
  create extension if not exists pg_cron;
  perform cron.schedule('tpc2do-due-webhooks', '0 6 * * *', 'select public.fire_due_webhooks()');
exception when others then raise notice 'pg_cron not available: the "due today" message stays off';
end $$;
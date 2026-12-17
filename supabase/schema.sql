-- Leman Brut : comptes, équipes et données partagées.
-- À exécuter une fois dans Supabase > SQL Editor > Run.

-- Nettoyage de l'ancienne table de test (première version, sans comptes), si elle existe.
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'lb_docs' and column_name = 'team')
     and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'lb_docs' and column_name = 'team_id') then
    drop table lb_docs;
  end if;
end $$;

create table if not exists profiles (
  id uuid primary key references auth.users on delete cascade,
  pseudo text not null,
  approved boolean not null default false,
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);
create unique index if not exists profiles_pseudo_uq on profiles (lower(pseudo));

create table if not exists teams (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_by uuid not null references profiles (id),
  created_at timestamptz not null default now()
);
create unique index if not exists teams_name_uq on teams (lower(name));

create table if not exists team_members (
  team_id uuid not null references teams (id) on delete cascade,
  user_id uuid not null references profiles (id) on delete cascade,
  role text not null default 'member' check (role in ('owner', 'captain', 'member')),
  status text not null default 'pending' check (status in ('pending', 'active')),
  primary key (team_id, user_id)
);

create table if not exists lb_docs (
  team_id uuid not null references teams (id) on delete cascade,
  k text not null,
  id text not null,
  body jsonb,
  u bigint not null,
  del boolean not null default false,
  primary key (team_id, k, id)
);

-- Fonctions d'aide (security definer : évitent les boucles de règles)
create or replace function is_admin() returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and is_admin and approved)
$$;
create or replace function is_approved() returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and approved)
$$;
create or replace function is_member(t uuid) returns boolean language sql stable security definer set search_path = public as $$
  select is_admin() or exists (select 1 from team_members where team_id = t and user_id = auth.uid() and status = 'active')
$$;
create or replace function can_manage(t uuid) returns boolean language sql stable security definer set search_path = public as $$
  select is_admin() or exists (select 1 from team_members where team_id = t and user_id = auth.uid() and status = 'active' and role in ('owner', 'captain'))
$$;
create or replace function is_owner(t uuid) returns boolean language sql stable security definer set search_path = public as $$
  select is_admin() or exists (select 1 from team_members where team_id = t and user_id = auth.uid() and status = 'active' and role = 'owner')
$$;
create or replace function shares_team(u uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from team_members a join team_members b on a.team_id = b.team_id
    where a.user_id = auth.uid() and a.status = 'active' and b.user_id = u)
$$;

-- Création automatique du profil (sans e-mail : seul le pseudo est stocké).
-- Pour désigner l'administrateur après sa première connexion :
--   update profiles set is_admin = true, approved = true where pseudo = 'SonPseudo';
create or replace function handle_new_user() returns trigger language plpgsql security definer set search_path = public as $$
declare p text;
begin
  p := left(coalesce(nullif(trim(new.raw_user_meta_data ->> 'pseudo'), ''), 'joueur-' || left(new.id::text, 8)), 30);
  if lower(p) = 'iscalis' then raise exception 'Ce pseudo est réservé'; end if;
  insert into profiles (id, pseudo, approved, is_admin) values (new.id, p, false, false);
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

-- Le créateur d'une équipe en devient automatiquement le responsable.
create or replace function handle_new_team() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into team_members (team_id, user_id, role, status) values (new.id, new.created_by, 'owner', 'active');
  return new;
end $$;
drop trigger if exists on_team_created on teams;
create trigger on_team_created after insert on teams for each row execute function handle_new_team();

-- Règles d'accès
alter table profiles enable row level security;
alter table teams enable row level security;
alter table team_members enable row level security;
alter table lb_docs enable row level security;

drop policy if exists p_sel on profiles;
create policy p_sel on profiles for select to authenticated using (id = auth.uid() or is_admin() or shares_team(id));
drop policy if exists p_upd on profiles;
create policy p_upd on profiles for update to authenticated using (is_admin()) with check (is_admin());

drop policy if exists t_sel on teams;
create policy t_sel on teams for select to authenticated using (is_approved());
drop policy if exists t_ins on teams;
create policy t_ins on teams for insert to authenticated with check (is_approved() and created_by = auth.uid());
drop policy if exists t_upd on teams;
create policy t_upd on teams for update to authenticated using (can_manage(id)) with check (can_manage(id));
drop policy if exists t_del on teams;
create policy t_del on teams for delete to authenticated using (is_owner(id));

drop policy if exists m_sel on team_members;
create policy m_sel on team_members for select to authenticated using (user_id = auth.uid() or is_member(team_id));
drop policy if exists m_ins on team_members;
create policy m_ins on team_members for insert to authenticated
  with check (is_admin() or (user_id = auth.uid() and role = 'member' and status = 'pending' and is_approved()));
drop policy if exists m_upd on team_members;
create policy m_upd on team_members for update to authenticated
  using (can_manage(team_id) and (role <> 'owner' or is_owner(team_id)))
  with check (can_manage(team_id) and (role <> 'owner' or is_owner(team_id)));
drop policy if exists m_del on team_members;
create policy m_del on team_members for delete to authenticated
  using (is_admin() or (user_id = auth.uid() and role <> 'owner') or (can_manage(team_id) and role <> 'owner'));

drop policy if exists d_sel on lb_docs;
-- Les listes personnelles (sans événement) ne sont visibles que par leur auteur et l'administrateur.
create policy d_sel on lb_docs for select to authenticated using (
  is_member(team_id) and (k <> 'list' or coalesce(body ->> 'eventId', '') <> '' or split_part(id, '.', 1) = auth.uid()::text or is_admin())
);
-- Qui peut écrire quoi : seuls les capitaines créent/modifient les événements ;
-- chaque joueur dépose sa propre liste (id « <son id>.xxx ») et note ses propres matchs (id « …|…|<son id> »).
create or replace function doc_ok(t uuid, kind text, did text) returns boolean language sql stable security definer set search_path = public as $$
  select is_member(t) and case kind
    when 'event' then can_manage(t)
    when 'list' then can_manage(t) or split_part(did, '.', 1) = auth.uid()::text
    when 'rate' then can_manage(t) or split_part(did, '|', 3) = auth.uid()::text
    else true end
$$;
drop policy if exists d_ins on lb_docs;
create policy d_ins on lb_docs for insert to authenticated with check (doc_ok(team_id, k, id));
drop policy if exists d_upd on lb_docs;
create policy d_upd on lb_docs for update to authenticated using (doc_ok(team_id, k, id)) with check (doc_ok(team_id, k, id));

-- Limites : 5 événements créés par compte, 5 listes personnelles (sans événement) par compte.
-- Le créateur d'un événement est enregistré par le serveur (champ « by »). L'administrateur n'a pas de limite.
create or replace function lb_docs_guard() returns trigger language plpgsql security definer set search_path = public as $$
declare old_body jsonb; existed boolean := false; n int; me text := auth.uid()::text;
begin
  if auth.uid() is null or is_admin() then return new; end if;
  select body, true into old_body, existed from lb_docs where team_id = new.team_id and k = new.k and id = new.id;
  existed := coalesce(existed, false);
  if new.k = 'event' and new.del is not true then
    if existed then
      new.body := jsonb_set(coalesce(new.body, '{}'::jsonb), '{by}', coalesce(old_body -> 'by', to_jsonb(me)));
    else
      select count(*) into n from lb_docs where k = 'event' and del = false and body ->> 'by' = me;
      if n >= 5 then raise exception 'Limite atteinte : 5 événements par compte'; end if;
      new.body := jsonb_set(coalesce(new.body, '{}'::jsonb), '{by}', to_jsonb(me));
    end if;
  elsif new.k = 'list' and new.del is not true and coalesce(new.body ->> 'eventId', '') = '' then
    if not (existed and coalesce(old_body ->> 'eventId', '') = '') then
      select count(*) into n from lb_docs where k = 'list' and del = false and split_part(id, '.', 1) = me and coalesce(body ->> 'eventId', '') = '';
      if n >= 5 then raise exception 'Limite atteinte : 5 listes personnelles'; end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists lb_docs_guard on lb_docs;
create trigger lb_docs_guard before insert or update on lb_docs for each row execute function lb_docs_guard();

-- Suppression automatique des événements 30 jours après leur date (avec leurs listes et notes).
-- Appelée par l'application à chaque ouverture ; vous pouvez aussi la planifier avec pg_cron.
create or replace function purge_old_events() returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  if auth.uid() is null then return 0; end if;
  for r in select team_id, id from lb_docs
           where k = 'event' and del = false and (body ->> 'date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' and (body ->> 'date')::date < current_date - 30 loop
    delete from lb_docs where team_id = r.team_id and (
      (k = 'event' and id = r.id) or (k = 'list' and body ->> 'eventId' = r.id) or (k = 'rate' and id like r.id || '|%'));
    n := n + 1;
  end loop;
  return n;
end $$;
grant execute on function purge_old_events() to authenticated;

-- Droits : uniquement les comptes connectés (les règles ci-dessus filtrent ensuite ligne par ligne)
revoke all on profiles, teams, team_members, lb_docs from anon;
grant usage on schema public to authenticated;
grant select, insert, update, delete on profiles, teams, team_members, lb_docs to authenticated;
grant execute on function is_admin(), is_approved(), is_member(uuid), can_manage(uuid), is_owner(uuid), shares_team(uuid), doc_ok(uuid, text, text) to authenticated;

-- Changer son pseudo (le compte administrateur garde « Iscalis »).
create or replace function set_pseudo(new_pseudo text) returns void language plpgsql security definer set search_path = public as $$
declare p text := left(trim(coalesce(new_pseudo, '')), 30);
begin
  if auth.uid() is null then raise exception 'Non connecté'; end if;
  if is_admin() then raise exception 'Le pseudo de l''administrateur ne peut pas être modifié'; end if;
  if length(p) < 2 then raise exception 'Pseudo trop court (2 caractères minimum)'; end if;
  if lower(p) = 'iscalis' then raise exception 'Ce pseudo est réservé'; end if;
  if exists (select 1 from profiles where lower(pseudo) = lower(p) and id <> auth.uid()) then raise exception 'Ce pseudo est déjà pris'; end if;
  update profiles set pseudo = p where id = auth.uid();
end $$;
grant execute on function set_pseudo(text) to authenticated;

-- Comptes créés avant l'exécution de ce script : on leur crée leur profil maintenant.
insert into profiles (id, pseudo, approved, is_admin)
select u.id, left(coalesce(nullif(trim(u.raw_user_meta_data ->> 'pseudo'), ''), 'joueur-' || left(u.id::text, 8)), 30), false, false
from auth.users u
where not exists (select 1 from profiles p where p.id = u.id)
on conflict do nothing;

-- Garde-fous de forme (anti-injection, anti-abus) : s'appliquent aux nouvelles écritures.
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'lb_docs_safe') then
    alter table lb_docs add constraint lb_docs_safe check (
      k in ('event', 'list', 'rate', 'note', 'players')
      and id ~ '^[A-Za-z0-9_.|:-]{1,120}$'
      and octet_length(body::text) < 200000
    ) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'teams_name_safe') then
    alter table teams add constraint teams_name_safe check (char_length(name) between 2 and 40) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'profiles_pseudo_safe') then
    alter table profiles add constraint profiles_pseudo_safe check (char_length(pseudo) between 1 and 30) not valid;
  end if;
end $$;

-- Ensuite, exécuter supabase/securite.sql (droits au plus juste, double authentification).
notify pgrst, 'reload schema';

-- Keep-alive : appelée chaque jour par .github/workflows/keep-alive.yml
-- pour éviter la mise en pause du projet gratuit. Elle écrit dans une table
-- d'une seule ligne (heure + compteur, aucune donnée perso) : un simple
-- select now() ne comptait pas assez comme activité pour Supabase.
create table if not exists public.keep_alive (
  id int primary key default 1 check (id = 1),
  pinged_at timestamptz not null default now(),
  pings bigint not null default 0
);
insert into public.keep_alive (id) values (1) on conflict (id) do nothing;
alter table public.keep_alive enable row level security;
revoke all on table public.keep_alive from anon, authenticated;

create or replace function public.keep_alive()
returns timestamptz
language sql
volatile
security definer
set search_path = ''
as $$
  update public.keep_alive
     set pinged_at = now(), pings = pings + 1
   where id = 1
  returning pinged_at
$$;
revoke all on function public.keep_alive() from public;
grant execute on function public.keep_alive() to anon, authenticated;

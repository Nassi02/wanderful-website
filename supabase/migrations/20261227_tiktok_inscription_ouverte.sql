-- Inscription ouverte, limitée à TikTok : chaque entreprise a son propre espace isolé.
-- L'agence ne voit pas et ne gère pas ces espaces. À appliquer à la mise en ligne.
alter table public.clients add column if not exists self_serve boolean not null default false;
alter table public.clients add column if not exists self_owner uuid unique references auth.users(id) on delete set null;

create or replace function public.is_self_client(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select self_serve from clients where id = cid), false) $$;
revoke all on function public.is_self_client(uuid) from public, anon;
grant execute on function public.is_self_client(uuid) to authenticated;

-- L'agence ne voit ni ne modifie les espaces ouverts en libre-service
drop policy if exists wf_self_hidden on public.clients;
create policy wf_self_hidden on public.clients as restrictive for all to authenticated
  using (not self_serve or id = my_client_id()) with check (not self_serve);
drop policy if exists wf_self_hidden on public.content_items;
create policy wf_self_hidden on public.content_items as restrictive for all to authenticated
  using (not is_self_client(client_id) or client_id = my_client_id())
  with check (not is_self_client(client_id) or client_id = my_client_id());

-- Un utilisateur sans espace peut être rattaché une seule fois, uniquement à l'espace qu'il vient d'ouvrir
create or replace function public.profiles_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_agency()
     and (new.role is distinct from old.role or new.id is distinct from old.id
       or (new.client_id is distinct from old.client_id
           and not (old.client_id is null and exists (select 1 from clients c where c.id = new.client_id and c.self_serve and c.self_owner = auth.uid())))) then
    raise exception 'Modification non autorisée';
  end if;
  return new;
end $$;

-- Le service Cloudflare demande ici si l'utilisateur peut déposer ce fichier
create or replace function public.media_put_ok(p_path text) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when auth.uid() is null then false
    when is_agency() then not exists (select 1 from clients where id::text = split_part(p_path, '/', 1) and self_serve)
    when my_client_id() is null or split_part(p_path, '/', 1) <> my_client_id()::text then false
    when not is_self_client(my_client_id()) then true
    else exists (select 1 from content_items i where i.client_id = my_client_id() and i.tt_state is null
      and p_path in (i.client_id || '/' || i.id || '.mp4', i.client_id || '/' || i.id || '.mov', i.client_id || '/' || i.id || '.mp4.thumb.jpg', i.client_id || '/' || i.id || '.mov.thumb.jpg'))
  end $$;
revoke all on function public.media_put_ok(text) from public, anon;
grant execute on function public.media_put_ok(text) to authenticated;

-- Effacement d'un fichier chez Cloudflare : uniquement dans un espace en libre-service, avec un ticket à usage unique
create table if not exists public.media_trash (path text primary key, ticket uuid not null default gen_random_uuid(), created_at timestamptz not null default now());
alter table public.media_trash enable row level security;
revoke all on public.media_trash from anon, authenticated;
create or replace function public.media_effacer(p_path text) returns void
language plpgsql security definer set search_path = public as $$
declare t uuid;
begin
  if p_path !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(mp4|mov)$' or not exists (select 1 from clients where id::text = split_part(p_path, '/', 1) and self_serve) then raise exception 'Fichier protégé'; end if;
  insert into media_trash (path) values (p_path) on conflict (path) do update set path = excluded.path returning ticket into t;
  perform net.http_delete(url := 'https://wanderful-medias.marketingwanderful.workers.dev/storage/v1/object/public/content/' || p_path, headers := jsonb_build_object('x-ticket', t), timeout_milliseconds := 20000);
end $$;
revoke all on function public.media_effacer(text) from public, anon, authenticated;
grant execute on function public.media_effacer(text) to service_role;
create or replace function public.media_ticket(p_path text, p_ticket uuid, p_fini boolean) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if p_fini then delete from media_trash where path = p_path and ticket = p_ticket; return found; end if;
  return exists (select 1 from media_trash where path = p_path and ticket = p_ticket);
end $$;
revoke all on function public.media_ticket(text, uuid, boolean) from public;
grant execute on function public.media_ticket(text, uuid, boolean) to anon, authenticated;

-- Un espace en libre-service ne modifie que le texte, les réglages, la date et sa propre vidéo (jamais l'état d'une publication)
create or replace function public.content_self_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare libre text[] := array['title', 'caption', 'brief', 'media_url', 'media_type', 'scheduled_at'];
begin
  if auth.uid() is null or not is_self_client(old.client_id) then return new; end if;
  if to_jsonb(new) - libre is distinct from to_jsonb(old) - libre then raise exception 'Modification non autorisée'; end if;
  if new.media_url is distinct from old.media_url and new.media_url is not null
     and split_part(new.media_url, '?', 1) not in (select 'https://wanderful-medias.marketingwanderful.workers.dev/storage/v1/object/public/content/' || old.client_id || '/' || old.id || e from unnest(array['.mp4', '.mov']) e) then
    raise exception 'Vidéo à déposer dans votre espace'; end if;
  return new;
end $$;
drop trigger if exists content_self_guard on public.content_items;
create trigger content_self_guard before update on public.content_items for each row execute function public.content_self_guard();

-- Ménage, chaque heure : une vidéo oubliée est effacée après 7 jours ; un effacement resté sans réponse est relancé
create or replace function public.tt_self_menage() returns void
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in delete from content_items i using clients c where c.id = i.client_id and c.self_serve and i.created_at < now() - interval '7 days'
      and i.tt_state is distinct from 'published' and i.tt_state is distinct from 'processing' returning i.id, i.client_id loop
    perform media_effacer(r.client_id || '/' || r.id || '.mp4'), media_effacer(r.client_id || '/' || r.id || '.mov');
  end loop;
  for r in select t.path from media_trash t where t.created_at < now() - interval '15 minutes' limit 50 loop perform media_effacer(r.path); end loop;
end $$;
revoke all on function public.tt_self_menage() from public, anon, authenticated;
select cron.schedule('wf-tt-menage', '25 * * * *', 'select public.tt_self_menage()');

create or replace function public.tt_open_space(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare u uuid := auth.uid(); cid uuid; n text := btrim(coalesce(p_name, '')); mail text;
begin
  if u is null then raise exception 'Connexion requise'; end if;
  select email into mail from auth.users where id = u and email_confirmed_at is not null;
  if mail is null then raise exception 'Confirmez d''abord votre adresse e-mail'; end if;
  if char_length(n) not between 2 and 80 then raise exception 'Nom de l''entreprise : entre 2 et 80 caractères'; end if;
  if not exists (select 1 from profiles where id = u and role = 'client' and client_id is null) then raise exception 'Ce compte a déjà un espace'; end if;
  if exists (select 1 from clients where lower(invite_email) = lower(mail)) then raise exception 'Un espace vous attend déjà chez Wanderful : écrivez à hello@wanderful-marketing.com'; end if;
  insert into clients (name, plan, status, initials, unlocked, self_serve, self_owner)
  values (n, 'TikTok', 'Actif', upper(left(n, 2)), '[]'::jsonb, true, u) returning id into cid;
  update profiles set client_id = cid where id = u;
  return cid;
end $$;

create or replace function public.tt_self_add(p_title text) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid := my_client_id(); i uuid;
begin
  if cid is null or not is_self_client(cid) then raise exception 'Accès refusé'; end if;
  if char_length(btrim(coalesce(p_title, ''))) not between 1 and 120 then raise exception 'Titre : entre 1 et 120 caractères'; end if;
  perform pg_advisory_xact_lock(hashtext('tt_self_add'));
  if exists (select 1 from content_items where client_id = cid and tt_state is distinct from 'published') then raise exception 'Une seule vidéo à la fois : publiez ou supprimez celle qui attend pour en ajouter une autre'; end if;
  -- Hébergement gratuit : 80 vidéos de 50 Mo au plus en même temps (4 Go sur les 10 Go gratuits de Cloudflare)
  if (select count(*) from content_items i join clients c on c.id = i.client_id where c.self_serve and i.tt_state is distinct from 'published') >= 80 then
    raise exception 'Trop de vidéos sont en attente pour le moment : réessayez dans quelques heures'; end if;
  insert into content_items (client_id, platform, type, title, status, brief)
  values (cid, 'tiktok', 'Reel', btrim(p_title), 'approved', '{"nets":["tiktok"]}'::jsonb) returning id into i;
  return i;
end $$;

create or replace function public.tt_self_delete(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare cid uuid := my_client_id();
begin
  if cid is null or not is_self_client(cid) then raise exception 'Accès refusé'; end if;
  delete from content_items where id = p_id and client_id = cid and tt_state is distinct from 'processing';
  if found then perform media_effacer(cid || '/' || p_id || '.mp4'), media_effacer(cid || '/' || p_id || '.mov'); end if;
end $$;
revoke all on function public.tt_open_space(text), public.tt_self_add(text), public.tt_self_delete(uuid) from public, anon;
grant execute on function public.tt_open_space(text), public.tt_self_add(text), public.tt_self_delete(uuid) to authenticated;

-- Fichiers : rangés chez Cloudflare. Rien dans l'ancien rangement pour les espaces en libre-service
drop policy if exists content_self_only_video on storage.objects;
create policy content_self_only_video on storage.objects as restrictive for insert to authenticated
  with check (bucket_id <> 'content' or not is_self_client(my_client_id()));

-- Les alertes Telegram de l'agence ignorent les espaces en libre-service (l'agence ne voit pas leur contenu)
do $mig$ begin
  if to_regprocedure('public.tg_alerte_contenu()') is not null then
    execute replace(pg_get_functiondef('public.tg_alerte_contenu()'::regprocedure), E'    select regexp_replace(c.name',
      E'    if exists (select 1 from public.clients s where s.id = new.client_id and s.self_serve) then return null; end if;\n    select regexp_replace(c.name');
  end if;
  if to_regprocedure('public.tg_alerte_connexion()') is not null then
    execute replace(pg_get_functiondef('public.tg_alerte_connexion()'::regprocedure), 'if new.status = ''error'' and',
      'if not exists (select 1 from public.clients s where s.id = new.client_id and s.self_serve) and new.status = ''error'' and');
  end if;
end $mig$;

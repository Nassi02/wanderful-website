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
  if (select count(*) from content_items where client_id = cid and tt_state is distinct from 'published') >= 3 then raise exception '3 vidéos en attente au maximum : publiez-en ou supprimez-en une pour continuer'; end if;
  -- Hébergement gratuit : au plus 100 Mo pour l'ensemble des espaces en libre-service
  if (select coalesce(sum((o.metadata->>'size')::bigint), 0) from storage.objects o join clients c on c.id::text = split_part(o.name, '/', 1) where o.bucket_id = 'content' and c.self_serve) > 100 * 1048576 then
    raise exception 'L''espace est plein pour le moment : réessayez dans quelques heures'; end if;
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
end $$;
revoke all on function public.tt_open_space(text), public.tt_self_add(text), public.tt_self_delete(uuid) from public, anon;
grant execute on function public.tt_open_space(text), public.tt_self_add(text), public.tt_self_delete(uuid) to authenticated;

-- Fichiers : seulement une vidéo, et seulement pour une publication existante de son propre espace
drop policy if exists content_self_only_video on storage.objects;
create policy content_self_only_video on storage.objects as restrictive for insert to authenticated
  with check (bucket_id <> 'content' or not is_self_client(my_client_id())
    or (lower(name) ~ '\.(mp4|mov)$' and exists (select 1 from public.content_items c where c.client_id = my_client_id()
        and name = c.client_id::text || '/' || c.id::text || substring(name from '\.[A-Za-z0-9]+$'))));
drop policy if exists content_self_delete on storage.objects;
create policy content_self_delete on storage.objects for delete to authenticated
  using (bucket_id = 'content' and is_self_client(my_client_id()) and (storage.foldername(name))[1] = my_client_id()::text);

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

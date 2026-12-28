-- Instagram et Facebook : une entreprise peut relier et gérer ses propres comptes, seulement si son projet a « meta_self ».
-- Désactivé partout au départ : rien ne change pour les clients existants.
alter table public.clients add column if not exists meta_self boolean not null default false;

create or replace function public.can_meta(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_agency() or coalesce(my_client_id() = cid and (select meta_self and not self_serve from clients where id = cid), false) $$;
revoke all on function public.can_meta(uuid) from public, anon;
grant execute on function public.can_meta(uuid) to authenticated;

do $mig$ declare f regprocedure; d text; begin
  foreach f in array array['public.ig_settings(uuid,boolean,text)'::regprocedure, 'public.ig_disconnect(uuid)', 'public.fb_settings(uuid,boolean,text,text,boolean)', 'public.fb_disconnect(uuid)'] loop
    d := pg_get_functiondef(f);
    if position('can_meta(cid)' in d) = 0 then
      if position('if not is_agency() then' in d) = 0 then raise exception 'Fonction inattendue : %', f; end if;
      execute replace(d, 'if not is_agency() then', 'if not can_meta(cid) then');
    end if;
  end loop;
end $mig$;

-- Nouveau post créé par l'entreprise dans son propre projet
create or replace function public.meta_self_add(p_title text, p_caption text, p_nets text[]) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid := my_client_id(); i uuid;
begin
  if cid is null or is_agency() or not can_meta(cid) then raise exception 'Accès refusé'; end if;
  if char_length(btrim(coalesce(p_title, ''))) not between 1 and 120 then raise exception 'Titre : entre 1 et 120 caractères'; end if;
  if char_length(coalesce(p_caption, '')) > 2200 then raise exception 'Texte : 2 200 caractères au maximum'; end if;
  if coalesce(cardinality(p_nets), 0) = 0 or not p_nets <@ array['instagram', 'facebook'] then raise exception 'Choisissez Instagram, Facebook ou les deux'; end if;
  if (select count(*) from content_items where client_id = cid and created_at > now() - interval '1 day') >= 20 then raise exception '20 posts par jour au maximum'; end if;
  insert into content_items (client_id, platform, type, title, caption, status, brief)
  values (cid, p_nets[1], 'Post', btrim(p_title), p_caption, 'approved', jsonb_build_object('nets', to_jsonb(p_nets), 'fb_off', not ('facebook' = any(p_nets)))) returning id into i;
  return i;
end $$;
revoke all on function public.meta_self_add(text, text, text[]) from public, anon;
grant execute on function public.meta_self_add(text, text, text[]) to authenticated;

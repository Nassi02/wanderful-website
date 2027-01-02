-- Un email à hello@ à chaque inscription gratuite (espace TikTok). Passe par le formulaire Formspree du site.
-- 15 emails par mois au plus, pour ne jamais bloquer le formulaire de contact. Une alerte en échec ne bloque jamais une inscription.
-- Retour en arrière : drop trigger clients_alerte_inscription on public.clients;
create table if not exists public.inscriptions_alertes (
  id bigint generated always as identity primary key,
  client_id uuid,
  cree_le timestamptz not null default now(),
  requete bigint
);
alter table public.inscriptions_alertes enable row level security;
revoke all on public.inscriptions_alertes from anon, authenticated;

create or replace function public.alerte_inscription_envoi(p_nom text, p_reste int) returns bigint
language sql security definer set search_path = public as $$
  select net.http_post(
    url := 'https://formspree.io/f/mgaydzzq',
    headers := '{"Content-Type":"application/json","Accept":"application/json"}'::jsonb,
    body := jsonb_build_object(
      '_subject', 'Nouvelle inscription gratuite : ' || p_nom,
      'email', 'hello@wanderful-marketing.com',
      'sujet', 'Nouvelle inscription sur « Publier sur TikTok »',
      'message', 'L''entreprise « ' || p_nom || ' » vient de créer un espace gratuit le '
        || to_char(now() at time zone 'Europe/Zurich', 'DD.MM.YYYY à HH24:MI') || '.'
        || case when p_reste <= 0 then ' C''est la 15e alerte du mois : les suivantes ne seront pas envoyées avant le mois prochain.' else '' end
    )) $$;
revoke all on function public.alerte_inscription_envoi(text, int) from public, anon, authenticated;

create or replace function public.alerte_inscription() returns trigger
language plpgsql security definer set search_path = public as $$
declare n int; r bigint;
begin
  if not coalesce(new.self_serve, false) then return new; end if;
  begin
    select count(*) into n from inscriptions_alertes where requete is not null and cree_le >= date_trunc('month', now());
    if n < 15 then r := alerte_inscription_envoi(new.name, 14 - n); end if;
    insert into inscriptions_alertes (client_id, requete) values (new.id, r);
  exception when others then raise warning 'alerte inscription : %', sqlerrm;
  end;
  return new;
end $$;
revoke all on function public.alerte_inscription() from public, anon, authenticated;

drop trigger if exists clients_alerte_inscription on public.clients;
create trigger clients_alerte_inscription after insert on public.clients
  for each row execute function public.alerte_inscription();

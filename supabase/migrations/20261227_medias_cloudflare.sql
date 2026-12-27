-- Fichiers des posts rangés chez Cloudflare (voir cloudflare/wanderful-medias.js). Alerte Telegram au-delà de 8 Go. Déjà appliqué le 27.12.2026.
create or replace function public.tg_alerte_medias() returns void language sql security definer set search_path to '' as $f$
  insert into public.tg_alerts(cle, texte)
  select 'medias:' || to_char(now() at time zone 'Europe/Zurich','YYYY-MM'),
  E'⚠️ Le rangement gratuit de tes vidéos (Cloudflare) est bientôt plein : plus de 8 gigas sur 10.\nRien ne te sera facturé : les nouveaux fichiers seront bloqués à 9 gigas.\nOuvre Claude pour faire de la place ou décider de la suite.'
  where auth.uid() is not null
  on conflict (cle) do nothing;
$f$;
revoke all on function public.tg_alerte_medias() from public, anon;
grant execute on function public.tg_alerte_medias() to authenticated;

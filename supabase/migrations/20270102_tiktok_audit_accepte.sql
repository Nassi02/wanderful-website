-- TikTok a validé l'app (Direct Post) le 31.12.2026 : visibilité publique permise, aussi pour les futures connexions
-- Retour en arrière : set default false ; update public.tt_connections set audited = false;
alter table public.tt_connections alter column audited set default true;
update public.tt_connections set audited = true where not audited;

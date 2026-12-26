-- TikTok : le client gère lui-même la connexion de son propre projet (réglages, déconnexion). À appliquer à la mise en ligne.
create or replace function public.tt_settings(cid uuid, enabled boolean, dtime text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (is_agency() or coalesce(my_client_id() = cid, false)) then raise exception 'Accès refusé'; end if;
  update tt_connections set
    publish_enabled = coalesce(enabled, publish_enabled),
    enabled_at = case when enabled is true and not publish_enabled then now() when enabled is false then null else enabled_at end,
    default_time = coalesce(dtime, default_time),
    updated_at = now()
  where client_id = cid;
end $$;
revoke all on function public.tt_settings(uuid, boolean, text) from public, anon;
grant execute on function public.tt_settings(uuid, boolean, text) to authenticated;

create or replace function public.tt_disconnect(cid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (is_agency() or coalesce(my_client_id() = cid, false)) then raise exception 'Accès refusé'; end if;
  delete from tt_connections where client_id = cid;
  update social_accounts set connected = false, auto = false where client_id = cid and platform = 'tiktok';
end $$;
revoke all on function public.tt_disconnect(uuid) from public, anon;
grant execute on function public.tt_disconnect(uuid) to authenticated;

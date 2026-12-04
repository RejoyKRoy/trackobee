-- Trackobee v22: lock local overrides. Every data stream is still switched off centrally with tb_set_log_policy (v15); this adds
-- the other direction: tb_orgs.lock_logs, when the admin turns it on, tells every agent in the workspace to ignore its own
-- ~/.trackobee/logs.json and --enable/--disable (ignored by the agent itself, see agent 5.1 / logs_locked()), so a person using a
-- computer cannot turn a stream back on or off locally. The admin / MDM policy in org.json keeps applying either way; this only
-- removes the *local* override. For intended use: company-owned, company-managed computers where local overrides should not be
-- able to defeat a workspace's monitoring policy. Idempotent.
alter table public.tb_orgs add column if not exists lock_logs boolean not null default false;

create or replace function public.tb_set_lock_logs(p_lock boolean) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if tb_me_role() is distinct from 'admin' then raise exception 'forbidden'; end if;
  update tb_orgs set lock_logs = coalesce(p_lock, false) where id = tb_me_org();
  return coalesce(p_lock, false);
end $$;

-- carries lock_logs alongside the existing "logs" / "capture" fields in every heartbeat response
create or replace function public.tb_ingest_heartbeat(
  p_agent_token text, p_host text, p_ip text, p_os_user text, p_state text, p_idle int,
  p_token text default null, p_events jsonb default '[]',
  p_app text default null, p_sys jsonb default null, p_telemetry jsonb default null, p_location jsonb default null, p_title text default null, p_site text default null, p_acct text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; v_pol jsonb; v_org uuid; v_lic jsonb; v_cap jsonb; v_cp jsonb; v_lock boolean;
begin
  begin
    select o.id into v_org from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token;
    if v_org is not null then
      v_lic := tb_license_allows(v_org, p_host);
      if (v_lic->>'allowed') = 'false' then return jsonb_build_object('ok', false, 'license', v_lic->>'reason'); end if;
    end if;
  exception when others then null;
  end;
  r := tb_ingest_heartbeat_core(p_agent_token, p_host, p_ip, p_os_user, p_state, p_idle, p_token, p_events, p_app, p_sys, p_telemetry, p_location, p_title, p_site, p_acct);
  if r->>'ok' = 'true' then
    select o.log_policy, o.capture_policy, o.lock_logs into v_pol, v_cp, v_lock from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token;
    r := r || jsonb_build_object('logs', coalesce(v_pol, '{}'::jsonb), 'lock_logs', coalesce(v_lock, false));
    begin
      with u as (
        update tb_captures c set status = 'sent'
        where c.org_id = v_org and c.host = p_host and c.status = 'pending' and c.requested_at > extract(epoch from now())::bigint - 600
          and coalesce((v_cp->>c.kind)::boolean, false)
        returning c.id, c.kind)
      select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind)), '[]'::jsonb) into v_cap from u;
      -- requests the policy no longer allows are failed instead of left waiting
      update tb_captures c set status = 'failed', done_at = extract(epoch from now())::bigint, error = 'turned off by the workspace admin'
        where c.org_id = v_org and c.host = p_host and c.status = 'pending' and not coalesce((v_cp->>c.kind)::boolean, false);
      if jsonb_array_length(v_cap) > 0 then r := r || jsonb_build_object('capture', v_cap); end if;
    exception when others then null;
    end;
  end if;
  return r;
end $$;

revoke all on function public.tb_set_lock_logs(boolean),
  public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text) from public, anon, authenticated;
grant execute on function public.tb_set_lock_logs(boolean) to authenticated;
grant execute on function public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text) to anon, authenticated;

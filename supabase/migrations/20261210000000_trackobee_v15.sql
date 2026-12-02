-- Trackobee v15: admin-controlled data collection. Each log stream the agent reports (sessions, website, app, title, site, account,
-- telemetry, inventory, location) can be switched off for the whole workspace. The policy is stored on tb_orgs.log_policy
-- (missing key = on) and returned in every heartbeat response as "logs"; the agent then stops collecting/sending that stream.
-- tb_ingest_heartbeat is wrapped, not rewritten: the v11 body becomes tb_ingest_heartbeat_core, so pairing logic is unchanged.
alter table public.tb_orgs add column if not exists log_policy jsonb not null default '{}'::jsonb;

do $$ begin
  if to_regprocedure('public.tb_ingest_heartbeat_core(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text)') is null then
    alter function public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text)
      rename to tb_ingest_heartbeat_core;
  end if;
end $$;

create or replace function public.tb_ingest_heartbeat(
  p_agent_token text, p_host text, p_ip text, p_os_user text, p_state text, p_idle int,
  p_token text default null, p_events jsonb default '[]',
  p_app text default null, p_sys jsonb default null, p_telemetry jsonb default null, p_location jsonb default null, p_title text default null, p_site text default null, p_acct text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; v_pol jsonb;
begin
  r := tb_ingest_heartbeat_core(p_agent_token, p_host, p_ip, p_os_user, p_state, p_idle, p_token, p_events, p_app, p_sys, p_telemetry, p_location, p_title, p_site, p_acct);
  if r->>'ok' = 'true' then
    select o.log_policy into v_pol from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token;
    r := r || jsonb_build_object('logs', coalesce(v_pol, '{}'::jsonb));
  end if;
  return r;
end $$;

-- ============================================================ admin: change the policy
create or replace function public.tb_set_log_policy(p_policy jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_keys text[] := array['sessions','website','app','title','site','account','telemetry','inventory','location']; k text; v_new jsonb := '{}'::jsonb;
begin
  if tb_me_role() is distinct from 'admin' then raise exception 'forbidden'; end if;
  if jsonb_typeof(p_policy) is distinct from 'object' then raise exception 'invalid policy'; end if;
  foreach k in array v_keys loop
    if p_policy ? k then
      if jsonb_typeof(p_policy->k) is distinct from 'boolean' then raise exception 'invalid value for %', k; end if;
      v_new := v_new || jsonb_build_object(k, p_policy->k);
    end if;
  end loop;
  update tb_orgs set log_policy = v_new where id = tb_me_org();
  return v_new;
end $$;

revoke all on function public.tb_ingest_heartbeat_core(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text),
  public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text),
  public.tb_set_log_policy(jsonb) from public, anon, authenticated;
grant execute on function public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text) to anon, authenticated;
grant execute on function public.tb_set_log_policy(jsonb) to authenticated;

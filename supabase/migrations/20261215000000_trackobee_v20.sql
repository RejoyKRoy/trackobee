-- Trackobee v20: licensing. A workspace is on one of three plans:
--   trial      10 days from creation, all features, then agent reporting pauses until it is licensed
--   per_pc     a one-time licence per computer: at most license_seats computers may report
--   unlimited  no limit
-- The platform owner sets the plan in the owner console (licences are sold off-platform, for example over WhatsApp).
-- * Workspaces that exist when this migration runs are grandfathered as 'unlimited', so nothing changes for them.
-- * Workspaces created afterwards start as 'trial' (tb_orgs.license_plan / trial_ends_at defaults).
-- * Enforcement is in the heartbeat path only. It is fail-open: if the check itself ever errors, the heartbeat is accepted.
-- * A computer "uses a seat" when it reported in the last 30 days, so a retired PC frees its seat by itself.
-- * An expired trial pauses ingestion only. Admins can still sign in, read existing data and export it.
-- Idempotent.

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'tb_orgs' and column_name = 'license_plan') then
    alter table public.tb_orgs add column license_plan text not null default 'unlimited';      -- existing rows: grandfathered
    alter table public.tb_orgs alter column license_plan set default 'trial';                  -- new rows: trial
    alter table public.tb_orgs add column license_seats int;
    alter table public.tb_orgs add column trial_ends_at timestamptz default (now() + interval '10 days');
    update public.tb_orgs set trial_ends_at = null;                                             -- grandfathered rows have no trial clock
    alter table public.tb_orgs add column license_note text;
    alter table public.tb_orgs add column license_updated_at timestamptz;
    update public.tb_orgs set license_note = 'Existing workspace (grandfathered)', license_updated_at = now();
    alter table public.tb_orgs add constraint tb_orgs_license_plan_chk check (license_plan in ('trial', 'per_pc', 'unlimited'));
    alter table public.tb_orgs add constraint tb_orgs_license_seats_chk check (license_seats is null or license_seats between 1 and 100000);
  end if;
end $$;

-- ============================================================ state of one workspace
create or replace function public.tb_license_state(p_org uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o tb_orgs%rowtype; v_used int; v_state text; v_now timestamptz := now();
begin
  select * into o from tb_orgs where id = p_org;
  if not found then return null; end if;
  select count(*) into v_used from tb_devices d where d.org_id = p_org and d.updated_at >= extract(epoch from v_now)::bigint - 30 * 86400;
  v_state := case o.license_plan
    when 'unlimited' then 'licensed'
    when 'per_pc' then case when v_used >= coalesce(o.license_seats, 0) then 'seats_full' else 'licensed' end
    else case when o.trial_ends_at is null or o.trial_ends_at > v_now then 'trial' else 'expired' end end;
  return jsonb_build_object(
    'plan', o.license_plan, 'state', v_state, 'seats', o.license_seats, 'seats_used', v_used, 'note', o.license_note,
    'trial_ends', case when o.license_plan = 'trial' then extract(epoch from o.trial_ends_at)::bigint end,
    'days_left', case when o.license_plan = 'trial' and o.trial_ends_at is not null then greatest(0, ceil(extract(epoch from (o.trial_ends_at - v_now)) / 86400))::int end);
end $$;

-- ============================================================ may this computer report?
create or replace function public.tb_license_allows(p_org uuid, p_host text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare o tb_orgs%rowtype; v_now bigint := extract(epoch from now())::bigint; v_used int;
begin
  select * into o from tb_orgs where id = p_org;
  if not found or o.license_plan = 'unlimited' then return jsonb_build_object('allowed', true); end if;
  if o.license_plan = 'trial' then
    if o.trial_ends_at is null or o.trial_ends_at > now() then return jsonb_build_object('allowed', true); end if;
    return jsonb_build_object('allowed', false, 'reason', 'trial_expired');
  end if;
  -- per_pc: a computer that already holds a seat (reported in the last 30 days) always continues
  if exists (select 1 from tb_devices d where d.org_id = p_org and d.host = p_host and d.updated_at >= v_now - 30 * 86400) then
    return jsonb_build_object('allowed', true);
  end if;
  select count(*) into v_used from tb_devices d where d.org_id = p_org and d.updated_at >= v_now - 30 * 86400;
  if v_used < coalesce(o.license_seats, 0) then return jsonb_build_object('allowed', true); end if;
  return jsonb_build_object('allowed', false, 'reason', 'seat_limit');
end $$;

-- ============================================================ heartbeat: check the licence first (fail-open)
-- Same signature as v15; every heartbeat (including the device_id overload from v16) goes through here.
create or replace function public.tb_ingest_heartbeat(
  p_agent_token text, p_host text, p_ip text, p_os_user text, p_state text, p_idle int,
  p_token text default null, p_events jsonb default '[]',
  p_app text default null, p_sys jsonb default null, p_telemetry jsonb default null, p_location jsonb default null, p_title text default null, p_site text default null, p_acct text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; v_pol jsonb; v_org uuid; v_lic jsonb;
begin
  begin
    select o.id into v_org from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token;
    if v_org is not null then
      v_lic := tb_license_allows(v_org, p_host);
      if (v_lic->>'allowed') = 'false' then return jsonb_build_object('ok', false, 'license', v_lic->>'reason'); end if;
    end if;
  exception when others then null;                    -- never lose data because of a licensing bug
  end;
  r := tb_ingest_heartbeat_core(p_agent_token, p_host, p_ip, p_os_user, p_state, p_idle, p_token, p_events, p_app, p_sys, p_telemetry, p_location, p_title, p_site, p_acct);
  if r->>'ok' = 'true' then
    select o.log_policy into v_pol from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token;
    r := r || jsonb_build_object('logs', coalesce(v_pol, '{}'::jsonb));
  end if;
  return r;
end $$;

-- ============================================================ dashboard: my workspace's licence
create or replace function public.tb_license_status() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if tb_me_org() is null then return null; end if;
  return tb_license_state(tb_me_org());
end $$;

-- ============================================================ owner: set a workspace's licence
create or replace function public.tb_owner_set_license(p_org uuid, p_plan text, p_seats int default null, p_trial_days int default null, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o tb_orgs%rowtype;
begin
  if tb_me_role() is distinct from 'owner' then raise exception 'forbidden'; end if;
  if p_plan is null or p_plan not in ('trial', 'per_pc', 'unlimited') then raise exception 'plan must be trial, per_pc or unlimited'; end if;
  if p_plan = 'per_pc' and (p_seats is null or p_seats < 1 or p_seats > 100000) then raise exception 'enter the number of licensed PCs (1 or more)'; end if;
  if p_trial_days is not null and (p_trial_days < 0 or p_trial_days > 3650) then raise exception 'trial days must be between 0 and 3650'; end if;
  select * into o from tb_orgs where id = p_org;
  if not found then raise exception 'workspace not found'; end if;
  update tb_orgs set
    license_plan = p_plan,
    license_seats = case when p_plan = 'per_pc' then p_seats else null end,
    trial_ends_at = case
      when p_plan <> 'trial' then trial_ends_at
      when p_trial_days is not null then greatest(now(), coalesce(trial_ends_at, now())) + make_interval(days => p_trial_days)      -- extend
      when trial_ends_at is null then now() + interval '10 days'
      else trial_ends_at end,
    license_note = left(btrim(coalesce(p_note, '')), 200),
    license_updated_at = now()
  where id = p_org;
  return tb_license_state(p_org);
end $$;

-- ============================================================ owner console: licence columns
create or replace function public.tb_owner_summary() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if tb_me_role() is distinct from 'owner' then raise exception 'forbidden'; end if;
  return jsonb_build_object(
    'settings', coalesce((select jsonb_object_agg(key, value) from tb_settings), '{}'),
    'requests', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'org', org_name, 'name', name, 'email', email,
                 'created', extract(epoch from created_at)::bigint) order by created_at) from tb_signup_requests), '[]'),
    'orgs', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, 'public_id', o.public_id, 'active', o.active,
                 'created', extract(epoch from o.created_at)::bigint,
                 'users', (select count(*) from tb_profiles p where p.org_id = o.id),
                 'machines_24h', (select count(distinct h.host) from tb_hb h where h.org_id = o.id and h.ts >= extract(epoch from now())::bigint - 86400),
                 'admin', coalesce((select p.email from tb_profiles p where p.org_id = o.id and p.role = 'admin' order by p.created_at limit 1), ''),
                 'license', tb_license_state(o.id))
                 order by o.created_at) from tb_orgs o), '[]'));
end $$;

revoke all on function public.tb_license_state(uuid), public.tb_license_allows(uuid, text), public.tb_owner_set_license(uuid, text, int, int, text),
  public.tb_license_status() from public, anon, authenticated;
grant execute on function public.tb_license_status() to authenticated;
grant execute on function public.tb_owner_set_license(uuid, text, int, int, text) to authenticated;

-- Trackobee v21: on-demand screenshot / camera capture, requested by an admin from the dashboard. Idempotent.
--   * OFF by default. The workspace admin switches each kind on under Settings (tb_orgs.capture_policy).
--   * Nothing is captured silently: the agent shows a notice on the employee's computer for every capture, and
--     every request (who, which computer, when, result) is kept in tb_captures.
--   * Images are small (the agent downsizes them) and kept for capture_retention_days (default 7, 1 to 30).
alter table public.tb_orgs add column if not exists capture_policy jsonb not null default '{}'::jsonb;            -- {"screenshot":bool,"camera":bool}
alter table public.tb_orgs add column if not exists capture_retention_days int not null default 7;

create table if not exists public.tb_captures (
  id bigint generated always as identity primary key,
  org_id uuid not null references public.tb_orgs(id) on delete cascade,
  host text not null,
  kind text not null check (kind in ('screenshot', 'camera')),
  requested_by text,
  requested_at bigint not null default extract(epoch from now())::bigint,
  status text not null default 'pending' check (status in ('pending', 'sent', 'done', 'failed')),
  done_at bigint,
  mime text,
  image text,                                   -- base64
  error text);
create index if not exists tb_captures_org on public.tb_captures(org_id, requested_at desc);
alter table public.tb_captures enable row level security;
revoke all on public.tb_captures from anon, authenticated;                  -- reached only through the functions below

-- admin / sub-admin: ask a computer for a screenshot or a camera photo
create or replace function public.tb_request_capture(p_host text, p_kind text) returns bigint
language plpgsql security definer set search_path = public as $$
declare v_org uuid := tb_me_org(); v_role text := tb_me_role(); v_pol jsonb; v_id bigint; v_who text;
begin
  if v_role is null or v_role not in ('admin', 'sub_admin') then raise exception 'forbidden'; end if;
  if p_kind not in ('screenshot', 'camera') then raise exception 'invalid kind'; end if;
  select capture_policy into v_pol from tb_orgs where id = v_org;
  if coalesce((v_pol->>p_kind)::boolean, false) is not true then raise exception '% capture is turned off for this workspace (Settings > On-demand capture)', p_kind; end if;
  if not exists (select 1 from tb_devices where org_id = v_org and host = p_host) then raise exception 'computer not found'; end if;
  if (select count(*) from tb_captures where org_id = v_org and host = p_host and status in ('pending', 'sent') and requested_at > extract(epoch from now())::bigint - 600) >= 3
    then raise exception 'too many requests waiting for this computer'; end if;
  select email into v_who from tb_profiles where user_id = auth.uid();
  insert into tb_captures(org_id, host, kind, requested_by) values (v_org, p_host, p_kind, v_who) returning id into v_id;
  return v_id;
end $$;

-- dashboard: list captures (no image data), newest first
create or replace function public.tb_list_captures(p_host text default null) returns table(
  id bigint, host text, kind text, requested_by text, requested_at bigint, status text, done_at bigint, error text)
language sql stable security definer set search_path = public as $$
  select c.id, c.host, c.kind, c.requested_by, c.requested_at,
         case when c.status in ('pending', 'sent') and c.requested_at < extract(epoch from now())::bigint - 600 then 'failed' else c.status end,
         c.done_at, case when c.status in ('pending', 'sent') and c.requested_at < extract(epoch from now())::bigint - 600 then 'no response (computer offline?)' else c.error end
  from tb_captures c
  where c.org_id = tb_me_org() and tb_me_role() in ('admin', 'sub_admin') and (p_host is null or c.host = p_host)
  order by c.id desc limit 100 $$;

create or replace function public.tb_get_capture(p_id bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', c.id, 'host', c.host, 'kind', c.kind, 'mime', c.mime, 'image', c.image, 'done_at', c.done_at, 'requested_by', c.requested_by)
  from tb_captures c where c.id = p_id and c.org_id = tb_me_org() and tb_me_role() in ('admin', 'sub_admin') $$;

create or replace function public.tb_delete_capture(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if tb_me_role() not in ('admin', 'sub_admin') then raise exception 'forbidden'; end if;
  delete from tb_captures where id = p_id and org_id = tb_me_org();
end $$;

-- admin only: which kinds are allowed, and how long images are kept
create or replace function public.tb_set_capture_policy(p_screenshot boolean, p_camera boolean, p_days int default null) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if tb_me_role() is distinct from 'admin' then raise exception 'forbidden'; end if;
  if p_days is not null and p_days not between 1 and 30 then raise exception 'retention must be 1 to 30 days'; end if;
  update tb_orgs set capture_policy = jsonb_build_object('screenshot', coalesce(p_screenshot, false), 'camera', coalesce(p_camera, false)),
    capture_retention_days = coalesce(p_days, capture_retention_days) where id = tb_me_org();
  return (select jsonb_build_object('policy', capture_policy, 'days', capture_retention_days) from tb_orgs where id = tb_me_org());
end $$;

-- agent: the agent submits the result (token-authenticated, like the heartbeat). Only a request that was handed to this
-- computer can be answered, and only once.
create or replace function public.tb_agent_capture_result(p_agent_token text, p_host text, p_id bigint, p_mime text default null, p_image text default null, p_error text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_org uuid; v_n int;
begin
  select o.id into v_org from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token and o.active;
  if v_org is null then return jsonb_build_object('ok', false); end if;
  if p_image is not null and (length(p_image) > 3000000 or p_mime not in ('image/jpeg', 'image/png')) then
    p_image := null; p_error := 'image rejected (too large or wrong type)';
  end if;
  update tb_captures set status = case when p_image is not null then 'done' else 'failed' end, done_at = extract(epoch from now())::bigint,
         mime = case when p_image is not null then p_mime end, image = p_image, error = left(p_error, 200)
    where id = p_id and org_id = v_org and status = 'sent';      -- host is not compared: the server may have mapped a repeated host name by device ID
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', v_n = 1);
end $$;

-- heartbeat wrapper (same signature as v20): additionally hands any waiting capture requests to the computer.
-- A request is delivered once ('pending' -> 'sent'); only kinds the workspace policy still allows are delivered.
create or replace function public.tb_ingest_heartbeat(
  p_agent_token text, p_host text, p_ip text, p_os_user text, p_state text, p_idle int,
  p_token text default null, p_events jsonb default '[]',
  p_app text default null, p_sys jsonb default null, p_telemetry jsonb default null, p_location jsonb default null, p_title text default null, p_site text default null, p_acct text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; v_pol jsonb; v_org uuid; v_lic jsonb; v_cap jsonb; v_cp jsonb;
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
    select o.log_policy, o.capture_policy into v_pol, v_cp from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token;
    r := r || jsonb_build_object('logs', coalesce(v_pol, '{}'::jsonb));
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

-- retention: purge old captures nightly alongside the other cleanup (best effort, needs pg_cron)
create or replace function public.tb_purge_captures() returns void
language sql security definer set search_path = public as $$
  delete from tb_captures c using tb_orgs o where o.id = c.org_id and c.requested_at < extract(epoch from now())::bigint - o.capture_retention_days * 86400 $$;
do $$ begin
  perform cron.schedule('tb-purge-captures', '15 3 * * *', 'select public.tb_purge_captures()');
exception when others then raise notice 'pg_cron not enabled: capture cleanup will not run automatically';
end $$;

revoke all on function public.tb_request_capture(text, text), public.tb_list_captures(text), public.tb_get_capture(bigint), public.tb_delete_capture(bigint),
  public.tb_set_capture_policy(boolean, boolean, int), public.tb_agent_capture_result(text, text, bigint, text, text, text), public.tb_purge_captures(),
  public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text) from public, anon, authenticated;
grant execute on function public.tb_request_capture(text, text), public.tb_list_captures(text), public.tb_get_capture(bigint), public.tb_delete_capture(bigint),
  public.tb_set_capture_policy(boolean, boolean, int) to authenticated;
grant execute on function public.tb_agent_capture_result(text, text, bigint, text, text, text) to anon, authenticated;
grant execute on function public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text) to anon, authenticated;

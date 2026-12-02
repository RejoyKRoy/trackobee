-- Trackobee v16: stable per-computer device_id, so computers that share a host name no longer merge into one row.
-- The agent sends p_device_id (SMBIOS UUID > serial > Linux machine-id > random saved ID) with each heartbeat. The server maps
-- (organization, device_id) -> a UNIQUE host label: the first computer keeps its host name, a later computer with the same host name
-- but a different device_id gets "<host>-<id suffix>". Everything already keyed on host (devices, heartbeats, events, pairings,
-- nicknames) keeps working unchanged. Agents without device_id behave exactly as before.
-- The website events API also accepts a device_id / serial number / hardware UUID in its "host" field for exact pairing.
create table if not exists public.tb_device_ids (
  org_id uuid not null references public.tb_orgs(id) on delete cascade,
  device_id text not null,
  host text not null,
  first_seen bigint not null,
  primary key (org_id, device_id),
  unique (org_id, host));
alter table public.tb_device_ids enable row level security;
revoke all on public.tb_device_ids from anon, authenticated;

create or replace function public.tb_resolve_host(p_org uuid, p_device_id text, p_host text) returns text
language plpgsql security definer set search_path = public as $$
declare v_host text; v_clean text := regexp_replace(p_device_id, '[^A-Za-z0-9]', '', 'g'); v_try text; v_len int;
begin
  select host into v_host from tb_device_ids where org_id = p_org and device_id = p_device_id;
  if v_host is not null then return v_host; end if;
  v_try := p_host;                                                     -- first computer to claim a name keeps it (incl. pre-v16 rows)
  for v_len in 0 .. 3 loop
    if v_len > 0 then v_try := left(p_host, 90) || '-' || right(v_clean, v_len * 4); end if;
    begin
      insert into tb_device_ids(org_id, device_id, host, first_seen) values (p_org, p_device_id, v_try, extract(epoch from now())::bigint);
      return v_try;
    exception when unique_violation then
      select host into v_host from tb_device_ids where org_id = p_org and device_id = p_device_id;   -- raced with ourselves
      if v_host is not null then return v_host; end if;
    end;
  end loop;
  return left(p_host, 80) || '-' || left(v_clean, 16);
end $$;

-- heartbeat with device_id (new 16-argument overload; the 15-argument one stays for agents < 4.8)
create or replace function public.tb_ingest_heartbeat(
  p_agent_token text, p_host text, p_ip text, p_os_user text, p_state text, p_idle int,
  p_token text, p_events jsonb,
  p_app text, p_sys jsonb, p_telemetry jsonb, p_location jsonb, p_title text, p_site text, p_acct text, p_device_id text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_org uuid; v_host text := p_host;
begin
  if nullif(btrim(coalesce(p_device_id, '')), '') is not null and length(p_device_id) <= 100 and p_host is not null and length(p_host) <= 100 then
    select o.id into v_org from tb_orgs o join tb_org_secrets s on s.org_id = o.id where s.agent_token = p_agent_token and o.active;
    if v_org is not null then v_host := tb_resolve_host(v_org, btrim(p_device_id), p_host); end if;
  end if;
  return tb_ingest_heartbeat(p_agent_token, v_host, p_ip, p_os_user, p_state, p_idle, p_token, p_events, p_app, p_sys, p_telemetry, p_location, p_title, p_site, p_acct);
end $$;

-- events API: "host" may be a host name, device_id, serial number, hardware UUID or Linux machine-id (matched case-insensitively, only if unique)
do $$ begin
  if to_regprocedure('public.tb_website_event_v14(text, text, text, text, text, bigint, text)') is null then
    alter function public.tb_website_event(text, text, text, text, text, bigint, text) rename to tb_website_event_v14;
  end if;
end $$;

create or replace function public.tb_website_event(p_api_key text, p_event text, p_user text, p_ip text,
                                                   p_host text default null, p_ts bigint default null, p_name text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_org uuid; v_host text := nullif(btrim(coalesce(p_host, '')), ''); v_n int; v_match text;
begin
  if v_host is not null then
    select s.org_id into v_org from tb_org_secrets s join tb_orgs o on o.id = s.org_id where s.api_key = p_api_key and o.active;
    if v_org is not null and not exists (select 1 from tb_devices d where d.org_id = v_org and d.host = v_host) then
      select count(*), min(x.host) into v_n, v_match from (
        select i.host from tb_device_ids i where i.org_id = v_org and lower(i.device_id) = lower(v_host)
        union
        select d.host from tb_devices d where d.org_id = v_org and lower(v_host) in
          (lower(coalesce(d.info->>'serial_number', '')), lower(coalesce(d.info->>'uuid', '')), lower(coalesce(d.info->>'machine_id', '')))) x;
      if v_n = 1 then v_host := v_match; end if;
    end if;
  end if;
  return tb_website_event_v14(p_api_key, p_event, p_user, p_ip, v_host, p_ts, p_name);
end $$;

revoke all on function public.tb_resolve_host(uuid, text, text),
  public.tb_website_event_v14(text, text, text, text, text, bigint, text),
  public.tb_website_event(text, text, text, text, text, bigint, text),
  public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text, text) from public, anon, authenticated;
grant execute on function public.tb_ingest_heartbeat(text, text, text, text, text, int, text, jsonb, text, jsonb, jsonb, jsonb, text, text, text, text) to anon, authenticated;
grant execute on function public.tb_website_event(text, text, text, text, text, bigint, text) to service_role;

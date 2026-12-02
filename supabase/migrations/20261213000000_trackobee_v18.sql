-- Trackobee v18: fix v16. The 7-argument tb_website_event had default values, so the original 6-argument call made inside
-- tb_website_event_v14 matched two functions ("function is not unique") and every events-API call failed. Recreate it without defaults;
-- callers (the tb-events function and the 8-argument wrapper) always pass every argument.
drop function if exists public.tb_website_event(text, text, text, text, text, bigint, text);
create function public.tb_website_event(p_api_key text, p_event text, p_user text, p_ip text,
                                        p_host text, p_ts bigint, p_name text) returns jsonb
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
revoke all on function public.tb_website_event(text, text, text, text, text, bigint, text) from public, anon, authenticated;
grant execute on function public.tb_website_event(text, text, text, text, text, bigint, text) to service_role;

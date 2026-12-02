-- Trackobee v17: pair a website login by public IP + private (LAN) IP. Several PCs behind one public IP are told apart by the LAN
-- address the agent reports. Adds an 8-argument tb_website_event(…, p_lan_ip) that wraps the v16 one: when no host is given and exactly
-- one active computer (heartbeat in the last 2 minutes) matches the public IP (if given) AND the LAN IP, that computer is used.
-- Zero or several matches fall back to the existing rules unchanged.
create or replace function public.tb_website_event(p_api_key text, p_event text, p_user text, p_ip text,
                                                   p_host text, p_ts bigint, p_name text, p_lan_ip text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_org uuid; v_now bigint := extract(epoch from now())::bigint; v_host text := nullif(btrim(coalesce(p_host, '')), '');
        v_lan text := nullif(btrim(coalesce(p_lan_ip, '')), ''); v_pub inet; v_n int := 0; v_match text; v_res jsonb; v_by_lan boolean := false;
begin
  if v_host is null and v_lan is not null and lower(coalesce(p_event, '')) in ('login') then
    begin v_pub := nullif(btrim(coalesce(p_ip, '')), '')::inet; exception when others then v_pub := null; end;
    begin perform v_lan::inet; exception when others then v_lan := null; end;
    select s.org_id into v_org from tb_org_secrets s join tb_orgs o on o.id = s.org_id where s.api_key = p_api_key and o.active;
    if v_org is not null and v_lan is not null then
      select count(*), min(x.host) into v_n, v_match from (
        select distinct on (h.host) h.host, h.ip, h.pub_ip from tb_hb h where h.org_id = v_org and h.ts > v_now - 120 order by h.host, h.id desc) x
       where x.ip is not null and x.ip = v_lan
         and (v_pub is null or (x.pub_ip is not null and x.pub_ip::inet = v_pub));
      if v_n = 1 then v_host := v_match; v_by_lan := true; end if;
    end if;
  end if;
  v_res := tb_website_event(p_api_key, p_event, p_user, p_ip, v_host, p_ts, p_name);
  if v_by_lan and coalesce((v_res->>'ok')::boolean, false) and (v_res->>'host') = v_host then
    update tb_ev set detail = 'paired by public + LAN IP'
      where id = (select max(e.id) from tb_ev e where e.org_id = v_org and e.source = 'api' and e.host = v_host and e.ts >= v_now - 5);
    v_res := v_res || jsonb_build_object('detail', 'paired by public + LAN IP');
  end if;
  return v_res;
end $$;
revoke all on function public.tb_website_event(text, text, text, text, text, bigint, text, text) from public, anon, authenticated;
grant execute on function public.tb_website_event(text, text, text, text, text, bigint, text, text) to service_role;

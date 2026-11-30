-- Trackobee v14: the website events API accepts an optional display name for the user (the website user is often just an email).
-- The name is stored in tb_people.name (what the dashboard shows). It only FILLS a missing name: a name an admin set with
-- "rename" is never overwritten by the website. Wraps tb_website_event, so pairing logic is unchanged. Idempotent.
create or replace function public.tb_website_event(p_api_key text, p_event text, p_user text, p_ip text,
                                                   p_host text, p_ts bigint, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_res jsonb; v_org uuid; v_user text := btrim(coalesce(p_user, '')); v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), '');
begin
  v_res := tb_website_event(p_api_key, p_event, p_user, p_ip, p_host, p_ts);
  if coalesce((v_res->>'ok')::boolean, false) and v_name is not null then
    select s.org_id into v_org from tb_org_secrets s where s.api_key = p_api_key;
    insert into tb_people(org_id, usr, name, first_seen) values (v_org, v_user, v_name, extract(epoch from now())::bigint)
      on conflict (org_id, usr) do update set name = coalesce(tb_people.name, excluded.name);
  end if;
  return v_res;
end $$;
revoke all on function public.tb_website_event(text, text, text, text, text, bigint, text) from public, anon, authenticated;
grant execute on function public.tb_website_event(text, text, text, text, text, bigint, text) to service_role;

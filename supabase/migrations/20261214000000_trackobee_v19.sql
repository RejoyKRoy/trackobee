-- Trackobee v19: deterministic row order for the usage lists, so the dashboard can page through them (the API returns at most 1000 rows
-- per request; the dashboard now fetches every page). Same signatures and results as before; only ties in "order by" are now broken
-- the same way every time. Without this, a row could repeat or be skipped between two pages. Idempotent.

create or replace function public.tb_title_usage(p_start bigint, p_end bigint) returns table(usr text, app text, title text, seconds bigint)
language sql stable set search_path = public as $$
  with x as (
    select coalesce(h.crm_user, h.os_user) as u, h.app, h.title, h.state, h.idle,
           least(h.ts - coalesce(lag(h.ts) over (partition by coalesce(h.crm_user, h.os_user), h.host order by h.ts), h.ts - 15), 45) as gap
    from tb_hb h where h.org_id = tb_me_org() and h.ts >= p_start and h.ts < p_end)
  select u, app, title, sum(gap)::bigint from x
  where state = 'active' and idle <= tb_away_secs() and title is not null
  group by 1, 2, 3 order by 1, 4 desc, 2, 3 $$;

create or replace function public.tb_site_usage(p_start bigint, p_end bigint) returns table(usr text, site text, seconds bigint)
language sql stable set search_path = public as $$
  with x as (
    select coalesce(h.crm_user, h.os_user) as u, h.site, h.state, h.idle,
           least(h.ts - coalesce(lag(h.ts) over (partition by coalesce(h.crm_user, h.os_user), h.host order by h.ts), h.ts - 15), 45) as gap
    from tb_hb h where h.org_id = tb_me_org() and h.ts >= p_start and h.ts < p_end)
  select u, site, sum(gap)::bigint from x
  where state = 'active' and idle <= tb_away_secs() and site is not null
  group by 1, 2 order by 1, 3 desc, 2 $$;

create or replace function public.tb_app_usage(p_start bigint, p_end bigint) returns table(usr text, app text, seconds bigint)
language sql stable set search_path = public as $$
  with x as (
    select coalesce(h.crm_user, h.os_user) as u, h.app, h.state, h.idle,
           least(h.ts - coalesce(lag(h.ts) over (partition by coalesce(h.crm_user, h.os_user), h.host order by h.ts), h.ts - 15), 45) as gap
    from tb_hb h where h.org_id = tb_me_org() and h.ts >= p_start and h.ts < p_end)
  select u, coalesce(app, 'Unknown'), sum(gap)::bigint from x
  where state = 'active' and idle <= tb_away_secs()
  group by 1, 2 order by 1, 3 desc, 2 $$;

create or replace function public.tb_activity_usage(p_start bigint, p_end bigint) returns table(
  usr text, host text, app text, site text, title text, seconds bigint)
language sql stable set search_path = public as $$
  with x as (
    select coalesce(h.crm_user, h.os_user) as u, h.host, h.app, h.site, h.title, h.state, h.idle,
           least(h.ts - coalesce(lag(h.ts) over (partition by coalesce(h.crm_user, h.os_user), h.host order by h.ts), h.ts - 15), 45) as gap
    from tb_hb h where h.org_id = tb_me_org() and h.ts >= p_start and h.ts < p_end)
  select u, host, coalesce(app, 'Unknown'), site, title, sum(gap)::bigint from x
  where state = 'active' and idle <= tb_away_secs()
  group by 1, 2, 3, 4, 5 order by 1, 2, 6 desc, 3, 4, 5 $$;

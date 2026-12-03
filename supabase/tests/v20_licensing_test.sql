-- Licensing tests (schema v20). Run against a scratch Postgres that already has migrations v1 to v20 applied and the Supabase
-- stand-ins (roles anon / authenticated / service_role, schema auth with auth.users and auth.uid() reading request.jwt.claim.sub,
-- schema extensions). Everything runs inside one transaction that is rolled back, so it leaves no data behind.
--   psql -v ON_ERROR_STOP=1 -f supabase/tests/v20_licensing_test.sql
begin;
create function pg_temp.check(c boolean, label text) returns void language plpgsql as $$
begin if c is not true then raise exception 'FAILED: %', label; end if; raise notice 'ok   %', label; end $$;
create function pg_temp.hb(tok text, host text) returns jsonb language sql as $$
  select tb_ingest_heartbeat(tok, host, '10.0.0.1', 'user', 'active', 1) $$;
create function pg_temp.hb2(tok text, host text, dev text) returns jsonb language sql as $$     -- the device_id overload agents >= 4.8 call
  select tb_ingest_heartbeat(tok, host, '10.0.0.1', 'user', 'active', 1, null, '[]'::jsonb, null, null, null, null, null, null, null, dev) $$;
create function pg_temp.mkorg(n text, tok text) returns uuid language plpgsql as $$
declare v uuid;
begin insert into tb_orgs(name, public_id) values (n, upper(tok)) returning id into v;
      insert into tb_org_secrets(org_id, agent_token, crm_secret, api_key) values (v, tok, 's-' || tok, 'k-' || tok); return v; end $$;

-- ---------------------------------------------------------------- defaults
do $$
declare t uuid := pg_temp.mkorg('Trial Co', 'tok_trial'); s jsonb;
begin
  select tb_license_state(t) into s;
  perform pg_temp.check(s->>'plan' = 'trial' and s->>'state' = 'trial', 'a new workspace starts on the trial');
  perform pg_temp.check((s->>'days_left')::int = 10, 'the trial lasts 10 days');
  perform pg_temp.check((pg_temp.hb('tok_trial', 'PC-1'))->>'ok' = 'true', 'heartbeat accepted during the trial');
  perform pg_temp.check(exists (select 1 from tb_hb where org_id = t and host = 'PC-1'), 'heartbeat row stored');

  -- trial expires: reporting pauses, with a reason the agent can read
  update tb_orgs set trial_ends_at = now() - interval '1 minute' where id = t;
  s := pg_temp.hb('tok_trial', 'PC-1');
  perform pg_temp.check(s->>'ok' = 'false' and s->>'license' = 'trial_expired', 'heartbeat refused after the trial');
  perform pg_temp.check(tb_license_state(t)->>'state' = 'expired', 'state is expired');
  perform pg_temp.check((select count(*) from tb_hb where org_id = t) = 1, 'a refused heartbeat stores nothing');
  perform pg_temp.check((pg_temp.hb2('tok_trial', 'PC-1', 'dev-1'))->>'license' = 'trial_expired', 'device_id overload is refused too');

  -- the owner extends the trial
  update tb_orgs set trial_ends_at = now() + interval '3 days' where id = t;
  perform pg_temp.check((pg_temp.hb('tok_trial', 'PC-1'))->>'ok' = 'true', 'heartbeat accepted again after an extension');
end $$;

-- ---------------------------------------------------------------- grandfathered workspaces
do $$
declare l uuid := pg_temp.mkorg('Legacy Co', 'tok_legacy');
begin
  update tb_orgs set license_plan = 'unlimited', trial_ends_at = null where id = l;     -- what v20 does to rows that existed
  perform pg_temp.check((pg_temp.hb('tok_legacy', 'ANY-1'))->>'ok' = 'true', 'unlimited workspace accepted');
  perform pg_temp.check((pg_temp.hb('tok_legacy', 'ANY-2'))->>'ok' = 'true', 'unlimited workspace: any number of computers');
  perform pg_temp.check(tb_license_state(l)->>'state' = 'licensed', 'unlimited is licensed');
end $$;

-- ---------------------------------------------------------------- per-PC seats
do $$
declare p uuid := pg_temp.mkorg('PerPC Co', 'tok_ppc'); s jsonb;
begin
  update tb_orgs set license_plan = 'per_pc', license_seats = 2, trial_ends_at = now() - interval '30 days' where id = p;   -- an old trial clock must not matter
  perform pg_temp.check((pg_temp.hb('tok_ppc', 'A'))->>'ok' = 'true', 'seat 1');
  perform pg_temp.check((pg_temp.hb('tok_ppc', 'B'))->>'ok' = 'true', 'seat 2');
  s := pg_temp.hb('tok_ppc', 'C');
  perform pg_temp.check(s->>'ok' = 'false' and s->>'license' = 'seat_limit', 'a third computer is refused');
  perform pg_temp.check((pg_temp.hb('tok_ppc', 'A'))->>'ok' = 'true', 'a computer that already has a seat keeps reporting');
  perform pg_temp.check(not exists (select 1 from tb_hb where org_id = p and host = 'C'), 'the refused computer stored nothing');
  perform pg_temp.check((tb_license_state(p)->>'seats_used')::int = 2 and tb_license_state(p)->>'state' = 'seats_full', 'seats_full reported');
  -- a retired PC frees its seat after 30 days without reporting
  update tb_devices set updated_at = extract(epoch from now())::bigint - 31 * 86400 where org_id = p and host = 'A';
  perform pg_temp.check((pg_temp.hb('tok_ppc', 'C'))->>'ok' = 'true', 'seat freed by a PC silent for 30+ days');
  perform pg_temp.check((pg_temp.hb2('tok_ppc', 'D', 'dev-d'))->>'license' = 'seat_limit', 'device_id overload respects the limit');
  -- more seats bought
  update tb_orgs set license_seats = 5 where id = p;
  perform pg_temp.check((pg_temp.hb2('tok_ppc', 'D', 'dev-d'))->>'ok' = 'true', 'accepted after buying more seats');
end $$;

-- ---------------------------------------------------------------- fail-open
do $$
declare f uuid := pg_temp.mkorg('Failopen Co', 'tok_fo');
begin
  update tb_orgs set trial_ends_at = now() - interval '1 day' where id = f;
  perform pg_temp.check((pg_temp.hb('tok_fo', 'X'))->>'license' = 'trial_expired', 'expired before the simulated fault');
  create or replace function public.tb_license_allows(p_org uuid, p_host text) returns jsonb language plpgsql as $f$ begin raise exception 'simulated licensing bug'; end $f$;
  perform pg_temp.check((pg_temp.hb('tok_fo', 'X'))->>'ok' = 'true', 'a bug in the licence check never blocks a heartbeat');
end $$;

-- ---------------------------------------------------------------- owner console and dashboard RPCs (rolled back with the rest)
do $$
declare
  o uuid := gen_random_uuid(); a uuid := gen_random_uuid(); w uuid;
  r jsonb;
begin
  w := (select id from tb_orgs where name = 'Trial Co');
  insert into auth.users(id, email) values (o, 'owner@example.com'), (a, 'admin@example.com');
  perform tb_make_owner('owner@example.com');
  insert into tb_profiles(user_id, org_id, email, name, role, active) values (a, w, 'admin@example.com', 'Admin', 'admin', true);

  -- an admin cannot sell themselves a licence
  perform set_config('request.jwt.claim.sub', a::text, true); set local role authenticated;
  begin perform tb_owner_set_license(w, 'unlimited'); perform pg_temp.check(false, 'admin must not set a licence'); exception when others then
    perform pg_temp.check(sqlerrm = 'forbidden', 'admin cannot change the licence'); end;
  r := tb_license_status();
  perform pg_temp.check(r->>'plan' = 'trial', 'admin sees the workspace licence status');
  begin perform tb_owner_summary(); perform pg_temp.check(false, 'admin must not read the owner summary'); exception when others then
    perform pg_temp.check(sqlerrm = 'forbidden', 'admin cannot read the owner summary'); end;
  reset role;

  -- anonymous callers cannot reach either function
  set local role anon;
  begin perform tb_license_status(); perform pg_temp.check(false, 'anon must not call tb_license_status'); exception when insufficient_privilege then
    perform pg_temp.check(true, 'anon cannot call tb_license_status'); end;
  reset role;

  -- the owner
  perform set_config('request.jwt.claim.sub', o::text, true); set local role authenticated;
  r := tb_owner_set_license(w, 'per_pc', 25, null, 'Paid via WhatsApp, 25 PCs');
  perform pg_temp.check(r->>'plan' = 'per_pc' and (r->>'seats')::int = 25 and r->>'note' = 'Paid via WhatsApp, 25 PCs', 'owner sets a per-PC licence');
  begin perform tb_owner_set_license(w, 'per_pc', null); perform pg_temp.check(false, 'per_pc needs seats'); exception when others then
    perform pg_temp.check(sqlerrm like 'enter the number%', 'per_pc requires a seat count'); end;
  begin perform tb_owner_set_license(w, 'gold'); perform pg_temp.check(false, 'bad plan'); exception when others then
    perform pg_temp.check(sqlerrm like 'plan must be%', 'unknown plan rejected'); end;
  r := tb_owner_set_license(w, 'trial', null, 7);
  perform pg_temp.check(r->>'plan' = 'trial' and (r->>'days_left')::int between 9 and 11, 'owner extends a trial by 7 days (3 left + 7)');
  r := tb_owner_set_license(w, 'unlimited');
  perform pg_temp.check(r->>'state' = 'licensed' and (r->>'seats') is null, 'owner grants unlimited and the seat count is cleared');
  r := tb_owner_summary();
  perform pg_temp.check(jsonb_array_length(r->'orgs') >= 4 and (r->'orgs'->0->'license'->>'plan') is not null, 'owner summary lists every workspace with its licence');
  reset role;
end $$;

-- ---------------------------------------------------------------- migration grandfathers only the workspaces that existed
do $$
begin
  perform pg_temp.check((select count(*) from information_schema.columns where table_name = 'tb_orgs' and column_name in ('license_plan', 'license_seats', 'trial_ends_at', 'license_note')) = 4, 'licence columns exist');
  perform pg_temp.check((select column_default from information_schema.columns where table_name = 'tb_orgs' and column_name = 'license_plan') like '%trial%', 'new workspaces default to the trial plan');
end $$;
rollback;

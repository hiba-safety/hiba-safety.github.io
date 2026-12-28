-- 하이바 서버 준비 51: 결재할 서류와 밀린 서류를 휴대폰 알림으로 보내기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 23번과 34번이 먼저입니다. 이미 저장된 기록은 바뀌지 않습니다.
-- 알림을 켠 사람에게만 보낸다. 알림에는 건수만 넣고 사람 이름, 현장 이름, 서류 내용은 넣지 않는다.
-- 보내는 일은 서버 기능 push(functions/push)가 한다. 그 기능이 쓰는 열쇠는 기능이 스스로 만들어 Vault에 잠가 두며, 여기에 적지 않는다
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

begin;

do $$ begin
  if to_regprocedure('private.audit_can(text, integer)') is null or to_regclass('public.reviews') is null then
    raise exception '23번과 34번을 먼저 실행해 주세요'; end if;
end $$;

-- token: 서버만 기능을 부를 수 있게 하는 값 / pub: 기기가 알림을 켤 때 쓰는 공개 열쇠
create table if not exists private.push_conf (
  one boolean primary key default true check (one),
  url text not null,
  token text not null default encode(extensions.gen_random_bytes(32), 'hex'),
  pub text
);
insert into private.push_conf (url) values ('https://zvwhyfbptxnbppefclev.supabase.co/functions/v1/push') on conflict do nothing;

-- 알림을 켠 기기. ap: 결재할 서류, late: 밀린 서류
create table if not exists private.push_subs (
  endpoint text primary key,
  uid uuid not null references public.profiles(id) on delete cascade,
  p256dh text not null,
  auth text not null,
  ap boolean not null default true,
  late boolean not null default true,
  fails integer not null default 0,
  made_at timestamptz not null default now()
);
create index if not exists push_subs_uid on private.push_subs (uid);
-- 이미 알린 서류는 다시 알리지 않는다
create table if not exists private.push_seen (
  uid uuid not null references public.profiles(id) on delete cascade,
  k text not null,
  at timestamptz not null default now(),
  primary key (uid, k)
);
create table if not exists private.push_last (
  uid uuid primary key references public.profiles(id) on delete cascade,
  ap_at timestamptz,
  late_day date,
  test_at timestamptz
);
create table if not exists private.push_jobs (
  id bigint generated always as identity primary key,
  endpoint text not null references private.push_subs(endpoint) on update cascade on delete cascade,
  uid uuid not null,
  msg jsonb not null,
  made_at timestamptz not null default now(),
  next_at timestamptz not null default now(),
  tries integer not null default 0
);
alter table private.push_conf enable row level security;
alter table private.push_subs enable row level security;
alter table private.push_seen enable row level security;
alter table private.push_last enable row level security;
alter table private.push_jobs enable row level security;
revoke all on private.push_conf, private.push_subs, private.push_seen, private.push_last, private.push_jobs from public, anon, authenticated;

-- 값이 있는지(화면의 참, 거짓과 같게 본다)
create or replace function private.push_yes(v jsonb) returns boolean
language sql immutable set search_path = '' as $$
  select coalesce(v not in ('null'::jsonb, 'false'::jsonb, '""'::jsonb, '0'::jsonb), false)
$$;

-- 재사용 의심 사진: 화면의 rvsus1과 같다. 본사 판단(cd의 '현장|rv|사진')이 있으면 그것을, 없으면 올릴 때의 표시를 본다
-- 결과 null 아님, 'wait' 본사 확인 전, 'bad' 재사용으로 판단
create or replace function private.push_photo(c jsonb) returns text
language sql stable security definer set search_path = '' as $$
  select case when v.v is null then case when private.push_yes(c->'dup') and not private.push_yes(c->'ok') then 'wait' end
    when v.v = 'ok' then null when v.v = 'open' then 'wait' else 'bad' end
  from (select 1) one left join lateral (
    select coalesce(r.data->>'v', '') v from regexp_match(c->>'img', '^f:([^/]+)/[^/]+/(\w+)\.\w+$') m
    join public.records r on r.kind = 'cd' and r.id = m[1] || '|rv|' || m[2] and not r.deleted) v on true
$$;

-- 지금 처리할 서류. uid: 받을 사람, k: 서류마다 하나인 이름, ap: 결재나 본사 확인, d: 작업일, n: 건수
-- 첫 화면의 '처리할 업무'(tasks)와 같은 기준이다. 그쪽을 바꾸면 여기도 바꾼다
create or replace function private.push_items() returns table (uid uuid, k text, ap boolean, site text, d date, n integer)
language sql stable security definer set search_path = '' as $$
with t as (select (now() at time zone 'Asia/Seoul')::date d0),
who as materialized (
  select p.id, p.role, p.sites, coalesce(nullif(p.name, ''), p.login) nm,
    coalesce((select jsonb_object_agg(m.view, m.level) from public.perms m where m.role = p.role), '{}') pm
  from public.profiles p where p.active and exists (select 1 from private.push_subs s where s.uid = p.id)),
-- 기록이 몇 년 치 쌓여도 빠르도록 현장과 날짜, 이름으로만 찾는다
rec as materialized (
  select r.kind, r.id, r.site, r.date, r.data from t cross join public.sites s join public.records r
    on r.site = s.id and r.date between (t.d0 - 13)::text and t.d0::text and r.kind in ('work', 'tidy') and not r.deleted
  where not s.deleted),
wk as materialized (
  select w.id, w.site, w.date, case when jsonb_typeof(w.data->'haz') = 'array' then jsonb_array_length(w.data->'haz') else 0 end hz,
    exists (select 1 from public.records b where b.kind = 'tbm' and b.id = w.id and not b.deleted and private.push_yes(b.data->'done')) tb
  from rec w where w.kind = 'work'),
ck as materialized (
  select w.site, w.date, c.data, private.push_photo(c.data) p1, case when private.push_yes(c.data->'fix') then private.push_photo(c.data->'fix') end p2
  from wk w cross join lateral generate_series(0, w.hz - 1) i
  join public.records c on c.kind = 'check' and c.id = w.id || '/' || i and not c.deleted),
doc as materialized (
  select w.site, w.date::date d, count(*) filter (where not w.tb) tb, sum(w.hz) - coalesce(max(c.n), 0) ck, coalesce(max(c.fx), 0) fx, coalesce(max(c.su), 0) su,
    coalesce(max(c.wt), 0) + coalesce(max(y.wt), 0) wt, coalesce(max(y.n), 0) = 0 ty,
    private.push_yes(a.data->'safe') safe, private.push_yes(a.data->'chief') chief, private.push_yes(a.data->'back') back, coalesce(a.rev, 0) rev
  from wk w left join public.records a on a.kind = 'appr' and a.id = w.site || '|' || w.date and not a.deleted
  left join (select site, date, count(*) n, count(*) filter (where data->>'res' = '조치필요' and not private.push_yes(data->'fix')) fx,
      count(*) filter (where p1 is not null or p2 is not null) su, count(*) filter (where p1 = 'wait' or p2 = 'wait') wt
    from ck group by 1, 2) c on c.site = w.site and c.date = w.date
  left join (select site, date, count(*) n, count(*) filter (where private.push_photo(data) = 'wait') wt from rec where kind = 'tidy' group by 1, 2) y
    on y.site = w.site and y.date = w.date
  group by w.site, w.date, a.data, a.rev),
dg as (
  select a.id, a.dept, a.site, a.date d, a.rev, coalesce(a.data->'sg_rv'->>'s', '') <> '' rv
  from public.audits a, t where a.dept in ('sup', 'chief') and not a.deleted and a.date >= t.d0 - 60
    and coalesce(a.data->'sg_w'->>'s', '') <> '' and coalesce(a.data->'sg_ok'->>'s', '') = ''),
x as (
  -- 일일 서류 결재: 안전관리자는 빠진 것이 없을 때와 반려되었을 때, 현장소장은 안전관리자가 결재한 뒤. 반려하고 다시 올리면 번호(rev)가 달라져 다시 알린다
  select 1 r, 'appr' v, 1 l, 'd|' || o.site || '|' || o.d || '|' || o.rev k, true ap, o.site, o.d, 1 n from doc o
    where not o.chief and not o.safe and (o.back or o.tb = 0 and o.ck <= 0 and o.fx = 0 and o.su = 0 and not o.ty)
  union all select 2, 'appr', 1, 'c|' || o.site || '|' || o.d || '|' || o.rev, true, o.site, o.d, 1 from doc o where o.safe and not o.chief
  -- 점검일지 검토와 승인. 현장소장이 쓴 일지는 승인도 안전관리자가 한다
  union all select case when g.rv and g.dept = 'sup' then 2 else 1 end, 'd' || g.dept, 2, 'g|' || g.id || '|' || g.rv, true, g.site, g.d, 1 from dg g
  -- 본사가 확인할 재사용 의심 사진과 현장이 올린 스캔본
  union all select 0, 'check', 1, 'p|' || o.site || '|' || o.d, true, o.site, o.d, 1 from doc o where o.wt > 0
  union all select 0, 'scan', 1, 's|' || a.id, true, a.site, a.date, 1 from public.audits a, t
    where a.dept in ('ref', 'etc', 'sup', 'chief') and not a.deleted and a.date >= t.d0 - 60 and a.data->'pdf'->'p'->>0 ~ '^f:[^/]+/scan/'
      and not exists (select 1 from public.reviews w where w.audit = a.id)
  -- 결재받는 엑셀 서류: 작성 칸을 서명한 뒤 승인 전까지. 누가 결재할지 정해져 있지 않아, 그 현장에서 결재할 수 있고 아직 서명하지 않은 사람에게 알린다.
  -- 밀린 서류로는 세지 않도록 날짜는 늘 오늘로 둔다
  union all select r.r, 'apt', 2, 'x|' || a.id || '|' || coalesce(jsonb_typeof(a.data->'sg_safe') = 'object', false)::text, true, a.site, t.d0, 1
    from public.audits a cross join t cross join (values (0), (1), (2)) r(r)
    where a.dept = 'apxl' and not a.deleted and a.date >= t.d0 - 60 and jsonb_typeof(a.data->'sg_wr') = 'object' and not private.push_yes(a.data->'sg_boss')
  -- 빠진 것: 관리감독자와 안전관리자
  union all select 3, 'tbm', 1, null, false, o.site, o.d, 1 from doc o where not o.chief and o.tb > 0
  union all select 3, 'check', 1, null, false, o.site, o.d, (o.ck > 0)::integer + o.ty::integer from doc o where not o.chief and (o.ck > 0 or o.ty)
  union all select 1, 'check', 1, null, false, o.site, o.d, 1 from doc o where not o.chief and o.fx > 0)
select w.id, x.k, x.ap and x.r = w.role, x.site, x.d, x.n
from who w join x on w.role = 0 or ((x.r = w.role or w.role = 1 and x.r = 3) and coalesce((w.pm->>x.v)::integer, 0) >= x.l)
join public.sites s on s.id = x.site and not s.deleted
where (w.sites is null or x.site = any(w.sites))
  and not (x.k like 'x|%' and exists (select 1 from public.audits a where a.id::text = split_part(x.k, '|', 2)
    and w.nm in (a.data->'sg_wr'->>'n', a.data->'sg_safe'->>'n')))
$$;

-- 보낼 것이 있거나 열쇠가 아직 없으면 보내는 기능을 부른다. 기능은 이 부름이 저장된 뒤에 목록을 가져간다
create or replace function private.push_call() returns void
language plpgsql security definer set search_path = '' as $$
declare c private.push_conf;
begin
  select * into c from private.push_conf x where x.one;
  if c.pub is null or exists (select 1 from private.push_jobs j where j.next_at <= now()) then
    perform net.http_post(url := c.url, body := '{}'::jsonb, timeout_milliseconds := 20000,
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-hiba-push', c.token)); end if;
end $$;

-- 5분마다. 월~토 8시부터 19시 전까지만 울린다. 그 밖의 시간에 온 것은 다음 날 아침에 모아서 알린다
-- 결재할 서류: 새로 온 것이 있을 때만, 한 사람에게 30분에 한 번까지 / 밀린 서류: 하루 한 번 아침에, 어제까지의 것만
create or replace function private.push_tick(at timestamptz default now()) returns integer
language plpgsql security definer set search_path = '' as $$
declare l timestamp := at at time zone 'Asia/Seoul'; d0 date := l::date; u record; c integer := 0;
begin
  if not pg_try_advisory_xact_lock(4050) then return 0; end if;
  delete from private.push_jobs j where j.made_at < now() - interval '12 hours' or j.tries >= 4;
  if extract(hour from l) between 8 and 18 and extract(dow from l) <> 0 and exists (select 1 from private.push_subs) then
    for u in
      with i as materialized (select * from private.push_items())
      select p.id, p.role, coalesce((to_jsonb(p)->>'lang')::integer, 0) lang, b.ap, b.late, z.ap_at, z.late_day,
        a.n an, a.s as_, a.ks, a.fresh, e.n en, e.s es, e.ks eks
      from public.profiles p
      join (select s.uid, bool_or(s.ap) ap, bool_or(s.late) late from private.push_subs s group by 1) b on b.uid = p.id
      left join private.push_last z on z.uid = p.id
      left join lateral (select sum(i.n)::integer n, count(distinct i.site)::integer s, array_agg(i.k) ks,
          bool_or(not exists (select 1 from private.push_seen q where q.uid = p.id and q.k = i.k)) fresh
        from i where i.uid = p.id and i.ap) a on true
      left join lateral (select sum(i.n)::integer n, count(distinct i.site)::integer s, array_agg(i.k) filter (where i.ap) ks
        from i where i.uid = p.id and i.d < d0) e on true
      where p.active
    loop
      if u.late and extract(hour from l) < 12 and u.late_day is distinct from d0 and u.en > 0 then
        insert into private.push_jobs (endpoint, uid, msg)
        select s.endpoint, u.id, jsonb_build_object('k', 'late', 'n', u.en, 's', u.es, 'r', u.role, 'l', u.lang) from private.push_subs s where s.uid = u.id and s.late;
        insert into private.push_last as x (uid, late_day) values (u.id, d0) on conflict (uid) do update set late_day = d0;
        c := c + 1;
        -- 밀린 서류로 방금 알린 결재는 따로 또 울리지 않는다. 결재 알림만 켠 다른 기기가 있으면 그대로 둔다
        if not exists (select 1 from private.push_subs s where s.uid = u.id and s.ap and not s.late) then
          insert into private.push_seen (uid, k) select u.id, y from unnest(u.eks) y on conflict do nothing;
          u.fresh := exists (select 1 from unnest(u.ks) y where not exists (select 1 from private.push_seen q where q.uid = u.id and q.k = y)); end if;
      end if;
      if u.ap and u.fresh and (u.ap_at is null or u.ap_at <= at - interval '29 minutes') then
        insert into private.push_jobs (endpoint, uid, msg)
        select s.endpoint, u.id, jsonb_build_object('k', 'ap', 'n', u.an, 's', u.as_, 'r', u.role, 'l', u.lang) from private.push_subs s where s.uid = u.id and s.ap;
        insert into private.push_seen (uid, k) select u.id, y from unnest(u.ks) y on conflict do nothing;
        insert into private.push_last as x (uid, ap_at) values (u.id, at) on conflict (uid) do update set ap_at = excluded.ap_at;
        c := c + 1;
      end if;
    end loop;
  end if;
  if extract(hour from l) = 3 and extract(minute from l) < 5 then
    delete from private.push_seen q where q.at < now() - interval '120 days';
    begin
      delete from cron.job_run_details x where x.end_time < now() - interval '1 day'
        and x.jobid in (select j.jobid from cron.job j where j.jobname = 'hiba-push');
    exception when others then null; end;
  end if;
  perform private.push_call();
  return c;
end $$;

-- ---------- 하이바 화면이 부르는 것 ----------
-- 이 기기가 내 이름으로 켜져 있는지
create or replace function public.push_info(e text default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s private.push_subs;
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into s from private.push_subs x where x.endpoint = e and x.uid = auth.uid();
  return jsonb_build_object('pub', (select c.pub from private.push_conf c where c.one), 'on', s.uid is not null, 'ap', s.ap, 'late', s.late);
end $$;

-- 켜기와 고치기. 같은 기기를 다른 사람이 켜면 그 사람 것으로 바뀐다. hi: 켜졌다는 알림을 바로 한 번 보낸다
create or replace function public.push_on(e text, p text, a text, ap boolean default true, late boolean default true, hi boolean default false) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  -- 서버가 엉뚱한 곳으로 글을 보내지 않게 브라우저 회사의 알림 주소만 받는다
  if length(coalesce(e, '')) not between 20 and 1500
     or e !~ '^https://([a-z0-9-]+\.)*(googleapis\.com|google\.com|push\.apple\.com|push\.services\.mozilla\.com|notify\.windows\.com)/[!-~]+$'
     or coalesce(p, '') !~ '^[A-Za-z0-9_-]{87}$' or coalesce(a, '') !~ '^[A-Za-z0-9_-]{22}$' then
    raise exception 'bad request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('push/' || me, 0));
  delete from private.push_jobs j using private.push_subs s where s.endpoint = e and s.uid <> me and j.endpoint = e;
  insert into private.push_subs as x (endpoint, uid, p256dh, auth, ap, late)
  values (e, me, p, a, coalesce(push_on.ap, true), coalesce(push_on.late, true))
  on conflict (endpoint) do update set uid = excluded.uid, p256dh = excluded.p256dh, auth = excluded.auth, ap = excluded.ap, late = excluded.late,
    fails = 0, made_at = case when x.uid = excluded.uid then x.made_at else now() end;
  -- 한 사람이 다섯 대까지. 넘으면 오래된 것부터 끈다
  delete from private.push_subs s where s.uid = me and s.endpoint in (
    select y.endpoint from private.push_subs y where y.uid = me and y.endpoint <> e order by y.made_at desc offset 4);
  if hi then perform public.push_test(e, 'on'); end if;
end $$;

create or replace function public.push_off(e text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  delete from private.push_subs s where s.endpoint = e;
end $$;

-- 이 기기에 시험 알림 한 번. 20초에 한 번까지
create or replace function public.push_test(e text, k text default 'test') returns boolean
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if not exists (select 1 from private.push_subs s where s.endpoint = e and s.uid = me) then return false; end if;
  insert into private.push_last as x (uid, test_at) values (me, now()) on conflict (uid) do update set test_at = now()
    where x.test_at is null or x.test_at < now() - interval '20 seconds';
  if not found then return false; end if;
  insert into private.push_jobs (endpoint, uid, msg)
  select e, me, jsonb_build_object('k', case when push_test.k = 'on' then 'on' else 'test' end, 'l', coalesce((to_jsonb(p)->>'lang')::integer, 0))
  from public.profiles p where p.id = me;
  perform private.push_call();
  return true;
end $$;

-- ---------- 보내는 기능(functions/push)만 부르는 것 ----------
create or replace function public.push_take(t text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb;
begin
  if not exists (select 1 from private.push_conf c where c.one and c.token = t) then return null; end if;
  -- 가져간 것은 4분 동안 다시 내주지 않는다. 그 안에 결과가 오지 않으면 다시 보낸다
  with g as (select j.id from private.push_jobs j where j.next_at <= now() and j.tries < 4 order by j.id limit 200 for update skip locked),
  h as (update private.push_jobs j set next_at = now() + interval '4 minutes', tries = j.tries + 1 from g where j.id = g.id returning j.*)
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'e', h.endpoint, 'p', s.p256dh, 'a', s.auth, 'm', h.msg)), '[]') into r
  from h join private.push_subs s on s.endpoint = h.endpoint;
  return jsonb_build_object('pub', (select c.pub from private.push_conf c where c.one),
    'key', (select x.decrypted_secret from vault.decrypted_secrets x where x.name = 'hiba_push_key'), 'jobs', r);
end $$;

-- 처음 한 번만 열쇠를 넣는다. 이미 있으면 바꾸지 않는다(바꾸면 켜 둔 기기가 모두 꺼진다)
create or replace function public.push_key(t text, pub text, key text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform 1 from private.push_conf c where c.one and c.token = t and c.pub is null for update;
  if not found then return; end if;
  delete from vault.secrets s where s.name = 'hiba_push_key';
  perform vault.create_secret(push_key.key, 'hiba_push_key');
  update private.push_conf c set pub = push_key.pub where c.one;
end $$;

-- r: [[번호, 답]]. 답 404와 410은 기기에서 알림을 끈 것이므로 지운다
create or replace function public.push_done(t text, r jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare x record;
begin
  if not exists (select 1 from private.push_conf c where c.one and c.token = t) then return; end if;
  for x in select j.id, j.endpoint, (y->>1)::integer s from jsonb_array_elements(r) y join private.push_jobs j on j.id = (y->>0)::bigint loop
    if x.s between 200 and 299 then
      update private.push_subs q set fails = 0 where q.endpoint = x.endpoint and q.fails > 0;
      delete from private.push_jobs j where j.id = x.id;
    elsif x.s in (404, 410) then delete from private.push_subs q where q.endpoint = x.endpoint;
    elsif x.s between 400 and 499 and x.s <> 429 then
      -- 받지 않는 기기는 열 번 이어지면 지운다
      update private.push_subs q set fails = q.fails + 1 where q.endpoint = x.endpoint;
      delete from private.push_jobs j where j.id = x.id;
      delete from private.push_subs q where q.endpoint = x.endpoint and q.fails >= 10;
    end if;
  end loop;
end $$;

revoke all on function private.push_yes(jsonb), private.push_photo(jsonb), private.push_items(), private.push_call(), private.push_tick(timestamptz) from public, anon, authenticated;
revoke all on function public.push_info(text), public.push_on(text, text, text, boolean, boolean, boolean), public.push_off(text), public.push_test(text, text),
  public.push_take(text), public.push_key(text, text, text), public.push_done(text, jsonb) from public, anon, authenticated;
grant execute on function public.push_info(text), public.push_on(text, text, text, boolean, boolean, boolean), public.push_off(text), public.push_test(text, text) to authenticated;
grant execute on function public.push_take(text), public.push_key(text, text, text), public.push_done(text, jsonb) to service_role;

commit;

select cron.schedule('hiba-push', '*/5 * * * *', 'select private.push_tick()');
notify pgrst, 'reload schema';
select '휴대폰 알림 준비 완료' as "결과";

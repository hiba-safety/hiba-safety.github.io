-- 하이바 서버 준비 76: 안전 선임된 사람에게 직무교육 기한을 본인 화면과 휴대폰 알림으로 알리기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 41번과 51번이 먼저 실행되어 있어야 합니다. 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
-- 같은 이름이 있을 수 있어 저절로 잇지 않는다. 본사 안전팀이 가입한 계정과 현황판의 사람이 같다고 확인한 것만 알린다.
begin;

do $$ begin
  if to_regclass('public.appoints') is null then raise exception '41번(안전 선임)을 먼저 실행해 주세요'; end if;
  if to_regclass('private.push_jobs') is null then raise exception '51번(휴대폰 알림)을 먼저 실행해 주세요'; end if;
end $$;

-- 하이바 계정과 현황판의 사람. 한 사람에 계정 하나. 계정이나 사람을 지우면 함께 지워진다
create table if not exists private.appoint_users (
  uid uuid primary key references public.profiles(id) on delete cascade,
  kind text not null default 'p' check (kind = 'p'),
  pid text not null unique,
  by_uid uuid,
  at timestamptz not null default now(),
  foreign key (kind, pid) references public.appoints(kind, id) on delete cascade
);
alter table private.appoint_users enable row level security;
revoke all on private.appoint_users from public, anon, authenticated;

create or replace function private.appoint_day(v text) returns date
language plpgsql immutable set search_path = '' as $$
begin
  return case when v ~ '^\d{4}-\d\d-\d\d$' then v::date end;
exception when others then return null;
end $$;

-- 선임 하나의 직무교육 기한. 화면의 hledu와 같은 기준이다. 그쪽을 바꾸면 여기도 바꾼다
-- nw 신규교육인지, z 기한, lo 보수교육을 받을 수 있는 첫날(기한이 지났으면 없음)
create or replace function private.appoint_edu(p jsonb, a jsonb, t date, out nw boolean, out z date, out lo date)
language plpgsql stable set search_path = '' as $$
declare k text := a->>'k'; d date := private.appoint_day(a->>'d'); n date; r date[]; c date;
begin
  if k is null or k not in ('mgr', 'saf', 'hea') or d is null then return; end if;
  with e as (select x->>'k' k, private.appoint_day(x->>'d') d
    from jsonb_array_elements(case when jsonb_typeof(p->'ed') = 'array' then p->'ed' else '[]' end) x where x->>'f' = a->>'k' and x->>'k' in ('n', 'r', 'x'))
  select coalesce(min(e.d) filter (where e.k <> 'r'), min(e.d)), coalesce(array_agg(e.d) filter (where e.k = 'r' and e.d is not null), '{}') into n, r from e;
  if n is null then
    nw := true;
    z := (d + case when k = 'hea' and exists (select 1 from jsonb_array_elements(case when jsonb_typeof(p->'li') = 'array' then p->'li' else '[]' end) l
      where l->>'n' ~ '의사' and l->>'n' !~ '간호') then interval '12 months' else interval '3 months' end)::date;
    return;
  end if;
  nw := false;
  for i in 1..59 loop
    c := (n + make_interval(months => 24 * i))::date;
    lo := (c - interval '6 months')::date; z := (c + interval '6 months')::date;
    if z < d or exists (select 1 from unnest(r) x where x between lo and z) or (z < t and exists (select 1 from unnest(r) x where x > z)) then continue; end if;
    if z < t then lo := null; end if;
    return;
  end loop;
  z := null; lo := null;
end $$;

-- 이 계정의 사람이 곧 받아야 할 교육: 기한 90일 전부터, 이수일을 등록할 때까지. 같은 직책으로 여러 현장에 선임되어 있으면 하나로 묶는다. s 현장 이름(본사는 빈 글)
create or replace function private.appoint_due(u uuid, t date) returns table (k text, nw boolean, z date, lo date, s jsonb)
language sql stable security definer set search_path = '' as $$
  select a->>'k', e.nw, e.z, e.lo, jsonb_agg(distinct coalesce(w.name, a->>'s', ''))
  from private.appoint_users m join public.appoints p on p.kind = 'p' and p.id = m.pid
  cross join lateral jsonb_array_elements(case when jsonb_typeof(p.data->'ap') = 'array' then p.data->'ap' else '[]' end) a
  cross join lateral private.appoint_edu(p.data, a, t) e
  left join public.sites w on w.id = a->>'s'
  where m.uid = u and (coalesce(a->>'e', '') = '' or a->>'e' > t::text) and e.z <= t + 90
  group by 1, 2, 3, 4
$$;

-- 본인 첫 화면. 본인 것만 받는다
create or replace function public.my_appoint_edu() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('k', x.k, 'n', x.nw, 'z', x.z, 'lo', x.lo, 's', x.s) order by x.z, x.k), '[]')
    from private.appoint_due(auth.uid(), (now() at time zone 'Asia/Seoul')::date) x);
end $$;

-- 이어 둔 계정. 본사 안전팀만 본다
create or replace function public.appoint_links() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  return (select coalesce(jsonb_object_agg(m.pid, m.uid), '{}') from private.appoint_users m);
end $$;

-- 잇기와 풀기(u가 없으면 풀기). 이미 다른 데 이어진 계정이나 사람이면 막는다
create or replace function public.appoint_link(i text, u uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  if u is null then delete from private.appoint_users m where m.pid = i; return found; end if;
  if not exists (select 1 from public.appoints x where x.kind = 'p' and x.id = i) or not exists (select 1 from public.profiles x where x.id = u) then
    raise exception 'bad' using errcode = '22023'; end if;
  insert into private.appoint_users (uid, pid, by_uid) values (u, i, auth.uid()) on conflict do nothing;
  if not exists (select 1 from private.appoint_users m where m.uid = u and m.pid = i) then raise exception 'conflict'; end if;
  return true;
end $$;

-- 휴대폰 알림. 90일, 30일, 7일 전과 지난 뒤에 한 번씩만 울린다. 알림을 켠 기기에만 가고, 이름과 현장, 날짜는 넣지 않는다
create or replace function private.push_edu(at timestamptz default now()) returns integer
language plpgsql security definer set search_path = '' as $$
declare d0 date := (at at time zone 'Asia/Seoul')::date; u record; c integer := 0;
begin
  if not pg_try_advisory_xact_lock(4076) then return 0; end if;
  for u in
    select p.id, coalesce((to_jsonb(p)->>'lang')::integer, 0) lang, g.ks, g.late
    from private.appoint_users m join public.profiles p on p.id = m.uid and p.active
    cross join lateral (
      select array_agg(y.q) ks, bool_or(y.z < d0) late from (
        select x.z, 'e|' || m.pid || '|' || x.k || '|' || x.z || '|' || case when x.z < d0 then 'x' when x.z <= d0 + 7 then '7' when x.z <= d0 + 30 then '30' else '90' end q
        from private.appoint_due(m.uid, d0) x) y
      where not exists (select 1 from private.push_seen s where s.uid = m.uid and s.k = y.q)) g
    where g.ks is not null and exists (select 1 from private.push_subs s where s.uid = m.uid)
  loop
    insert into private.push_jobs (endpoint, uid, msg)
    select s.endpoint, u.id, jsonb_build_object('k', case when u.late then 'edux' else 'edu' end, 'l', u.lang) from private.push_subs s where s.uid = u.id;
    insert into private.push_seen (uid, k) select u.id, y from unnest(u.ks) y on conflict do nothing;
    c := c + 1;
  end loop;
  if c > 0 then perform private.push_call(); end if;
  return c;
end $$;

revoke all on function private.appoint_day(text), private.appoint_edu(jsonb, jsonb, date), private.appoint_due(uuid, date), private.push_edu(timestamptz) from public, anon, authenticated;
revoke all on function public.my_appoint_edu(), public.appoint_links(), public.appoint_link(text, uuid) from public, anon;
grant execute on function public.my_appoint_edu(), public.appoint_links(), public.appoint_link(text, uuid) to authenticated;

commit;

-- 월~토 아침 9시(서버 시계로는 0시)
select cron.schedule('hiba-push-edu', '0 0 * * 1-6', 'select private.push_edu()');
notify pgrst, 'reload schema';
select '교육 기한 본인 알림 준비 완료' as "결과";

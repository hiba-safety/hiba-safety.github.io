-- 하이바 서버 준비 37: 근로자 연명부 (교육, 검진, 자격증 날짜)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표와 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- 처음 권한: 안전관리자는 등록, 현장소장은 조회, 관리감독자는 볼 수 없다. 하이바 설정의 '역할별 권한'에서 바꿀 수 있다
insert into public.perms (role, view, level) values (1, 'wk', 2), (2, 'wk', 1), (3, 'wk', 0) on conflict do nothing;

-- 정해 둔 칸만 받는다. 주민등록번호, 집 주소, 검진 결과를 넣을 자리가 없고, 글 속에 주민등록번호를 적어도 막는다
-- n 이름, b 생년월일, p 연락처, nt 국적, co 소속, tm 팀, jb 직종, w 하는 작업, ty 근로 형태(d 일용·1주 이하, m 1개월 이하, l 그 밖),
-- in 현장에 온 날, out 나간 날, ed 교육 [k 종류, t 작업, d 날짜, h 시간], ex 검진 [k 종류, d 받은 날], li 자격증 [n 이름, e 유효기간], no 해당 없음 {항목: 사유}
create or replace function private.worker_ok(d jsonb) returns boolean
language plpgsql immutable set search_path = '' as $$
declare x jsonb; k text; dt constant text := '^(19|20)\d\d-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$';
begin
  if d is null or jsonb_typeof(d) <> 'object' or length(d::text) > 24000 then return false; end if;
  if exists (select 1 from jsonb_object_keys(d) q where q <> all (array['n','b','p','nt','co','tm','jb','w','ty','in','out','ed','ex','li','no'])) then return false; end if;
  if d::text ~ '(^|\D)\d{6}[- ]?[0-9]\d{6}(\D|$)' then return false; end if;
  foreach k in array array['n','b','p','nt','co','tm','jb','ty','in','out'] loop
    if d ? k and (jsonb_typeof(d->k) <> 'string' or length(d->>k) > 40) then return false; end if;
  end loop;
  if btrim(coalesce(d->>'n', '')) = '' or coalesce(d->>'in', '') !~ dt or coalesce(d->>'ty', '') !~ '^[dml]$'
     or coalesce(d->>'b', '') <> '' and d->>'b' !~ dt or coalesce(d->>'out', '') <> '' and d->>'out' !~ dt
     or coalesce(d->>'p', '') !~ '^[0-9+ -]{0,20}$' then return false; end if;
  foreach k in array array['w','ed','ex','li'] loop
    if d ? k and (jsonb_typeof(d->k) <> 'array' or jsonb_array_length(d->k) > 200) then return false; end if;
  end loop;
  for x in select value from jsonb_array_elements(coalesce(d->'w', '[]')) loop
    if jsonb_typeof(x) <> 'string' or x #>> '{}' !~ '^[A-Za-z0-9]{1,20}$' then return false; end if; end loop;
  for x in select value from jsonb_array_elements(coalesce(d->'ed', '[]')) loop
    if jsonb_typeof(x) <> 'object' or exists (select 1 from jsonb_object_keys(x) q where q <> all (array['k','t','d','h']))
       or coalesce(x->>'k', '') !~ '^(ba|fb|hi|ch|re|sp|ms)$' or coalesce(x->>'d', '') !~ dt or coalesce(x->>'t', '') !~ '^[A-Za-z0-9]{0,20}$'
       or jsonb_typeof(x->'h') is distinct from 'number' or (x->>'h')::numeric not between 0 and 100 then return false; end if; end loop;
  for x in select value from jsonb_array_elements(coalesce(d->'ex', '[]')) loop
    if jsonb_typeof(x) <> 'object' or exists (select 1 from jsonb_object_keys(x) q where q <> all (array['k','d']))
       or coalesce(x->>'k', '') !~ '^(pre|sp|ge)$' or coalesce(x->>'d', '') !~ dt then return false; end if; end loop;
  for x in select value from jsonb_array_elements(coalesce(d->'li', '[]')) loop
    if jsonb_typeof(x) <> 'object' or exists (select 1 from jsonb_object_keys(x) q where q <> all (array['n','e']))
       or jsonb_typeof(x->'n') is distinct from 'string' or length(x->>'n') not between 1 and 40
       or coalesce(x->>'e', '') <> '' and x->>'e' !~ dt then return false; end if; end loop;
  if d ? 'no' then
    if jsonb_typeof(d->'no') <> 'object' or exists (select 1 from jsonb_each(d->'no') q
      where q.key !~ '^[A-Za-z0-9:]{1,30}$' or jsonb_typeof(q.value) <> 'string' or length(q.value #>> '{}') not between 1 and 100) then return false; end if;
  end if;
  return true;
end $$;

create table if not exists public.workers (
  id uuid primary key,
  site text not null references public.sites(id),
  data jsonb not null check (private.worker_ok(data)),
  rev integer not null default 1,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now()
);
-- 한 현장에 이름과 생년월일이 같은 사람은 한 줄만
create unique index if not exists workers_one on public.workers
  (site, lower(regexp_replace(data->>'n', '\s+', '', 'g')), coalesce(data->>'b', ''));
alter table public.workers enable row level security;
revoke all on public.workers from public, anon, authenticated;
grant select on public.workers to authenticated;
grant all on public.workers to service_role;
drop policy if exists workers_read on public.workers;
create policy workers_read on public.workers for select to authenticated
  using ((select private.can('wk', 1)) and site = any((select private.my_sites())::text[]));

-- 작업마다 필요한 교육과 검진. 본사가 고친 것만 한 줄로 두고, 없으면 하이바의 기본 표를 쓴다
create table if not exists public.worker_rules (
  id smallint primary key check (id = 1),
  data jsonb not null check (jsonb_typeof(data) = 'array' and jsonb_array_length(data) between 1 and 100 and length(data::text) <= 32768),
  rev integer not null default 1,
  updated_at timestamptz not null default now()
);
alter table public.worker_rules enable row level security;
revoke all on public.worker_rules from public, anon, authenticated;
grant select on public.worker_rules to authenticated;
grant all on public.worker_rules to service_role;
drop policy if exists worker_rules_read on public.worker_rules;
create policy worker_rules_read on public.worker_rules for select to authenticated using ((select private.can('wk', 1)));

-- 여러 명을 한 번에 저장한다. 한 명이 막혀도 나머지는 저장된다. rev는 마지막으로 본 번호(새 사람은 0)
-- 결과: [{id, ok, rev}] 또는 [{id, err}], err는 bad 모양이 틀림, denied 권한 없음, conflict 다른 사람이 먼저 고침, dup 같은 사람이 이미 있음
create or replace function public.put_workers(rows jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb; o public.workers; e text; res jsonb := '[]'; ms text[] := private.my_sites(); i uuid; rv integer;
begin
  if not private.can('wk', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 300 then
    raise exception 'bad request' using errcode = '22023'; end if;
  for r in select value from jsonb_array_elements(rows) loop
    e := null; o := null; i := null;
    begin
      i := (r->>'id')::uuid; rv := coalesce((r->>'rev')::integer, 0);
    exception when others then i := null; end;
    if i is null or not private.worker_ok(r->'data') then e := 'bad';
    elsif not coalesce(r->>'site' = any(ms), false) then e := 'denied';
    else
      perform pg_advisory_xact_lock(hashtextextended('worker/' || i, 0));
      select * into o from public.workers w where w.id = i;
      if found and not (o.site = any(ms)) then e := 'denied';
      elsif found and o.site = r->>'site' and o.data = r->'data' then
        -- 답을 받지 못해 같은 내용을 다시 보낸 경우
        res := res || jsonb_build_object('id', i, 'ok', true, 'rev', o.rev); continue;
      elsif coalesce(o.rev, 0) <> rv then e := 'conflict'; end if;
    end if;
    if e is null then
      begin
        insert into public.workers as w (id, site, data, created_by, updated_by)
        values (i, r->>'site', r->'data', auth.uid(), auth.uid())
        on conflict (id) do update set site = excluded.site, data = excluded.data, rev = w.rev + 1,
          updated_by = excluded.updated_by, updated_at = now()
        returning * into o;
      exception when unique_violation then e := 'dup'; end;
    end if;
    res := res || case when e is null then jsonb_build_object('id', i, 'ok', true, 'rev', o.rev) else jsonb_build_object('id', r->>'id', 'err', e) end;
  end loop;
  return res;
end $$;

-- 완전히 지우는 것은 본사 안전팀만. 누구를 지웠는지 이름은 남기지 않고 지운 일만 남긴다
create or replace function public.delete_worker(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare o public.workers;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  delete from public.workers w where w.id = i and w.site = any(private.my_sites()) returning * into o;
  if o.id is null then return false; end if;
  insert into public.logs (uid, by_name, text)
  select p.id, coalesce(nullif(p.name, ''), p.login), left((select s.name from public.sites s where s.id = o.site) || ' 근로자 연명부에서 1명 완전 삭제', 500)
  from public.profiles p where p.id = auth.uid();
  return true;
end $$;

create or replace function public.put_worker_rules(d jsonb, r integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4037);
  if coalesce((select x.rev from public.worker_rules x), 0) <> r then raise exception 'conflict'; end if;
  insert into public.worker_rules as x (id, data) values (1, d)
  on conflict (id) do update set data = excluded.data, rev = x.rev + 1, updated_at = now() returning x.rev into n;
  return n;
end $$;

revoke all on function private.worker_ok(jsonb) from public, anon, authenticated;
revoke all on function public.put_workers(jsonb), public.delete_worker(uuid), public.put_worker_rules(jsonb, integer) from public, anon;
grant execute on function public.put_workers(jsonb), public.delete_worker(uuid), public.put_worker_rules(jsonb, integer) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '근로자 연명부 준비 완료' as "결과";

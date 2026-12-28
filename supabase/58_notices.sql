-- 하이바 서버 준비 58: 공지사항 (처음 화면 팝업, 읽고 확인)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표와 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- site가 비어 있으면(null) 전체 직원, 있으면 그 현장 직원에게 보인다. must는 중요 공지(읽고 확인), hq는 본사가 올린 것.
-- ver는 다시 확인받을 때만 올라간다. 확인 기록은 그때의 ver를 함께 남긴다
create table if not exists public.notices (
  id uuid primary key,
  site text references public.sites(id),
  must boolean not null default false,
  hq boolean not null default false,
  title text not null check (length(title) between 1 and 100),
  body text not null check (length(body) between 1 and 5000),
  date date not null,
  until date not null,
  closed boolean not null default false,
  ver integer not null default 1,
  by_name text not null default '',
  rev integer not null default 1,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now(),
  constraint notices_days check (until >= date and until - date <= 366),
  constraint notices_rrn check (title || ' ' || body !~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)')
);
create index if not exists notices_date on public.notices (date desc);

create table if not exists public.notice_reads (
  notice uuid not null references public.notices(id),
  uid uuid not null,
  ver integer not null,
  name text not null default '',
  at timestamptz not null default now(),
  primary key (notice, uid)
);

-- 본사 안전팀은 모두, 안전관리자와 현장소장은 담당 현장의 일반 공지만 쓴다. 관리감독자는 보기만 한다
create or replace function private.can_notice(s text, m boolean) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(private.my_role() = 0 or (private.my_role() in (1, 2) and not m and s is not null
    and s = any(private.my_sites()) and exists (select 1 from public.sites x where x.id = s and not x.deleted)), false)
$$;
revoke all on function private.can_notice(text, boolean) from public, anon;
grant execute on function private.can_notice(text, boolean) to authenticated;

alter table public.notices enable row level security;
alter table public.notice_reads enable row level security;
revoke all on public.notices, public.notice_reads from public, anon, authenticated;
grant select on public.notices, public.notice_reads to authenticated;
grant all on public.notices, public.notice_reads to service_role;

-- 다른 현장의 공지와 아직 시작하지 않은 공지는 보이지 않는다. 시작 전 공지는 쓸 수 있는 사람에게만 보인다
drop policy if exists notices_read on public.notices;
create policy notices_read on public.notices for select to authenticated using (
  (select private.my_role()) = 0
  or ((select private.my_role()) is not null and (site is null or site = any((select private.my_sites())::text[]))
    and (date <= (now() at time zone 'Asia/Seoul')::date or (not hq and private.can_notice(site, must)))));
-- 누가 확인했는지는 본사 안전팀만 보고, 다른 사람은 자기 것만 본다
drop policy if exists notice_reads_read on public.notice_reads;
create policy notice_reads_read on public.notice_reads for select to authenticated
  using ((select private.my_role()) is not null and ((select private.my_role()) = 0 or uid = (select auth.uid())));

-- 저장. rev는 마지막으로 본 번호(새 공지는 0). 어느 곳의 공지인지는 나중에 바꿀 수 없다. again이면 모두 다시 확인한다
create or replace function public.put_notice(p jsonb) returns public.notices
language plpgsql security definer set search_path = '' as $$
declare o public.notices; r integer := coalesce((p->>'rev')::integer, 0); s text := nullif(p->>'site', '');
  m boolean := coalesce((p->>'must')::boolean, false); c boolean := coalesce((p->>'closed')::boolean, false); n text;
begin
  if not private.can_notice(s, m) then raise exception 'not allowed' using errcode = '42501'; end if;
  select coalesce(nullif(x.name, ''), x.login) into n from public.profiles x where x.id = auth.uid();
  perform pg_advisory_xact_lock(hashtextextended('notice/' || (p->>'id'), 0));
  select * into o from public.notices x where x.id = (p->>'id')::uuid;
  if not found then
    if r <> 0 then raise exception 'conflict'; end if;
    insert into public.notices (id, site, must, hq, title, body, date, until, by_name, created_by, updated_by)
    values ((p->>'id')::uuid, s, m, private.my_role() = 0, btrim(p->>'title'), btrim(p->>'body', E' \n\r\t'),
      (p->>'date')::date, (p->>'until')::date, n, auth.uid(), auth.uid())
    returning * into o;
    return o;
  end if;
  if o.site is distinct from s or not private.can_notice(o.site, o.must) or (o.hq and private.my_role() <> 0) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if o.rev <> r and not (r = 0 and o.rev = 1 and o.created_by = auth.uid()) then raise exception 'conflict'; end if;
  update public.notices x set must = m, title = btrim(p->>'title'), body = btrim(p->>'body', E' \n\r\t'),
    date = (p->>'date')::date, until = (p->>'until')::date, closed = c,
    ver = x.ver + (case when coalesce((p->>'again')::boolean, false) then 1 else 0 end),
    rev = x.rev + (case when r = 0 then 0 else 1 end), updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  return o;
end $$;

-- 확인한 기록이 있는 공지는 지우지 않는다. 게시 종료만 한다
create or replace function public.delete_notice(i uuid, r integer) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.notices;
begin
  select * into o from public.notices x where x.id = i for update;
  if not found then return; end if;
  if not private.can_notice(o.site, o.must) or (o.hq and private.my_role() <> 0) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if o.rev <> r then raise exception 'conflict'; end if;
  if exists (select 1 from public.notice_reads x where x.notice = i) then raise exception 'has reads'; end if;
  delete from public.notices x where x.id = i;
end $$;

-- 읽고 확인. 자기에게 온 중요 공지만, 지금 내용(ver)을 본 것만 남긴다. 처음 확인한 시각은 바뀌지 않는다
create or replace function public.read_notice(i uuid, v integer) returns boolean
language plpgsql security definer set search_path = '' as $$
declare o public.notices; n text;
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into o from public.notices x where x.id = i for share;
  if not found or not o.must or o.ver <> v or o.date > (now() at time zone 'Asia/Seoul')::date
    or (o.site is not null and not o.site = any(private.my_sites())) then return false; end if;
  select coalesce(nullif(x.name, ''), x.login) into n from public.profiles x where x.id = auth.uid();
  insert into public.notice_reads as t (notice, uid, ver, name) values (i, auth.uid(), v, n)
  on conflict (notice, uid) do update set ver = excluded.ver, name = excluded.name, at = now() where t.ver < excluded.ver;
  return true;
end $$;

-- 백업에서 되살리기. 본사 안전팀만. 서버에 있는 것은 건드리지 않는다
create or replace function public.restore_notices(rows jsonb, reads jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer; nm text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_typeof(reads) is distinct from 'array'
    or jsonb_array_length(rows) > 200 or jsonb_array_length(reads) > 2000 then raise exception 'bad request' using errcode = '22023'; end if;
  insert into public.notices (id, site, must, hq, title, body, date, until, closed, ver, by_name, created_by, created_at, updated_by)
  select x.id, x.site, coalesce(x.must, false), coalesce(x.hq, false), x.title, x.body, x.date, x.until, coalesce(x.closed, false),
    coalesce(x.ver, 1), left(coalesce(x.by_name, ''), 80), auth.uid(), coalesce(x.created_at, now()), auth.uid()
  from jsonb_populate_recordset(null::public.notices, rows) x
  where x.site is null or exists (select 1 from public.sites s where s.id = x.site)
  on conflict do nothing;
  get diagnostics c = row_count;
  insert into public.notice_reads (notice, uid, ver, name, at)
  select x.notice, x.uid, x.ver, left(coalesce(x.name, ''), 80), coalesce(x.at, now())
  from jsonb_populate_recordset(null::public.notice_reads, reads) x
  where exists (select 1 from public.notices n where n.id = x.notice)
  on conflict do nothing;
  if c > 0 then
    select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
    insert into public.logs (uid, by_name, text) values (auth.uid(), nm, '백업에서 공지 ' || c || '건 되살림');
  end if;
  return c;
end $$;

revoke all on function public.put_notice(jsonb), public.delete_notice(uuid, integer), public.read_notice(uuid, integer),
  public.restore_notices(jsonb, jsonb) from public, anon;
grant execute on function public.put_notice(jsonb), public.delete_notice(uuid, integer), public.read_notice(uuid, integer),
  public.restore_notices(jsonb, jsonb) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '공지사항 준비 완료' as "결과";

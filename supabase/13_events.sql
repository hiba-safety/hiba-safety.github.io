-- 하이바 서버 준비 13: 본사와 현장 일정
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

-- 안전관리자와 현장소장은 담당 현장 일정을 쓰고, 관리감독자는 보기만 한다. 하이바 설정의 '역할별 권한'에서 바꾼다
insert into public.perms (role, view, level)
values (1, 'cal', 2), (2, 'cal', 2), (3, 'cal', 1)
on conflict do nothing;

-- site가 비어 있으면(null) 본사 일정
create table if not exists public.events (
  id uuid primary key,
  site text references public.sites(id),
  date date not null,
  until date not null,
  tm text check (tm ~ '^([01]\d|2[0-3]):[0-5]\d$'),
  title text not null check (length(title) between 1 and 100),
  memo text not null default '' check (length(memo) <= 500),
  by_name text not null default '',
  rev integer not null default 1,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now(),
  check (until >= date and until - date <= 366)
);
create index if not exists events_date on public.events (date, until);

-- 본사 일정은 본사 안전팀만, 현장 일정은 그 현장을 맡고 '일정' 작성 권한이 있는 사람만 쓴다.
-- 본사 안전팀도 현장 일정은 보기만 한다
create or replace function private.can_event(s text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(case when s is null then private.my_role() = 0
    else private.my_role() between 1 and 3 and private.can('cal', 2) and s = any(private.my_sites())
      and exists (select 1 from public.sites x where x.id = s and not x.deleted) end, false)
$$;
revoke all on function private.can_event(text) from public, anon, authenticated;

alter table public.events enable row level security;
revoke all on public.events from public, anon, authenticated;
grant select on public.events to authenticated;
grant all on public.events to service_role;
drop policy if exists events_read on public.events;
create policy events_read on public.events for select to authenticated
  using ((select private.can('cal', 1)) and (site is null or site = any((select private.my_sites())::text[])));

-- 저장. rev는 마지막으로 본 번호(새 일정은 0). 어느 곳의 일정인지는 나중에 바꿀 수 없다
create or replace function public.put_event(p jsonb) returns public.events
language plpgsql security definer set search_path = '' as $$
declare o public.events; r integer := coalesce((p->>'rev')::integer, 0); s text := nullif(p->>'site', '');
  d date := (p->>'date')::date; u date := coalesce(nullif(p->>'until', '')::date, (p->>'date')::date); n text;
begin
  if not private.can_event(s) then raise exception 'not allowed' using errcode = '42501'; end if;
  select coalesce(nullif(x.name, ''), x.login) into n from public.profiles x where x.id = auth.uid();
  perform pg_advisory_xact_lock(hashtextextended('event/' || (p->>'id'), 0));
  select * into o from public.events x where x.id = (p->>'id')::uuid;
  if not found then
    if r <> 0 then raise exception 'conflict'; end if;
    insert into public.events (id, site, date, until, tm, title, memo, by_name, created_by, updated_by)
    values ((p->>'id')::uuid, s, d, u, nullif(p->>'tm', ''), btrim(p->>'title'), btrim(coalesce(p->>'memo', '')),
      n, auth.uid(), auth.uid())
    returning * into o;
    return o;
  end if;
  if o.site is distinct from s then raise exception 'not allowed' using errcode = '42501'; end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if o.rev <> r and not (r = 0 and o.rev = 1 and o.created_by = auth.uid()) then
    raise exception 'conflict'; end if;
  update public.events x set date = d, until = u, tm = nullif(p->>'tm', ''), title = btrim(p->>'title'),
    memo = btrim(coalesce(p->>'memo', '')), by_name = n,
    rev = x.rev + (case when r = 0 then 0 else 1 end), updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  return o;
end $$;

create or replace function public.delete_event(i uuid, r integer) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.events;
begin
  select * into o from public.events x where x.id = i for update;
  if not found then return; end if;
  if not private.can_event(o.site) then raise exception 'not allowed' using errcode = '42501'; end if;
  if o.rev <> r then raise exception 'conflict'; end if;
  delete from public.events x where x.id = i;
end $$;

revoke all on function public.put_event(jsonb), public.delete_event(uuid, integer) from public, anon;
grant execute on function public.put_event(jsonb), public.delete_event(uuid, integer) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '일정 준비 완료' as "결과";

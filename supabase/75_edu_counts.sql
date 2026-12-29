-- 하이바 서버 준비 75: 현장이 주마다 적는 안전교육 인원
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- 안전관리자와 현장소장은 담당 현장의 것을 적는다. 관리감독자는 하이바 설정의 '역할별 권한'에서 연다. 본사 안전보건팀은 모두 본다
insert into public.perms (role, view, level) values (1, 'edw', 2), (2, 'edw', 2), (3, 'edw', 0) on conflict do nothing;

-- 한 현장의 한 주(월요일 날짜)에 한 줄. data: {교육: {t 대상인원, d 수강인원, m 미수강 대응방안}}. 이름은 적지 않는다
create table if not exists public.edu_counts (
  site text not null references public.sites(id),
  week date not null check (extract(isodow from week) = 1),
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) <= 8000
    and data::text !~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)'),
  rev integer not null default 1,
  by_name text not null default '',
  updated_by uuid,
  updated_at timestamptz not null default now(),
  primary key (site, week)
);
alter table public.edu_counts enable row level security;
revoke all on public.edu_counts from public, anon, authenticated;
grant select on public.edu_counts to authenticated;
grant all on public.edu_counts to service_role;
drop policy if exists edu_counts_read on public.edu_counts;
create policy edu_counts_read on public.edu_counts for select to authenticated
  using ((select private.can('edw', 1)) and site = any((select private.my_sites())::text[]));

-- 저장. r은 마지막으로 본 번호(새 것은 0). 그사이 다른 사람이 고쳤으면 막는다. n은 백업에서 되살릴 때의 작성자 이름(본사만)
create or replace function public.put_edu_count(s text, w date, d jsonb, r integer, n text default '') returns integer
language plpgsql security definer set search_path = '' as $$
declare v integer; b text;
begin
  if not private.can('edw', 2) or not coalesce(s = any(private.my_sites()), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('edu_count/' || s || '/' || w, 0));
  if coalesce((select x.rev from public.edu_counts x where x.site = s and x.week = w), 0) is distinct from r then raise exception 'conflict'; end if;
  select coalesce(nullif(p.name, ''), p.login) into b from public.profiles p where p.id = auth.uid();
  if n <> '' and private.my_role() = 0 then b := left(n, 40); end if;
  insert into public.edu_counts as x (site, week, data, by_name, updated_by) values (s, w, d, coalesce(b, ''), auth.uid())
  on conflict (site, week) do update set data = excluded.data, rev = x.rev + 1, by_name = excluded.by_name, updated_by = excluded.updated_by, updated_at = now()
  returning x.rev into v;
  return v;
end $$;
revoke all on function public.put_edu_count(text, date, jsonb, integer, text) from public, anon;
grant execute on function public.put_edu_count(text, date, jsonb, integer, text) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '안전교육 인원 준비 완료' as "결과";

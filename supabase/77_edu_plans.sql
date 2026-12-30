-- 하이바 서버 준비 77: 팀별 교육일정(계획)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- 현장 일정과 같이 안전관리자와 현장소장은 담당 현장의 것을 고치고, 관리감독자는 보기만 한다. 본사 안전보건팀은 모두 고칠 수 있다
insert into public.perms (role, view, level) values (1, 'edp', 2), (2, 'edp', 2), (3, 'edp', 1) on conflict do nothing;

-- 한 현장의 한 달(1일 날짜)에 한 줄. 줄이 없으면 화면이 만든 초안이 보인다. 계획일 뿐이고 교육을 실시한 기록이 아니다
-- data: {L: [{i, t 팀, j 공종, k 교육 종류, d 날짜, tm 시각, h 시간, c 교육내용, m 메모}]}
create table if not exists public.edu_plans (
  site text not null references public.sites(id),
  month date not null check (extract(day from month) = 1),
  data jsonb not null check (jsonb_typeof(data) = 'object' and jsonb_typeof(data->'L') = 'array'
    and jsonb_array_length(data->'L') <= 200 and length(data::text) <= 200000
    and data::text !~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)'),
  rev integer not null default 1,
  by_name text not null default '',
  updated_by uuid,
  updated_at timestamptz not null default now(),
  primary key (site, month)
);
alter table public.edu_plans enable row level security;
revoke all on public.edu_plans from public, anon, authenticated;
grant select on public.edu_plans to authenticated;
grant all on public.edu_plans to service_role;
drop policy if exists edu_plans_read on public.edu_plans;
create policy edu_plans_read on public.edu_plans for select to authenticated
  using ((select private.can('edp', 1)) and site = any((select private.my_sites())::text[]));

-- 저장. r은 마지막으로 본 번호(새 것은 0). 그사이 다른 사람이 고쳤으면 막는다. d가 null이면 저장한 일정을 지워 초안으로 되돌린다.
-- n은 백업에서 되살릴 때의 작성자 이름(본사만)
create or replace function public.put_edu_plan(s text, m date, d jsonb, r integer, n text default '') returns integer
language plpgsql security definer set search_path = '' as $$
declare v integer; b text;
begin
  if not private.can('edp', 2) or not coalesce(s = any(private.my_sites()), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('edu_plan/' || s || '/' || m, 0));
  if coalesce((select x.rev from public.edu_plans x where x.site = s and x.month = m), 0) is distinct from r then raise exception 'conflict'; end if;
  if d is null or jsonb_typeof(d) = 'null' then delete from public.edu_plans x where x.site = s and x.month = m; return 0; end if;
  select coalesce(nullif(p.name, ''), p.login) into b from public.profiles p where p.id = auth.uid();
  if n <> '' and private.my_role() = 0 then b := left(n, 40); end if;
  insert into public.edu_plans as x (site, month, data, by_name, updated_by) values (s, m, d, coalesce(b, ''), auth.uid())
  on conflict (site, month) do update set data = excluded.data, rev = x.rev + 1, by_name = excluded.by_name, updated_by = excluded.updated_by, updated_at = now()
  returning x.rev into v;
  return v;
end $$;
revoke all on function public.put_edu_plan(text, date, jsonb, integer, text) from public, anon;
grant execute on function public.put_edu_plan(text, date, jsonb, integer, text) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '팀별 교육일정 준비 완료' as "결과";

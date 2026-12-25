-- 하이바 서버 준비 38: 안전보건팀 조직도
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표와 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- 이름과 연락처가 있어 처음에는 본사 안전팀만 보고 쓴다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level) values (1, 'org', 0), (2, 'org', 0), (3, 'org', 0) on conflict do nothing;

-- 조직도는 회사에 하나라 한 줄에 통째로 둔다. 칸의 모양은 화면(orwash)이 고르고, 서버는 크기와 주민등록번호만 막는다
create table if not exists public.org_chart (
  id smallint primary key check (id = 1),
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) <= 262144
    and data::text !~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)'),
  rev integer not null default 1,
  updated_by uuid,
  updated_at timestamptz not null default now()
);
alter table public.org_chart enable row level security;
revoke all on public.org_chart from public, anon, authenticated;
grant select on public.org_chart to authenticated;
grant all on public.org_chart to service_role;
drop policy if exists org_chart_read on public.org_chart;
create policy org_chart_read on public.org_chart for select to authenticated using ((select private.can('org', 1)));

-- 저장. r은 마지막으로 본 번호(처음은 0). 그사이 다른 사람이 고쳤으면 막고, 화면이 새로 받아 다시 고친다
create or replace function public.put_org(d jsonb, r integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if not private.can('org', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4038);
  if coalesce((select x.rev from public.org_chart x), 0) is distinct from r then raise exception 'conflict'; end if;
  insert into public.org_chart as x (id, data, updated_by) values (1, d, auth.uid())
  on conflict (id) do update set data = excluded.data, rev = x.rev + 1, updated_by = excluded.updated_by, updated_at = now()
  returning x.rev into n;
  return n;
end $$;
revoke all on function public.put_org(jsonb, integer) from public, anon;
grant execute on function public.put_org(jsonb, integer) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '안전보건팀 조직도 준비 완료' as "결과";

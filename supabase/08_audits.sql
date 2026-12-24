-- 하이바 서버 준비 8: 삼성인정제 점검 보고서
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

-- 처음에는 본사 안전팀만 쓰고 본다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level)
values (1, 'sam', 0), (2, 'sam', 0), (3, 'sam', 0)
on conflict do nothing;

-- dept: 부서별 점검표 종류. 지금은 안전부서(safety) 하나이고, 다른 부서도 이 표에 함께 둔다
create table if not exists public.audits (
  id uuid primary key,
  dept text not null default 'safety' check (dept ~ '^[a-z]{1,20}$'),
  site text not null references public.sites(id),
  date date not null,
  data jsonb not null default '{}' check (jsonb_typeof(data) = 'object' and length(data::text) <= 131072),
  deleted boolean not null default false,
  rev integer not null default 1,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now()
);
create index if not exists audits_date on public.audits (dept, date);

alter table public.audits enable row level security;
revoke all on public.audits from public, anon, authenticated;
grant select on public.audits to authenticated;
grant all on public.audits to service_role;
drop policy if exists audits_read on public.audits;
create policy audits_read on public.audits for select to authenticated
  using ((select private.can('sam', 1)) and site = any((select private.my_sites())::text[]));

-- 저장. rev는 마지막으로 본 번호(새 보고서는 0). 그사이 다른 사람이 고쳤으면 막는다
create or replace function public.put_audit(p jsonb) returns public.audits
language plpgsql security definer set search_path = '' as $$
declare o public.audits; r integer := coalesce((p->>'rev')::integer, 0); ms text[] := private.my_sites();
begin
  if not private.can('sam', 2) or not coalesce(p->>'site' = any(ms), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('audit/' || (p->>'id'), 0));
  select * into o from public.audits x where x.id = (p->>'id')::uuid;
  if not found then
    if r <> 0 then raise exception 'conflict'; end if;
    insert into public.audits (id, dept, site, date, data, created_by, updated_by)
    values ((p->>'id')::uuid, coalesce(p->>'dept', 'safety'), p->>'site', (p->>'date')::date,
      coalesce(p->'data', '{}'), auth.uid(), auth.uid())
    returning * into o;
    return o;
  end if;
  if not (o.site = any(ms)) then raise exception 'not allowed' using errcode = '42501'; end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if o.rev <> r and not (r = 0 and o.rev = 1 and o.created_by = auth.uid()) then
    raise exception 'conflict'; end if;
  update public.audits x set site = p->>'site', date = (p->>'date')::date, data = coalesce(p->'data', '{}'),
    deleted = coalesce((p->>'deleted')::boolean, false),
    rev = x.rev + (case when r = 0 then 0 else 1 end), updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  return o;
end $$;

revoke all on function public.put_audit(jsonb) from public, anon;
grant execute on function public.put_audit(jsonb) to authenticated;

-- 보고서 사진과 서명은 files 보관함의 현장/sam/ 아래에 둔다
drop policy if exists hiba_sam_read on storage.objects;
create policy hiba_sam_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 2) = 'sam' and (select private.can('sam', 1))
    and split_part(name, '/', 1) = any((select private.my_sites())::text[]));
drop policy if exists hiba_sam_add on storage.objects;
create policy hiba_sam_add on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and split_part(name, '/', 2) = 'sam' and (select private.can('sam', 2))
    and split_part(name, '/', 1) = any((select private.my_sites())::text[]));

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '삼성인정제 준비 완료' as "결과";

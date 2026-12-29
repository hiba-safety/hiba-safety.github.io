-- 하이바 서버 준비 73: 현장 직원의 가족 비상연락처
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 것은 바뀌지 않습니다.
-- 본사 안전보건팀과 그 현장의 안전관리자, 현장소장만 볼 수 있다. 관리감독자, 다른 현장, 근로자(QR)에게는 보내지 않는다.
-- 조직도(audits)에 함께 두면 관리감독자도 받게 되므로 표를 따로 둔다.
begin;

create table if not exists public.site_family (
  site text not null references public.sites(id) on delete cascade,
  name text not null check (length(name) between 1 and 40),
  rel text not null default '' check (length(rel) <= 20),
  tel text not null check (length(tel) between 1 and 20),
  updated_by uuid,
  updated_at timestamptz not null default now(),
  primary key (site, name)
);
alter table public.site_family enable row level security;
revoke all on public.site_family from public, anon, authenticated;
grant select on public.site_family to authenticated;

create or replace function private.family_ok(s text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(private.my_role() in (0, 1, 2) and private.can('sorg', l) and s = any(private.my_sites()), false)
$$;
revoke all on function private.family_ok(text, integer) from public, anon;
grant execute on function private.family_ok(text, integer) to authenticated, service_role;

drop policy if exists site_family_read on public.site_family;
create policy site_family_read on public.site_family for select to authenticated using (private.family_ok(site, 1));

-- p: [{n 직원 이름, r 관계, t 번호}]. 바뀐 사람만 보내고, 번호가 비어 있으면 그 사람의 것을 지운다
create or replace function public.put_family(s text, p jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare e jsonb;
begin
  if not private.family_ok(s, 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(p) is distinct from 'array' or jsonb_array_length(p) > 300 then raise exception 'bad input' using errcode = '22023'; end if;
  for e in select v from jsonb_array_elements(p) v loop
    if coalesce(btrim(e->>'t'), '') = '' then
      delete from public.site_family f where f.site = s and f.name = e->>'n';
    else
      insert into public.site_family as f (site, name, rel, tel, updated_by) values (s, e->>'n', coalesce(btrim(e->>'r'), ''), btrim(e->>'t'), auth.uid())
      on conflict (site, name) do update set rel = excluded.rel, tel = excluded.tel, updated_by = excluded.updated_by, updated_at = now();
    end if;
  end loop;
end $$;
revoke all on function public.put_family(text, jsonb) from public, anon;
grant execute on function public.put_family(text, jsonb) to authenticated;

commit;

notify pgrst, 'reload schema';

select '가족 비상연락처 준비 완료' as "결과";

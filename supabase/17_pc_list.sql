-- 하이바 서버 준비 17: PC에만 있는 파일의 이름 목록
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 파일은 올리지 않고 이름만 둡니다. 본사 안전팀이 다른 PC에서도 어떤 파일이 어느 폴더에 있는지 찾을 때 씁니다.
begin;

-- 한 줄이 PC 한 대의 폴더 하나. data는 파일 경로 목록
create table if not exists public.pc_lists (
  dev text primary key check (dev ~ '^[a-z0-9]{8,40}$'),
  name text not null check (length(name) between 1 and 200),
  data jsonb not null check (jsonb_typeof(data) = 'array' and length(data::text) <= 6000000),
  by_name text not null default '',
  updated_by uuid,
  at timestamptz not null default now()
);

alter table public.pc_lists enable row level security;
revoke all on public.pc_lists from public, anon, authenticated;
grant select on public.pc_lists to authenticated;
grant all on public.pc_lists to service_role;
drop policy if exists pc_lists_read on public.pc_lists;
create policy pc_lists_read on public.pc_lists for select to authenticated
  using ((select private.my_role()) = 0 and (select private.can('sam', 1)));

create or replace function public.put_pc_list(d text, n text, files jsonb) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(files) is distinct from 'array' or jsonb_array_length(files) > 20000
    or exists (select 1 from jsonb_array_elements(files) x where jsonb_typeof(x) <> 'string') then
    raise exception 'bad request' using errcode = '22023'; end if;
  insert into public.pc_lists as t (dev, name, data, by_name, updated_by, at)
  select d, n, files, coalesce(nullif(p.name, ''), p.login), p.id, now() from public.profiles p where p.id = auth.uid()
  on conflict (dev) do update set name = excluded.name, data = excluded.data, by_name = excluded.by_name,
    updated_by = excluded.updated_by, at = excluded.at;
end $$;
revoke all on function public.put_pc_list(text, text, jsonb) from public, anon;
grant execute on function public.put_pc_list(text, text, jsonb) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select 'PC 파일 목록 준비 완료' as "결과";

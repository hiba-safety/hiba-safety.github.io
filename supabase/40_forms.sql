-- 하이바 서버 준비 40: 지정서·점검표 양식을 현장 계정도 저장하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다.
-- 23번을 먼저 실행해야 합니다. 08, 22, 23번 가운데 하나를 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

do $$ begin
  if to_regprocedure('private.diary_file(text)') is null then raise exception '23번(23_diaries.sql)을 먼저 실행해 주세요'; end if;
end $$;

-- 처음 권한: 안전관리자와 현장소장은 작성, 관리감독자는 볼 수 없다(생년월일이 들어가는 서류가 있다). 하이바 설정의 '역할별 권한'에서 바꿀 수 있다
insert into public.perms (role, view, level) values (1, 'apt', 2), (2, 'apt', 2), (3, 'apt', 0) on conflict do nothing;

-- 23번과 같고, ap로 시작하는 서류(지정서, 확인서, 교육일지, 점검표)는 apt 권한을 본다
create or replace function private.audit_can(dept text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can(case when dept = 'sup' then 'dsup' when dept = 'chief' then 'dchief' when dept like 'ap%' then 'apt' else 'sam' end, l)
$$;
drop policy if exists audits_read on public.audits;
create policy audits_read on public.audits for select to authenticated
  using (site = any((select private.my_sites())::text[]) and case
    when dept = 'sup' then (select private.can('dsup', 1)) when dept = 'chief' then (select private.can('dchief', 1))
    when dept like 'ap%' then (select private.can('apt', 1)) else (select private.can('sam', 1)) end);

-- 사진, 서명, 첨부한 PDF는 files 보관함의 현장/apt/ 아래에 둔다.
-- 이 파일을 실행하기 전이나 백업에서 되살릴 때 현장/sam/에 들어간 것은 그 서류에 적혀 있는 것만 볼 수 있다
create or replace function private.form_file(n text) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can('apt', 1) and exists (select 1 from public.audits a where a.dept like 'ap%' and not a.deleted
    and a.site = split_part(n, '/', 1) and a.site = any(private.my_sites())
    and position('"f:' || n || '"' in a.data::text) > 0)
$$;
drop policy if exists hiba_form_read on storage.objects;
create policy hiba_form_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and case split_part(name, '/', 2) when 'apt' then (select private.can('apt', 1)) when 'sam' then private.form_file(name) else false end);
drop policy if exists hiba_form_add on storage.objects;
create policy hiba_form_add on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and split_part(name, '/', 2) = 'apt' and (select private.can('apt', 2)));

-- 현장 계정이 다른 서류의 사진 이름을 적어 꺼내 볼 수 없게, 새로 적는 사진은 현장/apt/ 아래의 것만 받는다
create or replace function private.guard_form() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o text := case when tg_op = 'UPDATE' then old.data::text else '' end;
begin
  if new.dept not like 'ap%' or auth.uid() is null or private.my_role() = 0 then return new; end if;
  if exists (select 1 from regexp_matches(new.data::text, '(f:[^"]*)', 'g') m
    where m[1] ~ '^f:[^"/]*/[a-z]+/' and split_part(m[1], '/', 2) <> 'apt' and position('"' || m[1] || '"' in o) = 0) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return new;
end $$;
drop trigger if exists hiba_guard_form on public.audits;
create trigger hiba_guard_form before insert or update on public.audits
  for each row execute function private.guard_form();

revoke all on function private.audit_can(text, integer), private.form_file(text), private.guard_form() from public, anon;
grant execute on function private.audit_can(text, integer), private.form_file(text) to authenticated, service_role;

commit;

-- 바뀐 권한을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '지정서·점검표 준비 완료' as "결과";

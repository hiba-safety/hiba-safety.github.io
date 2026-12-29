-- 하이바 서버 준비 66: 현장마다 쓰는 안전보건조직도, 비상연락체계, 업무분장표, 작업중지권 리스트
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다.
-- 40번과 64번을 먼저 실행해야 합니다. 08, 22, 23, 40번 가운데 하나를 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

do $$ begin
  if to_regprocedure('private.form_file(text)') is null or to_regprocedure('private.org_people(jsonb)') is null then
    raise exception '40번과 62번을 먼저 실행해 주세요'; end if;
end $$;

-- 처음 권한: 안전관리자, 현장소장, 관리감독자 모두 자기 담당 현장의 것을 작성. 하이바 설정의 '역할별 권한'에서 바꿀 수 있다
insert into public.perms (role, view, level) values (1, 'sorg', 2), (2, 'sorg', 2), (3, 'sorg', 2) on conflict do nothing;

-- 40번과 같고, so로 시작하는 서류(soorg 조직도, soem 비상연락체계, sorr 업무분장표, sostop 작업중지권 리스트)는 sorg 권한을 본다
create or replace function private.audit_can(dept text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can(case when dept = 'sup' then 'dsup' when dept = 'chief' then 'dchief' when dept like 'ap%' then 'apt'
    when dept like 'so%' then 'sorg' else 'sam' end, l)
$$;
drop policy if exists audits_read on public.audits;
create policy audits_read on public.audits for select to authenticated
  using (site = any((select private.my_sites())::text[]) and case
    when dept = 'sup' then (select private.can('dsup', 1)) when dept = 'chief' then (select private.can('dchief', 1))
    when dept like 'ap%' then (select private.can('apt', 1)) when dept like 'so%' then (select private.can('sorg', 1))
    else (select private.can('sam', 1)) end);

-- 첨부한 PDF는 files 보관함의 현장/sorg/ 아래에 둔다. 백업에서 되살려 현장/sam/에 들어간 것은 그 서류에 적힌 것만 볼 수 있다
create or replace function private.sorg_file(n text) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can('sorg', 1) and exists (select 1 from public.audits a where a.dept like 'so%' and not a.deleted
    and a.site = split_part(n, '/', 1) and a.site = any(private.my_sites())
    and position('"f:' || n || '"' in a.data::text) > 0)
$$;
drop policy if exists hiba_sorg_read on storage.objects;
create policy hiba_sorg_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and case split_part(name, '/', 2) when 'sorg' then (select private.can('sorg', 1)) when 'sam' then private.sorg_file(name) else false end);
drop policy if exists hiba_sorg_add on storage.objects;
create policy hiba_sorg_add on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and split_part(name, '/', 2) = 'sorg' and (select private.can('sorg', 2)));

-- 현장 계정은 다른 서류의 사진 이름을 적을 수 없고, 다른 종류의 서류를 이 종류로 바꾸거나 이 종류를 다른 종류로 바꿀 수 없다
create or replace function private.guard_sorg() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o text := case when tg_op = 'UPDATE' then old.data::text else '' end;
begin
  if new.dept not like 'so%' or auth.uid() is null or private.my_role() = 0 then return new; end if;
  if new.dept not in ('soorg', 'soem', 'sorr', 'sostop') or exists (select 1 from regexp_matches(new.data::text, '(f:[^"]*)', 'g') m
    where m[1] ~ '^f:[^"/]*/[a-z]+/' and split_part(m[1], '/', 2) <> 'sorg' and position('"' || m[1] || '"' in o) = 0) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return new;
end $$;
drop trigger if exists hiba_guard_sorg on public.audits;
create trigger hiba_guard_sorg before insert or update on public.audits
  for each row execute function private.guard_sorg();

-- 안전보건팀 조직도에서 이 현장 인원과 본사 인원을 불러온다. 채용 구분은 누구에게도 보내지 않는다(62번의 org_people)
create or replace function public.sorg_people(s text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; c jsonb;
begin
  if not private.can('sorg', 1) or not private.can('org', 1) or not coalesce(s = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  select o.data into d from public.org_chart o;
  select e.v into c from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality e(v, i)
    where e.v->>'si' = s order by e.i limit 1;
  return jsonb_build_object('on', c is not null, 'h', coalesce(c->>'h', ''),
    'p', coalesce((select jsonb_agg(p.v - 'q' order by g.i, p.i) from jsonb_array_elements(case when jsonb_typeof(c->'g') = 'array' then c->'g' else '[]' end) with ordinality g(v, i),
      jsonb_array_elements(private.org_people(g.v->'p')) with ordinality p(v, i)), '[]'),
    'hq', coalesce((select jsonb_agg(p.v - 'q' order by p.i) from jsonb_array_elements(private.org_people(d->'hq'->'p')) with ordinality p(v, i)), '[]'));
end $$;

revoke all on function private.audit_can(text, integer), private.sorg_file(text), private.guard_sorg() from public, anon;
grant execute on function private.audit_can(text, integer), private.sorg_file(text) to authenticated, service_role;
revoke all on function public.sorg_people(text) from public, anon;
grant execute on function public.sorg_people(text) to authenticated;

commit;

-- 바뀐 권한을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '현장 안전보건조직도 준비 완료' as "결과";

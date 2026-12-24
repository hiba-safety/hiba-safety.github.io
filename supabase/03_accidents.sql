-- 하이바 서버 준비 3: 재해발생 현황
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 01_setup.sql을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

-- 처음에는 본사 안전팀만 본다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level)
values (1, 'acc', 0), (2, 'acc', 0), (3, 'acc', 0)
on conflict do nothing;

create or replace function private.kind_view(k text) returns text
language sql immutable set search_path = '' as $$
  select case k
    when 'work' then 'meet'   when 'wx' then 'meet'
    when 'tbm' then 'tbm'     when 'sign' then 'tbm'
    when 'check' then 'check' when 'tidy' then 'check'
    when 'op' then 'op'
    when 'equip' then 'eq'    when 'permit' then 'eq'
    when 'dwg' then 'dwg'     when 'ppe' then 'ppe'
    when 'appr' then 'doc'
    when 'cyc' then 'cyc'     when 'cd' then 'cyc'
    when 'case' then 'cases'
    when 'closed' then 'link' when 'tpl' then 'link'
    when 'setting' then 'set'
    when 'acc' then 'acc' end
$$;

create or replace function private.readable_kinds() returns text[]
language sql stable security definer set search_path = '' as $$
  select case when private.my_role() is null then '{}'::text[] else
    array['work','wx','tbm','sign','check','tidy','appr','case','closed','tpl','setting']
    || array(select k from unnest(array['op','equip','permit','dwg','ppe','cyc','cd','acc']) k
             where private.can(private.kind_view(k), 1)) end
$$;

-- 지난해 월별 재해 건수(setting의 accy)는 전체 현장을 보는 사람만 읽는다
create or replace function private.see_accy() returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can('acc', 1) and exists (
    select 1 from public.profiles p where p.id = auth.uid() and p.active and p.sites is null)
$$;
revoke all on function private.see_accy() from public, anon;
grant execute on function private.see_accy() to authenticated, service_role;

drop policy if exists records_read on public.records;
create policy records_read on public.records for select to authenticated
  using (kind = any((select private.readable_kinds())::text[])
    and (site is null or site = any((select private.my_sites())::text[]))
    and (kind <> 'setting' or id <> 'accy' or (select private.see_accy())));

-- 주민등록번호는 앞 7자리까지만 남긴다.
-- 재해 기록은 하이바가 내용을 비우는 방식으로 지운다. 예전 화면이 열린 기기가 모르고 보내는 삭제는 되돌린다
create or replace function private.acc_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.deleted then
    new.deleted := false;
    if tg_op = 'UPDATE' then new.data := old.data; end if;
  end if;
  if new.data ? 'rrn' then
    new.data := jsonb_set(new.data, '{rrn}',
      to_jsonb(coalesce(substring(new.data->>'rrn' from '^\d{6}-\d'), '')));
  end if;
  return new;
end $$;
revoke all on function private.acc_guard() from public, anon;
drop trigger if exists hiba_acc_guard on public.records;
create trigger hiba_acc_guard before insert or update on public.records
  for each row when (new.kind = 'acc' or (new.kind = 'setting' and new.id = 'accy'))
  execute function private.acc_guard();

commit;

select '재해발생 현황 준비 완료' as "결과";

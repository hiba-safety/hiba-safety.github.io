-- 하이바 서버 준비 23: 관리감독자, 현장소장 점검일지를 현장 계정이 쓰게 하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 22번을 먼저 실행해야 합니다. 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다.
-- 08, 12, 22번 가운데 하나를 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

do $$ begin
  if to_regprocedure('private.audit_can(text, integer)') is null then
    raise exception '22번(22_lock.sql)을 먼저 실행해 주세요'; end if;
end $$;

-- 처음 권한. dsup 관리감독자 일지, dchief 현장소장 일지. 하이바 설정의 '역할별 권한'에서 바꿀 수 있다
insert into public.perms (role, view, level)
values (1, 'dsup', 2), (2, 'dsup', 2), (3, 'dsup', 2), (1, 'dchief', 2), (2, 'dchief', 2), (3, 'dchief', 0)
on conflict do nothing;

-- 두 일지만 따로 권한을 보고, 다른 삼성 서류는 전처럼 sam 권한을 본다
create or replace function private.audit_can(dept text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can(case dept when 'sup' then 'dsup' when 'chief' then 'dchief' else 'sam' end, l)
$$;

drop policy if exists audits_read on public.audits;
create policy audits_read on public.audits for select to authenticated
  using (site = any((select private.my_sites())::text[]) and case dept
    when 'sup' then (select private.can('dsup', 1)) when 'chief' then (select private.can('dchief', 1))
    else (select private.can('sam', 1)) end);

-- 08번과 같고, 권한을 서류 종류마다 본다. 이미 있는 서류는 보낸 종류가 아니라 저장된 종류로 본다
create or replace function public.put_audit(p jsonb) returns public.audits
language plpgsql security definer set search_path = '' as $$
declare o public.audits; r integer := coalesce((p->>'rev')::integer, 0); ms text[] := private.my_sites();
begin
  if not private.audit_can(coalesce(p->>'dept', 'safety'), 2) or not coalesce(p->>'site' = any(ms), false) then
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
  if not (o.site = any(ms)) or not private.audit_can(o.dept, 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if o.rev <> r and not (r = 0 and o.rev = 1 and o.created_by = auth.uid()) then
    raise exception 'conflict'; end if;
  update public.audits x set site = p->>'site', date = (p->>'date')::date, data = coalesce(p->'data', '{}'),
    deleted = coalesce((p->>'deleted')::boolean, false),
    rev = x.rev + (case when r = 0 then 0 else 1 end), updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  return o;
end $$;

-- 점검일지를 누가 무엇까지 쓰는지. 본사 안전팀은 모두 쓴다
-- 관리감독자 일지: 관리감독자가 자기 것만 쓰고 작성 칸에 서명한다. 안전관리자와 현장소장은 검토와 승인만 한다
-- 현장소장 일지: 현장소장이 쓴다. 안전관리자는 검토와 승인만 한다
create or replace function private.check_diary() returns trigger
language plpgsql security definer set search_path = '' as $$
declare rl smallint := private.my_role(); ap constant text[] := array['sg_rv', 'sg_ok'];
begin
  if new.dept not in ('sup', 'chief') or auth.uid() is null or rl = 0 then return new; end if;
  if (new.dept = 'sup' and rl = 3) or (new.dept = 'chief' and rl = 2) then
    if new.dept = 'sup' then
      if tg_op = 'UPDATE' and old.created_by is distinct from auth.uid() then
        raise exception 'not allowed' using errcode = '42501'; end if;
      if tg_op = 'INSERT' and new.data ?| ap or tg_op = 'UPDATE' and
         ((new.data->'sg_rv') is distinct from (old.data->'sg_rv') or (new.data->'sg_ok') is distinct from (old.data->'sg_ok')) then
        raise exception 'not allowed' using errcode = '42501'; end if;
    end if;
    return new;
  end if;
  if rl not in (1, 2) or tg_op = 'INSERT' then raise exception 'not allowed' using errcode = '42501'; end if;
  -- 결재 취소(cancel_audit)는 이력을 남기므로 결재하는 사람도 할 수 있다
  if coalesce(current_setting('hiba.cancel', true), '') = old.id::text then return new; end if;
  if new.deleted is distinct from old.deleted or new.site is distinct from old.site or new.date is distinct from old.date
     or (new.data - ap) is distinct from (old.data - ap) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return new;
end $$;
drop trigger if exists hiba_diary on public.audits;
create trigger hiba_diary before insert or update on public.audits
  for each row execute function private.check_diary();

-- 결재 칸과 도장: 22번 함수에 두 일지의 칸만 더한다
do $do$
declare f text;
begin
  f := pg_get_functiondef('private.stamp_cells(text)'::regprocedure);
  if position('sg_rv' in f) = 0 then
    f := replace(f, $q$when dept = 'ref' then$q$, $q$when dept in ('sup', 'chief') then array['sg_w', 'sg_rv', 'sg_ok']
    when dept = 'ref' then$q$);
    if position('sg_rv' in f) = 0 then raise exception 'stamp_cells를 고치지 못했습니다'; end if;
    execute f; end if;
  f := pg_get_functiondef('public.use_stamp(text, text, text)'::regprocedure);
  if position('sg_(w|rv|ok)' in f) = 0 then
    f := replace(f, $q$if not private.can('sam', 2) or not coalesce(p_cell ~ $q$,
      $q$if not (case when p_cell ~ '^sg_(w|rv|ok)$' then private.can('dsup', 2) or private.can('dchief', 2) else private.can('sam', 2) end)
       or not coalesce(p_cell ~ '^sg_(w|rv|ok)$' or p_cell ~ $q$);
    if position('sg_(w|rv|ok)' in f) = 0 then raise exception 'use_stamp를 고치지 못했습니다'; end if;
    execute f; end if;
end $do$;

-- 일지의 사진과 서명은 files 보관함의 현장/dsup/, 현장/dchief/ 아래에 둔다.
-- 본사가 현장/sam/에 넣은 두 일지의 사진과 스캔본은 그 일지에 적혀 있는 것만 현장에서 볼 수 있다
create or replace function private.diary_file(n text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.audits a where a.dept in ('sup', 'chief') and not a.deleted
    and a.site = split_part(n, '/', 1) and a.site = any(private.my_sites()) and private.audit_can(a.dept, 1)
    and position('"f:' || n || '"' in a.data::text) > 0)
$$;
drop policy if exists hiba_diary_read on storage.objects;
create policy hiba_diary_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and case split_part(name, '/', 2) when 'dsup' then (select private.can('dsup', 1)) when 'dchief' then (select private.can('dchief', 1))
      when 'sam' then private.diary_file(name) else false end);
drop policy if exists hiba_diary_add on storage.objects;
create policy hiba_diary_add on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and case split_part(name, '/', 2) when 'dsup' then (select private.can('dsup', 2)) when 'dchief' then (select private.can('dchief', 2)) else false end);

revoke all on function private.audit_can(text, integer), private.check_diary(), private.diary_file(text) from public, anon;
grant execute on function private.audit_can(text, integer), private.diary_file(text) to authenticated, service_role;
revoke all on function public.put_audit(jsonb) from public, anon;
grant execute on function public.put_audit(jsonb) to authenticated;

commit;

-- 바뀐 권한을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '점검일지 준비 완료' as "결과";

-- 하이바 서버 준비 63: 현장의 삼성 안전인정제 메뉴에서 관리감독자, 현장소장 점검일지 스캔본을 첨부하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 23번과 34번을 먼저 실행해야 합니다. 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다.
-- 23번이나 34번을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
-- 바뀌는 것: 안전관리자와 현장소장이 종이로 쓴 두 점검일지의 스캔본을 올리고, 본사가 검토하기 전이면 지울 수 있다. 하이바에서 쓴 일지의 작성, 서명 권한은 그대로다.
begin;

do $$ begin
  if to_regprocedure('private.check_diary()') is null or to_regprocedure('public.put_scan(jsonb)') is null then
    raise exception '23번과 34번을 먼저 실행해 주세요'; end if;
end $$;

create or replace function public.put_scan(p jsonb) returns public.audits
language plpgsql security definer set search_path = '' as $$
declare o public.audits; s text := p->>'site'; nm text; f jsonb := p->'pages';
begin
  if not private.can('scan', 2) or not coalesce(s = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  -- 점검일지는 그 일지를 볼 수 있는 사람만 첨부한다
  if p->>'dept' in ('sup', 'chief') and not private.audit_can(p->>'dept', 1) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if not coalesce(p->>'dept' in ('ref', 'etc', 'sup', 'chief'), false) or jsonb_typeof(f) is distinct from 'array' then
    raise exception 'bad request' using errcode = '22023'; end if;
  if jsonb_array_length(f) not between 1 and 60 or length(coalesce(p->>'name', '')) not between 1 and 200 or length(coalesce(p->>'title', '')) > 80
     or p->>'dept' = 'etc' and btrim(coalesce(p->>'title', '')) = ''
     or exists (select 1 from jsonb_array_elements(f) e where jsonb_typeof(e) <> 'string'
       or left(e #>> '{}', length(s) + 8) <> 'f:' || s || '/scan/' or substr(e #>> '{}', length(s) + 9) !~ '^[A-Za-z0-9_-]{1,80}\.(jpg|png)$') then
    raise exception 'bad request' using errcode = '22023'; end if;
  select coalesce(nullif(x.name, ''), x.login) into nm from public.profiles x where x.id = auth.uid();
  perform pg_advisory_xact_lock(hashtextextended('audit/' || (p->>'id'), 0));
  select * into o from public.audits x where x.id = (p->>'id')::uuid;
  -- 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if found then
    if o.created_by = auth.uid() and o.site = s and o.data->'pdf'->'p' = f then return o; end if;
    raise exception 'conflict'; end if;
  perform set_config('hiba.scan', p->>'id', true);
  insert into public.audits (id, dept, site, date, data, created_by, updated_by)
  values ((p->>'id')::uuid, p->>'dept', s, (p->>'date')::date,
    jsonb_strip_nulls(jsonb_build_object('fin', 1, 'who', nm, 'title', nullif(btrim(p->>'title'), ''), 'pdf', jsonb_build_object('n', p->>'name', 'p', f))),
    auth.uid(), auth.uid()) returning * into o;
  perform set_config('hiba.scan', '', true);
  return o;
end $$;

create or replace function public.del_scan(p_audit uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare a public.audits;
begin
  perform pg_advisory_xact_lock(hashtextextended('audit/' || p_audit, 0));
  select * into a from public.audits x where x.id = p_audit and not x.deleted;
  if not found or not private.can('scan', 2) or not (a.site = any(private.my_sites())) or a.dept not in ('ref', 'etc', 'sup', 'chief')
     or a.dept in ('sup', 'chief') and not private.audit_can(a.dept, 1)
     or not coalesce(left(a.data->'pdf'->'p'->>0, length(a.site) + 8) = 'f:' || a.site || '/scan/', false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if exists (select 1 from public.reviews r where r.audit = p_audit) then raise exception 'reviewed'; end if;
  perform set_config('hiba.scan', p_audit::text, true);
  update public.audits x set deleted = true, rev = x.rev + 1, updated_by = auth.uid(), updated_at = now() where x.id = p_audit;
  perform set_config('hiba.scan', '', true);
end $$;

create or replace function private.check_diary() returns trigger
language plpgsql security definer set search_path = '' as $$
declare rl smallint := private.my_role(); ap constant text[] := array['sg_rv', 'sg_ok'];
begin
  if new.dept not in ('sup', 'chief') or auth.uid() is null or rl = 0 then return new; end if;
  -- 삼성 안전인정제 메뉴로 올리거나 지우는 스캔본(put_scan, del_scan)은 그 함수가 권한을 확인한다
  if coalesce(current_setting('hiba.scan', true), '') = new.id::text then return new; end if;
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

-- 점검일지 스캔본 그림은 현장/scan/에도 있다. 일지를 볼 수 있으면 그 일지에 적힌 그림도 볼 수 있다
drop policy if exists hiba_diary_read on storage.objects;
create policy hiba_diary_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and case split_part(name, '/', 2) when 'dsup' then (select private.can('dsup', 1)) when 'dchief' then (select private.can('dchief', 1))
      when 'sam' then private.diary_file(name) when 'scan' then private.diary_file(name) else false end);

revoke all on function private.check_diary() from public, anon;
revoke all on function public.put_scan(jsonb), public.del_scan(uuid) from public, anon;
grant execute on function public.put_scan(jsonb), public.del_scan(uuid) to authenticated;

commit;

notify pgrst, 'reload schema';

select '점검일지 스캔본 첨부 준비 완료' as "결과";

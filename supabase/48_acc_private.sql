-- 하이바 서버 준비 48: 재해 기록 가운데 공상은 본사 안전보건팀만 읽고 쓴다
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 저장된 기록은 바꾸거나 지우지 않습니다.
-- 01, 02, 03번을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

drop policy if exists records_read on public.records;
create policy records_read on public.records for select to authenticated
  using (kind = any((select private.readable_kinds())::text[])
    and (site is null or site = any((select private.my_sites())::text[]))
    and (kind <> 'setting' or id <> 'accy' or (select private.see_accy()))
    and (kind <> 'acc' or data->>'type' is distinct from '공상' or (select private.my_role()) = 0));

-- 다른 역할이 공상을 새로 넣거나, 이미 있는 공상을 고치거나, 다른 종류를 공상으로 바꾸는 것을 막는다.
-- denied는 저장된 내용을 돌려주지 않으므로 기록 번호를 알아도 내용이 새지 않는다
do $do$
declare
  f text := pg_get_functiondef('public.save_records(jsonb)'::regprocedure);
  a constant text := 'if found_old and (o.site is distinct from n.site or o.date is distinct from n.date) then e := ''denied'';';
  b constant text := a || E'\n      elsif k = ''acc'' and rl <> 0 and (coalesce(d->>''type'', '''') = ''공상'' or coalesce(o.data->>''type'', '''') = ''공상'') then e := ''denied'';';
begin
  if position('''공상''' in f) = 0 then
    if position(a in f) = 0 then raise exception 'save_records에서 넣을 자리를 찾지 못했습니다'; end if;
    execute replace(f, a, b);
  end if;
end $do$;

commit;

select '공상 기록 보호 준비 완료' as "결과";

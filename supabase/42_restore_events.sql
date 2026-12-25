-- 하이바 서버 준비 42: 백업 파일에서 본사와 현장 일정 되살리기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 13번이 먼저 실행되어 있어야 합니다.
-- 여러 번 실행해도 되고, 이미 저장된 일정은 바뀌지 않습니다. 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

do $$ begin
  if to_regclass('public.events') is null then raise exception '13번을 먼저 실행해 주세요'; end if;
end $$;

-- 본사 안전팀만 쓴다. 평소에는 본사가 현장 일정을 쓰지 못하므로(put_event) 되살릴 때만 쓰는 기능을 따로 둔다.
-- 서버에 없는 일정만 넣고, 있는 일정은 건드리지 않는다
create or replace function public.restore_events(rows jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer; ms text[] := private.my_sites(); nm text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 200 then raise exception 'bad request' using errcode = '22023'; end if;
  insert into public.events (id, site, date, until, tm, title, memo, by_name, created_by, updated_by)
  select (x->>'id')::uuid, nullif(x->>'site', ''), (x->>'date')::date, (x->>'until')::date, nullif(x->>'tm', ''), btrim(x->>'title'),
    btrim(coalesce(x->>'memo', '')), left(coalesce(x->>'by_name', ''), 80), auth.uid(), auth.uid()
  from jsonb_array_elements(rows) x
  where (nullif(x->>'site', '') is null or x->>'site' = any(ms))
    and x->>'date' ~ '^\d{4}-\d\d-\d\d$' and x->>'until' ~ '^\d{4}-\d\d-\d\d$'
    and length(btrim(coalesce(x->>'title', ''))) between 1 and 100 and length(coalesce(x->>'memo', '')) <= 500
  on conflict do nothing;
  get diagnostics c = row_count;
  if c > 0 then
    select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
    insert into public.logs (uid, by_name, text) values (auth.uid(), nm, '백업에서 일정 ' || c || '건 되살림');
  end if;
  return c;
end $$;

revoke all on function public.restore_events(jsonb) from public, anon;
grant execute on function public.restore_events(jsonb) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '일정 되살리기 준비 완료' as "결과";

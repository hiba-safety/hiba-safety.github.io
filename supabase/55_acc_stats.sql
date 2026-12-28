-- 하이바 서버 준비 55: 재해 기록은 본사 안전보건팀만 읽고 쓰고, 다른 역할은 건수와 통계만 받는다
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 저장된 기록은 바꾸거나 지우지 않습니다.
-- 48번과 52번을 먼저 실행해야 합니다. 01, 02, 03, 48, 52번을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

drop policy if exists records_read on public.records;
create policy records_read on public.records for select to authenticated
  using (kind = any((select private.readable_kinds())::text[])
    and (site is null or site = any((select private.my_sites())::text[]))
    and (kind <> 'setting' or id <> 'accy' or (select private.see_accy()))
    and (kind <> 'acc' or (select private.my_role()) = 0));

-- 48번이 save_records에 넣은 조건을 모든 재해 기록으로 넓힌다. denied는 저장된 내용을 돌려주지 않는다
do $do$
declare
  f text := pg_get_functiondef('public.save_records(jsonb)'::regprocedure);
  a constant text := 'elsif k = ''acc'' and rl <> 0 and (coalesce(d->>''type'', '''') = ''공상'' or coalesce(o.data->>''type'', '''') = ''공상'') then';
  b constant text := 'elsif k = ''acc'' and rl <> 0 then';
begin
  if position(b in f) = 0 then
    if position(a in f) = 0 then raise exception '48번을 먼저 실행해 주세요'; end if;
    execute replace(f, a, b);
  end if;
end $do$;

-- 재해자 서류도 본사 안전보건팀만
create or replace function private.acc_open(key text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can('acc', l) and private.my_role() = 0
$$;
revoke all on function private.acc_open(text, integer) from public, anon;
grant execute on function private.acc_open(text, integer) to authenticated, service_role;

-- 건수만 준다. 이름, 번호, 기록 번호는 없고, 한 사람의 여러 내용이 이어지지 않게 날짜·공종·진단 주수·재해형태를 따로 센다.
-- 볼 권한이 있는 사람의 담당 현장만 세고, 공상은 세지 않는다
--   d [현장, 재해일자, 종류, 건수], j [현장, 연도, 공종, 종류, 건수], o [현장, 연도, 주수 구간, 건수], f [현장, 연도, 재해형태, 건수],
--   m [현장, 조사표 제출일 미입력, 그 가운데 제출기한이 지난 건수]
create or replace function public.acc_stats() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare r jsonb; t text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD');
begin
  if not private.can('acc', 1) then raise exception 'not allowed' using errcode = '42501'; end if;
  with x as materialized (
    select c.site s, c.data->>'d' d, left(c.data->>'d', 4) y, coalesce(c.data->>'type', '') k,
      coalesce(nullif(btrim(c.data->>'job'), ''), '직종 없음') j, coalesce(nullif(btrim(c.data->>'form'), ''), '미입력') f,
      case when coalesce(c.data->>'off', '') !~ '^\d{1,6}(\.\d+)?$' then null else (c.data->>'off')::numeric end n,
      coalesce(c.data->>'sub', '') = '' ns
    from public.records c
    where c.kind = 'acc' and not c.deleted and not c.data ? 'del' and c.site = any(private.my_sites())
      and c.data->>'type' is distinct from '공상' and c.data->>'d' ~ '^\d{4}-\d\d-\d\d$' and c.data->>'d' <= t)
  select jsonb_build_object(
    'd', (select coalesce(jsonb_agg(jsonb_build_array(s, d, k, c) order by d, s, k), '[]') from (select s, d, k, count(*) c from x group by 1, 2, 3) q),
    'j', (select coalesce(jsonb_agg(jsonb_build_array(s, y, j, k, c) order by y, s, j, k), '[]') from (select s, y, j, k, count(*) c from x group by 1, 2, 3, 4) q),
    'o', (select coalesce(jsonb_agg(jsonb_build_array(s, y, b, c) order by y, s, b), '[]') from (select s, y,
      case when n is null then 6 when n < 1 then 0 when n < 7 then 1 when n <= 14 then 2 when n <= 28 then 3 when n <= 56 then 4 else 5 end b, count(*) c
      from x group by 1, 2, 3) q),
    'f', (select coalesce(jsonb_agg(jsonb_build_array(s, y, f, c) order by y, s, f), '[]') from (select s, y, f, count(*) c from x group by 1, 2, 3) q),
    'm', (select coalesce(jsonb_agg(jsonb_build_array(s, c, l) order by s), '[]') from (select s, count(*) c, count(*) filter (where
      case when pg_input_is_valid(d, 'date') then to_char(d::date + interval '1 month', 'YYYY-MM-DD') < t else false end) l
      from x where ns and k <> '출퇴근' group by 1) q)) into r;
  return r;
end $$;
revoke all on function public.acc_stats() from public, anon;
grant execute on function public.acc_stats() to authenticated;

commit;

select '재해 통계 준비 완료' as "결과";

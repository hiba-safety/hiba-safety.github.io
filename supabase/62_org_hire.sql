-- 하이바 서버 준비 62: 고용에 관한 표시(현채, 외주)는 본사 안전보건팀만 보기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 저장된 기록과 권한은 바뀌지 않습니다.
-- 58, 60, 61번 중 하나라도 다시 실행하면 이 파일을 맨 나중에 다시 실행합니다. 안 하면 현장 직원에게 다시 보입니다.
-- 이 파일을 다시 실행하면 64번(현장 직원의 인원 수정)을 그다음에 꼭 다시 실행합니다.
begin;

do $$ begin
  if to_regprocedure('private.org_people(jsonb)') is null then raise exception '58번을 먼저 실행해 주세요'; end if;
end $$;

-- 현장 직원에게 보내는 사람 칸에서 채용 구분(j)을 뺀다. 담당 칸에 외주나 현채라고 적은 것도 뺀다
create or replace function private.org_people(p jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', e.v->'id', 'n', e.v->'n', 'r', e.v->'r', 'p', e.v->'p',
    'q', e.v->'q', 's', e.v->'s',
    't', case when e.v->>'t' ~ '외주|현채' then null else e.v->'t' end)) order by e.i), '[]')
  from jsonb_array_elements(case when jsonb_typeof(p) = 'array' then p else '[]' end) with ordinality e(v, i)
  where jsonb_typeof(e.v) = 'object'
$$;
revoke all on function private.org_people(jsonb) from public, anon, authenticated;

-- 칸 이름의 '외주', '현채'도 뺀다(외주 행정 → 행정)
create or replace function public.org_view() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; n integer;
begin
  if not coalesce(private.can('org', 1), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  select o.data, o.rev into d, n from public.org_chart o;
  if d is null then return '{}'::jsonb; end if;
  return jsonb_build_object('rev', n, 'data', jsonb_strip_nulls(jsonb_build_object('t', d->'t', 'ceo', d->'ceo', 'd', d->'d', 'lg', d->'lg')) || jsonb_build_object(
    'hq', jsonb_build_object('n', d->'hq'->'n', 'p', private.org_people(d->'hq'->'p')),
    's', coalesce((select jsonb_agg(jsonb_build_object('id', s.v->'id', 'n', s.v->'n', 'h', s.v->'h', 'g',
        coalesce((select jsonb_agg(jsonb_build_object('id', g.v->'id', 'n', btrim(regexp_replace(coalesce(g.v->>'n', ''), '\s*(외주|현채)\s*', ' ', 'g')), 'p', private.org_people(g.v->'p')) order by g.i)
          from jsonb_array_elements(case when jsonb_typeof(s.v->'g') = 'array' then s.v->'g' else '[]' end) with ordinality g(v, i)), '[]')) order by s.i)
      from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality s(v, i)), '[]'),
    'w', '[]'::jsonb));
end $$;
revoke all on function public.org_view() from public, anon, authenticated;
grant execute on function public.org_view() to authenticated;

commit;

notify pgrst, 'reload schema';

select '조직도 고용 표시 가리기 준비 완료' as "결과";

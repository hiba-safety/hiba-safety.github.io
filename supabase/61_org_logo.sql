-- 하이바 서버 준비 61: 현장 직원이 보는 조직도에도 원청사 로고 보내기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 저장된 기록과 권한은 바뀌지 않습니다.
-- 58번이 먼저 실행되어 있어야 하고, 58번을 다시 실행하면 이 파일도 다시 실행합니다.
-- 이 파일을 다시 실행하면 62번(고용 표시 가리기), 63번(현장 직원의 인원 수정)을 차례로 맨 나중에 꼭 다시 실행합니다.
begin;

do $$ begin
  if to_regprocedure('private.org_people(jsonb)') is null then raise exception '58번을 먼저 실행해 주세요'; end if;
end $$;

-- 58번과 같고 원청사 로고(lg) 하나만 더한다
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
        coalesce((select jsonb_agg(jsonb_build_object('id', g.v->'id', 'n', g.v->'n', 'p', private.org_people(g.v->'p')) order by g.i)
          from jsonb_array_elements(case when jsonb_typeof(s.v->'g') = 'array' then s.v->'g' else '[]' end) with ordinality g(v, i)), '[]')) order by s.i)
      from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality s(v, i)), '[]'),
    'w', '[]'::jsonb));
end $$;
revoke all on function public.org_view() from public, anon, authenticated;
grant execute on function public.org_view() to authenticated;

commit;

notify pgrst, 'reload schema';

select '조직도 원청사 로고 준비 완료' as "결과";

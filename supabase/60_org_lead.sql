-- 하이바 서버 준비 60: 현장 직원이 보는 조직도에도 선임자 표시 보내기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 저장된 기록과 권한은 바뀌지 않습니다.
-- 58번이 먼저 실행되어 있어야 하고, 58번을 다시 실행하면 이 파일도 다시 실행합니다.
-- 이 파일을 다시 실행하면 62번(고용 표시 가리기), 63번(현장 직원의 인원 수정)을 차례로 맨 나중에 꼭 다시 실행합니다.
begin;

do $$ begin
  if to_regprocedure('private.org_people(jsonb)') is null then raise exception '58번을 먼저 실행해 주세요'; end if;
end $$;

-- 58번과 같고 선임자 표시(s) 하나만 더한다
create or replace function private.org_people(p jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', e.v->'id', 'n', e.v->'n', 'r', e.v->'r', 'p', e.v->'p',
    'q', e.v->'q', 's', e.v->'s', 'j', e.v->'j', 't', e.v->'t')) order by e.i), '[]')
  from jsonb_array_elements(case when jsonb_typeof(p) = 'array' then p else '[]' end) with ordinality e(v, i)
  where jsonb_typeof(e.v) = 'object'
$$;
revoke all on function private.org_people(jsonb) from public, anon, authenticated;

commit;

select '조직도 선임자 표시 준비 완료' as "결과";

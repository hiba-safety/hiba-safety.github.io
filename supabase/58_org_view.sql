-- 하이바 서버 준비 58: 현장 직원(안전관리자, 현장소장, 관리감독자)도 안전보건팀 조직도를 보기만 하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 이미 저장된 기록은 바뀌지 않습니다.
-- 38번이 먼저 실행되어 있어야 하고, 38번을 다시 실행하면 이 파일도 다시 실행합니다(읽기 규칙이 38번에도 있음).
-- 나중에 '역할별 권한'에서 어떤 역할의 조직도를 닫아 두었다면, 이 파일을 다시 실행할 때 다시 열리니 확인합니다.
-- 이 파일을 다시 실행하면 62번(고용 표시 가리기), 63번(현장 직원의 인원 수정)을 차례로 맨 나중에 꼭 다시 실행합니다.
begin;

do $$ begin
  if to_regclass('public.org_chart') is null then raise exception '38번을 먼저 실행해 주세요'; end if;
end $$;

-- 표를 통째로 읽는 것은 작성 권한이 있는 사람(본사)만. 표에는 배치 대기 인원과 가입할 때 적은 내용이 함께 있다
drop policy if exists org_chart_read on public.org_chart;
create policy org_chart_read on public.org_chart for select to authenticated using ((select private.can('org', 2)));

-- 사람마다 보여 줄 칸만 고른다: 이름, 직급, 연락처, 자격증 유무, 채용 구분, 담당
create or replace function private.org_people(p jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', e.v->'id', 'n', e.v->'n', 'r', e.v->'r', 'p', e.v->'p',
    'q', e.v->'q', 'j', e.v->'j', 't', e.v->'t')) order by e.i), '[]')
  from jsonb_array_elements(case when jsonb_typeof(p) = 'array' then p else '[]' end) with ordinality e(v, i)
  where jsonb_typeof(e.v) = 'object'
$$;
revoke all on function private.org_people(jsonb) from public, anon, authenticated;

-- 보기만 하는 사람이 받는 조직도. 배치 대기와 가입할 때 적은 내용(신청한 현장, 자격증 이름, 동의한 날)은 넣지 않는다
create or replace function public.org_view() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; n integer;
begin
  if not coalesce(private.can('org', 1), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  select o.data, o.rev into d, n from public.org_chart o;
  if d is null then return '{}'::jsonb; end if;
  return jsonb_build_object('rev', n, 'data', jsonb_strip_nulls(jsonb_build_object('t', d->'t', 'ceo', d->'ceo', 'd', d->'d')) || jsonb_build_object(
    'hq', jsonb_build_object('n', d->'hq'->'n', 'p', private.org_people(d->'hq'->'p')),
    's', coalesce((select jsonb_agg(jsonb_build_object('id', s.v->'id', 'n', s.v->'n', 'h', s.v->'h', 'g',
        coalesce((select jsonb_agg(jsonb_build_object('id', g.v->'id', 'n', g.v->'n', 'p', private.org_people(g.v->'p')) order by g.i)
          from jsonb_array_elements(case when jsonb_typeof(s.v->'g') = 'array' then s.v->'g' else '[]' end) with ordinality g(v, i)), '[]')) order by s.i)
      from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality s(v, i)), '[]'),
    'w', '[]'::jsonb));
end $$;
revoke all on function public.org_view() from public, anon, authenticated;
grant execute on function public.org_view() to authenticated;

-- 현장 직원에게 조회를 연다. 이미 더 높게 정해 둔 역할은 그대로 둔다
update public.perms set level = 1 where view = 'org' and role in (1, 2, 3) and level = 0;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '현장 직원 조직도 조회 준비 완료' as "결과";

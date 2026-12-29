-- 하이바 서버 준비 71: 현장 조직도를 부서와 작업팀으로 자세히
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 67번을 먼저 실행해야 하고, 66번이나 67번을 다시 실행하면 이 파일도 맨 나중에 다시 실행합니다.
begin;

-- 근로자에게 보여도 되는 것만 추린 조직도(67번에 칸 종류 k와 작업팀 총무 이름 cn을 더함). 전화번호와 팀원 명단은 보내지 않는다
create or replace function private.site_org_public(s text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare a public.audits;
begin
  select x.* into a from public.audits x where x.dept = 'soorg' and x.site = s and not x.deleted and x.data->'pdf' is null
    order by x.date desc, x.updated_at desc limit 1;
  return jsonb_build_object('date', a.date, 'b', coalesce((select jsonb_agg(jsonb_build_object('n', b.v->'n', 'l', b.v->'l', 'k', b.v->'k', 'p', coalesce(
      (select jsonb_agg(jsonb_build_object('n', p.v->'n', 'r', p.v->'r', 't', p.v->'t', 'cn', p.v->'cn') order by p.i)
        from jsonb_array_elements(case when jsonb_typeof(b.v->'p') = 'array' then b.v->'p' else '[]' end) with ordinality p(v, i)), '[]')) order by b.i)
    from jsonb_array_elements(case when jsonb_typeof(a.data->'c'->'b') = 'array' then a.data->'c'->'b' else '[]' end) with ordinality b(v, i)), '[]'));
end $$;

-- 불러올 인원이 안전보건팀 조직도의 어느 칸(서류, 필드)에 있는지도 함께 준다(67번에 g를 더함). 채용 구분은 보내지 않으므로 칸 이름의 외주도 뺀다
create or replace function public.sorg_people(s text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; c jsonb;
begin
  if not private.can('sorg', 1) or not private.can('org', 1) or not coalesce(s = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  select o.data into d from public.org_chart o;
  select e.v into c from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality e(v, i)
    where e.v->>'si' = s order by e.i limit 1;
  return jsonb_build_object('on', c is not null, 'h', coalesce(c->>'h', ''),
    'p', coalesce((select jsonb_agg((p.v - 'q') || jsonb_build_object('g', case when g.v->>'n' ~ '외주|현채' then '' else coalesce(g.v->>'n', '') end) order by g.i, p.i) from jsonb_array_elements(case when jsonb_typeof(c->'g') = 'array' then c->'g' else '[]' end) with ordinality g(v, i),
      jsonb_array_elements(private.org_people(g.v->'p')) with ordinality p(v, i)), '[]'),
    'u', coalesce((select jsonb_agg(jsonb_build_object('n', u.name, 'l', u.role) order by u.role desc, u.name) from public.profiles u
      where u.active and u.role in (1, 2, 3) and coalesce(u.name, '') <> '' and s = any(u.sites)), '[]'),
    'hq', coalesce((select jsonb_agg(p.v - 'q' order by p.i) from jsonb_array_elements(private.org_people(d->'hq'->'p')) with ordinality p(v, i)), '[]'));
end $$;

commit;

notify pgrst, 'reload schema';

select '현장 조직도 부서와 작업팀 준비 완료' as "결과";

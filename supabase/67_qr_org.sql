-- 하이바 서버 준비 67: 근로자가 현장 QR로 그 현장의 안전보건조직도 보기, 불러오기에 그 현장 계정의 이름 더하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 66번을 먼저 실행해야 하고, 66번을 다시 실행하면 이 파일도 다시 실행합니다. QR은 로그인 없이 열리므로 칸 이름, 이름, 직급, 담당만 보내고 전화번호는 보내지 않습니다.
begin;

-- 근로자에게 보여도 되는 것만 추린 조직도: {date, b:[{n 칸 이름, l 줄, p:[{n 이름, r 직급, t 담당}]}]}. 근로자 화면은 모두 이 함수를 쓴다
create or replace function private.site_org_public(s text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare a public.audits;
begin
  select x.* into a from public.audits x where x.dept = 'soorg' and x.site = s and not x.deleted and x.data->'pdf' is null
    order by x.date desc, x.updated_at desc limit 1;
  return jsonb_build_object('date', a.date, 'b', coalesce((select jsonb_agg(jsonb_build_object('n', b.v->'n', 'l', b.v->'l', 'p', coalesce(
      (select jsonb_agg(jsonb_build_object('n', p.v->'n', 'r', p.v->'r', 't', p.v->'t') order by p.i)
        from jsonb_array_elements(case when jsonb_typeof(b.v->'p') = 'array' then b.v->'p' else '[]' end) with ordinality p(v, i)), '[]')) order by b.i)
    from jsonb_array_elements(case when jsonb_typeof(a.data->'c'->'b') = 'array' then a.data->'c'->'b' else '[]' end) with ordinality b(v, i)), '[]'));
end $$;
revoke all on function private.site_org_public(text) from public, anon, authenticated;

create or replace function public.qr_org(t text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s text;
begin
  select k.site into s from public.qr_keys k join public.sites z on z.id = k.site where k.token = t and not z.deleted;
  if not found then return jsonb_build_object('err', 'token'); end if;
  return private.site_org_public(s);
end $$;
revoke all on function public.qr_org(text) from public;
grant execute on function public.qr_org(text) to anon, authenticated;

-- 조직도에 넣을 인원을 불러올 때 이 현장에 계정이 있는 안전관리자, 현장소장, 관리감독자의 이름도 함께 준다(그 현장 담당자에게만)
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
    'p', coalesce((select jsonb_agg(p.v - 'q' order by g.i, p.i) from jsonb_array_elements(case when jsonb_typeof(c->'g') = 'array' then c->'g' else '[]' end) with ordinality g(v, i),
      jsonb_array_elements(private.org_people(g.v->'p')) with ordinality p(v, i)), '[]'),
    'u', coalesce((select jsonb_agg(jsonb_build_object('n', u.name, 'l', u.role) order by u.role desc, u.name) from public.profiles u
      where u.active and u.role in (1, 2, 3) and coalesce(u.name, '') <> '' and s = any(u.sites)), '[]'),
    'hq', coalesce((select jsonb_agg(p.v - 'q' order by p.i) from jsonb_array_elements(private.org_people(d->'hq'->'p')) with ordinality p(v, i)), '[]'));
end $$;

commit;

notify pgrst, 'reload schema';

select '근로자 조직도 보기 준비 완료' as "결과";

-- 하이바 서버 준비 64: 현장 직원(안전관리자, 현장소장, 관리감독자)이 자기 담당 현장의 조직도 인원을 수정하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 저장된 기록과 권한은 바뀌지 않습니다.
-- 62번이 먼저 실행되어 있어야 합니다. 38, 58, 60, 61, 62번 중 하나라도 다시 실행하면 이 파일을 맨 나중에 다시 실행합니다.
-- 조직도의 현장(s)에 적힌 si(하이바 현장 번호)가 담당 현장과 같아야 고칠 수 있습니다. si는 본사가 '현장 수정'에서 고릅니다.
begin;

do $$ begin
  if to_regprocedure('private.org_people(jsonb)') is null then raise exception '62번을 먼저 실행해 주세요'; end if;
end $$;

-- 지금 로그인한 사람이 고칠 수 있는 현장인지. 역할별 권한에서 조직도를 닫은 역할은 고칠 수도 없다
create or replace function private.org_mine(si text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(si is not null and private.my_role() between 1 and 3 and private.can('org', 1) and si = any(private.my_sites())
    and exists (select 1 from public.sites x where x.id = si and not x.deleted), false)
$$;
revoke all on function private.org_mine(text) from public, anon, authenticated;

-- 62번과 같고, 고칠 수 있는 현장에 e를 붙인다
create or replace function public.org_view() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d jsonb; n integer;
begin
  if not coalesce(private.can('org', 1), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  select o.data, o.rev into d, n from public.org_chart o;
  if d is null then return '{}'::jsonb; end if;
  return jsonb_build_object('rev', n, 'data', jsonb_strip_nulls(jsonb_build_object('t', d->'t', 'ceo', d->'ceo', 'd', d->'d', 'lg', d->'lg')) || jsonb_build_object(
    'hq', jsonb_build_object('n', d->'hq'->'n', 'p', private.org_people(d->'hq'->'p')),
    's', coalesce((select jsonb_agg(jsonb_build_object('id', s.v->'id', 'n', s.v->'n', 'h', s.v->'h', 'e', private.org_mine(s.v->>'si'), 'g',
        coalesce((select jsonb_agg(jsonb_build_object('id', g.v->'id', 'n', btrim(regexp_replace(coalesce(g.v->>'n', ''), '\s*(외주|현채)\s*', ' ', 'g')), 'p', private.org_people(g.v->'p')) order by g.i)
          from jsonb_array_elements(case when jsonb_typeof(s.v->'g') = 'array' then s.v->'g' else '[]' end) with ordinality g(v, i)), '[]')) order by s.i)
      from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality s(v, i)), '[]'),
    'w', '[]'::jsonb));
end $$;
revoke all on function public.org_view() from public, anon, authenticated;
grant execute on function public.org_view() to authenticated;

-- 한 사람만 고친다. 조직도를 통째로 받지 않으므로 다른 현장이나 본사가 그사이 고친 것을 덮어쓰지 않는다.
-- a: add 추가, save 수정과 이동, del 빼기(지우지 않고 본사의 배치 대기로 보낸다)
-- s: 조직도의 현장 번호. d: {id 사람, k 놓을 칸, b 이 사람 앞에 놓기(없으면 맨 뒤), p 보이는 칸들, w 고치기 전에 화면에 보이던 칸들}
-- 현장 직원에게 안 보이는 칸(채용 구분, 자격증 이름 등)은 건드리지 않는다
create or replace function public.org_site_edit(a text, s text, d jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare o jsonb; si integer; gi integer; ti integer; pi integer; cur jsonb; np jsonb; v jsonb; l jsonb; n integer; at integer; pid text := d->>'id'; f text; x text;
begin
  if a is null or a not in ('add', 'save', 'del') or pid is null or pid !~ '^\w{1,24}$' or length(d::text) > 4000 then raise exception 'bad'; end if;
  perform pg_advisory_xact_lock(4038);
  select c.data into o from public.org_chart c where c.id = 1 for update;
  select (e.i - 1)::integer into si from jsonb_array_elements(case when jsonb_typeof(o->'s') = 'array' then o->'s' else '[]' end) with ordinality e(v, i)
    where e.v->>'id' = s and private.org_mine(e.v->>'si') limit 1;
  if si is null then raise exception 'not allowed' using errcode = '42501'; end if;
  -- 이 현장 안에서 사람을 찾는다
  select (g.i - 1)::integer, (p.i - 1)::integer, p.v into gi, pi, cur
    from jsonb_array_elements(o->'s'->si->'g') with ordinality g(v, i), jsonb_array_elements(g.v->'p') with ordinality p(v, i) where p.v->>'id' = pid limit 1;
  if a = 'add' then
    if jsonb_path_exists(o, '$.** ? (@.id == $i)', jsonb_build_object('i', pid)) then raise exception 'conflict'; end if;
    cur := jsonb_build_object('id', pid);
  else
    if cur is null then raise exception 'conflict'; end if;
    -- 화면에 보이던 것과 다르면 그사이 다른 사람이 고친 것이다
    v := private.org_people(jsonb_build_array(cur))->0;
    foreach f in array array['n', 'r', 'p', 't', 'q', 's'] loop
      x := coalesce(v->>f, ''); if f = 'r' and x = '사원' then x := '기사'; end if;
      if x <> coalesce(d->'w'->>f, '') then raise exception 'conflict'; end if;
    end loop;
  end if;
  if a = 'del' then
    np := cur;
  else
    np := cur;
    foreach f in array array['n', 'r', 'p', 't'] loop
      x := btrim(regexp_replace(coalesce(d->'p'->>f, ''), '\s+', ' ', 'g'));
      if length(x) > (case when f in ('r', 'p') then 20 else 40 end) or (f = 'n' and x = '') then raise exception 'bad'; end if;
      if x ~ '외주|현채' then raise exception 'word'; end if;
      if f = 't' and coalesce(cur->>'t', '') ~ '외주|현채' then
        if x = '' then continue; end if; -- 안 보이는 담당은 그대로 둔다
        if not np ? 'j' then np := np || jsonb_build_object('j', case when cur->>'t' ~ '외주' then 'o' else 'h' end); end if;
      end if;
      np := case when x = '' then np - f else np || jsonb_build_object(f, x) end;
    end loop;
    foreach f in array array['q', 's'] loop
      np := case when d->'p'->>f = '1' then np || jsonb_build_object(f, 1) else np - f end;
    end loop;
    select (g.i - 1)::integer into ti from jsonb_array_elements(o->'s'->si->'g') with ordinality g(v, i) where g.v->>'id' = d->>'k' limit 1;
    if ti is null then raise exception 'conflict'; end if;
  end if;
  -- 외주 칸에서 나가는 사람은 외주 표시를 사람에게 남긴다
  if gi is not null and coalesce(o->'s'->si->'g'->gi->>'n', '') ~ '외주' and not np ? 'j' and (a = 'del' or coalesce(o->'s'->si->'g'->ti->>'n', '') !~ '외주') then
    np := np || jsonb_build_object('j', 'o');
  end if;
  if gi is not null then o := o #- array['s', si::text, 'g', gi::text, 'p', pi::text]; end if;
  if a = 'del' then
    l := case when jsonb_typeof(o->'w') = 'array' then o->'w' else '[]' end;
    if jsonb_array_length(l) >= 300 then raise exception 'full'; end if;
    o := jsonb_set(o, '{w}', l || jsonb_build_array(np));
  else
    l := case when jsonb_typeof(o->'s'->si->'g'->ti->'p') = 'array' then o->'s'->si->'g'->ti->'p' else '[]' end;
    if jsonb_array_length(l) >= 300 then raise exception 'full'; end if;
    select (e.i - 1)::integer into at from jsonb_array_elements(l) with ordinality e(v, i) where e.v->>'id' = d->>'b' limit 1;
    l := case when at is null then l || jsonb_build_array(np) else jsonb_insert(l, array[at::text], np) end;
    o := jsonb_set(o, array['s', si::text, 'g', ti::text, 'p'], l);
  end if;
  o := jsonb_set(o, '{d}', to_jsonb(to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD')));
  update public.org_chart c set data = o, rev = c.rev + 1, updated_by = auth.uid(), updated_at = now() where c.id = 1 returning c.rev into n;
  return n;
end $$;
revoke all on function public.org_site_edit(text, text, jsonb) from public, anon;
grant execute on function public.org_site_edit(text, text, jsonb) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '현장 직원 조직도 수정 준비 완료' as "결과";

-- 하이바 서버 준비 49: 휴대폰 QR의 TBM 화면에 같은 위험요인의 지난 점검 결과를 보인다
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 저장된 기록은 바꾸지 않습니다.
-- 02, 06, 11번 가운데 하나를 다시 실행했다면 18, 32, 33번 다음에 이 파일도 다시 실행합니다.
-- 근로자에게는 결과(지켜짐, 고침, 미조치)와 날짜만 준다. 사진, 점검자 이름, 메모는 주지 않는다
begin;

-- 재사용이 의심되는 사진인지. 본사 판단(cd의 rv)이 있으면 그것을 따른다
create or replace function private.qr_sus(o jsonb) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select r.data->>'v' is distinct from 'ok' from public.records r
      where r.kind = 'cd' and not r.deleted
        and r.id = regexp_replace(o->>'img', '^f:([^/]+)/[^/]+/(\w+)\.\w+$', '\1|rv|\2')),
    coalesce(o->>'dup', '') not in ('', 'false') and coalesce(o->>'ok', '') in ('', 'false'))
$$;

-- 작업의 위험요인 순서대로 {s: 0 지켜짐, 1 고침, 2 미조치, d: 날짜} 또는 null. 화면의 tbmres와 같은 규칙
create or replace function private.qr_res(wid text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(case when p.s is null then 'null'::jsonb else jsonb_build_object('s', p.s,
      'd', to_char(to_timestamp(p.ms / 1000.0) at time zone 'Asia/Seoul', 'YYYY-MM-DD')) end order by a.n), '[]')
  from public.records w
  cross join lateral jsonb_array_elements(case when jsonb_typeof(w.data->'haz') = 'array' then w.data->'haz' else '[]' end)
    with ordinality a(h, n)
  left join lateral (
    select q.s, q.ms from (
      select case when c.data->>'res' = '조치필요' and jsonb_typeof(c.data->'fix') is distinct from 'object' then 2
                  when jsonb_typeof(c.data->'fix') = 'object' then 1 else 0 end as s,
             case when coalesce(c.data->'fix'->>'at', c.data->>'at') ~ '^[0-9]+$'
                  then coalesce(c.data->'fix'->>'at', c.data->>'at')::numeric end as ms,
             x.date as wd, c.updated_at as up, c.data as d
      from public.records x
      cross join lateral jsonb_array_elements(case when jsonb_typeof(x.data->'haz') = 'array' then x.data->'haz' else '[]' end)
        with ordinality b(h, j)
      join public.records c on c.kind = 'check' and c.id = x.id || '/' || (b.j - 1) and not c.deleted
      where x.kind = 'work' and not x.deleted and x.site = w.site and x.data->>'type' = w.data->>'type'
        and x.date <= w.date and x.date >= to_char(w.date::date - 30, 'YYYY-MM-DD')
        and coalesce(b.h->>'k', b.h->>'b', b.h->>'r') = coalesce(a.h->>'k', a.h->>'b', a.h->>'r')
    ) q
    where q.ms is not null and (q.s = 2 or not (private.qr_sus(q.d)
      or (q.s = 1 and private.qr_sus(q.d->'fix'))))
    order by (q.s = 2) desc, q.wd desc, (q.d->>'at') desc, q.up desc
    limit 1
  ) p on true
  where w.kind = 'work' and w.id = wid and not w.deleted
$$;
revoke all on function private.qr_sus(jsonb), private.qr_res(text) from public, anon, authenticated;

-- 지금 쓰는 qr_open(06 또는 11번, 33번)에 결과 칸만 더한다
do $do$
declare
  f text := pg_get_functiondef('public.qr_open(text)'::regprocedure);
  b constant text := 'jsonb_build_object(''id'', w.id, ''data'', w.data,';
begin
  if position('private.qr_res(' in f) = 0 then
    if position(b in f) = 0 then raise exception 'qr_open에서 고칠 자리를 찾지 못했습니다'; end if;
    execute replace(f, b, b || ' ''res'', private.qr_res(w.id),');
  end if;
end $do$;

commit;

select 'TBM 지난 점검 결과 준비 완료' as "결과";

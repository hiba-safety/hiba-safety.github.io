-- 하이바 서버 준비 18: 백업에서 삭제한 기록 되살리기, QR 하루 한도 낮추기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 이 파일을 실행하는 것만으로 바뀌는 기록은 없습니다.
begin;

-- 삭제한 기록을 백업의 내용으로 되살린다. 본사 안전팀만 쓸 수 있고, 삭제하지 않은 기록은 건드리지 않는다.
-- 결재가 시작된 날의 작업, TBM, 서명, 점검, 정리정돈, 날씨는 되살리지 않는다(결재한 서류가 달라지므로). 결과는 되살린 건수
create or replace function public.restore_records(rows jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare r jsonb; o public.records; c integer := 0;
begin
  if private.my_role() is distinct from 0::smallint then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 500 then
    raise exception 'bad request' using errcode = '22023'; end if;

  -- 작업을 먼저 되살려야 그 서명과 점검이 붙는다
  for r in select value from jsonb_array_elements(rows) order by (value->>'kind' = 'work') desc loop
    if jsonb_typeof(r->'data') is distinct from 'object' or length((r->'data')::text) > 65536 then
      raise exception 'bad record' using errcode = '22023'; end if;
    select * into o from public.records x where x.kind = r->>'kind' and x.id = r->>'id';
    if not found or o.kind = 'appr' or o.site is distinct from r->>'site' or o.date is distinct from r->>'date'
       or not (o.deleted or (o.kind = 'acc' and o.data ? 'del')) then continue; end if;

    -- 같은 날 서류의 결재와 겹치지 않게 차례로 처리한다(save_records와 같은 순서)
    if o.site is not null and o.date is not null then
      perform pg_advisory_xact_lock(hashtextextended(o.site || '|' || o.date, 0)); end if;
    perform pg_advisory_xact_lock(hashtextextended(o.kind || '/' || o.id, 1));
    if o.kind in ('work','wx','tbm','sign','check','tidy') and exists (
      select 1 from public.records a where a.kind = 'appr' and a.id = o.site || '|' || o.date
        and not a.deleted and a.data ? 'safe') then continue; end if;
    if o.kind in ('tbm','sign','check') and not exists (
      select 1 from public.records w where w.kind = 'work' and w.id = o.parent and not w.deleted) then continue; end if;

    update public.records x set data = r->'data', deleted = false, rev = x.rev + 1,
      updated_at = clock_timestamp(), updated_by = auth.uid()
    where x.kind = o.kind and x.id = o.id and (x.deleted or (x.kind = 'acc' and x.data ? 'del'));
    if not found then continue; end if;
    c := c + 1;
    -- 작업만 지워지고 남아 있던 서명과 점검도 다른 기기가 다시 받게 한다
    if o.kind = 'work' then
      update public.records x set rev = x.rev + 1, updated_at = clock_timestamp()
      where x.parent = o.id and x.kind in ('tbm','sign','check') and not x.deleted; end if;
  end loop;
  return c;
end $$;

revoke all on function public.restore_records(jsonb) from public, anon;
grant execute on function public.restore_records(jsonb) to authenticated;

-- QR로 하루에 받는 수와 크기를 낮춘다. 장난으로 채워도 현장 한 곳에서 하루 30MB를 넘지 않는다.
-- 의견 100 -> 40건(사진 420000 -> 250000자), 보호구 500 -> 300건, TBM 서명 1000 -> 600건(서명 60000 -> 20000자)
-- 지금 쓰는 qr_send(06번 또는 11번)의 숫자만 바꾼다. 06번과 11번 파일에도 같은 숫자를 적어 두었다.
do $do$
declare f text := pg_get_functiondef('public.qr_send(text, jsonb)'::regprocedure);
begin
  f := replace(f, 'then 420000 else 60000 end', 'then 250000 else 20000 end');
  f := replace(f, $q$when 'op' then 100 when 'ppe' then 500 else 1000 end$q$, $q$when 'op' then 40 when 'ppe' then 300 else 600 end$q$);
  if position('then 250000 else 20000 end' in f) = 0 or position($q$when 'op' then 40 when 'ppe' then 300 else 600 end$q$ in f) = 0 then
    raise exception 'qr_send의 한도를 찾지 못했습니다'; end if;
  execute f;
end $do$;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '되살리기와 QR 한도 준비 완료' as "결과";

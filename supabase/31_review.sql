-- 하이바 서버 준비 31: 재사용 의심 사진은 본사 안전팀만 판단, 빠진 것이 있는 결재는 확인을 남겨야 저장
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 이미 있는 기능은 고치지 않습니다. 24번과 어느 쪽을 먼저 실행해도 됩니다.
begin;

-- 그날 서류에 빠진 것이 있는지. 화면의 gaps와 같은 기준이다:
-- 끝나지 않은 TBM, 올리지 않은 점검 사진, 정리정돈 사진, 조치하지 않은 점검, 본사가 확인하지 않은 재사용 의심 사진
create or replace function private.review_gap(p_site text, p_date text) returns boolean
language sql stable security definer set search_path = '' as $$
  with w as (select r.id, case when jsonb_typeof(r.data->'haz') = 'array' then jsonb_array_length(r.data->'haz') else 0 end as n
    from public.records r where r.kind = 'work' and r.site = p_site and r.date = p_date and not r.deleted),
  c as (select r.data as d, r.id from public.records r join w on r.kind = 'check' and r.parent = w.id and not r.deleted
    where substr(r.id, length(w.id) + 2) ~ '^\d{1,3}$' and substr(r.id, length(w.id) + 2)::integer < w.n)
  select exists (select 1 from w)
    and (exists (select 1 from w where not exists (select 1 from public.records t
        where t.kind = 'tbm' and t.id = w.id and not t.deleted and t.data->>'done' = 'true'))
      or (select count(*) from c) < (select sum(n) from w)
      or not exists (select 1 from public.records t where t.kind = 'tidy' and t.site = p_site and t.date = p_date and not t.deleted)
      or exists (select 1 from c where c.d->>'res' = '조치필요' and jsonb_typeof(c.d->'fix') is distinct from 'object')
      or exists (select 1 from c cross join lateral (values (c.d), (c.d->'fix')) p(d)
        where p.d->>'dup' = 'true' and coalesce(p.d->>'ok', '') = '' and not exists (
          select 1 from public.records v where v.kind = 'cd' and not v.deleted and v.data->>'v' = 'ok'
            and v.id = p_site || '|rv|' || substring(p.d->>'img' from '/([^/.]+)\.[a-z]+$'))))
$$;

-- 사진 하나의 판단(ok)과 의심 표시(dup, sm)를 지킨다. n은 새 내용, o는 저장된 내용. 사진이 바뀌면 판단은 비우고 새로 시작한다
create or replace function private.review_keep(n jsonb, o jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(n) is distinct from 'object' then n
    when n->>'img' is not distinct from o->>'img' then
      (n - 'ok') || jsonb_strip_nulls(jsonb_build_object('ok', o->'ok',
        'dup', case when o->>'dup' = 'true' then o->'dup' end,
        'sm', case when o->>'dup' = 'true' then o->'sm' end))
    else n - 'ok' end
$$;

create or replace function private.check_review() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o jsonb; c text;
begin
  if auth.uid() is null or private.my_role() = 0 then return new; end if;
  -- 본사의 판단 기록은 본사 안전팀만 쓰고 지운다
  if new.kind = 'cd' then
    if split_part(new.id, '|', 2) = 'rv' then raise exception 'not allowed' using errcode = '42501'; end if;
    return new; end if;
  if new.deleted then return new; end if;
  -- save_records는 넣기로 시작해 고치기로 넘어가므로 저장된 내용은 표에서 직접 찾는다
  select r.data into o from public.records r where r.kind = new.kind and r.id = new.id and not r.deleted;
  if new.kind in ('check', 'tidy') then
    new.data := private.review_keep(new.data, coalesce(o, '{}'));
    if jsonb_typeof(new.data->'fix') = 'object' then
      new.data := jsonb_set(new.data, '{fix}', private.review_keep(new.data->'fix', coalesce(o->'fix', '{}'))); end if;
    return new; end if;
  -- 결재: 빠진 것이 있으면 결재하는 사람의 확인(ck)이 있어야 한다
  foreach c in array array['safe', 'chief'] loop
    if jsonb_typeof(new.data->c) = 'object' and jsonb_typeof(o->c) is distinct from 'object'
       and not coalesce(jsonb_typeof(new.data->c->'ck'->'g') = 'array' and jsonb_array_length(new.data->c->'ck'->'g') > 0
         and coalesce(new.data->c->'ck'->>'n', '') <> '', false)
       and private.review_gap(new.site, new.date) then
      raise exception 'need review:%', new.id; end if;
  end loop;
  return new;
end $$;
revoke all on function private.review_gap(text, text), private.review_keep(jsonb, jsonb), private.check_review()
  from public, anon, authenticated;

drop trigger if exists hiba_review on public.records;
create trigger hiba_review before insert or update on public.records
  for each row when (new.kind in ('check', 'tidy', 'cd', 'appr')) execute function private.check_review();

commit;

select '사진 확인과 결재 확인 준비 완료' as "결과";

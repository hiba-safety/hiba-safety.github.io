-- 하이바 서버 준비 36: 백업 파일에서 회의 참석 서명과 본사 검토의견 되살리기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 34번과 35번이 먼저 실행되어 있어야 합니다.
-- 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다. 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

do $$ begin
  if to_regclass('public.reviews') is null or to_regclass('public.meet_signs') is null then
    raise exception '34번과 35번을 먼저 실행해 주세요'; end if;
end $$;

-- 본사 안전팀만 쓴다. 서버에 없는 서명만 넣고, 같은 날 같은 이름의 서명이 있으면 넣지 않는다
create or replace function public.restore_meet(rows jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer; ms text[] := private.my_sites(); nm text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 200 then raise exception 'bad request' using errcode = '22023'; end if;
  insert into public.meet_signs (id, site, date, name, nkey, title, lang, img, at, off_at, off_name)
  select (x->>'id')::uuid, x->>'site', x->>'date', btrim(x->>'name'), lower(regexp_replace(normalize(btrim(x->>'name'), NFC), '\s+', '', 'g')),
    btrim(coalesce(x->>'title', '')), (x->>'lang')::smallint, x->>'img', (x->>'at')::timestamptz, (x->>'off_at')::timestamptz, left(x->>'off_name', 80)
  from jsonb_array_elements(rows) x
  where x->>'site' = any(ms) and x->>'date' ~ '^\d{4}-\d\d-\d\d$' and length(btrim(coalesce(x->>'name', ''))) between 1 and 40
    and length(coalesce(x->>'title', '')) <= 40 and x->>'lang' ~ '^[0-4]$' and x->>'at' is not null
    and length(x->>'img') <= 20000 and x->>'img' ~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$'
  on conflict do nothing;
  get diagnostics c = row_count;
  if c > 0 then
    select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
    insert into public.logs (uid, by_name, text) values (auth.uid(), nm, '백업에서 회의 참석 서명 ' || c || '건 되살림');
  end if;
  return c;
end $$;

-- 의견과 쪽 정보의 모양이 put_review가 저장하는 것과 같은지 본다
create or replace function private.review_ok(m jsonb, v jsonb) returns boolean
language plpgsql immutable set search_path = '' as $$
declare e jsonb; k text;
begin
  if jsonb_typeof(m) is distinct from 'array' or jsonb_typeof(v) is distinct from 'array' then return false; end if;
  if jsonb_array_length(m) > 300 or jsonb_array_length(v) > 60 then return false; end if;
  for e in select value from jsonb_array_elements(m) loop
    if jsonb_typeof(e) <> 'object' then return false; end if;
    if coalesce(e->>'id', '') !~ '^[a-z0-9]{1,40}$' or jsonb_typeof(e->'t') is distinct from 'string' or length(e->>'t') not between 1 and 1000
       or jsonb_typeof(e->'n') is distinct from 'string' or length(e->>'n') > 200 or jsonb_typeof(e->'at') is distinct from 'number'
       or jsonb_typeof(e->'p') is distinct from 'number' or e->>'p' !~ '^\d{1,2}$' then return false; end if;
    foreach k in array array['x', 'y', 'w', 'h'] loop
      if jsonb_typeof(e->k) is distinct from 'number' then return false; end if;
      if (e->>k)::numeric not between -0.5 and 1.5 then return false; end if;
    end loop;
  end loop;
  for e in select value from jsonb_array_elements(v) loop
    if jsonb_typeof(e) <> 'object' then return false; end if;
    if coalesce(e->>'r', '') !~ '^[0-3]$' or jsonb_typeof(e->'a') is distinct from 'number' then return false; end if;
    if (e->>'a')::numeric not between -45 and 45 then return false; end if;
  end loop;
  return true;
end $$;
revoke all on function private.review_ok(jsonb, jsonb) from public, anon, authenticated;

-- 본사 안전팀만 쓴다. 스캔본이 서버에 있고 의견이 없는 것만 넣는다. 스캔본을 먼저 되살려야 한다
create or replace function public.restore_reviews(rows jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer := 0; ms text[] := private.my_sites(); x jsonb; h jsonb; ok boolean; nm text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 200 then raise exception 'bad request' using errcode = '22023'; end if;
  for x in select value from jsonb_array_elements(rows) loop
    if not private.review_ok(x->'marks', x->'view') or jsonb_typeof(x->'hist') is distinct from 'array'
       or length(coalesce(x->>'name', '')) not between 1 and 200 then continue; end if;
    ok := true;
    for h in select value from jsonb_array_elements(x->'hist') loop
      if jsonb_typeof(h) <> 'object' or not private.review_ok(h->'marks', h->'view') then ok := false; exit; end if;
    end loop;
    if not ok then continue; end if;
    perform pg_advisory_xact_lock(hashtextextended('audit/' || (x->>'audit'), 0));
    insert into public.reviews (audit, marks, view, rev, uid, name, at, seen_uid, seen_name, seen_at, hist)
    select a.id, x->'marks', x->'view', greatest((x->>'rev')::integer, 1), (x->>'uid')::uuid, x->>'name', (x->>'at')::timestamptz,
      (x->>'seen_uid')::uuid, left(x->>'seen_name', 200), (x->>'seen_at')::timestamptz, x->'hist'
    from public.audits a where a.id = (x->>'audit')::uuid and not a.deleted and a.site = any(ms) and a.data ? 'pdf'
    on conflict do nothing;
    if found then c := c + 1; end if;
  end loop;
  if c > 0 then
    select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
    insert into public.logs (uid, by_name, text) values (auth.uid(), nm, '백업에서 본사 검토의견 ' || c || '건 되살림');
  end if;
  return c;
end $$;

revoke all on function public.restore_meet(jsonb), public.restore_reviews(jsonb) from public, anon;
grant execute on function public.restore_meet(jsonb), public.restore_reviews(jsonb) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '참석 서명과 검토의견 되살리기 준비 완료' as "결과";

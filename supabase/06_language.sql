-- 하이바 서버 준비 6: 사람마다 언어 정하기, 몽골어
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 01_setup.sql이나 02_qr.sql을 다시 실행했으면 이 파일도 다시 실행합니다
begin;

-- lang: 0 한국어, 1 베트남어, 2 중국어, 3 러시아어, 4 몽골어. 정하지 않은 계정은 한국어
alter table public.profiles add column if not exists lang smallint not null default 0 check (lang between 0 and 4);
grant update (lang) on public.profiles to authenticated;

-- 본인이 자기 언어만 바꾼다. 다른 사람의 언어는 본사 안전팀만 바꿀 수 있다(profiles_edit 규칙)
create or replace function public.set_lang(l integer) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if l is null or l not between 0 and 4 then raise exception 'bad request' using errcode = '22023'; end if;
  update public.profiles set lang = l where id = auth.uid();
end $$;

-- 02_qr.sql과 같고 몽골어(4)를 받는 것만 더했다
create or replace function public.qr_open(t text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare st public.sites; d text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD');
begin
  select s.* into st from public.qr_keys q join public.sites s on s.id = q.site where q.token = t and not s.deleted;
  if not found then return jsonb_build_object('err', 'token'); end if;
  return jsonb_build_object('site', st.id, 'name', st.name, 'date', d, 'langs', 5,
    'locked', exists (select 1 from public.records a where a.kind = 'appr' and a.id = st.id || '|' || d
      and not a.deleted and a.data ? 'safe'),
    'works', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'data', w.data,
        'done', coalesce((select (b.data->>'done')::boolean from public.records b
          where b.kind = 'tbm' and b.id = w.id and not b.deleted), false),
        'signs', (select count(*) from public.records g where g.kind = 'sign' and g.parent = w.id and not g.deleted))
        order by w.updated_at)
      from public.records w where w.kind = 'work' and w.site = st.id and w.date = d and not w.deleted), '[]'));
end $$;

create or replace function public.qr_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  st public.sites; w public.records; o public.records; d text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD');
  k text := x->>'kind'; rid text := x->>'id'; img text := coalesce(x->>'img', ''); ref text := ''; dt jsonb;
  nm text := btrim(coalesce(x->>'name', '')); ms bigint := floor(extract(epoch from clock_timestamp()) * 1000);
  lg integer; c integer;
begin
  select s.* into st from public.qr_keys q join public.sites s on s.id = q.site where q.token = t and not s.deleted;
  if not found then return jsonb_build_object('err', 'token'); end if;
  if k is null or k not in ('ppe','sign','op') or rid is null or rid !~ '^q[0-9a-f]{32}$'
     or length(nm) > 40 or coalesce(x->>'lang', '') !~ '^[0-4]$'
     or (img <> '' and img !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$')
     or length(img) > (case when k = 'op' then 420000 else 60000 end)
     or (k <> 'op' and (nm = '' or img = '')) then return jsonb_build_object('err', 'bad'); end if;
  lg := (x->>'lang')::integer;
  perform pg_advisory_xact_lock(hashtextextended(st.id || '|' || d, 0));
  -- 장난으로 저장 공간을 채우지 못하게 현장마다 하루 수를 제한한다
  select count(*) into c from public.records r where r.site = st.id and r.date = d and r.kind = k and r.data ? 'qr';
  if c >= (case k when 'op' then 100 when 'ppe' then 500 else 1000 end) then return jsonb_build_object('err', 'full'); end if;
  if img <> '' then ref := 'f:' || st.id || '/' || k || '/' || rid || '.jpg'; end if;

  if k = 'ppe' then
    if jsonb_typeof(x->'items') is distinct from 'array' or jsonb_array_length(x->'items') not between 1 and 8
       or exists (select 1 from jsonb_array_elements_text(x->'items') i where i !~ '^[0-7]$')
       or length(coalesce(x->>'team', '')) > 40 then return jsonb_build_object('err', 'bad'); end if;
    dt := jsonb_build_object('at', ms, 'name', nm, 'team', btrim(coalesce(x->>'team', '')), 'lang', lg, 'img', ref, 'qr', true,
      'edu', coalesce(x->>'edu', '') = 'true',
      'items', (select jsonb_agg(jsonb_build_object('i', i::integer) order by i) from (select distinct value i from jsonb_array_elements_text(x->'items')) y));
  elsif k = 'op' then
    if length(btrim(coalesce(x->>'text', ''))) not between 1 and 1000 or length(coalesce(x->>'loc', '')) > 100
       or coalesce(x->>'sort', '') !~ '^[0-2]$' then return jsonb_build_object('err', 'bad'); end if;
    dt := jsonb_build_object('at', ms, 'kind', (x->>'sort')::integer, 'lang', lg, 'text', btrim(x->>'text'),
      'loc', btrim(coalesce(x->>'loc', '')), 'name', nm, 'img', ref, 'qr', true);
  else
    select * into w from public.records r where r.kind = 'work' and r.id = x->>'work' and r.site = st.id and r.date = d and not r.deleted;
    if not found then return jsonb_build_object('err', 'gone'); end if;
    if exists (select 1 from public.records a where a.kind = 'appr' and a.id = st.id || '|' || d and not a.deleted and a.data ? 'safe')
       or exists (select 1 from public.records b where b.kind = 'tbm' and b.id = w.id and not b.deleted and b.data->>'done' = 'true')
      then return jsonb_build_object('err', 'done'); end if;
    dt := jsonb_build_object('at', ms, 'name', nm, 'lang', lg, 'img', ref, 'qr', true,
      'q', case when coalesce(x->>'q', '') ~ '^[1-9][0-9]?$' then (x->>'q')::integer else 1 end);
    rid := w.id || '/' || nm;
  end if;

  select * into o from public.records r where r.kind = k and r.id = rid;
  if found and not o.deleted then
    return case when o.data->>'img' = ref and o.data ? 'qr' and o.site = st.id then '{"ok":true}'::jsonb else '{"err":"dup"}'::jsonb end;
  elsif found and k <> 'sign' then return '{"ok":true}'::jsonb; end if;
  if ref <> '' then insert into public.qr_images (ref, site, kind, img) values (ref, st.id, k, img) on conflict do nothing; end if;
  insert into public.records as r (kind, id, site, date, parent, data)
  values (k, rid, st.id, d, w.id, dt)
  on conflict (kind, id) do update set data = excluded.data, deleted = false, rev = r.rev + 1,
    updated_at = clock_timestamp(), updated_by = null;
  return '{"ok":true}'::jsonb;
end $$;

revoke all on function public.set_lang(integer), public.qr_open(text), public.qr_send(text, jsonb) from public, anon, authenticated;
grant execute on function public.set_lang(integer) to authenticated;
grant execute on function public.qr_open(text), public.qr_send(text, jsonb) to anon, authenticated;

commit;

select '언어 준비 완료' as "결과";

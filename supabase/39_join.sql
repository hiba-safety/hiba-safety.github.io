-- 하이바 서버 준비 39: 신규 안전직원이 링크로 직접 등록하면 조직도의 배치 대기로 받기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 38번(안전보건팀 조직도)이 먼저 실행되어 있어야 합니다.
-- 실행해도 바로 열리지 않습니다. 본사가 조직도 화면에서 등록 링크를 만든 동안에만 받습니다.
begin;

do $$ begin
  if to_regclass('public.org_chart') is null then raise exception '38번을 먼저 실행해 주세요'; end if;
end $$;

-- 등록 링크. 한 번에 하나만 쓰고, 기한이 지나거나 끄면 열리지 않는다
create table if not exists private.org_link (
  id smallint primary key check (id = 1),
  token text not null,
  until timestamptz not null
);
alter table private.org_link enable row level security;
revoke all on private.org_link from public, anon, authenticated;

-- 화면이 이 기능이 켜졌는지 알아보는 칸. 값은 쓰지 않는다
alter table public.org_chart add column if not exists joins boolean not null default true;

-- 본사가 링크를 본다(get), 14일짜리로 새로 만든다(new, 전에 준 링크는 못 쓰게 된다), 끈다(off)
create or replace function public.join_link(a text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare k private.org_link;
begin
  if not private.can('org', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  if a = 'new' then
    insert into private.org_link as x (id, token, until) values (1, replace(gen_random_uuid()::text, '-', ''), now() + interval '14 days')
    on conflict (id) do update set token = excluded.token, until = excluded.until;
  elsif a = 'off' then delete from private.org_link x where x.id = 1;
  elsif a is distinct from 'get' then raise exception 'bad'; end if;
  select * into k from private.org_link x where x.until > now();
  return case when found then jsonb_build_object('token', k.token, 'until', k.until) else '{}'::jsonb end;
end $$;

-- 신규 직원 휴대폰이 여는 내용: 고를 수 있는 현장 이름만. 조직도의 사람은 알려 주지 않는다
create or replace function public.join_open(t text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare d jsonb;
begin
  if not exists (select 1 from private.org_link k where k.token = t and k.until > now()) then return jsonb_build_object('err', 'token'); end if;
  select x.data into d from public.org_chart x;
  return jsonb_build_object('hq', coalesce(d->'hq'->>'n', ''), 'sites', coalesce((select jsonb_agg(s.v->>'n' order by s.i)
    from jsonb_array_elements(case when jsonb_typeof(d->'s') = 'array' then d->'s' else '[]' end) with ordinality s(v, i)
    where s.v->>'n' <> ''), '[]'));
end $$;

-- 신규 직원의 등록. 배치 대기(w)의 맨 뒤에 넣는다. 대기 중인 같은 사람이 다시 보내면 그 칸을 새 내용으로 바꾼다
create or replace function public.join_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare d jsonb; w jsonb; p jsonb; i integer; v text;
  f jsonb := '{}'; k text; m integer;
begin
  if not exists (select 1 from private.org_link l where l.token = t and l.until > now()) then return jsonb_build_object('err', 'token'); end if;
  foreach k in array array['n', 'p', 'sj', 'r', 'c'] loop
    m := case k when 'c' then 80 when 'r' then 20 when 'p' then 20 else 40 end;
    if coalesce(jsonb_typeof(x->k), 'null') not in ('string', 'null') then return jsonb_build_object('err', 'bad'); end if;
    v := btrim(regexp_replace(coalesce(x->>k, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
    if length(v) > m or (v = '' and k <> 'c') then return jsonb_build_object('err', 'bad'); end if;
    if v ~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)' then return jsonb_build_object('err', 'rrn'); end if;
    if v <> '' then f := f || jsonb_build_object(k, v); end if;
  end loop;
  if f->>'p' !~ '^01\d-\d{3,4}-\d{4}$' then return jsonb_build_object('err', 'bad'); end if;
  -- 개인정보 동의를 하지 않으면 받지 않는다. 동의한 날짜를 함께 남긴다
  if x->'ok' is distinct from 'true'::jsonb then return jsonb_build_object('err', 'agree'); end if;
  if x->'q' = 'true'::jsonb or f ? 'c' then f := f || '{"q":1}'; end if;
  f := f || jsonb_build_object('cd', to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD'));

  perform pg_advisory_xact_lock(4038);
  select o.data into d from public.org_chart o for update;
  d := coalesce(d, '{}');
  w := case when jsonb_typeof(d->'w') = 'array' then d->'w' else '[]'::jsonb end;
  select e.i - 1 into i from jsonb_array_elements(w) with ordinality e(v, i)
    where e.v->>'n' = f->>'n' and e.v->>'p' = f->>'p' and e.v ? 'cd' limit 1;
  if i is not null then
    p := f || jsonb_build_object('id', w->i->>'id');
    w := jsonb_set(w, array[i::text], p);
  else
    if jsonb_array_length(w) >= 100 or length(d::text) > 250000 then return jsonb_build_object('err', 'full'); end if;
    w := w || jsonb_build_array(f || jsonb_build_object('id', left(replace(gen_random_uuid()::text, '-', ''), 20)));
  end if;
  insert into public.org_chart as o (id, data) values (1, d || jsonb_build_object('w', w))
  on conflict (id) do update set data = excluded.data, rev = o.rev + 1, updated_by = null, updated_at = now();
  return '{"ok":true}'::jsonb;
end $$;

revoke all on function public.join_link(text), public.join_open(text), public.join_send(text, jsonb) from public, anon, authenticated;
grant execute on function public.join_link(text) to authenticated;
grant execute on function public.join_open(text), public.join_send(text, jsonb) to anon, authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '신규 안전직원 등록 준비 완료' as "결과";

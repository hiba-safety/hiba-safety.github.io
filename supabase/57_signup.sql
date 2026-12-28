-- 하이바 서버 준비 57: 직원이 링크로 가입을 신청하고 본사 안전팀이 수락하면 계정이 생기기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 39번(신규 직원 등록 링크)이 먼저 실행되어 있어야 합니다. 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
-- 수락은 계정 기능(functions/user)이 합니다. 수락 전에는 로그인 계정이 아예 없으므로 아무 기록도 보거나 쓸 수 없습니다.
begin;

do $$ begin
  if to_regclass('private.org_link') is null then raise exception '39번을 먼저 실행해 주세요'; end if;
end $$;
create extension if not exists pgcrypto with schema extensions;

-- 가입 신청. 비밀번호는 되돌릴 수 없게 바꾼 값(hash)만 두고, 수락하거나 거절하면 줄째 지운다
-- job: 본인이 고른 담당 업무(0 본사 안전보건팀, 1 안전관리자, 2 현장소장, 3 관리감독자). 참고로만 보이고 권한은 수락하는 사람이 정한다
create table if not exists private.signups (
  id uuid primary key default gen_random_uuid(),
  login text not null unique,
  hash text not null,
  name text not null,
  phone text not null unique,
  site text not null,
  rank text not null,
  job smallint not null check (job between 0 and 3),
  cert text not null default '',
  has_cert boolean not null default false,
  at timestamptz not null default now()
);
alter table private.signups enable row level security;
revoke all on private.signups from public, anon, authenticated;

-- 신청 화면이 여는 내용: 고를 수 있는 현장 이름만
create or replace function public.signup_open(t text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from private.org_link k where k.token = t and k.until > now()) then return jsonb_build_object('err', 'token'); end if;
  return jsonb_build_object('sites', coalesce((select jsonb_agg(s.name order by s.created_at, s.id) from public.sites s where not s.deleted), '[]'));
end $$;

-- 신청. 이미 있는 신청은 덮어쓰지 않는다(다른 사람이 비밀번호를 바꿔치기하지 못하게)
create or replace function public.signup_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare f jsonb := '{}'; k text; v text; m integer; l text; w text;
begin
  if not exists (select 1 from private.org_link o where o.token = t and o.until > now()) then return jsonb_build_object('err', 'token'); end if;
  foreach k in array array['n', 'p', 'sj', 'r', 'c'] loop
    m := case k when 'c' then 80 when 'r' then 20 when 'p' then 20 else 40 end;
    if coalesce(jsonb_typeof(x->k), 'null') not in ('string', 'null') then return jsonb_build_object('err', 'bad'); end if;
    v := btrim(regexp_replace(coalesce(x->>k, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
    if length(v) > m or (v = '' and k <> 'c') then return jsonb_build_object('err', 'bad'); end if;
    if v ~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)' then return jsonb_build_object('err', 'rrn'); end if;
    f := f || jsonb_build_object(k, v);
  end loop;
  if f->>'p' !~ '^01\d-\d{3,4}-\d{4}$' then return jsonb_build_object('err', 'bad'); end if;
  if coalesce(x->>'j', '') !~ '^[0-3]$' then return jsonb_build_object('err', 'bad'); end if;
  if x->'ok' is distinct from 'true'::jsonb then return jsonb_build_object('err', 'agree'); end if;
  if coalesce(jsonb_typeof(x->'id'), '') <> 'string' or coalesce(jsonb_typeof(x->'pw'), '') <> 'string' then return jsonb_build_object('err', 'bad'); end if;
  l := lower(btrim(x->>'id')); w := x->>'pw';
  if l !~ '^[a-z0-9][a-z0-9._-]{1,30}$' then return jsonb_build_object('err', 'id'); end if;
  if length(w) < 8 or octet_length(w) > 72 or lower(w) = l then return jsonb_build_object('err', 'pw'); end if;

  perform pg_advisory_xact_lock(4057);
  delete from private.signups s where s.at < now() - interval '30 days';
  if exists (select 1 from private.signups s where s.phone = f->>'p') then return jsonb_build_object('err', 'dup'); end if;
  if exists (select 1 from private.signups s where s.login = l) or exists (select 1 from public.profiles p where p.login = l)
    or exists (select 1 from auth.users u where u.email = l || '@hiba.local') then return jsonb_build_object('err', 'taken'); end if;
  if (select count(*) from private.signups) >= 100 then return jsonb_build_object('err', 'full'); end if;
  insert into private.signups (login, hash, name, phone, site, rank, job, cert, has_cert)
  values (l, extensions.crypt(w, extensions.gen_salt('bf', 10)), f->>'n', f->>'p', f->>'sj', f->>'r', (x->>'j')::smallint, f->>'c',
    coalesce(x->'q' = 'true'::jsonb, false) or f->>'c' <> '');
  return '{"ok":true}'::jsonb;
end $$;

-- 본사 안전팀이 보는 신청 목록. 비밀번호 값은 내보내지 않는다. 이미 계정이 된 아이디는 뺀다
create or replace function public.signup_list() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'login', s.login, 'n', s.name, 'p', s.phone, 'sj', s.site,
      'r', s.rank, 'j', s.job, 'c', s.cert, 'q', s.has_cert, 'at', s.at) order by s.at, s.id)
    from private.signups s where s.at >= now() - interval '30 days'
      and not exists (select 1 from public.profiles p where p.login = s.login)), '[]');
end $$;

-- 거절. 신청 내용을 바로 지운다
create or replace function public.signup_drop(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  delete from private.signups s where s.id = i;
  return found;
end $$;

-- 아래 둘은 계정 기능(user)만 부른다. 계정을 만들 때 쓸 값을 꺼낸다
create or replace function public.signup_take(i uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('login', s.login, 'hash', s.hash, 'name', s.name) from private.signups s
  where s.id = i and s.at >= now() - interval '30 days'
$$;

-- 계정을 만든 뒤 신청을 지운다. org가 참이고 조직도에 같은 휴대폰 번호가 없으면 배치 대기에 올린다
create or replace function public.signup_done(i uuid, org boolean) returns boolean
language plpgsql security definer set search_path = '' as $$
declare s private.signups; d jsonb; w jsonb;
begin
  perform pg_advisory_xact_lock(4038);
  delete from private.signups x where x.id = i returning * into s;
  if s.id is null then return false; end if;
  if org is not true then return true; end if;
  select o.data into d from public.org_chart o for update;
  d := coalesce(d, '{}');
  w := case when jsonb_typeof(d->'w') = 'array' then d->'w' else '[]'::jsonb end;
  if length(d::text) > 250000 or exists (select 1 from jsonb_path_query(d, '$.**.p') e
    where jsonb_typeof(e) = 'string' and regexp_replace(e #>> '{}', '\D', '', 'g') = regexp_replace(s.phone, '\D', '', 'g')) then return true; end if;
  w := w || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('id', left(replace(gen_random_uuid()::text, '-', ''), 20),
    'n', s.name, 'p', s.phone, 'sj', s.site, 'r', s.rank, 'c', nullif(s.cert, ''), 'q', case when s.has_cert then 1 end,
    'cd', to_char(s.at at time zone 'Asia/Seoul', 'YYYY-MM-DD'))));
  insert into public.org_chart as o (id, data) values (1, d || jsonb_build_object('w', w))
  on conflict (id) do update set data = excluded.data, rev = o.rev + 1, updated_by = null, updated_at = now();
  return true;
end $$;

revoke all on function public.signup_open(text), public.signup_send(text, jsonb), public.signup_list(), public.signup_drop(uuid),
  public.signup_take(uuid), public.signup_done(uuid, boolean) from public, anon, authenticated;
grant execute on function public.signup_open(text), public.signup_send(text, jsonb) to anon, authenticated;
grant execute on function public.signup_list(), public.signup_drop(uuid) to authenticated;
grant execute on function public.signup_take(uuid), public.signup_done(uuid, boolean) to service_role;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '가입 신청과 수락 준비 완료' as "결과";

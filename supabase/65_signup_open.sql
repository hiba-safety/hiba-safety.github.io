-- 하이바 서버 준비 65: 링크 없이 로그인 화면에서 바로 가입을 신청하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록과 신청은 바뀌지 않습니다.
-- 57번이 먼저 실행되어 있어야 합니다. 57번을 다시 실행하면 이 파일도 다시 실행합니다.
-- 링크 없이 온 신청에는 현장 이름을 알려 주지 않고 횟수를 제한합니다. 수락해야 계정이 생기는 것은 그대로입니다.
begin;

do $$ begin
  if to_regclass('private.signups') is null then raise exception '57번을 먼저 실행해 주세요'; end if;
end $$;

-- 신청할 때 고른 화면 언어(0 한국어, 1 베트남어, 2 중국어, 3 러시아어, 4 몽골어)
alter table private.signups add column if not exists lang smallint not null default 0 check (lang between 0 and 4);
-- 링크 없이 온 신청인지
alter table private.signups add column if not exists open boolean not null default false;

-- 장난 신청을 막으려고 세는 표. 접속 주소는 되돌릴 수 없게 바꾼 값만 두고 하루 뒤 지운다
create table if not exists private.signup_hits (who text not null, at timestamptz not null default now());
create index if not exists signup_hits_at on private.signup_hits (at);
create table if not exists private.signup_salt (id smallint primary key check (id = 1), v text not null);
insert into private.signup_salt values (1, encode(extensions.gen_random_bytes(24), 'hex')) on conflict do nothing;
alter table private.signup_hits enable row level security;
alter table private.signup_salt enable row level security;
revoke all on private.signup_hits, private.signup_salt from public, anon, authenticated;

-- 지금 접속한 곳. Cloudflare가 적는 주소를 쓴다(보내는 사람이 바꿀 수 없다). 없으면 마지막에 거친 주소
create or replace function private.signup_who() returns text
language sql stable security definer set search_path = '' as $$
  with h as (select nullif(current_setting('request.headers', true), '')::json j)
  select encode(extensions.digest((select v from private.signup_salt) || coalesce(nullif(btrim(j->>'cf-connecting-ip'), ''),
    nullif(btrim((string_to_array(j->>'x-forwarded-for', ','))[array_length(string_to_array(j->>'x-forwarded-for', ','), 1)]), ''), '-'), 'sha256'), 'hex') from h
$$;
revoke all on function private.signup_who() from public, anon, authenticated;

create or replace function private.signup_clean() returns void
language sql security definer set search_path = '' as $$
  delete from private.signups where at < now() - interval '30 days';
  delete from private.signup_hits where at < now() - interval '1 day';
$$;
revoke all on function private.signup_clean() from public, anon, authenticated;

-- 신청. 57번과 같고, t가 비어 있으면 로그인 화면에서 온 신청으로 보고 횟수를 센다
create or replace function public.signup_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare f jsonb := '{}'; k text; v text; m integer; l text; w text; free boolean := coalesce(t, '') = ''; me text;
begin
  if not free and not exists (select 1 from private.org_link o where o.token = t and o.until > now()) then return jsonb_build_object('err', 'token'); end if;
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
  perform private.signup_clean();
  -- 한 곳에서 1시간 20번, 하루 40번까지, 모두 합쳐 1시간 100번까지. 같은 현장 와이파이로 여럿이 신청할 수 있어 넉넉히 둔다
  if free then
    me := private.signup_who();
    if (select count(*) from private.signup_hits h where h.who = me and h.at > now() - interval '1 hour') >= 20
      or (select count(*) from private.signup_hits h where h.who = me) >= 40
      or (select count(*) from private.signup_hits h where h.at > now() - interval '1 hour') >= 100 then return jsonb_build_object('err', 'many'); end if;
    insert into private.signup_hits (who) values (me);
  end if;
  if exists (select 1 from private.signups s where s.phone = f->>'p') then return jsonb_build_object('err', 'dup'); end if;
  if exists (select 1 from private.signups s where s.login = l) or exists (select 1 from public.profiles p where p.login = l)
    or exists (select 1 from auth.users u where u.email = l || '@hiba.local') then return jsonb_build_object('err', 'taken'); end if;
  -- 링크로 온 신청 자리는 따로 남겨 둔다
  if (select count(*) from private.signups s where s.open = free) >= 100 then return jsonb_build_object('err', 'full'); end if;
  insert into private.signups (login, hash, name, phone, site, rank, job, cert, has_cert, lang, open)
  values (l, extensions.crypt(w, extensions.gen_salt('bf', 10)), f->>'n', f->>'p', f->>'sj', f->>'r', (x->>'j')::smallint, f->>'c',
    coalesce(x->'q' = 'true'::jsonb, false) or f->>'c' <> '', case when x->>'l' ~ '^[0-4]$' then (x->>'l')::smallint else 0 end, free);
  return '{"ok":true}'::jsonb;
end $$;

-- 신청 목록. 57번과 같고 언어(l)를 더한다. l이 있으면 화면은 이 파일이 실행된 것으로 안다
create or replace function public.signup_list() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'login', s.login, 'n', s.name, 'p', s.phone, 'sj', s.site,
      'r', s.rank, 'j', s.job, 'c', s.cert, 'q', s.has_cert, 'at', s.at, 'l', s.lang) order by s.at, s.id)
    from private.signups s where s.at >= now() - interval '30 days'
      and not exists (select 1 from public.profiles p where p.login = s.login)), '[]');
end $$;

revoke all on function public.signup_send(text, jsonb), public.signup_list() from public, anon, authenticated;
grant execute on function public.signup_send(text, jsonb) to anon, authenticated;
grant execute on function public.signup_list() to authenticated;

commit;

-- 기한이 지난 신청과 센 기록을 한 시간마다 지운다
create extension if not exists pg_cron;
select cron.schedule('hiba-signup-clean', '17 * * * *', 'select private.signup_clean()');

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '로그인 화면 가입 신청 준비 완료' as "결과";

-- 하이바 서버 준비 68: 현장 근로자의 가입 신청과 로그인, 수락 권한을 받은 현장 직원의 수락
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록과 신청은 바뀌지 않습니다.
-- 65번과 67번이 먼저 실행되어 있어야 합니다. 57번이나 65번을 다시 실행하면 이 파일도 다시 실행합니다.
-- 근로자는 직원 계정 표(profiles)에 넣지 않습니다. 그래서 역할이 없는 사람으로 보여 모든 기록과 기능이 막히고, 아래 worker_home이 주는 것만 볼 수 있습니다.
begin;

do $$ begin
  if to_regprocedure('private.signup_who()') is null then raise exception '65번을 먼저 실행해 주세요'; end if;
  if to_regprocedure('private.site_org_public(text)') is null then raise exception '67번을 먼저 실행해 주세요'; end if;
end $$;

-- 담당 업무 4는 현장 근로자. wsite는 적은 이름으로 찾은 현장이고, 못 찾으면 비워 두고 본사가 현장을 정해 그 현장 담당자에게 보낸다
alter table private.signups drop constraint if exists signups_job_check;
alter table private.signups add constraint signups_job_check check (job between 0 and 4);
alter table private.signups add column if not exists wsite text references public.sites(id);

-- 근로자 계정
create table if not exists private.wusers (
  id uuid primary key references auth.users(id) on delete cascade,
  login text not null unique,
  name text not null,
  phone text not null,
  site text not null references public.sites(id),
  trade text not null default '',
  lang smallint not null default 0 check (lang between 0 and 4),
  by_uid uuid,
  at timestamptz not null default now()
);
-- 본사가 근로자 수락을 맡긴 현장 직원. 조직도의 담당 글자는 현장 직원도 고칠 수 있어 권한으로 쓰지 않는다
create table if not exists private.acceptors (
  uid uuid primary key references public.profiles(id) on delete cascade,
  by_uid uuid,
  at timestamptz not null default now()
);
alter table private.wusers enable row level security;
alter table private.acceptors enable row level security;
revoke all on private.wusers, private.acceptors from public, anon, authenticated;

-- 이 사람(u)이 이 현장(s)의 근로자 계정을 보고 삭제할 수 있는지. 수락은 본사가 하지 않는다(worker_ok)
create or replace function private.can_accept(u uuid, s text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select p.role = 0 or (p.role between 1 and 3 and (p.sites is null or s = any(p.sites)) and exists (select 1 from private.acceptors a where a.uid = p.id))
    from public.profiles p where p.id = u and p.active), false)
    and (s is null or exists (select 1 from public.sites x where x.id = s and not x.deleted) or exists (select 1 from public.profiles p where p.id = u and p.active and p.role = 0))
$$;

-- 적은 이름으로 현장 찾기. 화면의 sukey, sufind와 같은 기준이고, 하나로 정해지지 않으면 비운다
create or replace function private.site_key(n text) returns text
language sql immutable set search_path = '' as $$
  select lower(regexp_replace(regexp_replace(coalesce(n, ''), '재개발|재건축|신축|공사|현장', '', 'g'), '[^0-9a-zA-Z가-힣]', '', 'g'))
$$;
create or replace function private.site_find(n text) returns text
language plpgsql stable security definer set search_path = '' as $$
declare q text := private.site_key(n); r text[];
begin
  if q = '' then return null; end if;
  select array_agg(s.id) into r from public.sites s where not s.deleted and private.site_key(s.name) = q;
  if r is null and length(q) > 1 then
    with m as (select s.id, least(length(private.site_key(s.name)), length(q)) z from public.sites s
      where not s.deleted and length(private.site_key(s.name)) > 1 and (position(q in private.site_key(s.name)) > 0 or position(private.site_key(s.name) in q) > 0))
    select array_agg(m.id) into r from m where m.z = (select max(z) from m);
  end if;
  return case when array_length(r, 1) = 1 then r[1] end;
end $$;

-- 신청. 65번과 같고 현장 근로자(4)를 더한다. 근로자는 직급 칸(r)에 공종을 적고 자격증은 받지 않는다
create or replace function public.signup_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare f jsonb := '{}'; k text; v text; m integer; l text; w text; free boolean := coalesce(t, '') = ''; me text; wk boolean := coalesce(x->>'j', '') = '4';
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
  if coalesce(x->>'j', '') !~ '^[0-4]$' then return jsonb_build_object('err', 'bad'); end if;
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
  insert into private.signups (login, hash, name, phone, site, rank, job, cert, has_cert, lang, open, wsite)
  values (l, extensions.crypt(w, extensions.gen_salt('bf', 10)), f->>'n', f->>'p', f->>'sj', f->>'r', (x->>'j')::smallint, case when wk then '' else f->>'c' end,
    not wk and (coalesce(x->'q' = 'true'::jsonb, false) or f->>'c' <> ''), case when x->>'l' ~ '^[0-4]$' then (x->>'l')::smallint else 0 end, free, case when wk then private.site_find(f->>'sj') end);
  return '{"ok":true}'::jsonb;
end $$;

-- 신청 목록. 본사는 직원의 신청만, 수락을 맡은 현장 직원은 자기 현장의 근로자 신청만 본다. w가 있으면 화면은 이 파일이 실행된 것으로 안다
create or replace function public.signup_list() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare hq boolean := coalesce(private.my_role() = 0, false);
begin
  if not hq and not exists (select 1 from private.acceptors a where a.uid = auth.uid() and private.my_role() is not null) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'login', s.login, 'n', s.name, 'p', s.phone, 'sj', s.site,
      'r', s.rank, 'j', s.job, 'c', s.cert, 'q', s.has_cert, 'at', s.at, 'l', s.lang, 'w', coalesce(s.wsite, '')) order by s.at, s.id)
    from private.signups s where s.at >= now() - interval '30 days'
      and ((hq and s.job <> 4) or (not hq and s.job = 4 and s.wsite is not null and private.can_accept(auth.uid(), s.wsite)))
      and not exists (select 1 from public.profiles p where p.login = s.login)
      and not exists (select 1 from private.wusers p where p.login = s.login)), '[]');
end $$;

-- 거절. 신청 내용을 바로 지운다
create or replace function public.signup_drop(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare s private.signups;
begin
  select * into s from private.signups x where x.id = i;
  if private.my_role() is distinct from 0 and not (coalesce(s.job = 4 and s.wsite is not null, false) and private.can_accept(auth.uid(), s.wsite)) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  delete from private.signups x where x.id = i;
  return found;
end $$;

-- 본사에는 현장 담당자에게 가지 못한 근로자 신청만 알린다: u 현장을 못 찾은 신청, s 수락을 맡은 직원이 없는 현장과 건수
create or replace function public.worker_wait() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  return jsonb_build_object(
    'u', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'login', s.login, 'n', s.name, 'p', s.phone, 'r', s.rank, 'sj', s.site, 'at', s.at) order by s.at, s.id)
      from private.signups s where s.job = 4 and s.at >= now() - interval '30 days'
        and not exists (select 1 from public.sites x where x.id = s.wsite and not x.deleted)), '[]'),
    's', coalesce((select jsonb_agg(jsonb_build_object('s', g.wsite, 'c', g.c) order by g.wsite) from (select s.wsite, count(*) c from private.signups s
      join public.sites x on x.id = s.wsite and not x.deleted where s.job = 4 and s.at >= now() - interval '30 days'
        and not exists (select 1 from private.acceptors a join public.profiles p on p.id = a.uid
          where p.active and p.role between 1 and 3 and (p.sites is null or s.wsite = any(p.sites))) group by s.wsite) g), '[]'));
end $$;
-- 현장을 못 찾은 신청을 본사가 그 현장 담당자에게 보낸다
create or replace function public.worker_site(i uuid, t text) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  update private.signups s set wsite = t where s.id = i and s.job = 4 and exists (select 1 from public.sites x where x.id = t and not x.deleted)
    and not exists (select 1 from public.sites x where x.id = s.wsite and not x.deleted);
  return found;
end $$;

-- 수락을 맡은 직원(본사만 보고 바꾼다)
create or replace function public.acceptors() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(a.uid) from private.acceptors a), '[]');
end $$;
create or replace function public.set_acceptor(u uuid, y boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  if y is true then insert into private.acceptors (uid, by_uid) select p.id, auth.uid() from public.profiles p where p.id = u and p.role between 1 and 3 on conflict do nothing;
  else delete from private.acceptors a where a.uid = u; end if;
end $$;

-- 근로자 계정 목록. 본사는 모두, 수락을 맡은 직원은 자기 현장만
create or replace function public.worker_users() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is null or (private.my_role() <> 0 and not exists (select 1 from private.acceptors a where a.uid = auth.uid())) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'login', w.login, 'n', w.name, 'p', w.phone, 'r', w.trade, 's', w.site, 'at', w.at) order by w.name, w.id)
    from private.wusers w where private.can_accept(auth.uid(), w.site)), '[]');
end $$;

-- 아래 셋은 계정 기능(user)만 부른다. u는 누른 사람이고, 수락을 맡은 현장 직원만 자기 현장으로 신청한 근로자를 그 현장으로 수락할 수 있다. 본사는 수락하지 않는다
create or replace function private.worker_ok(u uuid, s private.signups, t text) returns boolean
language sql stable security definer set search_path = '' as $$
  select s.id is not null and s.at >= now() - interval '30 days' and exists (select 1 from public.sites x where x.id = t and not x.deleted)
    and s.job = 4 and private.can_accept(u, t) and coalesce(s.wsite = t, false) and not exists (select 1 from public.profiles p where p.id = u and p.role = 0)
$$;
create or replace function public.worker_take(u uuid, i uuid, t text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('login', s.login, 'hash', s.hash) from private.signups s where s.id = i and private.worker_ok(u, s, t)
$$;
create or replace function public.worker_add(u uuid, i uuid, t text, w uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare s private.signups;
begin
  select * into s from private.signups x where x.id = i for update;
  if private.worker_ok(u, s, t) is not true then return false; end if;
  insert into private.wusers (id, login, name, phone, site, trade, lang, by_uid) values (w, s.login, s.name, s.phone, t, s.rank, s.lang, u);
  delete from private.signups x where x.id = i;
  return true;
end $$;
create or replace function public.worker_can(u uuid, w uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select private.can_accept(u, x.site) from private.wusers x where x.id = w), false)
$$;

-- 로그인한 근로자가 받는 전부: 본인 이름과 언어, 현장 이름, 그 현장의 조직도(67번의 site_org_public, 전화번호와 채용 구분 없음)
create or replace function public.worker_home() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare w private.wusers; n text; d jsonb;
begin
  select * into w from private.wusers x where x.id = auth.uid();
  if w.id is null then return null; end if;
  select s.name into n from public.sites s where s.id = w.site and not s.deleted;
  if n is not null then d := private.site_org_public(w.site); end if;
  return jsonb_build_object('n', w.name, 'l', w.lang, 's', n, 'd', d);
end $$;
create or replace function public.worker_lang(l integer) returns void
language sql security definer set search_path = '' as $$
  update private.wusers set lang = l where id = auth.uid() and l between 0 and 4
$$;

revoke all on function private.can_accept(uuid, text), private.site_key(text), private.site_find(text), private.worker_ok(uuid, private.signups, text) from public, anon, authenticated;
revoke all on function public.signup_send(text, jsonb), public.signup_list(), public.signup_drop(uuid), public.worker_wait(), public.worker_site(uuid, text), public.acceptors(), public.set_acceptor(uuid, boolean),
  public.worker_users(), public.worker_take(uuid, uuid, text), public.worker_add(uuid, uuid, text, uuid), public.worker_can(uuid, uuid),
  public.worker_home(), public.worker_lang(integer) from public, anon, authenticated;
grant execute on function public.signup_send(text, jsonb) to anon, authenticated;
grant execute on function public.signup_list(), public.signup_drop(uuid), public.worker_wait(), public.worker_site(uuid, text), public.acceptors(), public.set_acceptor(uuid, boolean), public.worker_users(),
  public.worker_home(), public.worker_lang(integer) to authenticated;
grant execute on function public.worker_take(uuid, uuid, text), public.worker_add(uuid, uuid, text, uuid), public.worker_can(uuid, uuid) to service_role;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '현장 근로자 가입과 수락 준비 완료' as "결과";

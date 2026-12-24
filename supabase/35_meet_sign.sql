-- 하이바 서버 준비 35: 품질·안전·공정 회의 참석자 QR 서명
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 32번(폰 한 대에 한 사람)이 먼저 실행되어 있어야 합니다. 새 표와 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

do $$ begin
  if to_regprocedure('private.qr_phone(text, text, text, boolean)') is null then raise exception '32번을 먼저 실행해 주세요'; end if;
end $$;

-- 회의 화면에 띄운 QR. 현장에 붙이는 QR과 따로이고, 화면에 띄워 둔 동안과 그 뒤 30분만 쓸 수 있다
create table if not exists private.meet_qr (
  site text primary key references public.sites(id),
  token text not null unique,
  date text not null,
  until timestamptz not null
);
alter table private.meet_qr enable row level security;
revoke all on private.meet_qr from public, anon, authenticated;

-- 참석 서명. 잘못된 서명은 지우지 않고 누가 언제 뺐는지 적어 둔다
create table if not exists public.meet_signs (
  id uuid primary key default gen_random_uuid(),
  site text not null references public.sites(id),
  date text not null,
  name text not null,
  nkey text not null,
  title text not null default '',
  lang smallint not null default 0,
  img text not null check (length(img) <= 20000),
  at timestamptz not null default now(),
  off_at timestamptz,
  off_name text
);
create unique index if not exists meet_signs_one on public.meet_signs (site, date, nkey) where off_at is null;
alter table public.meet_signs enable row level security;
revoke all on public.meet_signs from public, anon, authenticated;
grant select on public.meet_signs to authenticated;
grant all on public.meet_signs to service_role;
drop policy if exists meet_signs_read on public.meet_signs;
create policy meet_signs_read on public.meet_signs for select to authenticated
  using ((select private.can('meet', 1)) and site = any((select private.my_sites())::text[]));

create or replace function private.meet_locked(s text, d text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.records a where a.kind = 'appr' and a.id = s || '|' || d and not a.deleted and a.data ? 'safe')
$$;
revoke all on function private.meet_locked(text, text) from public, anon, authenticated;

-- 직원이 QR을 띄울 때와 띄워 둔 동안 부른다. 같은 날 회의면 같은 QR의 시간을 늘리고, 날짜가 바뀌었거나 시간이 지났으면 새 QR을 만든다
create or replace function public.meet_qr(s text, d text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare t text; n date := (now() at time zone 'Asia/Seoul')::date;
begin
  if not private.can('meet', 2) or not coalesce(s = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if d is null or d not in (to_char(n - 1, 'YYYY-MM-DD'), to_char(n, 'YYYY-MM-DD'), to_char(n + 1, 'YYYY-MM-DD')) then
    return jsonb_build_object('err', 'date'); end if;
  if private.meet_locked(s, d) then return jsonb_build_object('err', 'locked'); end if;
  insert into private.meet_qr as q (site, token, date, until)
  values (s, replace(gen_random_uuid()::text, '-', ''), d, now() + interval '30 minutes')
  on conflict (site) do update set
    token = case when q.date = excluded.date and q.until > now() then q.token else excluded.token end,
    date = excluded.date, until = excluded.until
  returning token into t;
  return jsonb_build_object('token', t);
end $$;

-- 참석자 휴대폰이 여는 내용: 현장 이름과 날짜, 이 폰에 묶인 이름과 지난번 직책. 다른 참석자는 알려 주지 않는다
create or replace function public.meet_open(t text, p text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare q private.meet_qr; sn text; h private.qr_phones;
begin
  select * into q from private.meet_qr m where m.token = t and m.until > now();
  if not found then return jsonb_build_object('err', 'token'); end if;
  select s.name into sn from public.sites s where s.id = q.site and not s.deleted;
  if not found then return jsonb_build_object('err', 'token'); end if;
  select * into h from private.qr_phones x where x.site = q.site and x.freed_at is null
    and x.phone = encode(sha256(convert_to(coalesce(p, ''), 'UTF8')), 'hex');
  return jsonb_build_object('site', q.site, 'name', sn, 'date', q.date, 'locked', private.meet_locked(q.site, q.date), 'me', h.name,
    'title', (select m.title from public.meet_signs m where m.site = q.site and m.nkey = h.nkey and m.off_at is null order by m.at desc limit 1),
    'done', exists (select 1 from public.meet_signs m where m.site = q.site and m.date = q.date and m.nkey = h.nkey and m.off_at is null));
end $$;

-- 참석 서명 하나. 폰과 이름은 TBM 서명과 같은 묶음을 쓴다
create or replace function public.meet_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare q private.meet_qr; o public.meet_signs; e text;
  nm text := btrim(coalesce(x->>'name', '')); tl text := btrim(coalesce(x->>'title', '')); im text := coalesce(x->>'img', '');
  k text := lower(regexp_replace(normalize(btrim(coalesce(x->>'name', '')), NFC), '\s+', '', 'g'));
begin
  select * into q from private.meet_qr m where m.token = t and m.until > now();
  if not found then return jsonb_build_object('err', 'token'); end if;
  if k = '' or length(nm) > 40 or tl = '' or length(tl) > 40 or coalesce(x->>'lang', '') !~ '^[0-4]$'
     or length(im) > 20000 or im !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$' then return jsonb_build_object('err', 'bad'); end if;
  perform pg_advisory_xact_lock(hashtextextended(q.site || '|' || q.date, 0));
  if private.meet_locked(q.site, q.date) then return jsonb_build_object('err', 'mdone'); end if;
  e := private.qr_phone(q.site, nm, x->>'phone', false);
  if e is not null then return jsonb_build_object('err', e); end if;
  select * into o from public.meet_signs m where m.site = q.site and m.date = q.date and m.nkey = k and m.off_at is null;
  -- 끊겨서 같은 서명을 다시 보낸 것이면 저장된 것으로 답한다
  if found then return case when o.img = im then '{"ok":true}'::jsonb else '{"err":"dup"}'::jsonb end; end if;
  if (select count(*) from public.meet_signs m where m.site = q.site and m.date = q.date) >= 100 then
    return jsonb_build_object('err', 'full'); end if;
  perform private.qr_phone(q.site, nm, x->>'phone', true);
  insert into public.meet_signs (site, date, name, nkey, title, lang, img) values (q.site, q.date, nm, k, tl, (x->>'lang')::smallint, im);
  return '{"ok":true}'::jsonb;
end $$;

-- 직원이 잘못된 서명을 뺀다. 결재가 시작된 날의 것은 뺄 수 없다
create or replace function public.meet_unsign(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare o public.meet_signs;
begin
  select * into o from public.meet_signs m where m.id = i for update;
  if not found or not private.can('meet', 2) or not coalesce(o.site = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended(o.site || '|' || o.date, 0));
  if o.off_at is not null or private.meet_locked(o.site, o.date) then return false; end if;
  update public.meet_signs m set off_at = now(),
    off_name = (select coalesce(nullif(p.name, ''), p.login) from public.profiles p where p.id = auth.uid()) where m.id = i;
  return true;
end $$;

revoke all on function public.meet_qr(text, text), public.meet_open(text, text), public.meet_send(text, jsonb), public.meet_unsign(uuid)
  from public, anon, authenticated;
grant execute on function public.meet_qr(text, text), public.meet_unsign(uuid) to authenticated;
grant execute on function public.meet_open(text, text), public.meet_send(text, jsonb) to anon, authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '회의 참석 서명 준비 완료' as "결과";

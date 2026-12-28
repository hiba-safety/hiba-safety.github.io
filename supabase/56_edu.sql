-- 하이바 서버 준비 56: 안전교육 일지 (대표이사, 안전보건팀)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 22, 23, 32번을 먼저 실행해야 합니다. 12, 22, 23번 가운데 하나를 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

do $$ begin
  if to_regprocedure('private.stamp_cells(text)') is null or to_regprocedure('private.qr_phone(text, text, text, boolean)') is null then
    raise exception '22, 23, 32번을 먼저 실행해 주세요'; end if;
end $$;

-- 결재 칸: 안전보건팀, 대표이사. 다른 서류의 결재 칸은 지금 함수에 적힌 그대로 둔다
do $$
declare f text := pg_get_functiondef('private.stamp_cells(text)'::regprocedure);
begin
  if position('edca' in f) = 0 then
    execute regexp_replace(f, '\mcase\M', 'case when dept in (''edca'', ''edcb'', ''edcc'', ''edsa'', ''edsb'') then array[''sg_safe'', ''sg_boss'']');
  end if;
end $$;

-- 안전교육 일지는 본사 안전보건팀만 보고 쓴다. 이름이 ed로 시작하는 서류에만 걸리고 다른 서류의 권한은 그대로다
drop policy if exists audits_edu on public.audits;
create policy audits_edu on public.audits as restrictive for select to authenticated
  using (dept not like 'ed%' or (select private.my_role()) = 0);
drop policy if exists audit_cancels_edu on public.audit_cancels;
create policy audit_cancels_edu on public.audit_cancels as restrictive for select to authenticated
  using (dept not like 'ed%' or (select private.my_role()) = 0);

create or replace function private.guard_edu() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (new.dept like 'ed%' or tg_op = 'UPDATE' and old.dept like 'ed%') and auth.uid() is not null
     and private.my_role() is distinct from 0 then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return new;
end $$;
revoke all on function private.guard_edu() from public, anon, authenticated;
drop trigger if exists hiba_guard_edu on public.audits;
create trigger hiba_guard_edu before insert or update on public.audits for each row execute function private.guard_edu();

-- 임직원 교육 일지에 처음 채우는 방침, 목표, 지시사항. 회사 글이라 저장소에는 없고 서버에만 있다
create table if not exists public.edu_base (
  id smallint primary key default 1 check (id = 1),
  data jsonb not null
);
alter table public.edu_base enable row level security;
revoke all on public.edu_base from public, anon, authenticated;
grant select on public.edu_base to authenticated;
grant all on public.edu_base to service_role;
drop policy if exists edu_base_read on public.edu_base;
create policy edu_base_read on public.edu_base for select to authenticated using ((select private.my_role()) = 0);

-- 교육 화면에 띄운 QR. 띄워 둔 동안과 그 뒤 30분만 쓸 수 있다
create table if not exists private.edu_qr (
  audit uuid primary key references public.audits(id) on delete cascade,
  token text not null unique,
  until timestamptz not null
);
alter table private.edu_qr enable row level security;
revoke all on private.edu_qr from public, anon, authenticated;

-- 교육을 받은 사람이 자기 폰으로 남긴 서명. 잘못된 서명은 지우지 않고 뺀 때를 적어 둔다
create table if not exists public.edu_signs (
  id uuid primary key default gen_random_uuid(),
  audit uuid not null references public.audits(id) on delete cascade,
  site text not null,
  name text not null,
  nkey text not null,
  title text not null default '',
  lang smallint not null default 0,
  img text not null check (length(img) <= 20000),
  at timestamptz not null default now(),
  off_at timestamptz
);
create unique index if not exists edu_signs_one on public.edu_signs (audit, nkey) where off_at is null;
alter table public.edu_signs enable row level security;
revoke all on public.edu_signs from public, anon, authenticated;
grant select on public.edu_signs to authenticated;
grant all on public.edu_signs to service_role;
drop policy if exists edu_signs_read on public.edu_signs;
create policy edu_signs_read on public.edu_signs for select to authenticated using ((select private.my_role()) = 0);

-- 교육 날짜가 오늘이나 어제이고, 지우지 않았고, 결재 칸이 빈 일지만 서명을 받는다. 되면 null, 아니면 까닭
create or replace function private.edu_shut(o public.audits) returns text
language sql stable security definer set search_path = '' as $$
  select case when o.id is null or o.deleted or o.dept not like 'ed%' then 'token'
    when o.date not in ((now() at time zone 'Asia/Seoul')::date - 1, (now() at time zone 'Asia/Seoul')::date) then 'date'
    when jsonb_exists_any(o.data, private.stamp_cells(o.dept)) then 'mdone' end
$$;
revoke all on function private.edu_shut(public.audits) from public, anon, authenticated;

create or replace function public.edu_qr(a uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.audits; e text; t text;
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into o from public.audits x where x.id = a;
  e := private.edu_shut(o);
  if e is not null then return jsonb_build_object('err', e); end if;
  insert into private.edu_qr as q (audit, token, until)
  values (a, replace(gen_random_uuid()::text, '-', ''), now() + interval '30 minutes')
  on conflict (audit) do update set token = case when q.until > now() then q.token else excluded.token end, until = excluded.until
  returning token into t;
  return jsonb_build_object('token', t);
end $$;

-- 휴대폰이 여는 내용: 현장 이름, 날짜, 교육 종류, 이 폰에 묶인 이름. 다른 사람의 이름은 알려 주지 않는다
create or replace function public.edu_open(t text, p text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare o public.audits; sn text; h private.qr_phones; e text;
begin
  select x.* into o from private.edu_qr q join public.audits x on x.id = q.audit where q.token = t and q.until > now();
  e := private.edu_shut(o);
  if e in ('token', 'date') then return jsonb_build_object('err', 'token'); end if;
  select s.name into sn from public.sites s where s.id = o.site and not s.deleted;
  if not found then return jsonb_build_object('err', 'token'); end if;
  select * into h from private.qr_phones x where x.site = o.site and x.freed_at is null
    and x.phone = encode(sha256(convert_to(coalesce(p, ''), 'UTF8')), 'hex');
  return jsonb_build_object('site', o.site, 'name', sn, 'date', o.date, 'dept', o.dept, 'locked', e is not null, 'me', h.name,
    'title', (select m.title from public.edu_signs m where m.site = o.site and m.nkey = h.nkey and m.off_at is null order by m.at desc limit 1),
    'done', exists (select 1 from public.edu_signs m where m.audit = o.id and m.nkey = h.nkey and m.off_at is null));
end $$;

-- 서명 하나. 폰과 이름은 TBM 서명과 같은 묶음을 쓴다
create or replace function public.edu_send(t text, x jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.audits; s public.edu_signs; e text;
  nm text := btrim(coalesce(x->>'name', '')); tl text := btrim(coalesce(x->>'title', '')); im text := coalesce(x->>'img', '');
  k text := lower(regexp_replace(normalize(btrim(coalesce(x->>'name', '')), NFC), '\s+', '', 'g'));
begin
  select a.* into o from private.edu_qr q join public.audits a on a.id = q.audit where q.token = t and q.until > now();
  e := private.edu_shut(o);
  if e is not null then return jsonb_build_object('err', case e when 'date' then 'token' else e end); end if;
  if k = '' or length(nm) > 40 or tl = '' or length(tl) > 40 or coalesce(x->>'lang', '') !~ '^[0-4]$'
     or length(im) > 20000 or im !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$' then return jsonb_build_object('err', 'bad'); end if;
  perform pg_advisory_xact_lock(hashtextextended('edu|' || o.id::text, 0));
  e := private.qr_phone(o.site, nm, x->>'phone', false);
  if e is not null then return jsonb_build_object('err', e); end if;
  select * into s from public.edu_signs m where m.audit = o.id and m.nkey = k and m.off_at is null;
  -- 끊겨서 같은 서명을 다시 보낸 것이면 저장된 것으로 답한다
  if found then return case when s.img = im then '{"ok":true}'::jsonb else '{"err":"dup"}'::jsonb end; end if;
  if (select count(*) from public.edu_signs m where m.audit = o.id and m.off_at is null) >= 80 then return jsonb_build_object('err', 'full'); end if;
  perform private.qr_phone(o.site, nm, x->>'phone', true);
  insert into public.edu_signs (audit, site, name, nkey, title, lang, img) values (o.id, o.site, nm, k, tl, (x->>'lang')::smallint, im);
  return '{"ok":true}'::jsonb;
end $$;

-- 잘못된 서명을 뺀다. 결재가 시작된 일지의 것은 뺄 수 없다
create or replace function public.edu_unsign(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.edu_signs m set off_at = now() from public.audits a
    where m.id = i and m.off_at is null and a.id = m.audit and not jsonb_exists_any(a.data, private.stamp_cells(a.dept));
  return found;
end $$;

-- 하이바가 결재 단추와 QR 단추를 내도 되는지 묻는다
create or replace function public.edu_ready() returns boolean
language sql stable security definer set search_path = '' as $$ select 'sg_safe' = any(private.stamp_cells('edca')) $$;

revoke all on function public.edu_qr(uuid), public.edu_open(text, text), public.edu_send(text, jsonb), public.edu_unsign(uuid), public.edu_ready()
  from public, anon, authenticated;
grant execute on function public.edu_qr(uuid), public.edu_unsign(uuid), public.edu_ready() to authenticated;
grant execute on function public.edu_open(text, text), public.edu_send(text, jsonb) to anon, authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '안전교육 일지 준비 완료' as "결과";

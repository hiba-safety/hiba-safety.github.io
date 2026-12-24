-- 하이바 서버 준비 32: QR 서명은 폰 한 대에 한 사람
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 02, 06, 11번 가운데 하나를 다시 실행했다면 18번 다음에 이 파일도 다시 실행합니다.
begin;

-- 폰과 이름의 묶음. 폰이 스스로 만든 무작위 표시를 알아볼 수 없게 바꾼 값만 두고, 전화번호나 기기 번호는 받지 않는다.
-- 풀면 지우지 않고 누가 언제 풀었는지 적어 둔다
create table if not exists private.qr_phones (
  id uuid primary key default gen_random_uuid(),
  site text not null references public.sites(id),
  phone text not null,
  name text not null,
  nkey text not null,
  at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  freed_at timestamptz,
  freed_by uuid,
  freed_name text
);
create unique index if not exists qr_phones_phone on private.qr_phones (site, phone) where freed_at is null;
create unique index if not exists qr_phones_name on private.qr_phones (site, nkey) where freed_at is null;
alter table private.qr_phones enable row level security;
revoke all on private.qr_phones from public, anon, authenticated;

-- 이 폰이 이 이름으로 서명해도 되는지. 되면 null, 안 되면 까닭(phone 다른 이름으로 묶인 폰, taken 다른 폰에 묶인 이름, bad 표시가 없는 폰).
-- save가 참이면 처음 온 폰을 이름에 묶는다. 이름은 띄어쓰기와 대소문자를 빼고 견준다
create or replace function private.qr_phone(s text, nm text, p text, save boolean) returns text
language plpgsql security definer set search_path = '' as $$
declare o private.qr_phones; h text; k text := lower(regexp_replace(normalize(nm, NFC), '\s+', '', 'g'));
begin
  if p is null or p !~ '^[0-9a-f]{32}$' or k = '' then return 'bad'; end if;
  h := encode(sha256(convert_to(p, 'UTF8')), 'hex');
  select * into o from private.qr_phones q where q.site = s and q.phone = h and q.freed_at is null;
  if found then
    if o.nkey <> k then return 'phone'; end if;
    if save then update private.qr_phones q set last_at = now() where q.id = o.id; end if;
    return null; end if;
  if exists (select 1 from private.qr_phones q where q.site = s and q.nkey = k and q.freed_at is null) then return 'taken'; end if;
  if save then insert into private.qr_phones (site, phone, name, nkey) values (s, h, nm, k); end if;
  return null;
end $$;
revoke all on function private.qr_phone(text, text, text, boolean) from public, anon, authenticated;

-- 지금 쓰는 qr_send(06번 또는 11번)에 폰 확인만 더한다. 의견은 이름 없이도 보낼 수 있어야 하므로 폰을 묶지도 묻지도 않는다
do $do$
declare f text := pg_get_functiondef('public.qr_send(text, jsonb)'::regprocedure);
  a constant text := 'select * into o from public.records r where r.kind = k and r.id = rid;';
  b constant text := $q$if ref <> '' then insert into public.qr_images$q$;
begin
  if position('private.qr_phone(' in f) = 0 then
    if position(a in f) = 0 or position(b in f) = 0 then raise exception 'qr_send에서 고칠 자리를 찾지 못했습니다'; end if;
    f := replace(f, a, $q$if k <> 'op' and private.qr_phone(st.id, nm, x->>'phone', false) is not null then
    return jsonb_build_object('err', private.qr_phone(st.id, nm, x->>'phone', false)); end if;
  $q$ || a);
    f := replace(f, b, $q$if k <> 'op' then perform private.qr_phone(st.id, nm, x->>'phone', true); end if;
  $q$ || b);
    execute f; end if;
end $do$;

-- 근로자 폰이 자기 이름을 다시 받는다. 자기 표시를 보낸 폰에만 그 이름을 준다
create or replace function public.qr_me(t text, p text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('name', (select h.name from private.qr_phones h join public.qr_keys q on q.site = h.site
    where q.token = t and h.freed_at is null and h.phone = encode(sha256(convert_to(p, 'UTF8')), 'hex')))
$$;

-- 현장 직원: 묶인 폰 목록(이름과 날짜만)과 풀기
create or replace function public.qr_phones(s text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.can('tbm', 1) or not coalesce(s = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(y)) from (select q.id, q.name, q.at, q.last_at, q.freed_at, q.freed_name
    from private.qr_phones q where q.site = s and (q.freed_at is null or q.freed_at > now() - interval '90 days')
    order by q.freed_at desc nulls first, q.name limit 1000) y), '[]');
end $$;

create or replace function public.qr_unbind(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare o private.qr_phones;
begin
  select * into o from private.qr_phones q where q.id = i for update;
  if not found or not private.can('tbm', 2) or not coalesce(o.site = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if o.freed_at is not null then return false; end if;
  update private.qr_phones q set freed_at = now(), freed_by = auth.uid(),
    freed_name = (select coalesce(nullif(p.name, ''), p.login) from public.profiles p where p.id = auth.uid()) where q.id = i;
  return true;
end $$;

revoke all on function public.qr_me(text, text), public.qr_phones(text), public.qr_unbind(uuid) from public, anon, authenticated;
grant execute on function public.qr_me(text, text) to anon, authenticated;
grant execute on function public.qr_phones(text), public.qr_unbind(uuid) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '폰 한 대에 한 사람 준비 완료' as "결과";

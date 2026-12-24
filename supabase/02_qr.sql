-- 하이바 서버 준비 2: 휴대폰 QR 서명
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 근로자는 로그인하지 않고 현장 QR 안의 열쇠로 서명과 의견만 남긴다. 다른 기록은 볼 수 없다
begin;

-- 현장마다 QR 열쇠 하나. 새로 만들면 예전 QR은 못 쓴다
create table if not exists public.qr_keys (
  site text primary key references public.sites(id),
  token text not null unique,
  created_at timestamptz not null default now()
);

-- QR로 들어온 서명과 사진. 근로자에게는 파일 보관함을 열어 주지 않으려고 따로 둔다
create table if not exists public.qr_images (
  ref text primary key,
  site text not null references public.sites(id),
  kind text not null,
  img text not null check (length(img) <= 420000),
  at timestamptz not null default now()
);

alter table public.qr_keys enable row level security;
alter table public.qr_images enable row level security;
revoke all on public.qr_keys, public.qr_images from public, anon, authenticated;
grant select on public.qr_images to authenticated;
grant all on public.qr_keys, public.qr_images to service_role;
drop policy if exists qr_images_read on public.qr_images;
create policy qr_images_read on public.qr_images for select to authenticated
  using (kind = any((select private.readable_kinds())::text[]) and site = any((select private.my_sites())::text[]));

-- 직원이 QR을 만들 때 부른다
create or replace function public.qr_key(s text, renew boolean default false) returns text
language plpgsql security definer set search_path = '' as $$
declare t text;
begin
  if not private.can('ppe', 2) or not (s = any(private.my_sites())) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  insert into public.qr_keys as q (site, token) values (s, replace(gen_random_uuid()::text, '-', ''))
  on conflict (site) do update set
    token = case when renew then excluded.token else q.token end,
    created_at = case when renew then now() else q.created_at end
  returning token into t;
  return t;
end $$;

-- 근로자 휴대폰이 여는 내용: 현장 이름과 오늘 작업. 다른 사람 이름은 주지 않고 서명 수만 준다
create or replace function public.qr_open(t text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare st public.sites; d text := to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD');
begin
  select s.* into st from public.qr_keys q join public.sites s on s.id = q.site where q.token = t and not s.deleted;
  if not found then return jsonb_build_object('err', 'token'); end if;
  return jsonb_build_object('site', st.id, 'name', st.name, 'date', d,
    'locked', exists (select 1 from public.records a where a.kind = 'appr' and a.id = st.id || '|' || d
      and not a.deleted and a.data ? 'safe'),
    'works', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'data', w.data,
        'done', coalesce((select (b.data->>'done')::boolean from public.records b
          where b.kind = 'tbm' and b.id = w.id and not b.deleted), false),
        'signs', (select count(*) from public.records g where g.kind = 'sign' and g.parent = w.id and not g.deleted))
        order by w.updated_at)
      from public.records w where w.kind = 'work' and w.site = st.id and w.date = d and not w.deleted), '[]'));
end $$;

-- 서명이나 의견 하나 남기기. x.id는 휴대폰이 정한 번호라 끊겨서 다시 보내도 한 번만 저장된다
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
     or length(nm) > 40 or coalesce(x->>'lang', '') !~ '^[0-3]$'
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

-- 같은 저장 기능에서 QR 서명을 지우는 조건만 더했다
create or replace function public.save_records(rows jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r jsonb; o public.records; p public.records; a public.records; n public.records;
  res jsonb := '[]'; e text; v text; k text; d jsonb; del boolean; found_old boolean;
  rl smallint := private.my_role(); ms text[] := private.my_sites();
begin
  if rl is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 500 then
    raise exception 'bad request' using errcode = '22023'; end if;

  for r in select value from jsonb_array_elements(rows) loop
    e := null; o := null; p := null; a := null; n := null;
    k := r->>'kind'; v := private.kind_view(k);
    d := coalesce(r->'data', '{}'); del := coalesce((r->>'deleted')::boolean, false);
    n.site := r->>'site'; n.date := r->>'date'; n.parent := r->>'parent';

    if v is null or coalesce(r->>'id', '') = '' or length(r->>'id') > 200
       or jsonb_typeof(d) <> 'object' or length(d::text) > 65536 then e := 'bad';
    elsif not private.can(v, 2) then e := 'denied'; end if;

    -- TBM, 서명, 점검은 작업에 딸린 기록이라 현장과 날짜를 작업에서 가져온다
    if e is null and k in ('tbm','sign','check') then
      select * into p from public.records x where x.kind = 'work' and x.id = n.parent and not x.deleted;
      if not found or left(r->>'id', length(n.parent)) <> n.parent then e := 'noparent';
      else n.site := p.site; n.date := p.date; end if;
    elsif e is null then n.parent := null; end if;

    if e is null then
      if k in ('cyc','case','closed','tpl','setting') then n.site := null; n.date := null;
      elsif n.site is null or not (n.site = any(ms)) then e := 'denied';
      elsif k in ('work','wx','tidy','appr') and n.date is null then e := 'bad';
      elsif n.date is not null and n.date !~ '^\d{4}-\d\d-\d\d$' then e := 'bad';
      elsif k in ('wx','appr') and r->>'id' <> n.site || '|' || n.date then e := 'bad';
      elsif k = 'cd' and left(r->>'id', length(n.site) + 1) <> n.site || '|' then e := 'bad';
      end if;
    end if;

    if e is null then
      -- 같은 날 서류의 결재와 수정이 동시에 들어오면 차례로 처리한다
      if n.site is not null and n.date is not null then
        perform pg_advisory_xact_lock(hashtextextended(n.site || '|' || n.date, 0)); end if;
      perform pg_advisory_xact_lock(hashtextextended(k || '/' || (r->>'id'), 1));
      select * into o from public.records x where x.kind = k and x.id = r->>'id';
      found_old := found;
      if found_old and (o.site is distinct from n.site or o.date is distinct from n.date) then e := 'denied';
      elsif found_old and o.data - 'uid' = d - 'uid' and o.deleted = del then
        -- 전송이 끊겨 같은 내용을 다시 보낸 경우
        res := res || jsonb_build_object('kind', k, 'id', o.id, 'ok', true, 'rev', o.rev);
        continue;
      elsif k in ('work','wx','tbm','sign','check','tidy') and exists (
        select 1 from public.records x where x.kind = 'appr' and x.id = n.site || '|' || n.date
          and not x.deleted and x.data ? 'safe') then e := 'locked';
      -- 서명은 바꿀 수 없다. 로그인 없이 QR로 들어온 서명만 지울 수 있고, 지운 자리에는 다시 서명할 수 있다
      elsif found_old and k in ('sign','ppe') and not o.deleted and not (del and o.data ? 'qr') then e := 'signed';
      elsif coalesce((r->>'rev')::integer, 0) <> coalesce(o.rev, 0) then e := 'conflict';
      end if;
    end if;

    -- 결재 순서: 안전관리자, 그다음 현장소장(최종 또는 반려). 최종결재 뒤에는 바꿀 수 없다
    if e is null and k = 'appr' then
      if del then e := 'denied';
      elsif o.data ? 'chief' then e := 'locked';
      elsif o.data ? 'safe' then
        if rl <> 2 then e := 'denied';
        elsif d ? 'chief' and jsonb_typeof(d->'chief') = 'object' then
          d := o.data || jsonb_build_object('chief', (d->'chief') || jsonb_build_object('uid', auth.uid()));
        elsif coalesce(d->>'back', '') <> '' then d := jsonb_build_object('back', d->>'back');
        else e := 'bad'; end if;
      elsif rl <> 1 then e := 'denied';
      elsif jsonb_typeof(d->'safe') is distinct from 'object' then e := 'bad';
      else
        d := jsonb_strip_nulls(jsonb_build_object('reason', d->'reason',
          'safe', (d->'safe') || jsonb_build_object('uid', auth.uid())));
      end if;
    end if;

    if e is null then
      insert into public.records as t (kind, id, site, date, parent, data, deleted, rev, updated_at, updated_by)
      values (k, r->>'id', n.site, n.date, n.parent, d, del, 1, clock_timestamp(), auth.uid())
      on conflict (kind, id) do update set data = excluded.data, deleted = excluded.deleted,
        rev = t.rev + 1, updated_at = excluded.updated_at, updated_by = excluded.updated_by
      returning * into o;
      res := res || jsonb_build_object('kind', k, 'id', o.id, 'ok', true, 'rev', o.rev);
    else
      res := res || jsonb_build_object('kind', k, 'id', r->>'id', 'ok', false, 'err', e,
        'row', case when e in ('conflict','locked','signed') and o.id is not null then to_jsonb(o) end);
    end if;
  end loop;
  return res;
end $$;

revoke all on function public.save_records(jsonb), public.qr_key(text, boolean), public.qr_open(text), public.qr_send(text, jsonb)
  from public, anon, authenticated;
grant execute on function public.save_records(jsonb), public.qr_key(text, boolean) to authenticated;
grant execute on function public.qr_open(text), public.qr_send(text, jsonb) to anon, authenticated;

commit;

select 'QR 서명 준비 완료' as "결과";

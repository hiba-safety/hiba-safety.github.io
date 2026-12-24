-- 하이바 서버 준비 1: 기록 보관할 자리와 접근 규칙
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

create schema if not exists private;
revoke all on schema private from public;

-- ---------- 표 ----------
create table if not exists public.sites (
  id text primary key check (id ~ '^[A-Za-z0-9_-]{1,64}$'),
  name text not null check (length(name) between 1 and 80),
  deleted boolean not null default false,
  created_at timestamptz not null default now()
);

-- role: 0 본사 안전팀, 1 안전관리자, 2 현장소장, 3 관리감독자 / sites가 비어 있으면(null) 전체 현장
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  login text not null unique,
  name text not null default '',
  role smallint not null default 3 check (role between 0 and 3),
  sites text[],
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- level: 0 없음, 1 보기, 2 작성 (본사 안전팀은 항상 2라서 표에 두지 않음)
create table if not exists public.perms (
  role smallint not null check (role between 1 and 3),
  view text not null,
  level smallint not null check (level between 0 and 2),
  primary key (role, view)
);

insert into public.perms (role, view, level)
select r.role, v.view, substr(r.levels, v.n::int, 1)::smallint
from (values (1, '222222222212220'), (2, '111211122111100'), (3, '122221201101100')) r(role, levels),
     unnest(array['meet','tbm','check','op','eq','dwg','ppe','appr','doc','cyc','month','cases','find','link','set'])
       with ordinality v(view, n)
on conflict do nothing;

-- 모든 업무 기록. 사진과 서명 그림은 여기 넣지 않고 파일 보관함 경로만 적는다
create table if not exists public.records (
  kind text not null,
  id text not null check (length(id) between 1 and 200),
  site text references public.sites(id),
  date text check (date ~ '^\d{4}-\d\d-\d\d$'),
  parent text,
  data jsonb not null default '{}',
  deleted boolean not null default false,
  rev integer not null default 1,
  updated_at timestamptz not null default clock_timestamp(),
  updated_by uuid,
  primary key (kind, id)
);
create index if not exists records_updated on public.records (updated_at, kind, id);
create index if not exists records_site on public.records (site, date);

create table if not exists public.logs (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  uid uuid,
  by_name text not null default '',
  text text not null check (length(text) <= 500)
);

-- ---------- 권한 계산 ----------
create or replace function private.my_role() returns smallint
language sql stable security definer set search_path = '' as $$
  select p.role from public.profiles p where p.id = auth.uid() and p.active
$$;

create or replace function private.my_sites() returns text[]
language sql stable security definer set search_path = '' as $$
  select coalesce(p.sites, (select array_agg(s.id) from public.sites s), '{}')
  from public.profiles p where p.id = auth.uid() and p.active
$$;

create or replace function private.can(v text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((
    select p.role = 0 or exists (
      select 1 from public.perms m where m.role = p.role and m.view = v and m.level >= l)
    from public.profiles p where p.id = auth.uid() and p.active), false)
$$;

create or replace function private.kind_view(k text) returns text
language sql immutable set search_path = '' as $$
  select case k
    when 'work' then 'meet'   when 'wx' then 'meet'
    when 'tbm' then 'tbm'     when 'sign' then 'tbm'
    when 'check' then 'check' when 'tidy' then 'check'
    when 'op' then 'op'
    when 'equip' then 'eq'    when 'permit' then 'eq'
    when 'dwg' then 'dwg'     when 'ppe' then 'ppe'
    when 'appr' then 'doc'
    when 'cyc' then 'cyc'     when 'cd' then 'cyc'
    when 'case' then 'cases'
    when 'closed' then 'link' when 'tpl' then 'link'
    when 'setting' then 'set' end
$$;

-- 작업, TBM, 점검, 결재는 여러 화면의 집계에 쓰여 담당 현장이면 볼 수 있다
create or replace function private.readable_kinds() returns text[]
language sql stable security definer set search_path = '' as $$
  select case when private.my_role() is null then '{}'::text[] else
    array['work','wx','tbm','sign','check','tidy','appr','case','closed','tpl','setting']
    || array(select k from unnest(array['op','equip','permit','dwg','ppe','cyc','cd']) k
             where private.can(private.kind_view(k), 1)) end
$$;

-- ---------- 저장 ----------
-- rows: [{kind,id,site,date,parent,data,deleted,rev}], rev는 마지막으로 본 번호(새 기록은 0)
-- 결과: 건마다 {kind,id,ok,rev} 또는 {kind,id,ok:false,err,row}. 한 건이 막혀도 나머지는 저장된다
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
      elsif found_old and k in ('sign','ppe') then e := 'signed';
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

-- 브라우저에 있던 예전 기록 옮기기. 본사 안전팀만, 이미 서버에 있는 기록은 덮어쓰지 않는다
create or replace function public.import_records(rows jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer;
begin
  if private.my_role() is distinct from 0::smallint then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 500 then
    raise exception 'bad request' using errcode = '22023'; end if;
  if exists (select 1 from jsonb_array_elements(rows) x
    where private.kind_view(x->>'kind') is null or length((x->'data')::text) > 65536
       or jsonb_typeof(x->'data') is distinct from 'object') then
    raise exception 'bad record' using errcode = '22023'; end if;
  insert into public.records (kind, id, site, date, parent, data, updated_by)
  select x->>'kind', x->>'id', x->>'site', x->>'date', x->>'parent', x->'data', auth.uid()
  from jsonb_array_elements(rows) x
  on conflict do nothing;
  get diagnostics c = row_count;
  return c;
end $$;

create or replace function public.add_log(t text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  insert into public.logs (uid, by_name, text)
  select p.id, coalesce(nullif(p.name, ''), p.login), left(t, 500)
  from public.profiles p where p.id = auth.uid();
end $$;

-- ---------- 계정 ----------
-- 맨 처음 만든 계정 하나만 본사 안전팀이 된다. 그 뒤의 계정은 관리자가 등록해야 쓸 수 있다
create or replace function private.first_admin() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(4021);
  if not exists (select 1 from public.profiles) then
    insert into public.profiles (id, login, role)
    values (new.id, coalesce(split_part(new.email, '@', 1), new.id::text), 0);
  end if;
  return new;
end $$;
drop trigger if exists hiba_first_admin on auth.users;
create trigger hiba_first_admin after insert on auth.users
  for each row execute function private.first_admin();

-- 관리자가 한 명도 남지 않는 일을 막는다
create or replace function private.keep_admin() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if old.role = 0 and old.active and (new.role <> 0 or not new.active or new.sites is not null) then
    perform pg_advisory_xact_lock(4021);
    if not exists (select 1 from public.profiles p
      where p.id <> old.id and p.role = 0 and p.active and p.sites is null) then
      raise exception 'last admin' using errcode = '23514'; end if;
  end if;
  return new;
end $$;
drop trigger if exists hiba_keep_admin on public.profiles;
create trigger hiba_keep_admin before update on public.profiles
  for each row execute function private.keep_admin();

-- ---------- 접근 규칙 ----------
alter table public.sites enable row level security;
alter table public.profiles enable row level security;
alter table public.perms enable row level security;
alter table public.records enable row level security;
alter table public.logs enable row level security;

revoke all on public.sites, public.profiles, public.perms, public.records, public.logs from public, anon, authenticated;
grant select on public.sites, public.profiles, public.perms, public.records, public.logs to authenticated;
grant insert (id, name), update (name, deleted) on public.sites to authenticated;
grant update (name, role, sites, active) on public.profiles to authenticated;
grant update (level) on public.perms to authenticated;
grant all on public.sites, public.profiles, public.perms, public.records, public.logs to service_role;

drop policy if exists sites_read on public.sites;
create policy sites_read on public.sites for select to authenticated
  using (id = any((select private.my_sites())::text[]) or (select private.can('set', 2)));
drop policy if exists sites_add on public.sites;
create policy sites_add on public.sites for insert to authenticated with check ((select private.can('set', 2)));
drop policy if exists sites_edit on public.sites;
create policy sites_edit on public.sites for update to authenticated
  using ((select private.can('set', 2))) with check ((select private.can('set', 2)));

drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select private.my_role()) = 0);
drop policy if exists profiles_edit on public.profiles;
create policy profiles_edit on public.profiles for update to authenticated
  using ((select private.my_role()) = 0) with check ((select private.my_role()) = 0);

drop policy if exists perms_read on public.perms;
create policy perms_read on public.perms for select to authenticated using ((select private.my_role()) is not null);
drop policy if exists perms_edit on public.perms;
create policy perms_edit on public.perms for update to authenticated
  using ((select private.my_role()) = 0) with check ((select private.my_role()) = 0);

drop policy if exists records_read on public.records;
create policy records_read on public.records for select to authenticated
  using (kind = any((select private.readable_kinds())::text[])
    and (site is null or site = any((select private.my_sites())::text[])));

drop policy if exists logs_read on public.logs;
create policy logs_read on public.logs for select to authenticated using ((select private.can('set', 1)));

-- 새로 만든 함수는 누구나 부를 수 있는 것이 기본값이라 하나씩 막고 연다
revoke all on all functions in schema private from public, anon;
grant usage on schema private to authenticated, service_role;
grant execute on function private.my_role(), private.my_sites(), private.can(text, integer),
  private.kind_view(text), private.readable_kinds() to authenticated, service_role;
revoke all on function public.save_records(jsonb), public.import_records(jsonb), public.add_log(text) from public, anon;
grant execute on function public.save_records(jsonb), public.import_records(jsonb), public.add_log(text) to authenticated;

-- ---------- 사진 보관함 (비공개) ----------
-- 경로: 현장/종류/파일이름. 현장과 관계없는 파일은 _/종류/파일이름
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('files', 'files', false, 5242880, array['image/jpeg','image/png',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists hiba_files_read on storage.objects;
create policy hiba_files_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 2) = any((select private.readable_kinds())::text[])
    and (split_part(name, '/', 1) = '_' or split_part(name, '/', 1) = any((select private.my_sites())::text[])));
drop policy if exists hiba_files_add on storage.objects;
create policy hiba_files_add on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and private.can(private.kind_view(split_part(name, '/', 2)), 2)
    and (split_part(name, '/', 1) = '_' or split_part(name, '/', 1) = any((select private.my_sites())::text[])));
drop policy if exists hiba_files_del on storage.objects;
create policy hiba_files_del on storage.objects for delete to authenticated
  using (bucket_id = 'files' and (select private.my_role()) = 0);

commit;

select '하이바 준비 완료' as "결과";

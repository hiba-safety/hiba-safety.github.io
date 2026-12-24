-- 하이바 서버 준비 34: 현장 스캔본 제출과 본사 검토의견
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 23번이 먼저 실행되어 있어야 합니다.
-- 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다. 다른 파일을 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

do $$ begin
  if to_regprocedure('private.audit_can(text, integer)') is null then
    raise exception '22번과 23번을 먼저 실행해 주세요'; end if;
end $$;

-- 처음 권한. scan: 현장의 삼성 안전인정제 스캔본. 안전관리자와 현장소장은 제출, 관리감독자는 열람. 설정의 '역할별 권한'에서 바꿀 수 있다
insert into public.perms (role, view, level) values (1, 'scan', 2), (2, 'scan', 2), (3, 'scan', 1) on conflict do nothing;

-- 스캔본은 audits 표에 그대로 둔다. ref 품안공 회의록, etc 그 밖의 서류. 현장은 PDF로 넣은 것만 볼 수 있고 본사가 작성 중인 서류는 보이지 않는다
drop policy if exists audits_scan_read on public.audits;
create policy audits_scan_read on public.audits for select to authenticated
  using (dept in ('ref', 'etc') and data ? 'pdf' and site = any((select private.my_sites())::text[]) and (select private.can('scan', 1)));

-- 스캔본 제출. 새로 넣기만 하고 고칠 수 없다. 그림은 그 현장의 scan 아래 것만 적을 수 있고, 올린 사람 이름은 서버가 적는다
create or replace function public.put_scan(p jsonb) returns public.audits
language plpgsql security definer set search_path = '' as $$
declare o public.audits; s text := p->>'site'; nm text; f jsonb := p->'pages';
begin
  if not private.can('scan', 2) or not coalesce(s = any(private.my_sites()), false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if not coalesce(p->>'dept' in ('ref', 'etc'), false) or jsonb_typeof(f) is distinct from 'array' then
    raise exception 'bad request' using errcode = '22023'; end if;
  if jsonb_array_length(f) not between 1 and 60 or length(coalesce(p->>'name', '')) not between 1 and 200 or length(coalesce(p->>'title', '')) > 80
     or p->>'dept' = 'etc' and btrim(coalesce(p->>'title', '')) = ''
     or exists (select 1 from jsonb_array_elements(f) e where jsonb_typeof(e) <> 'string'
       or left(e #>> '{}', length(s) + 8) <> 'f:' || s || '/scan/' or substr(e #>> '{}', length(s) + 9) !~ '^[A-Za-z0-9_-]{1,80}\.(jpg|png)$') then
    raise exception 'bad request' using errcode = '22023'; end if;
  select coalesce(nullif(x.name, ''), x.login) into nm from public.profiles x where x.id = auth.uid();
  perform pg_advisory_xact_lock(hashtextextended('audit/' || (p->>'id'), 0));
  select * into o from public.audits x where x.id = (p->>'id')::uuid;
  -- 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if found then
    if o.created_by = auth.uid() and o.site = s and o.data->'pdf'->'p' = f then return o; end if;
    raise exception 'conflict'; end if;
  insert into public.audits (id, dept, site, date, data, created_by, updated_by)
  values ((p->>'id')::uuid, p->>'dept', s, (p->>'date')::date,
    jsonb_strip_nulls(jsonb_build_object('fin', 1, 'who', nm, 'title', nullif(btrim(p->>'title'), ''), 'pdf', jsonb_build_object('n', p->>'name', 'p', f))),
    auth.uid(), auth.uid()) returning * into o;
  return o;
end $$;

-- 본사 검토의견. 스캔본은 건드리지 않고 따로 둔다. marks: 의견마다 {id, p 쪽, x y w h 자리(쪽 크기에 대한 비율), t 글, n 쓴 사람, uid, at}. view: 쪽마다 {r 돌림, a 기울기}
-- hist에는 고치기 전에 보냈던 의견이 차례로 남는다
create table if not exists public.reviews (
  audit uuid primary key references public.audits(id),
  marks jsonb not null default '[]',
  view jsonb not null default '[]',
  rev integer not null default 1,
  uid uuid not null,
  name text not null,
  at timestamptz not null default clock_timestamp(),
  seen_uid uuid,
  seen_name text,
  seen_at timestamptz,
  hist jsonb not null default '[]'
);
alter table public.reviews enable row level security;
revoke all on public.reviews from public, anon, authenticated;
grant select on public.reviews to authenticated;
grant all on public.reviews to service_role;
-- 그 스캔본을 볼 수 있는 사람만 의견을 본다(audits의 규칙이 그대로 걸린다)
drop policy if exists reviews_read on public.reviews;
create policy reviews_read on public.reviews for select to authenticated
  using (exists (select 1 from public.audits a where a.id = audit and not a.deleted));

-- 본사 안전팀만 쓴다. 쓴 사람 이름은 보낸 값을 믿지 않고 계정에서 가져온다. 남이 쓴 의견을 고치면 고친 사람 이름이 된다
create or replace function public.put_review(p_audit uuid, p_rev integer, p_marks jsonb, p_view jsonb) returns public.reviews
language plpgsql security definer set search_path = '' as $$
declare a public.audits; o public.reviews; nm text; lg text; m jsonb; q jsonb; r jsonb := '[]'; v jsonb := '[]'; k text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  select btrim(x.name), x.login into nm, lg from public.profiles x where x.id = auth.uid();
  if coalesce(nm, '') = '' or lower(nm) = lower(lg) then raise exception 'noname'; end if;
  perform pg_advisory_xact_lock(hashtextextended('audit/' || p_audit, 0));
  select * into a from public.audits x where x.id = p_audit and not x.deleted;
  if not found or not (a.site = any(private.my_sites())) or not a.data ? 'pdf' then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(p_marks) is distinct from 'array' or jsonb_typeof(p_view) is distinct from 'array' then raise exception 'bad request' using errcode = '22023'; end if;
  if jsonb_array_length(p_marks) > 300 or jsonb_array_length(p_view) > 60 then raise exception 'bad request' using errcode = '22023'; end if;
  select * into o from public.reviews x where x.audit = p_audit;
  if coalesce(o.rev, 0) <> coalesce(p_rev, 0) then raise exception 'conflict'; end if;
  for m in select value from jsonb_array_elements(p_marks) loop
    if jsonb_typeof(m) <> 'object' or coalesce(m->>'id', '') !~ '^[a-z0-9]{1,40}$' or jsonb_typeof(m->'t') is distinct from 'string'
       or length(btrim(m->>'t')) not between 1 and 1000 or coalesce(m->>'p', '') !~ '^\d{1,2}$' then raise exception 'bad request' using errcode = '22023'; end if;
    foreach k in array array['x', 'y', 'w', 'h'] loop
      if jsonb_typeof(m->k) is distinct from 'number' or (m->>k)::numeric not between -0.5 and 1.5 then raise exception 'bad request' using errcode = '22023'; end if;
    end loop;
    select e into q from jsonb_array_elements(coalesce(o.marks, '[]')) e where e->>'id' = m->>'id' limit 1;
    if q->>'t' is distinct from btrim(m->>'t') then
      q := jsonb_build_object('n', nm, 'uid', auth.uid(), 'at', floor(extract(epoch from clock_timestamp()) * 1000)::bigint); end if;
    r := r || jsonb_build_object('id', m->>'id', 'p', (m->>'p')::integer, 'x', m->'x', 'y', m->'y', 'w', m->'w', 'h', m->'h',
      't', btrim(m->>'t'), 'n', q->'n', 'uid', q->'uid', 'at', q->'at');
  end loop;
  for m in select value from jsonb_array_elements(p_view) loop
    if jsonb_typeof(m) <> 'object' or coalesce(m->>'r', '') !~ '^[0-3]$' or jsonb_typeof(m->'a') is distinct from 'number'
       or (m->>'a')::numeric not between -45 and 45 then raise exception 'bad request' using errcode = '22023'; end if;
    v := v || jsonb_build_object('r', (m->>'r')::integer, 'a', m->'a');
  end loop;
  insert into public.reviews as t (audit, marks, view, uid, name) values (p_audit, r, v, auth.uid(), nm)
  on conflict (audit) do update set marks = excluded.marks, view = excluded.view, rev = t.rev + 1, uid = excluded.uid, name = excluded.name,
    at = clock_timestamp(), seen_uid = null, seen_name = null, seen_at = null,
    hist = t.hist || jsonb_build_object('marks', t.marks, 'view', t.view, 'name', t.name, 'at', t.at, 'seen_name', t.seen_name, 'seen_at', t.seen_at)
  returning * into o;
  return o;
end $$;

-- 현장이 의견을 확인했다는 표시. 처음 확인한 사람과 시각이 남는다
create or replace function public.see_review(p_audit uuid, p_rev integer) returns public.reviews
language plpgsql security definer set search_path = '' as $$
declare a public.audits; o public.reviews;
begin
  select * into a from public.audits x where x.id = p_audit and not x.deleted;
  if not found or not coalesce(private.my_role() in (1, 2), false) or not (a.site = any(private.my_sites()))
     or not (private.audit_can(a.dept, 1) or a.dept in ('ref', 'etc') and private.can('scan', 1)) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  update public.reviews x set seen_uid = auth.uid(), seen_at = clock_timestamp(),
    seen_name = (select coalesce(nullif(p.name, ''), p.login) from public.profiles p where p.id = auth.uid())
  where x.audit = p_audit and x.rev = p_rev and x.seen_at is null;
  select * into o from public.reviews x where x.audit = p_audit;
  if o.rev is distinct from p_rev then raise exception 'conflict'; end if;
  return o;
end $$;

-- 현장이 잘못 올린 스캔본 지우기. 본사가 검토한 뒤에는 본사만 지울 수 있다(본사는 put_audit으로 지운다)
create or replace function public.del_scan(p_audit uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare a public.audits;
begin
  perform pg_advisory_xact_lock(hashtextextended('audit/' || p_audit, 0));
  select * into a from public.audits x where x.id = p_audit and not x.deleted;
  if not found or not private.can('scan', 2) or not (a.site = any(private.my_sites())) or a.dept not in ('ref', 'etc')
     or not coalesce(left(a.data->'pdf'->'p'->>0, length(a.site) + 8) = 'f:' || a.site || '/scan/', false) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if exists (select 1 from public.reviews r where r.audit = p_audit) then raise exception 'reviewed'; end if;
  update public.audits x set deleted = true, rev = x.rev + 1, updated_by = auth.uid(), updated_at = now() where x.id = p_audit;
end $$;

-- 의견이 달린 스캔본은 다른 그림으로 바꿀 수 없다. 의견의 자리와 근거가 어긋나기 때문이다
create or replace function private.keep_reviewed() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (new.data->'pdf') is distinct from (old.data->'pdf') and exists (select 1 from public.reviews r where r.audit = old.id) then
    raise exception 'reviewed'; end if;
  return new;
end $$;
drop trigger if exists hiba_reviewed on public.audits;
create trigger hiba_reviewed before update on public.audits for each row execute function private.keep_reviewed();

-- 스캔본 그림은 files 보관함의 현장/scan/ 아래에 둔다. 본사가 현장/sam/에 넣은 스캔본은 그 서류에 적혀 있는 그림만 현장에서 볼 수 있다
create or replace function private.scan_file(n text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.audits a where a.dept in ('ref', 'etc') and not a.deleted and a.data ? 'pdf'
    and a.site = split_part(n, '/', 1) and position('"f:' || n || '"' in (a.data->'pdf')::text) > 0)
$$;
drop policy if exists hiba_scan_read on storage.objects;
create policy hiba_scan_read on storage.objects for select to authenticated
  using (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and case split_part(name, '/', 2) when 'scan' then (select private.can('scan', 1)) or (select private.can('sam', 1))
      when 'sam' then (select private.can('scan', 1)) and private.scan_file(name) else false end);
drop policy if exists hiba_scan_add on storage.objects;
create policy hiba_scan_add on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and split_part(name, '/', 1) = any((select private.my_sites())::text[])
    and split_part(name, '/', 2) = 'scan' and (select private.can('scan', 2)));

revoke all on function private.keep_reviewed(), private.scan_file(text) from public, anon;
grant execute on function private.scan_file(text) to authenticated, service_role;
revoke all on function public.put_scan(jsonb), public.put_review(uuid, integer, jsonb, jsonb), public.see_review(uuid, integer), public.del_scan(uuid) from public, anon;
grant execute on function public.put_scan(jsonb), public.put_review(uuid, integer, jsonb, jsonb), public.see_review(uuid, integer), public.del_scan(uuid) to authenticated;

commit;

-- 바뀐 것을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '스캔본 검토의견 준비 완료' as "결과";

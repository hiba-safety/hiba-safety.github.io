-- 하이바 서버 준비 22: 결재한 삼성 안전인정제 서류 잠그기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 이미 저장된 서류의 내용은 바뀌지 않습니다.
-- 12_stamps.sql을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

-- 이 서류 종류를 보거나(1) 쓸(2) 수 있는지. 서류마다 권한을 다르게 할 때는 이 함수 하나만 고친다
create or replace function private.audit_can(dept text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$ select private.can('sam', l) $$;

-- 결재를 취소한 기록. 누가 언제 왜 취소했는지와 결재받은 때의 내용을 그대로 남긴다. 고치거나 지우는 길은 없다
create table if not exists public.audit_cancels (
  id uuid primary key default gen_random_uuid(),
  audit uuid not null,
  dept text not null,
  site text not null,
  date date not null,
  data jsonb not null,
  reason text not null,
  uid uuid not null,
  name text not null,
  at timestamptz not null default clock_timestamp()
);
create index if not exists audit_cancels_audit on public.audit_cancels (audit, at);
alter table public.audit_cancels enable row level security;
revoke all on public.audit_cancels from public, anon, authenticated;
grant select on public.audit_cancels to authenticated;
grant all on public.audit_cancels to service_role;
drop policy if exists audit_cancels_read on public.audit_cancels;
create policy audit_cancels_read on public.audit_cancels for select to authenticated
  using (private.audit_can(dept, 1) and site = any((select private.my_sites())::text[]));

-- 서류마다 결재 칸. 12번에 법령준수 점검보고서(law)와 부적합 사항 관리 리스트(nc)를 더했다
create or replace function private.stamp_cells(dept text) returns text[]
language sql immutable set search_path = '' as $$
  select case
    when dept in ('safety', 'exec', 'law') then array['sg_safe', 'sg_boss']
    when dept = 'nc' then array['sg_who', 'sg_safe', 'sg_boss']
    when dept = 'ref' then array['sg_wr', 'sg_chief']
    when dept = 'minutes' then array['sg_cv2', 'sg_cv3', 'sg_cv4', 'sg_cv5', 'sg_cv6']
    else '{}'::text[] end
$$;

-- 12번과 같고, 부적합 사항 관리 리스트의 첫 결재 칸(sg_who)만 더했다. 다른 서류의 sg_who는 저장할 때 막힌다
create or replace function public.use_stamp(p_doc text, p_ref text, p_cell text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); s public.stamps; u public.stamp_uses; nm text; rl smallint := private.my_role();
begin
  if rl is null or p_ref is null or length(p_ref) > 200 then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_doc = 'appr' then
    if not private.can('doc', 2) or not coalesce(split_part(p_ref, '|', 1) = any(private.my_sites()), false)
       or not coalesce((p_cell = 'safe' and rl = 1) or (p_cell = 'chief' and rl = 2), false) then
      raise exception 'not allowed' using errcode = '42501'; end if;
  elsif p_doc = 'audit' then
    if not private.can('sam', 2) or not coalesce(p_cell ~ '^sg_(who|safe|boss|wr|chief|cv[2-6])$', false) then
      raise exception 'not allowed' using errcode = '42501'; end if;
    -- 이미 저장된 서류면 그 서류의 결재 칸이 맞는지도 본다. 아직 저장 전이면 저장할 때 본다
    if exists (select 1 from public.audits a where a.id::text = p_ref and not (p_cell = any(private.stamp_cells(a.dept)))) then
      raise exception 'not allowed' using errcode = '42501'; end if;
  else raise exception 'not allowed' using errcode = '42501'; end if;
  select * into s from public.stamps x where x.uid = me;
  if not found then raise exception 'no stamp'; end if;
  select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = me;
  insert into public.stamp_imgs (id, img) values (s.id, s.img) on conflict do nothing;
  insert into public.stamp_uses (stamp, uid, name, doc, ref, cell)
  values (s.id, me, nm, p_doc, p_ref, p_cell) returning * into u;
  return jsonb_build_object('id', u.id, 'name', u.name, 'at', u.at);
end $$;

-- 12번과 같고, 취소한 결재의 도장도 그 이력을 볼 수 있는 사람에게 보여 준다
create or replace function public.get_stamp(p_id uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare u public.stamp_uses;
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into u from public.stamp_uses x where x.id = p_id;
  if found and (u.uid = auth.uid()
    or (u.doc = 'appr' and exists (select 1 from public.records r where r.kind = 'appr' and r.id = u.ref and not r.deleted
      and r.site = any(private.my_sites()) and r.data->u.cell->>'img' = 's:' || u.id))
    or (u.doc = 'audit' and (exists (select 1 from public.audits a where a.id::text = u.ref and not a.deleted
      and a.site = any(private.my_sites()) and private.audit_can(a.dept, 1) and a.data->u.cell->>'s' = 's:' || u.id)
      or exists (select 1 from public.audit_cancels c where c.audit::text = u.ref
      and c.site = any(private.my_sites()) and private.audit_can(c.dept, 1) and c.data->u.cell->>'s' = 's:' || u.id)))) then
    return (select i.img from public.stamp_imgs i where i.id = u.stamp); end if;
  raise exception 'not allowed' using errcode = '42501';
end $$;

-- 결재 칸이 하나라도 찼으면 내용, 현장, 날짜를 바꾸거나 삭제할 수 없다.
-- 비어 있는 다음 결재 칸을 채우는 것과 PDF로 저장했다는 표시(fin)만 된다. 결재 칸이 없는 서류와 PDF로 첨부한 서류는 그대로다
create or replace function private.lock_audit() returns trigger
language plpgsql security definer set search_path = '' as $$
declare cells text[] := private.stamp_cells(old.dept); signed text[];
begin
  if old.deleted or old.data ? 'pdf' or coalesce(current_setting('hiba.cancel', true), '') = old.id::text then return new; end if;
  select coalesce(array_agg(c), '{}') into signed from unnest(cells) c where jsonb_typeof(old.data->c) = 'object';
  if cardinality(signed) = 0 then return new; end if;
  if new.deleted or new.dept is distinct from old.dept or new.site is distinct from old.site or new.date is distinct from old.date
     or (new.data - cells - 'fin'::text - 'tot'::text) is distinct from (old.data - cells - 'fin'::text - 'tot'::text)
     or (old.data ? 'tot' and new.data->'tot' is distinct from old.data->'tot')
     or exists (select 1 from unnest(signed) c where new.data->c is distinct from old.data->c) then
    raise exception 'locked'; end if;
  return new;
end $$;
drop trigger if exists hiba_lock on public.audits;
create trigger hiba_lock before update on public.audits
  for each row execute function private.lock_audit();

-- 결재 취소. 결재 칸을 모두 비우고, 그 전 내용을 이력에 남긴다
create or replace function public.cancel_audit(p_id uuid, p_rev integer, p_reason text) returns public.audits
language plpgsql security definer set search_path = '' as $$
declare o public.audits; cells text[]; nm text; why text := btrim(coalesce(p_reason, ''));
begin
  if length(why) not between 2 and 300 then raise exception 'reason'; end if;
  perform pg_advisory_xact_lock(hashtextextended('audit/' || p_id, 0));
  select * into o from public.audits x where x.id = p_id and not x.deleted;
  if not found or not private.audit_can(o.dept, 2) or not (o.site = any(private.my_sites())) then raise exception 'not allowed' using errcode = '42501'; end if;
  if o.rev is distinct from p_rev then raise exception 'conflict'; end if;
  cells := private.stamp_cells(o.dept);
  if not exists (select 1 from unnest(cells) c where jsonb_typeof(o.data->c) = 'object') then raise exception 'not signed'; end if;
  select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
  insert into public.audit_cancels (audit, dept, site, date, data, reason, uid, name)
  values (o.id, o.dept, o.site, o.date, o.data, why, auth.uid(), nm);
  perform set_config('hiba.cancel', o.id::text, true);
  update public.audits x set data = x.data - cells - 'fin'::text, rev = x.rev + 1, updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  perform set_config('hiba.cancel', '', true);
  return o;
end $$;

revoke all on function private.stamp_cells(text), private.lock_audit(), private.audit_can(text, integer) from public, anon;
revoke all on function public.use_stamp(text, text, text), public.get_stamp(uuid), public.cancel_audit(uuid, integer, text) from public, anon;
grant execute on function private.audit_can(text, integer) to authenticated, service_role;
grant execute on function public.use_stamp(text, text, text), public.get_stamp(uuid), public.cancel_audit(uuid, integer, text) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '결재 잠금 준비 완료' as "결과";

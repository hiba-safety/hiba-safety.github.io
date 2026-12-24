-- 하이바 서버 준비 12: 결재용 도장
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

-- 사람마다 지금 쓰는 도장 하나. 바꾸면 id도 새로 생긴다
create table if not exists public.stamps (
  id uuid primary key default gen_random_uuid(),
  uid uuid not null unique references auth.users(id) on delete cascade,
  img text not null check (length(img) <= 80000 and img ~ '^data:image/png;base64,[A-Za-z0-9+/]+=*$'),
  created_at timestamptz not null default now()
);

-- 도장을 찍은 기록. 서류에는 's:' 뒤에 이 id만 적는다. 이름과 시각은 서버가 정하고 뒤에 바뀌지 않는다
create table if not exists public.stamp_uses (
  id uuid primary key default gen_random_uuid(),
  stamp uuid not null,
  uid uuid not null,
  name text not null,
  doc text not null check (doc in ('appr', 'audit')),
  ref text not null,
  cell text not null,
  at bigint not null default floor(extract(epoch from clock_timestamp()) * 1000)
);
-- 한 번이라도 찍은 도장 그림. 도장을 바꾸거나 지우거나 계정을 지워도 이미 결재한 서류에는 그대로 남는다
create table if not exists public.stamp_imgs (id uuid primary key, img text not null);

alter table public.stamps enable row level security;
alter table public.stamp_uses enable row level security;
alter table public.stamp_imgs enable row level security;
revoke all on public.stamps, public.stamp_uses, public.stamp_imgs from public, anon, authenticated;
grant select on public.stamps to authenticated;
grant all on public.stamps, public.stamp_uses, public.stamp_imgs to service_role;

-- 내 도장만 보인다. 본사 안전팀도 다른 사람의 도장은 꺼낼 수 없다
drop policy if exists stamps_read on public.stamps;
create policy stamps_read on public.stamps for select to authenticated
  using (uid = (select auth.uid()) and (select private.my_role()) is not null);

-- 내 도장 등록과 바꾸기. 비우면 지운다. 다른 사람 것을 대신 등록하는 길은 없다
create or replace function public.set_stamp(p_img text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null or private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('stamp', 0));
  if coalesce(p_img, '') <> '' and (exists (select 1 from public.stamps s where s.uid <> me and s.img = p_img)
     or exists (select 1 from public.stamp_imgs i join public.stamp_uses u on u.stamp = i.id where u.uid <> me and i.img = p_img)) then
    raise exception 'other stamp'; end if;
  delete from public.stamps s where s.uid = me;
  if coalesce(p_img, '') <> '' then insert into public.stamps (uid, img) values (me, p_img); end if;
end $$;

-- 삼성인정제 서류에서 결재 칸인 곳. 점검자, 합동 점검자, 회의 참석자 서명은 넣지 않는다
create or replace function private.stamp_cells(dept text) returns text[]
language sql immutable set search_path = '' as $$
  select case
    when dept in ('safety', 'exec') then array['sg_safe', 'sg_boss']
    when dept = 'ref' then array['sg_wr', 'sg_chief']
    when dept = 'minutes' then array['sg_cv2', 'sg_cv3', 'sg_cv4', 'sg_cv5', 'sg_cv6']
    else '{}'::text[] end
$$;

-- 도장 찍기. 로그인한 본인의 지금 도장만 찍히고, 누가 언제 어느 서류의 어느 칸에 찍었는지 남긴다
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
    if not private.can('sam', 2) or not coalesce(p_cell ~ '^sg_(safe|boss|wr|chief|cv[2-6])$', false) then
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

-- 찍힌 도장 그림. 찍은 본인과, 그 도장이 들어 있는 서류를 볼 수 있는 사람만 받는다
create or replace function public.get_stamp(p_id uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare u public.stamp_uses;
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into u from public.stamp_uses x where x.id = p_id;
  if found and (u.uid = auth.uid()
    or (u.doc = 'appr' and exists (select 1 from public.records r where r.kind = 'appr' and r.id = u.ref and not r.deleted
      and r.site = any(private.my_sites()) and r.data->u.cell->>'img' = 's:' || u.id))
    or (u.doc = 'audit' and private.can('sam', 1) and exists (select 1 from public.audits a where a.id::text = u.ref and not a.deleted
      and a.site = any(private.my_sites()) and a.data->u.cell->>'s' = 's:' || u.id))) then
    return (select i.img from public.stamp_imgs i where i.id = u.stamp); end if;
  raise exception 'not allowed' using errcode = '42501';
end $$;

-- 서류를 저장할 때: 새로 들어온 도장은 저장하는 본인이 바로 그 칸에 찍은 것이어야 한다.
-- 결재 칸이 아닌 곳(TBM, 보호구, 점검, 참석 서명 등)에 도장이 들어 있으면 저장하지 않는다
create or replace function private.check_stamps() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  d jsonb := new.data; o jsonb; cells text[] := '{}'; dc text; f text; nk text; c text; ok boolean;
  pat constant text := '"s:[0-9a-f-]{36}"';
begin
  if d::text !~ pat then return new; end if;
  if tg_table_name = 'records' then
    if new.kind = 'appr' then
      dc := 'appr'; cells := array['safe', 'chief']; f := 'img'; nk := 'name';
      select r.data into o from public.records r where r.kind = new.kind and r.id = new.id;
    end if;
  else
    dc := 'audit'; cells := private.stamp_cells(new.dept); f := 's'; nk := 'n';
    select a.data into o from public.audits a where a.id = new.id;
  end if;
  foreach c in array cells loop
    if d->c->>f ~ '^s:[0-9a-f-]{36}$' then
      if (o->c) is distinct from (d->c) then
        select exists (select 1 from public.stamp_uses u where 's:' || u.id = d->c->>f and u.doc = dc
          and u.ref = new.id::text and u.cell = c and u.name = d->c->>nk and u.at::text = d->c->>'at'
          and (u.uid = auth.uid() or (dc = 'appr' and private.my_role() = 0))) into ok;
        -- 본사 안전팀은 일일 서류를 결재할 수 없으므로 여기 오는 것은 백업을 되돌리는 경우뿐이다
        if not ok and dc = 'appr' and private.my_role() = 0 then
          new.data := jsonb_set(new.data, array[c, f], '""');
        elsif not ok then raise exception 'bad stamp:%', c; end if;
      end if;
      d := d - c;
    end if;
  end loop;
  if d::text ~ pat then raise exception 'bad stamp:'; end if;
  return new;
end $$;
drop trigger if exists hiba_stamps on public.records;
create trigger hiba_stamps before insert or update on public.records
  for each row execute function private.check_stamps();
drop trigger if exists hiba_stamps on public.audits;
create trigger hiba_stamps before insert or update on public.audits
  for each row execute function private.check_stamps();

revoke all on function private.stamp_cells(text), private.check_stamps() from public, anon;
revoke all on function public.set_stamp(text), public.use_stamp(text, text, text), public.get_stamp(uuid) from public, anon;
grant execute on function public.set_stamp(text), public.use_stamp(text, text, text), public.get_stamp(uuid) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '결재 도장 준비 완료' as "결과";

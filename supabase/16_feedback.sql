-- 하이바 서버 준비 16: 개선 의견
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 직원이 하이바를 쓰다가 보내는 의견이다. 현장 근로자의 안전 의견(records의 op)과는 따로 둔다
begin;

-- kind: 0 오류, 1 화면·문구, 2 기능 요청 / status: 0 접수, 1 검토 중, 2 승인 대기, 3 반영 완료, 4 보류
-- big: 관리자 승인이 있어야 고칠 수 있는 의견. ok_at: 승인한 때
create table if not exists public.feedback (
  id uuid primary key,
  at timestamptz not null default now(),
  uid uuid not null,
  by_name text not null default '',
  kind smallint not null check (kind between 0 and 2),
  view text not null default '' check (length(view) <= 40),
  screen text not null default '' check (length(screen) <= 200),
  env text not null default '' check (length(env) <= 200),
  body text not null check (length(body) between 1 and 2000),
  img boolean not null default false,
  status smallint not null default 0 check (status between 0 and 4),
  big boolean not null default false,
  ok_at timestamptz,
  note text not null default '' check (length(note) <= 1000),
  updated_at timestamptz not null default now()
);
create index if not exists feedback_at on public.feedback (at);
create index if not exists feedback_uid on public.feedback (uid, at);

-- 화면 그림은 파일 보관함이 아니라 여기에 둔다. 다른 사진을 볼 길을 열지 않고 의견의 그림만 꺼내기 위해서다
create table if not exists public.feedback_imgs (
  id uuid primary key references public.feedback(id) on delete cascade,
  img text not null check (length(img) <= 450000 and img ~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$')
);

-- Claude가 의견을 받아 갈 때 쓰는 열쇠. 열쇠 자체는 저장하지 않고 대조할 값만 둔다. 한 번에 하나만 쓴다
create table if not exists private.feedback_key (
  one boolean primary key default true check (one),
  hash text not null,
  made_at timestamptz not null default now(),
  used_at timestamptz
);

alter table public.feedback enable row level security;
alter table public.feedback_imgs enable row level security;
alter table private.feedback_key enable row level security;
revoke all on public.feedback, public.feedback_imgs from public, anon, authenticated;
revoke all on private.feedback_key from public, anon, authenticated;
grant select on public.feedback, public.feedback_imgs to authenticated;
grant all on public.feedback, public.feedback_imgs to service_role;

-- 보낸 사람은 자기 의견만, 본사 안전팀은 모두 본다
drop policy if exists feedback_read on public.feedback;
create policy feedback_read on public.feedback for select to authenticated
  using ((select private.my_role()) = 0 or (uid = (select auth.uid()) and (select private.my_role()) is not null));
drop policy if exists feedback_imgs_read on public.feedback_imgs;
create policy feedback_imgs_read on public.feedback_imgs for select to authenticated
  using (exists (select 1 from public.feedback f where f.id = feedback_imgs.id));

-- 승인과 보류, 열쇠 만들기는 admin 계정만 한다. 다른 본사 안전팀 계정은 보기만 한다
create or replace function private.is_owner() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles p
    where p.id = auth.uid() and p.active and p.role = 0 and p.login = 'admin')
$$;

-- 보내기. id는 기기가 정한 번호라 끊겨서 다시 보내도 한 번만 저장된다
create or replace function public.put_feedback(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); i uuid := (p->>'id')::uuid; g text := coalesce(p->>'img', ''); n text; keep boolean;
begin
  if me is null or private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('feedback', 0));
  if exists (select 1 from public.feedback f where f.id = i) then
    if exists (select 1 from public.feedback f where f.id = i and f.uid = me) then
      return jsonb_build_object('ok', true, 'img', (select f.img from public.feedback f where f.id = i)); end if;
    raise exception 'not allowed' using errcode = '42501'; end if;
  if (select count(*) from public.feedback f where f.uid = me and f.at > now() - interval '1 day') >= 30 then
    raise exception 'too many'; end if;
  -- 그림이 모두 합쳐 100MB를 넘으면 글만 받는다(무료 한도는 전체 500MB)
  keep := g <> '' and (select pg_catalog.pg_total_relation_size('public.feedback_imgs'::regclass)) < 104857600;
  select coalesce(nullif(x.name, ''), x.login) into n from public.profiles x where x.id = me;
  insert into public.feedback (id, uid, by_name, kind, view, screen, env, body, img)
  values (i, me, n, (p->>'kind')::smallint, coalesce(p->>'view', ''), coalesce(p->>'screen', ''),
    coalesce(p->>'env', ''), btrim(p->>'body'), keep);
  if keep then insert into public.feedback_imgs (id, img) values (i, g); end if;
  return jsonb_build_object('ok', true, 'img', keep);
end $$;

-- 관리자의 결정. act: ok 승인, hold 보류, done 반영 완료, open 다시 검토. m이 비어 있으면(null) 답변은 그대로 둔다
create or replace function public.set_feedback(i uuid, act text, m text default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner() then raise exception 'not allowed' using errcode = '42501'; end if;
  if act is null or act not in ('ok', 'hold', 'done', 'open') then raise exception 'bad request' using errcode = '22023'; end if;
  update public.feedback f set
    status = case act when 'ok' then 1 when 'hold' then 4 when 'done' then 3 else 0 end,
    big = case when act = 'ok' then true else f.big end,
    ok_at = case act when 'ok' then now() when 'done' then f.ok_at else null end,
    note = coalesce(btrim(m), f.note), updated_at = now()
  where f.id = i;
  if not found then raise exception 'not found'; end if;
end $$;

-- 지우기. 보낸 사람은 접수 상태일 때만, 관리자는 언제든. only_img면 그림만 지운다
create or replace function public.delete_feedback(i uuid, only_img boolean default false) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.feedback;
begin
  select * into o from public.feedback f where f.id = i for update;
  if not found then return; end if;
  if not (private.is_owner() or (o.uid = auth.uid() and o.status = 0 and private.my_role() is not null)) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if only_img then
    delete from public.feedback_imgs g where g.id = i;
    update public.feedback f set img = false where f.id = i;
  else delete from public.feedback f where f.id = i; end if;
end $$;

-- 열쇠 만들기(이전 열쇠는 바로 못 쓴다)와 끊기. 열쇠는 이때 한 번만 보여 준다
create or replace function public.feedback_key(act text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare k text; r private.feedback_key;
begin
  if not private.is_owner() then raise exception 'not allowed' using errcode = '42501'; end if;
  if act = 'new' then
    k := 'hbfb_' || replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into private.feedback_key as x (one, hash) values (true, encode(sha256(convert_to(k, 'UTF8')), 'hex'))
    on conflict (one) do update set hash = excluded.hash, made_at = now(), used_at = null;
  elsif act = 'off' then delete from private.feedback_key x where x.one;
  elsif act is distinct from 'see' then raise exception 'bad request' using errcode = '22023'; end if;
  select * into r from private.feedback_key x where x.one;
  return jsonb_build_object('on', r.hash is not null, 'made', r.made_at, 'used', r.used_at, 'key', k);
end $$;

-- ---------- Claude가 부르는 것 ---------- 로그인하지 않고 열쇠만으로 부른다. 의견 말고는 아무것도 볼 수 없다
-- 열쇠는 x-hiba-key 머리글로 받는다. 주소나 기록에 남지 않게 하려는 것이다
create or replace function private.feedback_door() returns void
language plpgsql security definer set search_path = '' as $$
declare k text := coalesce(nullif(current_setting('request.headers', true), '')::jsonb->>'x-hiba-key', '');
begin
  update private.feedback_key x set used_at = now() where x.one and x.hash = encode(sha256(convert_to(k, 'UTF8')), 'hex');
  if not found then raise exception 'not allowed' using errcode = '42501'; end if;
end $$;

-- 아직 끝나지 않은 의견. 보낸 사람 이름과 계정은 주지 않는다
create or replace function public.feedback_inbox() returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform private.feedback_door();
  return coalesce((select jsonb_agg(to_jsonb(t) order by t.at) from (
    select f.id, f.at, f.kind, f.view, f.screen, f.env, f.body, f.img, f.status, f.big, f.ok_at is not null as ok, f.note
    from public.feedback f where f.status < 3 order by f.at limit 100) t), '[]');
end $$;

create or replace function public.feedback_image(i uuid) returns text
language plpgsql security definer set search_path = '' as $$
begin
  perform private.feedback_door();
  return (select g.img from public.feedback_imgs g join public.feedback f on f.id = g.id where g.id = i and f.status < 3);
end $$;

-- 상태 적기: 1 검토 중, 2 승인 대기, 3 반영 완료. 승인 대기로 올린 의견은 관리자가 승인해야 반영 완료로 바꿀 수 있다.
-- 승인, 보류, 지우기는 이 길로는 할 수 없다
create or replace function public.feedback_mark(i uuid, s integer, m text) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.feedback;
begin
  perform private.feedback_door();
  select * into o from public.feedback f where f.id = i for update;
  if not found or o.status > 2 then raise exception 'closed'; end if;
  if s is null or s not between 1 and 3 then raise exception 'bad request' using errcode = '22023'; end if;
  if s <> 2 and o.big and o.ok_at is null then raise exception 'needs approval' using errcode = '42501'; end if;
  update public.feedback f set status = s, big = f.big or s = 2, ok_at = case when s = 2 then null else f.ok_at end,
    note = coalesce(btrim(m), f.note), updated_at = now() where f.id = i;
end $$;

revoke all on function private.is_owner(), private.feedback_door() from public, anon, authenticated;
revoke all on function public.put_feedback(jsonb), public.set_feedback(uuid, text, text), public.delete_feedback(uuid, boolean),
  public.feedback_key(text), public.feedback_inbox(), public.feedback_image(uuid), public.feedback_mark(uuid, integer, text)
  from public, anon, authenticated;
grant execute on function public.put_feedback(jsonb), public.set_feedback(uuid, text, text),
  public.delete_feedback(uuid, boolean), public.feedback_key(text) to authenticated;
grant execute on function public.feedback_inbox(), public.feedback_image(uuid), public.feedback_mark(uuid, integer, text) to anon;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '개선 의견 준비 완료' as "결과";

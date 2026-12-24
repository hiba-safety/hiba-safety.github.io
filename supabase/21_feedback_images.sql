-- 하이바 서버 준비 21: 개선 의견에 화면 여러 장
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 이미 받은 의견과 그림은 그대로 남습니다.
-- 16번을 먼저 실행해야 하고, 16번을 다시 실행하면 이 파일도 다시 실행합니다
begin;

-- 의견 하나에 다섯 장까지. n은 0부터 붙인 차례
alter table public.feedback add column if not exists imgs smallint not null default 0;
alter table public.feedback_imgs add column if not exists n smallint not null default 0;
alter table public.feedback_imgs drop constraint if exists feedback_imgs_pkey;
alter table public.feedback_imgs add constraint feedback_imgs_pkey primary key (id, n);
alter table public.feedback_imgs drop constraint if exists feedback_imgs_n;
alter table public.feedback_imgs add constraint feedback_imgs_n check (n between 0 and 4);
update public.feedback f set imgs = 1 where f.img and f.imgs = 0;

-- 보내기. 그림은 imgs(여러 장)로 받고, 예전 화면이 보내는 img(한 장)도 받는다
create or replace function public.put_feedback(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); i uuid := (p->>'id')::uuid; g jsonb := coalesce(p->'imgs', '[]'); c integer; n text; keep boolean;
begin
  if me is null or private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(g) <> 'array' then raise exception 'bad request' using errcode = '22023'; end if;
  if jsonb_array_length(g) = 0 and coalesce(p->>'img', '') <> '' then g := jsonb_build_array(p->>'img'); end if;
  c := jsonb_array_length(g);
  if c > 5 then raise exception 'bad request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('feedback', 0));
  if exists (select 1 from public.feedback f where f.id = i) then
    if exists (select 1 from public.feedback f where f.id = i and f.uid = me) then
      return jsonb_build_object('ok', true, 'img', (select f.img from public.feedback f where f.id = i)); end if;
    raise exception 'not allowed' using errcode = '42501'; end if;
  if (select count(*) from public.feedback f where f.uid = me and f.at > now() - interval '1 day') >= 30 then
    raise exception 'too many'; end if;
  -- 그림이 모두 합쳐 100MB를 넘으면 글만 받는다(무료 한도는 전체 500MB)
  keep := c > 0 and (select pg_catalog.pg_total_relation_size('public.feedback_imgs'::regclass)) < 104857600;
  select coalesce(nullif(x.name, ''), x.login) into n from public.profiles x where x.id = me;
  insert into public.feedback (id, uid, by_name, kind, view, screen, env, body, img, imgs)
  values (i, me, n, (p->>'kind')::smallint, coalesce(p->>'view', ''), coalesce(p->>'screen', ''),
    coalesce(p->>'env', ''), btrim(p->>'body'), keep, case when keep then c else 0 end);
  if keep then
    insert into public.feedback_imgs (id, n, img)
    select i, (t.o - 1)::smallint, t.v from jsonb_array_elements_text(g) with ordinality t(v, o);
  end if;
  return jsonb_build_object('ok', true, 'img', keep);
end $$;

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
    update public.feedback f set img = false, imgs = 0 where f.id = i;
  else delete from public.feedback f where f.id = i; end if;
end $$;

-- Claude가 부르는 것. 장수(imgs)를 함께 주고, 그림은 차례(k)를 정해 한 장씩 준다
create or replace function public.feedback_inbox() returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform private.feedback_door();
  return coalesce((select jsonb_agg(to_jsonb(t) order by t.at) from (
    select f.id, f.at, f.kind, f.view, f.screen, f.env, f.body, f.img, f.imgs, f.status, f.big, f.ok_at is not null as ok, f.note
    from public.feedback f where f.status < 3 order by f.at limit 100) t), '[]');
end $$;

drop function if exists public.feedback_image(uuid);
create or replace function public.feedback_image(i uuid, k integer default 0) returns text
language plpgsql security definer set search_path = '' as $$
begin
  perform private.feedback_door();
  return (select g.img from public.feedback_imgs g join public.feedback f on f.id = g.id
    where g.id = i and g.n = k and f.status < 3);
end $$;

revoke all on function public.put_feedback(jsonb), public.delete_feedback(uuid, boolean), public.feedback_inbox(),
  public.feedback_image(uuid, integer) from public, anon, authenticated;
grant execute on function public.put_feedback(jsonb), public.delete_feedback(uuid, boolean) to authenticated;
grant execute on function public.feedback_inbox(), public.feedback_image(uuid, integer) to anon;

commit;

-- 바뀐 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '의견 여러 장 준비 완료' as "결과";

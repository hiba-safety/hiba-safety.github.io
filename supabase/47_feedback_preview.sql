-- 하이바 서버 준비 47: 개선 의견을 고친 모습을 보고 허용하기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 의견은 바뀌지 않습니다.
-- 16번과 21번이 먼저입니다. 21번을 다시 실행하면 이 파일도 다시 실행합니다.
begin;

-- pv: 고친 모습이 올라와 허용을 기다린다 / redo: 반려 사유(그에 맞춰 다시 고친다) / act_by, act_at: 마지막으로 누른 사람과 때
alter table public.feedback add column if not exists pv boolean not null default false;
alter table public.feedback add column if not exists redo text not null default '' check (length(redo) <= 1000);
alter table public.feedback add column if not exists act_by text not null default '';
alter table public.feedback add column if not exists act_at timestamptz;

-- 고친 모습의 그림. 의견마다 한 장이고 본사 안전보건팀만 본다
create table if not exists public.feedback_pvs (
  id uuid primary key references public.feedback(id) on delete cascade,
  img text not null check (length(img) <= 450000 and img ~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$')
);
alter table public.feedback_pvs enable row level security;
revoke all on public.feedback_pvs from public, anon, authenticated;
grant select on public.feedback_pvs to authenticated;
grant all on public.feedback_pvs to service_role;
drop policy if exists feedback_pvs_read on public.feedback_pvs;
create policy feedback_pvs_read on public.feedback_pvs for select to authenticated using ((select private.my_role()) = 0);

-- 허용(ok)과 반려(no). 반려 사유가 있으면 접수로 돌아가 다시 고치고, 없으면 적용하지 않고 끝낸다(보류). 본사 안전보건팀만 하고, 고친 모습이 올라온 의견에만 된다. 누른 기록은 logs에도 남는다
create or replace function public.judge_feedback(i uuid, act text, m text default '') returns void
language plpgsql security definer set search_path = '' as $$
declare o public.feedback; nm text; t text := btrim(coalesce(m, ''));
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  if act is null or act not in ('ok', 'no') or length(t) > 1000 then
    raise exception 'bad request' using errcode = '22023'; end if;
  select * into o from public.feedback f where f.id = i for update;
  if not found or not o.pv or o.status <> 2 then raise exception 'conflict'; end if;
  select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
  update public.feedback f set status = case when act = 'ok' then 1 when t <> '' then 0 else 4 end, ok_at = case act when 'ok' then now() end,
    pv = false, redo = case act when 'ok' then '' else t end, act_by = nm, act_at = now(), updated_at = now() where f.id = i;
  insert into public.logs (uid, by_name, text) values (auth.uid(), nm,
    '개선 의견 ' || case act when 'ok' then '허용' else '반려' end || ' (' || left(i::text, 8) || ')');
end $$;

-- Claude가 부르는 것. 고친 모습과 설명을 올리면 승인 대기가 된다
create or replace function public.feedback_preview(i uuid, t text, g text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform private.feedback_door();
  if (select pg_catalog.pg_total_relation_size('public.feedback_pvs'::regclass)) > 52428800 then raise exception 'full'; end if;
  update public.feedback f set status = 2, big = true, ok_at = null, pv = true, note = btrim(t), updated_at = now()
  where f.id = i and f.status < 3;
  if not found then raise exception 'closed'; end if;
  insert into public.feedback_pvs as x (id, img) values (i, g) on conflict (id) do update set img = excluded.img;
end $$;

create or replace function public.feedback_inbox() returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform private.feedback_door();
  return coalesce((select jsonb_agg(to_jsonb(t) order by t.at) from (
    select f.id, f.at, f.kind, f.view, f.screen, f.env, f.body, f.img, f.imgs, f.status, f.big, f.ok_at is not null as ok, f.note, f.pv, f.redo
    from public.feedback f where f.status < 3 order by f.at limit 100) t), '[]');
end $$;

revoke all on function public.judge_feedback(uuid, text, text), public.feedback_preview(uuid, text, text), public.feedback_inbox()
  from public, anon, authenticated;
grant execute on function public.judge_feedback(uuid, text, text) to authenticated;
grant execute on function public.feedback_preview(uuid, text, text), public.feedback_inbox() to anon;

commit;

notify pgrst, 'reload schema';
select '고친 모습 보고 허용하기 준비 완료' as "결과";

-- 하이바 서버 준비 43: 관리감독자 보완교육 자료 (본사 안전팀만)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표와 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
-- 교육 내용은 공개된 저장소에 두지 않는다. 이 파일에는 표만 있고 내용은 따로 넣는다.
begin;

-- 화면이 이 기능이 켜진 것을 알아보는 표시. 실제 권한은 아래에서 본사 안전팀(role 0)으로 고정한다
insert into public.perms (role, view, level) values (1, 'sedu', 0), (2, 'sedu', 0), (3, 'sedu', 0) on conflict do nothing;

-- 자료 하나가 한 줄. data: {v, at 내용을 확인한 날, chapters 처음 내용, g 본사가 화면에서 고친 장}
create table if not exists public.edu_decks (
  id text primary key check (id ~ '^[a-z]{2,20}$'),
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) <= 524288),
  rev integer not null default 1,
  updated_by uuid,
  updated_at timestamptz not null default now()
);
alter table public.edu_decks enable row level security;
revoke all on public.edu_decks from public, anon, authenticated;
grant select on public.edu_decks to authenticated;
grant all on public.edu_decks to service_role;
drop policy if exists edu_decks_read on public.edu_decks;
create policy edu_decks_read on public.edu_decks for select to authenticated using ((select private.my_role()) = 0);

-- 저장. r은 마지막으로 본 번호(처음은 0). 그사이 다른 사람이 고쳤으면 막고, 화면이 새로 받아 다시 고친다
create or replace function public.put_edu(k text, d jsonb, r integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if private.my_role() is distinct from 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4043);
  if coalesce((select x.rev from public.edu_decks x where x.id = k), 0) is distinct from r then raise exception 'conflict'; end if;
  insert into public.edu_decks as x (id, data, updated_by) values (k, d, auth.uid())
  on conflict (id) do update set data = excluded.data, rev = x.rev + 1, updated_by = excluded.updated_by, updated_at = now()
  returning x.rev into n;
  return n;
end $$;
revoke all on function public.put_edu(text, jsonb, integer) from public, anon;
grant execute on function public.put_edu(text, jsonb, integer) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '관리감독자 보완교육 준비 완료' as "결과";

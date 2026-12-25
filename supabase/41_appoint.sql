-- 하이바 서버 준비 41: 안전 선임 (안전관리자, 보건관리자, 책임자의 선임과 해임, 증빙 서류)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표와 새 보관함만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- 이름, 생년월일, 자격증이 있어 본사 안전팀만 보고 쓴다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level) values (1, 'hl', 0), (2, 'hl', 0), (3, 'hl', 0) on conflict do nothing;

-- kind p: 선임된 사람 한 명(선임 내역, 자격증, 교육, 파일 목록), s: 현장의 선임 기준(공사금액 등, id는 현장 번호)
-- 칸의 모양은 화면(hlwash)이 고르고, 서버는 크기와 주민등록번호를 막는다
create table if not exists public.appoints (
  kind text not null check (kind in ('p', 's')),
  id text not null check (id ~ '^[A-Za-z0-9_-]{1,40}$'),
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) <= 65536
    and data::text !~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)'
    and (kind <> 'p' or btrim(coalesce(data->>'n', '')) <> '')),
  rev integer not null default 1,
  updated_by uuid,
  updated_at timestamptz not null default now(),
  primary key (kind, id)
);
alter table public.appoints enable row level security;
revoke all on public.appoints from public, anon, authenticated;
grant select on public.appoints to authenticated;
grant all on public.appoints to service_role;
drop policy if exists appoints_read on public.appoints;
create policy appoints_read on public.appoints for select to authenticated using ((select private.can('hl', 1)));

-- 저장. r은 마지막으로 본 번호(새 것은 0). 그사이 다른 사람이 고쳤거나 지웠으면 막는다
create or replace function public.put_appoint(k text, i text, d jsonb, r integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if not private.can('hl', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('appoint/' || k || '/' || i, 0));
  if coalesce((select x.rev from public.appoints x where x.kind = k and x.id = i), 0) is distinct from r then raise exception 'conflict'; end if;
  insert into public.appoints as x (kind, id, data, updated_by) values (k, i, d, auth.uid())
  on conflict (kind, id) do update set data = excluded.data, rev = x.rev + 1, updated_by = excluded.updated_by, updated_at = now()
  returning x.rev into n;
  return n;
end $$;

-- 사람을 통째로 지우는 것은 본사 안전팀만. 지운 일은 이름 없이 변경 기록에 남는다
create or replace function public.delete_appoint(i text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare t text;
begin
  if private.my_role() is distinct from 0::smallint or not private.can('hl', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  delete from public.appoints x where x.kind = 'p' and x.id = i returning x.id into t;
  if t is null then return false; end if;
  insert into public.logs (uid, by_name, text)
  select p.id, coalesce(nullif(p.name, ''), p.login), '안전 선임 기록에서 1명 완전 삭제' from public.profiles p where p.id = auth.uid();
  return true;
end $$;
revoke all on function public.put_appoint(text, text, jsonb, integer), public.delete_appoint(text) from public, anon;
grant execute on function public.put_appoint(text, text, jsonb, integer), public.delete_appoint(text) to authenticated;

-- 자격증, 재직증명서, 교육이수증. PDF만 받는 잠긴 보관함, 파일 하나에 10MB까지. 경로: 사람 id/파일 id.pdf
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('appoints', 'appoints', false, 10485760, array['application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists hiba_appoints_read on storage.objects;
create policy hiba_appoints_read on storage.objects for select to authenticated
  using (bucket_id = 'appoints' and (select private.can('hl', 1)));
drop policy if exists hiba_appoints_add on storage.objects;
create policy hiba_appoints_add on storage.objects for insert to authenticated
  with check (bucket_id = 'appoints' and (select private.can('hl', 2))
    and name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.pdf$');
drop policy if exists hiba_appoints_del on storage.objects;
create policy hiba_appoints_del on storage.objects for delete to authenticated
  using (bucket_id = 'appoints' and (select private.can('hl', 2)));

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '안전 선임 준비 완료' as "결과";

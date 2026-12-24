-- 하이바 서버 준비 15: 법인카드 사용내역, 법인차 운행기록부와 주유량 관리대장
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

-- 처음에는 본사 안전팀만 보고 쓴다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level)
values (1, 'card', 0), (2, 'card', 0), (3, 'card', 0), (1, 'car', 0), (2, 'car', 0), (3, 'car', 0)
on conflict do nothing;

-- 한 줄이 서류 한 장이다. card는 카드와 달마다, car는 차량과 달마다, fuel은 해마다 한 장.
-- key는 card면 카드번호 끝 4자리, car면 차량등록번호, fuel이면 비워 둔다
create table if not exists public.ledgers (
  id uuid primary key,
  kind text not null check (kind in ('card', 'car', 'fuel')),
  ym text not null,
  key text not null,
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) <= 131072),
  rev integer not null default 1,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now(),
  unique (kind, ym, key),
  check (case kind when 'fuel' then ym ~ '^20\d\d$' and key = ''
    when 'card' then ym ~ '^20\d\d-(0[1-9]|1[0-2])$' and key ~ '^\d{4}$'
    else ym ~ '^20\d\d-(0[1-9]|1[0-2])$' and length(key) between 1 and 20 end),
  -- 카드번호 전체는 어느 칸에도 저장하지 않는다
  constraint ledgers_no_card check ((data - 'pdf')::text !~ '(^|\D)\d{4}[- ]?\d{4}[- ]?\d{4}[- ]?\d{4}(\D|$)')
);

create or replace function private.ledger_view(k text) returns text
language sql immutable set search_path = '' as $$ select case k when 'card' then 'card' else 'car' end $$;
revoke all on function private.ledger_view(text) from public, anon;
grant execute on function private.ledger_view(text) to authenticated;

alter table public.ledgers enable row level security;
revoke all on public.ledgers from public, anon, authenticated;
grant select on public.ledgers to authenticated;
grant all on public.ledgers to service_role;
drop policy if exists ledgers_read on public.ledgers;
create policy ledgers_read on public.ledgers for select to authenticated
  using ((kind = 'card' and (select private.can('card', 1))) or (kind <> 'card' and (select private.can('car', 1))));

-- 저장. rev는 마지막으로 본 번호(새 서류는 0)
create or replace function public.put_ledger(p jsonb) returns public.ledgers
language plpgsql security definer set search_path = '' as $$
declare o public.ledgers; r integer := coalesce((p->>'rev')::integer, 0); k text := p->>'kind';
begin
  if k is null or not private.can(private.ledger_view(k), 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4023);
  select * into o from public.ledgers x where x.id = (p->>'id')::uuid;
  if exists (select 1 from public.ledgers x where x.kind = k and x.ym = p->>'ym' and x.key = p->>'key'
    and x.id <> (p->>'id')::uuid) then raise exception 'conflict'; end if;
  if o.id is null then
    if r <> 0 then raise exception 'conflict'; end if;
    insert into public.ledgers (id, kind, ym, key, data, created_by, updated_by)
    values ((p->>'id')::uuid, k, p->>'ym', p->>'key', p->'data', auth.uid(), auth.uid())
    returning * into o;
    return o;
  end if;
  if o.kind <> k then raise exception 'not allowed' using errcode = '42501'; end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if o.rev <> r and not (r = 0 and o.rev = 1 and o.created_by = auth.uid()) then
    raise exception 'conflict'; end if;
  update public.ledgers x set ym = p->>'ym', key = p->>'key', data = p->'data',
    rev = x.rev + (case when r = 0 then 0 else 1 end), updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  return o;
end $$;

create or replace function public.delete_ledger(i uuid, r integer) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.ledgers;
begin
  select * into o from public.ledgers x where x.id = i for update;
  if not found then
    if not (private.can('card', 2) or private.can('car', 2)) then raise exception 'not allowed' using errcode = '42501'; end if;
    return; end if;
  if not private.can(private.ledger_view(o.kind), 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  if o.rev <> r then raise exception 'conflict'; end if;
  delete from public.ledgers x where x.id = i;
end $$;

revoke all on function public.put_ledger(jsonb), public.delete_ledger(uuid, integer) from public, anon;
grant execute on function public.put_ledger(jsonb), public.delete_ledger(uuid, integer) to authenticated;

-- PDF만 받는 잠긴 보관함. 파일 하나에 10MB까지. 경로: card 또는 car/서류 id/파일 id.pdf
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('ledgers', 'ledgers', false, 10485760, array['application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists hiba_ledgers_read on storage.objects;
create policy hiba_ledgers_read on storage.objects for select to authenticated
  using (bucket_id = 'ledgers' and ((name like 'card/%' and (select private.can('card', 1)))
    or (name like 'car/%' and (select private.can('car', 1)))));
drop policy if exists hiba_ledgers_add on storage.objects;
create policy hiba_ledgers_add on storage.objects for insert to authenticated
  with check (bucket_id = 'ledgers' and name ~ '^(card|car)/[0-9a-f-]{36}/[0-9a-f-]{36}\.pdf$'
    and ((name like 'card/%' and (select private.can('card', 2)))
      or (name like 'car/%' and (select private.can('car', 2)))));
drop policy if exists hiba_ledgers_del on storage.objects;
create policy hiba_ledgers_del on storage.objects for delete to authenticated
  using (bucket_id = 'ledgers' and ((name like 'card/%' and (select private.can('card', 2)))
    or (name like 'car/%' and (select private.can('car', 2)))));

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '법인카드·법인차 준비 완료' as "결과";

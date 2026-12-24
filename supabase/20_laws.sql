-- 하이바 서버 준비 20: 법규등록부 (등록부 항목 수정, 개정 확인 기록, 첨부 PDF)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

-- 처음에는 본사 안전팀만 보고 쓴다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level)
values (1, 'reg', 0), (2, 'reg', 0), (3, 'reg', 0)
on conflict do nothing;

-- 법령 원문과 처음 항목은 공개된 laws/*.json에 있고, 여기에는 사람이 정한 것만 둔다.
-- item: 등록부 항목을 고친 것(id는 b1 같은 처음 항목 번호)이나 새로 넣은 것(id는 uuid)
-- rev: 개정 한 건을 확인한 기록(id는 산안법-22122처럼 법령과 공포번호)
-- pdf: 첨부한 파일 하나(id는 파일의 uuid, data에 연도, 이름, 크기)
create table if not exists public.laws (
  id text not null,
  kind text not null check (kind in ('item', 'rev', 'pdf')),
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) <= 32768),
  rev integer not null default 1,
  by_name text not null default '',
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now(),
  primary key (kind, id),
  check (case kind when 'item' then id ~ '^(b\d{1,4}|[0-9a-f-]{36})$'
    when 'rev' then id ~ '^[가-힣]{2,10}-\d{1,8}$' and data->>'r' is not null and data->>'r' in ('ok', 'na')
    else id ~ '^[0-9a-f-]{36}$' end)
);

alter table public.laws enable row level security;
revoke all on public.laws from public, anon, authenticated;
grant select on public.laws to authenticated;
grant all on public.laws to service_role;
drop policy if exists laws_read on public.laws;
create policy laws_read on public.laws for select to authenticated
  using ((select private.can('reg', 1)));

-- 저장. rev는 마지막으로 본 번호(새 기록은 0). 확인한 사람과 시각은 서버가 적는다
create or replace function public.put_law(p jsonb) returns public.laws
language plpgsql security definer set search_path = '' as $$
declare o public.laws; r integer := coalesce((p->>'rev')::integer, 0); n text;
begin
  if not private.can('reg', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4030);
  select x.name into n from public.profiles x where x.id = auth.uid();
  select * into o from public.laws x where x.kind = p->>'kind' and x.id = p->>'id';
  if o.id is null then
    if r <> 0 then raise exception 'conflict'; end if;
    insert into public.laws (id, kind, data, by_name, created_by, updated_by)
    values (p->>'id', p->>'kind', p->'data', coalesce(n, ''), auth.uid(), auth.uid())
    returning * into o;
    return o;
  end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 같은 내용을 다시 보낸 경우
  if r = 0 and o.rev = 1 and o.created_by = auth.uid() and o.data = p->'data' then return o; end if;
  if o.rev <> r then raise exception 'conflict'; end if;
  update public.laws x set data = p->'data', rev = x.rev + 1, by_name = coalesce(n, ''),
    updated_by = auth.uid(), updated_at = now()
  where x.kind = o.kind and x.id = o.id returning * into o;
  return o;
end $$;

create or replace function public.delete_law(k text, i text, r integer) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.laws;
begin
  if not private.can('reg', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into o from public.laws x where x.kind = k and x.id = i for update;
  if not found then return; end if;
  if o.rev <> r then raise exception 'conflict'; end if;
  delete from public.laws x where x.kind = k and x.id = i;
end $$;

revoke all on function public.put_law(jsonb), public.delete_law(text, text, integer) from public, anon;
grant execute on function public.put_law(jsonb), public.delete_law(text, text, integer) to authenticated;

-- PDF만 받는 잠긴 보관함. 파일 하나에 10MB까지. 경로: 파일 id.pdf
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('laws', 'laws', false, 10485760, array['application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists hiba_laws_read on storage.objects;
create policy hiba_laws_read on storage.objects for select to authenticated
  using (bucket_id = 'laws' and (select private.can('reg', 1)));
drop policy if exists hiba_laws_add on storage.objects;
create policy hiba_laws_add on storage.objects for insert to authenticated
  with check (bucket_id = 'laws' and name ~ '^[0-9a-f-]{36}\.pdf$' and (select private.can('reg', 2)));
drop policy if exists hiba_laws_del on storage.objects;
create policy hiba_laws_del on storage.objects for delete to authenticated
  using (bucket_id = 'laws' and (select private.can('reg', 2)));

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '법규등록부 준비 완료' as "결과";

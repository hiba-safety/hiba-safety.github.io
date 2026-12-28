-- 하이바 서버 준비 52: 재해자별 산재 서류 (조사표, 접수증, 근로계약서, 노임명세서와 추가 서류)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 03번과 48번을 먼저 실행해야 합니다. 새 표와 새 보관함만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
begin;

-- 파일 한 개 또는 하이바에서 작성한 서류 한 장이 한 줄. k는 재해자 폴더: 재해 기록의 번호이고,
-- 기록이 다른 번호로 옮겨 가면(현장을 바꾸거나 공상으로 바꿀 때) 새 기록의 fk가 처음 번호를 가리킨다
create table if not exists public.acc_files (
  id uuid primary key,
  k text not null check (k ~ '^[A-Za-z0-9_-]{1,40}$'),
  kind text not null check (kind in ('rp', 'rc', 'ct', 'wg', 'fc', 'ap', 'op', 'dx', 'et')),
  n text not null check (length(n) between 1 and 120 and n !~ '\d{6}[- ]?[1-8]\d{6}'),
  ext text not null check (ext in ('', 'pdf', 'jpg', 'png', 'hwp', 'hwpx', 'xls', 'xlsx', 'doc', 'docx')),
  size bigint not null default 0 check (size between 0 and 20971520),
  -- 하이바에서 작성한 서류의 내용(ext가 빈 글자일 때만)
  data jsonb check (data is null or jsonb_typeof(data) = 'object' and length(data::text) <= 20000
    and data::text !~ '(^|\D)\d{6}[- ]?[1-8]\d{6}(\D|$)'),
  rev integer not null default 1,
  by_name text not null default '',
  at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((ext = '') = (data is not null))
);
create index if not exists acc_files_k on public.acc_files (k);
alter table public.acc_files enable row level security;
revoke all on public.acc_files from public, anon, authenticated;
grant select on public.acc_files to authenticated;
grant all on public.acc_files to service_role;

-- 이 폴더를 볼 수 있는지. 재해 기록을 볼 수 있는 사람만 본다. 본사 안전보건팀이 아니면 담당 현장의 기록이 있어야 하고,
-- 같은 폴더를 쓰는 기록 가운데 공상이나 다른 현장 것이 하나라도 있으면 보이지 않는다
create or replace function private.acc_open(key text, l integer) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.can('acc', l) and (private.my_role() = 0 or coalesce((
    select bool_and(r.data->>'type' is distinct from '공상' and coalesce(r.site = any(private.my_sites()), false))
    from public.records r where r.kind = 'acc' and not r.deleted and not r.data ? 'del'
      and coalesce(r.data->>'fk', r.id) = key), false))
$$;
revoke all on function private.acc_open(text, integer) from public, anon;
grant execute on function private.acc_open(text, integer) to authenticated, service_role;

drop policy if exists acc_files_read on public.acc_files;
create policy acc_files_read on public.acc_files for select to authenticated using (private.acc_open(k, 1));

-- 저장. r은 마지막으로 본 번호(새 것은 0). 그사이 다른 사람이 고쳤으면 막는다. 이미 있는 줄은 폴더와 파일 종류를 바꿀 수 없다
create or replace function public.put_acc_file(p jsonb, r integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare o public.acc_files; i uuid := (p->>'id')::uuid; n integer; nm text; t timestamptz;
begin
  if not coalesce(private.acc_open(p->>'k', 2), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('accfile/' || i, 0));
  select * into o from public.acc_files x where x.id = i;
  if coalesce(o.rev, 0) is distinct from r then raise exception 'conflict'; end if;
  select left(coalesce(nullif(u.name, ''), u.login), 80) into nm from public.profiles u where u.id = auth.uid();
  if o.id is null then
    -- 처음 넣은 때와 사람은 서버가 적는다. 백업에서 되살릴 때(본사)만 백업의 것을 쓴다
    if private.my_role() = 0 and p ? 'at' then t := (p->>'at')::timestamptz; nm := left(coalesce(p->>'by_name', nm), 80); end if;
    insert into public.acc_files (id, k, kind, n, ext, size, data, by_name, at)
    values (i, p->>'k', p->>'kind', btrim(p->>'n'), coalesce(p->>'ext', ''), coalesce((p->>'size')::bigint, 0),
      case when jsonb_typeof(p->'data') = 'object' then p->'data' end, nm, coalesce(t, now()));
    return 1;
  end if;
  if o.k <> p->>'k' or o.ext <> coalesce(p->>'ext', '') then raise exception 'bad request' using errcode = '22023'; end if;
  update public.acc_files x set kind = p->>'kind', n = btrim(p->>'n'), rev = x.rev + 1, updated_at = now(),
    data = case when o.ext = '' then p->'data' end where x.id = i returning x.rev into n;
  return n;
end $$;

-- 목록에서 지운다. 파일은 화면이 먼저 지운다. 지운 일은 이름 없이 변경 기록에 남는다
create or replace function public.del_acc_file(i uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare o public.acc_files;
begin
  select * into o from public.acc_files x where x.id = i;
  if o.id is null then return false; end if;
  if not private.acc_open(o.k, 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  delete from public.acc_files x where x.id = i;
  insert into public.logs (uid, by_name, text)
  select u.id, coalesce(nullif(u.name, ''), u.login), '재해자 서류 1개 삭제' from public.profiles u where u.id = auth.uid();
  return true;
end $$;
revoke all on function public.put_acc_file(jsonb, integer), public.del_acc_file(uuid) from public, anon;
grant execute on function public.put_acc_file(jsonb, integer), public.del_acc_file(uuid) to authenticated;

-- 예전 화면이 열린 기기가 재해 기록을 고치면 fk를 모르고 빼고 보낸다. 서버가 도로 넣는다
create or replace function private.acc_key() returns trigger
language plpgsql set search_path = '' as $$
begin
  if old.data ? 'fk' and not new.data ? 'fk' and not new.data ? 'del' then
    new.data := new.data || jsonb_build_object('fk', old.data->'fk'); end if;
  return new;
end $$;
revoke all on function private.acc_key() from public, anon;
drop trigger if exists hiba_acc_key on public.records;
create trigger hiba_acc_key before update on public.records
  for each row when (new.kind = 'acc') execute function private.acc_key();

-- 잠긴 보관함. 올린 그대로 보관하고, 파일 하나에 20MB까지. 경로: 폴더/파일 번호.확장자
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('accdocs', 'accdocs', false, 20971520, array['application/pdf', 'image/jpeg', 'image/png', 'application/octet-stream'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists hiba_accdocs_read on storage.objects;
create policy hiba_accdocs_read on storage.objects for select to authenticated
  using (bucket_id = 'accdocs' and private.acc_open(split_part(name, '/', 1), 1));
drop policy if exists hiba_accdocs_add on storage.objects;
create policy hiba_accdocs_add on storage.objects for insert to authenticated
  with check (bucket_id = 'accdocs' and private.acc_open(split_part(name, '/', 1), 2)
    and name ~ '^[A-Za-z0-9_-]{1,40}/[0-9a-f-]{36}\.(pdf|jpg|png|hwp|hwpx|xls|xlsx|doc|docx)$');
drop policy if exists hiba_accdocs_del on storage.objects;
create policy hiba_accdocs_del on storage.objects for delete to authenticated
  using (bucket_id = 'accdocs' and private.acc_open(split_part(name, '/', 1), 2));

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '재해자별 산재 서류 준비 완료' as "결과";

-- 하이바 서버 준비 5: 공문·기안과 관리대장
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
begin;

-- 처음에는 본사 안전팀만 쓰고 본다. 다른 역할은 하이바 설정의 '역할별 권한'에서 연다
insert into public.perms (role, view, level)
values (1, 'ltr', 0), (2, 'ltr', 0), (3, 'ltr', 0)
on conflict do nothing;

-- 번호는 YYMM-순번. 같은 번호는 두 번 들어갈 수 없다
create table if not exists public.letters (
  id uuid primary key,
  no text not null unique check (no ~ '^\d{2}(0[1-9]|1[0-2])-\d{2,5}$'),
  kind text not null default '' check (kind in ('', '공문', '기안')),
  date date,
  title text not null check (length(title) between 1 and 200),
  data jsonb not null default '{}' check (jsonb_typeof(data) = 'object' and length(data::text) <= 65536),
  void boolean not null default false,
  rev integer not null default 1,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_by uuid,
  updated_at timestamptz not null default now()
);

alter table public.letters enable row level security;
revoke all on public.letters from public, anon, authenticated;
grant select on public.letters to authenticated;
grant all on public.letters to service_role;
drop policy if exists letters_read on public.letters;
create policy letters_read on public.letters for select to authenticated
  using ((select private.can('ltr', 1)));

-- 새 글이면 그 달의 다음 번호를 붙이고, 있던 글이면 내용만 고친다(번호는 바뀌지 않는다).
-- 번호를 매기는 동안은 한 사람씩 차례로 처리한다
create or replace function public.put_letter(p jsonb) returns public.letters
language plpgsql security definer set search_path = '' as $$
declare o public.letters; m text; n integer; d date := nullif(p->>'date', '')::date;
begin
  if not private.can('ltr', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4022);
  select * into o from public.letters x where x.id = (p->>'id')::uuid;
  if found then
    -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
    if o.rev <> coalesce((p->>'rev')::integer, 0)
       and not (coalesce((p->>'rev')::integer, 0) = 0 and o.rev = 1 and o.created_by = auth.uid()) then
      raise exception 'conflict'; end if;
    update public.letters x set kind = coalesce(p->>'kind', ''), date = d, title = btrim(p->>'title'),
      data = coalesce(p->'data', '{}'), void = coalesce((p->>'void')::boolean, false),
      rev = x.rev + (case when coalesce((p->>'rev')::integer, 0) = 0 then 0 else 1 end),
      updated_by = auth.uid(), updated_at = now()
    where x.id = o.id returning * into o;
    return o;
  end if;
  if coalesce((p->>'rev')::integer, 0) <> 0 then raise exception 'conflict'; end if;
  if d is null then raise exception 'date needed' using errcode = '22023'; end if;
  m := to_char(d, 'YYMM');
  select coalesce(max(split_part(x.no, '-', 2)::integer), 0) + 1 into n
  from public.letters x where left(x.no, 5) = m || '-';
  insert into public.letters (id, no, kind, date, title, data, created_by, updated_by)
  values ((p->>'id')::uuid, m || '-' || lpad(n::text, greatest(2, length(n::text)), '0'),
    coalesce(p->>'kind', ''), d, btrim(p->>'title'), coalesce(p->'data', '{}'), auth.uid(), auth.uid())
  returning * into o;
  return o;
end $$;

-- 그 달의 마지막 번호만 지울 수 있다. 중간 번호는 비지 않도록 '취소'로 남긴다
create or replace function public.delete_letter(i uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.letters;
begin
  if not private.can('ltr', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(4022);
  select * into o from public.letters x where x.id = i;
  if not found then return; end if;
  if exists (select 1 from public.letters x where left(x.no, 5) = left(o.no, 5)
    and split_part(x.no, '-', 2)::integer > split_part(o.no, '-', 2)::integer) then
    raise exception 'not last'; end if;
  delete from public.letters x where x.id = i;
end $$;

-- 엑셀 관리대장이나 백업에서 옮기기. 이미 있는 번호는 건드리지 않는다. 결과는 새로 넣은 건수
create or replace function public.import_letters(rows jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer;
begin
  if not private.can('ltr', 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 500 then
    raise exception 'bad request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(4022);
  insert into public.letters (id, no, kind, date, title, data, void, created_by, updated_by)
  select coalesce(nullif(x->>'id', '')::uuid, gen_random_uuid()), x->>'no', coalesce(x->>'kind', ''),
    nullif(x->>'date', '')::date, btrim(x->>'title'), coalesce(x->'data', '{}'),
    coalesce((x->>'void')::boolean, false), auth.uid(), auth.uid()
  from jsonb_array_elements(rows) x
  on conflict do nothing;
  get diagnostics c = row_count;
  return c;
end $$;

revoke all on function public.put_letter(jsonb), public.delete_letter(uuid), public.import_letters(jsonb) from public, anon;
grant execute on function public.put_letter(jsonb), public.delete_letter(uuid), public.import_letters(jsonb) to authenticated;

commit;

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '공문·기안 준비 완료' as "결과";

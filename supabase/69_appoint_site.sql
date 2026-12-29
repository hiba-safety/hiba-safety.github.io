-- 하이바 서버 준비 69: 안전 선임을 현장에서도 보고 서류를 올리기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 41번이 먼저 실행되어 있어야 합니다. 41번을 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
-- 안전관리자(1)와 현장소장(2)은 담당 현장에 지금 선임된 사람만 보고, 서류를 더할 수만 있다. 선임·해임과 수정, 삭제는 그대로 본사만 한다.
begin;

do $$ begin
  if to_regclass('public.appoints') is null then raise exception '41번(안전 선임)을 먼저 실행해 주세요'; end if;
end $$;

-- 이 사람의 선임 가운데 내가 담당하는 현장에서 지금 선임 중인 것의 번호. 볼 수 없으면 빈 배열
create or replace function private.appoint_mine(d jsonb) returns text[]
language sql stable security definer set search_path = '' as $$
  select case when private.my_role() in (1, 2) then coalesce((
    select array_agg(a->>'id') from jsonb_array_elements(case when jsonb_typeof(d->'ap') = 'array' then d->'ap' else '[]' end) a
    where a->>'s' = any (private.my_sites())
      and (coalesce(a->>'e', '') = '' or a->>'e' > to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD'))), '{}') else '{}' end
$$;

-- 현장에 보이는 파일: 그 사람의 자격증·재직증명서·교육이수증, 우리 현장 선임에 이어진 서류, 내가 올린 것
create or replace function private.appoint_files(d jsonb, m text[]) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg((f - 'u') || case when f->>'u' = auth.uid()::text then '{"me":1}'::jsonb else '{}'::jsonb end order by n), '[]')
  from jsonb_array_elements(case when jsonb_typeof(d->'fs') = 'array' then d->'fs' else '[]' end) with ordinality x(f, n)
  where cardinality(m) > 0 and (f->>'k' in ('li', 'em', 'ed') or f->>'a' = any (m) or f->>'u' = auth.uid()::text)
$$;

-- 현장으로 보내는 모양. 생년월일, 비고, 다른 현장의 선임은 빼고 보낸다
create or replace function private.appoint_out(d jsonb, m text[]) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object('n', d->'n', 'p', d->'p', 'r', d->'r', 'co', d->'co')) || jsonb_build_object(
    'li', coalesce(d->'li', '[]'), 'ed', coalesce(d->'ed', '[]'),
    'ap', (select coalesce(jsonb_agg(a - 'm'), '[]') from jsonb_array_elements(d->'ap') a where a->>'id' = any (m) and a->>'s' = any (private.my_sites())),
    'fs', private.appoint_files(d, m))
$$;

create or replace function public.appoint_site_view() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(private.my_role(), 9) not in (1, 2) then raise exception 'not allowed' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('kind', 'p', 'id', x.id, 'rev', 0, 'data', private.appoint_out(x.data, x.m)) order by x.id), '[]')
    from (select p.id, p.data, private.appoint_mine(p.data) m from public.appoints p where p.kind = 'p') x where cardinality(x.m) > 0);
end $$;

-- 서류 하나를 더한다. 본사가 보기 전까지 nw(확인 전)로 남는다. 있던 내용은 건드리지 않는다
create or replace function public.appoint_site_add(i text, p text, k text, n text, a text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare d jsonb; m text[]; z bigint; nm text;
begin
  perform pg_advisory_xact_lock(hashtextextended('appoint/p/' || i, 0));
  select x.data into d from public.appoints x where x.kind = 'p' and x.id = i for update;
  m := private.appoint_mine(d);
  if d is null or coalesce(cardinality(m), 0) = 0 then raise exception 'not allowed' using errcode = '42501'; end if;
  if k is null or k not in ('ap', 'li', 'em', 'ed', 'rp', 'xr', 'et') or p !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.pdf$' or split_part(p, '/', 1) <> i
    or btrim(coalesce(n, '')) = '' then raise exception 'bad' using errcode = '22023'; end if;
  select (o.metadata->>'size')::bigint into z from storage.objects o where o.bucket_id = 'appoints' and o.name = p and o.owner_id = auth.uid()::text;
  if not found then raise exception 'no file' using errcode = '22023'; end if;
  if d->'fs' @> jsonb_build_array(jsonb_build_object('p', p)) then raise exception 'conflict'; end if;
  if jsonb_array_length(coalesce(d->'fs', '[]')) >= 150 then raise exception 'too many'; end if;
  select coalesce(nullif(q.name, ''), q.login) into nm from public.profiles q where q.id = auth.uid();
  d := jsonb_set(d, '{fs}', coalesce(d->'fs', '[]') || jsonb_build_array(jsonb_build_object('p', p, 'k', k, 'n', left(btrim(n), 120), 's', coalesce(z, 0),
    'at', to_char(now() at time zone 'Asia/Seoul', 'YYYY-MM-DD'), 'nw', 1, 'by', left(nm, 40), 'u', auth.uid())
    || case when k in ('ap', 'rp', 'xr', 'et') then jsonb_build_object('a', case when a = any (m) then a else m[1] end) else '{}' end));
  update public.appoints x set data = d, rev = x.rev + 1, updated_by = auth.uid(), updated_at = now() where x.kind = 'p' and x.id = i;
  return private.appoint_out(d, m);
end $$;

-- 잘못 올린 것은 본사가 확인하기 전까지 올린 사람이 뺄 수 있다
create or replace function public.appoint_site_del(p text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare i text := split_part(p, '/', 1); d jsonb; m text[];
begin
  perform pg_advisory_xact_lock(hashtextextended('appoint/p/' || i, 0));
  select x.data into d from public.appoints x where x.kind = 'p' and x.id = i for update;
  m := private.appoint_mine(d);
  if d is null or coalesce(cardinality(m), 0) = 0
    or not d->'fs' @> jsonb_build_array(jsonb_build_object('p', p, 'nw', 1, 'u', auth.uid())) then raise exception 'not allowed' using errcode = '42501'; end if;
  d := jsonb_set(d, '{fs}', (select coalesce(jsonb_agg(f order by n), '[]') from jsonb_array_elements(d->'fs') with ordinality x(f, n) where f->>'p' <> p));
  update public.appoints x set data = d, rev = x.rev + 1, updated_by = auth.uid(), updated_at = now() where x.kind = 'p' and x.id = i;
  return private.appoint_out(d, m);
end $$;

-- 보관함: 보이는 파일만 받고, 보이는 사람에게만 올리고, 기록에 남지 않은 내 파일만 지운다
create or replace function private.appoint_can_read(f text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.appoints x where x.kind = 'p' and x.id = split_part(f, '/', 1)
    and private.appoint_files(x.data, private.appoint_mine(x.data)) @> jsonb_build_array(jsonb_build_object('p', f)))
$$;
create or replace function private.appoint_can_add(f text) returns boolean
language sql stable security definer set search_path = '' as $$
  select f ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.pdf$' and exists (select 1 from public.appoints x
    where x.kind = 'p' and x.id = split_part(f, '/', 1) and cardinality(private.appoint_mine(x.data)) > 0)
$$;
create or replace function private.appoint_can_drop(f text) returns boolean
language sql stable security definer set search_path = '' as $$
  select private.my_role() in (1, 2) and not exists (select 1 from public.appoints x
    where x.kind = 'p' and x.id = split_part(f, '/', 1) and x.data->'fs' @> jsonb_build_array(jsonb_build_object('p', f)))
$$;
drop policy if exists hiba_appoints_site_read on storage.objects;
create policy hiba_appoints_site_read on storage.objects for select to authenticated
  using (bucket_id = 'appoints' and (private.appoint_can_read(name) or owner_id = (select auth.uid())::text and private.appoint_can_drop(name)));
drop policy if exists hiba_appoints_site_add on storage.objects;
create policy hiba_appoints_site_add on storage.objects for insert to authenticated
  with check (bucket_id = 'appoints' and private.appoint_can_add(name));
drop policy if exists hiba_appoints_site_del on storage.objects;
create policy hiba_appoints_site_del on storage.objects for delete to authenticated
  using (bucket_id = 'appoints' and owner_id = (select auth.uid())::text and private.appoint_can_drop(name));

revoke all on function private.appoint_mine(jsonb), private.appoint_files(jsonb, text[]), private.appoint_out(jsonb, text[]),
  private.appoint_can_read(text), private.appoint_can_add(text), private.appoint_can_drop(text) from public, anon, authenticated;
grant execute on function private.appoint_can_read(text), private.appoint_can_add(text), private.appoint_can_drop(text) to authenticated;
revoke all on function public.appoint_site_view(), public.appoint_site_add(text, text, text, text, text), public.appoint_site_del(text) from public, anon;
grant execute on function public.appoint_site_view(), public.appoint_site_add(text, text, text, text, text), public.appoint_site_del(text) to authenticated;

commit;

notify pgrst, 'reload schema';

select '현장 안전 선임 보기 준비 완료' as "결과";

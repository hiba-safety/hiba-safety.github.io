-- 하이바 서버 준비 69: 삼성 안전인정제 서류의 한글 원본 보관함
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 08번을 먼저 실행해야 합니다. 여러 번 실행해도 되고, 이미 저장된 것은 바뀌지 않습니다.
-- 더하는 것: 한글 파일(hwp, hwpx)만 받는 잠긴 보관함 originals. 파일 하나에 20MB까지. 경로: 현장/파일 id.hwp
-- 볼 수 있는 사람과 올릴 수 있는 사람은 삼성인정제 서류의 사진(files 보관함의 현장/sam/)과 같다. 지우거나 바꾸는 권한은 아무에게도 주지 않는다.
begin;

do $$ begin
  if to_regprocedure('private.can(text,integer)') is null and to_regprocedure('private.can(text,smallint)') is null then
    raise exception '01번과 08번을 먼저 실행해 주세요'; end if;
end $$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('originals', 'originals', false, 20971520, array['application/x-hwp', 'application/hwp+zip'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists hiba_originals_read on storage.objects;
create policy hiba_originals_read on storage.objects for select to authenticated
  using (bucket_id = 'originals' and (select private.can('sam', 1))
    and split_part(name, '/', 1) = any((select private.my_sites())::text[]));

drop policy if exists hiba_originals_add on storage.objects;
create policy hiba_originals_add on storage.objects for insert to authenticated
  with check (bucket_id = 'originals' and name ~ '^[^/]+/[0-9a-f-]{36}\.hwpx?$' and (select private.can('sam', 2))
    and split_part(name, '/', 1) = any((select private.my_sites())::text[]));

commit;

select '한글 원본 보관함 준비 완료' as "결과";

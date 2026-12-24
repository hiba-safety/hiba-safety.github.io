-- 하이바 서버 준비 10: 공문·기안에 PDF 넣기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 05_letters.sql을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

-- PDF만 받는 잠긴 보관함. 파일 하나에 20MB까지. 경로: 문서 id/파일 id.pdf
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('letters', 'letters', false, 20971520, array['application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- 공문·기안을 볼 수 있는 사람만 열고, 쓸 수 있는 사람만 넣고 뺀다
drop policy if exists hiba_letters_read on storage.objects;
create policy hiba_letters_read on storage.objects for select to authenticated
  using (bucket_id = 'letters' and (select private.can('ltr', 1)));
drop policy if exists hiba_letters_add on storage.objects;
create policy hiba_letters_add on storage.objects for insert to authenticated
  with check (bucket_id = 'letters' and (select private.can('ltr', 2))
    and name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.pdf$');
drop policy if exists hiba_letters_del on storage.objects;
create policy hiba_letters_del on storage.objects for delete to authenticated
  using (bucket_id = 'letters' and (select private.can('ltr', 2)));

-- 예전 화면이 열린 기기에서 글을 고쳐도 붙여 둔 PDF 목록(data의 pdf)이 사라지지 않게 한다
create or replace function private.keep_letter_pdf() returns trigger
language plpgsql set search_path = '' as $$
begin
  if old.data ? 'pdf' and not new.data ? 'pdf' then
    new.data := new.data || jsonb_build_object('pdf', old.data->'pdf'); end if;
  return new;
end $$;
revoke all on function private.keep_letter_pdf() from public, anon;
drop trigger if exists hiba_keep_letter_pdf on public.letters;
create trigger hiba_keep_letter_pdf before update on public.letters
  for each row execute function private.keep_letter_pdf();

commit;

select '공문 PDF 준비 완료' as "결과";

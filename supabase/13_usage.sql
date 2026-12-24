-- 하이바 서버 준비 13: 남은 자리 보기와 오래된 사진 정리
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 이 파일을 실행하는 것만으로 지워지는 것은 없습니다.
-- 세 가지 모두 본사 안전팀만 쓸 수 있습니다.
begin;

-- 지금 얼마나 찼는지. mon은 올린 달과 종류마다의 크기(q는 QR로 들어와 기록 쪽에 있는 것)
create or replace function public.usage_info() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  return jsonb_build_object(
    'db', pg_catalog.pg_database_size(pg_catalog.current_database()),
    'files', (select coalesce(sum((o.metadata->>'size')::bigint), 0) from storage.objects o),
    'mon', coalesce((select jsonb_agg(to_jsonb(t)) from (
      select to_char(o.created_at at time zone 'Asia/Seoul', 'YYYY-MM') m, split_part(o.name, '/', 2) k, false q,
        count(*) n, coalesce(sum((o.metadata->>'size')::bigint), 0) b
      from storage.objects o where o.bucket_id = 'files' group by 1, 2
      union all
      select to_char(i.at at time zone 'Asia/Seoul', 'YYYY-MM'), i.kind, true, count(*), sum(pg_catalog.pg_column_size(i.img))
      from public.qr_images i group by 1, 2) t), '[]'));
end $$;

-- 준 이름 가운데 서버에 아직 있는 사진만 돌려준다
create or replace function public.photos_left(refs text[]) returns text[]
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if cardinality(refs) > 2000 then raise exception 'bad request' using errcode = '22023'; end if;
  return array(select r from unnest(refs) r where exists (select 1 from public.qr_images i where i.ref = r)
    or exists (select 1 from storage.objects o where o.bucket_id = 'files' and o.name = substr(r, 3)));
end $$;

-- QR로 들어온 그림 지우기. 이번 달과 지난달 것은 지우지 못한다. 서명과 의견 기록 자체는 그대로 남는다
create or replace function public.drop_qr_images(refs text[]) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if cardinality(refs) > 2000 then raise exception 'bad request' using errcode = '22023'; end if;
  delete from public.qr_images i where i.ref = any(refs)
    and to_char(i.at at time zone 'Asia/Seoul', 'YYYY-MM') < to_char((now() at time zone 'Asia/Seoul') - interval '1 month', 'YYYY-MM');
  get diagnostics c = row_count;
  return c;
end $$;

revoke all on function public.usage_info(), public.photos_left(text[]), public.drop_qr_images(text[]) from public, anon;
grant execute on function public.usage_info(), public.photos_left(text[]), public.drop_qr_images(text[]) to authenticated;

commit;

-- 새 기능을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '남은 자리 보기 준비 완료' as "결과";

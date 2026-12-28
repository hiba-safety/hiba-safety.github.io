-- 하이바 서버 준비 50: 엑셀 서류 결재와 잠금
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다.
-- 22, 23, 40번을 먼저 실행해야 합니다. 12, 22, 23번 가운데 하나를 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

-- 엑셀 서류(dept 'apxl')의 결재 칸: 작성, 검토, 승인. 다른 서류의 결재 칸은 지금 함수에 적힌 그대로 둔다.
-- 보고 쓰는 권한은 'ap'로 시작하는 서류라 40번의 apt 권한과 보관함 규칙을 그대로 쓴다
do $$
declare f text := pg_get_functiondef('private.stamp_cells(text)'::regprocedure);
begin
  if position('apxl' in f) = 0 then
    execute regexp_replace(f, '\mcase\M', 'case when dept = ''apxl'' then array[''sg_wr'', ''sg_safe'', ''sg_boss'']');
  end if;
end $$;

-- 도장: 지금 use_stamp는 삼성 안전인정제 권한이 있어야 찍힌다. 저장된 엑셀 서류는 apt 쓰기 권한과 담당 현장을 본다
do $do$
declare f text := pg_get_functiondef('public.use_stamp(text, text, text)'::regprocedure);
begin
  if position('apxl' in f) = 0 then
    f := replace(f, $q$if not (case when p_cell ~ $q$, $q$if not (case when exists (select 1 from public.audits a where a.id::text = p_ref and a.dept = 'apxl' and a.site = any(private.my_sites())) then private.can('apt', 2)
      when p_cell ~ $q$);
    if position('apxl' in f) = 0 then raise exception 'use_stamp를 고치지 못했습니다. 23번을 먼저 실행해 주세요'; end if;
    execute f;
  end if;
end $do$;

-- 하이바가 결재 단추를 내도 되는지 묻는다. 위의 두 가지가 다 되어 있을 때만 참이다
create or replace function public.xl_ready() returns boolean
language sql stable security definer set search_path = '' as $$
  select 'sg_wr' = any(private.stamp_cells('apxl'))
    and position('apxl' in pg_get_functiondef('public.use_stamp(text, text, text)'::regprocedure)) > 0
$$;
revoke all on function public.xl_ready() from public, anon;
grant execute on function public.xl_ready() to authenticated;

commit;

-- 바뀐 것을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '엑셀 서류 결재 준비 완료' as "결과";

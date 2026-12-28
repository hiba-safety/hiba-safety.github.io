-- 하이바 서버 준비 53: 재해자 주민등록번호를 생년월일 6자리만으로도 저장 (뒤 첫 숫자가 *로 가려진 조사표)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 03번을 먼저 실행해야 합니다. 03번(또는 01번 뒤 03번)을 다시 실행하면 이 파일도 다시 실행합니다.
begin;

-- 남기는 것은 앞 6자리, 있으면 뒤 첫 숫자까지다. 그보다 긴 번호는 예전처럼 잘린다
create or replace function private.acc_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.deleted then
    new.deleted := false;
    if tg_op = 'UPDATE' then new.data := old.data; end if;
  end if;
  if new.data ? 'rrn' then
    new.data := jsonb_set(new.data, '{rrn}',
      to_jsonb(coalesce(substring(new.data->>'rrn' from '^\d{6}(?:-\d)?'), '')));
  end if;
  return new;
end $$;
revoke all on function private.acc_guard() from public, anon;

-- 화면이 6자리 저장을 받아도 되는지 묻는다. 03번을 다시 실행해 규칙이 되돌아가면 false가 된다
create or replace function public.acc_rrn6() returns boolean
language sql stable security definer set search_path = '' as $$
  select position('(?:-\d)?' in pg_get_functiondef('private.acc_guard()'::regprocedure)) > 0
$$;
revoke all on function public.acc_rrn6() from public, anon;
grant execute on function public.acc_rrn6() to authenticated;

commit;

select '생년월일만 저장 준비 완료' as "결과";

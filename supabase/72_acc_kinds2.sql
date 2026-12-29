-- 하이바 서버 준비 72: 재해자별 산재 서류에 종류 세 가지 더하기 (보험급여 대체지급 청구서, 진료비·입퇴원 서류, 간병 서류)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 서류는 바뀌지 않습니다.
-- 52번을 먼저 실행해야 합니다. 54번을 다시 실행하면 이 파일도 다시 실행합니다.
begin;
alter table public.acc_files drop constraint if exists acc_files_kind_check;
alter table public.acc_files add constraint acc_files_kind_check
  check (kind in ('rp', 'rc', 'ct', 'wg', 'fc', 'ap', 'op', 'pr', 'bn', 'dp', 'md', 'cg', 'dx', 'et'));
commit;

select '재해자 서류 종류 추가(대체지급, 진료비, 간병) 준비 완료' as "결과";

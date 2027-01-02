-- 하이바 서버 준비 79: 고용노동부 소식을 모든 직원이 보기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 78번을 먼저 실행해야 합니다. 78번을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
-- 고용노동부가 누리집에 공개한 글이라 로그인한 직원 모두가 읽을 수 있게 한다. 추천에서 빼기와 공지 등록은 그대로 본사 안전팀만 한다.
begin;

do $$ begin
  if to_regclass('public.moel') is null then raise exception '78번을 먼저 실행해 주세요'; end if;
end $$;

drop policy if exists moel_read on public.moel;
create policy moel_read on public.moel for select to authenticated using ((select private.my_role()) is not null);
drop policy if exists moel_state_read on public.moel_state;
create policy moel_state_read on public.moel_state for select to authenticated using ((select private.my_role()) is not null);

-- 78번과 같고, 직원이면 누구나 부를 수 있다
create or replace function public.moel_get(i text) returns text
language plpgsql security definer set search_path = '' as $$
declare o public.moel; c text; a integer; b integer; n text;
begin
  if private.my_role() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into o from public.moel x where x.id = i;
  if not found or o.raw is not null then return o.raw; end if;
  n := split_part(i, '-', 2);
  while c is null and clock_timestamp() - now() < interval '4 seconds' loop
    c := private.moel_page(case split_part(i, '-', 1) when 'pol' then '/policy/policydata/view.do?bbs_seq=' when 'rep' then '/news/enews/report/enewsView.do?news_seq='
      else '/news/notice/noticeView.do?bbs_seq=' end || n, 3000);
  end loop;
  a := position('<div class="board_view_wrap">' in c);
  if c is null or a = 0 then return null; end if;
  c := substring(c from a);
  b := position('class="prevnext"' in c);
  if b = 0 then b := position('class="board_btns"' in c); end if;
  if b > 0 then c := left(c, b - 1); end if;
  c := regexp_replace(c, 'src="data:[^"]*"', '', 'g');
  if length(c) > 200000 then return null; end if;
  update public.moel x set raw = c where x.id = i;
  return c;
end $$;

commit;

select '고용노동부 소식 준비 완료' as "결과";

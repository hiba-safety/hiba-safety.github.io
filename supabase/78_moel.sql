-- 하이바 서버 준비 78: 고용노동부 자료에서 공지 추천
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 새 표와 새 기능만 더하므로 다른 번호를 다시 실행해도 이 파일은 다시 실행하지 않아도 됩니다.
-- 날마다 오전 7시와 오후 1시(한국 시각)에 고용노동부 누리집의 정책자료, 보도자료, 공지사항 목록에서 새 글의 제목과 날짜만 받아 둔다.
-- 무엇을 추천할지는 화면(index.html의 MLK)이 고른다. 본문은 본사 안전팀이 그 글을 열 때 한 번만 받는다. 저절로 게시되는 것은 없다.
create extension if not exists http with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

begin;

-- id는 어느 게시판(pol 정책자료, rep 보도자료, not 공지사항)과 글 번호. raw는 글 화면에서 제목부터 첨부까지 잘라 둔 원문
-- state: 비어 있으면 아직 안 본 것, hide 추천에서 뺀 것, used 공지로 등록한 것
create table if not exists public.moel (
  id text primary key check (id ~ '^(pol|rep|not)-\d{1,15}$'),
  date date not null,
  title text not null,
  raw text,
  state text check (state in ('hide', 'used')),
  got timestamptz not null default now()
);
create index if not exists moel_date on public.moel (date desc);
create table if not exists public.moel_state (
  src text primary key check (src in ('pol', 'rep', 'not')),
  ok timestamptz,
  tried timestamptz,
  err text
);
insert into public.moel_state (src) values ('pol'), ('rep'), ('not') on conflict do nothing;

alter table public.moel enable row level security;
alter table public.moel_state enable row level security;
revoke all on public.moel, public.moel_state from public, anon, authenticated;
grant select on public.moel, public.moel_state to authenticated;
grant all on public.moel, public.moel_state to service_role;
-- 추천은 본사 안전팀만 본다
drop policy if exists moel_read on public.moel;
create policy moel_read on public.moel for select to authenticated using ((select private.my_role()) = 0);
drop policy if exists moel_state_read on public.moel_state;
create policy moel_state_read on public.moel_state for select to authenticated using ((select private.my_role()) = 0);

create or replace function private.moel_host() returns text language sql immutable set search_path = '' as $$ select 'https://www.moel.go.kr'::text $$;

-- 누리집이 가끔 연결을 끊으므로 안 되면 null을 돌려주고 부른 쪽에서 다시 한다
create or replace function private.moel_page(path text, ms integer) returns text
language plpgsql security definer set search_path = '' as $$
declare s integer; c text;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', ms::text);
  select r.status, r.content into s, c from extensions.http_get(private.moel_host() || path) r;
  return case when s = 200 then c end;
exception when others then return null;
end $$;

-- 게시판 하나의 새 글을 받는다. 아는 글이 나오면 멈추고, 오래 쉬었거나 처음이면 다섯 쪽까지 본다. 잘 되면 null
create or replace function private.moel_list(k text) returns text
language plpgsql security definer set search_path = '' as $$
declare c text; n integer; m integer; few boolean;
begin
  few := (select count(*) from public.moel x where x.id like k || '-%') < 40;
  for p in 1..5 loop
    for i in 1..3 loop
      c := private.moel_page(case k when 'pol' then '/policy/policydata/list.do' when 'rep' then '/news/enews/report/enewsList.do'
        else '/news/notice/noticeList.do' end || '?pageIndex=' || p, 8000);
      exit when c is not null;
    end loop;
    if c is null then return 'net'; end if;
    with r as (
      select (regexp_match(t, '[vV]iew\.do\?(?:bbs|news)_seq=(\d{1,15})"'))[1] q,
        (regexp_match(t, 'class="ellipsis"[^>]*?title="([^"]*)"'))[1] ti,
        (regexp_match(t, '>\s*(20\d\d\.\d\d\.\d\d)\s*</td>'))[1] d
      from regexp_split_to_table(c, '</tr>') t),
    g as (select distinct on (q) q, left(btrim(ti), 400) ti, to_date(d, 'YYYY.MM.DD') d from r where q is not null and btrim(ti) <> '' and d is not null),
    a as (insert into public.moel (id, date, title) select k || '-' || q, d, ti from g on conflict (id) do nothing returning 1)
    select (select count(*) from g), (select count(*) from a) into n, m;
    -- 글이 하나도 없으면 누리집 모양이 바뀐 것
    if n = 0 then return 'shape'; end if;
    exit when m < n and not few;
  end loop;
  return null;
end $$;

-- 10분마다 깨어나지만 받을 차례(7시, 13시)가 지났는데 아직 못 받은 게시판이 있을 때만 묻는다
create or replace function private.moel_run() returns void
language plpgsql security definer set search_path = '' as $$
declare t timestamp := now() at time zone 'Asia/Seoul'; slot timestamp; k text; e text;
begin
  slot := case when t::time >= '13:00' then t::date + time '13:00' when t::time >= '07:00' then t::date + time '07:00' else t::date - 1 + time '13:00' end;
  if not pg_try_advisory_xact_lock(4078) then return; end if;
  for k in select s.src from public.moel_state s where s.ok is null or s.ok < slot at time zone 'Asia/Seoul' order by s.src loop
    e := private.moel_list(k);
    update public.moel_state s set tried = now(), err = e, ok = case when e is null then now() else s.ok end where s.src = k;
    exit when clock_timestamp() - now() > interval '70 seconds';
  end loop;
  delete from public.moel x where x.date < t::date - 400;
  begin
    delete from cron.job_run_details x where x.end_time < now() - interval '3 days'
      and x.jobid in (select c.jobid from cron.job c where c.jobname = 'hiba-moel');
  exception when others then null; end;
end $$;

-- 글 하나의 원문. 한 번 받으면 다시 묻지 않는다. 고용노동부에서 못 받으면 null
create or replace function public.moel_get(i text) returns text
language plpgsql security definer set search_path = '' as $$
declare o public.moel; c text; a integer; b integer; n text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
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

-- 추천에서 빼기(hide), 되돌리기(빈 값), 공지로 등록함(used)
create or replace function public.moel_mark(i text, s text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.moel x set state = nullif(s, '') where x.id = i;
end $$;

revoke all on function private.moel_host(), private.moel_page(text, integer), private.moel_list(text), private.moel_run() from public, anon, authenticated;
revoke all on function public.moel_get(text), public.moel_mark(text, text) from public, anon;
grant execute on function public.moel_get(text), public.moel_mark(text, text) to authenticated;

commit;

select cron.schedule('hiba-moel', '*/10 * * * *', 'select private.moel_run()');

-- 새 표를 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '고용노동부 공지 추천 준비 완료' as "결과";

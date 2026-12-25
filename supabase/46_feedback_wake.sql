-- 하이바 서버 준비 46: 개선 의견이 접수되면 Claude 깨우기
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다. 16번과 21번이 먼저입니다.
-- 1분마다 서버 안에서 새 의견이 있는지만 보고, 있을 때만 Claude의 예약 작업을 한 번 부른다. 의견 글, 그림, 이름은 보내지 않는다.
-- 부르는 주소와 열쇠는 여기에 적지 않는다. admin이 하이바에서 넣으면 열쇠는 Supabase Vault에 잠가 둔다. 넣기 전에는 아무 일도 하지 않는다
create extension if not exists http with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

begin;

-- seen: 마지막으로 부른 때(이보다 뒤에 온 의견이 새 의견) / next_at: 이때까지는 다시 부르지 않는다
-- err: badkey 열쇠나 주소가 틀림, limit 한도, net 연결 안 됨 / day, n: 그날 부른 횟수 / test: 시험으로 한 번 부르기
create table if not exists private.feedback_wake (
  one boolean primary key default true check (one),
  url text not null,
  made_at timestamptz not null default now(),
  seen timestamptz not null default now(),
  next_at timestamptz not null default now(),
  last_ok timestamptz,
  err text,
  day date,
  n integer not null default 0,
  test boolean not null default false
);
alter table private.feedback_wake enable row level security;
revoke all on private.feedback_wake from public, anon, authenticated;

create or replace function private.feedback_wake_run() returns text
language plpgsql security definer set search_path = '' as $$
declare w private.feedback_wake; k text; s integer; e text; d date := (now() at time zone 'Asia/Seoul')::date;
begin
  if extract(minute from now()) = 7 then begin
    delete from cron.job_run_details x where x.end_time < now() - interval '1 day'
      and x.jobid in (select c.jobid from cron.job c where c.jobname = 'hiba-feedback');
  exception when others then null; end; end if;
  select * into w from private.feedback_wake x where x.one for update skip locked;
  if not found or w.next_at > now() or (w.err = 'badkey' and not w.test) then return 'idle'; end if;
  -- 처리를 시작한 의견(status 1, 2)은 부르지 않는다. 승인은 ok_at으로 안다
  if not w.test and not exists (select 1 from public.feedback f
    where (f.status = 0 and f.updated_at > w.seen) or (f.status < 3 and f.ok_at > w.seen)) then return 'idle'; end if;
  -- 하루 40번까지. 넘으면 정해진 시각의 확인이 대신한다
  if w.day = d and w.n >= 40 then return 'full'; end if;
  select x.decrypted_secret into k from vault.decrypted_secrets x where x.name = 'hiba_claude_wake';
  if k is null then return 'nokey'; end if;
  begin
    perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '20000');
    select r.status into s from extensions.http(('POST', w.url,
      array[extensions.http_header('Authorization', 'Bearer ' || k), extensions.http_header('anthropic-version', '2023-06-01'),
        extensions.http_header('anthropic-beta', 'experimental-cc-routine-2026-04-01')],
      'application/json', '{"text":"하이바에 새 개선 의견이 접수됨"}')::extensions.http_request) r;
  exception when others then s := 0; end;
  e := case when s between 200 and 299 then null when s in (400, 401, 403, 404) then 'badkey' when s = 429 then 'limit' else 'net' end;
  -- 부른 뒤 5분 안에 온 의견은 이미 시작한 Claude가 함께 처리한다. 5분 뒤에도 접수 상태면 다시 부른다
  update private.feedback_wake x set err = e, test = false, day = d, n = case when x.day = d then x.n else 0 end + 1,
    seen = case when e is null then now() else x.seen end, last_ok = case when e is null then now() else x.last_ok end,
    next_at = now() + case when e is null then interval '5 minutes' when e = 'badkey' then interval '0' else interval '15 minutes' end
  where x.one;
  return coalesce(e, 'sent');
end $$;

-- admin이 하이바에서 켜고 끈다. act: set 주소와 열쇠 넣기, test 한 번 불러 보기, off 끄기, see 상태 보기. 열쇠는 다시 보여 주지 않는다
create or replace function public.feedback_wake(act text, u text default null, k text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v text := regexp_replace(coalesce(k, ''), '\s', '', 'g'); a text := btrim(coalesce(u, '')); i uuid; w private.feedback_wake;
begin
  if not private.is_owner() then raise exception 'not allowed' using errcode = '42501'; end if;
  if act = 'set' then
    -- 열쇠가 다른 곳으로 나가지 않게 Claude의 주소만 받는다
    if a !~ '^https://api\.anthropic\.com/v1/claude_code/routines/trig_[A-Za-z0-9]{8,60}/fire$' then raise exception 'bad url' using errcode = '22023'; end if;
    if v !~ '^sk-ant-oat01-[A-Za-z0-9_-]+$' or length(v) not between 33 and 500 then raise exception 'bad key' using errcode = '22023'; end if;
    select s.id into i from vault.secrets s where s.name = 'hiba_claude_wake';
    if i is null then perform vault.create_secret(v, 'hiba_claude_wake'); else perform vault.update_secret(i, v); end if;
    insert into private.feedback_wake as x (one, url) values (true, a)
    on conflict (one) do update set url = excluded.url, made_at = now(), next_at = now(), err = null, test = false;
  elsif act = 'test' then update private.feedback_wake x set test = true, err = null, next_at = now() where x.one;
  elsif act = 'off' then
    delete from private.feedback_wake x where x.one;
    delete from vault.secrets s where s.name = 'hiba_claude_wake';
  elsif act is distinct from 'see' then raise exception 'bad request' using errcode = '22023'; end if;
  select * into w from private.feedback_wake x where x.one;
  return jsonb_build_object('on', w.url is not null, 'last', w.last_ok, 'err', w.err, 'wait', coalesce(w.test, false));
end $$;

revoke all on function private.feedback_wake_run(), public.feedback_wake(text, text, text) from public, anon, authenticated;
grant execute on function public.feedback_wake(text, text, text) to authenticated;

commit;

select cron.schedule('hiba-feedback', '* * * * *', 'select private.feedback_wake_run()');
notify pgrst, 'reload schema';
select '의견 바로 알림 준비 완료' as "결과";

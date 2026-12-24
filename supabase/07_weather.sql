-- 하이바 서버 준비 7: 현장별 날씨
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 됩니다.
-- 오전 6시를 기준으로 3시간마다(6, 9, 12, 15, 18, 21, 0, 3시, 한국 시각) 기상청 단기예보를 받아 오늘과 내일 것을 저장한다.
-- 기상청이 2시부터 3시간마다 새 예보를 내므로 늘 한 시간 전 발표를 받는다. 화면은 저장된 값만 읽는다.
-- 10분마다 깨어나지만, 받을 것이 남았을 때(앞에서 실패했거나 현장 위치를 새로 정했을 때)만 기상청에 묻는다.
-- 현장 10곳이면 하루 100번쯤이고 기상청 무료 한도는 하루 10,000번이다.
-- 인증키는 여기에 적지 않는다. 본사 안전팀이 하이바 설정에서 넣으면 Supabase Vault에 잠가 둔다.
create extension if not exists http with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

begin;

-- grid는 기상청 5km 격자 번호("61,125"). 기상청에는 이 번호만 보낸다
create table if not exists public.weather (
  grid text not null,
  date text not null,
  at text not null,
  h jsonb not null,
  got timestamptz not null default now(),
  primary key (grid, date)
);
create table if not exists public.weather_state (
  one boolean primary key default true check (one),
  haskey boolean not null default false,
  err text,
  tried timestamptz
);
insert into public.weather_state (one) values (true) on conflict do nothing;

-- 새로고침 단추를 잇달아 눌러도 기상청에는 격자마다 3분에 한 번만 묻는다
create table if not exists private.weather_try (grid text primary key, at timestamptz not null);

alter table public.weather enable row level security;
alter table public.weather_state enable row level security;
revoke all on public.weather, public.weather_state from public, anon, authenticated;
grant select on public.weather, public.weather_state to authenticated;
grant all on public.weather, public.weather_state to service_role;
drop policy if exists weather_read on public.weather;
create policy weather_read on public.weather for select to authenticated using ((select private.my_role()) is not null);
drop policy if exists weather_state_read on public.weather_state;
create policy weather_state_read on public.weather_state for select to authenticated using ((select private.my_role()) is not null);

-- 인증키 넣기. 본사 안전팀만 넣을 수 있고, 넣은 뒤에는 아무도 화면에서 다시 볼 수 없다
create or replace function public.weather_key(k text) returns void
language plpgsql security definer set search_path = '' as $$
declare v text := regexp_replace(coalesce(k, ''), '\s', '', 'g'); i uuid;
begin
  if private.my_role() is distinct from 0::smallint then
    raise exception 'not allowed' using errcode = '42501'; end if;
  if length(v) not between 20 and 400 or v !~ '^[A-Za-z0-9+/=%_-]+$' then
    raise exception 'bad key' using errcode = '22023'; end if;
  select s.id into i from vault.secrets s where s.name = 'hiba_kma_key';
  if i is null then perform vault.create_secret(v, 'hiba_kma_key');
  else perform vault.update_secret(i, v); end if;
  update public.weather_state set haskey = true, err = null, tried = null where one;
end $$;

-- 격자 하나의 예보(b: 발표 시각)를 받아 오늘(d)과 내일 것을 저장한다. 이미 지난 시간은 앞서 받은 값을 남긴다. 잘 되면 null, 안 되면 까닭(badkey, limit, kma)과 자세한 내용을 |로 이어 돌려준다
drop function if exists private.weather_fetch(text, date, timestamp, text);
create or replace function private.weather_fetch(g text, d date, b timestamp, k text, ms integer) returns text
language plpgsql security definer set search_path = '' as $$
declare c text; s integer; j jsonb; code text; n integer;
begin
  begin
    perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', ms::text);
    select r.status, r.content into s, c from extensions.http_get(
      'https://apis.data.go.kr/1360000/VilageFcstInfoService_2.0/getVilageFcst?dataType=JSON&numOfRows=1000&pageNo=1'
      || '&base_date=' || to_char(b, 'YYYYMMDD') || '&base_time=' || to_char(b, 'HH24MI')
      || '&nx=' || split_part(g, ',', 1) || '&ny=' || split_part(g, ',', 2)
      || '&serviceKey=' || case when k like '%\%%' then k else replace(replace(replace(k, '+', '%2B'), '/', '%2F'), '=', '%3D') end) r;
  exception when others then return 'kma|' || left(replace(sqlerrm, k, ''), 120); end;
  -- 인증키 오류는 JSON이 아니라 XML이나 글로 온다
  begin j := c::jsonb; exception when others then j := null; end;
  code := coalesce(j #>> '{response,header,resultCode}', substring(c from '<returnReasonCode>(\d+)'), s::text);
  if code not in ('00', '0') then
    return case when code in ('20','21','30','31','32','33','401','403') then 'badkey'
                when code in ('22','429') then 'limit' else 'kma' end || '|' || s || ' ' || code;
  end if;
  begin
    insert into public.weather as w (grid, date, at, h, got)
    select g, to_char(to_date(x.fd, 'YYYYMMDD'), 'YYYY-MM-DD'), to_char(b, 'YYYYMMDDHH24MI'), jsonb_object_agg(x.ft, x.v), now()
    from (select i->>'fcstDate' fd, i->>'fcstTime' ft, jsonb_object_agg(i->>'category', i->>'fcstValue') v
          from jsonb_array_elements(j #> '{response,body,items,item}') i
          where i->>'category' in ('TMP','TMN','TMX','REH','WSD','PCP','SNO')
            and i->>'fcstDate' in (to_char(d, 'YYYYMMDD'), to_char(d + 1, 'YYYYMMDD'))
          group by 1, 2) x
    group by x.fd
    on conflict (grid, date) do update set at = excluded.at, got = excluded.got,
      h = w.h || (select jsonb_object_agg(e.key, coalesce(w.h->e.key, '{}') || e.value) from jsonb_each(excluded.h) e);
    get diagnostics n = row_count;
  exception when others then return 'kma|' || left(sqlerrm, 120); end;
  return case when n = 2 then null else 'kma|days ' || n end;
end $$;

-- 그 시각에 받을 발표: 2시부터 3시간 간격이고, 발표하고 lag만큼 지난 것 가운데 가장 새것
create or replace function private.weather_base(t timestamp, lag interval) returns timestamp
language sql immutable set search_path = '' as $$
  select date_trunc('day', t - lag - interval '2 hours') + interval '2 hours'
    + interval '3 hours' * floor(extract(hour from t - lag - interval '2 hours') / 3)
$$;

-- 낮에 위치를 새로 정한 곳은 하루 최저기온과 강수량이 맞도록 새벽 발표부터 받는다
create or replace function private.weather_get(g text, d date, b timestamp, k text, ms integer) returns text
language plpgsql security definer set search_path = '' as $$
declare r text; two boolean := b > d + time '02:00' and not exists (
  select 1 from public.weather w where w.grid = g and w.date = to_char(d, 'YYYY-MM-DD'));
begin
  if two then r := private.weather_fetch(g, d, d + time '02:00', k, ms / 2); end if;
  if r is null then r := private.weather_fetch(g, d, b, k, case when two then ms / 2 else ms end); end if;
  return r;
end $$;

create or replace function private.weather_run() returns void
language plpgsql security definer set search_path = '' as $$
declare t timestamp := now() at time zone 'Asia/Seoul'; d date := t::date; b timestamp; k text; g text; e text; r text; tried boolean := false;
begin
  b := private.weather_base(t, interval '1 hour');
  if not pg_try_advisory_xact_lock(4026) then return; end if;
  select s.decrypted_secret into k from vault.decrypted_secrets s where s.name = 'hiba_kma_key';
  if k is null then return; end if;
  for g in
    select distinct (c.data->>'nx') || ',' || (c.data->>'ny') from public.records c join public.sites s on s.id = c.site
    where c.kind = 'cd' and c.id = c.site || '|loc' and not c.deleted and not s.deleted
      and c.data->>'nx' ~ '^\d{1,3}$' and c.data->>'ny' ~ '^\d{1,3}$'
      and not exists (select 1 from public.weather w where w.grid = (c.data->>'nx') || ',' || (c.data->>'ny')
        and w.date = to_char(d + 1, 'YYYY-MM-DD') and w.at >= to_char(b, 'YYYYMMDDHH24MI'))
  loop
    tried := true;
    r := private.weather_get(g, d, b, k, 20000);
    e := coalesce(e, r);
    -- 키나 한도 문제면 나머지도 안 되므로 멈추고, 오래 걸리면 다음 차례에 이어서 받는다
    exit when split_part(r, '|', 1) in ('badkey', 'limit') or clock_timestamp() - now() > interval '70 seconds';
  end loop;
  if tried then update public.weather_state set err = nullif(split_part(e, '|', 1), ''), tried = now() where one; end if;
  delete from public.weather w where w.date < to_char(d - 7, 'YYYY-MM-DD');
  begin
    delete from cron.job_run_details x where x.end_time < now() - interval '3 days'
      and x.jobid in (select c.jobid from cron.job c where c.jobname = 'hiba-weather');
  exception when others then null; end;
end $$;

-- 새로고침 단추: 가장 새 발표를 바로 받는다. 이미 받아 둔 발표면 기상청에 묻지 않는다
-- 결과: new 새로 받음, same 이미 가장 새것, wait 3분 안에 다시 누름, noloc 위치 없음, nokey 키 없음, 그 밖은 받지 못한 까닭
create or replace function public.weather_now(s text) returns text
language plpgsql security definer set search_path = '' as $$
declare t timestamp := now() at time zone 'Asia/Seoul'; d date := t::date; b timestamp := private.weather_base(t, interval '12 minutes'); k text; g text; r text;
begin
  if private.my_role() is null or not (s = any(private.my_sites())) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  select (c.data->>'nx') || ',' || (c.data->>'ny') into g from public.records c
    where c.kind = 'cd' and c.id = s || '|loc' and not c.deleted
      and c.data->>'nx' ~ '^\d{1,3}$' and c.data->>'ny' ~ '^\d{1,3}$';
  if g is null then return 'noloc'; end if;
  if exists (select 1 from public.weather w where w.grid = g and w.date = to_char(d + 1, 'YYYY-MM-DD')
    and w.at >= to_char(b, 'YYYYMMDDHH24MI')) then return 'same'; end if;
  select x.decrypted_secret into k from vault.decrypted_secrets x where x.name = 'hiba_kma_key';
  if k is null then return 'nokey'; end if;
  insert into private.weather_try as y (grid, at) values (g, now())
    on conflict (grid) do update set at = now() where y.at < now() - interval '3 minutes';
  if not found then return 'wait'; end if;
  r := private.weather_get(g, d, b, k, 7000);
  update public.weather_state set err = nullif(split_part(r, '|', 1), ''), tried = now() where one;
  return coalesce(r, 'new');
end $$;

revoke all on private.weather_try from public, anon, authenticated;
revoke all on function private.weather_fetch(text, date, timestamp, text, integer), private.weather_base(timestamp, interval),
  private.weather_get(text, date, timestamp, text, integer), private.weather_run() from public, anon, authenticated;
revoke all on function public.weather_key(text), public.weather_now(text) from public, anon;
grant execute on function public.weather_key(text), public.weather_now(text) to authenticated;

commit;

-- 받을 새 발표가 없으면 위 함수가 바로 끝난다
select cron.schedule('hiba-weather', '*/10 * * * *', 'select private.weather_run()');

select '하이바 날씨 준비 완료' as "결과";

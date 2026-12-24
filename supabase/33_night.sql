-- 하이바 서버 준비 33: 밤 12시를 넘긴 야간 작업의 QR 서명
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 02, 06, 11번 가운데 하나를 다시 실행했다면 18번 다음에 이 파일도 다시 실행합니다. 32번과는 순서가 상관없습니다.
begin;

-- 전날로 보는 끝 시각. 바꾸려면 아래 '06:00'만 고쳐 이 파일을 다시 실행하고, index.html의 NIGHT도 같은 시각으로 고친다.
-- 그 시각 전이면 어제 날짜를, 지났으면 null을 준다
create or replace function private.qr_night() returns text
language sql stable set search_path = '' as $$
  select case when (now() at time zone 'Asia/Seoul')::time < '06:00'::time
    then to_char((now() at time zone 'Asia/Seoul')::date - 1, 'YYYY-MM-DD') end
$$;
revoke all on function private.qr_night() from public, anon, authenticated;

-- 지금 쓰는 두 함수(06번 또는 11번)에 어제 작업만 더한다. 오늘 작업은 새벽에도 전처럼 서명한다
do $do$
declare f text;
  a constant text := 'w.date = d and not w.deleted), ''[]'')';
  b constant text := 'jsonb_build_object(''id'', w.id, ''data'', w.data,';
  c constant text := 'perform pg_advisory_xact_lock(hashtextextended(st.id || ''|'' || d, 0));';
begin
  -- 목록: TBM이 끝났거나 결재한 어제 작업은 빼고 준다
  f := pg_get_functiondef('public.qr_open(text)'::regprocedure);
  if position('private.qr_night(' in f) = 0 then
    if position(a in f) = 0 or position(b in f) = 0 then raise exception 'qr_open에서 고칠 자리를 찾지 못했습니다'; end if;
    f := replace(f, b, b || ' ''date'', w.date,');
    f := replace(f, a, $q$(w.date = d or w.date = private.qr_night()
        and not exists (select 1 from public.records b where b.kind = 'tbm' and b.id = w.id and not b.deleted and b.data->>'done' = 'true')
        and not exists (select 1 from public.records a where a.kind = 'appr' and a.id = st.id || '|' || w.date and not a.deleted and a.data ? 'safe'))
        and not w.deleted), '[]')$q$);
    execute f; end if;
  -- 서명: 어제 작업이면 날짜를 어제로 바꾼다. 하루 한도, 결재 확인, 저장하는 날짜가 모두 이 날짜를 따른다
  f := pg_get_functiondef('public.qr_send(text, jsonb)'::regprocedure);
  if position('private.qr_night(' in f) = 0 then
    if position(c in f) = 0 then raise exception 'qr_send에서 고칠 자리를 찾지 못했습니다'; end if;
    f := replace(f, c, $q$if k = 'sign' then d := coalesce((select r.date from public.records r where r.kind = 'work' and r.id = x->>'work'
    and r.site = st.id and r.date = private.qr_night() and not r.deleted), d); end if;
  $q$ || c);
    execute f; end if;
end $do$;

commit;

select '야간 작업 QR 서명 준비 완료' as "결과";

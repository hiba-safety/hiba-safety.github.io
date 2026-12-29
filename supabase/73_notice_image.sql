-- 하이바 서버 준비 73: 공지사항에 그림 한 장 넣기 (포스터)
-- Supabase 화면의 SQL Editor에 전부 붙여 넣고 Run을 누릅니다. 여러 번 실행해도 되고, 이미 저장된 기록은 바뀌지 않습니다.
-- 59번을 먼저 실행해야 합니다. 59번을 다시 실행했다면 이 파일도 다시 실행해야 합니다.
begin;

do $$ begin
  if to_regclass('public.notices') is null then raise exception '59번을 먼저 실행해 주세요'; end if;
end $$;

-- 그림은 공지와 같은 줄에 두어 보는 권한이 공지와 똑같다. ih는 그림이 바뀌었는지 알아보는 표시로, 목록을 받을 때는 이것만 받는다
alter table public.notices add column if not exists img text;
alter table public.notices add column if not exists ih text generated always as (md5(img)) stored;
alter table public.notices drop constraint if exists notices_img;
alter table public.notices add constraint notices_img
  check (img is null or (length(img) <= 900000 and img ~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+=*$'));
-- 그림이 있으면 글은 비워 둘 수 있다
alter table public.notices drop constraint if exists notices_body_check;
alter table public.notices add constraint notices_body_check
  check (length(body) <= 5000 and (length(body) > 0 or img is not null));

-- 59번과 같고, p에 img가 있을 때만 그림을 바꾼다(빈 값이면 뺀다). 돌려줄 때는 그림을 뺀다
create or replace function public.put_notice(p jsonb) returns public.notices
language plpgsql security definer set search_path = '' as $$
declare o public.notices; r integer := coalesce((p->>'rev')::integer, 0); s text := nullif(p->>'site', '');
  m boolean := coalesce((p->>'must')::boolean, false); c boolean := coalesce((p->>'closed')::boolean, false); n text;
begin
  if not private.can_notice(s, m) then raise exception 'not allowed' using errcode = '42501'; end if;
  select coalesce(nullif(x.name, ''), x.login) into n from public.profiles x where x.id = auth.uid();
  perform pg_advisory_xact_lock(hashtextextended('notice/' || (p->>'id'), 0));
  select * into o from public.notices x where x.id = (p->>'id')::uuid;
  if not found then
    if r <> 0 then raise exception 'conflict'; end if;
    insert into public.notices (id, site, must, hq, title, body, img, date, until, by_name, created_by, updated_by)
    values ((p->>'id')::uuid, s, m, private.my_role() = 0, btrim(p->>'title'), btrim(coalesce(p->>'body', ''), E' \n\r\t'),
      nullif(p->>'img', ''), (p->>'date')::date, (p->>'until')::date, n, auth.uid(), auth.uid())
    returning * into o;
    o.img := null;
    return o;
  end if;
  if o.site is distinct from s or not private.can_notice(o.site, o.must) or (o.hq and private.my_role() <> 0) then
    raise exception 'not allowed' using errcode = '42501'; end if;
  -- rev 0은 저장은 됐는데 답을 받지 못해 같은 사람이 다시 보낸 경우
  if o.rev <> r and not (r = 0 and o.rev = 1 and o.created_by = auth.uid()) then raise exception 'conflict'; end if;
  update public.notices x set must = m, title = btrim(p->>'title'), body = btrim(coalesce(p->>'body', ''), E' \n\r\t'),
    img = case when p ? 'img' then nullif(p->>'img', '') else x.img end,
    date = (p->>'date')::date, until = (p->>'until')::date, closed = c,
    ver = x.ver + (case when coalesce((p->>'again')::boolean, false) then 1 else 0 end),
    rev = x.rev + (case when r = 0 then 0 else 1 end), updated_by = auth.uid(), updated_at = now()
  where x.id = o.id returning * into o;
  o.img := null;
  return o;
end $$;

-- 59번과 같고, 그림도 함께 되살린다
create or replace function public.restore_notices(rows jsonb, reads jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare c integer; nm text;
begin
  if private.my_role() is distinct from 0::smallint then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_typeof(reads) is distinct from 'array'
    or jsonb_array_length(rows) > 200 or jsonb_array_length(reads) > 2000 then raise exception 'bad request' using errcode = '22023'; end if;
  insert into public.notices (id, site, must, hq, title, body, img, date, until, closed, ver, by_name, created_by, created_at, updated_by)
  select x.id, x.site, coalesce(x.must, false), coalesce(x.hq, false), x.title, x.body, x.img, x.date, x.until, coalesce(x.closed, false),
    coalesce(x.ver, 1), left(coalesce(x.by_name, ''), 80), auth.uid(), coalesce(x.created_at, now()), auth.uid()
  from jsonb_populate_recordset(null::public.notices, rows) x
  where x.site is null or exists (select 1 from public.sites s where s.id = x.site)
  on conflict do nothing;
  get diagnostics c = row_count;
  insert into public.notice_reads (notice, uid, ver, name, at)
  select x.notice, x.uid, x.ver, left(coalesce(x.name, ''), 80), coalesce(x.at, now())
  from jsonb_populate_recordset(null::public.notice_reads, reads) x
  where exists (select 1 from public.notices n where n.id = x.notice)
  on conflict do nothing;
  if c > 0 then
    select coalesce(nullif(p.name, ''), p.login) into nm from public.profiles p where p.id = auth.uid();
    insert into public.logs (uid, by_name, text) values (auth.uid(), nm, '백업에서 공지 ' || c || '건 되살림');
  end if;
  return c;
end $$;

commit;

-- 새 칸을 하이바가 바로 알아보게 한다
notify pgrst, 'reload schema';

select '공지 그림 준비 완료' as "결과";

-- 선배 후원 매칭: 테스트용 데이터베이스 설정
-- Supabase > SQL Editor에 전체를 붙여넣고 Run을 누르세요.
-- 마지막에 나오는 관리자 코드는 따로 저장하고, 다른 사람에게 보내지 마세요.
-- 다시 실행하면 데이터는 그대로 두고 관리자 코드만 새로 바뀝니다.

-- 표는 API에 공개되지 않는 스키마에 둡니다. 바깥에서는 아래 함수로만 접근합니다.
create schema if not exists sponsor;
revoke all on schema sponsor from public, anon, authenticated;

create table if not exists sponsor.settings (
  id int primary key default 1 check (id = 1),
  admin_hash text not null,
  manual_closed boolean not null default false,
  include_match boolean not null default false,
  cap int not null default 9900000,
  bank text not null default '국민',
  acct text not null default '00000000000000'
);
create table if not exists sponsor.requests (
  id uuid primary key default gen_random_uuid(),
  name text not null, year text not null, amount int not null,
  bank text, acct text, ride_at timestamp not null,
  dup boolean not null default false,
  status text not null default 'review'
    check (status in ('review','open','matched','sent','done','rejected')),
  jr text not null, sr text, taken_at timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists sponsor.pledges (
  id uuid primary key default gen_random_uuid(),
  name text not null, amount int not null, who text,
  status text not null default 'wait' check (status in ('wait','sent','ok','void')),
  created_at timestamptz not null default now()
);
-- 후배 한 명은 진행 중인 신청을 하나만 가질 수 있습니다.
create unique index if not exists one_live_request on sponsor.requests (jr)
  where status in ('review','open','matched','sent');
create unique index if not exists one_live_pledge on sponsor.pledges (who)
  where status in ('wait','sent');
alter table sponsor.settings enable row level security;
alter table sponsor.requests enable row level security;
alter table sponsor.pledges enable row level security;

create or replace function sponsor.h(t text) returns text
language plpgsql immutable set search_path = '' as $$
begin
  if t is null or length(t) < 12 or length(t) > 100 then raise exception '다시 접속해 주세요.'; end if;
  return encode(sha256(convert_to(t, 'UTF8')), 'hex');
end $$;

create or replace function sponsor.expire() returns void
language sql set search_path = '' as $$
  update sponsor.requests set status = 'open', sr = null, taken_at = null
    where status = 'matched' and taken_at < now() - interval '30 minutes';
  update sponsor.pledges set status = 'void'
    where status = 'wait' and created_at < now() - interval '30 minutes';
$$;

create or replace function sponsor.totals(out ok bigint, out hold bigint, out remain bigint, out closed boolean)
language plpgsql set search_path = '' as $$
declare s sponsor.settings;
begin
  select * into s from sponsor.settings;
  select coalesce(sum(amount) filter (where status = 'ok'), 0),
         coalesce(sum(amount) filter (where status in ('wait','sent')), 0)
    into ok, hold from sponsor.pledges;
  if s.include_match then
    ok := ok + (select coalesce(sum(amount), 0) from sponsor.requests where status in ('matched','sent','done'));
  end if;
  remain := greatest(0, s.cap - ok - hold);
  closed := s.manual_closed or s.cap - ok < 10000;
end $$;

-- 화면에 보여줄 내용. 후배 계좌는 맡은 선배에게만, 학생회 계좌는 신청한 사람에게만 나갑니다.
create or replace function public.sp_board(p_token text) returns json
language plpgsql security definer set search_path = '' as $$
declare me text := sponsor.h(p_token); t record; s sponsor.settings;
begin
  perform sponsor.expire();
  select * into s from sponsor.settings;
  select * into t from sponsor.totals();
  return json_build_object(
    'open', (select coalesce(json_agg(json_build_object('id', id, 'name', left(name, 1) || '○○', 'year', year, 'amount', amount, 'mine', jr = me) order by created_at), '[]')
             from sponsor.requests where status = 'open'),
    'junior', (select coalesce(json_agg(json_build_object('id', id, 'amount', amount, 'status', status) order by created_at desc), '[]')
             from sponsor.requests where jr = me),
    'senior', (select coalesce(json_agg(json_build_object('id', id, 'name', left(name, 1) || '○○', 'year', year, 'amount', amount, 'status', status,
               'bank', case when status = 'matched' then bank end, 'acct', case when status = 'matched' then acct end,
               'until', taken_at + interval '30 minutes') order by taken_at desc), '[]')
             from sponsor.requests where sr = me),
    'fund', case when t.closed then json_build_object('closed', true)
      else json_build_object('closed', false, 'ok', t.ok, 'hold', t.hold, 'remain', t.remain, 'cap', s.cap,
        'mine', (select json_build_object('id', id, 'amount', amount, 'status', status, 'until', created_at + interval '30 minutes',
                 'bank', case when status = 'wait' then s.bank end, 'acct', case when status = 'wait' then s.acct end)
                 from sponsor.pledges where who = me and status in ('wait','sent'))) end);
end $$;

create or replace function public.sp_request(p_token text, p_name text, p_year text, p_amount int, p_bank text, p_acct text, p_ride timestamp) returns void
language plpgsql security definer set search_path = '' as $$
declare me text := sponsor.h(p_token); a text := regexp_replace(coalesce(p_acct, ''), '\D', '', 'g');
begin
  if (select count(*) from sponsor.requests) >= 500 then raise exception '테스트 신청이 가득 찼어요. 관리자에게 초기화를 요청하세요.'; end if;
  if length(trim(coalesce(p_name, ''))) not between 1 and 20 then raise exception '이름을 적어 주세요.'; end if;
  if coalesce(p_year, '') !~ '^\d{2}$' then raise exception '학번 앞 두 자리를 숫자로 적어 주세요.'; end if;
  if p_amount is null or p_amount not between 1000 and 30000 then raise exception '1,000원부터 3만 원까지 신청할 수 있어요.'; end if;
  if length(a) not between 8 and 16 or length(coalesce(p_bank, '')) not between 1 and 10 then raise exception '은행과 계좌번호를 확인해 주세요.'; end if;
  if p_ride is null then raise exception '영수증의 날짜와 시간을 넣어 주세요.'; end if;
  insert into sponsor.requests (name, year, amount, bank, acct, ride_at, jr, dup)
  values (trim(p_name), p_year, p_amount, p_bank, a, p_ride, me,
    exists (select 1 from sponsor.requests where amount = p_amount and ride_at = p_ride and status <> 'rejected'));
exception when unique_violation then raise exception '진행 중인 신청이 끝나면 새로 신청할 수 있어요.';
end $$;

-- 맡기. 동시에 눌러도 데이터베이스가 한 명만 통과시킵니다.
create or replace function public.sp_take(p_token text, p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare me text := sponsor.h(p_token); s sponsor.settings; t record; a int;
begin
  select * into s from sponsor.settings for update;
  perform sponsor.expire();
  if exists (select 1 from sponsor.requests where id = p_id and jr = me) then raise exception '내 신청은 직접 맡을 수 없어요.'; end if;
  if (select count(*) from sponsor.requests where sr = me and status = 'matched') >= 2 then raise exception '먼저 맡은 후배에게 송금한 뒤 더 맡을 수 있어요.'; end if;
  if s.include_match then
    select amount into a from sponsor.requests where id = p_id;
    select * into t from sponsor.totals();
    if t.closed or a > t.remain then raise exception '합산 한도가 부족해 맡을 수 없어요.'; end if;
  end if;
  update sponsor.requests set status = 'matched', sr = me, taken_at = now() where id = p_id and status = 'open';
  if not found then raise exception '다른 선배가 먼저 맡았어요.'; end if;
end $$;

create or replace function public.sp_step(p_token text, p_id uuid, p_action text) returns void
language plpgsql security definer set search_path = '' as $$
declare me text := sponsor.h(p_token);
begin
  perform sponsor.expire();
  if p_action = 'sent' then
    update sponsor.requests set status = 'sent' where id = p_id and sr = me and status = 'matched';
  elsif p_action = 'back' then
    update sponsor.requests set status = 'open', sr = null, taken_at = null where id = p_id and sr = me and status = 'matched';
  elsif p_action = 'done' then
    update sponsor.requests set status = 'done', bank = null, acct = null where id = p_id and jr = me and status = 'sent';
  elsif p_action = 'nope' then
    update sponsor.requests set status = 'matched', taken_at = now() where id = p_id and jr = me and status = 'sent';
  elsif p_action = 'pledge_sent' then
    update sponsor.pledges set status = 'sent' where id = p_id and who = me and status = 'wait';
  elsif p_action = 'pledge_cancel' then
    update sponsor.pledges set status = 'void' where id = p_id and who = me and status = 'wait';
  else raise exception '알 수 없는 요청이에요.';
  end if;
  if not found then raise exception '상태가 이미 바뀌었어요. 화면을 다시 확인해 주세요.'; end if;
end $$;

-- 전체 후원 신청. 설정 행을 잠가 한 번에 한 명씩 계산하므로 한도를 넘지 않습니다.
create or replace function public.sp_pledge(p_token text, p_name text, p_amount int) returns void
language plpgsql security definer set search_path = '' as $$
declare me text := sponsor.h(p_token); t record;
begin
  perform 1 from sponsor.settings for update;
  perform sponsor.expire();
  if (select count(*) from sponsor.pledges) >= 1000 then raise exception '테스트 신청이 가득 찼어요.'; end if;
  if length(trim(coalesce(p_name, ''))) not between 1 and 20 then raise exception '입금자 이름을 적어 주세요.'; end if;
  if p_amount is null or p_amount < 10000 then raise exception '1만 원 이상 적어 주세요.'; end if;
  select * into t from sponsor.totals();
  if t.closed then raise exception '후원이 마감되었습니다.'; end if;
  if p_amount > t.remain then raise exception '지금은 %원까지만 신청할 수 있어요.', to_char(t.remain, 'FM999,999,999'); end if;
  insert into sponsor.pledges (name, amount, who) values (trim(p_name), p_amount, me);
exception when unique_violation then raise exception '진행 중인 후원 신청이 있어요.';
end $$;

create or replace function sponsor.check_admin(c text) returns void
language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from sponsor.settings where admin_hash = encode(sha256(convert_to(trim(coalesce(c, '')), 'UTF8')), 'hex'))
  then raise exception '관리자 코드가 맞지 않아요.'; end if;
end $$;

create or replace function public.sp_admin(p_code text) returns json
language plpgsql security definer set search_path = '' as $$
declare t record; s sponsor.settings;
begin
  perform sponsor.check_admin(p_code);
  perform sponsor.expire();
  select * into s from sponsor.settings;
  select * into t from sponsor.totals();
  return json_build_object('ok', t.ok, 'hold', t.hold, 'closed', t.closed, 'cap', s.cap, 'manual', s.manual_closed, 'include', s.include_match,
    'review', (select coalesce(json_agg(json_build_object('id', id, 'name', name, 'year', year, 'amount', amount, 'ride', to_char(ride_at, 'MM/DD HH24:MI'), 'dup', dup) order by created_at), '[]')
      from sponsor.requests where status = 'review'),
    'pledges', (select coalesce(json_agg(json_build_object('id', id, 'name', name, 'amount', amount, 'status', status) order by created_at), '[]')
      from sponsor.pledges where status in ('wait','sent')));
end $$;

create or replace function public.sp_admin_act(p_code text, p_action text, p_id uuid default null, p_amount int default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform sponsor.check_admin(p_code);
  perform 1 from sponsor.settings for update;
  if p_action = 'pass' then update sponsor.requests set status = 'open' where id = p_id and status = 'review';
  elsif p_action = 'reject' then update sponsor.requests set status = 'rejected', bank = null, acct = null where id = p_id and status = 'review';
  elsif p_action = 'pledge_ok' then
    if p_amount is null or p_amount < 1 or p_amount > 100000000 then raise exception '실제 입금액을 확인해 주세요.'; end if;
    update sponsor.pledges set status = 'ok', amount = p_amount where id = p_id and status in ('wait','sent');
  elsif p_action = 'pledge_void' then update sponsor.pledges set status = 'void' where id = p_id and status in ('wait','sent');
  elsif p_action = 'direct' then
    if p_amount is null or p_amount < 1 or p_amount > 100000000 then raise exception '금액을 확인해 주세요.'; end if;
    insert into sponsor.pledges (name, amount, status) values ('직접 입금', p_amount, 'ok');
  elsif p_action = 'close' then update sponsor.settings set manual_closed = not manual_closed where id = 1;
  elsif p_action = 'include' then update sponsor.settings set include_match = not include_match where id = 1;
  elsif p_action = 'reset' then
    delete from sponsor.requests where true;
    delete from sponsor.pledges where true;
    update sponsor.settings set manual_closed = false, include_match = false where id = 1;
  else raise exception '알 수 없는 요청이에요.';
  end if;
  if not found then raise exception '상태가 이미 바뀌었어요.'; end if;
end $$;

-- 안쪽 함수는 막고, 화면에서 쓰는 함수만 엽니다.
revoke all on all functions in schema sponsor from public, anon, authenticated;
revoke all on all tables in schema sponsor from public, anon, authenticated;
revoke all on function public.sp_board(text), public.sp_request(text,text,text,int,text,text,timestamp), public.sp_take(text,uuid),
  public.sp_step(text,uuid,text), public.sp_pledge(text,text,int), public.sp_admin(text), public.sp_admin_act(text,text,uuid,int) from public;
grant execute on function public.sp_board(text), public.sp_request(text,text,text,int,text,text,timestamp), public.sp_take(text,uuid),
  public.sp_step(text,uuid,text), public.sp_pledge(text,text,int), public.sp_admin(text), public.sp_admin_act(text,text,uuid,int) to anon, authenticated;
notify pgrst, 'reload schema';

-- 관리자 코드 만들기: 코드 자체는 저장하지 않고 해시만 저장합니다.
with c as materialized (select left(replace(gen_random_uuid()::text, '-', ''), 12) as code),
i as (insert into sponsor.settings (id, admin_hash) select 1, encode(sha256(convert_to(code, 'UTF8')), 'hex') from c
      on conflict (id) do update set admin_hash = excluded.admin_hash returning 1)
select c.code as "관리자 코드 (따로 저장하세요)" from c, i;

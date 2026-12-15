-- 내 차량 관리: 만기 일정 이메일 알림 (매일 아침 9시, 한국 시간)
-- 1) 아래 're_여기에_Resend_키' 부분을 본인의 Resend API 키로 바꾼 뒤
-- 2) Supabase SQL Editor에 전체를 붙여넣고 Run 하세요.
-- 키는 Supabase Vault에 암호화되어 저장되고, 홈페이지에는 노출되지 않아요.

create extension if not exists pg_cron;
create extension if not exists pg_net;

select vault.create_secret('re_여기에_Resend_키', 'resend_key');

create or replace function public.send_due_reminders(force boolean default false)
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  u record;
  k jsonb;
  addr text;
  days int[];
  lines text;
  api_key text;
  today date := (now() at time zone 'Asia/Seoul')::date;
  sent int := 0;
begin
  select decrypted_secret into api_key from vault.decrypted_secrets where name = 'resend_key' limit 1;
  if api_key is null then raise exception 'resend_key가 Vault에 없어요'; end if;

  for u in
    select distinct i.user_id, au.email
    from items i join auth.users au on au.id = i.user_id
  loop
    select data into k from items
     where user_id = u.user_id and data->>'kind' = 'cfg' limit 1;
    if k is not null and coalesce((k->>'email_on')::boolean, true) = false then continue; end if;
    days := coalesce(
      (select array_agg(x::int) from jsonb_array_elements_text(k->'days') x),
      array[30,7,1,0]);
    addr := coalesce(nullif(k->>'email', ''), u.email);

    with cars as (
      select c.id,
             c.data->>'name' as name,
             greatest(coalesce((c.data->>'odo')::numeric, 0),
                      coalesce((select max((r.data->>'odo')::numeric) from items r
                                 where r.user_id = u.user_id and r.data->>'kind' = 'rec'
                                   and r.data->>'car' = c.id), 0)) as odo
      from items c
      where c.user_id = u.user_id and c.data->>'kind' = 'car'
    ), d as (
      select cars.name, i.data->>'title' as title,
             nullif(i.data->>'date', '')::date - today as dleft,
             nullif((i.data->>'km')::numeric, 0) - cars.odo as kleft
      from items i join cars on cars.id = i.data->>'car'
      where i.user_id = u.user_id and i.data->>'kind' = 'due'
    )
    select string_agg(
             '<li><b>' || replace(replace(name,'<','&lt;'),'>','&gt;') || '</b> · '
             || replace(replace(title,'<','&lt;'),'>','&gt;') || ' — '
             || concat_ws(' · ',
                  case when dleft is null then null
                       when dleft < 0 then (-dleft) || '일 지남'
                       when dleft = 0 then '오늘'
                       else 'D-' || dleft end,
                  case when kleft is null then null
                       when kleft < 0 then to_char(-kleft, 'FM999,999,999') || 'km 초과'
                       else to_char(kleft, 'FM999,999,999') || 'km 남음' end)
             || '</li>', '' order by coalesce(dleft, 9999))
      into lines
    from d
    where (force and (dleft <= 30 or kleft <= 1000))
       or dleft = any(days)
       or (dleft < 0 and (-dleft) % 7 = 0)
       or (kleft is not null and kleft <= 1000 and extract(isodow from today) = 1);

    if lines is not null then
      perform net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || api_key,
                                      'Content-Type', 'application/json'),
        body := jsonb_build_object(
          'from', '내 차량 관리 <onboarding@resend.dev>',
          'to', jsonb_build_array(addr),
          'subject', '[내 차량 관리] 다가오는 차량 일정 알림',
          'html', '<p>확인이 필요한 차량 일정이에요.</p><ul>' || lines || '</ul>'));
      sent := sent + 1;
    end if;
  end loop;
  return sent;
end $$;

revoke execute on function public.send_due_reminders(boolean) from public, anon, authenticated;

select cron.schedule('car-due-reminders', '0 0 * * *', 'select public.send_due_reminders()');

-- 테스트: 아래 한 줄만 따로 실행하면 30일/1,000km 안의 일정을 지금 바로 메일로 보내요.
-- select public.send_due_reminders(true);

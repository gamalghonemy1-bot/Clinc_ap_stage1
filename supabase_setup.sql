-- شغّل هذا الملف كاملًا في Supabase > SQL Editor (يصلح للتشغيل أكثر من مرة)
create table if not exists patients (
  clinic text not null check (length(clinic) >= 16),
  uid text not null,
  name text, phone text, age int, notes text,
  upd bigint not null,
  del int not null default 0,
  primary key (clinic, uid)
);
create table if not exists appts (
  clinic text not null check (length(clinic) >= 16),
  uid text not null,
  puid text, dt text, status text, reason text,
  fee real not null default 0,
  paid int not null default 0,
  upd bigint not null,
  del int not null default 0,
  primary key (clinic, uid)
);

-- إضافة عمود وقت السيرفر حتى لو كان الجدولان موجودين من قبل
alter table patients add column if not exists srv bigint not null default 0;
alter table appts add column if not exists srv bigint not null default 0;

create index if not exists patients_srv on patients (clinic, srv);
create index if not exists appts_srv on appts (clinic, srv);

create or replace function set_srv() returns trigger language plpgsql as $$
begin
  new.srv := (extract(epoch from clock_timestamp()) * 1000000)::bigint;
  return new;
end $$;
drop trigger if exists patients_srv_t on patients;
drop trigger if exists appts_srv_t on appts;
create trigger patients_srv_t before insert or update on patients for each row execute function set_srv();
create trigger appts_srv_t before insert or update on appts for each row execute function set_srv();

alter table patients enable row level security;
alter table appts enable row level security;

drop policy if exists clinic_patients on patients;
drop policy if exists clinic_appts on appts;
create policy clinic_patients on patients for all to anon
  using (clinic = coalesce(current_setting('request.headers', true)::json ->> 'x-clinic', ''))
  with check (clinic = coalesce(current_setting('request.headers', true)::json ->> 'x-clinic', ''));
create policy clinic_appts on appts for all to anon
  using (clinic = coalesce(current_setting('request.headers', true)::json ->> 'x-clinic', ''))
  with check (clinic = coalesce(current_setting('request.headers', true)::json ->> 'x-clinic', ''));

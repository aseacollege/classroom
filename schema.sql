create table public.cr_facilities(id text primary key, document jsonb not null, version integer not null default 1);
create table public.cr_terms(id text primary key, name text not null, starts date, ends date, check(starts is null or ends>=starts));
create table public.cr_sources(source text not null, source_id text not null, facility_id text not null references public.cr_facilities, primary key(source,source_id));
create table public.cr_events(id uuid primary key default gen_random_uuid(), facility_id text not null references public.cr_facilities, term_id text references public.cr_terms, starts_at timestamp not null, ends_at timestamp not null, title text not null check(length(title)>0), department text not null default '', teacher text not null default '', status text not null default 'confirmed' check(status in ('confirmed','cancelled')), extra jsonb not null default '{}', version integer not null default 1, check(ends_at>starts_at));
create index cr_events_range on public.cr_events(facility_id,starts_at,ends_at) where status='confirmed';
create table public.cr_imports(id uuid primary key default gen_random_uuid(), filename text not null, original jsonb not null, proposal jsonb not null, status text not null default 'pending' check(status in ('pending','applied','rejected')), created_at timestamptz not null default now(), approved_by text, approved_at timestamptz);
create table public.cr_history(id bigint generated always as identity primary key, at timestamptz not null default now(), actor text not null, entity text not null, before_doc jsonb, after_doc jsonb);
create view public.cr_live_events with(security_invoker=true) as
select 'local:'||id::text id, facility_id, starts_at,ends_at,title,department,teacher,status,extra,version,'classroom'::text source,term_id from public.cr_events
union all
select 'tt:'||s.id,m.facility_id,(s.day||' '||s.starts)::timestamp,(s.day||' '||s.ends)::timestamp,s.title,coalesce(c->>'name',''),coalesce(t->>'name',''),'confirmed',jsonb_build_object('group',s.grp,'course',s.course,'sourceId',s.id),1,'통합 시간표',null
from public.tt_state st cross join public.kai_schedule_state k cross join lateral public.tt_slots(st.document,k.document) s join public.cr_sources m on m.source='tt_room' and m.source_id=s.room
left join lateral (select x from jsonb_array_elements(st.document->'teachers') x where x->>'id'=s.teacher limit 1) t0 on true
left join lateral (select x from jsonb_array_elements(st.document->'courses') x where x->>'id'=s.course limit 1) c0 on true
cross join lateral (select t0.x t,c0.x c) q where k.id='2026-kai'
union all
select 'reservation:'||r.id||':'||d::date,m.facility_id,d::date+left(r.time_start,5)::time,d::date+left(r.time_end,5)::time,r.purpose,coalesce(r.department,''),coalesce(r.requester_name,''),'confirmed',jsonb_build_object('course',r.course_name,'note',r.notes),1,'기존 예약',null
from public.reservations r join public.cr_sources m on m.source='reservation_room' and m.source_id=r.classroom_name cross join lateral generate_series(r.date_start,r.date_end,interval '1 day') d where r.deleted_at is null and r.status='active'
union all
select 'booking:'||b.id,m.facility_id,b.starts_at,b.ends_at,b.purpose,b.department,b.applicant,'confirmed',jsonb_build_object('category',b.category),b.version,'통합 예약',null
from public.tt_bookings b cross join lateral unnest(b.rooms) rid join public.cr_sources m on m.source='tt_room' and m.source_id=rid where b.status not in ('cancelled','deleted');
create or replace function public.cr_apply(payload jsonb) returns jsonb language plpgsql security invoker set search_path='' as $$
declare a jsonb; old jsonb; item jsonb; hit text; actor text:=left(coalesce(nullif(payload->>'actor',''),'공개 사용자'),100); draft public.cr_imports; uid uuid; expected int;
begin
perform pg_advisory_xact_lock(7720261119); perform pg_advisory_xact_lock(2027121701);
if payload->>'action'='facility' then
select document into old from public.cr_facilities where id=payload->'document'->>'id' for update;
if old is not null and (select version from public.cr_facilities where id=payload->'document'->>'id')<>(payload->>'version')::int then raise exception '다른 사람이 수정했습니다. 새로고침하세요.';end if;
a:=payload->'document'; if coalesce(a->>'name','')='' or coalesce(a->>'building','')='' or coalesce(a->>'floor','')='' then raise exception '건물·층·명칭을 입력하세요.'; end if;
insert into public.cr_facilities(id,document) values(a->>'id',a) on conflict(id) do update set document=excluded.document,version=cr_facilities.version+1;
insert into public.cr_history(actor,entity,before_doc,after_doc) values(actor,'facility',old,a);
return jsonb_build_object('ok',true);
end if;
if payload->>'action'='term' then
select to_jsonb(t) into old from public.cr_terms t where id=payload->'document'->>'id'; a:=payload->'document';
insert into public.cr_terms(id,name,starts,ends) values(a->>'id',a->>'name',(a->>'starts')::date,(a->>'ends')::date) on conflict(id) do update set name=excluded.name,starts=excluded.starts,ends=excluded.ends;
insert into public.cr_history(actor,entity,before_doc,after_doc) values(actor,'term',old,a); return jsonb_build_object('ok',true);
end if;
if payload->>'action'='cancel' then
select to_jsonb(e) into old from public.cr_events e where id=(payload->>'id')::uuid for update;
if old is null or (old->>'version')::int<>(payload->>'version')::int then raise exception '최신 예약을 다시 확인하세요.';end if;
update public.cr_events set status='cancelled',version=version+1 where id=(payload->>'id')::uuid;
insert into public.cr_history(actor,entity,before_doc,after_doc) values(actor,'cancel',old,jsonb_build_object('status','cancelled'));return jsonb_build_object('ok',true);
end if;
if payload->>'action'='edit' then select to_jsonb(e) into old from public.cr_events e where id=(payload->>'id')::uuid for update; if old is null or (old->>'version')::int<>(payload->>'version')::int then raise exception '다른 사람이 수정했습니다. 새로고침하세요.';end if; if jsonb_array_length(payload->'items')<>1 then raise exception '수정은 한 건씩 처리하세요.';end if;end if;
if payload->>'action'='approve' then
select * into draft from public.cr_imports where id=(payload->>'id')::uuid for update;
if draft.status is distinct from 'pending' then raise exception '이미 처리되었거나 없는 업로드입니다.';end if;
a:=draft.proposal;
else a:=payload->'items';end if;
if jsonb_typeof(a)<>'array' or jsonb_array_length(a)<1 or jsonb_array_length(a)>1000 then raise exception '1~1000건으로 나눠 등록하세요.';end if;
for item in select value from jsonb_array_elements(a) loop
if (item->>'ends_at')::timestamp<=(item->>'starts_at')::timestamp then raise exception '종료 시간이 시작 시간보다 늦어야 합니다.';end if;
select e.title into hit from public.cr_live_events e where e.facility_id=item->>'facility_id' and e.status='confirmed' and (payload->>'action'<>'edit' or e.id<>'local:'||(payload->>'id')) and e.starts_at<(item->>'ends_at')::timestamp and e.ends_at>(item->>'starts_at')::timestamp limit 1;
if hit is not null then raise exception '예약 충돌: % / %',item->>'starts_at',hit;end if;
if nullif(item->>'term_id','') is not null and exists(select 1 from public.cr_terms t where t.id=item->>'term_id' and t.starts is not null and ((item->>'starts_at')::date<t.starts or (item->>'ends_at')::date>t.ends)) then raise exception '운영 구간의 날짜 범위를 벗어났습니다.';end if;
if payload->>'action'='edit' then
update public.cr_events set facility_id=item->>'facility_id',term_id=nullif(item->>'term_id',''),starts_at=(item->>'starts_at')::timestamp,ends_at=(item->>'ends_at')::timestamp,title=item->>'title',department=coalesce(item->>'department',''),teacher=coalesce(item->>'teacher',''),extra=coalesce(item->'extra','{}'),version=version+1 where id=(payload->>'id')::uuid returning id into uid;
insert into public.cr_history(actor,entity,before_doc,after_doc) values(actor,'edit',old,item);else
insert into public.cr_events(facility_id,term_id,starts_at,ends_at,title,department,teacher,extra) values(item->>'facility_id',nullif(item->>'term_id',''),(item->>'starts_at')::timestamp,(item->>'ends_at')::timestamp,item->>'title',coalesce(item->>'department',''),coalesce(item->>'teacher',''),coalesce(item->'extra','{}')) returning id into uid;
insert into public.cr_history(actor,entity,after_doc) values(actor,'event',item||jsonb_build_object('id',uid));end if;
end loop;
if payload->>'action'='approve' then update public.cr_imports set status='applied',approved_by=actor,approved_at=now() where id=draft.id;insert into public.cr_history(actor,entity,before_doc,after_doc) values(actor,'import',to_jsonb(draft),jsonb_build_object('status','applied'));end if;
return jsonb_build_object('ok',true,'count',jsonb_array_length(a));
end $$;
do $$declare t text; begin foreach t in array array['cr_facilities','cr_terms','cr_sources','cr_events','cr_imports','cr_history'] loop execute format('alter table public.%I enable row level security',t);execute format('revoke all on public.%I from public,anon,authenticated',t);execute format('grant all on public.%I to service_role',t);end loop;end $$;
revoke all on public.cr_live_events from public,anon,authenticated;grant select on public.cr_live_events to service_role;
revoke all on function public.cr_apply(jsonb) from public,anon,authenticated;grant execute on function public.cr_apply(jsonb) to service_role;grant usage,select on sequence public.cr_history_id_seq to service_role;

create table public.cr_settings(id boolean primary key default true check(id),value jsonb not null);alter table public.cr_settings enable row level security;revoke all on public.cr_settings from public,anon,authenticated;grant all on public.cr_settings to service_role;

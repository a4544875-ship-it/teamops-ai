-- Run on a migrated TeamOps database. All synthetic fixtures roll back.
begin;
do $test$
declare
  actor uuid := gen_random_uuid();
  guest uuid := gen_random_uuid();
  session_id uuid := gen_random_uuid();
  guest_session uuid := gen_random_uuid();
  other_session uuid := gen_random_uuid();
  enrollment text := encode(extensions.gen_random_bytes(32),'hex');
  password text := encode(extensions.gen_random_bytes(24),'hex');
  next_password text := encode(extensions.gen_random_bytes(24),'hex');
  recovery text;
  ticket text;
  person text;
  record_id text;
  got jsonb;
  work_before bigint;
begin
  select count(*) into work_before from public.teamops_v2_work_items;
  insert into auth.users(id,email_confirmed_at) values(actor,now()),(guest,now());
  insert into auth.sessions(id,user_id) values(session_id,actor),(other_session,actor),(guest_session,guest);
  insert into teamops_payroll.supervisor(user_id,enrollment_hash,enrollment_expires_at)
    values(actor,extensions.digest(enrollment,'sha256'),now()+interval '15 minutes');
  if has_function_privilege('anon','public.teamops_payroll_v1(text,jsonb,text)','execute')
    or has_function_privilege('service_role','public.teamops_payroll_v1(text,jsonb,text)','execute')
    or has_schema_privilege('authenticated','teamops_payroll','usage')
    or has_table_privilege('authenticated','teamops_payroll.ledger','select') then raise exception 'ACL'; end if;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',guest,'session_id',guest_session)::text,true);
  set local role authenticated;
  if public.teamops_payroll_v1('status')->>'error' is distinct from 'denied' then raise exception 'non-supervisor'; end if;
  reset role;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'session_id',session_id)::text,true);
  set local role authenticated;
  if public.teamops_payroll_v1('read')->>'error' is distinct from 'locked' then raise exception 'pre-auth read'; end if;
  if public.teamops_payroll_v1('setup',jsonb_build_object('password',password,'code',repeat('0',64)))->>'error'
    is distinct from 'invalid' then raise exception 'no enrollment code'; end if;
  recovery := public.teamops_payroll_v1('setup',jsonb_build_object('password',password,'code',enrollment))->>'recovery';
  if coalesce(length(recovery),0)<>64 then raise exception 'setup'; end if;
  if public.teamops_payroll_v1('setup',jsonb_build_object('password',password,'code',enrollment))->>'error'
    is distinct from 'invalid' then raise exception 'enrollment replay'; end if;
  ticket := public.teamops_payroll_v1('unlock',jsonb_build_object('password',password))->>'token';
  got := public.teamops_payroll_v1('read','{}',ticket);
  if got #>> '{data,people,0,name}' is distinct from 'Ted' or jsonb_array_length(got #> '{data,people}')<>4
    then raise exception 'seed'; end if;
  person := got #>> '{data,people,0,id}';
  got := public.teamops_payroll_v1('save_entry',jsonb_build_object('person',person,'revision',0,'date','2026-01-01','amount',50000,'note','test-only-sensitive-marker'),ticket);
  record_id := got #>> '{data,people,0,entries,0,id}';
  if got->>'revision' is distinct from '1' then raise exception 'save'; end if;
  if public.teamops_payroll_v1('save_entry',jsonb_build_object('person',person,'revision',1,'date','2026-01-01','amount',52000),ticket)->>'error'
    is distinct from 'duplicate' then raise exception 'same-day duplicate'; end if;
  if public.teamops_payroll_v1('save_entry',jsonb_build_object('person',person,'revision',1,'date','2026-02-01','amount','220.50','unit','monthly'),ticket)->>'error'
    is distinct from 'input' then raise exception 'fractional monthly'; end if;
  if public.teamops_payroll_v1('save_entry',jsonb_build_object('person',person,'revision',1,'date','2026-02-01','amount','220.50','unit','weekly'),ticket)->>'error'
    is distinct from 'input' then raise exception 'unknown pay unit'; end if;
  if public.teamops_payroll_v1('save_entry',jsonb_build_object('person',person,'entry',record_id,'revision',1,'date','2026-01-01','amount','220.50','unit','hourly'),ticket)->>'revision'
    is distinct from '2' then raise exception 'correction'; end if;
  got := public.teamops_payroll_v1('read','{}',ticket);
  if got #>> '{data,people,0,entries,0,unit}' is distinct from 'hourly'
    or (got #>> '{data,people,0,entries,0,amount}')::numeric is distinct from 220.50 then raise exception 'hourly persistence'; end if;
  if public.teamops_payroll_v1('add_person','{"revision":1,"name":"test"}',ticket)->>'error'
    is distinct from 'conflict' then raise exception 'stale revision'; end if;
  if public.teamops_payroll_v1('set_active',jsonb_build_object('person',person,'revision',2,'active',false),ticket)->>'revision'
    is distinct from '3' then raise exception 'deactivate'; end if;
  if public.teamops_payroll_v1('save_entry',jsonb_build_object('person',person,'revision',3,'date','2027-01-01','amount',53000),ticket)->>'error'
    is distinct from 'inactive' then raise exception 'inactive mutation'; end if;
  reset role;
  if not exists(select 1 from teamops_payroll.audit a where a.user_id=actor and a.event='correct_entry' and a.previous_ciphertext is not null)
    or exists(select 1 from teamops_payroll.audit a where a.user_id=actor and encode(a.previous_ciphertext,'escape') like '%test-only-sensitive-marker%')
    then raise exception 'encrypted audit'; end if;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'session_id',other_session)::text,true);
  set local role authenticated;
  if public.teamops_payroll_v1('read','{}',ticket)->>'error' is distinct from 'locked' then raise exception 'session binding'; end if;
  reset role;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'session_id',session_id)::text,true);
  update teamops_payroll.unlocks set expires_at=clock_timestamp()-interval '1 second' where user_id=actor;
  set local role authenticated;
  if public.teamops_payroll_v1('read','{}',ticket)->>'error' is distinct from 'locked' then raise exception 'idle expiration'; end if;
  ticket := public.teamops_payroll_v1('unlock',jsonb_build_object('password',password))->>'token';
  if public.teamops_payroll_v1('reset',jsonb_build_object('password',next_password,'code',recovery))->>'recovery' is null then
    raise exception 'reset'; end if;
  if public.teamops_payroll_v1('read','{}',ticket)->>'error' is distinct from 'locked' then raise exception 'reset revocation'; end if;
  if public.teamops_payroll_v1('reset',jsonb_build_object('password',password,'code',recovery))->>'error' is distinct from 'invalid' then
    raise exception 'recovery replay'; end if;
  for i in 1..4 loop
    if public.teamops_payroll_v1('unlock',jsonb_build_object('password',password))->>'error' is distinct from 'invalid' then
      raise exception 'wrong password'; end if;
  end loop;
  if public.teamops_payroll_v1('unlock',jsonb_build_object('password',next_password))->>'error' is distinct from 'retry' then
    raise exception 'rate limit'; end if;
  reset role;
  if (select count(*) from public.teamops_v2_work_items)<>work_before then raise exception 'case isolation'; end if;
end
$test$;
rollback;

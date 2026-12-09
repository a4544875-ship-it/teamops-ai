begin;
create schema teamops_payroll;
revoke all on schema teamops_payroll from public, anon, authenticated, service_role;

create table teamops_payroll.supervisor (
  user_id uuid primary key references auth.users(id) on delete restrict,
  enrollment_hash bytea,
  enrollment_expires_at timestamptz,
  password_hash text,
  recovery_hash bytea,
  failures integer not null default 0,
  retry_after timestamptz
);
create table teamops_payroll.unlocks (
  user_id uuid primary key references teamops_payroll.supervisor,
  auth_session uuid not null,
  token_hash bytea not null,
  expires_at timestamptz not null
);
create table teamops_payroll.ledger (
  user_id uuid primary key references teamops_payroll.supervisor,
  key_id uuid not null,
  revision integer not null default 0,
  ciphertext bytea not null
);
create table teamops_payroll.audit (
  id bigint generated always as identity primary key,
  user_id uuid not null references teamops_payroll.supervisor,
  at timestamptz not null default clock_timestamp(),
  event text not null,
  revision integer,
  previous_key_id uuid,
  previous_ciphertext bytea
);
alter table teamops_payroll.supervisor enable row level security;
alter table teamops_payroll.unlocks enable row level security;
alter table teamops_payroll.ledger enable row level security;
alter table teamops_payroll.audit enable row level security;
revoke all on all tables in schema teamops_payroll from public, anon, authenticated, service_role;

create function public.teamops_payroll_v1(action text, payload jsonb default '{}', unlock_token text default null)
returns jsonb
language plpgsql security definer set search_path = '' set datestyle = 'ISO, YMD'
as $fn$
declare
  actor uuid := auth.uid();
  sid uuid := nullif(auth.jwt()->>'session_id','')::uuid;
  account teamops_payroll.supervisor%rowtype;
  ledger teamops_payroll.ledger%rowtype;
  stamp timestamptz;
  secret text;
  recovery text;
  password text := payload->>'password';
  authorized boolean;
  document jsonb;
  roster jsonb;
  person jsonb;
  identifier uuid;
  entry_id uuid;
  effective date;
  amount bigint;
  next_revision integer;
  registered_key uuid;
  result jsonb;
begin
  if actor is null or sid is null or not exists (
    select 1 from auth.sessions s join auth.users u on u.id=s.user_id
    where s.id=sid and s.user_id=actor and (s.not_after is null or s.not_after>now())
      and u.email_confirmed_at is not null and u.deleted_at is null
      and (u.banned_until is null or u.banned_until<=now())
  ) then
    return jsonb_build_object('error','denied');
  end if;
  select * into account from teamops_payroll.supervisor where user_id=actor for update;
  if not found then return jsonb_build_object('error','denied'); end if;
  stamp := clock_timestamp();
  if action='status' then
    return jsonb_build_object('configured',account.password_hash is not null);
  end if;
  if action in ('setup','unlock','reset') then
    if account.retry_after>stamp then return jsonb_build_object('error','retry'); end if;
    if action in ('setup','reset') and
       (password is null or char_length(password)<14 or octet_length(password)>72) then
      return jsonb_build_object('error','password');
    end if;
    authorized := case action
      when 'setup' then account.password_hash is null and account.enrollment_expires_at>stamp
        and payload->>'code' ~ '^[a-f0-9]{64}$'
        and extensions.digest(payload->>'code','sha256')=account.enrollment_hash
      when 'reset' then account.password_hash is not null
        and payload->>'code' ~ '^[a-f0-9]{64}$'
        and extensions.digest(payload->>'code','sha256')=account.recovery_hash
      when 'unlock' then account.password_hash is not null and octet_length(password) between 14 and 72
        and extensions.crypt(password,account.password_hash)=account.password_hash
    end;
    if authorized is distinct from true then
      update teamops_payroll.supervisor
        set failures=case when retry_after<=stamp then 1 else failures+1 end,
            retry_after=case when retry_after is null and failures>=4 then stamp+interval '15 minutes' end
        where user_id=actor;
      insert into teamops_payroll.audit(user_id,event) values(actor,action||'_failed');
      return jsonb_build_object('error','invalid');
    end if;
    update teamops_payroll.supervisor set failures=0,retry_after=null where user_id=actor;
    if action in ('setup','reset') then
      recovery := encode(extensions.gen_random_bytes(32),'hex');
      update teamops_payroll.supervisor set password_hash=extensions.crypt(password,extensions.gen_salt('bf',12)),
        recovery_hash=extensions.digest(recovery,'sha256'), enrollment_hash=null,enrollment_expires_at=null
        where user_id=actor;
      delete from teamops_payroll.unlocks where user_id=actor;
      if action='setup' then
        secret := encode(extensions.gen_random_bytes(32),'hex');
        registered_key := vault.create_secret(secret,'teamops-payroll-'||actor||'-v1');
        document := jsonb_build_object('people',(
          select jsonb_agg(jsonb_build_object('id',gen_random_uuid(),'name',name,'active',true,'entries','[]'::jsonb))
          from unnest(array['Ted','Duan','Beck','Danny']) as names(name)));
        insert into teamops_payroll.ledger(user_id,key_id,ciphertext)
          values(actor,registered_key,extensions.pgp_sym_encrypt(document::text,secret,'cipher-algo=aes256,compress-algo=0'));
      end if;
      insert into teamops_payroll.audit(user_id,event) values(actor,action);
      return jsonb_build_object('recovery',recovery);
    end if;

    secret := encode(extensions.gen_random_bytes(32),'hex');
    insert into teamops_payroll.unlocks(user_id,auth_session,token_hash,expires_at)
      values(actor,sid,extensions.digest(secret,'sha256'),clock_timestamp()+interval '10 minutes')
      on conflict(user_id) do update set auth_session=excluded.auth_session,
        token_hash=excluded.token_hash,expires_at=excluded.expires_at;
    insert into teamops_payroll.audit(user_id,event) values(actor,'unlock');
    return jsonb_build_object('token',secret);
  end if;

  if unlock_token is null or unlock_token !~ '^[a-f0-9]{64}$' or not exists (
    select 1 from teamops_payroll.unlocks u where u.user_id=actor and u.auth_session=sid
      and u.expires_at>stamp and u.token_hash=extensions.digest(unlock_token,'sha256')
  ) then return jsonb_build_object('error','locked'); end if;
  if action='lock' then
    delete from teamops_payroll.unlocks where user_id=actor;
    insert into teamops_payroll.audit(user_id,event) values(actor,'lock');
    return '{}'::jsonb;
  end if;
  if action not in ('touch','read','audit','add_person','set_active','save_entry') or action is null then
    return jsonb_build_object('error','invalid');
  end if;
  update teamops_payroll.unlocks set expires_at=stamp+interval '10 minutes' where user_id=actor;
  if action='touch' then return '{}'::jsonb; end if;
  if action='audit' then
    insert into teamops_payroll.audit(user_id,event) values(actor,'audit');
    select coalesce(jsonb_agg(to_jsonb(a) order by a.id desc),'[]'::jsonb) into result
      from (select id,at,event,revision from teamops_payroll.audit where user_id=actor order by id desc limit 100) a;
    return jsonb_build_object('audit',result);
  end if;
  select * into strict ledger from teamops_payroll.ledger where user_id=actor;
  select decrypted_secret into strict secret from vault.decrypted_secrets where id=ledger.key_id;
  document := extensions.pgp_sym_decrypt(ledger.ciphertext,secret)::jsonb;
  if action='read' then
    insert into teamops_payroll.audit(user_id,event,revision) values(actor,action,ledger.revision);
    return jsonb_build_object('data',document,'revision',ledger.revision);
  end if;
  if payload->>'revision' is distinct from ledger.revision::text then
    return jsonb_build_object('error','conflict');
  end if;
  roster := document->'people';
  if action='add_person' then
    if coalesce(char_length(btrim(payload->>'name')),0) not between 1 and 100
      or jsonb_array_length(roster)>=200 then return jsonb_build_object('error','input'); end if;
    roster := roster || jsonb_build_array(jsonb_build_object('id',gen_random_uuid(),
      'name',btrim(payload->>'name'),'active',true,'entries','[]'::jsonb));
  else
    identifier := (payload->>'person')::uuid;
    select p into person from jsonb_array_elements(roster) p where p->>'id'=identifier::text;
    if person is null then return jsonb_build_object('error','input'); end if;
    if action='set_active' then
      if jsonb_typeof(payload->'active') is distinct from 'boolean' then return jsonb_build_object('error','input'); end if;
      person := jsonb_set(person,'{active}',payload->'active');
    else
      if not (person->>'active')::boolean then return jsonb_build_object('error','inactive'); end if;
      if coalesce(payload->>'date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
        or coalesce(payload->>'amount','') !~ '^[1-9][0-9]{0,8}$'
        or char_length(coalesce(payload->>'reason',''))>200
        or char_length(coalesce(payload->>'note',''))>2000 then
        return jsonb_build_object('error','input');
      end if;
      effective := (payload->>'date')::date;
      amount := (payload->>'amount')::bigint;
      entry_id := (payload->>'entry')::uuid;
      if entry_id is not null and not exists (
        select 1 from jsonb_array_elements(person->'entries') e where e->>'id'=entry_id::text
      ) then return jsonb_build_object('error','input'); end if;
      if exists (select 1 from jsonb_array_elements(person->'entries') e
        where e->>'date'=effective::text and e->>'id' is distinct from entry_id::text)
        then return jsonb_build_object('error','duplicate'); end if;
      if entry_id is null and jsonb_array_length(person->'entries')>=500
        then return jsonb_build_object('error','input'); end if;
      select coalesce(jsonb_agg(e),'[]'::jsonb) into result from jsonb_array_elements(person->'entries') e
        where e->>'id' is distinct from entry_id::text;
      person := jsonb_set(person,'{entries}',result || jsonb_build_array(jsonb_build_object(
        'id',coalesce(entry_id,gen_random_uuid()),'date',effective,'amount',amount,
        'reason',coalesce(payload->>'reason',''),'note',coalesce(payload->>'note',''))));
    end if;
    select jsonb_agg(case when p->>'id'=identifier::text then person else p end order by ordering)
      into roster from jsonb_array_elements(roster) with ordinality as rows(p,ordering);
  end if;

  document := jsonb_build_object('people',roster);
  next_revision := ledger.revision+1;
  insert into teamops_payroll.audit(user_id,event,revision,previous_key_id,previous_ciphertext)
    values(actor,case when entry_id is not null then 'correct_entry' else action end,next_revision,ledger.key_id,ledger.ciphertext);
  update teamops_payroll.ledger set ciphertext=extensions.pgp_sym_encrypt(document::text,secret,'cipher-algo=aes256,compress-algo=0'),
    revision=next_revision where user_id=actor;
  return jsonb_build_object('data',document,'revision',next_revision);
exception when invalid_text_representation or datetime_field_overflow or invalid_datetime_format then
  return jsonb_build_object('error','input');
end;
$fn$;

revoke all on function public.teamops_payroll_v1(text,jsonb,text) from public, anon, authenticated, service_role;
grant execute on function public.teamops_payroll_v1(text,jsonb,text) to authenticated;
commit;

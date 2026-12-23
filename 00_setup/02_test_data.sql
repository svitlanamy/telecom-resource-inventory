-- =====================================================================
-- 00_setup/02_test_data.sql
-- Generates realistic test data for the resource inventory.
-- Run right after 01_schema.sql (expects empty tables).
-- Deterministic: no random values, so every run gives the same data.
--
-- Network (50 sites, each with 4 copper access nodes + 1 edge concentrator)
--   Copper access nodes (CAN), simplified from real platforms:
--     * Alcatel-Lucent 7302 ISAM FD: 2 NT (control) slots + 18 LT (line) slots;
--       NT card with 4 x 1GE uplinks (assumed), 48-port VDSL2 line card
--     * Huawei MA5600T: control board slots 9-10, service slots 1-8 and 11-18;
--       SCUN control board with 4 x 1GE uplinks, VDSL2 board with 64 lines
--     12 line slots are filled on each node, the rest are free capacity.
--   Edge concentrators, with nested cards (card -> sub-slot -> module):
--     * Cisco ASR 9006: 2 RSP slots + 4 line card slots (3 filled);
--       MOD400 modular line card with 2 bays: 20 x 10GE MPA + 2 x 100GE MPA
--     * Juniper MX480: 6 line card slots (4 filled);
--       MPC with 2 MIC slots: 10 x 10GE MIC + 1 x 100GE MIC
-- Customers and services
--   90,000 B2C customers with VDSL2 internet on copper lines
--   300 B2B customers with internet or VPN on edge 10GE ports
--   Statuses: mostly ACTIVE, some DISCONNECTED (with history), some PENDING
--   (open orders with reserved ports)
-- =====================================================================
set serveroutput on

-- ---------------------------------------------------------------------
-- Step 1: network hardware
-- ---------------------------------------------------------------------
declare
  c_sites   constant pls_integer := 50;
  g_serial  pls_integer := 0;
  v_site    varchar2(20);
  v_dev     number;
  v_slot    number;
  v_card    number;
  v_sub     number;
  v_module  number;

  -- Huawei MA5600T service slots: 1-8 and 11-18 (9 and 10 are control boards)
  type t_numbers is table of pls_integer;
  c_huawei_service_slots constant t_numbers :=
    t_numbers(1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 16, 17, 18);

  function new_device (p_host varchar2, p_role varchar2, p_vendor varchar2,
                       p_model varchar2, p_site varchar2) return number is
    v_id number;
  begin
    insert into device (hostname, device_role, vendor, model, site_code)
    values (p_host, p_role, p_vendor, p_model, p_site)
    returning device_id into v_id;
    return v_id;
  end;

  -- A slot on a device (p_parent_card NULL) or a sub-slot on a card (p_device NULL)
  function new_slot (p_device number, p_parent_card number, p_number number) return number is
    v_id number;
  begin
    insert into slot (device_id, parent_card_id, slot_number)
    values (p_device, p_parent_card, p_number)
    returning slot_id into v_id;
    return v_id;
  end;

  function new_card (p_slot number, p_type varchar2, p_model varchar2) return number is
    v_id number;
  begin
    g_serial := g_serial + 1;
    insert into card (slot_id, card_type, model, serial_number, installed_at)
    values (p_slot, p_type, p_model,
            'SN' || lpad(g_serial, 8, '0'),
            -- 2016-01-01 to 2018-12-25: always before the first service (2019-01-01)
            -- A module in a sub-slot gets the install date of its parent card
            nvl((select pc.installed_at
                 from   slot sl
                 join   card pc on pc.card_id = sl.parent_card_id
                 where  sl.slot_id = p_slot),
                date '2016-01-01' + mod(g_serial * 37, 1090)))
    returning card_id into v_id;
    return v_id;
  end;

  procedure new_ports (p_card number, p_count pls_integer, p_type varchar2) is
  begin
    insert into port (card_id, port_number, port_type)
    select p_card, level, p_type from dual connect by level <= p_count;
  end;

begin
  for s in 1 .. c_sites loop
    v_site := 'SITE-' || lpad(s, 3, '0');

    -- Copper access nodes: 2 Alcatel-Lucent + 2 Huawei per site
    for n in 1 .. 4 loop
      if n <= 2 then
        v_dev := new_device('can-' || lower(v_site) || '-0' || n, 'COPPER_ACCESS_NODE',
                            'Alcatel-Lucent', '7302 ISAM FD', v_site);
        -- NT slots 1-2 (NT-A / NT-B on the real shelf): control cards with uplinks
        for sl in 1 .. 2 loop
          v_slot := new_slot(v_dev, null, sl);
          v_card := new_card(v_slot, 'CONTROLLER', 'NT control card 4x1GE');
          new_ports(v_card, 4, '1GE');
        end loop;
        -- LT slots 3-20: create all 18 slots, fill the first 12
        for sl in 3 .. 20 loop
          v_slot := new_slot(v_dev, null, sl);
          if sl <= 14 then
            v_card := new_card(v_slot, 'LINE_CARD', '48-port VDSL2 line card');
            new_ports(v_card, 48, 'VDSL2');
          end if;
        end loop;
      else
        v_dev := new_device('can-' || lower(v_site) || '-0' || n, 'COPPER_ACCESS_NODE',
                            'Huawei', 'MA5600T', v_site);
        -- Control board slots 9-10 with uplinks
        for sl in 9 .. 10 loop
          v_slot := new_slot(v_dev, null, sl);
          v_card := new_card(v_slot, 'CONTROLLER', 'SCUN control board 4x1GE');
          new_ports(v_card, 4, '1GE');
        end loop;
        -- Service slots: create all 16, fill the first 12
        for i in 1 .. c_huawei_service_slots.count loop
          v_slot := new_slot(v_dev, null, c_huawei_service_slots(i));
          if i <= 12 then
            v_card := new_card(v_slot, 'LINE_CARD', 'VDSL2 board 64 lines');
            new_ports(v_card, 64, 'VDSL2');
          end if;
        end loop;
      end if;
    end loop;

    -- Edge concentrator: Cisco on odd sites, Juniper on even sites
    if mod(s, 2) = 1 then
      v_dev := new_device('edge-' || lower(v_site) || '-01', 'EDGE_CONCENTRATOR',
                          'Cisco', 'ASR 9006', v_site);
      -- RSP slots (numbered 10-11 here; RSP0/RSP1 on the real chassis)
      for sl in 10 .. 11 loop
        v_slot := new_slot(v_dev, null, sl);
        v_card := new_card(v_slot, 'CONTROLLER', 'Route switch processor');
      end loop;
      -- Line card slots 0-3: fill 0-2 with a modular line card + 2 MPAs
      for sl in 0 .. 3 loop
        v_slot := new_slot(v_dev, null, sl);
        if sl <= 2 then
          v_card := new_card(v_slot, 'LINE_CARD', 'A9K-MOD400 modular line card');
          v_sub    := new_slot(null, v_card, 0);                       -- bay 0
          v_module := new_card(v_sub, 'MODULE', 'A9K-MPA-20X10GE');
          new_ports(v_module, 20, '10GE');
          v_sub    := new_slot(null, v_card, 1);                       -- bay 1
          v_module := new_card(v_sub, 'MODULE', 'A9K-MPA-2X100GE');
          new_ports(v_module, 2, '100GE');
        end if;
      end loop;
    else
      v_dev := new_device('edge-' || lower(v_site) || '-01', 'EDGE_CONCENTRATOR',
                          'Juniper', 'MX480', v_site);
      -- Switch control boards (numbered 10-11 here)
      for sl in 10 .. 11 loop
        v_slot := new_slot(v_dev, null, sl);
        v_card := new_card(v_slot, 'CONTROLLER', 'Switch control board');
      end loop;
      -- Line card slots 0-5: fill 0-3 with an MPC + 2 MICs
      for sl in 0 .. 5 loop
        v_slot := new_slot(v_dev, null, sl);
        if sl <= 3 then
          v_card := new_card(v_slot, 'LINE_CARD', 'MPC modular port concentrator');
          v_sub    := new_slot(null, v_card, 0);                       -- MIC slot 0
          v_module := new_card(v_sub, 'MODULE', 'MIC 10x10GE');
          new_ports(v_module, 10, '10GE');
          v_sub    := new_slot(null, v_card, 1);                       -- MIC slot 1
          v_module := new_card(v_sub, 'MODULE', 'MIC 1x100GE');
          new_ports(v_module, 1, '100GE');
        end if;
      end loop;
    end if;
  end loop;

  commit;
  dbms_output.put_line('Network hardware created: ' || g_serial || ' cards');
end;
/

-- ---------------------------------------------------------------------
-- Step 2: customers (90,000 B2C + 300 B2B)
--   Customer numbers look like the source system's: CA.000.001.000 and up
-- ---------------------------------------------------------------------
insert into customer (customer_id, name, customer_type)
select 'CA.' || to_char(999 + n, 'fm000g000g000', 'nls_numeric_characters='',.'''),
       case when n <= 90000 then 'Residential customer ' || n
            else 'Business customer ' || (n - 90000) end,
       case when n <= 90000 then 'B2C' else 'B2B' end
from  (select (a.n - 1) * 300 + b.n as n
       from  (select level as n from dual connect by level <= 301) a
       cross join (select level as n from dual connect by level <= 300) b);
commit;

-- ---------------------------------------------------------------------
-- Step 3: one service per customer
--   n is the customer's position: 1 for CA.000.001.000
--   B2C: INTERNET 50/100/300 Mbps; every 20th DISCONNECTED, every 100th (+1) PENDING
--   B2B: INTERNET or VPN 1/10 Gbps; every 10th PENDING
-- ---------------------------------------------------------------------
insert into service (customer_id, service_type, bandwidth_mbps, status, activated_at)
select customer_id, service_type, bandwidth_mbps, status,
       case status
         when 'PENDING'      then null
         when 'DISCONNECTED' then date '2019-01-01' + mod(ora_hash(n), 1500)
         else                     date '2019-01-01' + mod(ora_hash(n), 2880)
       end
from (
  select customer_id, n,
         case when customer_type = 'B2C'      then 'INTERNET'
              when mod(n, 3) = 0    then 'INTERNET'
              else 'VPN' end                                    as service_type,
         case when customer_type = 'B2C'
              then case mod(n, 3) when 0 then 50 when 1 then 100 else 300 end
              else case mod(n, 2) when 0 then 1000 else 10000 end
         end                                                    as bandwidth_mbps,
         case when customer_type = 'B2C' and mod(n, 20)  = 0 then 'DISCONNECTED'
              when customer_type = 'B2C' and mod(n, 100) = 1 then 'PENDING'
              when customer_type = 'B2B' and mod(n, 10)  = 0 then 'PENDING'
              else 'ACTIVE' end                                 as status
  from  (select customer_id, customer_type,
                to_number(replace(substr(customer_id, 4), '.')) - 999 as n
         from   customer)
)
order  by n;
commit;

-- ---------------------------------------------------------------------
-- Step 4: a helper "plan" table: which port each service gets
--   B2C services -> VDSL2 copper lines; B2B services -> 10GE ports on edge modules
--   Ports are spread across devices with ORA_HASH (deterministic "shuffle").
--   ACTIVE services first, then PENDING (reserved), then DISCONNECTED
--   (they used a port in the past; that port is FREE again now).
-- ---------------------------------------------------------------------
begin
  execute immediate 'drop table gen_plan purge';
exception
  when others then null;   -- table did not exist
end;
/

create table gen_plan as
with svc as (
  select s.service_id, s.status, s.activated_at,
         case c.customer_type when 'B2C' then 'COPPER' else 'EDGE' end as port_pool,
         row_number() over (
           partition by c.customer_type
           order by case s.status when 'ACTIVE' then 1 when 'PENDING' then 2 else 3 end,
                    s.service_id) as rn
  from   service s
  join   customer c on c.customer_id = s.customer_id
),
prt as (
  select p.port_id,
         case when p.port_type = 'VDSL2' then 'COPPER' else 'EDGE' end as port_pool,
         row_number() over (
           partition by case when p.port_type = 'VDSL2' then 'COPPER' else 'EDGE' end
           order by ora_hash(p.port_id), p.port_id) as rn
  from   port p
  join   card c on c.card_id = p.card_id
  where  p.port_type = 'VDSL2'
     or (p.port_type = '10GE' and c.card_type = 'MODULE')   -- edge access ports, not CAN uplinks
)
select svc.service_id, svc.status, svc.activated_at, prt.port_id
from   svc
join   prt on prt.port_pool = svc.port_pool and prt.rn = svc.rn;

-- ---------------------------------------------------------------------
-- Step 5: port assignments (current and history)
-- ---------------------------------------------------------------------
insert into service_port (service_id, port_id, assigned_from, assigned_to)
select service_id, port_id, activated_at,
       case when status = 'DISCONNECTED'
            then activated_at + 300 + mod(service_id, 600)   -- released between 2019 and 2025
       end
from   gen_plan
where  status in ('ACTIVE', 'DISCONNECTED');

-- Port status follows the plan
update port p set p.status = 'IN_USE'
where  p.port_id in (select port_id from gen_plan where status = 'ACTIVE');

update port p set p.status = 'RESERVED'
where  p.port_id in (select port_id from gen_plan where status = 'PENDING');

-- A few broken ports among the free ones
update port set status = 'FAULTY'
where  status = 'FREE' and mod(port_id, 200) = 7;
commit;

-- ---------------------------------------------------------------------
-- Step 6: resource orders and order items
--   NEW order for every service (COMPLETED, or IN_PROGRESS for PENDING)
--   DISCONNECT order for every DISCONNECTED service
--   Order numbers look like the source system's: RO.010.000.000 and up, oldest first
-- ---------------------------------------------------------------------
insert into resource_order (order_id, customer_id, service_id, order_type, status, created_at, completed_at)
select 'RO.' || to_char(9999999 + row_number() over (order by created_at, service_id),
                        'fm000g000g000', 'nls_numeric_characters='',.'''),
       customer_id, service_id, order_type, status, created_at, completed_at
from (
  select s.customer_id, s.service_id, 'NEW' as order_type,
         case when g.status = 'PENDING' then 'IN_PROGRESS' else 'COMPLETED' end as status,
         case when g.status = 'PENDING'
              then cast(date '2026-12-01' + mod(s.service_id, 20) as timestamp)
              else cast(g.activated_at - 3 as timestamp)
         end as created_at,
         case when g.status = 'PENDING' then null
              else cast(g.activated_at as timestamp)
         end as completed_at
  from   gen_plan g
  join   service s on s.service_id = g.service_id
  union all
  select s.customer_id, s.service_id, 'DISCONNECT', 'COMPLETED',
         cast(sp.assigned_to - 2 as timestamp),
         cast(sp.assigned_to as timestamp)
  from   service_port sp
  join   service s on s.service_id = sp.service_id
  where  sp.assigned_to is not null
);

-- Items: NEW -> ASSIGN (DONE) or RESERVE (PENDING); DISCONNECT -> RELEASE (DONE)
insert into order_item (order_id, port_id, action, status)
select o.order_id, g.port_id,
       case when o.order_type = 'DISCONNECT' then 'RELEASE'
            when g.status = 'PENDING'        then 'RESERVE'
            else 'ASSIGN' end,
       case when g.status = 'PENDING' and o.order_type = 'NEW' then 'PENDING'
            else 'DONE' end
from   resource_order o
join   gen_plan g on g.service_id = o.service_id;
commit;

drop table gen_plan purge;

-- ---------------------------------------------------------------------
-- Step 7: optimizer statistics
-- ---------------------------------------------------------------------
begin
  dbms_stats.gather_schema_stats(user);
end;
/

-- ---------------------------------------------------------------------
-- Summary
-- ---------------------------------------------------------------------
select 'device' as table_name, count(*) as row_count from device
union all select 'slot',           count(*) from slot
union all select 'card',           count(*) from card
union all select 'port',           count(*) from port
union all select 'customer',       count(*) from customer
union all select 'service',        count(*) from service
union all select 'service_port',   count(*) from service_port
union all select 'resource_order', count(*) from resource_order
union all select 'order_item',     count(*) from order_item;

-- Port usage by device type and port type
select d.device_role, p.port_type, p.status, count(*) as ports
from   port p
join   card c on c.card_id = p.card_id
join   slot s on s.slot_id = c.slot_id
left join card pc on pc.card_id = s.parent_card_id          -- module on a parent card
left join slot ps on ps.slot_id = pc.slot_id
join   device d on d.device_id = nvl(s.device_id, ps.device_id)
group  by d.device_role, p.port_type, p.status
order  by d.device_role, p.port_type, p.status;

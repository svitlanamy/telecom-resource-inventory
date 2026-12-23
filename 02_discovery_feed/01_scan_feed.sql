-- =====================================================================
-- 02_discovery_feed/01_scan_feed.sql
-- Creates one small daily network scan and loads it into staging tables.
-- Run after 00_setup and 01_migration. Re-runnable: truncates staging first.
--
-- The scan covers four devices:
--   edge-site-002-01   answered
--   edge-site-018-01   answered
--   edge-site-001-02   answered, new in the network
--   edge-site-004-01   did not answer
--
-- The scan is first written as if nothing had changed (step 1).
-- Step 2 then adds the changes, one example for each rule.
-- =====================================================================
set serveroutput on

-- ---------------------------------------------------------------------
-- Staging tables: created once, truncated before every load
-- ---------------------------------------------------------------------
declare
  procedure prepare (p_table varchar2, p_columns varchar2) is
    v_count pls_integer;
  begin
    select count(*) into v_count from user_tables where table_name = upper(p_table);
    if v_count = 0 then
      execute immediate 'create table ' || p_table || ' (' || p_columns || ')';
    else
      execute immediate 'truncate table ' || p_table;
    end if;
  end;
begin
  prepare('scan_device_stg',
          'scanned_at timestamp not null, hostname varchar2(100), site varchar2(30),
           vendor varchar2(50), device_model varchar2(100), device_type varchar2(30),
           answered varchar2(1)');
  prepare('scan_card_stg',
          'scanned_at timestamp not null, hostname varchar2(100), slot_path varchar2(20),
           card_type varchar2(30), card_model varchar2(100), serial_number varchar2(50)');
  prepare('scan_port_stg',
          'scanned_at timestamp not null, hostname varchar2(100), slot_path varchar2(20),
           port_number varchar2(10), port_type varchar2(20), link_state varchar2(20)');
end;
/

-- ---------------------------------------------------------------------
-- Step 1: the scan as if nothing had changed
-- link_state is what the scan sees: up = in use, down = not in use, fault = broken
-- ---------------------------------------------------------------------
declare
  c_time constant timestamp := timestamp '2026-12-22 02:00:00';
  v_host varchar2(100);

  procedure add_device (p_host varchar2, p_site varchar2, p_answered varchar2) is
  begin
    v_host := upper(p_host);   -- the scanner reports hostnames in upper case
    insert into scan_device_stg
    values (c_time, v_host, p_site, 'Juniper Networks', 'MX480', 'PE', p_answered);
  end;

  procedure add_card (p_path varchar2, p_type varchar2, p_model varchar2, p_serial varchar2) is
  begin
    insert into scan_card_stg values (c_time, v_host, p_path, p_type, p_model, p_serial);
  end;

  -- p_up: port numbers with an active link, such as '1,3'
  procedure add_ports (p_path varchar2, p_count pls_integer, p_type varchar2, p_up varchar2 default null) is
  begin
    insert into scan_port_stg
    select c_time, v_host, p_path, to_char(level), p_type,
           case when instr(',' || p_up || ',', ',' || level || ',') > 0 then 'up' else 'down' end
    from   dual connect by level <= p_count;
  end;

  -- One line card with its two modules: 10 x 10GE and 1 x 100GE
  procedure add_line_card (p_slot pls_integer, p_serial pls_integer, p_up varchar2 default null) is
    function sn (p_offset pls_integer) return varchar2 is
    begin
      return 'SN' || lpad(p_serial + p_offset, 8, '0');
    end;
  begin
    add_card(p_slot,         'LINE_CARD', 'MPC modular port concentrator', sn(0));
    add_card(p_slot || '/0', 'MODULE',    'MIC 10x10GE',                   sn(1));
    add_ports(p_slot || '/0', 10, '10GE', p_up);
    add_card(p_slot || '/1', 'MODULE',    'MIC 1x100GE',                   sn(2));
    add_ports(p_slot || '/1', 1, '100GE');
  end;
begin
  add_device('edge-site-002-01', 'SITE-002', 'Y');
  add_card('10', 'CONTROLLER', 'Switch control board', 'SN00000124');
  add_card('11', 'CONTROLLER', 'Switch control board', 'SN00000125');
  add_line_card(0, 126, '1,3');
  add_line_card(1, 129);
  add_line_card(2, 132, '6');
  add_line_card(3, 135, '5,6');

  add_device('edge-site-018-01', 'SITE-018', 'Y');
  add_card('10', 'CONTROLLER', 'Switch control board', 'SN00001220');
  add_card('11', 'CONTROLLER', 'Switch control board', 'SN00001221');
  add_line_card(0, 1222, '7');
  add_line_card(1, 1225, '6');
  add_line_card(2, 1228, '2,6,9,10');
  add_line_card(3, 1231, '2');
  -- port 1/0/2 is already broken in the inventory
  update scan_port_stg set link_state = 'fault'
  where  hostname = v_host and slot_path = '1/0' and port_number = '2';
end;
/

-- ---------------------------------------------------------------------
-- Step 2: the changes
-- ---------------------------------------------------------------------

-- 1. A device did not answer: change nothing, report it
insert into scan_device_stg
values (timestamp '2026-12-22 02:00:00', 'EDGE-SITE-004-01', 'SITE-004', 'Juniper Networks', 'MX480', 'PE', 'N');

-- 2. A new device, with new cards and ports
insert into scan_device_stg
values (timestamp '2026-12-22 02:00:00', 'EDGE-SITE-001-02', 'SITE-001', 'Juniper Networks', 'MX480', 'PE', 'Y');
insert into scan_card_stg
values (timestamp '2026-12-22 02:00:00', 'EDGE-SITE-001-02', '10', 'CONTROLLER', 'Switch control board', 'SN90000002');
insert into scan_card_stg
values (timestamp '2026-12-22 02:00:00', 'EDGE-SITE-001-02', '0', 'LINE_CARD', 'MPC modular port concentrator', 'SN90000003');
insert into scan_card_stg
values (timestamp '2026-12-22 02:00:00', 'EDGE-SITE-001-02', '0/0', 'MODULE', 'MIC 10x10GE', 'SN90000004');
insert into scan_port_stg
select timestamp '2026-12-22 02:00:00', 'EDGE-SITE-001-02', '0/0', to_char(level), '10GE', 'down'
from   dual connect by level <= 10;

-- 3. A card was removed, and no customer uses it: mark it DECOMMISSIONED
delete from scan_card_stg where serial_number = 'SN00000131';
delete from scan_port_stg where hostname = 'EDGE-SITE-002-01' and slot_path = '1/1';

-- 4. A card is missing, but port 6 on it has an active service: report it
delete from scan_card_stg where serial_number = 'SN00000133';
delete from scan_port_stg where hostname = 'EDGE-SITE-002-01' and slot_path = '2/0';

-- 5. A card was swapped: new serial number in the same place
update scan_card_stg set serial_number = 'SN90000001' where serial_number = 'SN00000130';

-- 6. A card was moved: same serial number, now in the new device
update scan_card_stg set hostname = 'EDGE-SITE-001-02', slot_path = '0/1' where serial_number = 'SN00001233';
update scan_port_stg set hostname = 'EDGE-SITE-001-02', slot_path = '0/1'
where  hostname = 'EDGE-SITE-018-01' and slot_path = '3/1';

-- 7. A free port broke: FREE -> FAULTY
update scan_port_stg set link_state = 'fault'
where  hostname = 'EDGE-SITE-002-01' and slot_path = '0/0' and port_number = '9';

-- 8. A broken port was repaired: FAULTY -> FREE
update scan_port_stg set link_state = 'down'
where  hostname = 'EDGE-SITE-018-01' and slot_path = '1/0' and port_number = '2';

-- 9. A port with an active service broke: report it
update scan_port_stg set link_state = 'fault'
where  hostname = 'EDGE-SITE-002-01' and slot_path = '3/0' and port_number = '5';

-- 10. A port is FREE in the inventory, but its link is up: report it
update scan_port_stg set link_state = 'up'
where  hostname = 'EDGE-SITE-018-01' and slot_path = '3/0' and port_number = '8';

-- 11. A port was scanned twice: the newest row wins, so nothing changes
insert into scan_port_stg
values (timestamp '2026-12-22 01:00:00', 'EDGE-SITE-018-01', '2/0', '2', '10GE', 'down');

-- 12. A link state nobody knows: rejected into an error table
update scan_port_stg set link_state = '???'
where  hostname = 'EDGE-SITE-018-01' and slot_path = '0/0' and port_number = '4';

commit;

-- Quick check: expected 4 devices, 29 cards, 88 ports
select 'scan_device_stg' as table_name, count(*) as row_count from scan_device_stg
union all
select 'scan_card_stg', count(*) from scan_card_stg
union all
select 'scan_port_stg', count(*) from scan_port_stg;

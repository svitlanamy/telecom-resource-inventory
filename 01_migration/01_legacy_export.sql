-- =====================================================================
-- 01_migration/01_legacy_export.sql
-- Creates a LEGACY inventory export to migrate: 10 sites (SITE-101..110)
-- from an acquired network, delivered as two flat text files:
--   * legacy_card_stg: one row per card, with its device and slot path
--   * legacy_port_stg: one row per port
-- Everything is text, and the data has real-world problems on purpose.
-- Run after 00_setup. Re-runnable.
--
-- Data problems built in:
--   * vendor spellings:    ALU, Alcatel Lucent, HUAWEI, Cisco Systems, ...
--   * status codes:        IS, In Service, FLT / free, idle, used, busy, res
--   * port types:          VDSL, vdsl2, GE, 10G, XGE, 100G, ...
--   * slot path formats:   2/1, 2.1, 2-1 for a module in sub-slot 1 of slot 2
--   * hostnames in upper case with extra spaces
--   * duplicate port rows: a newer extract with a changed status
--   * a vendor typo ('Junpier') that cannot be mapped -> device rejected
--   * a duplicate card serial number                  -> card rejected
--   * ports exported for a slot that has no card      -> ports rejected
-- =====================================================================
set serveroutput on

begin
  for t in (select table_name from user_tables
            where table_name in ('LEGACY_CARD_STG', 'LEGACY_PORT_STG', 'DICT_MAP_SRC_TARGET_VALUE')) loop
    execute immediate 'drop table ' || t.table_name || ' purge';
  end loop;
end;
/

create table legacy_card_stg (
  extract_id     number        not null,
  extracted_at   timestamp     not null,
  site           varchar2(30),
  hostname       varchar2(100),
  vendor         varchar2(50),
  device_model   varchar2(100),
  device_type    varchar2(30),    -- legacy names: DSLAM, MSAN, BNG, PE
  slot_path      varchar2(20),    -- '5' = slot 5; '2/1' = sub-slot 1 of the card in slot 2
  card_type      varchar2(30),
  card_model     varchar2(100),
  serial_number  varchar2(50),
  card_status    varchar2(20)
);

create table legacy_port_stg (
  extract_id     number        not null,
  extracted_at   timestamp     not null,
  hostname       varchar2(100),
  slot_path      varchar2(20),
  port_number    varchar2(10),    -- text in the export, sometimes 'P12'
  port_type      varchar2(20),
  port_status    varchar2(20)
);

-- ---------------------------------------------------------------------
-- Mapping table: legacy text values -> target values
-- (source_value is stored in upper case; the migration compares UPPER(TRIM(x)))
-- ---------------------------------------------------------------------
create table dict_map_src_target_value (
  domain        varchar2(30) not null,
  source_value  varchar2(50) not null,
  target_value  varchar2(50) not null,
  constraint pk_dict_map_src_target_value primary key (domain, source_value)
);

insert into dict_map_src_target_value
select 'VENDOR', 'ALU',                 'Alcatel-Lucent' from dual union all
select 'VENDOR', 'ALCATEL LUCENT',      'Alcatel-Lucent' from dual union all
select 'VENDOR', 'ALCATEL-LUCENT',      'Alcatel-Lucent' from dual union all
select 'VENDOR', 'HUAWEI',              'Huawei'         from dual union all
select 'VENDOR', 'HUAWEI TECHNOLOGIES', 'Huawei'         from dual union all
select 'VENDOR', 'CISCO',               'Cisco'          from dual union all
select 'VENDOR', 'CISCO SYSTEMS',       'Cisco'          from dual union all
select 'VENDOR', 'JUNIPER',             'Juniper'        from dual union all
select 'VENDOR', 'JUNIPER NETWORKS',    'Juniper'        from dual union all
select 'DEVICE_ROLE', 'DSLAM', 'CAN'                     from dual union all
select 'DEVICE_ROLE', 'MSAN',  'CAN'                     from dual union all
select 'DEVICE_ROLE', 'BNG',   'EC'                      from dual union all
select 'DEVICE_ROLE', 'PE',    'EC'                      from dual union all
select 'CARD_STATUS', 'IS',          'Installed'         from dual union all
select 'CARD_STATUS', 'IN SERVICE',  'Installed'         from dual union all
select 'CARD_STATUS', 'IN-SERVICE',  'Installed'         from dual union all
select 'CARD_STATUS', 'FLT',         'Faulty'            from dual union all
select 'PORT_STATUS', 'FREE',  'Free'                    from dual union all
select 'PORT_STATUS', 'IDLE',  'Free'                    from dual union all
select 'PORT_STATUS', 'USED',  'In-Service'              from dual union all
select 'PORT_STATUS', 'BUSY',  'In-Service'              from dual union all
select 'PORT_STATUS', 'RES',   'Reserved'                from dual union all
select 'PORT_STATUS', 'FLT',   'Faulty'                  from dual union all
select 'PORT_TYPE', 'VDSL',    'VDSL2'                   from dual union all
select 'PORT_TYPE', 'VDSL2',   'VDSL2'                   from dual union all
select 'PORT_TYPE', 'VDSL-2',  'VDSL2'                   from dual union all
select 'PORT_TYPE', 'GE',      '1GE'                     from dual union all
select 'PORT_TYPE', '1G',      '1GE'                     from dual union all
select 'PORT_TYPE', '10G',     '10GE'                    from dual union all
select 'PORT_TYPE', '10GE',    '10GE'                    from dual union all
select 'PORT_TYPE', 'XGE',     '10GE'                    from dual union all
select 'PORT_TYPE', '100G',    '100GE'                   from dual union all
select 'PORT_TYPE', '100GE',   '100GE'                   from dual;
commit;

-- ---------------------------------------------------------------------
-- Generate the export
-- ---------------------------------------------------------------------
declare
  g_serial   pls_integer := 0;
  g_port_seq pls_integer := 0;
  v_site     varchar2(20);
  v_host     varchar2(100);
  v_vendor   varchar2(50);
  c_ts1      constant timestamp := timestamp '2026-11-30 22:00:00';
  c_ts2      constant timestamp := timestamp '2026-12-01 06:00:00';

  type t_numbers is table of pls_integer;
  c_huawei_service_slots constant t_numbers :=
    t_numbers(1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 16, 17, 18);

  -- Nested path in one of three legacy formats: 2/1, 2.1 or 2-1
  function nested_path (p_slot pls_integer, p_sub pls_integer) return varchar2 is
  begin
    return p_slot || case mod(p_slot, 3) when 0 then '/' when 1 then '.' else '-' end || p_sub;
  end;

  procedure add_card (p_dev_model varchar2, p_dev_type varchar2, p_path varchar2,
                      p_card_type varchar2, p_card_model varchar2,
                      p_serial varchar2 default null) is
  begin
    g_serial := g_serial + 1;
    insert into legacy_card_stg
      (extract_id, extracted_at, site, hostname, vendor, device_model, device_type,
       slot_path, card_type, card_model, serial_number, card_status)
    values
      (1, c_ts1, v_site, v_host, v_vendor, p_dev_model, p_dev_type,
       p_path, p_card_type, p_card_model,
       nvl(p_serial, 'LG' || lpad(g_serial, 8, '0')),
       case when mod(g_serial, 50) = 0 then 'FLT'
            else case mod(g_serial, 3) when 0 then 'IS' when 1 then 'In Service' else 'in-service' end
       end);
  end;

  -- Ports in mixed text formats; about 1 in 97 ports also appears in a newer extract
  procedure add_ports (p_path varchar2, p_count pls_integer, p_kind varchar2) is
    v_type   varchar2(20);
    v_status varchar2(20);
    v_bucket pls_integer;   -- 0-99, decides the port status
  begin
    for i in 1 .. p_count loop
      g_port_seq := g_port_seq + 1;
      v_type := case p_kind
                  when 'VDSL2' then case mod(i, 3) when 0 then 'VDSL' when 1 then 'vdsl2' else 'VDSL-2' end
                  when '1GE'   then case mod(i, 2) when 0 then 'GE'   else '1G' end
                  when '10GE'  then case mod(i, 3) when 0 then '10G'  when 1 then '10GE' else 'XGE' end
                  else              case mod(i, 2) when 0 then '100G' else '100GE' end
                end;
      -- ORA_HASH works only in SQL, not directly in PL/SQL
      select mod(ora_hash(g_port_seq), 100) into v_bucket from dual;
      v_status := case
                    when v_bucket < 55 then case mod(i, 2) when 0 then 'used' else 'BUSY' end
                    when v_bucket < 57 then 'res'
                    when v_bucket < 58 then 'flt'
                    else case mod(i, 2) when 0 then 'free' else 'Idle' end
                  end;
      insert into legacy_port_stg (extract_id, extracted_at, hostname, slot_path, port_number, port_type, port_status)
      values (1, c_ts1, v_host, p_path,
              case when mod(i, 10) = 0 then 'P' || i else to_char(i) end,
              v_type, v_status);
      if mod(g_port_seq, 97) = 0 then   -- newer extract: the port changed status
        insert into legacy_port_stg (extract_id, extracted_at, hostname, slot_path, port_number, port_type, port_status)
        values (2, c_ts2, v_host, p_path, to_char(i), v_type,
                case when v_status in ('used', 'BUSY') then 'free' else 'used' end);
      end if;
    end loop;
  end;

begin
  for s in 101 .. 110 loop
    v_site := 'SITE-' || s;

    -- Two Alcatel-Lucent DSLAMs
    for n in 1 .. 2 loop
      v_host   := '  CAN-S' || s || '-0' || n || ' ';
      v_vendor := case mod(s + n, 3) when 0 then 'ALU' when 1 then 'Alcatel Lucent' else 'Alcatel-Lucent' end;
      for sl in 1 .. 2 loop
        add_card('7302 ISAM FD', 'DSLAM', to_char(sl), 'CONTROLLER', 'NT control card 4x1GE');
        add_ports(to_char(sl), 4, '1GE');
      end loop;
      for sl in 3 .. 14 loop
        add_card('7302 ISAM FD', 'DSLAM', to_char(sl), 'LINE_CARD', '48-port VDSL2 line card');
        add_ports(to_char(sl), 48, 'VDSL2');
      end loop;
      -- Problem: ports exported for slot 20, where no card is installed
      if s = 105 and n = 1 then
        add_ports('20', 48, 'VDSL2');
      end if;
    end loop;

    -- Two Huawei MSANs
    for n in 3 .. 4 loop
      v_host   := 'CAN-S' || s || '-0' || n;
      v_vendor := case mod(s, 2) when 0 then 'HUAWEI' else 'Huawei Technologies' end;
      for sl in 9 .. 10 loop
        add_card('MA5600T', 'MSAN', to_char(sl), 'CONTROLLER', 'SCUN control board 4x1GE');
        add_ports(to_char(sl), 4, '1GE');
      end loop;
      for i in 1 .. 12 loop
        if s = 103 and n = 3 and i = 5 then
          -- Problem: same serial number as the previous card (data entry error)
          add_card('MA5600T', 'MSAN', to_char(c_huawei_service_slots(i)), 'LINE_CARD',
                   'VDSL2 board 64 lines', 'LG' || lpad(g_serial, 8, '0'));
        else
          add_card('MA5600T', 'MSAN', to_char(c_huawei_service_slots(i)), 'LINE_CARD',
                   'VDSL2 board 64 lines');
        end if;
        add_ports(to_char(c_huawei_service_slots(i)), 64, 'VDSL2');
      end loop;
    end loop;

    -- One edge concentrator, with modules in sub-slots
    v_host := 'EDGE-S' || s || '-01';
    if mod(s, 2) = 1 then
      v_vendor := case mod(s, 4) when 1 then 'Cisco Systems' else 'CISCO' end;
      for sl in 10 .. 11 loop
        add_card('ASR 9006', 'BNG', to_char(sl), 'CONTROLLER', 'Route switch processor');
      end loop;
      for sl in 0 .. 2 loop
        add_card('ASR 9006', 'BNG', to_char(sl), 'LINE_CARD', 'A9K-MOD400 modular line card');
        add_card('ASR 9006', 'BNG', nested_path(sl, 0), 'MODULE', 'A9K-MPA-20X10GE');
        add_ports(nested_path(sl, 0), 20, '10GE');
        add_card('ASR 9006', 'BNG', nested_path(sl, 1), 'MODULE', 'A9K-MPA-2X100GE');
        add_ports(nested_path(sl, 1), 2, '100GE');
      end loop;
    else
      -- Problem: vendor typo on one device that has no mapping
      v_vendor := case when s = 108 then 'Junpier' else 'Juniper Networks' end;
      for sl in 10 .. 11 loop
        add_card('MX480', 'PE', to_char(sl), 'CONTROLLER', 'Switch control board');
      end loop;
      for sl in 0 .. 3 loop
        add_card('MX480', 'PE', to_char(sl), 'LINE_CARD', 'MPC modular port concentrator');
        add_card('MX480', 'PE', nested_path(sl, 0), 'MODULE', 'MIC 10x10GE');
        add_ports(nested_path(sl, 0), 10, '10GE');
        add_card('MX480', 'PE', nested_path(sl, 1), 'MODULE', 'MIC 1x100GE');
        add_ports(nested_path(sl, 1), 1, '100GE');
      end loop;
    end if;
  end loop;

  commit;
  dbms_output.put_line('Legacy export created: ' || g_serial || ' card rows, '
                       || g_port_seq || ' ports (plus duplicate rows)');
end;
/

select 'legacy_card_stg' as table_name, count(*) as row_count from legacy_card_stg
union all
select 'legacy_port_stg', count(*) from legacy_port_stg;

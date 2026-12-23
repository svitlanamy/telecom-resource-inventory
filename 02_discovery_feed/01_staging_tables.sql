-- =====================================================================
-- 02_discovery_feed/01_staging_tables.sql
-- Creates the two tables of the daily load. load_scan.py fills them.
-- Run after 00_setup and 01_migration. Re-runnable: a table that exists is
-- kept, so the log still knows which files were loaded.
-- =====================================================================
declare
  procedure create_table (p_table varchar2, p_columns varchar2) is
    v_count pls_integer;
  begin
    select count(*) into v_count from user_tables where table_name = upper(p_table);
    if v_count = 0 then
      execute immediate 'create table ' || p_table || ' (' || p_columns || ')';
    end if;
  end;
begin
  -- One scan file as it arrived; emptied before every file
  create_table('scan_port_stg',
               'scanned_at timestamp not null, hostname varchar2(100), slot_path varchar2(20),
                port_number varchar2(10), port_type varchar2(20), link_state varchar2(20)');

  -- One row per loaded file; the primary key stops a file from loading twice
  create_table('scan_load_log',
               'file_name varchar2(100) constraint pk_scan_load_log primary key,
                loaded_at timestamp default systimestamp not null,
                rows_loaded number not null, ports_changed number not null');
end;
/

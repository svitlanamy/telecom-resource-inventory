-- =====================================================================
-- 02_discovery_feed/03_pkg_discovery.sql
-- Package with the logic of the daily network scan.
--
-- What it shows:
--   * one public procedure; the steps inside the package are private
--   * idempotent merge: only ports that differ are updated, so a second run
--     changes 0 rows
-- Run after 02_scan_views.sql. Re-runnable.
-- Called by load_scan.py, after it has filled scan_port_stg.
-- =====================================================================
create or replace package pkg_discovery as

  -- Updates the inventory from the rows in scan_port_stg and logs the file.
  -- Does not commit: the caller commits, so a file is saved completely or not at all.
  procedure process_port_scan (p_file_name varchar2);

end pkg_discovery;
/

create or replace package body pkg_discovery as

  -- Number of rows in the staging table; an empty file is an error
  function count_staging_rows (p_file_name varchar2) return number is
    v_count number;
  begin
    select count(*) into v_count from scan_port_stg;
    if v_count = 0 then
      raise_application_error(-20001, p_file_name || ' has no rows');
    end if;
    return v_count;
  end count_staging_rows;

  -- Free -> Faulty when a port broke, Faulty -> Free when it works again.
  -- Returns the number of changed ports.
  --   Reserved and In-Service belong to the orders, so the scan never changes them.
  --   An unknown (NULL) new status changes nothing: NULL never passes the <> test.
  --   There is no insert: ports on new cards are not handled yet.
  function merge_port_status return number is
  begin
    merge into port p
    using (
      select c.card_id, v.port_no, v.new_status
      from   v_scan_port v
      join   v_card_location c on  c.hostname  = v.host_norm
                               and c.card_path = v.card_path
      where  v.rn = 1
    ) s
    on (p.card_id = s.card_id and p.port_number = s.port_no)
    when matched then update
      set   p.status = s.new_status
      where p.status in ('Free', 'Faulty')
      and   p.status <> s.new_status;

    return sql%rowcount;
  end merge_port_status;

  -- The primary key of the log refuses a file that was already loaded
  procedure write_log (p_file_name varchar2, p_loaded number, p_changed number) is
    v_loaded_at scan_load_log.loaded_at%type;
  begin
    insert into scan_load_log (file_name, rows_loaded, ports_changed)
    values (p_file_name, p_loaded, p_changed);
  exception
    when dup_val_on_index then
      -- Replace the technical ORA-00001 with a message the admin can read
      select loaded_at into v_loaded_at from scan_load_log where file_name = p_file_name;
      raise_application_error(-20002, 'File ' || p_file_name || ' was already loaded on '
        || to_char(v_loaded_at, 'yyyy-mm-dd hh24:mi') || ' (database time). Nothing was changed.');
  end write_log;

  procedure process_port_scan (p_file_name varchar2) is
    v_loaded  number;
    v_changed number;
  begin
    v_loaded  := count_staging_rows(p_file_name);
    v_changed := merge_port_status;
    write_log(p_file_name, v_loaded, v_changed);
  end process_port_scan;

end pkg_discovery;
/

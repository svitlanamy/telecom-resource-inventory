-- =====================================================================
-- 01_migration/02_migrate_inventory.sql
-- Migrates the legacy export into device -> slot -> card -> port.
--
-- What it shows:
--   * cleansing with a mapping table (vendors, statuses, port types)
--   * parsing slot paths in three formats (2/1, 2.1, 2-1)
--   * de-duplication: newest extract wins
--   * loading a hierarchy in the right order, including nested cards
--   * DML error logging: bad rows go to ERR$_ tables, the load continues
--   * a fixed rule for duplicate serial numbers: the first card by hostname and
--     slot is loaded, later ones are rejected (top-level cards before modules)
-- Run after 01_legacy_export.sql. Re-runnable: removes the previous run first.
-- =====================================================================
SET SERVEROUTPUT ON

-- ---------------------------------------------------------------------
-- Error log tables (created once; Oracle's DBMS_ERRLOG names them ERR$_<table>)
-- ---------------------------------------------------------------------
DECLARE
  PROCEDURE create_log (p_table VARCHAR2) IS
    v_count PLS_INTEGER;
  BEGIN
    SELECT COUNT(*) INTO v_count FROM user_tables WHERE table_name = 'ERR$_' || p_table;
    IF v_count = 0 THEN
      DBMS_ERRLOG.CREATE_ERROR_LOG(dml_table_name => p_table);
    END IF;
  END;
BEGIN
  create_log('DEVICE');
  create_log('SLOT');
  create_log('CARD');
  create_log('PORT');
END;
/

-- ---------------------------------------------------------------------
-- Clean views over the staging tables
--   card_path: '2.1' and '2-1' become '2/1'
--   top_slot / sub_slot: the numbers in the path
--   rn = 1: the newest row for each card position or port
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_legacy_card AS
SELECT x.*,
       ROW_NUMBER() OVER (PARTITION BY x.host_norm, x.card_path
                          ORDER BY x.extracted_at DESC) AS rn
FROM (
  SELECT c.*,
         LOWER(TRIM(c.hostname))                               AS host_norm,
         REGEXP_REPLACE(TRIM(c.slot_path), '[.-]', '/')        AS card_path,
         TO_NUMBER(REGEXP_SUBSTR(c.slot_path, '\d+', 1, 1))    AS top_slot,
         TO_NUMBER(REGEXP_SUBSTR(c.slot_path, '\d+', 1, 2))    AS sub_slot
  FROM   legacy_card_stg c
) x;

CREATE OR REPLACE VIEW v_legacy_port AS
SELECT x.*,
       ROW_NUMBER() OVER (PARTITION BY x.host_norm, x.card_path, x.port_no
                          ORDER BY x.extracted_at DESC) AS rn
FROM (
  SELECT p.*,
         LOWER(TRIM(p.hostname))                               AS host_norm,
         REGEXP_REPLACE(TRIM(p.slot_path), '[.-]', '/')        AS card_path,
         TO_NUMBER(REGEXP_SUBSTR(p.slot_path, '\d+', 1, 1))    AS top_slot,
         TO_NUMBER(REGEXP_SUBSTR(p.slot_path, '\d+', 1, 2))    AS sub_slot,
         TO_NUMBER(REGEXP_SUBSTR(p.port_number, '\d+'))        AS port_no
  FROM   legacy_port_stg p
) x;

-- ---------------------------------------------------------------------
-- Address book for cards: one row per card, with its hostname and path
--   '5'   = the card in slot 5 of the device
--   '1/0' = the module in sub-slot 0 of the card in slot 1
-- (one level of nesting, like the export; 04_hierarchical_queries handles any depth)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_card_location AS
-- cards that sit directly in a device
SELECT c.card_id,
       d.hostname,
       TO_CHAR(s.slot_number) AS card_path
FROM   card c
JOIN   slot s   ON s.slot_id   = c.slot_id
JOIN   device d ON d.device_id = s.device_id
UNION ALL
-- modules in a sub-slot of another card
SELECT c.card_id,
       d.hostname,
       ps.slot_number || '/' || s.slot_number
FROM   card c
JOIN   slot s   ON s.slot_id   = c.slot_id
JOIN   card pc  ON pc.card_id  = s.parent_card_id
JOIN   slot ps  ON ps.slot_id  = pc.slot_id
JOIN   device d ON d.device_id = ps.device_id;

-- ---------------------------------------------------------------------
-- The migration procedure
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE migrate_legacy_inventory AS
  c_tag CONSTANT VARCHAR2(30) := 'LEGACY_MIGRATION';

  PROCEDURE log_step (p_step VARCHAR2) IS
  BEGIN
    DBMS_OUTPUT.PUT_LINE(RPAD(p_step, 28) || SQL%ROWCOUNT || ' rows');
  END;
BEGIN
  -- 0. Remove a previous run (children first), so the script can be re-run
  DELETE FROM port WHERE card_id IN (
    SELECT c.card_id FROM card c JOIN slot s ON s.slot_id = c.slot_id
    WHERE  s.device_id IN (SELECT device_id FROM device
                           WHERE hostname IN (SELECT host_norm FROM v_legacy_card))
    UNION ALL
    SELECT m.card_id FROM card m JOIN slot ss ON ss.slot_id = m.slot_id
    JOIN   card pc ON pc.card_id = ss.parent_card_id
    JOIN   slot s  ON s.slot_id  = pc.slot_id
    WHERE  s.device_id IN (SELECT device_id FROM device
                           WHERE hostname IN (SELECT host_norm FROM v_legacy_card)));
  DELETE FROM card WHERE slot_id IN (
    SELECT ss.slot_id FROM slot ss JOIN card pc ON pc.card_id = ss.parent_card_id
    JOIN   slot s ON s.slot_id = pc.slot_id
    WHERE  s.device_id IN (SELECT device_id FROM device
                           WHERE hostname IN (SELECT host_norm FROM v_legacy_card)));
  DELETE FROM slot WHERE parent_card_id IN (
    SELECT pc.card_id FROM card pc JOIN slot s ON s.slot_id = pc.slot_id
    WHERE  s.device_id IN (SELECT device_id FROM device
                           WHERE hostname IN (SELECT host_norm FROM v_legacy_card)));
  DELETE FROM card WHERE slot_id IN (
    SELECT slot_id FROM slot
    WHERE  device_id IN (SELECT device_id FROM device
                         WHERE hostname IN (SELECT host_norm FROM v_legacy_card)));
  DELETE FROM slot WHERE device_id IN (
    SELECT device_id FROM device WHERE hostname IN (SELECT host_norm FROM v_legacy_card));
  DELETE FROM device WHERE hostname IN (SELECT host_norm FROM v_legacy_card);
  DELETE FROM err$_device WHERE ora_err_tag$ = c_tag;
  DELETE FROM err$_slot   WHERE ora_err_tag$ = c_tag;
  DELETE FROM err$_card   WHERE ora_err_tag$ = c_tag;
  DELETE FROM err$_port   WHERE ora_err_tag$ = c_tag;

  -- 1. Devices: one per hostname; unmapped vendor or role -> NOT NULL error -> logged
  INSERT INTO device (hostname, device_role, vendor, model, site_code)
  SELECT d.host_norm, mr.target_value, mv.target_value, d.device_model, d.site
  FROM  (SELECT DISTINCT host_norm, vendor, device_type, device_model,
                UPPER(TRIM(site)) AS site
         FROM   v_legacy_card
         WHERE  rn = 1) d
  LEFT JOIN map_value mv ON mv.domain = 'VENDOR'      AND mv.source_value = UPPER(TRIM(d.vendor))
  LEFT JOIN map_value mr ON mr.domain = 'DEVICE_ROLE' AND mr.source_value = UPPER(TRIM(d.device_type))
  LOG ERRORS INTO err$_device (c_tag) REJECT LIMIT UNLIMITED;
  log_step('1. devices');

  -- 2. Top-level slots, for every slot that holds a card
  INSERT INTO slot (device_id, slot_number)
  SELECT DISTINCT d.device_id, l.top_slot
  FROM   v_legacy_card l
  JOIN   device d ON d.hostname = l.host_norm
  WHERE  l.rn = 1
  LOG ERRORS INTO err$_slot (c_tag) REJECT LIMIT UNLIMITED;
  log_step('2. top-level slots');

  -- 3. Top-level cards; a missing device (rejected in step 1) leaves slot_id NULL -> logged
  INSERT INTO card (slot_id, card_type, model, serial_number, status)
  SELECT s.slot_id, l.card_type, l.card_model, TRIM(l.serial_number), ms.target_value
  FROM   v_legacy_card l
  LEFT JOIN device d     ON d.hostname = l.host_norm
  LEFT JOIN slot s       ON s.device_id = d.device_id AND s.slot_number = l.top_slot
  LEFT JOIN map_value ms ON ms.domain = 'CARD_STATUS' AND ms.source_value = UPPER(TRIM(l.card_status))
  WHERE  l.rn = 1
  AND    l.sub_slot IS NULL
  ORDER  BY l.host_norm, l.top_slot   -- duplicate serial: the first position wins
  LOG ERRORS INTO err$_card (c_tag) REJECT LIMIT UNLIMITED;
  log_step('3. top-level cards');

  -- 4. Sub-slots on parent cards, for every module in the export
  INSERT INTO slot (parent_card_id, slot_number)
  SELECT DISTINCT pc.card_id, l.sub_slot
  FROM   v_legacy_card l
  JOIN   device d  ON d.hostname = l.host_norm
  JOIN   slot ts   ON ts.device_id = d.device_id AND ts.slot_number = l.top_slot
  JOIN   card pc   ON pc.slot_id = ts.slot_id
  WHERE  l.rn = 1
  AND    l.sub_slot IS NOT NULL
  LOG ERRORS INTO err$_slot (c_tag) REJECT LIMIT UNLIMITED;
  log_step('4. sub-slots');

  -- 5. Modules (cards in sub-slots)
  INSERT INTO card (slot_id, card_type, model, serial_number, status)
  SELECT ss.slot_id, l.card_type, l.card_model, TRIM(l.serial_number), ms.target_value
  FROM   v_legacy_card l
  LEFT JOIN device d     ON d.hostname = l.host_norm
  LEFT JOIN slot ts      ON ts.device_id = d.device_id AND ts.slot_number = l.top_slot
  LEFT JOIN card pc      ON pc.slot_id = ts.slot_id
  LEFT JOIN slot ss      ON ss.parent_card_id = pc.card_id AND ss.slot_number = l.sub_slot
  LEFT JOIN map_value ms ON ms.domain = 'CARD_STATUS' AND ms.source_value = UPPER(TRIM(l.card_status))
  WHERE  l.rn = 1
  AND    l.sub_slot IS NOT NULL
  ORDER  BY l.host_norm, l.top_slot, l.sub_slot   -- same rule as in step 3
  LOG ERRORS INTO err$_card (c_tag) REJECT LIMIT UNLIMITED;
  log_step('5. modules');

  -- 6. Ports: find the card by host + path; no card -> card_id NULL -> logged
  INSERT INTO port (card_id, port_number, port_type, status)
  SELECT CASE WHEN p.sub_slot IS NULL THEN tc.card_id ELSE mc.card_id END,
         p.port_no, mt.target_value, mst.target_value
  FROM   v_legacy_port p
  LEFT JOIN device d      ON d.hostname = p.host_norm
  LEFT JOIN slot ts       ON ts.device_id = d.device_id AND ts.slot_number = p.top_slot
  LEFT JOIN card tc       ON tc.slot_id = ts.slot_id
  LEFT JOIN slot ss       ON ss.parent_card_id = tc.card_id AND ss.slot_number = p.sub_slot
  LEFT JOIN card mc       ON mc.slot_id = ss.slot_id
  LEFT JOIN map_value mt  ON mt.domain  = 'PORT_TYPE'   AND mt.source_value  = UPPER(TRIM(p.port_type))
  LEFT JOIN map_value mst ON mst.domain = 'PORT_STATUS' AND mst.source_value = UPPER(TRIM(p.port_status))
  WHERE  p.rn = 1
  LOG ERRORS INTO err$_port (c_tag) REJECT LIMIT UNLIMITED;
  log_step('6. ports');

  COMMIT;
EXCEPTION
  WHEN OTHERS THEN
    ROLLBACK;
    RAISE;
END migrate_legacy_inventory;
/

-- ---------------------------------------------------------------------
-- Run it
-- ---------------------------------------------------------------------
EXEC migrate_legacy_inventory

-- Refresh optimizer statistics on the staging tables and the loaded tables,
-- because the load changed their row counts
BEGIN
  FOR t IN (SELECT table_name FROM user_tables
            WHERE table_name IN ('LEGACY_CARD_STG', 'LEGACY_PORT_STG', 'MAP_VALUE',
                                 'DEVICE', 'SLOT', 'CARD', 'PORT')) LOOP
    DBMS_STATS.GATHER_TABLE_STATS(USER, t.table_name, no_invalidate => FALSE);
  END LOOP;
END;
/

-- Rejected rows by table and reason
SELECT 'device' AS target, ora_err_mesg$ AS error_message, COUNT(*) AS row_count
FROM   err$_device WHERE ora_err_tag$ = 'LEGACY_MIGRATION' GROUP BY ora_err_mesg$
UNION ALL
SELECT 'card', ora_err_mesg$, COUNT(*)
FROM   err$_card   WHERE ora_err_tag$ = 'LEGACY_MIGRATION' GROUP BY ora_err_mesg$
UNION ALL
SELECT 'port', ora_err_mesg$, COUNT(*)
FROM   err$_port   WHERE ora_err_tag$ = 'LEGACY_MIGRATION' GROUP BY ora_err_mesg$
ORDER  BY target, row_count DESC;

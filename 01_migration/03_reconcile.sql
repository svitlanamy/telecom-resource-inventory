-- =====================================================================
-- 01_migration/03_reconcile.sql
-- Source-to-target reconciliation after the legacy inventory migration.
-- Rule: every source record ends up either in the target or in an error log.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Helper view: every migrated port with its hostname and slot path,
-- in the same format as the export (one level of nesting, like the export;
-- 04_hierarchical_queries handles any depth)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_port_location AS
-- ports on cards that sit directly in a device
SELECT p.port_id,
       d.hostname,
       TO_CHAR(s.slot_number) AS path_norm,
       p.port_number,
       p.port_type,
       p.status
FROM   port p
JOIN   card c   ON c.card_id   = p.card_id
JOIN   slot s   ON s.slot_id   = c.slot_id
JOIN   device d ON d.device_id = s.device_id
UNION ALL
-- ports on modules in a sub-slot of another card
SELECT p.port_id,
       d.hostname,
       ps.slot_number || '/' || s.slot_number,
       p.port_number,
       p.port_type,
       p.status
FROM   port p
JOIN   card c   ON c.card_id   = p.card_id
JOIN   slot s   ON s.slot_id   = c.slot_id
JOIN   card pc  ON pc.card_id  = s.parent_card_id
JOIN   slot ps  ON ps.slot_id  = pc.slot_id
JOIN   device d ON d.device_id = ps.device_id;

-- ---------------------------------------------------------------------
-- 1. Counts: source = loaded + rejected, for devices, cards and ports
-- ---------------------------------------------------------------------
WITH
src_dev AS (SELECT COUNT(DISTINCT host_norm) AS n FROM v_legacy_card),
tgt_dev AS (SELECT COUNT(*) AS n FROM device
            WHERE hostname IN (SELECT host_norm FROM v_legacy_card)),
err_dev AS (SELECT COUNT(*) AS n FROM err$_device WHERE ora_err_tag$ = 'LEGACY_MIGRATION'),
src_card AS (SELECT COUNT(*) AS n FROM v_legacy_card WHERE rn = 1),
tgt_card AS (SELECT COUNT(*) AS n FROM card
             WHERE serial_number IN (SELECT TRIM(serial_number) FROM legacy_card_stg)),
err_card AS (SELECT COUNT(*) AS n FROM err$_card WHERE ora_err_tag$ = 'LEGACY_MIGRATION'),
src_port AS (SELECT COUNT(*) AS n FROM v_legacy_port WHERE rn = 1),
tgt_port AS (SELECT COUNT(*) AS n FROM v_port_location
             WHERE hostname IN (SELECT host_norm FROM v_legacy_port)),
err_port AS (SELECT COUNT(*) AS n FROM err$_port WHERE ora_err_tag$ = 'LEGACY_MIGRATION')
SELECT 'device' AS entity, s.n AS source, t.n AS loaded, e.n AS rejected,
       s.n - t.n - e.n AS difference,
       CASE WHEN s.n = t.n + e.n THEN 'PASS' ELSE 'FAIL' END AS check_result
FROM   src_dev s, tgt_dev t, err_dev e
UNION ALL
SELECT 'card', s.n, t.n, e.n, s.n - t.n - e.n,
       CASE WHEN s.n = t.n + e.n THEN 'PASS' ELSE 'FAIL' END
FROM   src_card s, tgt_card t, err_card e
UNION ALL
SELECT 'port', s.n, t.n, e.n, s.n - t.n - e.n,
       CASE WHEN s.n = t.n + e.n THEN 'PASS' ELSE 'FAIL' END
FROM   src_port s, tgt_port t, err_port e;

-- ---------------------------------------------------------------------
-- 2. Key match: source ports that are not in the target, with the likely reason
--    (expected: only the rejected ones)
-- ---------------------------------------------------------------------
SELECT src.host_norm AS hostname, src.path_norm, COUNT(*) AS missing_ports,
       CASE
         WHEN NOT EXISTS (SELECT 1 FROM device d WHERE d.hostname = src.host_norm)
           THEN 'device rejected'
         WHEN NOT EXISTS (SELECT 1 FROM v_legacy_card c
                          WHERE c.host_norm = src.host_norm AND c.path_norm = src.path_norm)
           THEN 'no card in this slot in the export'
         ELSE 'card rejected'
       END AS likely_reason
FROM  (SELECT host_norm, path_norm, port_no FROM v_legacy_port WHERE rn = 1
       MINUS
       SELECT hostname, path_norm, port_number FROM v_port_location) src
GROUP  BY src.host_norm, src.path_norm
ORDER  BY src.host_norm, src.path_norm;

-- ---------------------------------------------------------------------
-- 3. Content check: mapped type and status must match the newest source row
--    (expected: 0 mismatches)
-- ---------------------------------------------------------------------
SELECT COUNT(*) AS content_mismatches
FROM   v_legacy_port src
JOIN   v_port_location tgt
       ON  tgt.hostname    = src.host_norm
       AND tgt.path_norm   = src.path_norm
       AND tgt.port_number = src.port_no
LEFT JOIN map_value mt  ON mt.domain  = 'PORT_TYPE'   AND mt.source_value  = UPPER(TRIM(src.port_type))
LEFT JOIN map_value mst ON mst.domain = 'PORT_STATUS' AND mst.source_value = UPPER(TRIM(src.port_status))
WHERE  src.rn = 1
AND   (tgt.port_type <> mt.target_value OR tgt.status <> mst.target_value);

-- ---------------------------------------------------------------------
-- 4. Duplicates resolved: ports that appeared twice must carry the newer status
-- ---------------------------------------------------------------------
SELECT COUNT(*) AS duplicate_ports_in_source,
       SUM(CASE WHEN tgt.status = mst.target_value THEN 1 ELSE 0 END) AS loaded_with_newest_status
FROM   v_legacy_port src
JOIN   v_port_location tgt
       ON  tgt.hostname = src.host_norm AND tgt.path_norm = src.path_norm
       AND tgt.port_number = src.port_no
JOIN   map_value mst ON mst.domain = 'PORT_STATUS' AND mst.source_value = UPPER(TRIM(src.port_status))
WHERE  src.rn = 1
AND    src.extract_id = 2;

-- ---------------------------------------------------------------------
-- 5. Checksum over all loaded ports: one number per side
--    (a join, not a correlated EXISTS: EXISTS ran the view once per source port)
-- ---------------------------------------------------------------------
SELECT
  (SELECT SUM(ORA_HASH(src.host_norm || '|' || src.path_norm || '|' || src.port_no
                       || '|' || mt.target_value || '|' || mst.target_value))
   FROM   v_legacy_port src
   JOIN   v_port_location t
          ON  t.hostname    = src.host_norm
          AND t.path_norm   = src.path_norm
          AND t.port_number = src.port_no
   JOIN   map_value mt  ON mt.domain  = 'PORT_TYPE'   AND mt.source_value  = UPPER(TRIM(src.port_type))
   JOIN   map_value mst ON mst.domain = 'PORT_STATUS' AND mst.source_value = UPPER(TRIM(src.port_status))
   WHERE  src.rn = 1)                                             AS source_checksum,
  (SELECT SUM(ORA_HASH(hostname || '|' || path_norm || '|' || port_number
                       || '|' || port_type || '|' || status))
   FROM   v_port_location
   WHERE  hostname IN (SELECT host_norm FROM v_legacy_port))      AS target_checksum
FROM dual;

-- ---------------------------------------------------------------------
-- 6. Rejected rows by reason, for the data owner to fix in the source
-- ---------------------------------------------------------------------
SELECT 'device' AS target, ora_err_mesg$ AS error_message, COUNT(*) AS row_count,
       MIN(hostname) AS example
FROM   err$_device WHERE ora_err_tag$ = 'LEGACY_MIGRATION' GROUP BY ora_err_mesg$
UNION ALL
SELECT 'card', ora_err_mesg$, COUNT(*), MIN(serial_number)
FROM   err$_card   WHERE ora_err_tag$ = 'LEGACY_MIGRATION' GROUP BY ora_err_mesg$
UNION ALL
SELECT 'port', ora_err_mesg$, COUNT(*), MIN(port_number)
FROM   err$_port   WHERE ora_err_tag$ = 'LEGACY_MIGRATION' GROUP BY ora_err_mesg$
ORDER  BY target, row_count DESC;

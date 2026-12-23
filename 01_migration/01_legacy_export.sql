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
SET SERVEROUTPUT ON

BEGIN
  FOR t IN (SELECT table_name FROM user_tables
            WHERE table_name IN ('LEGACY_CARD_STG', 'LEGACY_PORT_STG', 'MAP_VALUE')) LOOP
    EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' PURGE';
  END LOOP;
END;
/

CREATE TABLE legacy_card_stg (
  extract_id     NUMBER        NOT NULL,
  extracted_at   TIMESTAMP     NOT NULL,
  site           VARCHAR2(30),
  hostname       VARCHAR2(100),
  vendor         VARCHAR2(50),
  device_model   VARCHAR2(100),
  device_type    VARCHAR2(30),    -- legacy names: DSLAM, MSAN, BNG, PE
  slot_path      VARCHAR2(20),    -- '5' = slot 5; '2/1' = sub-slot 1 of the card in slot 2
  card_type      VARCHAR2(30),
  card_model     VARCHAR2(100),
  serial_number  VARCHAR2(50),
  card_status    VARCHAR2(20)
);

CREATE TABLE legacy_port_stg (
  extract_id     NUMBER        NOT NULL,
  extracted_at   TIMESTAMP     NOT NULL,
  hostname       VARCHAR2(100),
  slot_path      VARCHAR2(20),
  port_number    VARCHAR2(10),    -- text in the export, sometimes 'P12'
  port_type      VARCHAR2(20),
  port_status    VARCHAR2(20)
);

-- ---------------------------------------------------------------------
-- Mapping table: legacy text values -> target values
-- (source_value is stored in upper case; the migration compares UPPER(TRIM(x)))
-- ---------------------------------------------------------------------
CREATE TABLE map_value (
  domain        VARCHAR2(30) NOT NULL,
  source_value  VARCHAR2(50) NOT NULL,
  target_value  VARCHAR2(50) NOT NULL,
  CONSTRAINT pk_map_value PRIMARY KEY (domain, source_value)
);

INSERT INTO map_value
SELECT 'VENDOR', 'ALU',                 'Alcatel-Lucent' FROM dual UNION ALL
SELECT 'VENDOR', 'ALCATEL LUCENT',      'Alcatel-Lucent' FROM dual UNION ALL
SELECT 'VENDOR', 'ALCATEL-LUCENT',      'Alcatel-Lucent' FROM dual UNION ALL
SELECT 'VENDOR', 'HUAWEI',              'Huawei'         FROM dual UNION ALL
SELECT 'VENDOR', 'HUAWEI TECHNOLOGIES', 'Huawei'         FROM dual UNION ALL
SELECT 'VENDOR', 'CISCO',               'Cisco'          FROM dual UNION ALL
SELECT 'VENDOR', 'CISCO SYSTEMS',       'Cisco'          FROM dual UNION ALL
SELECT 'VENDOR', 'JUNIPER',             'Juniper'        FROM dual UNION ALL
SELECT 'VENDOR', 'JUNIPER NETWORKS',    'Juniper'        FROM dual UNION ALL
SELECT 'DEVICE_ROLE', 'DSLAM', 'COPPER_ACCESS_NODE'      FROM dual UNION ALL
SELECT 'DEVICE_ROLE', 'MSAN',  'COPPER_ACCESS_NODE'      FROM dual UNION ALL
SELECT 'DEVICE_ROLE', 'BNG',   'EDGE_CONCENTRATOR'       FROM dual UNION ALL
SELECT 'DEVICE_ROLE', 'PE',    'EDGE_CONCENTRATOR'       FROM dual UNION ALL
SELECT 'CARD_STATUS', 'IS',          'IN_SERVICE'        FROM dual UNION ALL
SELECT 'CARD_STATUS', 'IN SERVICE',  'IN_SERVICE'        FROM dual UNION ALL
SELECT 'CARD_STATUS', 'IN-SERVICE',  'IN_SERVICE'        FROM dual UNION ALL
SELECT 'CARD_STATUS', 'FLT',         'FAULTY'            FROM dual UNION ALL
SELECT 'PORT_STATUS', 'FREE',  'FREE'                    FROM dual UNION ALL
SELECT 'PORT_STATUS', 'IDLE',  'FREE'                    FROM dual UNION ALL
SELECT 'PORT_STATUS', 'USED',  'IN_USE'                  FROM dual UNION ALL
SELECT 'PORT_STATUS', 'BUSY',  'IN_USE'                  FROM dual UNION ALL
SELECT 'PORT_STATUS', 'RES',   'RESERVED'                FROM dual UNION ALL
SELECT 'PORT_STATUS', 'FLT',   'FAULTY'                  FROM dual UNION ALL
SELECT 'PORT_TYPE', 'VDSL',    'VDSL2'                   FROM dual UNION ALL
SELECT 'PORT_TYPE', 'VDSL2',   'VDSL2'                   FROM dual UNION ALL
SELECT 'PORT_TYPE', 'VDSL-2',  'VDSL2'                   FROM dual UNION ALL
SELECT 'PORT_TYPE', 'GE',      '1GE'                     FROM dual UNION ALL
SELECT 'PORT_TYPE', '1G',      '1GE'                     FROM dual UNION ALL
SELECT 'PORT_TYPE', '10G',     '10GE'                    FROM dual UNION ALL
SELECT 'PORT_TYPE', '10GE',    '10GE'                    FROM dual UNION ALL
SELECT 'PORT_TYPE', 'XGE',     '10GE'                    FROM dual UNION ALL
SELECT 'PORT_TYPE', '100G',    '100GE'                   FROM dual UNION ALL
SELECT 'PORT_TYPE', '100GE',   '100GE'                   FROM dual;
COMMIT;

-- ---------------------------------------------------------------------
-- Generate the export
-- ---------------------------------------------------------------------
DECLARE
  g_serial   PLS_INTEGER := 0;
  g_port_seq PLS_INTEGER := 0;
  v_site     VARCHAR2(20);
  v_host     VARCHAR2(100);
  v_vendor   VARCHAR2(50);
  c_ts1      CONSTANT TIMESTAMP := TIMESTAMP '2026-11-30 22:00:00';
  c_ts2      CONSTANT TIMESTAMP := TIMESTAMP '2026-12-01 06:00:00';

  TYPE t_numbers IS TABLE OF PLS_INTEGER;
  c_huawei_service_slots CONSTANT t_numbers :=
    t_numbers(1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 16, 17, 18, 19);

  -- Nested path in one of three legacy formats: 2/1, 2.1 or 2-1
  FUNCTION nested_path (p_slot PLS_INTEGER, p_sub PLS_INTEGER) RETURN VARCHAR2 IS
  BEGIN
    RETURN p_slot || CASE MOD(p_slot, 3) WHEN 0 THEN '/' WHEN 1 THEN '.' ELSE '-' END || p_sub;
  END;

  PROCEDURE add_card (p_dev_model VARCHAR2, p_dev_type VARCHAR2, p_path VARCHAR2,
                      p_card_type VARCHAR2, p_card_model VARCHAR2,
                      p_serial VARCHAR2 DEFAULT NULL) IS
  BEGIN
    g_serial := g_serial + 1;
    INSERT INTO legacy_card_stg
      (extract_id, extracted_at, site, hostname, vendor, device_model, device_type,
       slot_path, card_type, card_model, serial_number, card_status)
    VALUES
      (1, c_ts1, v_site, v_host, v_vendor, p_dev_model, p_dev_type,
       p_path, p_card_type, p_card_model,
       NVL(p_serial, 'LG' || LPAD(g_serial, 8, '0')),
       CASE WHEN MOD(g_serial, 50) = 0 THEN 'FLT'
            ELSE CASE MOD(g_serial, 3) WHEN 0 THEN 'IS' WHEN 1 THEN 'In Service' ELSE 'in-service' END
       END);
  END;

  -- Ports in mixed text formats; about 1 in 97 ports also appears in a newer extract
  PROCEDURE add_ports (p_path VARCHAR2, p_count PLS_INTEGER, p_kind VARCHAR2) IS
    v_type   VARCHAR2(20);
    v_status VARCHAR2(20);
    v_bucket PLS_INTEGER;   -- 0-99, decides the port status
  BEGIN
    FOR i IN 1 .. p_count LOOP
      g_port_seq := g_port_seq + 1;
      v_type := CASE p_kind
                  WHEN 'VDSL2' THEN CASE MOD(i, 3) WHEN 0 THEN 'VDSL' WHEN 1 THEN 'vdsl2' ELSE 'VDSL-2' END
                  WHEN '1GE'   THEN CASE MOD(i, 2) WHEN 0 THEN 'GE'   ELSE '1G' END
                  WHEN '10GE'  THEN CASE MOD(i, 3) WHEN 0 THEN '10G'  WHEN 1 THEN '10GE' ELSE 'XGE' END
                  ELSE              CASE MOD(i, 2) WHEN 0 THEN '100G' ELSE '100GE' END
                END;
      -- ORA_HASH works only in SQL, not directly in PL/SQL
      SELECT MOD(ORA_HASH(g_port_seq), 100) INTO v_bucket FROM dual;
      v_status := CASE
                    WHEN v_bucket < 55 THEN CASE MOD(i, 2) WHEN 0 THEN 'used' ELSE 'BUSY' END
                    WHEN v_bucket < 57 THEN 'res'
                    WHEN v_bucket < 58 THEN 'flt'
                    ELSE CASE MOD(i, 2) WHEN 0 THEN 'free' ELSE 'Idle' END
                  END;
      INSERT INTO legacy_port_stg (extract_id, extracted_at, hostname, slot_path, port_number, port_type, port_status)
      VALUES (1, c_ts1, v_host, p_path,
              CASE WHEN MOD(i, 10) = 0 THEN 'P' || i ELSE TO_CHAR(i) END,
              v_type, v_status);
      IF MOD(g_port_seq, 97) = 0 THEN   -- newer extract: the port changed status
        INSERT INTO legacy_port_stg (extract_id, extracted_at, hostname, slot_path, port_number, port_type, port_status)
        VALUES (2, c_ts2, v_host, p_path, TO_CHAR(i), v_type,
                CASE WHEN v_status IN ('used', 'BUSY') THEN 'free' ELSE 'used' END);
      END IF;
    END LOOP;
  END;

BEGIN
  FOR s IN 101 .. 110 LOOP
    v_site := 'SITE-' || s;

    -- Two Alcatel-Lucent DSLAMs
    FOR n IN 1 .. 2 LOOP
      v_host   := '  CAN-S' || s || '-0' || n || ' ';
      v_vendor := CASE MOD(s + n, 3) WHEN 0 THEN 'ALU' WHEN 1 THEN 'Alcatel Lucent' ELSE 'Alcatel-Lucent' END;
      FOR sl IN 1 .. 2 LOOP
        add_card('7302 ISAM FD', 'DSLAM', TO_CHAR(sl), 'CONTROLLER', 'NT control card 4x1GE');
        add_ports(TO_CHAR(sl), 4, '1GE');
      END LOOP;
      FOR sl IN 3 .. 14 LOOP
        add_card('7302 ISAM FD', 'DSLAM', TO_CHAR(sl), 'LINE_CARD', '48-port VDSL2 line card');
        add_ports(TO_CHAR(sl), 48, 'VDSL2');
      END LOOP;
      -- Problem: ports exported for slot 20, where no card is installed
      IF s = 105 AND n = 1 THEN
        add_ports('20', 48, 'VDSL2');
      END IF;
    END LOOP;

    -- Two Huawei MSANs
    FOR n IN 3 .. 4 LOOP
      v_host   := 'CAN-S' || s || '-0' || n;
      v_vendor := CASE MOD(s, 2) WHEN 0 THEN 'HUAWEI' ELSE 'Huawei Technologies' END;
      FOR sl IN 9 .. 10 LOOP
        add_card('MA5800-X17', 'MSAN', TO_CHAR(sl), 'CONTROLLER', 'MPLA control board 8x10GE');
        add_ports(TO_CHAR(sl), 8, '10GE');
      END LOOP;
      FOR i IN 1 .. 12 LOOP
        IF s = 103 AND n = 3 AND i = 5 THEN
          -- Problem: same serial number as the previous card (data entry error)
          add_card('MA5800-X17', 'MSAN', TO_CHAR(c_huawei_service_slots(i)), 'LINE_CARD',
                   'VDSL2 board 64 lines', 'LG' || LPAD(g_serial, 8, '0'));
        ELSE
          add_card('MA5800-X17', 'MSAN', TO_CHAR(c_huawei_service_slots(i)), 'LINE_CARD',
                   'VDSL2 board 64 lines');
        END IF;
        add_ports(TO_CHAR(c_huawei_service_slots(i)), 64, 'VDSL2');
      END LOOP;
    END LOOP;

    -- One edge concentrator, with modules in sub-slots
    v_host := 'EDGE-S' || s || '-01';
    IF MOD(s, 2) = 1 THEN
      v_vendor := CASE MOD(s, 4) WHEN 1 THEN 'Cisco Systems' ELSE 'CISCO' END;
      FOR sl IN 10 .. 11 LOOP
        add_card('ASR 9006', 'BNG', TO_CHAR(sl), 'CONTROLLER', 'Route switch processor');
      END LOOP;
      FOR sl IN 0 .. 2 LOOP
        add_card('ASR 9006', 'BNG', TO_CHAR(sl), 'LINE_CARD', 'A9K-MOD400 modular line card');
        add_card('ASR 9006', 'BNG', nested_path(sl, 0), 'MODULE', 'A9K-MPA-20X10GE');
        add_ports(nested_path(sl, 0), 20, '10GE');
        add_card('ASR 9006', 'BNG', nested_path(sl, 1), 'MODULE', 'A9K-MPA-2X100GE');
        add_ports(nested_path(sl, 1), 2, '100GE');
      END LOOP;
    ELSE
      -- Problem: vendor typo on one device that has no mapping
      v_vendor := CASE WHEN s = 108 THEN 'Junpier' ELSE 'Juniper Networks' END;
      FOR sl IN 10 .. 11 LOOP
        add_card('MX480', 'PE', TO_CHAR(sl), 'CONTROLLER', 'Switch control board');
      END LOOP;
      FOR sl IN 0 .. 3 LOOP
        add_card('MX480', 'PE', TO_CHAR(sl), 'LINE_CARD', 'MPC modular port concentrator');
        add_card('MX480', 'PE', nested_path(sl, 0), 'MODULE', 'MIC 10x10GE');
        add_ports(nested_path(sl, 0), 10, '10GE');
        add_card('MX480', 'PE', nested_path(sl, 1), 'MODULE', 'MIC 1x100GE');
        add_ports(nested_path(sl, 1), 1, '100GE');
      END LOOP;
    END IF;
  END LOOP;

  COMMIT;
  DBMS_OUTPUT.PUT_LINE('Legacy export created: ' || g_serial || ' card rows, '
                       || g_port_seq || ' ports (plus duplicate rows)');
END;
/

SELECT 'legacy_card_stg' AS table_name, COUNT(*) AS row_count FROM legacy_card_stg
UNION ALL
SELECT 'legacy_port_stg', COUNT(*) FROM legacy_port_stg;

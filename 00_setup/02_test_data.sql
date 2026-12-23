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
--     * Huawei MA5800-X17: control board slots 9-10, service slots 1-8 and 11-19;
--       MPLA control board with 8 x 10GE uplinks, VDSL2 board with 64 lines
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
SET SERVEROUTPUT ON

-- ---------------------------------------------------------------------
-- Step 1: network hardware
-- ---------------------------------------------------------------------
DECLARE
  c_sites   CONSTANT PLS_INTEGER := 50;
  g_serial  PLS_INTEGER := 0;
  v_site    VARCHAR2(20);
  v_dev     NUMBER;
  v_slot    NUMBER;
  v_card    NUMBER;
  v_sub     NUMBER;
  v_module  NUMBER;

  -- Huawei MA5800-X17 service slots: 1-8 and 11-19 (9 and 10 are control boards)
  TYPE t_numbers IS TABLE OF PLS_INTEGER;
  c_huawei_service_slots CONSTANT t_numbers :=
    t_numbers(1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 16, 17, 18, 19);

  FUNCTION new_device (p_host VARCHAR2, p_role VARCHAR2, p_vendor VARCHAR2,
                       p_model VARCHAR2, p_site VARCHAR2) RETURN NUMBER IS
    v_id NUMBER;
  BEGIN
    INSERT INTO device (hostname, device_role, vendor, model, site_code)
    VALUES (p_host, p_role, p_vendor, p_model, p_site)
    RETURNING device_id INTO v_id;
    RETURN v_id;
  END;

  -- A slot on a device (p_parent_card NULL) or a sub-slot on a card (p_device NULL)
  FUNCTION new_slot (p_device NUMBER, p_parent_card NUMBER, p_number NUMBER) RETURN NUMBER IS
    v_id NUMBER;
  BEGIN
    INSERT INTO slot (device_id, parent_card_id, slot_number)
    VALUES (p_device, p_parent_card, p_number)
    RETURNING slot_id INTO v_id;
    RETURN v_id;
  END;

  FUNCTION new_card (p_slot NUMBER, p_type VARCHAR2, p_model VARCHAR2) RETURN NUMBER IS
    v_id NUMBER;
  BEGIN
    g_serial := g_serial + 1;
    INSERT INTO card (slot_id, card_type, model, serial_number, installed_at)
    VALUES (p_slot, p_type, p_model,
            'SN' || LPAD(g_serial, 8, '0'),
            -- 2016-01-01 to 2018-12-25: always before the first service (2019-01-01)
            -- A module in a sub-slot gets the install date of its parent card
            NVL((SELECT pc.installed_at
                 FROM   slot sl
                 JOIN   card pc ON pc.card_id = sl.parent_card_id
                 WHERE  sl.slot_id = p_slot),
                DATE '2016-01-01' + MOD(g_serial * 37, 1090)))
    RETURNING card_id INTO v_id;
    RETURN v_id;
  END;

  PROCEDURE new_ports (p_card NUMBER, p_count PLS_INTEGER, p_type VARCHAR2) IS
  BEGIN
    INSERT INTO port (card_id, port_number, port_type)
    SELECT p_card, LEVEL, p_type FROM dual CONNECT BY LEVEL <= p_count;
  END;

BEGIN
  FOR s IN 1 .. c_sites LOOP
    v_site := 'SITE-' || LPAD(s, 3, '0');

    -- Copper access nodes: 2 Alcatel-Lucent + 2 Huawei per site
    FOR n IN 1 .. 4 LOOP
      IF n <= 2 THEN
        v_dev := new_device('can-' || LOWER(v_site) || '-0' || n, 'COPPER_ACCESS_NODE',
                            'Alcatel-Lucent', '7302 ISAM FD', v_site);
        -- NT slots 1-2 (NT-A / NT-B on the real shelf): control cards with uplinks
        FOR sl IN 1 .. 2 LOOP
          v_slot := new_slot(v_dev, NULL, sl);
          v_card := new_card(v_slot, 'CONTROLLER', 'NT control card 4x1GE');
          new_ports(v_card, 4, '1GE');
        END LOOP;
        -- LT slots 3-20: create all 18 slots, fill the first 12
        FOR sl IN 3 .. 20 LOOP
          v_slot := new_slot(v_dev, NULL, sl);
          IF sl <= 14 THEN
            v_card := new_card(v_slot, 'LINE_CARD', '48-port VDSL2 line card');
            new_ports(v_card, 48, 'VDSL2');
          END IF;
        END LOOP;
      ELSE
        v_dev := new_device('can-' || LOWER(v_site) || '-0' || n, 'COPPER_ACCESS_NODE',
                            'Huawei', 'MA5800-X17', v_site);
        -- Control board slots 9-10 with uplinks
        FOR sl IN 9 .. 10 LOOP
          v_slot := new_slot(v_dev, NULL, sl);
          v_card := new_card(v_slot, 'CONTROLLER', 'MPLA control board 8x10GE');
          new_ports(v_card, 8, '10GE');
        END LOOP;
        -- Service slots: create all 17, fill the first 12
        FOR i IN 1 .. c_huawei_service_slots.COUNT LOOP
          v_slot := new_slot(v_dev, NULL, c_huawei_service_slots(i));
          IF i <= 12 THEN
            v_card := new_card(v_slot, 'LINE_CARD', 'VDSL2 board 64 lines');
            new_ports(v_card, 64, 'VDSL2');
          END IF;
        END LOOP;
      END IF;
    END LOOP;

    -- Edge concentrator: Cisco on odd sites, Juniper on even sites
    IF MOD(s, 2) = 1 THEN
      v_dev := new_device('edge-' || LOWER(v_site) || '-01', 'EDGE_CONCENTRATOR',
                          'Cisco', 'ASR 9006', v_site);
      -- RSP slots (numbered 10-11 here; RSP0/RSP1 on the real chassis)
      FOR sl IN 10 .. 11 LOOP
        v_slot := new_slot(v_dev, NULL, sl);
        v_card := new_card(v_slot, 'CONTROLLER', 'Route switch processor');
      END LOOP;
      -- Line card slots 0-3: fill 0-2 with a modular line card + 2 MPAs
      FOR sl IN 0 .. 3 LOOP
        v_slot := new_slot(v_dev, NULL, sl);
        IF sl <= 2 THEN
          v_card := new_card(v_slot, 'LINE_CARD', 'A9K-MOD400 modular line card');
          v_sub    := new_slot(NULL, v_card, 0);                       -- bay 0
          v_module := new_card(v_sub, 'MODULE', 'A9K-MPA-20X10GE');
          new_ports(v_module, 20, '10GE');
          v_sub    := new_slot(NULL, v_card, 1);                       -- bay 1
          v_module := new_card(v_sub, 'MODULE', 'A9K-MPA-2X100GE');
          new_ports(v_module, 2, '100GE');
        END IF;
      END LOOP;
    ELSE
      v_dev := new_device('edge-' || LOWER(v_site) || '-01', 'EDGE_CONCENTRATOR',
                          'Juniper', 'MX480', v_site);
      -- Switch control boards (numbered 10-11 here)
      FOR sl IN 10 .. 11 LOOP
        v_slot := new_slot(v_dev, NULL, sl);
        v_card := new_card(v_slot, 'CONTROLLER', 'Switch control board');
      END LOOP;
      -- Line card slots 0-5: fill 0-3 with an MPC + 2 MICs
      FOR sl IN 0 .. 5 LOOP
        v_slot := new_slot(v_dev, NULL, sl);
        IF sl <= 3 THEN
          v_card := new_card(v_slot, 'LINE_CARD', 'MPC modular port concentrator');
          v_sub    := new_slot(NULL, v_card, 0);                       -- MIC slot 0
          v_module := new_card(v_sub, 'MODULE', 'MIC 10x10GE');
          new_ports(v_module, 10, '10GE');
          v_sub    := new_slot(NULL, v_card, 1);                       -- MIC slot 1
          v_module := new_card(v_sub, 'MODULE', 'MIC 1x100GE');
          new_ports(v_module, 1, '100GE');
        END IF;
      END LOOP;
    END IF;
  END LOOP;

  COMMIT;
  DBMS_OUTPUT.PUT_LINE('Network hardware created: ' || g_serial || ' cards');
END;
/

-- ---------------------------------------------------------------------
-- Step 2: customers (90,000 B2C + 300 B2B)
-- ---------------------------------------------------------------------
INSERT INTO customer (cust_code, name, customer_type)
SELECT 'C' || LPAD(n, 7, '0'), 'Residential customer ' || n, 'B2C'
FROM  (SELECT (a.n - 1) * 300 + b.n AS n
       FROM  (SELECT LEVEL AS n FROM dual CONNECT BY LEVEL <= 300) a
       CROSS JOIN (SELECT LEVEL AS n FROM dual CONNECT BY LEVEL <= 300) b);

INSERT INTO customer (cust_code, name, customer_type)
SELECT 'B' || LPAD(LEVEL, 5, '0'), 'Business customer ' || LEVEL, 'B2B'
FROM   dual CONNECT BY LEVEL <= 300;
COMMIT;

-- ---------------------------------------------------------------------
-- Step 3: one service per customer
--   B2C: INTERNET 50/100/300 Mbps; every 20th DISCONNECTED, every 100th (+1) PENDING
--   B2B: INTERNET or VPN 1/10 Gbps; every 10th PENDING
-- ---------------------------------------------------------------------
INSERT INTO service (customer_id, service_type, bandwidth_mbps, status, activated_at)
SELECT customer_id, service_type, bandwidth_mbps, status,
       CASE status
         WHEN 'PENDING'      THEN NULL
         WHEN 'DISCONNECTED' THEN DATE '2019-01-01' + MOD(ORA_HASH(customer_id), 1500)
         ELSE                     DATE '2019-01-01' + MOD(ORA_HASH(customer_id), 2880)
       END
FROM (
  SELECT customer_id,
         CASE WHEN customer_type = 'B2C'      THEN 'INTERNET'
              WHEN MOD(customer_id, 3) = 0    THEN 'INTERNET'
              ELSE 'VPN' END                                    AS service_type,
         CASE WHEN customer_type = 'B2C'
              THEN CASE MOD(customer_id, 3) WHEN 0 THEN 50 WHEN 1 THEN 100 ELSE 300 END
              ELSE CASE MOD(customer_id, 2) WHEN 0 THEN 1000 ELSE 10000 END
         END                                                    AS bandwidth_mbps,
         CASE WHEN customer_type = 'B2C' AND MOD(customer_id, 20)  = 0 THEN 'DISCONNECTED'
              WHEN customer_type = 'B2C' AND MOD(customer_id, 100) = 1 THEN 'PENDING'
              WHEN customer_type = 'B2B' AND MOD(customer_id, 10)  = 0 THEN 'PENDING'
              ELSE 'ACTIVE' END                                 AS status
  FROM   customer
);
COMMIT;

-- ---------------------------------------------------------------------
-- Step 4: a helper "plan" table: which port each service gets
--   B2C services -> VDSL2 copper lines; B2B services -> 10GE ports on edge modules
--   Ports are spread across devices with ORA_HASH (deterministic "shuffle").
--   ACTIVE services first, then PENDING (reserved), then DISCONNECTED
--   (they used a port in the past; that port is FREE again now).
-- ---------------------------------------------------------------------
BEGIN
  EXECUTE IMMEDIATE 'DROP TABLE gen_plan PURGE';
EXCEPTION
  WHEN OTHERS THEN NULL;   -- table did not exist
END;
/

CREATE TABLE gen_plan AS
WITH svc AS (
  SELECT s.service_id, s.status, s.activated_at,
         CASE c.customer_type WHEN 'B2C' THEN 'COPPER' ELSE 'EDGE' END AS port_pool,
         ROW_NUMBER() OVER (
           PARTITION BY c.customer_type
           ORDER BY CASE s.status WHEN 'ACTIVE' THEN 1 WHEN 'PENDING' THEN 2 ELSE 3 END,
                    s.service_id) AS rn
  FROM   service s
  JOIN   customer c ON c.customer_id = s.customer_id
),
prt AS (
  SELECT p.port_id,
         CASE WHEN p.port_type = 'VDSL2' THEN 'COPPER' ELSE 'EDGE' END AS port_pool,
         ROW_NUMBER() OVER (
           PARTITION BY CASE WHEN p.port_type = 'VDSL2' THEN 'COPPER' ELSE 'EDGE' END
           ORDER BY ORA_HASH(p.port_id), p.port_id) AS rn
  FROM   port p
  JOIN   card c ON c.card_id = p.card_id
  WHERE  p.port_type = 'VDSL2'
     OR (p.port_type = '10GE' AND c.card_type = 'MODULE')   -- edge access ports, not CAN uplinks
)
SELECT svc.service_id, svc.status, svc.activated_at, prt.port_id
FROM   svc
JOIN   prt ON prt.port_pool = svc.port_pool AND prt.rn = svc.rn;

-- ---------------------------------------------------------------------
-- Step 5: port assignments (current and history)
-- ---------------------------------------------------------------------
INSERT INTO service_port (service_id, port_id, assigned_from, assigned_to)
SELECT service_id, port_id, activated_at,
       CASE WHEN status = 'DISCONNECTED'
            THEN activated_at + 300 + MOD(service_id, 600)   -- released between 2019 and 2025
       END
FROM   gen_plan
WHERE  status IN ('ACTIVE', 'DISCONNECTED');

-- Port status follows the plan
UPDATE port p SET p.status = 'IN_USE'
WHERE  p.port_id IN (SELECT port_id FROM gen_plan WHERE status = 'ACTIVE');

UPDATE port p SET p.status = 'RESERVED'
WHERE  p.port_id IN (SELECT port_id FROM gen_plan WHERE status = 'PENDING');

-- A few broken ports among the free ones
UPDATE port SET status = 'FAULTY'
WHERE  status = 'FREE' AND MOD(port_id, 200) = 7;
COMMIT;

-- ---------------------------------------------------------------------
-- Step 6: resource orders and order items
--   NEW order for every service (COMPLETED, or IN_PROGRESS for PENDING)
--   DISCONNECT order for every DISCONNECTED service
-- ---------------------------------------------------------------------
INSERT INTO resource_order (customer_id, service_id, order_type, status, created_at, completed_at)
SELECT s.customer_id, s.service_id, 'NEW',
       CASE WHEN g.status = 'PENDING' THEN 'IN_PROGRESS' ELSE 'COMPLETED' END,
       CASE WHEN g.status = 'PENDING'
            THEN CAST(DATE '2026-12-01' + MOD(s.service_id, 20) AS TIMESTAMP)
            ELSE CAST(g.activated_at - 3 AS TIMESTAMP)
       END,
       CASE WHEN g.status = 'PENDING' THEN NULL
            ELSE CAST(g.activated_at AS TIMESTAMP)
       END
FROM   gen_plan g
JOIN   service s ON s.service_id = g.service_id;

INSERT INTO resource_order (customer_id, service_id, order_type, status, created_at, completed_at)
SELECT s.customer_id, s.service_id, 'DISCONNECT', 'COMPLETED',
       CAST(sp.assigned_to - 2 AS TIMESTAMP),
       CAST(sp.assigned_to AS TIMESTAMP)
FROM   service_port sp
JOIN   service s ON s.service_id = sp.service_id
WHERE  sp.assigned_to IS NOT NULL;

-- Items: NEW -> ASSIGN (DONE) or RESERVE (PENDING); DISCONNECT -> RELEASE (DONE)
INSERT INTO order_item (order_id, port_id, action, status)
SELECT o.order_id, g.port_id,
       CASE WHEN o.order_type = 'DISCONNECT' THEN 'RELEASE'
            WHEN g.status = 'PENDING'        THEN 'RESERVE'
            ELSE 'ASSIGN' END,
       CASE WHEN g.status = 'PENDING' AND o.order_type = 'NEW' THEN 'PENDING'
            ELSE 'DONE' END
FROM   resource_order o
JOIN   gen_plan g ON g.service_id = o.service_id;
COMMIT;

DROP TABLE gen_plan PURGE;

-- ---------------------------------------------------------------------
-- Step 7: optimizer statistics
-- ---------------------------------------------------------------------
BEGIN
  DBMS_STATS.GATHER_SCHEMA_STATS(USER);
END;
/

-- ---------------------------------------------------------------------
-- Summary
-- ---------------------------------------------------------------------
SELECT 'device' AS table_name, COUNT(*) AS row_count FROM device
UNION ALL SELECT 'slot',           COUNT(*) FROM slot
UNION ALL SELECT 'card',           COUNT(*) FROM card
UNION ALL SELECT 'port',           COUNT(*) FROM port
UNION ALL SELECT 'customer',       COUNT(*) FROM customer
UNION ALL SELECT 'service',        COUNT(*) FROM service
UNION ALL SELECT 'service_port',   COUNT(*) FROM service_port
UNION ALL SELECT 'resource_order', COUNT(*) FROM resource_order
UNION ALL SELECT 'order_item',     COUNT(*) FROM order_item;

-- Port usage by device type and port type
SELECT d.device_role, p.port_type, p.status, COUNT(*) AS ports
FROM   port p
JOIN   card c ON c.card_id = p.card_id
JOIN   slot s ON s.slot_id = c.slot_id
LEFT JOIN card pc ON pc.card_id = s.parent_card_id          -- module on a parent card
LEFT JOIN slot ps ON ps.slot_id = pc.slot_id
JOIN   device d ON d.device_id = NVL(s.device_id, ps.device_id)
GROUP  BY d.device_role, p.port_type, p.status
ORDER  BY d.device_role, p.port_type, p.status;

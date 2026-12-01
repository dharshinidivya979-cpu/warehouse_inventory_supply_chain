-- =====================================================================
--  WAREHOUSE INVENTORY & SUPPLY CHAIN  (MySQL 8.0.16+ / Workbench)
--  Run this WHOLE file once with the lightning-bolt button (Ctrl+Shift+Enter)
--  WARNING: it drops and recreates the database `warehouse_db`.
--
--  DESIGN IDEA (ledger-style inventory):
--    stock_ledger     = the single source of truth (every movement is one row, never edited)
--    warehouse_stock  = a balance table that a trigger keeps in sync with the ledger
--    Reconciliation   = proves warehouse_stock = SUM(ledger) for every product/warehouse
-- =====================================================================

SET SQL_SAFE_UPDATES = 0;          -- Workbench blocks some UPDATEs otherwise (Error 1175)

DROP DATABASE IF EXISTS warehouse_db;
CREATE DATABASE warehouse_db CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE warehouse_db;

-- =====================================================================
-- PART 1: TABLES
-- =====================================================================

-- 1.1 Masters: suppliers, products, warehouses -------------------------
CREATE TABLE suppliers (
    supplier_id    INT AUTO_INCREMENT PRIMARY KEY,
    supplier_code  VARCHAR(10)  NOT NULL UNIQUE,
    supplier_name  VARCHAR(100) NOT NULL,
    contact_email  VARCHAR(120) NULL,
    phone          VARCHAR(20)  NULL,
    lead_time_days INT NOT NULL DEFAULT 7,
    is_active      TINYINT(1) NOT NULL DEFAULT 1,
    CONSTRAINT chk_lead_time CHECK (lead_time_days > 0)
) ENGINE=InnoDB;

CREATE TABLE products (
    product_id            INT AUTO_INCREMENT PRIMARY KEY,
    sku                   VARCHAR(20)  NOT NULL UNIQUE,
    product_name          VARCHAR(120) NOT NULL,
    category              VARCHAR(50)  NOT NULL,
    unit_of_measure       VARCHAR(10)  NOT NULL DEFAULT 'PCS',
    unit_cost             DECIMAL(10,2) NOT NULL,
    reorder_level         INT NOT NULL DEFAULT 20,
    reorder_qty           INT NOT NULL DEFAULT 100,
    preferred_supplier_id INT NOT NULL,
    is_active             TINYINT(1) NOT NULL DEFAULT 1,
    CONSTRAINT chk_prod_cost    CHECK (unit_cost > 0),
    CONSTRAINT chk_prod_reorder CHECK (reorder_level >= 0 AND reorder_qty > 0),
    CONSTRAINT fk_prod_supplier FOREIGN KEY (preferred_supplier_id) REFERENCES suppliers(supplier_id)
) ENGINE=InnoDB;

CREATE TABLE warehouses (
    warehouse_id   INT AUTO_INCREMENT PRIMARY KEY,
    warehouse_code VARCHAR(10)  NOT NULL UNIQUE,
    warehouse_name VARCHAR(80)  NOT NULL,
    city           VARCHAR(60)  NOT NULL,
    capacity_units INT NOT NULL,
    is_active      TINYINT(1) NOT NULL DEFAULT 1,
    CONSTRAINT chk_capacity CHECK (capacity_units > 0)
) ENGINE=InnoDB;

-- 1.2 Purchase orders --------------------------------------------------
CREATE TABLE purchase_orders (
    po_id         INT AUTO_INCREMENT PRIMARY KEY,
    po_number     VARCHAR(20) NULL UNIQUE,
    supplier_id   INT NOT NULL,
    warehouse_id  INT NOT NULL,                          -- delivery warehouse
    order_date    DATE NOT NULL DEFAULT (CURRENT_DATE),
    expected_date DATE NOT NULL,
    status        ENUM('DRAFT','APPROVED','PARTIALLY_RECEIVED','RECEIVED','CANCELLED') NOT NULL DEFAULT 'DRAFT',
    total_amount  DECIMAL(14,2) NOT NULL DEFAULT 0,
    CONSTRAINT chk_po_dates CHECK (expected_date >= order_date),
    CONSTRAINT fk_po_supplier  FOREIGN KEY (supplier_id)  REFERENCES suppliers(supplier_id),
    CONSTRAINT fk_po_warehouse FOREIGN KEY (warehouse_id) REFERENCES warehouses(warehouse_id)
) ENGINE=InnoDB;

CREATE TABLE purchase_order_items (
    po_item_id   INT AUTO_INCREMENT PRIMARY KEY,
    po_id        INT NOT NULL,
    product_id   INT NOT NULL,
    qty_ordered  INT NOT NULL,
    qty_received INT NOT NULL DEFAULT 0,                 -- accepted quantity only
    unit_cost    DECIMAL(10,2) NOT NULL,
    line_total   DECIMAL(14,2) GENERATED ALWAYS AS (qty_ordered * unit_cost) STORED,
    CONSTRAINT uq_po_product UNIQUE (po_id, product_id),
    CONSTRAINT chk_qty_ordered  CHECK (qty_ordered > 0),
    CONSTRAINT chk_qty_received CHECK (qty_received >= 0 AND qty_received <= qty_ordered),
    CONSTRAINT fk_poi_po      FOREIGN KEY (po_id)      REFERENCES purchase_orders(po_id) ON DELETE CASCADE,
    CONSTRAINT fk_poi_product FOREIGN KEY (product_id) REFERENCES products(product_id)
) ENGINE=InnoDB;

CREATE TABLE po_status_history (
    history_id INT AUTO_INCREMENT PRIMARY KEY,
    po_id      INT NOT NULL,
    old_status VARCHAR(20) NULL,
    new_status VARCHAR(20) NOT NULL,
    changed_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_posh_po FOREIGN KEY (po_id) REFERENCES purchase_orders(po_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- 1.3 Goods receiving --------------------------------------------------
CREATE TABLE goods_receipts (
    receipt_id   INT AUTO_INCREMENT PRIMARY KEY,
    po_id        INT NOT NULL,
    warehouse_id INT NOT NULL,
    receipt_date DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    received_by  VARCHAR(60) NOT NULL,
    CONSTRAINT fk_gr_po        FOREIGN KEY (po_id)        REFERENCES purchase_orders(po_id),
    CONSTRAINT fk_gr_warehouse FOREIGN KEY (warehouse_id) REFERENCES warehouses(warehouse_id)
) ENGINE=InnoDB;

CREATE TABLE goods_receipt_items (
    receipt_item_id INT AUTO_INCREMENT PRIMARY KEY,
    receipt_id      INT NOT NULL,
    po_item_id      INT NOT NULL,
    qty_accepted    INT NOT NULL,
    qty_rejected    INT NOT NULL DEFAULT 0,
    CONSTRAINT chk_gri_qty CHECK (qty_accepted >= 0 AND qty_rejected >= 0 AND qty_accepted + qty_rejected > 0),
    CONSTRAINT fk_gri_receipt FOREIGN KEY (receipt_id) REFERENCES goods_receipts(receipt_id) ON DELETE CASCADE,
    CONSTRAINT fk_gri_poitem  FOREIGN KEY (po_item_id) REFERENCES purchase_order_items(po_item_id)
) ENGINE=InnoDB;

-- 1.4 Stock transfers --------------------------------------------------
CREATE TABLE stock_transfers (
    transfer_id       INT AUTO_INCREMENT PRIMARY KEY,
    product_id        INT NOT NULL,
    from_warehouse_id INT NOT NULL,
    to_warehouse_id   INT NOT NULL,
    qty               INT NOT NULL,
    status            ENUM('IN_TRANSIT','COMPLETED','CANCELLED') NOT NULL DEFAULT 'IN_TRANSIT',
    requested_at      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    shipped_at        DATETIME NULL,
    closed_at         DATETIME NULL,                     -- when received or cancelled
    CONSTRAINT chk_transfer_qty  CHECK (qty > 0),
    CONSTRAINT chk_transfer_wh   CHECK (from_warehouse_id <> to_warehouse_id),
    CONSTRAINT fk_tr_prod FOREIGN KEY (product_id)        REFERENCES products(product_id),
    CONSTRAINT fk_tr_from FOREIGN KEY (from_warehouse_id) REFERENCES warehouses(warehouse_id),
    CONSTRAINT fk_tr_to   FOREIGN KEY (to_warehouse_id)   REFERENCES warehouses(warehouse_id)
) ENGINE=InnoDB;

-- 1.5 Stock adjustments ------------------------------------------------
CREATE TABLE adjustment_reasons (
    reason_code VARCHAR(20) PRIMARY KEY,
    description VARCHAR(100) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE stock_adjustments (
    adjustment_id   INT AUTO_INCREMENT PRIMARY KEY,
    warehouse_id    INT NOT NULL,
    product_id      INT NOT NULL,
    adjustment_type ENUM('INCREASE','DECREASE') NOT NULL,
    qty             INT NOT NULL,
    reason_code     VARCHAR(20) NOT NULL,
    adjusted_by     VARCHAR(60) NOT NULL,
    adjusted_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    notes           VARCHAR(200) NULL,
    CONSTRAINT chk_adj_qty CHECK (qty > 0),
    CONSTRAINT fk_adj_wh     FOREIGN KEY (warehouse_id) REFERENCES warehouses(warehouse_id),
    CONSTRAINT fk_adj_prod   FOREIGN KEY (product_id)   REFERENCES products(product_id),
    CONSTRAINT fk_adj_reason FOREIGN KEY (reason_code)  REFERENCES adjustment_reasons(reason_code)
) ENGINE=InnoDB;

-- 1.6 THE LEDGER and the balance table ----------------------------------
CREATE TABLE stock_ledger (
    ledger_id      INT AUTO_INCREMENT PRIMARY KEY,
    warehouse_id   INT NOT NULL,
    product_id     INT NOT NULL,
    movement_type  ENUM('OPENING','RECEIPT','ISSUE','TRANSFER_OUT','TRANSFER_IN','ADJUSTMENT_IN','ADJUSTMENT_OUT') NOT NULL,
    qty_change     INT NOT NULL,                         -- + adds stock, - removes stock
    unit_cost      DECIMAL(10,2) NULL,                   -- filled by trigger if empty
    reference_type VARCHAR(20) NULL,
    reference_id   INT NULL,
    txn_date       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    remarks        VARCHAR(200) NULL,
    CONSTRAINT chk_ledger_nonzero CHECK (qty_change <> 0),
    CONSTRAINT chk_ledger_sign CHECK (
        (movement_type IN ('OPENING','RECEIPT','TRANSFER_IN','ADJUSTMENT_IN') AND qty_change > 0)
        OR
        (movement_type IN ('ISSUE','TRANSFER_OUT','ADJUSTMENT_OUT') AND qty_change < 0)),
    CONSTRAINT fk_led_wh   FOREIGN KEY (warehouse_id) REFERENCES warehouses(warehouse_id),
    CONSTRAINT fk_led_prod FOREIGN KEY (product_id)   REFERENCES products(product_id)
) ENGINE=InnoDB;

CREATE TABLE warehouse_stock (
    warehouse_id     INT NOT NULL,
    product_id       INT NOT NULL,
    qty_on_hand      INT NOT NULL DEFAULT 0,
    last_movement_at DATETIME NULL,
    PRIMARY KEY (warehouse_id, product_id),
    CONSTRAINT chk_ws_qty CHECK (qty_on_hand >= 0),
    CONSTRAINT fk_ws_wh   FOREIGN KEY (warehouse_id) REFERENCES warehouses(warehouse_id),
    CONSTRAINT fk_ws_prod FOREIGN KEY (product_id)   REFERENCES products(product_id)
) ENGINE=InnoDB;

-- 1.7 Indexes -----------------------------------------------------------
CREATE INDEX idx_ledger_wh_prod_date ON stock_ledger (warehouse_id, product_id, txn_date);
CREATE INDEX idx_ledger_reference    ON stock_ledger (reference_type, reference_id);
CREATE INDEX idx_ledger_type_date    ON stock_ledger (movement_type, txn_date);
CREATE INDEX idx_po_supplier_status  ON purchase_orders (supplier_id, status);
CREATE INDEX idx_po_wh_status        ON purchase_orders (warehouse_id, status);
CREATE INDEX idx_poi_product         ON purchase_order_items (product_id);
CREATE INDEX idx_gr_po               ON goods_receipts (po_id, receipt_date);
CREATE INDEX idx_transfer_status     ON stock_transfers (status, shipped_at);

-- =====================================================================
-- PART 2: TRIGGERS & PROCEDURES
-- =====================================================================
DELIMITER $$

-- ---------------------------------------------------------------------
-- LEDGER TRIGGERS
-- ---------------------------------------------------------------------

-- Before a ledger row is saved: fill the cost and block negative stock
CREATE TRIGGER trg_ledger_bi
BEFORE INSERT ON stock_ledger
FOR EACH ROW
BEGIN
    DECLARE v_balance INT DEFAULT 0;

    IF NEW.unit_cost IS NULL THEN
        SET NEW.unit_cost = (SELECT unit_cost FROM products WHERE product_id = NEW.product_id);
    END IF;

    IF NEW.qty_change < 0 THEN
        SELECT COALESCE(SUM(qty_on_hand), 0) INTO v_balance
          FROM warehouse_stock
         WHERE warehouse_id = NEW.warehouse_id
           AND product_id   = NEW.product_id;

        IF v_balance + NEW.qty_change < 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Insufficient stock in this warehouse for the requested quantity';
        END IF;
    END IF;
END$$

-- After a ledger row is saved: keep the balance table in sync
CREATE TRIGGER trg_ledger_ai
AFTER INSERT ON stock_ledger
FOR EACH ROW
BEGIN
    -- step 1: make sure a balance row exists (starts at 0, does nothing if it already exists)
    INSERT INTO warehouse_stock (warehouse_id, product_id, qty_on_hand, last_movement_at)
    VALUES (NEW.warehouse_id, NEW.product_id, 0, NEW.txn_date)
    ON DUPLICATE KEY UPDATE warehouse_id = warehouse_id;

    -- step 2: apply the movement (+ or -) to the balance
    UPDATE warehouse_stock
       SET qty_on_hand      = qty_on_hand + NEW.qty_change,
           last_movement_at = NEW.txn_date
     WHERE warehouse_id = NEW.warehouse_id
       AND product_id   = NEW.product_id;
END$$

-- The ledger is append-only: no edits, no deletes
CREATE TRIGGER trg_ledger_bu
BEFORE UPDATE ON stock_ledger
FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Ledger entries cannot be changed. Post a correcting entry instead';
END$$

CREATE TRIGGER trg_ledger_bd
BEFORE DELETE ON stock_ledger
FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Ledger entries cannot be deleted. Post a correcting entry instead';
END$$

-- ---------------------------------------------------------------------
-- PURCHASE ORDER TRIGGERS
-- ---------------------------------------------------------------------

-- Allowed status flow: DRAFT -> APPROVED -> PARTIALLY_RECEIVED -> RECEIVED ; CANCELLED only before receiving
CREATE TRIGGER trg_po_bu
BEFORE UPDATE ON purchase_orders
FOR EACH ROW
BEGIN
    IF OLD.status IN ('RECEIVED','CANCELLED') AND NEW.status <> OLD.status THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'A RECEIVED or CANCELLED purchase order cannot change status';
    END IF;
    IF NEW.status = 'DRAFT' AND OLD.status <> 'DRAFT' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'A purchase order cannot go back to DRAFT';
    END IF;
    IF OLD.status = 'DRAFT' AND NEW.status NOT IN ('DRAFT','APPROVED','CANCELLED') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'A DRAFT purchase order must be APPROVED before receiving';
    END IF;
    IF OLD.status = 'PARTIALLY_RECEIVED' AND NEW.status = 'CANCELLED' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'A purchase order with received goods cannot be cancelled';
    END IF;
END$$

CREATE TRIGGER trg_po_au
AFTER UPDATE ON purchase_orders
FOR EACH ROW
BEGIN
    IF NOT (OLD.status <=> NEW.status) THEN
        INSERT INTO po_status_history (po_id, old_status, new_status)
        VALUES (OLD.po_id, OLD.status, NEW.status);
    END IF;
END$$

-- ---------------------------------------------------------------------
-- PROCEDURES  (each one is a single transaction: all-or-nothing)
-- ---------------------------------------------------------------------

-- Create a DRAFT purchase order. Items as JSON: '[{"product_id":1,"qty":300},{"product_id":2,"qty":200}]'
CREATE PROCEDURE sp_create_po (
    IN  p_supplier_id   INT,
    IN  p_warehouse_id  INT,
    IN  p_items         JSON,
    IN  p_expected_date DATE,
    OUT p_po_id         INT
)
BEGIN
    DECLARE v_lead  INT DEFAULT NULL;
    DECLARE v_count INT DEFAULT 0;
    DECLARE v_valid INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_po_items;
        RESIGNAL;
    END;

    DROP TEMPORARY TABLE IF EXISTS tmp_po_items;
    CREATE TEMPORARY TABLE tmp_po_items AS
        SELECT jt.product_id, jt.qty
          FROM JSON_TABLE(p_items, '$[*]'
                 COLUMNS (product_id INT PATH '$.product_id',
                          qty        INT PATH '$.qty')) AS jt;

    SELECT COUNT(*) INTO v_count FROM tmp_po_items;

    START TRANSACTION;

    IF v_count = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Purchase order has no items';
    END IF;
    IF EXISTS (SELECT 1 FROM tmp_po_items WHERE qty IS NULL OR qty <= 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Item quantity must be greater than zero';
    END IF;

    SELECT lead_time_days INTO v_lead
      FROM suppliers
     WHERE supplier_id = p_supplier_id AND is_active = 1;
    IF v_lead IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Supplier not found or inactive';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM warehouses WHERE warehouse_id = p_warehouse_id AND is_active = 1) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Warehouse not found or inactive';
    END IF;

    IF p_expected_date IS NOT NULL AND p_expected_date < CURDATE() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Expected date cannot be in the past';
    END IF;

    SELECT COUNT(*) INTO v_valid
      FROM tmp_po_items t
      JOIN products p ON p.product_id = t.product_id AND p.is_active = 1;
    IF v_valid <> v_count THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'One or more products are invalid or inactive';
    END IF;

    IF (SELECT COUNT(DISTINCT product_id) FROM tmp_po_items) <> v_count THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The same product appears more than once';
    END IF;

    INSERT INTO purchase_orders (supplier_id, warehouse_id, order_date, expected_date, status)
    VALUES (p_supplier_id, p_warehouse_id, CURDATE(),
            COALESCE(p_expected_date, DATE_ADD(CURDATE(), INTERVAL v_lead DAY)), 'DRAFT');
    SET p_po_id = LAST_INSERT_ID();

    INSERT INTO purchase_order_items (po_id, product_id, qty_ordered, unit_cost)
    SELECT p_po_id, t.product_id, t.qty, p.unit_cost
      FROM tmp_po_items t
      JOIN products p ON p.product_id = t.product_id;

    UPDATE purchase_orders
       SET po_number    = CONCAT('PO-', YEAR(order_date), '-', LPAD(po_id, 4, '0')),
           total_amount = (SELECT SUM(line_total) FROM purchase_order_items WHERE po_id = p_po_id)
     WHERE po_id = p_po_id;

    COMMIT;
    DROP TEMPORARY TABLE IF EXISTS tmp_po_items;
END$$

-- Approve a DRAFT purchase order
CREATE PROCEDURE sp_approve_po (IN p_po_id INT)
BEGIN
    DECLARE v_status VARCHAR(20) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT status INTO v_status FROM purchase_orders WHERE po_id = p_po_id FOR UPDATE;
    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Purchase order not found';
    END IF;
    IF v_status <> 'DRAFT' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only DRAFT purchase orders can be approved';
    END IF;

    UPDATE purchase_orders SET status = 'APPROVED' WHERE po_id = p_po_id;

    COMMIT;
END$$

-- Cancel a DRAFT or APPROVED purchase order (nothing received yet)
CREATE PROCEDURE sp_cancel_po (IN p_po_id INT)
BEGIN
    DECLARE v_status VARCHAR(20) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT status INTO v_status FROM purchase_orders WHERE po_id = p_po_id FOR UPDATE;
    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Purchase order not found';
    END IF;
    IF v_status NOT IN ('DRAFT','APPROVED') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only DRAFT or APPROVED purchase orders can be cancelled';
    END IF;

    UPDATE purchase_orders SET status = 'CANCELLED' WHERE po_id = p_po_id;

    COMMIT;
END$$

-- Receive goods against a purchase order (full or partial).
-- Items as JSON: '[{"po_item_id":18,"qty":150,"rejected":2}]'   ("rejected" is optional)
CREATE PROCEDURE sp_receive_goods (
    IN  p_po_id       INT,
    IN  p_items       JSON,
    IN  p_received_by VARCHAR(60),
    OUT p_receipt_id  INT
)
BEGIN
    DECLARE v_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_wh     INT DEFAULT NULL;
    DECLARE v_count  INT DEFAULT 0;
    DECLARE v_valid  INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_receipt;
        RESIGNAL;
    END;

    DROP TEMPORARY TABLE IF EXISTS tmp_receipt;
    CREATE TEMPORARY TABLE tmp_receipt AS
        SELECT jt.po_item_id,
               COALESCE(jt.qty, 0)      AS qty,
               COALESCE(jt.rejected, 0) AS rejected
          FROM JSON_TABLE(p_items, '$[*]'
                 COLUMNS (po_item_id INT PATH '$.po_item_id',
                          qty        INT PATH '$.qty',
                          rejected   INT PATH '$.rejected')) AS jt;

    SELECT COUNT(*) INTO v_count FROM tmp_receipt;

    START TRANSACTION;

    SELECT status, warehouse_id INTO v_status, v_wh
      FROM purchase_orders
     WHERE po_id = p_po_id
       FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Purchase order not found';
    END IF;
    IF v_status NOT IN ('APPROVED','PARTIALLY_RECEIVED') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Goods can only be received for APPROVED or PARTIALLY_RECEIVED orders';
    END IF;
    IF v_count = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No items to receive';
    END IF;
    IF EXISTS (SELECT 1 FROM tmp_receipt WHERE qty < 0 OR rejected < 0 OR (qty + rejected) = 0) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Each item needs a valid accepted or rejected quantity';
    END IF;

    SELECT COUNT(*) INTO v_valid
      FROM tmp_receipt t
      JOIN purchase_order_items poi ON poi.po_item_id = t.po_item_id AND poi.po_id = p_po_id;
    IF v_valid <> v_count THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'One or more items do not belong to this purchase order';
    END IF;

    IF EXISTS (SELECT 1
                 FROM tmp_receipt t
                 JOIN purchase_order_items poi ON poi.po_item_id = t.po_item_id
                WHERE t.qty > poi.qty_ordered - poi.qty_received) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Received quantity is more than the outstanding quantity';
    END IF;

    INSERT INTO goods_receipts (po_id, warehouse_id, received_by)
    VALUES (p_po_id, v_wh, p_received_by);
    SET p_receipt_id = LAST_INSERT_ID();

    INSERT INTO goods_receipt_items (receipt_id, po_item_id, qty_accepted, qty_rejected)
    SELECT p_receipt_id, po_item_id, qty, rejected
      FROM tmp_receipt;

    UPDATE purchase_order_items poi
      JOIN tmp_receipt t ON t.po_item_id = poi.po_item_id
       SET poi.qty_received = poi.qty_received + t.qty;

    -- ledger entries (the trigger updates warehouse_stock)
    INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, unit_cost,
                              reference_type, reference_id, remarks)
    SELECT po.warehouse_id, poi.product_id, 'RECEIPT', t.qty, poi.unit_cost,
           'RECEIPT', p_receipt_id, CONCAT('Goods received against ', po.po_number)
      FROM tmp_receipt t
      JOIN purchase_order_items poi ON poi.po_item_id = t.po_item_id
      JOIN purchase_orders po       ON po.po_id       = poi.po_id
     WHERE t.qty > 0;

    UPDATE purchase_orders
       SET status = IF(EXISTS (SELECT 1 FROM purchase_order_items
                                WHERE po_id = p_po_id AND qty_received < qty_ordered),
                       'PARTIALLY_RECEIVED', 'RECEIVED')
     WHERE po_id = p_po_id;

    COMMIT;
    DROP TEMPORARY TABLE IF EXISTS tmp_receipt;
END$$

-- Issue (dispatch) stock out of a warehouse
CREATE PROCEDURE sp_issue_stock (
    IN p_warehouse_id INT,
    IN p_product_id   INT,
    IN p_qty          INT,
    IN p_reference    VARCHAR(30)
)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    IF p_qty IS NULL OR p_qty <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Quantity must be greater than zero';
    END IF;

    INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, remarks)
    VALUES (p_warehouse_id, p_product_id, 'ISSUE', -p_qty, 'ISSUE', CONCAT('Dispatch ', p_reference));

    COMMIT;
END$$

-- Stock adjustment with a reason code
CREATE PROCEDURE sp_adjust_stock (
    IN p_warehouse_id INT,
    IN p_product_id   INT,
    IN p_type         VARCHAR(10),            -- 'INCREASE' or 'DECREASE'
    IN p_qty          INT,
    IN p_reason_code  VARCHAR(20),
    IN p_adjusted_by  VARCHAR(60),
    IN p_notes        VARCHAR(200)
)
BEGIN
    DECLARE v_adj_id INT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    IF p_type NOT IN ('INCREASE','DECREASE') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Type must be INCREASE or DECREASE';
    END IF;
    IF p_qty IS NULL OR p_qty <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Quantity must be greater than zero';
    END IF;

    INSERT INTO stock_adjustments (warehouse_id, product_id, adjustment_type, qty, reason_code, adjusted_by, notes)
    VALUES (p_warehouse_id, p_product_id, p_type, p_qty, p_reason_code, p_adjusted_by, p_notes);
    SET v_adj_id = LAST_INSERT_ID();

    INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, reference_id, remarks)
    VALUES (p_warehouse_id, p_product_id,
            IF(p_type = 'INCREASE', 'ADJUSTMENT_IN', 'ADJUSTMENT_OUT'),
            IF(p_type = 'INCREASE', p_qty, -p_qty),
            'ADJUSTMENT', v_adj_id, p_reason_code);

    COMMIT;
END$$

-- Start a transfer: stock leaves the source warehouse immediately and is "in transit"
CREATE PROCEDURE sp_create_transfer (
    IN  p_product_id INT,
    IN  p_from       INT,
    IN  p_to         INT,
    IN  p_qty        INT,
    OUT p_transfer_id INT
)
BEGIN
    DECLARE v_active INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    IF p_qty IS NULL OR p_qty <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Quantity must be greater than zero';
    END IF;
    IF p_from = p_to THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Source and destination warehouse must be different';
    END IF;

    SELECT COUNT(*) INTO v_active
      FROM warehouses
     WHERE warehouse_id IN (p_from, p_to) AND is_active = 1;
    IF v_active <> 2 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Both warehouses must exist and be active';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM products WHERE product_id = p_product_id AND is_active = 1) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Product not found or inactive';
    END IF;

    INSERT INTO stock_transfers (product_id, from_warehouse_id, to_warehouse_id, qty, status, shipped_at)
    VALUES (p_product_id, p_from, p_to, p_qty, 'IN_TRANSIT', NOW());
    SET p_transfer_id = LAST_INSERT_ID();

    INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, reference_id, remarks)
    VALUES (p_from, p_product_id, 'TRANSFER_OUT', -p_qty, 'TRANSFER', p_transfer_id, 'Transfer shipped');

    COMMIT;
END$$

-- Receive a transfer at the destination warehouse
CREATE PROCEDURE sp_receive_transfer (IN p_transfer_id INT)
BEGIN
    DECLARE v_status  VARCHAR(20) DEFAULT NULL;
    DECLARE v_product INT DEFAULT NULL;
    DECLARE v_to      INT DEFAULT NULL;
    DECLARE v_qty     INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT status, product_id, to_warehouse_id, qty
      INTO v_status, v_product, v_to, v_qty
      FROM stock_transfers
     WHERE transfer_id = p_transfer_id
       FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer not found';
    END IF;
    IF v_status <> 'IN_TRANSIT' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only IN_TRANSIT transfers can be received';
    END IF;

    INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, reference_id, remarks)
    VALUES (v_to, v_product, 'TRANSFER_IN', v_qty, 'TRANSFER', p_transfer_id, 'Transfer received');

    UPDATE stock_transfers
       SET status = 'COMPLETED', closed_at = NOW()
     WHERE transfer_id = p_transfer_id;

    COMMIT;
END$$

-- Cancel a transfer that is still in transit: stock goes back to the source warehouse
CREATE PROCEDURE sp_cancel_transfer (IN p_transfer_id INT)
BEGIN
    DECLARE v_status  VARCHAR(20) DEFAULT NULL;
    DECLARE v_product INT DEFAULT NULL;
    DECLARE v_from    INT DEFAULT NULL;
    DECLARE v_qty     INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT status, product_id, from_warehouse_id, qty
      INTO v_status, v_product, v_from, v_qty
      FROM stock_transfers
     WHERE transfer_id = p_transfer_id
       FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer not found';
    END IF;
    IF v_status <> 'IN_TRANSIT' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only IN_TRANSIT transfers can be cancelled';
    END IF;

    INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, reference_id, remarks)
    VALUES (v_from, v_product, 'TRANSFER_IN', v_qty, 'TRANSFER', p_transfer_id, 'Transfer cancelled - stock returned');

    UPDATE stock_transfers
       SET status = 'CANCELLED', closed_at = NOW()
     WHERE transfer_id = p_transfer_id;

    COMMIT;
END$$

-- Stock reconciliation: the ledger is the truth, so fix any balance that does not match it
CREATE PROCEDURE sp_reconcile_stock ()
BEGIN
    DECLARE v_fixed INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    UPDATE warehouse_stock ws
      JOIN (SELECT warehouse_id, product_id, SUM(qty_change) AS ledger_qty
              FROM stock_ledger
             GROUP BY warehouse_id, product_id) l
        ON l.warehouse_id = ws.warehouse_id AND l.product_id = ws.product_id
       SET ws.qty_on_hand = l.ledger_qty
     WHERE ws.qty_on_hand <> l.ledger_qty;
    SET v_fixed = ROW_COUNT();

    COMMIT;
    SELECT v_fixed AS rows_corrected;
END$$

-- Reorder: create DRAFT purchase orders for everything below its reorder level
-- (one PO per supplier per warehouse). Items already on order are not ordered twice.
CREATE PROCEDURE sp_generate_reorder_pos (OUT p_po_count INT)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_reorder;
        RESIGNAL;
    END;

    DROP TEMPORARY TABLE IF EXISTS tmp_reorder;
    CREATE TEMPORARY TABLE tmp_reorder AS
        SELECT * FROM vw_reorder_list;

    START TRANSACTION;

    INSERT INTO purchase_orders (supplier_id, warehouse_id, order_date, expected_date, status)
    SELECT r.supplier_id, r.warehouse_id, CURDATE(),
           DATE_ADD(CURDATE(), INTERVAL MAX(s.lead_time_days) DAY), 'DRAFT'
      FROM tmp_reorder r
      JOIN suppliers s ON s.supplier_id = r.supplier_id
     WHERE s.is_active = 1
     GROUP BY r.supplier_id, r.warehouse_id;
    SET p_po_count = ROW_COUNT();

    IF p_po_count > 0 THEN
        INSERT INTO purchase_order_items (po_id, product_id, qty_ordered, unit_cost)
        SELECT po.po_id, r.product_id, r.reorder_qty, p.unit_cost
          FROM purchase_orders po
          JOIN tmp_reorder r ON r.supplier_id = po.supplier_id AND r.warehouse_id = po.warehouse_id
          JOIN products p    ON p.product_id  = r.product_id
         WHERE po.po_number IS NULL;

        UPDATE purchase_orders po
           SET po.po_number    = CONCAT('PO-', YEAR(po.order_date), '-', LPAD(po.po_id, 4, '0')),
               po.total_amount = (SELECT COALESCE(SUM(poi.line_total), 0)
                                    FROM purchase_order_items poi
                                   WHERE poi.po_id = po.po_id)
         WHERE po.po_number IS NULL;
    END IF;

    COMMIT;
    DROP TEMPORARY TABLE IF EXISTS tmp_reorder;
END$$

DELIMITER ;

-- =====================================================================
-- PART 3: SAMPLE DATA  (dates are relative to today, so aging always makes sense)
-- =====================================================================

INSERT INTO suppliers (supplier_id, supplier_code, supplier_name, contact_email, phone, lead_time_days) VALUES
(1,'SUP-001','Apex Industrial Supplies','sales@apex.example','9100000001', 7),
(2,'SUP-002','Bharat Safety Gear',      'sales@bharat.example','9100000002',10),
(3,'SUP-003','Coastal Packaging',       'sales@coastal.example','9100000003', 5),
(4,'SUP-004','Delta Electricals',       'sales@delta.example','9100000004',14),
(5,'SUP-005','Evergreen Traders',       'sales@evergreen.example','9100000005', 6);

INSERT INTO products (product_id, sku, product_name, category, unit_of_measure, unit_cost, reorder_level, reorder_qty, preferred_supplier_id) VALUES
( 1,'P-1001','Steel Bolts M8 (box of 100)','Hardware',   'BOX', 120.00,  50, 200, 1),
( 2,'P-1002','Hex Nuts M8 (box of 100)',   'Hardware',   'BOX',  95.00,  50, 200, 1),
( 3,'P-2001','Cardboard Box Large',        'Packaging',  'PCS',  18.00, 200,1000, 3),
( 4,'P-2002','Bubble Wrap Roll',           'Packaging',  'ROLL',340.00,  30, 100, 3),
( 5,'P-3001','LED Bulb 9W',                'Electrical', 'PCS',  65.00, 100, 500, 4),
( 6,'P-3002','Extension Cord 5m',          'Electrical', 'PCS', 210.00,  40, 150, 4),
( 7,'P-4001','Safety Gloves (pair)',       'Safety',     'PAIR', 85.00,  60, 300, 2),
( 8,'P-4002','Safety Helmet',              'Safety',     'PCS', 260.00,  25, 100, 2),
( 9,'P-5001','Packing Tape Roll',          'Consumables','ROLL', 45.00, 150, 600, 5),
(10,'P-5002','Pallet Wrap Film',           'Consumables','ROLL',520.00,  20,  80, 5);

INSERT INTO warehouses (warehouse_id, warehouse_code, warehouse_name, city, capacity_units) VALUES
(1,'WH-CHN','Chennai Central Warehouse','Chennai',   5000),
(2,'WH-BLR','Bengaluru Hub',            'Bengaluru', 4000),
(3,'WH-MUM','Mumbai Depot',             'Mumbai',    3000);

INSERT INTO adjustment_reasons (reason_code, description) VALUES
('DAMAGED',          'Damaged in storage or handling'),
('EXPIRED',          'Expired or obsolete stock'),
('LOST',             'Lost or missing'),
('FOUND',            'Found during audit'),
('COUNT_CORRECTION', 'Physical count correction'),
('QUALITY_REJECT',   'Failed quality inspection');

-- Purchase orders (history, one open, one draft, one cancelled)
INSERT INTO purchase_orders (po_id, po_number, supplier_id, warehouse_id, order_date, expected_date, status) VALUES
(1,'PO-2026-0001',1,1, DATE_SUB(CURDATE(), INTERVAL 150 DAY), DATE_SUB(CURDATE(), INTERVAL 140 DAY),'RECEIVED'),
(2,'PO-2026-0002',3,1, DATE_SUB(CURDATE(), INTERVAL 120 DAY), DATE_SUB(CURDATE(), INTERVAL 112 DAY),'RECEIVED'),
(3,'PO-2026-0003',4,2, DATE_SUB(CURDATE(), INTERVAL 100 DAY), DATE_SUB(CURDATE(), INTERVAL  86 DAY),'RECEIVED'),
(4,'PO-2026-0004',2,2, DATE_SUB(CURDATE(), INTERVAL  75 DAY), DATE_SUB(CURDATE(), INTERVAL  65 DAY),'RECEIVED'),
(5,'PO-2026-0005',5,3, DATE_SUB(CURDATE(), INTERVAL  60 DAY), DATE_SUB(CURDATE(), INTERVAL  54 DAY),'RECEIVED'),
(6,'PO-2026-0006',1,3, DATE_SUB(CURDATE(), INTERVAL  40 DAY), DATE_SUB(CURDATE(), INTERVAL  30 DAY),'PARTIALLY_RECEIVED'),
(7,'PO-2026-0007',4,1, DATE_SUB(CURDATE(), INTERVAL  20 DAY), DATE_SUB(CURDATE(), INTERVAL   6 DAY),'APPROVED'),
(8,'PO-2026-0008',3,2, DATE_SUB(CURDATE(), INTERVAL   3 DAY), DATE_ADD(CURDATE(), INTERVAL   2 DAY),'DRAFT'),
(9,'PO-2026-0009',2,1, DATE_SUB(CURDATE(), INTERVAL  30 DAY), DATE_SUB(CURDATE(), INTERVAL  20 DAY),'CANCELLED');

-- po_item_id 1..17 in this order
INSERT INTO purchase_order_items (po_id, product_id, qty_ordered, qty_received, unit_cost) VALUES
(1, 1, 400, 400, 120.00), (1, 2, 300, 300,  95.00),      -- items 1,2
(2, 3,2000,2000,  18.00), (2, 4, 150, 150, 340.00),      -- items 3,4
(3, 5,1500,1500,  65.00), (3, 6, 300, 300, 210.00),      -- items 5,6
(4, 7, 800, 800,  85.00), (4, 8, 200, 200, 260.00),      -- items 7,8
(5, 9,1500,1500,  45.00), (5,10, 120, 120, 520.00),      -- items 9,10
(6, 1, 300, 300, 120.00), (6, 2, 250, 150,  95.00),      -- items 11,12
(7, 5, 800,   0,  65.00), (7, 6, 150,   0, 210.00),      -- items 13,14
(8, 3,1500,   0,  18.00), (8, 4,  80,   0, 340.00),      -- items 15,16
(9, 8, 100,   0, 260.00);                                -- item 17

UPDATE purchase_orders po
   SET po.total_amount = (SELECT COALESCE(SUM(poi.line_total), 0)
                            FROM purchase_order_items poi
                           WHERE poi.po_id = po.po_id);

-- Goods receipts (history)
INSERT INTO goods_receipts (receipt_id, po_id, warehouse_id, receipt_date, received_by) VALUES
(1,1,1, DATE_SUB(NOW(), INTERVAL 143 DAY),'Ravi'),
(2,2,1, DATE_SUB(NOW(), INTERVAL 115 DAY),'Ravi'),
(3,3,2, DATE_SUB(NOW(), INTERVAL  80 DAY),'Suman'),
(4,4,2, DATE_SUB(NOW(), INTERVAL  62 DAY),'Suman'),
(5,5,3, DATE_SUB(NOW(), INTERVAL  55 DAY),'Farhan'),
(6,6,3, DATE_SUB(NOW(), INTERVAL  32 DAY),'Farhan');

INSERT INTO goods_receipt_items (receipt_id, po_item_id, qty_accepted, qty_rejected) VALUES
(1, 1, 400, 0), (1, 2, 300, 5),
(2, 3,2000,20), (2, 4, 150, 0),
(3, 5,1500,30), (3, 6, 300, 0),
(4, 7, 800,12), (4, 8, 200, 0),
(5, 9,1500, 0), (5,10, 120, 2),
(6,11, 300, 0), (6,12, 150, 0);

-- Ledger: receipts (the trigger builds warehouse_stock from these rows)
INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, unit_cost, reference_type, reference_id, txn_date, remarks)
SELECT gr.warehouse_id, poi.product_id, 'RECEIPT', gri.qty_accepted, poi.unit_cost,
       'RECEIPT', gr.receipt_id, gr.receipt_date, 'Goods received'
  FROM goods_receipt_items gri
  JOIN goods_receipts gr         ON gr.receipt_id = gri.receipt_id
  JOIN purchase_order_items poi  ON poi.po_item_id = gri.po_item_id
 WHERE gri.qty_accepted > 0
 ORDER BY gr.receipt_date, gri.receipt_item_id;

-- Transfers (history)
INSERT INTO stock_transfers (transfer_id, product_id, from_warehouse_id, to_warehouse_id, qty, status, requested_at, shipped_at, closed_at) VALUES
(1, 3,1,2, 500,'COMPLETED', DATE_SUB(NOW(), INTERVAL 45 DAY), DATE_SUB(NOW(), INTERVAL 45 DAY), DATE_SUB(NOW(), INTERVAL 43 DAY)),
(2, 9,3,1, 200,'COMPLETED', DATE_SUB(NOW(), INTERVAL 20 DAY), DATE_SUB(NOW(), INTERVAL 20 DAY), DATE_SUB(NOW(), INTERVAL 17 DAY)),
(3, 1,3,2,  50,'IN_TRANSIT',DATE_SUB(NOW(), INTERVAL  5 DAY), DATE_SUB(NOW(), INTERVAL  5 DAY), NULL),
(4, 5,2,1, 100,'CANCELLED', DATE_SUB(NOW(), INTERVAL 12 DAY), DATE_SUB(NOW(), INTERVAL 12 DAY), DATE_SUB(NOW(), INTERVAL 11 DAY));

INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, reference_id, txn_date, remarks) VALUES
(1, 3,'TRANSFER_OUT',-500,'TRANSFER',1, DATE_SUB(NOW(), INTERVAL 45 DAY),'Transfer shipped'),
(2, 3,'TRANSFER_IN',  500,'TRANSFER',1, DATE_SUB(NOW(), INTERVAL 43 DAY),'Transfer received'),
(3, 9,'TRANSFER_OUT',-200,'TRANSFER',2, DATE_SUB(NOW(), INTERVAL 20 DAY),'Transfer shipped'),
(1, 9,'TRANSFER_IN',  200,'TRANSFER',2, DATE_SUB(NOW(), INTERVAL 17 DAY),'Transfer received'),
(3, 1,'TRANSFER_OUT', -50,'TRANSFER',3, DATE_SUB(NOW(), INTERVAL  5 DAY),'Transfer shipped'),
(2, 5,'TRANSFER_OUT',-100,'TRANSFER',4, DATE_SUB(NOW(), INTERVAL 12 DAY),'Transfer shipped'),
(2, 5,'TRANSFER_IN',  100,'TRANSFER',4, DATE_SUB(NOW(), INTERVAL 11 DAY),'Transfer cancelled - stock returned');

-- Issues (dispatches to customers)
INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, txn_date, remarks) VALUES
(1, 1,'ISSUE', -250,'ISSUE', DATE_SUB(NOW(), INTERVAL 90 DAY),'Dispatch SO-1001'),
(1, 1,'ISSUE', -110,'ISSUE', DATE_SUB(NOW(), INTERVAL 20 DAY),'Dispatch SO-1018'),
(1, 2,'ISSUE', -200,'ISSUE', DATE_SUB(NOW(), INTERVAL 70 DAY),'Dispatch SO-1005'),
(1, 2,'ISSUE',  -60,'ISSUE', DATE_SUB(NOW(), INTERVAL 10 DAY),'Dispatch SO-1022'),
(1, 3,'ISSUE',-1000,'ISSUE', DATE_SUB(NOW(), INTERVAL 60 DAY),'Dispatch SO-1008'),
(1, 3,'ISSUE', -300,'ISSUE', DATE_SUB(NOW(), INTERVAL 15 DAY),'Dispatch SO-1020'),
(1, 4,'ISSUE',  -60,'ISSUE', DATE_SUB(NOW(), INTERVAL 50 DAY),'Dispatch SO-1010'),
(1, 9,'ISSUE',  -40,'ISSUE', DATE_SUB(NOW(), INTERVAL  5 DAY),'Dispatch SO-1025'),
(2, 3,'ISSUE', -150,'ISSUE', DATE_SUB(NOW(), INTERVAL 20 DAY),'Dispatch SO-1017'),
(2, 5,'ISSUE', -900,'ISSUE', DATE_SUB(NOW(), INTERVAL 40 DAY),'Dispatch SO-1012'),
(2, 5,'ISSUE', -430,'ISSUE', DATE_SUB(NOW(), INTERVAL 10 DAY),'Dispatch SO-1023'),
(2, 6,'ISSUE', -120,'ISSUE', DATE_SUB(NOW(), INTERVAL 30 DAY),'Dispatch SO-1014'),
(2, 7,'ISSUE', -500,'ISSUE', DATE_SUB(NOW(), INTERVAL 35 DAY),'Dispatch SO-1013'),
(2, 7,'ISSUE', -150,'ISSUE', DATE_SUB(NOW(), INTERVAL  5 DAY),'Dispatch SO-1026'),
(2, 8,'ISSUE', -175,'ISSUE', DATE_SUB(NOW(), INTERVAL 25 DAY),'Dispatch SO-1016'),
(3, 9,'ISSUE', -900,'ISSUE', DATE_SUB(NOW(), INTERVAL 30 DAY),'Dispatch SO-1015'),
(3, 9,'ISSUE', -200,'ISSUE', DATE_SUB(NOW(), INTERVAL  8 DAY),'Dispatch SO-1024'),
(3,10,'ISSUE',  -70,'ISSUE', DATE_SUB(NOW(), INTERVAL 20 DAY),'Dispatch SO-1019'),
(3, 1,'ISSUE', -100,'ISSUE', DATE_SUB(NOW(), INTERVAL 10 DAY),'Dispatch SO-1021'),
(3, 2,'ISSUE',  -90,'ISSUE', DATE_SUB(NOW(), INTERVAL  9 DAY),'Dispatch SO-1021');

-- Adjustments (history): record + ledger entry
INSERT INTO stock_adjustments (adjustment_id, warehouse_id, product_id, adjustment_type, qty, reason_code, adjusted_by, adjusted_at, notes) VALUES
(1,1,4,'DECREASE', 5,'DAMAGED',         'Ravi',  DATE_SUB(NOW(), INTERVAL 30 DAY),'Water leak near rack B2'),
(2,2,6,'DECREASE', 4,'LOST',            'Suman', DATE_SUB(NOW(), INTERVAL 20 DAY),'Missing after cycle count'),
(3,3,9,'INCREASE',10,'COUNT_CORRECTION','Farhan',DATE_SUB(NOW(), INTERVAL 14 DAY),'Physical count was higher');

INSERT INTO stock_ledger (warehouse_id, product_id, movement_type, qty_change, reference_type, reference_id, txn_date, remarks)
SELECT a.warehouse_id, a.product_id,
       IF(a.adjustment_type = 'INCREASE', 'ADJUSTMENT_IN', 'ADJUSTMENT_OUT'),
       IF(a.adjustment_type = 'INCREASE', a.qty, -a.qty),
       'ADJUSTMENT', a.adjustment_id, a.adjusted_at, a.reason_code
  FROM stock_adjustments a
 ORDER BY a.adjusted_at;

-- Status history for the purchase orders created above
INSERT INTO po_status_history (po_id, old_status, new_status, changed_at)
SELECT po_id, NULL, status, DATE_SUB(NOW(), INTERVAL DATEDIFF(CURDATE(), order_date) DAY)
  FROM purchase_orders;

-- =====================================================================
-- PART 4: VIEWS (the reports)
-- =====================================================================

-- 4.1 Warehouse stock balance (window function for % of warehouse value)
CREATE OR REPLACE VIEW vw_warehouse_stock_balance AS
SELECT w.warehouse_code,
       w.warehouse_name,
       p.sku,
       p.product_name,
       p.category,
       ws.qty_on_hand,
       p.unit_cost,
       ROUND(ws.qty_on_hand * p.unit_cost, 2) AS stock_value,
       ROUND(100 * ws.qty_on_hand * p.unit_cost
             / NULLIF(SUM(ws.qty_on_hand * p.unit_cost) OVER (PARTITION BY ws.warehouse_id), 0), 2) AS pct_of_warehouse_value,
       ws.last_movement_at
  FROM warehouse_stock ws
  JOIN warehouses w ON w.warehouse_id = ws.warehouse_id
  JOIN products   p ON p.product_id   = ws.product_id;

-- 4.2 Stock movement ledger with a running balance
CREATE OR REPLACE VIEW vw_stock_ledger_report AS
SELECT l.ledger_id,
       l.txn_date,
       w.warehouse_code,
       p.sku,
       p.product_name,
       l.movement_type,
       CASE WHEN l.qty_change > 0 THEN  l.qty_change ELSE 0 END AS qty_in,
       CASE WHEN l.qty_change < 0 THEN -l.qty_change ELSE 0 END AS qty_out,
       SUM(l.qty_change) OVER (PARTITION BY l.warehouse_id, l.product_id
                               ORDER BY l.txn_date, l.ledger_id
                               ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_balance,
       l.reference_type,
       l.reference_id,
       l.remarks
  FROM stock_ledger l
  JOIN warehouses w ON w.warehouse_id = l.warehouse_id
  JOIN products   p ON p.product_id   = l.product_id;

-- 4.3 Purchase order tracker (outstanding quantity and overdue days)
CREATE OR REPLACE VIEW vw_po_tracker AS
SELECT po.po_number,
       s.supplier_name,
       w.warehouse_code,
       po.status,
       po.order_date,
       po.expected_date,
       SUM(poi.qty_ordered)                       AS qty_ordered,
       SUM(poi.qty_received)                      AS qty_received,
       SUM(poi.qty_ordered - poi.qty_received)    AS qty_outstanding,
       ROUND(100 * SUM(poi.qty_received) / SUM(poi.qty_ordered), 1) AS completion_pct,
       po.total_amount,
       CASE WHEN po.status IN ('APPROVED','PARTIALLY_RECEIVED') AND po.expected_date < CURDATE()
            THEN DATEDIFF(CURDATE(), po.expected_date) ELSE 0 END AS days_overdue
  FROM purchase_orders po
  JOIN suppliers   s ON s.supplier_id  = po.supplier_id
  JOIN warehouses  w ON w.warehouse_id = po.warehouse_id
  JOIN purchase_order_items poi ON poi.po_id = po.po_id
 GROUP BY po.po_id, po.po_number, s.supplier_name, w.warehouse_code, po.status,
          po.order_date, po.expected_date, po.total_amount;

-- 4.4 Supplier performance (CTEs + RANK)
CREATE OR REPLACE VIEW vw_supplier_performance AS
WITH receipt_dates AS (
    SELECT po_id, MAX(receipt_date) AS last_receipt
      FROM goods_receipts
     GROUP BY po_id
), po_qty AS (
    SELECT po_id, SUM(qty_ordered) AS units_ordered, SUM(qty_received) AS units_received
      FROM purchase_order_items
     GROUP BY po_id
), po_quality AS (
    SELECT gr.po_id, SUM(gri.qty_accepted) AS accepted, SUM(gri.qty_rejected) AS rejected
      FROM goods_receipt_items gri
      JOIN goods_receipts gr ON gr.receipt_id = gri.receipt_id
     GROUP BY gr.po_id
), supplier_stats AS (
    SELECT s.supplier_id,
           s.supplier_name,
           COUNT(po.po_id)                                                AS total_pos,
           SUM(CASE WHEN po.status = 'RECEIVED' THEN 1 ELSE 0 END)         AS completed_pos,
           SUM(CASE WHEN po.status = 'RECEIVED'
                     AND DATE(rd.last_receipt) <= po.expected_date THEN 1 ELSE 0 END) AS on_time_pos,
           ROUND(AVG(CASE WHEN po.status = 'RECEIVED'
                          THEN DATEDIFF(rd.last_receipt, po.order_date) END), 1) AS avg_lead_time_days,
           COALESCE(SUM(q.units_ordered), 0)   AS units_ordered,
           COALESCE(SUM(q.units_received), 0)  AS units_received,
           COALESCE(SUM(pq.rejected), 0)       AS units_rejected,
           ROUND(100 * SUM(CASE WHEN po.status = 'RECEIVED'
                                 AND DATE(rd.last_receipt) <= po.expected_date THEN 1 ELSE 0 END)
                 / NULLIF(SUM(CASE WHEN po.status = 'RECEIVED' THEN 1 ELSE 0 END), 0), 1) AS on_time_pct,
           ROUND(100 * SUM(q.units_received) / NULLIF(SUM(q.units_ordered), 0), 1)         AS fill_rate_pct,
           ROUND(100 * SUM(pq.rejected) / NULLIF(SUM(pq.accepted) + SUM(pq.rejected), 0), 2) AS reject_rate_pct
      FROM suppliers s
      LEFT JOIN purchase_orders po ON po.supplier_id = s.supplier_id
                                  AND po.status IN ('APPROVED','PARTIALLY_RECEIVED','RECEIVED')
      LEFT JOIN receipt_dates rd   ON rd.po_id = po.po_id
      LEFT JOIN po_qty q           ON q.po_id  = po.po_id
      LEFT JOIN po_quality pq      ON pq.po_id = po.po_id
     GROUP BY s.supplier_id, s.supplier_name
)
SELECT st.*,
       RANK() OVER (ORDER BY st.on_time_pct DESC, st.reject_rate_pct ASC) AS performance_rank
  FROM supplier_stats st;

-- 4.5 Inventory aging (FIFO layers: the stock on hand is made of the NEWEST receipts)
CREATE OR REPLACE VIEW vw_inventory_aging AS
WITH inbound AS (
    SELECT l.ledger_id, l.warehouse_id, l.product_id, l.txn_date,
           l.qty_change AS layer_qty, l.unit_cost,
           COALESCE(SUM(l.qty_change) OVER (PARTITION BY l.warehouse_id, l.product_id
                                            ORDER BY l.txn_date DESC, l.ledger_id DESC
                                            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS newer_qty
      FROM stock_ledger l
     WHERE l.qty_change > 0
), layers AS (
    SELECT i.warehouse_id, i.product_id, i.txn_date, i.unit_cost,
           LEAST(i.layer_qty, GREATEST(ws.qty_on_hand - i.newer_qty, 0)) AS remaining_qty
      FROM inbound i
      JOIN warehouse_stock ws ON ws.warehouse_id = i.warehouse_id
                             AND ws.product_id   = i.product_id
)
SELECT w.warehouse_code,
       p.sku,
       p.product_name,
       la.txn_date                                  AS received_on,
       DATEDIFF(CURDATE(), la.txn_date)             AS age_days,
       CASE WHEN DATEDIFF(CURDATE(), la.txn_date) <= 30  THEN '0-30 days'
            WHEN DATEDIFF(CURDATE(), la.txn_date) <= 60  THEN '31-60 days'
            WHEN DATEDIFF(CURDATE(), la.txn_date) <= 90  THEN '61-90 days'
            WHEN DATEDIFF(CURDATE(), la.txn_date) <= 120 THEN '91-120 days'
            ELSE '120+ days' END                    AS age_bucket,
       la.remaining_qty,
       ROUND(la.remaining_qty * la.unit_cost, 2)    AS stock_value
  FROM layers la
  JOIN warehouses w ON w.warehouse_id = la.warehouse_id
  JOIN products   p ON p.product_id   = la.product_id
 WHERE la.remaining_qty > 0;

-- 4.6 Reorder list (stock on hand + stock already on order <= reorder level)
CREATE OR REPLACE VIEW vw_reorder_list AS
SELECT ws.warehouse_id,
       w.warehouse_code,
       w.warehouse_name,
       p.product_id,
       p.sku,
       p.product_name,
       ws.qty_on_hand,
       COALESCE(oo.qty_on_order, 0)                       AS qty_on_order,
       (ws.qty_on_hand + COALESCE(oo.qty_on_order, 0))    AS projected_qty,
       p.reorder_level,
       p.reorder_qty,
       p.preferred_supplier_id                            AS supplier_id,
       s.supplier_name,
       CASE WHEN ws.qty_on_hand = 0                 THEN 'OUT OF STOCK'
            WHEN ws.qty_on_hand <= p.reorder_level / 2 THEN 'CRITICAL'
            ELSE 'LOW' END                                AS urgency
  FROM warehouse_stock ws
  JOIN products   p ON p.product_id   = ws.product_id
  JOIN warehouses w ON w.warehouse_id = ws.warehouse_id
  JOIN suppliers  s ON s.supplier_id  = p.preferred_supplier_id
  LEFT JOIN (SELECT po.warehouse_id, poi.product_id,
                    SUM(poi.qty_ordered - poi.qty_received) AS qty_on_order
               FROM purchase_orders po
               JOIN purchase_order_items poi ON poi.po_id = po.po_id
              WHERE po.status IN ('DRAFT','APPROVED','PARTIALLY_RECEIVED')
              GROUP BY po.warehouse_id, poi.product_id) oo
         ON oo.warehouse_id = ws.warehouse_id AND oo.product_id = ws.product_id
 WHERE p.is_active = 1
   AND w.is_active = 1
   AND (ws.qty_on_hand + COALESCE(oo.qty_on_order, 0)) <= p.reorder_level;

-- 4.7 Transfer history
CREATE OR REPLACE VIEW vw_transfer_history AS
SELECT t.transfer_id,
       p.sku,
       p.product_name,
       wf.warehouse_code AS from_warehouse,
       wt.warehouse_code AS to_warehouse,
       t.qty,
       t.status,
       t.shipped_at,
       t.closed_at,
       TIMESTAMPDIFF(HOUR, t.shipped_at, COALESCE(t.closed_at, NOW())) AS transit_hours,
       CASE WHEN t.status = 'IN_TRANSIT'
                 AND TIMESTAMPDIFF(HOUR, t.shipped_at, NOW()) > 72 THEN 'DELAYED'
            WHEN t.status = 'IN_TRANSIT' THEN 'ON THE WAY'
            WHEN t.status = 'COMPLETED'  THEN 'DELIVERED'
            ELSE 'CANCELLED' END AS transfer_flag
  FROM stock_transfers t
  JOIN products   p  ON p.product_id    = t.product_id
  JOIN warehouses wf ON wf.warehouse_id = t.from_warehouse_id
  JOIN warehouses wt ON wt.warehouse_id = t.to_warehouse_id;

-- 4.8 Stock reconciliation (balance table vs ledger)
CREATE OR REPLACE VIEW vw_stock_reconciliation AS
SELECT w.warehouse_code,
       p.sku,
       p.product_name,
       COALESCE(ws.qty_on_hand, 0)                        AS recorded_qty,
       l.ledger_qty,
       COALESCE(ws.qty_on_hand, 0) - l.ledger_qty         AS difference,
       CASE WHEN COALESCE(ws.qty_on_hand, 0) = l.ledger_qty THEN 'OK' ELSE 'MISMATCH' END AS recon_status
  FROM (SELECT warehouse_id, product_id, CAST(SUM(qty_change) AS SIGNED) AS ledger_qty
          FROM stock_ledger
         GROUP BY warehouse_id, product_id) l
  JOIN warehouses w ON w.warehouse_id = l.warehouse_id
  JOIN products   p ON p.product_id   = l.product_id
  LEFT JOIN warehouse_stock ws ON ws.warehouse_id = l.warehouse_id
                              AND ws.product_id   = l.product_id;

-- =====================================================================
-- PART 5: REPORT QUERIES  (run one at a time: click inside a query, Ctrl+Enter)
-- =====================================================================

-- R1. Warehouse stock balance
SELECT * FROM vw_warehouse_stock_balance ORDER BY warehouse_code, stock_value DESC;

-- R1b. Warehouse totals and capacity used
SELECT w.warehouse_name,
       SUM(ws.qty_on_hand)                       AS total_units,
       w.capacity_units,
       ROUND(100 * SUM(ws.qty_on_hand) / w.capacity_units, 1) AS capacity_used_pct,
       ROUND(SUM(ws.qty_on_hand * p.unit_cost), 2) AS total_stock_value
  FROM warehouse_stock ws
  JOIN warehouses w ON w.warehouse_id = ws.warehouse_id
  JOIN products   p ON p.product_id   = ws.product_id
 GROUP BY w.warehouse_id, w.warehouse_name, w.capacity_units
 ORDER BY total_stock_value DESC;

-- R1c. Each product across all warehouses (pivot with CASE)
SELECT p.sku, p.product_name,
       SUM(CASE WHEN w.warehouse_code = 'WH-CHN' THEN ws.qty_on_hand ELSE 0 END) AS chennai,
       SUM(CASE WHEN w.warehouse_code = 'WH-BLR' THEN ws.qty_on_hand ELSE 0 END) AS bengaluru,
       SUM(CASE WHEN w.warehouse_code = 'WH-MUM' THEN ws.qty_on_hand ELSE 0 END) AS mumbai,
       SUM(ws.qty_on_hand) AS total_units
  FROM warehouse_stock ws
  JOIN products   p ON p.product_id   = ws.product_id
  JOIN warehouses w ON w.warehouse_id = ws.warehouse_id
 GROUP BY p.product_id, p.sku, p.product_name
 ORDER BY p.sku;

-- R2. Stock movement ledger for one product (with running balance)
SELECT * FROM vw_stock_ledger_report
 WHERE sku = 'P-1001'
 ORDER BY warehouse_code, txn_date, ledger_id;

-- R2b. Movement summary by month and type
SELECT DATE_FORMAT(txn_date, '%Y-%m') AS txn_month,
       movement_type,
       COUNT(*)        AS movements,
       SUM(qty_in)     AS units_in,
       SUM(qty_out)    AS units_out
  FROM vw_stock_ledger_report
 GROUP BY DATE_FORMAT(txn_date, '%Y-%m'), movement_type
 ORDER BY txn_month, movement_type;

-- R3. Supplier performance
SELECT * FROM vw_supplier_performance ORDER BY performance_rank;

-- R3b. Purchase order tracker (look at days_overdue)
SELECT * FROM vw_po_tracker ORDER BY po_number;

-- R4. Aging inventory by warehouse and age bucket
SELECT warehouse_code, age_bucket,
       SUM(remaining_qty) AS units,
       SUM(stock_value)   AS stock_value
  FROM vw_inventory_aging
 GROUP BY warehouse_code, age_bucket
 ORDER BY warehouse_code, MIN(age_days);

-- R4b. Oldest stock first (slow-moving candidates)
SELECT * FROM vw_inventory_aging WHERE age_days > 60 ORDER BY age_days DESC;

-- R5. Reorder list
SELECT * FROM vw_reorder_list ORDER BY urgency, warehouse_code, sku;

-- R6. Transfer history
SELECT * FROM vw_transfer_history ORDER BY transfer_id;

-- R7. Stock reconciliation (every row should say OK)
SELECT * FROM vw_stock_reconciliation ORDER BY warehouse_code, sku;

-- R8. ABC analysis of issued stock (window functions: cumulative % of issue value)
WITH issue_usage AS (
    SELECT p.sku, p.product_name,
           SUM(-l.qty_change) AS units_issued,
           SUM((-l.qty_change) * l.unit_cost) AS issue_value
      FROM stock_ledger l
      JOIN products p ON p.product_id = l.product_id
     WHERE l.movement_type = 'ISSUE'
     GROUP BY p.product_id, p.sku, p.product_name
), ranked AS (
    SELECT iu.*,
           ROUND(100 * SUM(iu.issue_value) OVER (ORDER BY iu.issue_value DESC
                                                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
                 / SUM(iu.issue_value) OVER (), 2) AS cumulative_pct
      FROM issue_usage iu
)
SELECT sku, product_name, units_issued, ROUND(issue_value, 2) AS issue_value, cumulative_pct,
       CASE WHEN cumulative_pct <= 80 THEN 'A'
            WHEN cumulative_pct <= 95 THEN 'B'
            ELSE 'C' END AS abc_class
  FROM ranked
 ORDER BY issue_value DESC;

-- R9. Adjustments by reason
SELECT r.reason_code, r.description,
       COUNT(*) AS adjustments,
       SUM(CASE WHEN a.adjustment_type = 'INCREASE' THEN a.qty ELSE -a.qty END) AS net_units
  FROM stock_adjustments a
  JOIN adjustment_reasons r ON r.reason_code = a.reason_code
 GROUP BY r.reason_code, r.description
 ORDER BY adjustments DESC;

-- =====================================================================
-- PART 6: DEMO OF PROCEDURES, TRIGGERS & TRANSACTIONS
-- Run these ONE BY ONE (Ctrl+Enter), in the same Workbench tab.
-- =====================================================================

-- D1. Create a purchase order for 300 bolts and 300 nuts (supplier 1, Chennai warehouse)
CALL sp_create_po(1, 1, '[{"product_id":1,"qty":300},{"product_id":2,"qty":300}]', NULL, @po_id);
SELECT @po_id AS new_po_id;
SELECT * FROM vw_po_tracker WHERE status = 'DRAFT';

-- D2. Approve it
CALL sp_approve_po(@po_id);

-- D3. Receive HALF of every line (1 unit rejected per line): PO becomes PARTIALLY_RECEIVED
SET @items = (SELECT JSON_ARRAYAGG(JSON_OBJECT('po_item_id', po_item_id,
                                               'qty', qty_ordered DIV 2,
                                               'rejected', 1))
                FROM purchase_order_items WHERE po_id = @po_id);
CALL sp_receive_goods(@po_id, @items, 'Ravi', @receipt_id);
SELECT * FROM vw_po_tracker WHERE po_number = (SELECT po_number FROM purchase_orders WHERE po_id = @po_id);
SELECT * FROM warehouse_stock WHERE warehouse_id = 1 AND product_id IN (1, 2);

-- D4. Receive the rest: PO becomes RECEIVED
SET @items = (SELECT JSON_ARRAYAGG(JSON_OBJECT('po_item_id', po_item_id,
                                               'qty', qty_ordered - qty_received))
                FROM purchase_order_items WHERE po_id = @po_id);
CALL sp_receive_goods(@po_id, @items, 'Ravi', @receipt_id);
SELECT * FROM po_status_history WHERE po_id = @po_id ORDER BY history_id;

-- D5. Transfer 100 cardboard boxes Bengaluru -> Chennai, then receive the old in-transit transfer #3
CALL sp_create_transfer(3, 2, 1, 100, @transfer_id);
SELECT * FROM vw_transfer_history ORDER BY transfer_id;
CALL sp_receive_transfer(@transfer_id);
CALL sp_receive_transfer(3);
SELECT * FROM vw_transfer_history ORDER BY transfer_id;

-- D6. Issue stock and adjust stock
CALL sp_issue_stock(1, 1, 10, 'SO-2001');
CALL sp_adjust_stock(1, 4, 'DECREASE', 3, 'DAMAGED', 'Ravi', 'Torn rolls');
SELECT * FROM vw_stock_ledger_report WHERE warehouse_code = 'WH-CHN' ORDER BY ledger_id DESC LIMIT 5;

-- D7. Generate reorder purchase orders automatically
SELECT * FROM vw_reorder_list;
CALL sp_generate_reorder_pos(@new_pos);
SELECT @new_pos AS draft_pos_created;
SELECT * FROM vw_po_tracker WHERE status = 'DRAFT';

-- D8. Reconciliation: damage a balance on purpose, find it, fix it from the ledger
UPDATE warehouse_stock SET qty_on_hand = qty_on_hand + 7 WHERE warehouse_id = 1 AND product_id = 1;
SELECT * FROM vw_stock_reconciliation WHERE recon_status = 'MISMATCH';
CALL sp_reconcile_stock();
SELECT * FROM vw_stock_reconciliation WHERE recon_status = 'MISMATCH';    -- now empty

-- D9. Error demos: each of these SHOULD fail with a clear message (that proves the rules work)
-- CALL sp_issue_stock(3, 10, 5000, 'SO-9999');                      -- Insufficient stock
-- UPDATE stock_ledger SET qty_change = 1 WHERE ledger_id = 1;       -- Ledger entries cannot be changed
-- DELETE FROM stock_ledger WHERE ledger_id = 1;                     -- Ledger entries cannot be deleted
-- CALL sp_approve_po(1);                                            -- Only DRAFT orders can be approved
-- CALL sp_create_transfer(1, 1, 1, 10, @x);                         -- Same source and destination
-- CALL sp_receive_transfer(1);                                      -- Transfer already completed
-- UPDATE purchase_orders SET status = 'DRAFT' WHERE po_id = 7;      -- Cannot go back to DRAFT

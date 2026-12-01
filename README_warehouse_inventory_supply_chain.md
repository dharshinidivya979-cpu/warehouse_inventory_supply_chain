# Warehouse Inventory & Supply Chain (MySQL)

An advanced-level SQL project that tracks inventory across several warehouses, supplier purchases, goods receiving, transfers, adjustments and replenishment. Stock is managed with a **ledger-style design**. Everything is built with plain SQL in MySQL Workbench. There is no application layer.

- **Database name:** `warehouse_db`
- **Script:** `warehouse_inventory_supply_chain.sql` (one file: schema, triggers, procedures, sample data, views, reports, demos)
- **Requires:** MySQL 8.0.16 or higher

## Business goal

Track inventory across locations, supplier purchases, stock movement and replenishment.

## The main idea: ledger-style inventory

- `stock_ledger` is the single source of truth. Every movement (receipt, issue, transfer out/in, adjustment) is one row with a signed quantity: + adds stock, - removes stock.
- `warehouse_stock` is a balance table. A trigger updates it from the ledger, so nobody edits it by hand.
- The ledger is append-only. Edits and deletes are blocked by triggers, so mistakes are fixed with a correcting entry.
- Negative stock is blocked with a clear error message.
- **Reconciliation** proves that the balance table equals the ledger total for every product and warehouse. `sp_reconcile_stock` fixes any mismatch, because the ledger is the truth.

## What is inside

| Part | Count | Names |
|---|---|---|
| Tables | 13 | `suppliers`, `products`, `warehouses`, `warehouse_stock`, `purchase_orders`, `purchase_order_items`, `po_status_history`, `goods_receipts`, `goods_receipt_items`, `stock_transfers`, `adjustment_reasons`, `stock_adjustments`, `stock_ledger` |
| Views | 8 | `vw_warehouse_stock_balance`, `vw_stock_ledger_report`, `vw_po_tracker`, `vw_supplier_performance`, `vw_inventory_aging`, `vw_reorder_list`, `vw_transfer_history`, `vw_stock_reconciliation` |
| Triggers | 6 | `trg_ledger_bi`, `trg_ledger_ai`, `trg_ledger_bu`, `trg_ledger_bd`, `trg_po_bu`, `trg_po_au` |
| Stored procedures | 11 | `sp_create_po`, `sp_approve_po`, `sp_cancel_po`, `sp_receive_goods`, `sp_issue_stock`, `sp_adjust_stock`, `sp_create_transfer`, `sp_receive_transfer`, `sp_cancel_transfer`, `sp_reconcile_stock`, `sp_generate_reorder_pos` |

`goods_receipt_items`, `adjustment_reasons` and `po_status_history` are extra tables that hold accepted and rejected quantities per line, adjustment reason codes and the purchase order status trail.

## Core modules covered

- **Supplier and product catalogue:** `suppliers`, `products` (reorder level and reorder quantity per product)
- **Warehouse and location management:** `warehouses` (with capacity)
- **Purchase order lifecycle:** `DRAFT -> APPROVED -> PARTIALLY_RECEIVED -> RECEIVED`, or `CANCELLED` before receiving
- **Goods receiving:** full or partial receipts, with accepted and rejected quantities
- **Inter-warehouse transfer:** stock leaves the source immediately and is "in transit" until received or cancelled
- **Stock adjustment and reason tracking:** `stock_adjustments` with reason codes such as DAMAGED, LOST, FOUND
- **Reorder-level monitoring:** `vw_reorder_list` and `sp_generate_reorder_pos`

## Business rules enforced by the database

- Stock can never go below zero in any warehouse.
- Ledger entries cannot be changed or deleted.
- A purchase order cannot go back to DRAFT, and RECEIVED or CANCELLED orders are final.
- A purchase order with received goods cannot be cancelled.
- A received quantity cannot be more than the outstanding quantity.
- A transfer needs two different, active warehouses, and only IN_TRANSIT transfers can be received or cancelled.
- Movement signs are checked: receipts and transfers-in are positive; issues and transfers-out are negative.

## Advanced SQL topics demonstrated

Ledger-style inventory design, stored procedures with transactions, triggers, CTEs, window functions (running balance with `SUM() OVER`, `RANK`, cumulative percentages), FIFO inventory aging built from window-function layers, an ABC analysis, stock reconciliation, JSON input for purchase orders and receipts (`JSON_TABLE`), and `CHECK` constraints and indexes.

## How to run

1. Open MySQL Workbench and connect (host `127.0.0.1`, port `3306`, user `root`).
2. Go to **File > Open SQL Script** and select `warehouse_inventory_supply_chain.sql`.
3. Click the **lightning bolt** once (Ctrl+Shift+Enter) to run the whole file.
4. Right-click the **Schemas** panel and choose **Refresh All**. You should see `warehouse_db`.

> The script starts with `DROP DATABASE IF EXISTS warehouse_db`, so running it again resets everything.

Quick check:

```sql
USE warehouse_db;
SHOW TABLES;
SELECT * FROM vw_warehouse_stock_balance ORDER BY warehouse_code;
SELECT * FROM vw_stock_reconciliation;   -- every row should say OK
```

## Reports

Part 5 of the script holds the report queries. Click inside one query and press **Ctrl+Enter** to run just that one.

| Report | Query |
|---|---|
| Warehouse stock balance | `SELECT * FROM vw_warehouse_stock_balance;` (plus capacity used per warehouse and a product-by-warehouse pivot) |
| Stock movement ledger | `SELECT * FROM vw_stock_ledger_report WHERE sku = 'P-1001';` (with running balance) and a monthly movement summary |
| Supplier performance | `SELECT * FROM vw_supplier_performance ORDER BY performance_rank;` (on-time %, fill rate, reject rate, average lead time) |
| Purchase order tracker | `SELECT * FROM vw_po_tracker;` (outstanding quantity and days overdue) |
| Aging inventory | `SELECT * FROM vw_inventory_aging;` and the bucket summary (0-30, 31-60, 61-90, 91-120, 120+ days) |
| Reorder list | `SELECT * FROM vw_reorder_list;` |
| Transfer history | `SELECT * FROM vw_transfer_history;` |
| Stock reconciliation | `SELECT * FROM vw_stock_reconciliation;` |
| ABC analysis of issued stock | Query R8 in the script |
| Adjustments by reason | Query R9 in the script |

## Demo section (Part 6)

Run these one at a time in the same Workbench tab:

1. **D1 to D4:** create a purchase order, approve it, receive half (one unit rejected per line), then receive the rest and watch the status change
2. **D5:** create a transfer, receive it, and receive the old in-transit transfer #3
3. **D6:** issue stock and make a reason-coded adjustment
4. **D7:** automatically generate draft purchase orders from the reorder list
5. **D8:** break a balance on purpose, find it with the reconciliation view, then fix it with `sp_reconcile_stock`
6. **D9:** error demos (commented out). Remove the `--` to see the rules reject bad input

## Sample data

5 suppliers, 10 products, 3 warehouses (Chennai, Bengaluru, Mumbai), 9 purchase orders (received, partially received, overdue approved, draft and cancelled), 6 goods receipts, 4 transfers (completed, in transit, cancelled), dispatches, and 3 adjustments. Dates are relative to the day you run the script, so the aging buckets always have stock in them.

## Known limitations

- Aging treats every inbound entry (receipt, transfer-in, positive adjustment) as a new layer. A transfer therefore resets the age of the stock.
- Each transfer moves one product.
- Costing uses the product's unit cost, not a weighted average.

## Troubleshooting

- **Error 1175 (safe update mode):** the script already runs `SET SQL_SAFE_UPDATES = 0` at the top.
- **A procedure or trigger fails to create:** you ran statements one by one. Run the whole file with the lightning bolt so the `DELIMITER` lines work.
- **`@po_id` or `@transfer_id` is empty in the demos:** run the demo steps in the same query tab.

## Possible extensions

Batch and expiry tracking, weighted-average costing, multi-product transfers, bin locations, and a Python or web front end.

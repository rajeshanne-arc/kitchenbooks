-- 0078: money that has gone out and has not come back.
--
-- THREE KINDS, ONE QUESTION. A salary advance waits for payroll to pull
-- it. A loan is the same thing recovered in instalments. A vendor
-- advance recovers ITSELF — the next bill absorbs it through the FIFO
-- allocation and nobody does anything. That asymmetry is why vendors
-- need no process here and staff do.
--
-- NO NEW TABLE FOR VENDOR ADVANCES. A payment above what is owed IS the
-- record, and vendor_dues already computes the credit. A table would be
-- a second copy of the payments.
--
-- LOANS ARE ADVANCES WITH AN INSTALMENT. One nullable column, and the
-- category is DERIVED: instalment set means a loan, absent means
-- recovered in full at the next payroll. A flag somebody has to pick
-- correctly would drift from the recovery that actually happens.
--
-- WHY THE P&L IS ALREADY SAFE, recorded here because the next reader
-- will worry about double-counting and should not have to re-derive it:
--   labour_cost_by_section accrues wages from ATTENDANCE x base_salary
--     and never reads net_payable, so a recovery reduces what is handed
--     over and does not touch the P&L.
--   cash_vouchers reach the P&L only through is_stock_purchase and
--     is_casual_labour. An advance voucher carries neither, so it is
--     invisible to profit and visible in cash — correct, and true only
--     while the form writes no expenses row alongside it. THAT is the
--     assertion to hold.
--   a vendor advance is a payment; payments never enter the P&L.

alter table staff_advances
  add column instalment numeric check (instalment is null or instalment > 0),
  add column expected_end date,
  add column approved_request_id uuid,
  add constraint staff_advances_request_fk
    foreign key (restaurant_id, approved_request_id)
    references approval_requests (restaurant_id, id);

comment on column staff_advances.instalment is
  'set = a loan, recovered this much per payroll. null = an advance, recovered in full next payroll.';
comment on column staff_advances.expected_end is
  'when the last instalment is due, so a missed month is visible as a gap rather than a silence.';

alter table cash_vouchers
  add column staff_advance_id uuid,
  add constraint cash_vouchers_advance_fk
    foreign key (restaurant_id, staff_advance_id)
    references staff_advances (restaurant_id, id);

comment on column cash_vouchers.staff_advance_id is
  'a voucher that handed over an advance. The voucher is the money leaving the drawer; the advance is what it created. Such a voucher must NOT also write an expenses row — it is a receivable, not a cost.';

alter table approval_requests drop constraint approval_requests_kind_check;
alter table approval_requests add constraint approval_requests_kind_check
  check (kind in ('discard','merge','reopen_period','payment','advance','other'));

grant insert (instalment, expected_end, approved_request_id) on staff_advances to kb_app;
grant update (instalment, expected_end) on staff_advances to kb_app;
grant insert (staff_advance_id) on cash_vouchers to kb_app;

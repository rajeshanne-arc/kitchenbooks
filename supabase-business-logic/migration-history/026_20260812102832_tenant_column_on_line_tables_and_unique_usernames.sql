-- 0023: prepare for blanket RLS.
--
-- WHY DENORMALISE rather than write parent-subquery policies: a policy
-- of the form `exists (select 1 from purchases ...)` runs per row, on
-- every read, forever. One column each, backfilled from the parent and
-- NOT NULL, makes the policy uniform across every table and free at read
-- time. The cost is that line and parent could disagree — so a gate
-- asserts they never do, and it was written before this backfill ran.
--
-- 14 tables, not 15: purchase_line_shorts already carries restaurant_id.

alter table purchase_lines        add column restaurant_id uuid references restaurants(id);
alter table issue_lines           add column restaurant_id uuid references restaurants(id);
alter table return_lines          add column restaurant_id uuid references restaurants(id);
alter table vendor_return_lines   add column restaurant_id uuid references restaurants(id);
alter table indent_lines          add column restaurant_id uuid references restaurants(id);
alter table stock_count_lines     add column restaurant_id uuid references restaurants(id);
alter table kitchen_closing_lines add column restaurant_id uuid references restaurants(id);
alter table recipe_lines          add column restaurant_id uuid references restaurants(id);
alter table pos_lines             add column restaurant_id uuid references restaurants(id);
alter table off_book_lines        add column restaurant_id uuid references restaurants(id);
alter table payroll_lines         add column restaurant_id uuid references restaurants(id);
alter table settlement_deductions add column restaurant_id uuid references restaurants(id);
alter table statement_lines       add column restaurant_id uuid references restaurants(id);
alter table catering_expenses     add column restaurant_id uuid references restaurants(id);

update purchase_lines l        set restaurant_id = p.restaurant_id from purchases p            where p.id = l.purchase_id;
update issue_lines l           set restaurant_id = p.restaurant_id from issues p               where p.id = l.issue_id;
update return_lines l          set restaurant_id = p.restaurant_id from returns p              where p.id = l.return_id;
update vendor_return_lines l   set restaurant_id = p.restaurant_id from vendor_returns p       where p.id = l.vendor_return_id;
update indent_lines l          set restaurant_id = p.restaurant_id from indents p              where p.id = l.indent_id;
update stock_count_lines l     set restaurant_id = p.restaurant_id from stock_counts p         where p.id = l.count_id;
update kitchen_closing_lines l set restaurant_id = p.restaurant_id from kitchen_closings p     where p.id = l.closing_id;
update recipe_lines l          set restaurant_id = p.restaurant_id from recipes p              where p.id = l.recipe_id;
update pos_lines l             set restaurant_id = p.restaurant_id from pos_orders p           where p.id = l.order_id;
update off_book_lines l        set restaurant_id = p.restaurant_id from off_book_orders p      where p.id = l.off_book_id;
update payroll_lines l         set restaurant_id = p.restaurant_id from payroll_runs p         where p.id = l.run_id;
update settlement_deductions l set restaurant_id = p.restaurant_id from partner_settlements p  where p.id = l.settlement_id;
update statement_lines l       set restaurant_id = p.restaurant_id from statements p           where p.id = l.statement_id;
update catering_expenses l     set restaurant_id = p.restaurant_id from catering_events p      where p.id = l.catering_id;

alter table purchase_lines        alter column restaurant_id set not null;
alter table issue_lines           alter column restaurant_id set not null;
alter table return_lines          alter column restaurant_id set not null;
alter table vendor_return_lines   alter column restaurant_id set not null;
alter table indent_lines          alter column restaurant_id set not null;
alter table stock_count_lines     alter column restaurant_id set not null;
alter table kitchen_closing_lines alter column restaurant_id set not null;
alter table recipe_lines          alter column restaurant_id set not null;
alter table pos_lines             alter column restaurant_id set not null;
alter table off_book_lines        alter column restaurant_id set not null;
alter table payroll_lines         alter column restaurant_id set not null;
alter table settlement_deductions alter column restaurant_id set not null;
alter table statement_lines       alter column restaurant_id set not null;
alter table catering_expenses     alter column restaurant_id set not null;

grant insert (restaurant_id) on purchase_lines, issue_lines, return_lines,
  vendor_return_lines, indent_lines, stock_count_lines, kitchen_closing_lines,
  recipe_lines, pos_lines, off_book_lines, payroll_lines,
  settlement_deductions, statement_lines, catering_expenses to kb_app;

-- A person belongs to exactly one restaurant. Two tenants could both
-- hold "owner" under the old (restaurant_id, username) index while login
-- could not tell them apart. The alternatives — a subdomain per tenant,
-- or a tenant code typed at login — add friction for a cashier on a
-- phone at midnight. If multi-outlet owners ever matter, a memberships
-- table is the answer, not a compound login.
drop index if exists app_users_username_uq;
create unique index app_users_username_uq on app_users (lower(username));

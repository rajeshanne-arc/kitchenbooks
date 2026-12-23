-- 0020: which departments can receive stock, and open indents as drafts.

-- receives_stock, exactly parallel to codes_dishes.
-- Default = every kitchen department, plus Service (napkins, cutlery),
-- Housekeeping (cleaning supplies) and Management (office items —
-- an owner taking stationery through the store is better recorded than
-- done off-book). Staff Food and KST receive because staff food is a
-- real consumption line in the P&L.
-- Store, Accounts, Valet and Security do not: issuing from the store to
-- the store is the bug that prompted this.
alter table sections add column receives_stock boolean not null default false;
update sections set receives_stock = true
  where dept_kind = 'kitchen' or code in ('SV','HK','MG');
grant update (receives_stock) on sections to kb_app;

-- An open indent is a DRAFT. Its lines describe an intention, not an
-- occurrence, so they may be corrected in place — the same reasoning
-- that made recipe_lines and reconciliation_matches exceptions.
-- The mutable window is bounded: the app freezes the indent the moment
-- any issue carries its indent_id, because editing after that would
-- falsify what was asked and destroy the gap's meaning.
-- THE RULE, for AGENTS.md: a record is editable only while it asserts
-- an intention AND nothing depends on it yet. Once anything reads it as
-- history, it freezes and corrections become reversals.
grant update (qty_requested) on indent_lines to kb_app;
grant delete on indent_lines to kb_app;
grant update (indent_date, session, section_id) on indents to kb_app;

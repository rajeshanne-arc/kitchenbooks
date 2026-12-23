CREATE VIEW public.reorder_due WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.item_id,
    s.code,
    s.name,
    s.category,
    s.purchase_unit,
    s.on_hand_qty,
    i.reorder_level,
    i.par_level,
    (COALESCE(i.par_level, i.reorder_level) - s.on_hand_qty) AS suggested_qty,
    v.name AS usual_vendor,
    v.id AS vendor_id,
    s.issue_cost
   FROM ((public.stock_on_hand s
     JOIN public.items i ON ((i.id = s.item_id)))
     LEFT JOIN public.vendors v ON ((v.id = i.default_vendor_id)))
  WHERE ((i.status = 'active'::text) AND (i.reorder_level IS NOT NULL) AND (s.on_hand_qty <= i.reorder_level));

// The kinds a partner can be. The database holds the same two in a CHECK on
// partners.kind; this list exists so the form offers them and the server can
// refuse anything else in words rather than with a constraint name.
export const PARTNER_KINDS = ['Delivery', 'Booking'] as const
export type PartnerKind = (typeof PARTNER_KINDS)[number]

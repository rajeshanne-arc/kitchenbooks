-- 0080: what a request can be ABOUT, enumerated.
--
-- entity_type has been free text since the table was created, so 'staff'
-- could be stored without anything knowing it existed — and the app's
-- APPROVAL_ENTITIES list, which has no staff member, would have had no
-- name for the subject. Claude Code found this while writing the words
-- for kind='advance': the outcomes query joins items and vendors only,
-- so a staff-subject advance renders with no name at all.
--
-- A CHECK makes the set derivable the same way the kind CHECK already
-- is — which is what let the kinds gate fire the moment 'advance' was
-- added without a sentence. Free text cannot be derived from, so
-- nothing could have fired here.
--
-- 'staff' is added because an advance or a loan is ABOUT a person.

alter table approval_requests
  add constraint approval_requests_entity_type_check
  check (entity_type in ('item','vendor','recipe','staff',
                         'account','meter','location','list_value'));

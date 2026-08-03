-- =============================================================================
-- 20260804000300_documents_update.sql
--
-- `documents` had RLS enabled and no UPDATE policy at all — SELECT, INSERT and
-- DELETE only. With RLS on, "no policy" means "nobody, ever", including the
-- owner. Two consequences, one of which had already shipped:
--
--   1. documents.expires_on was added in 20260731000100 WITH ITS OWN INDEX, and
--      get_expiring_soon() in 20260731000500 builds a whole document_expiry
--      branch on it. Nothing could ever write the column, so that branch has
--      never once fired. Nobody has ever been warned about an expiring
--      agreement or ID proof, and the screen gives no hint that it is dead.
--
--   2. The moment anyone adds a "set expiry" or "rename" control it fails with
--      "You do not have permission to do that" — for an owner_admin, which
--      reads as a nonsense bug rather than a missing policy.
--
-- The predicate mirrors documents_insert exactly: whoever may attach a document
-- may maintain it. Not documents_delete, which stays owner-only, because
-- removing somebody else's paperwork is the irreversible act and correcting an
-- expiry date is not.
--
-- WITH CHECK repeats the USING clause so a row cannot be updated OUT of the
-- caller's reach — moving a document from a property they hold to one they do
-- not would otherwise be a way to make it disappear.
--
-- The immutable columns are pinned by a trigger rather than by the policy.
-- entity_type/entity_id/drive_file_id identify WHICH file this row is about; a
-- policy that permitted them to change would let a manager re-point a row at
-- another property's Drive file, and uploaded_by/uploaded_at are the audit
-- facts. Only file_name and expires_on are the document's own maintainable
-- description, so those are what an update may touch.
-- =============================================================================

create or replace function public.enforce_document_update_column_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  -- No JWT: SECURITY DEFINER server work and database jobs are unrestricted,
  -- the same carve-out the lease column-scope trigger makes.
  if current_setting('request.jwt.claims', true) is null
     and current_setting('request.jwt.claim.sub', true) is null then
    return new;
  end if;

  if new.id            is distinct from old.id
     or new.entity_type   is distinct from old.entity_type
     or new.entity_id     is distinct from old.entity_id
     or new.drive_file_id is distinct from old.drive_file_id
     or new.uploaded_by   is distinct from old.uploaded_by
     or new.uploaded_at   is distinct from old.uploaded_at then
    raise exception
      'A document cannot be re-pointed at another file or record. Delete it and upload again.'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

drop trigger if exists enforce_document_update_column_scope_trg on public.documents;
create trigger enforce_document_update_column_scope_trg
  before update on public.documents
  for each row execute function public.enforce_document_update_column_scope();

drop policy if exists documents_update on public.documents;
create policy documents_update on public.documents
  for update to authenticated
  using (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and case entity_type
      when 'property' then public.can_access_property(entity_id)
      when 'tenant'   then (
        (select public.has_portfolio_wide_read())
        or entity_id in (select public.my_tenant_ids())
      )
      else false
    end
  )
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and case entity_type
      when 'property' then public.can_access_property(entity_id)
      when 'tenant'   then (
        (select public.has_portfolio_wide_read())
        or entity_id in (select public.my_tenant_ids())
      )
      else false
    end
  );

-- Match the other lease-scoped SELECT policies. The foreign key guarantees
-- that every reminder belongs to a lease. Owners and accountants can see all
-- leases; managers get only their assigned lease IDs. The portfolio check and
-- lease set are evaluated once per statement, not once per reminder.
alter policy rent_periods_select on public.rent_periods
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

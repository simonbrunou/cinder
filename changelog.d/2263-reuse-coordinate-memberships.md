### Internal
- **`Identity.put_coordinate_or_rollback/3` reuses validated episodes and the memberships it just
  inserted (#2263).** It pairs them by episode ID in the caller's order.

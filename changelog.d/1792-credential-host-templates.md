### Changed
- **Accept update's confirm and the Switch to <name> form show a host that only a definition's
  own defaults fill as its address (#1792).** Both lists show a host that a stored secret fills
  as its template, such as `https://{{ .Config.password }}.tracker.invalid`, and a host read
  from inside a secret as `{{ .Config.<key> }}`. A secret counts when it is not empty and
  differs from the default of its setting in the new copy and in the running copy, a copy that
  does not declare the setting reading as no default, and a running copy that no longer parses
  counting for nothing. So a host built only from defaults the definition ships, such as an API
  address, shows as its address. When Accept's confirm leaves out the hosts the running copy
  names, it now also leaves out such a host when the new copy builds it from a secret.

### Internal
- **An optional Cardigann field's default no longer runs through the field's filters (#1837).**
  A field of a Cardigann search page now runs its filters on its value first. An `optional`
  field whose filtered value is blank, or that has no value, then takes its `default`, rendered
  and with no filter run on it, as Prowlarr's parser does. A default that a filter of its field
  would change now reaches the row with no filter run on it. An optional field whose value is
  not blank but filters to blank now takes its default, where it stayed blank before, and a
  `title` field like that dropped its row. A field whose filter fails on its value still takes
  no default. Only a Cardigann indexer's search or Test and `mix cinder.definitions.canary`
  read these fields.

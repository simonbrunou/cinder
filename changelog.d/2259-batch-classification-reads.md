### Internal
- **Cinder batches provider lookups for classification lists with SQLite row IDs (#2259).**
  `Identity.put_provider_classifications/2` splits a list into batches of up to 500 tuples.
  It uses one lookup per batch when every ID in that batch is a signed 64-bit integer.

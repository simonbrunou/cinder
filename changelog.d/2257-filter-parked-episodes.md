### Internal
- **`TvPoller.search_wanted/1` checks the episode search budget in SQL (#2257).** Its candidate
  query preloads seasons and series only for wanted episodes below the budget.

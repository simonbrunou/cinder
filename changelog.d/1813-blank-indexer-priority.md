### Fixed
- **An indexer form saved with its priority cleared is refused instead of storing priority 25
  (#1813).** In the Add, Edit and Switch to <name> forms of an indexer in `/settings`, a blank
  priority, or one of spaces only, now shows "Enter a whole number from 1 to 50." under the field,
  and the form stays open with nothing saved. Before, the save went through and stored 25.

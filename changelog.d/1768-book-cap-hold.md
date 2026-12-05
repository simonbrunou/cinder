### Fixed
- **A book's grab is no longer lost when an error is raised during the book's hold at the grab's
  fifth failed attempt (#1768).** When the indexer keeps failing to send a book's download, Cinder
  drops the grab at the fifth attempt and holds the book, if it is still monitored, or still
  available for a "Find a better match" grab. It now does both in one database transaction. An error
  raised during the hold, such as a busy database, now undoes the drop too: the grab stays, and
  Cinder takes it up again on its next pass. Before, that error dropped the grab and left the book
  monitored or available, with no hold, so the book's page did not show that the grab had failed.

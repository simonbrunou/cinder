### Fixed
- **Cinder now drops a leading `Cookie:` header name when it reads a Cardigann indexer's pasted
  cookie (#1920), a read that an indexer which already stored its cookies skips for up to 30 days,
  or until its credentials change.** When the cookie text of a cookie-login indexer starts with
  `Cookie:`, in any case and with blanks around it, Cinder drops that name before it splits the
  text into cookies, so `Cookie: uid=1; pass=abc` reads as `uid=1; pass=abc`. Before, Cinder
  read that text's first cookie as one named `Cookie: uid`. An indexer that already used such
  a text can still send the cookies it stored then, for up to 30 days, until its credentials
  change, as when you save its cookie again in its Edit dialog in `/settings`.

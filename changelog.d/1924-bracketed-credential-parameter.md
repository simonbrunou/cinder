### Security
- **The indexer dialogs and a Prowlarr import of an indexer that no Cinder indexer links to now
  refuse Newznab additional parameters that name the API key as a PHP array, such as
  `&apikey[]=KEY`, `&ApiKey[0]=KEY` or `&passkey[x]=KEY` (#1924).** PHP's query parser files
  `apikey[]=KEY` under `apikey`. Before, Cinder refused only a name that was `apikey` or
  `passkey` as a whole, so a dialog could save such a value in the plain indexer settings, where
  the key never belongs, and the Prowlarr import could offer a Newznab indexer holding one. The
  dialogs now refuse such a value with the message that asks for the key in the API key field,
  under the field. The Prowlarr import refuses a Newznab or Torznab indexer whose additional
  parameters hold such a name, unless a Cinder indexer an earlier import created still links to
  it. An indexer already saved with such a value sends none of its additional parameters, and
  saving it or turning it on or off is refused until you remove that name from the field.

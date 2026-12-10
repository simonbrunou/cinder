### Fixed
- **The status line under the indexers table now adds a Show a new captcha button to the message
  of a Test whose captcha expired before it could use your answer (#1934).** A captcha lives 5
  minutes from its load. When it expires after the Edit dialog's save and before that Test logs
  in with it, the Test reads "The captcha expired: show a new one", and the dialog has already
  closed. That status line, in `/settings` and `/setup`, now shows the button after the message.
  It opens the indexer's Edit dialog, and asks the site for a new captcha when the indexer's
  definition still asks for an image captcha on its login. Before, you had to open Edit and
  press Show captcha yourself. The next message on that line removes the button.

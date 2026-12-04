### Security
- **A page's crash report on a browser event no longer prints the arguments of the stack trace of
  an error raised in the page process, which could hold the event's fields and the page's assigns
  (#2007).** On some errors the failing call's arguments stay in the stack trace, and the
  `GenServer ... terminating` error in the server log printed them. A form event whose `meta` is
  not a map, which any browser can send, crashed the page with its decoded fields in clear in the
  `:maps.merge` frame, secrets included. An event handler with no clause for the fields it
  received printed them too, with the assigns of the page, or of the component that handled the
  event. In the report of a page process that crashed on a browser event, each frame of that
  stack trace now shows the function's arity in place of its arguments, such as `handle_event/3`.
  Some crashes still print such data: an error whose message holds a value, such as a failed
  match on the fields; a page process that exits because its call to another process failed,
  which prints the call's message and the reason the call failed, with that process's stack trace
  when it raised an error; and a page process that crashes on a message from the server, such as a
  live update, which prints the arguments of a frame that holds them.

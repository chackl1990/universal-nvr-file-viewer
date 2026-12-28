# Live connections and editing

Each browser tab opens a WebSocket at `/live` on the same origin as the page. Direct HTTP uses `ws://`. An HTTPS proxy uses `wss://` on the browser side and forwards an HTTP/1.1 WebSocket upgrade to Puma. Preserve the browser's `Host` and `Origin` headers, including any external port. See [HTTP and reverse proxies](http.md#trusted-reverse-proxies).

## Connection status and updates

- The app sends version 1 JSON messages in binary WebSocket frames. They contain control signals, temporary connection IDs and requests for confirmation. During the handshake, the server verifies the origin and associates the connection with a valid session or the anonymous sign-in page.
- The session list marks a browser as online after it returns a matching pong. Every five seconds, the server checks the session and sends a ping with a new payload. Two missed replies close the connection. A ping extends neither the session nor an edit lock.
- When the recording index changes, the server sends at most one general notification per check interval. The viewer fetches the latest records it has permission to display over the encrypted request channel. Camera details and tokens that authorize changes stay off the WebSocket. The server keeps no event history for replaying actions.
- Preview completions have a separate signal. A five-second check sends at most one update, with index changes taking precedence. A preview signal requests only unfinished thumbnails near the viewport. The browser groups up to 24 IDs per encrypted request. Large responses are split and only the remaining IDs are requested again. No list or thumbnail requests are necessary when all visible previews are complete.
- Each archive page includes an identifier for the authorized camera revisions, recording indexes, filters and account time zone. Matching pages append to the existing dates. An unchanged scan keeps the loaded pages and images. A changed identifier resets the list to the newest page and reuses matching cards. The server always determines visibility from the current session.
- After a disconnect, the viewer warns that the displayed data may be out of date. The first retry starts after two seconds plus a random delay. Further failures double the base delay up to 32 seconds. If the session has expired, sign in again.

## Concurrent edits

Before opening a dialog to edit or delete an existing camera or account, the app reserves the record. The server checks the session, administrator privileges, live connection and record revision. It sends a separate write token to the tab through the encrypted channel. When you save, the server checks the token and the current revision in the same write operation. A second tab must wait for the lock to be released, even if it belongs to the same account.

Every ten seconds the server asks the tab to confirm that the editor is still open. Without a matching response, the lock expires after 30 seconds. Closing the dialog or disconnecting releases it sooner. A delayed message from an earlier editor cannot release or extend a newer lock.

If the connection drops, review your entries before closing the dialog, then reopen the current record. The app does not save drafts on the device.

## Limits and tests

The service accepts up to 24 signed-in and eight anonymous WebSocket connections, with a limit of eight tabs per session. The remaining web server slots are available for regular requests and media transfers. At the connection limit, you can still read data. Editing an existing configuration requires an available connection. Edit locks depend on a single writer process per installation.

`app/test/live_test.rb` exercises the upgrade on a running Puma server, ping and pong, binary messages, releasing locks while the connection stays open, lock expiry, competing tabs and stale confirmations.

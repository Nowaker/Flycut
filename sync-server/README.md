# flycut-sync-server

Keeps each machine's Flycut history log so Macs (and the Linux bridge) can sync without a shared folder.
It stores one append-only `<machine>.jsonl` per machine, plus the pasteboard data those logs refer to, and does
no merging; clients do that.

## Run

```sh
go build -o flycut-sync-server .
mkdir -p ~/.local/share/flycut-sync-server
mv flycut-sync-server ~/.local/share/flycut-sync-server/
(umask 077; openssl rand -hex 32 > ~/.local/share/flycut-sync-server/token)
```

Install `flycut-sync-server.service` as a systemd user unit, with `HOST` replaced by the machine's
Tailscale name (it listens on every address the name resolves to), then `systemctl --user enable --now flycut-sync-server`.

The server refuses to listen on all interfaces. Bind it to a Tailscale address, or to `127.0.0.1` behind
an HTTPS reverse proxy. `-listen` takes a comma-separated list, e.g. `127.0.0.1:8742,desktop.example.ts.net:8742`
while clients move from the direct address to the proxy.

Behind Caddy, restricted to the tailnet:

```
flycut.example.ts.net {
	@tailnet remote_ip 127.0.0.0/8 ::1 100.64.0.0/10 fd7a:115c:a1e0::/48
	handle @tailnet {
		request_body {
			max_size 64MB
		}
		reverse_proxy 127.0.0.1:8742
	}
	handle {
		respond "Tailscale required" 403
	}
}
```

On a Mac, run it from a LaunchAgent with `ProcessType` set to `Interactive`. In the other classes a busy Mac gives
it so little processor and disk time that a web history page can take minutes.

## Rebuilding a lost server

Every client keeps a copy of every machine's log it synced, with that pasteboard data, in
`~/Library/Application Support/<bundle id>/ServerSync/<server host>/`, and its own log there is the authority
for its machine. With the server's files gone, rebuild them from those folders before the server starts:

```sh
flycut-sync-server seed -data ~/.local/share/flycut-sync-server/logs -dry-run COPY-FROM-MAC-A COPY-FROM-MAC-B
flycut-sync-server seed -data ~/.local/share/flycut-sync-server/logs COPY-FROM-MAC-A COPY-FROM-MAC-B
```

Give it copies of the folders taken with Flycut quit or between rounds. Per machine it takes the longest copy
and stops if another copy isn't a prefix of it; it never shrinks or replaces a log the data directory already
has. It copies only the blobs a log refers to, each checked against its name, lines byte for byte (sealed
clippings stay sealed), then applies the logs' purges to the other logs. It prints, per machine, what it
wrote and how many referenced blobs no copy had.

The server must get the old token back: sealing and content ids are derived from it, and the clients still
send it. Start the server only after seeding. A client whose copy of a log is longer than the server's
replaces its copy with the server's, so a client reaching an empty or partly seeded server loses data.

## Moving clients to a new address

A client names its sync folder after the server's host, so changing only the address starts an empty folder,
and Flycut then replaces its log on the server with a fresh export. Move the folder with the address instead,
with Flycut quit:

```sh
move-client-to-server-name https://old.example.ts.net https://new.example.ts.net
```

It refuses when Flycut syncs with another address, the old folder or its log is missing, or the new folder
exists, and backs the old folder up beside it first. The same command with the addresses swapped undoes it.
Keep serving the old name until every client has moved.

## Connect Flycut

Preferences > History > Sync history through a server:

- Address: `https://<proxy name>`, or `http://<the server's Tailscale name>:8742` without a proxy. Plain
  `http://` is accepted only when every address the name resolves to is loopback or on the tailnet.
- Token: the contents of the token file. Flycut stores it in the login keychain itself; enter it here
  rather than adding the item with `security`, which macOS 15 makes Flycut ask the keychain password for.
  To provision it without the GUI (from a script or over ssh), put it in a file instead and name that file
  in the `syncServerTokenFile` preference: `defaults write net.nowaker.flycut.claude syncServerTokenFile
  ~/.config/flycut/sync-token`. The file then wins over the keychain and the token field is disabled.
  Flycut reads it when sync starts, so quit and reopen Flycut after changing it.

## Pasteboard data

A copy holds more than text: Slack puts its own block format and HTML next to the text, a screenshot is a
PNG with no text at all. Flycut keeps every representation the copying app provided (but not the ones macOS
would only make on request by converting another, nor promised or not-to-be-saved ones), up to 64 MB per copy,
largest dropped first, text always kept. A put event then lists them in `"items"`, each `{"t": pasteboard type,
"b": sha256, "n": bytes}`; the data itself is uploaded first, as `blobs/<machine>/<sha256>`. A clipping without
text is labelled with what it is, e.g. `[image: PNG, 1920×1080, 1.2 MB]` or `[image: GIF, 480×270, 1.1 MB, 20 frames]`.
Pasting it puts every representation back.

Replacing a log removes that machine's blobs the new log no longer refers to (once they are ten minutes old).
Purging a clipping removes its blobs at once (see Classifying and purging).

### Image text recognition

New macOS clients can append recognized text to the existing clipping. They send a normal `put` with the same clipping ID, rank and media and the optional `recognizedText: true` marker. The text is the contents; `itemsLabel` says what the image is (`[image: PNG, 1920×1080, 1.2 MB]`) and is shown, never pasted. FlyCut before 1.9.8.11 put the label, a heading (`Image transcription:`) and the text into the contents together; those lines stay as they are, and the server and the clients take them apart when they read them. Older clients ignore the marker; updated Macs use it to offer the enriched plain text alongside the original formats.

The macOS server's optional `-ocr-backfill` startup flag enables one pass over the live image revisions in History and Favorites. It requires `-ocr-vision`, `-ocr-classifier`, `-ocr-classifier-rules`, and `-ocr-classifier-words` with absolute paths, plus `-ocr-revision` to identify the helper and classifier configuration. Change the revision when helper or detector inputs change. The same revision resumes without processing completed images again, including images where no text was found.

The pass reads original images in place and runs its subprocesses at nice 19. The default resource gates are a one-minute load average strictly below 4 and at least 50 GiB free. On the mini, use `-ocr-max-load "$(sysctl -n hw.perflevel0.physicalcpu)" -ocr-batch-size 300`. Use `-ocr-min-free-gib` and `-ocr-item-interval` to configure the remaining thresholds and rate. Restart without `-ocr-backfill` to stop the pass without losing completed work. The server uses its existing authenticated blob reader for sealed images, keeps the decoded image in memory only, and never adds their recognized text to search.

To include existing inline MOV/MP4 video, also set `-ocr-video-ffmpeg /absolute/path/to/ffmpeg` (tested with FFmpeg 9.1). Defaults are `-ocr-video-scan-duration 20s` and `-ocr-video-max-frames 12`; the frame limit applies before exact duplicate filtering. For mixed image/movie clippings the first supported image wins, even if the movie appears first. Otherwise the first supported inline movie is eligible. URLs and file promises are never followed, and sealed movies are deferred. Video settings change only video checkpoints. Removing the FFmpeg flag stops new video work without removing existing annotations.

Server recognition stores sealed annotations in the server's `ocr-v1` subdirectory, outside `/v1/logs`, without rewriting any client's log or copying its media. The original source revision must still win for its recognized text to count toward archive and web search. Sensitive recognized text is excluded from search. The archive response still returns the original `put`, so older clients can open the original clip and paste its media; the server annotations do not add locally searchable text to those clients.

## Credentials

Clipping contents that look like credentials (`FlycutEngine/credential-rules.json`, gitleaks-style rules
plus a check for lone random-looking words) are sealed by the clients before they reach the server: such a
put carries `"enc": "v1:..."` instead of `"contents"`, AES-256-CTR with HMAC-SHA256, keys derived from the
token (format in `FlycutEngine/FlycutSyncCrypto.h`). Their pasteboard data is sealed too (`"s": true` on the
representation; the blob holds nonce, ciphertext and tag). Reading the logs or blobs shows ciphertext for them;
every client with the token reads them as usual. Flycut shows them in red.

To read one on the server host:

```sh
flycut-sync-server reveal -data ~/.local/share/flycut-sync-server/logs -token-file ~/.local/share/flycut-sync-server/token
flycut-sync-server reveal -data ... -token-file ... -id <clipping id>
flycut-sync-server reveal -data ... -token-file ... -id <clipping id> -save ~/revealed
```

The first lists sealed clippings (time, id, machine, app, length); the second prints one; the third also writes
its pasteboard data (HTML, an image) into the directory, one file per representation.

## Classifying and purging

Three additions to the log format let any machine, or the web history, decide what counts as a credential
and remove a clipping everywhere.

**Content id.** `cid` = lowercase hex HMAC-SHA256(macKey, `"flycut-cid-v1"` || UTF-8(T)), where macKey is
the MAC half of the key derivation in `FlycutEngine/FlycutSyncCrypto.h` (the second 32 bytes, `sealer.macKey`
in `seal.go`) and T is the clipping text with leading and trailing Unicode White_Space removed (U+0009-000D,
U+0020, U+0085, U+00A0, U+1680, U+2000-200A, U+2028, U+2029, U+202F, U+205F, U+3000; not U+200B, U+FEFF,
U+180E or U+001C). Only text clippings have one, not `"described"` ones. New put events carry `"cid"`; for
older ones the reader computes it (the server opens `"enc"` to do so). `testdata/cid-vectors.json` holds
vectors every client must reproduce byte for byte (`macHalf` there is that macKey in hex, for `token`).

**Class.** `{"v":1,"op":"class","cid":"<hex>","cls":"credential"|"plain","at":<ms>,"m":"<machine>"}` names a
text, not a clipping: it covers every copy in every list. Per cid the newest `(at, m)` wins. A clipping is
a credential when its text is classified `credential`; without a class, when its machine sealed it. Each
machine rewrites its own log so its lines of classified texts are sealed or unsealed to match.

**Purge.** `{"v":1,"op":"purge","list":<n>,"id":"<clip id>","at":<ms>,"m":"<machine>"}` is what a user's
delete writes. It is a tombstone, kept by compaction forever: every put or del of that `(list, id)` with
`at` <= the purge's `at` is void, whichever machine wrote it. When a `POST` or `PUT` of a log brings purge
lines, the server rewrites every other machine's log without the lines they void and deletes the blobs only
those lines referred to, without the ten-minute grace. The owner of a scrubbed log finds its size changed at
the next upload and sends its own copy again, by then with the purge applied; the other clients see the log
rewritten (its tail no longer matches) and download it whole.

The web history and the archive search apply both: classified credentials are masked like sealed ones and
never searched, purged clippings are gone. The web history writes its own classify and purge events into
`flycut-web.jsonl`, machine id `flycut-web`, which clients read like any machine's log.

**Related entries.** `POST /v1/archive/related` (token) and `POST /web/api/related` (web session) take
`{"list":0,"id":"..."}` or `{"text":"..."}` and answer:

```json
{"target": {"cid": "...", "length": 11, "credential": false},
 "equal": {"count": 3, "first": 800, "last": 1100,
           "clippings": [{"id": "...", "list": 0, "m": "mac-a", "ts": 1100, "app": "Terminal"}]},
 "containing": [{"cid": "...", "text": "export KEY=...", "length": 22, "credential": false,
                 "count": 2, "first": 1200, "last": 1300, "clippings": [{"id": "...", "list": 0}]}]}
```

- `equal`: live clippings with the same cid in both lists, without the target itself, newest first.
- `containing`: live text clippings whose trimmed text contains the target's trimmed text (case-sensitive)
  and isn't equal to it, one group per trimmed text, newest first, at most 200 groups. Only when the target's
  trimmed text has at least 6 characters.
- `first`/`last` are `ts` seconds. `length` counts characters (Unicode code points); the target's length is
  its untrimmed text's, a group's its trimmed text's.
- The token answer carries `text` for every group. The web answer leaves it out of credential groups.
- A described clipping (an image) has no cid: empty `cid`, nothing equal or containing.

Every client offers the same two dialogs on top of it: reclassifying covers the clipping and every equal
copy at once (they share the cid), then offers each containing text; removing covers the clipping only, then
offers the equal copies (one choice) and each containing text. Every choice starts selected.

## Web history

`https://<server>/web/` lists every machine's history, merged the way Flycut merges it, with search, a
machine filter, favorites, image previews and each clipping's formats to download. Duplicates are not
hidden there: every copy is its own clipping.

The exception is a copy Universal Clipboard handed to another Mac, which that Mac recorded too. The list, the
search and the archive search show the pair once, as the entry of the machine the copy was made on, by the
rule the Macs use: the relayed put (`"relayed": true`, or the `com.apple.is-remote-clipboard` flavor in its
items) holds the same data without that flavor, or the same text without a leading byte order mark, and was
copied within 300 seconds. A relayed copy nobody else recorded, such as an iPhone's, is listed. No log
changes. Removing or reclassifying the listed entry covers the copies hidden behind it, on the page and on the
Macs. Run with `-merge-universal-clipboard=false` to list every copy.

Credentials stay masked: the list and the detail never carry their text and search doesn't look inside
it. A masked credential shows its kind, length and static start, worked out on the server with the
credential rules (`credential-rules.json`, a copy of `FlycutEngine/credential-rules.json`): a token's fixed
prefix (`glpat-•••••••• GitLab token, 26 characters`), otherwise its first character. Run with
`-web-credential-start=false` to show neither. **Reveal** fetches one clipping's text (`POST /web/api/reveal`, logged with the clipping id and the
requester's address); **Hide** takes it out of the page again, and **Copy without showing** puts it on
the clipboard without displaying it.

**Mark as credential**, **Not a credential** and **Remove everywhere…** (below a clipping, or on its row's
context menu) open the dialog described under Classifying and purging; credential variants show masked
there too. Classifying and purging from the web is logged like Reveal.

Signing in:

- **Open History in Browser**, in Flycut's menu or Preferences > History, asks the server for a one-time
  link with the token and opens it. The link works once, within two minutes.
- **Browser Login…** in Preferences > History sets an optional login and password (the login may be
  empty), stored as PBKDF2-SHA256 in `web-login.json` beside the logs. Without one, the one-time link is
  the only way in; with one, the link still works. Ten wrong passwords in 15 minutes lock the form for a while.

A session lasts 12 hours. Its cookie is signed with a key derived from the token, so a new token signs
everyone out.

## API

Every `/v1` request needs `Authorization: Bearer <token>`; `/web/` signs in as described above.

| Request | Result |
|---|---|
| `GET /v1/logs` | `[{"machine":"...","size":N}]` |
| `GET /v1/logs/<machine>?from=N` | log bytes from offset N; `X-Log-Size` is the full size |
| `POST /v1/logs/<machine>` | appends whole JSON lines; with `X-Log-Offset` not equal to the size: 409 |
| `PUT /v1/logs/<machine>` | replaces the log (after the client compacts it) |
| `GET /v1/blobs/<machine>` | `["<sha256>", ...]`, the machine's stored blobs |
| `GET`/`HEAD /v1/blobs/<machine>/<sha256>` | the blob; 404 if not stored |
| `PUT /v1/blobs/<machine>/<sha256>` | stores it; 400 unless the body's SHA-256 is the name (up to 256 MB) |
| `GET /v1/archive/search?q=<words>&list=0\|1&limit=50&offset=0` | `{"matched": N, "clippings": [<put event as stored>, ...]}`: live clippings of every machine, newest rank first, duplicates kept, purged ones left out; all words must match contents, app or machine (case-insensitive; a credential's text is never searched); `limit` up to 200 |
| `POST /v1/archive/related` | `{"list","id"}` or `{"text"}` → equal copies and containing texts (see Classifying and purging) |
| `POST /v1/web/admission` | `{"path": "/web/admit?code=..."}`, a one-time sign-in link for the web history |
| `GET /v1/web/login` | `{"login": "...", "password": true}` |
| `PUT`/`DELETE /v1/web/login` | sets (`{"login", "password"}`) or removes the web history password |

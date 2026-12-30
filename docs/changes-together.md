# Changes together: per-task notes

What else has to change when you touch a part of Sickbay, written as each task landed: response shapes, key formulas,
function names and the tests that hold them. Agents: open this when you need to find where something lives or what
changes with it. It is not loaded at startup; `CLAUDE.md` holds the rules and points here, and keeps the "Continuous
deployment" notes, which replace Task 9's list of what ships.

Each task adds its notes under its own heading below and never edits another task's.

### Task 1: scaffold

- A new setting goes in `settings.py`, `.env.example` and the installer's settings list (Task 9 tests the last two).
- The whole schema is version 1 in `db.py`; later tasks add modules and routes, not tables. A later schema change
  bumps `db.SCHEMA_VERSION` and adds a step to `db.MIGRATIONS`; never edit `_to_v1` once it has shipped.
- A new route of any kind stays behind the identity guard: `tests/test_identity.py` walks `app.url_map` (path
  arguments filled with `1`, every method) and expects 403 without identity everywhere but `/healthz`. Nothing to add
  for a new route; a new open path would have to go in `app.OPEN_PATHS`, and there should never be another.
- An upload route is marked `@common.multipart` **under** the route decorator, so the guard accepts
  `multipart/form-data` for it (still with `X-Sickbay: 1` and a same-origin `Origin`). Every other mutation is JSON.
- `app.security_headers` sets `Content-Security-Policy` only when the view did not: a view may set a stricter one (the
  file content route's `sandbox; default-src 'none'`), never a looser one. `Cache-Control: no-store` is forced on
  every response.
- Logs: `app.log_request` writes method, route rule and status; an unhandled exception is logged as its route rule
  and class (`Sickbay.log_exception`), never its message. Keep user values out of URLs (path and query string): the
  rule is logged here, but gunicorn's access log, if enabled, prints the raw path and query.
- "Now" and "today" are `common.now()` and `common.today()`, called through the module (never
  `from common import today`), so `clock` and `freeze_today` move them.
- A request body larger than `MAX_UPLOAD_MB` is 413 `{"error": "That file is too large."}`.
- A file copied verbatim from another repo that names a non-example email goes in `VERBATIM_COPIES` in
  `tests/test_hygiene.py` (the privacy scan still checks it).

### Task 2: lists and doctors

- Lists live in `lists.py` and are rows: a new kind of list is a schema change (the `kind` CHECK), a new item is data.
  The API never sets `slug` (only seeded items have one; code finds them by slug) and never deletes an item: retire it.
  `counts_nights` is settable on `visit_kind` items only.
- Duplicate labels within a kind are 409, retired items included (the unique pair covers them), so renaming onto a
  retired label also fails.
- A doctor row can be deleted only while nothing refers to it: `event_doctors`, `procedures.doctor_id` and
  `followups.doctor_id`. A new table that refers to `doctors` goes in `lists._DOCTOR_REFS`.
- `lists.find_doctor` matches retired doctors too, so the importer never re-creates one; callers that offer doctors
  to pick from use `lists.doctors(con)` (active only).
- `lists.all` is named as the plan's interface says and shadows the builtin inside `lists.py`; call it as
  `lists.all(con)`.

### Task 3: events and notes

- `events.py` is route-free; `app.py` calls it with `g.user` and `db()`. Each event route answers with
  `events.get(...)` (the whole event with its notes), so the page redraws from one response. Deletes are 204.
- Dates go through `common.parse_date` and then `events.check_dates(started_on, resolved_on)`: end before start and a
  start after tomorrow are 400. Task 4's detail dates reuse `check_dates` (or its own end-after-start rule).
- `events.update` changes only the keys present. `resolved_on: null` reopens and clears the outcome; an outcome on an
  open event is 400. An outcome must be an `outcome` list item (a retired one only if it is already the value); the
  list is read with SQL, not through `lists.py`.
- A start date that did not change is not re-checked against today, so an old event stays editable.
- Task 4 merges `details.for_event` into `events.get`; notes do not bump the event's `updated_by/updated_at`.
- A note's `author_name` comes from `settings.USERS`, falling back to the email. Either user may edit or delete any
  note; the author never changes.

### Task 4: event details

- `details.py` is route-free like `events.py`. A new kind of row is a schema change; a new field is an entry in
  `details._FIELDS` (input key, column, parser) plus the SQL in `details.for_event`. The input keys are the column
  names (`kind_id`, `location_id`, `type_id`, `doctor_id`, `from_date`, `to_date`, `on_date`, `what`, `done`, `note`,
  `side`, `type_from_lab`) except size, which is `size_mm`; the response reads `{id, label}` for a list value and
  `{id, name}` for a doctor.
- `events.get` (so every event route) returns `stones, visits, procedures, complications, followups, doctors` beside
  the event's own keys; the detail routes answer with it, as do the event and note routes. Deletes are 204.
- Sizes: `details.parse_size` is the only place a typed size becomes tenths (dot decimal, 0.1 to 200, a third
  decimal rounds half up). `details._size_mm` formats the same way as `figures._size_mm`; a test keeps them equal.
- `details.add/update/delete/link_doctor/unlink_doctor` open no transaction of their own (the importer runs them
  inside one); they are atomic through a savepoint. Each moves the event's `updated_at`, and `updated_by` when given
  `user` (`delete`, `link_doctor`, `unlink_doctor` take it as an optional last argument).
- A retired list item or doctor is accepted on `procedures`/`followups`/`stones`/`visits` only as the row's current
  value. `link_doctor` accepts a retired doctor, since the importer matches them by name.
- Dates inside an event are free (no future check); only a visit's end before its start is refused.

### Task 5: files

- A blob is `FILES_DIR/<storage_id>`, 32 random hex digits; `files._path` refuses to build a path from anything else.
  The uploaded name is display text only, cleaned by `files.safe_name`, and never reaches a path, a URL or a log line
  (log `file <id> <status>`).
- The kind comes from `files.sniff` (content), never the name or the browser's type; anything else raises
  `files.NotAccepted` (an `ApiError` 415). A new kind means `sniff`, a test, and adding it to `files.INLINE` only if
  a browser shows it inert (never markup: HTML, XML and SVG-in-XML stay downloads).
- `GET /api/files/<id>/content` sets its own `Content-Security-Policy: sandbox; default-src 'none'`, `nosniff`,
  `no-store`, `Cross-Origin-Resource-Policy: same-origin` and an RFC 5987 `Content-Disposition`. The app-wide
  `X-Frame-Options: DENY` applies too, so the frontend opens a file in a new tab (or an `<img>`), never an iframe.
  `tests/test_files.py` parametrizes every kind over these headers; keep them in step.
- Blobs follow the transaction: `files.store` and `files.delete` run inside `with files.atomic(con):`, a
  `db.transaction` that removes the blobs it wrote on rollback and the ones it replaced or deleted on commit. Called
  with no transaction open they open their own; inside a bare `db.transaction` they raise `RuntimeError`. So the
  importer wraps its whole run in `files.atomic(con)`, not `db.transaction(con)`. `link`/`unlink` are plain SQL and
  fine in any transaction.
- Deleted-document memory: `files.delete` records `sha:`, `doc:` and `set:` keys in `deleted_documents`, and
  `store(..., origin="import")` then answers `Stored(None, "deleted")`. A person uploading the same bytes by hand
  (`origin="upload"`) is choosing it: that store forgets the `sha:` key and keeps the file.
- `DELETE /api/files/<id>` is for the inbox: a file still on an event is 409; take it off its events first. Deleting
  an event only drops its `event_files` rows (schema cascade), so its files go back to the inbox.
- Fixtures: `upload_headers(email)` (`mut()` without the JSON type, for `data={"file": ...}`), `mk_file(con, data=
  PDF_BYTES, name="test.pdf", **store_kwargs) -> id`, `PDF_BYTES`.

### Task 6: figures

- `figures.py` is read-only SQL over schema v1 and has no routes of its own; `GET /api/timeline` and
  `GET /api/summary` (in `app.py`) call it with `common.today()`. The summary is the timeline plus `doctors`.
- The rules are the spec's "Figures across events": gap is start to start and the open event counts; typical gap is
  the median (even count: mean of the middle two, rounded half up) with shortest and longest, `None` under two
  events; `since_last_days` is today minus the latest start (0 if that start is somehow after today); duration only
  for resolved events; nights are `to - from` over visits whose list item has `counts_nights` (the flag, not the
  `admission` slug), a visit with no end date counting nothing.
- A new figure is a new key in `headline` or the rows; Task 11's screens read these keys. Nothing here may look
  forward: no key or value names a next date, an expectation or a score (`test_no_projection_keys` checks the keys).
- Row `sizes_mm` are text like Task 4's `size_mm` (`"7"`, `"7.5"`); `sides` leaves out `unknown`; `types` are the
  distinct list labels; `procedures`, `complications` and `visit_kinds` keep one entry per row, in date order.

### Task 7: C-CDA reader

- `ccda.py` works on bytes in memory and never writes anything: a ZIP member's path is only a name (cleaned: no
  `..`, root or drive). Whoever stores a document (Task 5's `files.store`) picks the blob path; display names go
  through `files.safe_name`.
- Untrusted XML is parsed only through `ccda.parse`, never `ElementTree.fromstring` directly: it decodes the bytes
  itself, refuses any `<!DOCTYPE`/`<!ENTITY` in the bytes or the decoded text, then hands expat that same text.
- The ZIP limits (`MAX_MEMBERS`, `MAX_MEMBER_BYTES`, `MAX_TOTAL_BYTES`) count bytes as `ccda._inflate` produces
  them; `zipfile` only reads the directory. Members that share bytes, lie about their size or fail their CRC are
  `Refused(DAMAGED)`. Keep tests that forge headers (`tests/test_ccda.py` `patch`) working when touching this.
- Errors: `Refused` is the whole upload (400 with `.message`); `Unsafe` and `Unreadable` are one document (count it
  `failed`, keep going); `Document.error` is a member kept but not read (nested ZIP, unknown compression). Nothing
  else may escape `read_download` or `parse`; the fuzz tests check that.
- An entry reports one (system, code): of the code and its translations, the first by system in `ccda.PREFER[kind]`
  (CPT for procedures, ICD-10 for diagnoses), never "whichever `codes.py` knows", so keys built from it stay put when
  codes are added. `Entry.codes` holds every known-system code and translation for a lookup that needs them all.
- Adding a code: one line in `codes.py` with a comment naming it, one row in `tests/test_codes.py`, checked against
  the code system's reference first. Slug values must be seeded slugs in `db.SEED_LISTS`; `test_codes.py` enforces it.
- New synthetic documents come from `tests/ccda_build.py` (`make_ccda`, `make_zip`), with made-up content only.

### Task 8: import and suggestions

- `imports.py` is route-free; the routes are in `app.py`'s Task 8 section. `POST /api/imports` (multipart `file`) is
  201 with `{documents, new, updated, same, skipped_deleted, failed, suggestions}` (each document counted once) or 400
  (`ccda.Refused`'s message, or no document at all). `GET /api/suggestions` is `imports.pending`: `{by_event: {"<event
  id>": [s]}, proposed: [{suggestion_ids, start, end, suggestions}], undated: [s]}` (JSON object keys are strings).
  `GET /api/events/<id>/suggestions` is that event's list. Accept answers `{suggestion, event}` (`event` is
  `events.get`), dismiss and `PATCH` (`{event_id: id | null}`, null = back to the computed target) answer
  `{suggestion}`, `POST /api/suggestions/new-event` `{suggestion_ids}` answers the new event (201). A suggestion `s`
  is `{id, kind, state, on_date, end_date, label, slug, doctor_id, file: {id, name} | null, target_event_id, moved,
  event_id}`; `label` is the list item's current label (a doctor's name), `doctor_id` the doctor the name matches now.
- The run is one `files.atomic(con)` (never `db.transaction`): a failure anywhere removes its rows and blobs. Only
  `ccda` and `pdf` documents are kept; the reader's `other` without an error (XDM manifests, stylesheets) is skipped
  and not counted, `other` with an error (nested ZIP) is `failed`. `Unsafe` is `failed` and not kept; `Unreadable` is
  `failed` but kept, as the spec says. A deleted document makes no suggestions.
- Keys are identity: `"e:<entry id>|<sub-kind>"`, else `"h:" + sha256("<set id|doc id|file sha>|<sub-kind>|<date>|
  <system>|<code>")`, with sub-kinds `visit`, `procedure:<slug>`, `complication:<slug>`, `stone_type:<slug>`,
  `doctor:<name, spaces collapsed, casefolded>`. Changing the formula re-suggests everything ever dismissed: don't.
  An entry id one document gives to different entries is not trusted (hash instead). A key seen before is never
  inserted again in any state; neither is the same fact (kind, dates, payload) from another document. Only a newer
  version of a held set (`files.store` said `updated`) refreshes a still-pending suggestion's dates and payload.
- `payload` is `{"slug": ...}` (a seeded list slug: `codes.py` values) or `{"name": ...}` for a doctor; labels are
  looked up when shown. A new suggestion kind is a schema change (the `kind` CHECK) plus `_made_by`, `accept` and
  `LIST_KIND`. A code added to `codes.py` makes its suggestions on the next import of a held download.
- Relevance is checked at import time against the events that exist then (so an event created later collects
  window-only entries on the next import). An encounter carries a stone diagnosis through its own diagnoses or a
  stone diagnosis entry of the same document dated within its dates. Encounter and procedure performers become
  `doctor` suggestions; encounter diagnoses and problem entries in `codes.COMPLICATIONS` become `complication`s.
- Targets are computed when read (`windows`, `target`, `group`, `pending`), never stored; `target_event_id` is only a
  person's move. `create_event` stores the new event as the move for all its ids, so a chain longer than an open
  event's 90 days stays together. The window and grouping numbers are constants at the top of `imports.py`.
- `accept` writes through `details.add(..., suggestion_id=)` (or `details.update` for a stone type on the only
  untyped stone, or `details.link_doctor` only when the doctor is not on the event yet, so a role is kept) and
  `files.link` in one `db.transaction`; a refused write (a retired list item) leaves the suggestion pending.
- Fixture: `post_import(client, data, name="download.zip", email=...)` posts `data` as the multipart `file`.

### Task 9: installer, backup and deployment notes

- `installer/setup-head.sh` is the installer; `installer/build.sh` appends the app (every top-level `*.py`, `static/`,
  `ops/sickbay-backup`) as a base64 tarball and bakes household defaults from `deploy/deploy.env` (only
  `ALLOWED_EMAILS USERS APP_NAME CF_TEAM_DOMAIN CF_AUD`; never `DEV_EMAIL`). A new top-level module ships by glob.
- A new setting also needs an `add_setting "$CONF" ...` line in `setup-head.sh` and a name in the service's `export`
  line in `deploy/sickbay.initd`; `tests/test_installer_static.py` checks `settings.py` against `.env.example`, those
  two and nothing extra.
- `ops/sickbay-backup` writes `sickbay-YYYY-MM-DD.tar.gz` (`sickbay.db` from `sqlite3 .backup`, integrity-checked, and
  `files/`). If the layout of the data folder changes (a new directory beside `files/`), change the script and
  `tests/test_backup.py` together, and the restore steps in the README's "Backups and restore".
- The shell is POSIX `sh` for BusyBox, checked with `shellcheck -s sh`.

### Task 10: frontend: shell, home and event page

- `GET /` and `GET /manifest.json` (in `app.py`) fill `APP_NAME` into `static/index.html` (`__APP_NAME__`, HTML-escaped)
  and `static/manifest.json`; `/static/*` is Flask's own static route, behind the same identity guard, so the page
  links the manifest with `crossorigin="use-credentials"`. The page's `document.title` is set once, in `main.js`,
  from `/api/me`; `tests/test_frontend.py` keeps it that way.
- Screens build markup with `core.el(tag, attrs, ...children)` (text becomes text nodes; `style` and `on*` attributes
  throw; handlers go in `on: {click: fn}`), so nothing typed or imported reaches `innerHTML`. If a screen does use a
  template literal for markup, every `${}` must be one call to `esc`, `mm`, `daysLabel`, `dateLabel` or a `render*`
  function (`tests/test_frontend.py` scans every `static/js/*.js`).
- Only `api.js` calls `fetch`: `get`, `send(method, path, body)` and `upload(path, file)` add `X-Sickbay: 1` and the
  JSON (or multipart) body; a refusal or a dead network resolves to `{error}`, a 204 to `{}`. Callers test `.error`.
- Routes: `main.js` `SCREENS` is keyed by the first hash segment, one line each; a screen module exports
  `render({view, parts, query, alive, rerender})`. Tasks 11 and 12 add lines there, links in `index.html`'s `<nav
  id="nav">`, and (Task 11) the print stylesheet link where the comment in `<head>` says.
- `timeline.js` exports `renderTimeline(host, events?)` (Task 11 replaces its body) and `eventLink(ev)`.
- `event.js` keeps one state object and redraws the whole page after each mutation (every event route answers with
  the whole event, a 204 triggers a refetch). One form is open at a time (`st.open`). The empty
  `<section id="event-suggestions">` is the seam for Task 12; it is hidden while empty. `event.js` exports `form`,
  `valueOf` and `daysBetween` for reuse and tests. A file opens as a plain `<a target="_blank" rel="noopener">` to
  `/api/files/<id>/content`, never an iframe.
- A new part of the record is an entry in `event.js`'s `PARTS` (kind, title, `describe`, `fields`) when it follows the
  detail routes' shape.

### Task 11: frontend: timeline, doctor summary, settings

- No new routes: the timeline reads `GET /api/timeline`, the summary `GET /api/summary` (Task 6), settings the list and
  doctor routes (Task 2; `GET /api/doctors?all=1` so retired doctors show). A key a screen reads must be one the API
  sends; `tests/test_frontend.py` checks the `ev.`, `h.` and `data.` keys in `timeline.js` and `summary.js` against a
  real response, so a renamed figure key fails there.
- `timeline.js` owns the text helpers `gapText` (`"—"` for no gap), `sizeSide`, `hospitalText`, `headlineStats`;
  `summary.js` builds on them (`summaryRow` is the seven cells in `COLUMNS` order, `summaryLine` the headline line).
  A row's `gap_days_before` is the gap to the next-older event, so it is drawn under that row. `renderTimeline(host)`
  fetches its own data (the home screen's second argument is ignored).
- Nothing on these screens may look forward: counts, medians and spans of what happened only. The summary's footer
  says "A record of history, not an interpretation."; its heading is page content, the `<title>` stays `APP_NAME`.
- Print: `static/print.css` is linked with `media="print"`; it hides `.top` and `.no-print` (the Print button), forces
  black on white and fits the table (`table-layout: fixed`). A new thing that should not print takes `no-print`.
- `el()` and `replaceChildren()` differ: `el()` flattens arrays, `replaceChildren()` does not (an array becomes text).
  Spread arrays into `replaceChildren(...)`.
- Settings redraws by calling `rerender()` after each change (both lists are fetched again); `reorder(items, i, delta)`
  renumbers a kind 1..n and returns only the changed `{id, sort_order}`, sent as one PATCH each. Deleting a doctor
  needs the confirm step; the server's 409 (doctor on an event) is shown beside the row.

### Task 12: frontend: import, inbox and suggestions

- No new routes; `importer.js` (`#/import`) and `suggestions.js` read Task 8's and Task 5's. `tests/test_frontend.py`
  checks the `/api` paths they call and the `s.`, `g.`, `f.`, `r.` keys they read against real responses (fixture
  `imported`: an event, a download with suggestions on it, in a proposed episode and undated), so a renamed key fails.
- `suggestions.js` exports `renderSuggestions(host, list, {onChange, canAccept})` (used by the import screen and the
  event page), `suggestionText(s)` ("ER visit, 1 Mar 2024", "Procedure: Ureteroscopy, 2 Mar 2024", "no date" when the
  document gave none) and `eventChoice(e)`. A row has Accept only when `target_event_id` is set (accept sends `{}`: the
  server uses the target), Dismiss, Move and, for a moved one, Send back (`PATCH {event_id: null}`). A suggestion with no
  event yet (proposed episode, undated) can only be moved or dismissed; Move lists the events (fetched when opened) and
  "Split off into a new event" (`POST new-event` with that one id). A 409 or any refusal is shown beside the row and
  does not reload. Suggestions are accepted one at a time; the only batch action is "Create this event", which accepts
  nothing and opens the new event.
- The event page fetches `/api/events/<id>/suggestions` with the rest, fills `#event-suggestions` from `draw()` (the
  section stays empty, so hidden, with none) and refetches it with the event after every change. An accept answers with
  the event, which replaces the page's copy.
- The import screen: upload (`api.upload("/api/imports")`), the run's counts (`runSummary`, shown once on the page
  `rerender()` draws next), suggestions waiting on an event (a link and a count only: they are reviewed on the event),
  proposed episodes, undated suggestions, the inbox (`/api/files/inbox`: attach with `PUT /api/events/<e>/files/<f>`,
  delete after a confirmation that it will not come back).
- Imported text (labels, doctor names, file names) is only ever a text node; the new modules have no template literal
  holding markup. `tests/frontend.test.mjs` carries a small fake DOM so the row and screen code run in Node.

### Task 13: check the importer against a real download

### Task 14: deploy

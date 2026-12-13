# NexPanel modules

A module adds features to the panel, like the XC VM modules, and can also create its own tables.
Install it in **System > Modules**: send its `.zip`, or give its GitHub repository (the latest release is installed,
else the default branch; the panel checks for a newer version every 6 hours and offers **Update**).

## Module market

**System > Modules > Module market** lists community modules, installed from their GitHub repository with the usual
check. A module may also sit in a folder of a repository: `owner/name/folder` (or `github.com/owner/name/tree/main/folder`);
its version is `version` in that folder's `module.json`. The list is `market/modules.json` in the NexPanel repository, read online by every panel: to be listed, open a pull
request adding your module (`id`, `name`, `repo`, `author`, `author_url`, `category`, `description`).

**Publishing an update**: raise `version` in `module.json` on your default branch, or publish a GitHub release tagged
`vX.Y.Z` (a release wins over the branch). Panels see it within 6 hours (at once with *Check for updates*): the module's
row shows *vX.Y.Z available*, the market shows *Update to vX.Y.Z* and the top bar shows *1 module update*. The admin then
reads the safety check of the new version (with the files changed since his version) and confirms.

> A module has full access to the database and runs its own program on the main server.
> The admin accepts this at install and is responsible for what the module does.

## Who can install

Only a full administrator (group with every right) installs, updates, turns on, sets up or removes a module; the Modules
permission alone only opens the module pages. Resellers see only the pages a module gives them (`"reseller_menu"`).
Installing, updating, turning a module on and Go back ask for the admin's password again (a session left open is not
enough); wrong passwords are logged.

## Safety check

Before each install and each update, the panel checks the module and shows a report; nothing is installed before the admin
confirms. It points out:

- **serious risks**: SQL that deletes, empties or changes the structure of the panel tables (`DROP TABLE lines`, `TRUNCATE`,
  `DELETE` / `UPDATE` without `WHERE`), database accounts, `COPY ... PROGRAM`, scripts downloaded and run (`curl ... | sh`),
  remote shells, system files (SSH keys, cron, services, firewall), the panel's private files, miners. The admin must type the
  module name to install it anyway;
- **points to check**: rows added / changed in the panel tables, columns added to them, triggers, system commands, code built
  while running (`eval`), hidden (obfuscated or encoded) code, compiled programs, archives, raw IP addresses;
- the outside addresses the module contacts, the database changes (migrations) it will run, and for an update the files changed
  since the installed version (risks in these files are marked **new**).

The check spots the obvious risks; it cannot prove that a module is safe.

Keep your own tables in the `mod_ID` schema (or tables created by your migrations): they are not reported as panel tables.

A copy of the database is made just before each install / update (in **Backups**, `nexpanel-...-mod-ID.dump`). **Go back** in the
module's row restores it with the module's previous files (or removes the module after a first install). The whole database
goes back to that moment.

## Files

```
module.json          required
migrations/*.sql     run once each, in name order, each in its own transaction (create your tables here)
uninstall.sql        optional, run when the module is uninstalled without "Keep its data"
web/                 the module's pages (web/index.html), shown inside the panel
server/              the module's program (any language available on the server)
requirements.txt     optional, Python libraries (or server/requirements.txt): installed in the module's .venv
package.json         optional, Node.js "dependencies" (or server/package.json): installed in its node_modules
```

## module.json

```json
{
  "id": "notes",                        // 2-40 lowercase letters, digits or _
  "name": "Notes",
  "version": "1.0.0",
  "description": "...",
  "author": "YourNick",                 // or {"nickname": "YourNick", "name": "...", "url": "https://..."}: shown as the creator
  "service": { "command": ["python3", "server/main.py"] },   // optional program, started and restarted by the panel
  "menu": [{ "label": "Team notes", "path": "/" }],          // pages in the menu (Modules group): web/index.html#/path
  "settings": [{ "key": "title", "label": "Page title", "type": "text", "default": "Team notes" }],  // text, number, toggle, password
  "cron": [{ "every": 300, "path": "/cron" }],                // POST to the program every N seconds (10 min.)
  "events": ["activity", "stream", "line"],                   // POST /events (see Events); true = activity + stream
  "requires": { "api": 2, "packages": ["ffmpeg"] },          // older panel refused (see Kept across updates); system packages (see Libraries)
  "permissions": ["lines"],                                   // act in the panel like an admin on these pages
  "hooks": { "connect": "/connect" },                         // accept or refuse each new connection
  "app": true,                                                // the apps reach /app/... (API 4, see The apps' API)
  "ui": {                                                     // more places in the admin pages
    "widgets": [{ "label": "Latest notes", "path": "/widget", "height": 200, "wide": false }],
    "buttons": [{ "on": "lines", "label": "Note", "path": "/line-button", "bulk": true }],
    "tabs":    [{ "on": "lines", "label": "Notes", "path": "/line", "height": 380 }]
  },
  "reseller_menu": [{ "label": "Notes on my lines", "path": "/reseller" }],  // pages for resellers
  "panel_ui": { "script": "web/panel-ui.js", "for": ["admin", "reseller"] }  // change the panel itself (API 3, see Panel UI)
}
```

Every addition is shown in the safety check before install (acting in the panel with every right is a serious risk, the
others are points to check), and marked **new** when an update adds it.

## Kept across updates

Everything on this page is the **module API 4** (API 2 + `panel_ui` (3) + `app` (4)): panel updates keep it working as it is. A module never needs to change a
file of the panel or of the streaming engine (they are replaced by each update); if something is missing, ask for it to be
added here. `"requires": {"api": 4}` makes an older panel refuse the module with a clear message;
`GET /api/module_sdk/ID/info` gives the panel's API number and version.

## The program

The panel starts it in the module folder with:

| Variable | |
|---|---|
| `NP_MODULE_PORT` | port to listen on (127.0.0.1) |
| `NP_MODULE_SECRET` | sent by the panel in `x-np-module-secret` on every request; required by the SDK |
| `NP_MODULE_SETTINGS` | the settings (JSON); the program restarts when they change |
| `NP_PANEL_URL`, `NP_MODULE_ID`, `NP_MODULE_DIR` | |
| `DATABASE_URL`, `NP_DB_*` | the panel database (full access) |

### Which language?

The program runs as its own process, next to the panel (never inside it): a crash or a slow module does not stop the panel.

- **Go (recommended)**: one file, nothing to install on the server, about 10 MB of memory, starts at once. Build it for the
  server: `CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o server/app ./server` and set `"command": ["server/app"]`
  (the panel makes it executable).
- Python / Node: fine for small modules, but the interpreter uses 3-5x more memory. The panel installs the interpreter
  and the libraries itself (see Libraries).
- Not Erlang: it would have to run inside the panel itself.
- No program at all (only pages + tables + the SDK below): costs nothing.

### Libraries

The panel installs what the module needs, after the admin confirmed the install (or the update), before its program
starts. Everything is listed in the safety check first.

| What | Where it goes |
|---|---|
| `requirements.txt` (or `server/requirements.txt`) | `pip install -r` in the module's own `.venv`; `"command": ["python3", ...]` then runs the `.venv` Python |
| `package.json` "dependencies" (or `server/package.json`) | `npm ci` (with a `package-lock.json`) or `npm install`, without the devDependencies, in the `node_modules` next to it |
| `"requires": {"packages": ["ffmpeg", "imagemagick"]}` | system packages (apt) for the whole server, installed as administrator from the server's own sources (30 max) |

- Added by themselves when missing: `python3-venv` (requirements.txt), `npm` (package.json) and the interpreter of
  `"command"` (`node`, `python3`, `php`, `ruby`, `perl`).
- System packages: nothing is removed or downgraded, the services of new packages are not started during the install,
  and the packages that change the network, the firewall or the boot of the server are refused. They stay after the
  module is uninstalled or goes back.
- The program gets `.venv/bin` and `node_modules/.bin` first in its `PATH` (and `VIRTUAL_ENV`).
- A library that fails does not stop the install: the module row shows **Libraries failed** with the reason, the full
  output is in the program log, and **Install again** retries (the admin's password again).
- Libraries from outside PyPI / the npm registry (`--index-url`, `git+https://`, `github:`...) are a point to check.
- `.venv` and `node_modules` are not part of the update's list of changed files; an update installs them again for the
  new files, Go back brings back the previous ones.

Requests of the module pages to `/api/admin/modules/ID/api/X` reach the program as `/X` with `x-np-user`
(the logged-in admin: `{"id", "username", "role"}`). `POST /cron`, `POST /events` and the hooks come from the panel (no
`x-np-user`). Every request from the panel has `x-np-module-secret` and `x-np-for`, which says why it comes:

| `x-np-for` | |
|---|---|
| `user` | a module page, for the user in `x-np-user` (role `admin`, or `reseller` on `/reseller/...` only) |
| `cron`, `events`, `connect` | the panel itself |
| `source`, `epg` | the engine / the guide import read a channel or a guide given by the module: answer only what any viewer may see |
| `app` | an app of a line (`/app/...` only, with `x-np-viewer`), see The apps' API |

(a channel made for each viewer has `x-np-viewer`, see below). Its output is in **Modules > Program log**.

### Only through the panel

A module is never reachable from the internet: there is no public address (`"public"` in module.json is ignored), its pages
open only inside the panel for a logged-in admin with the Modules permission, its program listens on 127.0.0.1 and only
gets what the panel forwards, and the SDK below answers only calls made on the server itself. If the program (or a process
it starts) listens on any other address, the panel stops it within seconds and turns the module off.

Without a database driver, the program can use the panel (header `x-np-module-secret`):

- `POST /api/module_sdk/ID/sql` `{"sql": "...", "params": [...]}` -> `{"rows": [...]}` (SELECT, WITH, RETURNING) or `{"affected": N}`
- `POST /api/module_sdk/ID/cache_bump` after changing panel tables (apps see the change at once)
- `POST /api/module_sdk/ID/log` `{"type": "...", "details": {...}}` -> activity log
- `GET /api/module_sdk/ID/settings`
- `GET /api/module_sdk/ID/info` -> `{"api": 2, "panel_version", "events", "subscribed", "permissions"}`
- `ANY /api/module_sdk/ID/panel/...` -> the admin API (see Acting in the panel)

## Acting in the panel

`"permissions"` lists the admin pages whose actions the program may do (the keys of the admin groups: `lines`, `streams`,
`movies`, `series`, `bouquets`, `resellers`, `packages`, `servers`, `settings`, ... or `"*"` for all). The program then calls
the admin API through the SDK, with the same paths, bodies and answers as the panel's own pages:
`PUT /api/module_sdk/ID/panel/lines/12 {"app_message": "..."}` = `PUT /api/admin/lines/12`. Any other page is refused (403),
and a module never manages modules. Each action is in **Logs > Activity** as `module:ID`.

## Events

`"events"` lists what the program receives on `POST /events` (`{"type", "data", "at"}`):

| type | data |
|---|---|
| `activity` | an admin / reseller action (the activity log) |
| `stream` | a channel restarted or failed |
| `viewer` | `action` `start` / `stop` (+ `reason`, `seconds`): `line_id`, `username`, `owner_id`, `kind` (live, movie, episode...), `content_id`, `content_name`, `ip`, `user_agent`, `country`, `server_id`, `conn_id` |
| `line` | `action` `created`, `renewed`, `enabled`, `disabled`, `updated` (+ `changed`: the fields), `deleted`, `expired`: `line_id`, `username`, `owner_id`, `package_id`, `expires_at`, `max_connections`... (never the password) |
| `content` | `action` `added`: `kind` (channel, movie, series, episode), `id`, `name` / `title`, `category_id`... |
| `server` | `action` `offline` / `online`: `server_id`, `name` (load balancers) |
| `security` | `action` `ban` / `unban`: `ip`, `reason`, `seconds` |

Line and content events come from any change (pages, API, imports, other modules), within 2 s.

## Accepting or refusing a connection

With `"hooks": {"connect": "/connect"}`, the panel asks `POST /connect` before each new connection (live, film, episode,
catch-up), once the line is checked (password, expiry, connections, bouquets): `{"line_id", "username", "owner_id",
"max_connections", "is_trial", "is_restreamer", "kind", "content_id", "content_name", "ip", "user_agent", "country",
"server_id"}`. Answer `{"allow": false, "message": "..."}` to refuse it. No answer within 400 ms, an error or any other
answer lets the viewer in: a slow or stopped module never blocks the service. Answer fast (keep what you need in memory).

## More places in the panel

`"ui"` adds the module's pages (web/index.html#/path) to the admin pages, for the admins with the Modules permission:

- `widgets`: cards at the bottom of the Dashboard (`height` in pixels, `wide`: full width);
- `buttons`: a button on each row of a list (`on`: `lines`, `streams`, `movies`, `series`, `episodes`, `resellers`,
  `packages`, `bouquets`...; `bulk`: also for the ticked rows). A click sends `POST /path {"on", "ids": [...]}` to the
  program, which answers `{"message": "..."}` (shown), `{"open": "/page?x=1"}` (opens that module page in a window) and / or
  `{"reload": true}` (the list reloads);
- `tabs`: a tab in the edit window of an item of that list, showing `#/path?id=ID&on=lines` (`NexPanel.params()`).

`"reseller_menu"` gives pages to the resellers (their menu, Modules group). In these pages `NexPanel.api("/x")` reaches the
program as `/reseller/x` **only**, with `x-np-user` role `reseller`: a reseller never reaches the other paths of the program.
Show him only what is his: his lines are `owner_id IN (SELECT id FROM np_tree(RESELLER_ID))`.

## Panel UI: change the whole panel (module API 3)

`"panel_ui": {"script": "web/panel-ui.js", "for": ["admin", "reseller"]}` (default `["admin"]`): the panel loads this script in
its own pages after sign-in, for every admin (and reseller when asked). The script changes the panel through
`window.NexPanel` — never by editing the panel's files, so the change stays after every panel update:

| `NexPanel.ui.` | changes |
| --- | --- |
| `layout(ctx => element)` | the whole frame (menu + header). `ctx.outlet` is the page; `ctx.menu`, `ctx.user`, `ctx.info`, `ctx.logout()`, `ctx.can(perm)`, `ctx.el` (ready parts: `brand`, `tools`, `right`, `banners`, `footer`, `headerLeft`, `headerRight`, `pageTop`, `pageBottom`), `ctx.parts` (the same as components) |
| `menu((groups, ctx) => groups)` | the menu, for the sidebar and any frame: `[["Content", [["/streams", "Live Streams", Icon, [["Add stream", "/streams?new=1"]]], ...]], ...]`. Add, hide, rename, reorder groups, pages and sub-menus |
| `page("/path", ctx => element)` | a page: replace one of the panel (`ctx.own` is the panel's page, to wrap it) or add a new one at a new address (add it to the menu with `menu`) |
| `columns("streams", (cols, ctx) => cols)` | the columns of a list (`streams`, `lines`, `movies`, `series`, `resellers`, `bouquets`, ...): add, remove, reorder, change `render(row)` |
| `fields("lines", (fields, ctx) => fields)` | the form of a list's edit window |
| `slot("page.top", ctx => element)` | an addition in a named place: `header.left`, `header.right`, `page.top`, `page.bottom`, `dashboard.top`, `dashboard.bottom` |
| `css(text, key)` | a style sheet (the look of the whole panel) |
| `streamStatus(ctx => element)` | the Live Streams Status cell (`ctx.row`, `ctx.value`, `ctx.level`, `ctx.onOpen(row)`, `ctx.own`) |

The script also gets `NexPanel.React`, `NexPanel.jsx` (JSX runtime), `NexPanel.router` (`Link`, `NavLink`, `useLocation`,
`useNavigate`, ...), `NexPanel.icons` (lucide), `NexPanel.components` (the panel's buttons, cards, inputs, windows),
`NexPanel.request(path)` (the panel API as the signed-in user), `NexPanel.fmt`. Register the changes when the script
loads (not later in a timer): the panel knows which module made them that way.

```js
(function () {
  var NP = window.NexPanel, h = NP.React.createElement;
  NP.ui.menu(function (groups) { return groups.filter(function (g) { return g[0] !== "Business"; }); });
  NP.ui.slot("page.top", function () { return h("div", { className: "text-xs text-amber-300" }, "Maintenance tonight 2:00"); });
})();
```

Going back: **turning the module off (or removing it) drops all its changes at once**, the panel is exactly as before, without
reloading. A change that fails is left out (the panel's own frame, page or column shows). If the panel cannot be used, open
`/modules?np_safe=1`: the panel opens without any module script in that tab (*Leave safe mode* in the bar on top).
The safety check marks `panel_ui` as a point to check: the script runs with the rights of the signed-in admin.
Example: `modules/classic-ui` in the NexPanel repository (top menu, mobile menu, uptime Status column).

## In the apps

- **Message**: `lines.app_message` (or `PUT .../panel/lines/ID {"app_message": "..."}`) is the message the apps show for
  that line (Xtream `user_info.message`); empty = **Settings > Message in apps**.
- **A normal channel given by the module** (the same picture for everyone): source `module-source://ID/path`. The main
  server reads `GET /path` from the program (`x-np-for: source`) like any source; the other servers take it from the main
  one. Only admins with the Modules permission can set a module as a source.
- **A guide given by the module**: EPG source `module://ID/path.xml` (XMLTV, `x-np-for: epg`).

## The apps' API (module API 4)

With `"app": true`, the apps of the lines (Android TV, phones, set-top boxes) call the module like `player_api.php`:

```
GET|POST|PUT|DELETE /module_api/ID/PATH?username=LINE&password=PASS   (on the server's address, or HTTP Basic with the same)
```

- The main server sends these requests to a load balancer online (`307`, method and body kept: follow it and keep using
  that address for a while); without load balancers it answers itself.
- The server checks the line (password, enabled, not expired, IP not banned): `401` / `403` otherwise, and wrong
  passwords count like any wrong login. Then the program gets `PATH` as **`/app/PATH`**, with `x-np-for: app` and
  `x-np-viewer`: `{"line_id", "username", "owner_id", "is_trial", "is_restreamer", "ip", "country", "server_id"}`
  (never the password, never in `username`/`password` of the query: they are removed).
- **Keep the main server free**: an answer with `Cache-Control: public, max-age=N` (N up to 60) is the same for every
  viewer: each load balancer keeps it N seconds and asks once for all the viewers asking at the same moment.
  `private, max-age=N` is kept for that line only; anything else (`no-store`, nothing) is asked each time. If the main
  server cannot be reached, a kept answer is still given for 2 more minutes.
- Requests: 64 KB at most; answers: 2 MB, 10 s. 30 requests a second per address.
- Give only what a viewer may see: never another line's username, id or anything private, in a public answer least of all.

## A channel made by the module, for each viewer

A module can make a live channel that is different for each viewer (account info, expiry, what's new...), with nothing to
change in the panel or the streaming engine, so it keeps working after every update:

1. **Live Streams > Add**: put `module://ID/path` as the channel's (first) source, e.g. `module://infotv/info`, and add the
   channel to the bouquets as usual. `{username}`, `{line_id}` and `{channel_id}` in the path are replaced by the viewer's,
   e.g. `module://infotv/stream?user={username}`. The module's own address (`http://127.0.0.1:PORT/stream?user={username}`)
   works too: a module keeps its port from one start / update to the next.
2. When a viewer opens it, the engine of the main server (where modules run) checks the line as for any channel (password,
   expiry, connections, bouquets), then asks the module's program `GET /path` with:
   - `x-np-module-secret`: check it, like any request from the panel;
   - `x-np-viewer`: `{"username": "...", "line_id": 12, "channel_id": 345, "ip": "..."}` (never the line's password).
3. The program answers `200` with an MPEG-TS stream (`video/mp2t`); the engine sends it to that viewer only, as long as
   the viewer watches. Any other answer: the viewer gets "stream unavailable".

Load balancers send these viewers to the main server; an HLS request (`.m3u8`) plays the same channel as `.ts`; the
viewer holds one of the line's connections while watching. The program reads the viewer's data with the SDK below or
`DATABASE_URL`, and should keep what it makes in memory for a while (many viewers can open the channel at once).

## The pages

`web/index.html` loads `<script src="/modules/sdk.js" data-module="ID"></script>`, which gives the panel look and
`NexPanel.api(path, {method, body})` (the module's program), `NexPanel.panel(path)` (the panel API of the logged-in user:
admin or reseller), `NexPanel.params()` (the `?id=...` of a tab), `NexPanel.area` (`admin` / `reseller`).

## Safety rules for a module

The panel keeps a module closed to the outside; the module must not open what the panel closes:

- check `x-np-module-secret` on every request, and `x-np-for` / the role in `x-np-user` before giving anything;
- give a reseller only his own data, and never trust an id sent by the page without checking it is his;
- write every value in the pages as text (escape it, or `textContent`), never as HTML: a value typed by a reseller or a
  viewer must not run in an admin's page;
- never put a password, key or token in `web/` (anyone who may open the module's pages can read these files): keep them in
  `"settings"` of type `password` (never sent back to the browser) or in the database;
- never listen on another address than 127.0.0.1 (the panel stops the module), never log passwords.

See `notes/` for a complete example (own tables, pages, widget, button and tab on the lines, reseller page, settings,
program, scheduled task, events, actions in the panel, connection check). It also
ships with the panel: **System > Modules > Example module for developers** installs it (after the usual check) or downloads
its `.zip`.

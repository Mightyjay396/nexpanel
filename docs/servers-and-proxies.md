# Load balancers, proxy servers and source proxies

## Load balancers

**Servers > Add server**: IP, ports, root SSH password (used once). The panel connects over SSH, uploads the engine,
writes `/etc/nexlb.env` and the `nexlb-stream` service, adds its own SSH key and waits for the first heartbeat.
If the HTTP or HTTPS port chosen is already used on that server (XC_VM, nginx...), the first free one from 25461 /
25463 is used instead and saved in Servers (the install log says so); change it later in **Edit server**.

**One-line command (1.2.183+)**, for VMs whose root password login is off (most cloud images) or when you only have a
sudo user: **Servers > Add load balancer > One-line command** (or **Reinstall** on an existing server). The panel shows
one command to paste on the new server, as root or with sudo. It carries no password or secret: it adds the main
server's public SSH key to root (and allows root *key* login only if it was turned off), then calls the main server
back, which runs the same SSH install as above and streams the install log into that terminal and the panel. It works
for 30 minutes, until the server is online, and can be created again at any time. The new server must reach the main
server on its HTTP port, and the main server must reach the new server's SSH port. Linux x86_64 with systemd only.

- Channels choose their servers (server tree with loopback through another server, optional fallback to the source).
  The main server redirects each viewer to the least-loaded server of the channel.
- Each load balancer keeps a local copy of lines, bouquets and catalogue (WebSocket change feed, fingerprint checks,
  automatic full resync), so it authorizes viewers locally and keeps serving known lines if the main server is down.
- SSL per load balancer: free `<ip>.sslip.io` name or your domain, Let's Encrypt certificate obtained by the engine.
- Update / reinstall / uninstall from the Servers page, or every server one by one from the Updates page.
- **Ports (1.6.7+)**: Edit server sets the HTTP and HTTPS ports, plus up to 10 **extra HTTP ports** and 10 **extra
  HTTPS ports** where the server answers too (e.g. 8080 for viewers whose provider blocks port 80). Playlists keep
  giving the main ports. On the main server, **Admin & reseller panel > Only on the ports picked below** keeps the panel
  pages and the admin / reseller / login API on those ports only (for example an extra port reserved for the panel),
  while the other ports serve the viewers only. While none of the picked ports is open, every port shows the panel.
- Encrypted link (1.2.104+): everything the main server and a load balancer exchange goes over TLS 1.3 on the same
  HTTP port, each side pinned to the other's certificate (`/var/lib/nexpanel/link` on the main server,
  `/var/lib/nexlb/link` on the load balancer, written over SSH at install / update). The Servers page shows
  "encrypted link" or "link not encrypted · update" next to each load balancer.

## Proxy servers (server protection, XUI style)

A proxy server is a VPS placed in front of the main server or a load balancer so viewers never learn the real address.

- Add it in **Proxies > Server protection (VPS)** (installed over SSH like a load balancer, role `proxy`).
- On the protected server, **Edit server > Enable proxy**: its viewers are redirected to a random online proxy, which
  relays live TS, HLS, VOD (range requests) and timeshift from its parent.
- When no proxy of that server is online, playback is refused (HTTP 503 "no proxy online for this server") instead of
  revealing the server. Viewers are shared out equally between its online proxies.
- A proxy server only relays servers; it never fetches channel sources and only reads settings / reports its load.
- **Goes out through** (1.2.143, Edit proxy): the proxy can reach the servers through one of your SOCKS5 / HTTP proxies
  (Proxies > Channel sources). Viewers still connect to the VPS.

## Anti-block regions (1.2.143-1.2.144, ISP blocks on match days)

**Proxies > Anti-block regions**: a region is a list of countries (e.g. UK = `GB, IE`), an on/off switch and its proxies.

- When a region is on, a viewer whose country (GeoIP) is in it is sent to one of its online proxies (live, movies,
  series); the proxy connects to the server that carries the stream and relays it. Viewers are shared out equally
  between the online proxies of the region. Other countries go straight to the server, saving proxy bandwidth.
- None of its proxies online: straight to the server. Switching a region never cuts viewers already watching.
- Proxies of a region (1.2.144: no server to choose, the viewer stays on the proxy, which fetches what he watches from the
  right server):
  - **VPS proxies** installed by the panel (they reach every server). *Add relay > VPS* lists the VPS proxies already
    installed: choose one and its regions, nothing to reinstall; or install the relay on a new VPS over SSH.
  - **SOCKS5 proxies** with **BIND**: the proxy opens a port for each viewer and the stream comes back through it.
  - **HTTPS proxies** (IP, port, user, password): kept only if they can deliver to viewers (their port also takes incoming
    connections: SOCKS5 BIND with the same login); a proxy that only opens outgoing connections is refused with the
    reason (a viewer sent to it would get 407).
  - SOCKS5 and HTTPS proxies are opened by the load balancer the viewer is sent to, never by the main: tested from each
    load balancer when added and every 2 minutes, used by a load balancer only if its own test passed.
  - Relays added before 1.2.144 (the root address of your own Nginx / CDN, `/np-r/<server>/<token>/...`) keep working;
    each is checked every 30 s.
  - Several proxies per region; a proxy or relay can be in several regions.
- **Gateways**: a viewer sent to a VPS proxy gets `/t/<token>`, signed by the main only (Ed25519) for that gateway, that
  server and that line (6 hours). The gateway relays to the server of its routing table over TLS 1.3 with both
  certificates pinned; redirects, HLS playlists and DASH manifests are rewritten so the viewer never sees a load
  balancer's address. A load balancer with *Enable proxy* and a gateway for it only accepts the cluster's addresses on its
  viewer ports. Of the next two gateways, the least loaded one gets the viewer.
- **Force proxy** on a line (admins, and resellers whose group has *Anti-block lines*): the line always goes through a
  proxy (its region's, even when the region is off, else any), whatever its country; none online: straight to the server.
- Quick Tools > *Anti-block regions*: every region on or off at once. Load balancers get the countries of the regions
  that are on, so they hand those viewers to the panel and serve the others from their local copy.
- Live Connections shows the viewer's real IP (the one the main saw) with its country (GeoIP badge, *All countries* filter).

## Source proxies (channel sources)

**Proxies > Channel sources (SOCKS5 / HTTP)**: proxies used by the engine to fetch a channel's source
(`socks5://user:pass@host:port` or `http://...`), chosen per channel in the stream form (Advanced tab). They have nothing
to do with proxy servers and never carry viewers themselves; a VPS proxy can go out through one of them.

## Domains (1.2.184+)

Like XC VM, each server has its own list in **Servers > Edit server > Domains & IPs** (main server and load
balancers): add a domain or IP, order the list with the arrows, remove one, then **Save**. A domain can be pointed to
the server, behind Cloudflare or behind a reverse proxy. Nothing has to resolve to the server; each domain gets an
indicative check only (reaches the server, through Cloudflare, through a proxy, port closed, no DNS record yet) and is
kept whatever the answer. A domain belongs to one server only.

- **Main server**: the **first** domain goes in playlists and apps. An app connected on another domain of the list keeps
  that domain in everything it gets back (player API, M3U, EPG, MAG, Enigma2). No domain: links keep the address the app
  connected with. Edit server > SSL certificate > "Use this address in playlists and apps" puts the domain first.
- **Offered for playlists** (main server): tick the domains to choose from when you give a line's playlist; the first
  one is always offered. **Lines > Playlist** opens a picker: the domain (and the reseller's domain), HTTP or HTTPS,
  then copy or download the M3U link.
- **Get certificate** (main server, 1.2.185+): each domain can get a free Let's Encrypt certificate of its own (port 80
  must reach the server, directly or through a proxied record). The engine serves each domain its certificate by name
  (SNI), next to the server's certificate (Edit server > SSL certificate). All of them renew by themselves 30 days
  before they expire (the panel checks every 6 hours, plus the daily `nexpanel-cert.timer`). A domain removed from the
  list takes its certificate with it. HTTPS is offered for a domain once it has a certificate and SSL is on.
- **Load balancer**: its viewers are sent to the **first** domain instead of its IP. No domain: its IP, as before; with
  an SSL certificate (sslip.io or its domain) its HTTPS viewers get that name, which Domains & IPs shows, and "Add to
  the list" makes it the first domain for every viewer.
- Write `tv.example.com` to use the server's ports, or the full address (`https://tv.example.com`,
  `http://tv.example.com:8080`) when a proxy in front uses other ports. On a load balancer, a full https address is
  used for HTTP and HTTPS viewers; otherwise HTTPS viewers get the address of its certificate (Edit server > SSL
  certificate).
- **Reseller domains**: the admin assigns one in **Resellers > Edit > Their own domain** (one of your domains or theirs,
  same check). Their lines' links and apps use it; sub-resellers keep the panel's first domain.

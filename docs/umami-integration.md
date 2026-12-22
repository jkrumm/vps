# Integrating Umami on a New Website

### Embed snippet

The Umami dashboard shows `script.js` in its tracking code UI — **ignore it**. The actual script path is renamed to bypass ad blockers. Always use:

```html
<script defer src="https://umami.jkrumm.com/p.js" data-website-id="<website-id>"></script>
```

Get `data-website-id` from the Umami dashboard (Settings → Websites → your site).

### Why `/p.js` and not `/script.js`

`TRACKER_SCRIPT_NAME=p.js` and `COLLECT_API_ENDPOINT=/api/p` are set in `compose.monitoring.yml`. This renames both endpoints so they don't match ad blocker filter lists (uBlock, Helium, etc.), which target known paths like `/script.js` and `/api/send`.

Checked 2026-10-12 against EasyPrivacy, uBO filters/privacy and Brave's own list: the only rule
that hits this instance is `||umami.*/script.js|$script` — `p.js`, `/api/p`, `recorder.js` and
`/api/record` match nothing, so direct loading survives Brave's default Shields. The residual risk
is a broader `umami.*` hostname rule.

### Same-origin proxy (first-party, blocker-proof)

Proxy the tracker through the site's own domain. Both `p.js` and `recorder.js` derive their
endpoint host from their own `src`, so loading them from `/u/` makes them post to `/u/api/p`
and `/u/api/record` — no `data-host-url` needed. Proxy exactly these paths (never a wildcard
onto `/api/*`):

```
/u/p.js                               → https://umami.jkrumm.com/p.js
/u/api/p                              → https://umami.jkrumm.com/api/p
/u/recorder.js                        → https://umami.jkrumm.com/recorder.js            (replays)
/u/api/record                         → https://umami.jkrumm.com/api/record             (replays)
/u/api/websites/<id>/recorder         → https://umami.jkrumm.com/api/websites/<id>/recorder
```

**Client IP.** Behind a proxy, Cloudflare's `cf-connecting-ip` is the proxy's IP. Umami reads
`CLIENT_IP_HEADER` first when present and falls back to its default chain otherwise, so
directly-loading sites are unaffected. It is set to Netlify's `x-nf-client-connection-ip`
(verified to reach proxy targets) and `SKIP_LOCATION_HEADERS=1` takes geo from the bundled
GeoLite2 DB instead of `cf-ipcountry`. Another proxy host (Vercel, nginx) must forward the
visitor IP in that same header — or the variable needs to change.

Reference implementation: sy-serendipity (`public/_redirects`, `src/util/analytics.ts`).

### Free Planning Poker (`next.free-planning-poker.com` and the apex)

Traefik serves the tracker on the origin itself (the apex only once its DNS points here), so the browser contacts no second host:

```html
<script defer src="/api/u/p.js" data-website-id="<FPP website id>"></script>
```

| Public path | Reaches Umami as |
|-|-|
| `/api/u/p.js` | `/p.js` |
| `/api/u/api/p` | `/api/p` (the script posts to its own directory + `/api/p`) |

- **Rewrite, not rename.** `TRACKER_SCRIPT_NAME` / `COLLECT_API_ENDPOINT` rename for the whole instance and v1, Netlify and the other sites depend on `p.js` / `/api/p`. The router `umami-fpp` (labels on the `umami` service, `compose.monitoring.yml`) strips `/api/u` instead. It matches exactly the two paths, never the prefix: a prefix would put Umami's whole API (login included) on those origins. Priority 1000 beats the `fpp-api` routers of both hosts. Replays (`recorder.js`, `/api/record`) are not routed; add them as two more `Path` terms when that is wanted.
- **Visitor address.** Umami reads `CLIENT_IP_HEADER` (the Netlify header, shared with sy-serendipity), then `true-client-ip`, then `cf-connecting-ip`. A browser can write the first two; Cloudflare overwrites the third at its edge. The router's `umami-fpp-clientip` middleware removes the first two, so `cf-connecting-ip` is the visitor. `TRUSTED_PROXIES=private,loopback` makes a forwarded chain (`X-Forwarded-For`) skip the Docker-side hops; an entry a client wrote is never the winner.
- **Website.** Same website id as v1 (`Free Planning Poker`, domain `free-planning-poker.com`). Umami does not check the sending hostname against the website's domain, so the beta host needs no change in its settings; the hostname is recorded per event, filter by it to split beta from production.
- No cookie is set; the script's cache headers (`max-age=86400`) are Umami's own.

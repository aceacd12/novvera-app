# Centralized distribution — fetching wenku8 without relying on Cloudflare goodwill

## Problem

The in-app login-free homepage fetch relies on wenku8 rendering pages for
crawler UAs. That trick spans two independent layers:

1. the **Cloudflare edge** letting crawler UAs through, and
2. the **origin** (a plain PHP site) skipping its login wall for crawler UAs.

Layer 1 is fragile for a centralized fetcher: Cloudflare forces a managed
challenge based on IP reputation, so a datacenter/"dirty" egress IP gets
challenged *regardless* of UA. Layer 2 has no IP component at all.

## Verified facts (2026-12)

- **The origin is reachable without Cloudflare.** `wenku8.com`,
  `api.wenku8.com` and `wap.wenku8.com` all point at the origin server; with
  `Host: www.wenku8.net` (HTTPS: correct SNI + valid certificate) it serves
  the live site directly. Response headers show `Server: nginx` — no
  `cf-ray`, no `cf-mitigated` — Cloudflare is structurally out of the path,
  so its IP reputation logic cannot apply.
- **The origin login wall is a server-side UA/session check.** It is part of
  the site's own PHP, not of Cloudflare; it neither knows nor cares about IP
  reputation.
- **Guest WAP surface**: `/wap/` (on the wenku8.net vhost) renders an index
  for guests with any UA and no cookies — inline recommendation blocks
  (hot-rank style, ~24 items with ids+titles), plus book info
  (`/wap/article/articleinfo.php?id=N`) and the category index
  (`/wap/article/sort.php`). However the rank/list subpages
  (`/wap/article/toplist.php`, `sortlist.php`) still 302 to the WAP login,
  and WML carries no cover images.
- The official App v2 API endpoint is challenge-free today and covers
  ranks / search / detail / chapters — the only web-only gaps are the
  homepage curated sections and covers.

## Verdict

No discovered path eliminates the origin-side UA/session dependency
entirely, so none *fully replaces* the crawler-UA exemption; per the agreed
constraint the app source is **not** switched. The viable paths for a
centralized fetcher are:

### Path A (primary): origin-direct + crawler UA

- Discover the origin IP dynamically from the A records of
  `wenku8.com` / `api.wenku8.com` (never hardcode one address; re-resolve
  periodically and health-check).
- Connect directly (HTTP, or HTTPS with SNI = `www.wenku8.net`),
  `Host: www.wenku8.net`, and keep the crawler UA for the origin-side login
  check. Cloudflare never sees the request; IP purity is irrelevant.
- Full content parity with the website (same pages the app scrapes today).

### Path B (UA-free complement): origin WAP surface

`/wap/` index + `articleinfo` + `sort.php` work for guests with **any** UA
and no cookies. Coverage: hot-rank-style blocks with ids and titles, book
info, category index. Not covered: curated homepage sections beyond the
inline blocks, rank pages (login-walled), covers in WML — covers can be
reconstructed from the site's deterministic cover CDN pattern
(`img.wenku8.com/image/{folder}/{aid}/{aid}s.jpg`).

### Path C (session-based, full parity at fetch time)

A pre-authenticated website session (login once manually — the site's
captcha is human-solvable — with `usecookie=315360000`, i.e. a long-lived
cookie) used over origin-direct connections. UA-independent, IP-independent,
full content parity; costs: session management/refresh and the operational
risk of the account being flagged. This is an operator decision, not part
of the app.

## Operational notes

- Keep request rates polite on the origin (it is a small nginx box; the app
  itself never fans out per-item requests since the streaming fix).
- Single-origin-IP risk: monitor reachability and fall back to the normal
  Cloudflare-fronted route (which individual, residential users still
  benefit from) if the origin becomes unreachable.
- If the origin is ever put behind Cloudflare, Paths A/B die with it and
  only Path C (sessions) survives — add an alert on that.

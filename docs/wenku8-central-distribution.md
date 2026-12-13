# Centralized distribution — fetching wenku8 without relying on Cloudflare goodwill

## Problem

The in-app login-free homepage fetch originally relied on wenku8 rendering
pages for **crawler UAs**. That trick spans two independent layers:

1. the **Cloudflare edge** letting crawler UAs through, and
2. the **origin** (a plain PHP site) skipping its login wall for crawler UAs.

Layer 1 is fragile for a centralized fetcher: Cloudflare forces a managed
challenge based on IP reputation, so a datacenter/"dirty" egress IP gets
challenged *regardless* of UA.

## Verdict (updated 2026-12-13, after the source audit)

**A perfect replacement exists and has been verified end-to-end (11.4 s,
fully automated, no human input, no captcha):**

> The mobile **WAP module** (`/wap/`) exposes `register.php` / `login.php`
> **without any captcha** — unlike the desktop `register.php`, which enforces
> one server-side ("请先完成人机验证"). Registering and logging in through
> WAP mints the jiequi (jieqi CMS) login cookies (`jieqiUserInfo` /
> `jieqiVisitInfo`, incl. `jieqiUserId` + a password hash) plus a PHP
> session. Either of those alone unlocks the main vhost: `index.php`,
> `modules/article/toplist.php` etc. return full pages with a **normal
> browser UA** — the origin-side crawler-UA exemption is no longer needed.

Combined transport topology:

| Path | CF edge | Origin login wall | Notes |
|---|---|---|---|
| origin-direct + WAP session | **bypassed structurally** (plain nginx; no cf-ray) | session/jieqi cookies | **no UA dependence at all** — the perfect fetch-time path |
| crawler UA + WAP session (over CF) | crawler UA passes | session | belt-and-suspenders; keeps working if either layer changes |
| crawler UA alone (over CF) | passes | passes (bot exemption) | original trick; fragile on dirty IPs |

The app source now adopts this: `Wenku8Client._register/_login` use the WAP
endpoints (captcha-free, auto-re-login hourly), and `homeStream` relies on
the session for the origin wall while keeping the crawler UA purely as the
CF-edge transport. An origin-direct deployment (dynamic origin discovery
from the `wenku8.com` / `api.wenku8.com` A records + DNS/SNI pinning)
removes the remaining UA detail.

## Historical findings (still true)

- The origin serves the `www.wenku8.net` vhost directly (`Server: nginx`,
  no CF headers); `Host:`/SNI pinning reaches it without Cloudflare, and the
  HTTPS certificate verifies.
- The origin login wall is a server-side UA/session check with no IP
  component.
- Guest WAP surface (`/wap/` index blocks, `articleinfo.php?id=N`,
  `sort.php`) serves any UA without cookies; rank/list WAP pages still
  redirect to the WAP login — which, per above, is now trivially
  satisfiable.
- Register/login captchas on the desktop site remain server-enforced; the
  Dalvik UA has no exemption; the legacy `app.wenku8.com/android.php` API
  is dead.

## Operational notes

- Keep request rates polite: the origin is a small nginx box. The app
  creates at most one throwaway account per install (random suffix, hourly
  silent re-login).
- Single-origin-IP risk: discover the origin dynamically and health-check;
  fall back to the CF-fronted route for individual users if origin access
  breaks.
- Account-creation abuse is the sensitive part of this path: for a
  centralized indexer this is an operator-level decision; the app itself
  only needs *one* session per device.


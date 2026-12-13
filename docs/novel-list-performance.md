# Novel list loading performance — root cause and fetch-and-render fix

## Symptom

Explore / rank pages of the 哔哩轻小说 (linovelib) and 幻梦轻小说 (huanmeng)
built-in sources loaded very slowly — tens of seconds to minutes — before any
content appeared.

## Root cause

Both clients used a "list HTML → book IDs → per-item detail fetch" pipeline:

- **linovelib**: every list surface (explore home, rank, search) re-fetched
  each book's detail page (`/novel/{aid}.html`) just to obtain
  name/author/cover, with `_enrichConcurrency = 2` and sequential batches.
  The linovelib explore homepage carries ~79 unique novel links →
  `ceil(79/2) ≈ 40` sequential batch rounds. Measured detail-page latency
  ≈ 3.3 s (5-sample average, 2026-12) → **≈ 130 s before the first render**.
- **huanmeng**: every list item re-fetched the bookapi detail endpoint with
  an *uncapped* `Future.wait` fan-out (~30–50 concurrent JSON requests per
  page) — connection-pool and rate-limit pressure made large pages stall.
- **UI**: `_MultiPartExplorePage` awaited the *entire* load before rendering
  anything, so the fan-out cost was fully paid before the first pixel.

Meanwhile the list/section markup already contains everything the cards need:

- linovelib renders covers (`/files/article/image/{folder}/{aid}/{aid}s.jpg`)
  and titles (`alt` / link text) in homepage sections, rank rows
  (`.rank_d_b_*` incl. author) and search rows.
- huanmeng rows are text-only but always carry the title in the link text;
  covers can resolve lazily through the existing
  `novvera://huanmeng/cover/{aid}` image-downloader scheme.

## Fix (fetch-and-render)

1. **List extraction without per-item fetches**
   - `linovelib`: `_extractItemsFromRoot` pulls aid/title/author/cover
     straight from list markup (cover falls back to the site's own
     deterministic CDN URL). `rank()` / `home()` / `search()` / author search
     now cost one request per page. The per-item `_enrichAids` remains only
     for the search single-hit landing (no list markup exists there), with
     concurrency raised 2 → 8.
   - `huanmeng`: `rank()` / `home()` render from link text; covers lazy-load
     via `novvera://huanmeng/cover/{aid}` (existing downloader path). The
     bulk bookapi fan-out is gone; the bookapi stays for search / detail /
     chapters, where it belongs.
2. **Streaming explore page**
   - `ExplorePageData` gains an optional `loadMultiPartStream`:
     sections are *emitted as they finish*, and `_MultiPartExplorePage`
     appends each section to the scroll view on arrival (spinner only until
     the first section; partial content stays visible if a later stage
     fails).
   - All three novel sources implement `homeStream(...)`:
     - linovelib / huanmeng: sections parse out of the single homepage
       response and emit immediately.
     - wenku8: sections enrich through the App API in parallel and emit on
       completion (progressive instead of all-at-once).
   - `_SingleExplorePage` routes to the multi-part page when either the
     stream or the legacy loader is present; existing comic sources are
     untouched.
3. **Double-load guard**: `_MultiPartExplorePage.load()` used to re-enter on
   every rebuild while loading (duplicate fetches); a `_loadStarted` flag
   now guards it.

## Measured impact (linovelib, 2026-12, real requests)

| Surface | Old (IDs → detail @conc2) | New (markup) |
|---|---|---|
| Explore homepage (79 aids) | ≈ 2.7 s + 40 rounds × 3.3 s ≈ **134 s** | ≈ **2.7 s** (one request) |
| Rank page (30 aids) | ≈ 4.1 s + 15 rounds × 3.3 s ≈ **53 s** | ≈ **4.1 s** (one request) |

huanmeng improves structurally the same way (N+1 bookapi calls → one page
request + lazy covers).

## Boundaries

- Rank/author cards may show fewer fields when markup does not carry them
  (e.g. huanmeng author); the book detail page remains the full source.
- The first section of linovelib/huanmeng explore now appears after one
  page load; on-device UI verification of the streaming behavior requires a
  full Flutter/Rust toolchain build and was not run in this environment.

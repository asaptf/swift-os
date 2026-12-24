# swift-os website

The public website for **swift-os** — an experimental but real operating system
written entirely in Embedded Swift for `aarch64`.

It is a **server-rendered (SSR) SvelteKit** frontend backed by a **Strapi v5
CMS**. The live site is a static build of the same pages.

```
website/
├── apps/
│   ├── web/          SvelteKit (SSR via adapter-node) — the site
│   └── cms/          Strapi v5 (SQLite) — the content backend
├── scripts/dev.mjs   runs both together with prefixed output
├── PLAN.md           original product plan
└── DESIGN_PROMPT.md  the original design brief (superseded by `/design`)
```

## Content model — hybrid

Following the plan, content is split between the CMS and the repo:

| Source | What |
| --- | --- |
| **Strapi** | Home, Status (capabilities, roadmap, limitations, out of scope), Quickstart, SwiftCube, Glossary, Articles, FAQ. Editable without a deploy. |
| **Repo `docs/*.md`** | The ~50 technical docs — ingested at request time by the docs reader, single source of truth. No duplication. |

The frontend always renders: every CMS fetch is best-effort and falls back to a
bundled copy of the content (`apps/web/src/lib/content/defaults.ts`), so the site
works even if Strapi is down. The Strapi seed (`apps/cms/src/seed-data.ts`) mirrors
those defaults, so a fresh database renders the same site; `npm test` in `apps/web`
checks that they match. The seed only fills an empty database. After a change to
the content types, delete `apps/cms/.tmp/data.db` or update the entries by hand.

## Prerequisites

- Node.js 20–24

## Quickstart

```bash
# from website/ — install both apps
npm run install:all

# run CMS + web together
npm run dev
```

- **Site:** <http://localhost:5180>
- **CMS admin:** <http://localhost:1337/admin>

On first run Strapi creates its SQLite database (`apps/cms/.tmp/data.db`),
**seeds** the swift-os content, and grants the public role read access — so the
REST API is immediately populated. Create your Strapi admin user the first time
you open the admin URL.

> **Ports:** the site is pinned to **5180**. Strapi's admin dev server uses
> `5173` (SvelteKit's usual default), so the site is deliberately moved off it —
> opening `:5173` shows the Strapi admin, not the site.

### Run them separately

```bash
npm run dev:cms     # Strapi develop  (:1337, admin bundler on :5173)
npm run dev:web     # SvelteKit dev   (:5180)
```

## Configuration

`apps/web/.env` (see `.env.example`):

| Var | Default | Purpose |
| --- | --- | --- |
| `STRAPI_URL` | `http://localhost:1337` | CMS REST base (server-side). |
| `STRAPI_TOKEN` | _(empty)_ | Optional read token; not needed with the seeded public read. |
| `DOCS_DIR` | `../../../docs` | Path to `swift-os/docs`, resolved from `apps/web`. |
| `PUBLIC_REPO_URL` | swift-os GitHub | Used for "Edit on GitHub" links. |

## Pages

`/` landing · `/status` · `/quickstart` · `/docs` + `/docs/[slug]` (three-pane
reader over the repo docs) · `/architecture` (infographics) · `/design` (the
design-system sheet) · `/articles` + `/articles/[slug]` · `/faq`.

## Design system

Lines and tables carry the structure, and orange marks the one thing to notice.
There are no cards, chips or decorative backgrounds. `/design` shows every part.

- `src/lib/styles/tokens.css` — colours, type sizes and the two themes (dark is the
  default). `components.css`, `site-chrome.css` and `pages.css` use the tokens.
- `src/lib/components/` — shared parts such as `Path` (a sequence of steps),
  `StatusColumns`, `Facts`, `CodeBlock`, `Callout` and `Tabs`.
- Styles that only one page needs live in that page.
- `src/lib/actions/scrollspy.ts` and the `gloss` action in `src/lib/glossary.ts`
  add the active heading in the docs and the short definitions.

## Build & deploy

```bash
npm run build        # builds cms admin + web (Node server in apps/web/build)
npm run start:cms    # strapi start
npm run start:web    # node apps/web/build  (set STRAPI_URL to the live CMS)
```

The web app uses `@sveltejs/adapter-node`, producing a plain Node server — which
is exactly the launch hosting story ("served by swift-os + Node.js"). For
production, point `DATABASE_CLIENT=postgres` in the CMS env and set `STRAPI_URL`
in the web env to the deployed CMS.

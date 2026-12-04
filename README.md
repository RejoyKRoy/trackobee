# Trackobee

**Employee work-time, availability and device tracking for any website.** Trackobee links the people who sign in to *your* website or app with the computers they sit at, and gives you live availability by facility, worked and away time per day, application and website usage, a hardware inventory and a login / logoff history for every endpoint.

Backend = **Supabase** (Postgres with row-level security and two small Edge Functions). Dashboard = static files on **GitHub Pages**. Agent = one small program per PC (Windows, macOS, Linux). **No server to run.**

- Live site: <https://rejoykroy.github.io/trackobee/>
- Full documentation (install, every API, data model, troubleshooting): [docs/INTEGRATION.md](docs/INTEGRATION.md), also published at `/docs.html`
- Current versions: agent **5.0**, browser extension **1.1**, database schema **v21**

```
website backend ──login/logout──► tb-events API ─┐
PC agent ──heartbeats / session events──────────► Postgres (RLS per organization) ◄── dashboard (GitHub Pages)
website page (embed.js, optional) ► local agent ─┘            owner/admin actions ─► tb-manage-users
```

## Features

| Area | What you get |
|---|---|
| **Live dashboard** | Employees with status (available, away, locked, offline), application or site in use, first login, worked and away time today, battery. Group by computer, employee or facility. Search by name, serial number, app, IP or location. |
| **Events** | Sign-in, sign-out, lock, unlock, online / offline, website login / logout and **First login of the day**, for the last hour up to any date range. |
| **Activity** | Applications, websites (domains), browser page titles and **restricted-site** hits per employee. |
| **Reports** | Worked hours per employee per day (2-minute activity rule), totals, averages, time per application, CSV export. |
| **Devices** | Serial number, model, OS, CPU / RAM / disks, MACs, battery health, Wi-Fi, agent version, approximate location. Search on **any** attribute (`ram_gb>8`, `os:windows`, `-lenovo`). Nicknames per computer. **Force-update** agents. |
| **Facilities** | Sites by LAN segment, IP range or public IP, with suggestions for unmapped computers and manual moves. |
| **Content filter** | Report who visits listed domains or keywords. Reporting only, nothing is blocked, nothing is flagged by default. |
| **On-demand capture** | Off by default. Admin / sub-admin can request a screenshot or camera photo from a computer (Devices tab). The employee sees a notice for every request; requests are logged with who asked; images auto-delete (1 to 30 days). Needs a screenshot / camera tool on the PC (see docs). |
| **Privacy controls** | Switch each data stream (sessions, apps, page titles, site, account, telemetry, inventory, location) off for the whole workspace, or locally with `--disable` on an unmanaged computer. An admin can **Lock** a workspace (Settings → Data collection) so local overrides are ignored, for company-owned, company-managed computers. Configurable retention, minimum 3 days. |
| **Website integration** | One server-side call on login and logout (events API), optional `embed.js` for exact pairing. Pairs by device ID, serial number, host name, or public + private IP. |
| **Identity** | Website login, else the Chrome account (extension), else the OS user. Computers are identified by a stable device ID, so shared host names do not merge. |
| **Licensing** | 10-day trial for every new workspace, then per-PC (one-time, per computer) or unlimited-devices licences recorded by the platform owner. Existing workspaces are grandfathered. See the docs, section 16. |
| **Roles and workspaces** | Admin, Sub-admin, Read-only. Self-serve workspaces, optional owner approval. Isolation is enforced by Postgres RLS, not by the page. |
| **Agents** | No admin rights needed, standard library only, self-updating, standalone uninstallers, silent deployment through GPO / Intune / Jamf. |

## Quick start (use a hosted Trackobee)

1. **Create a workspace** at `/signup.html`. You become the Admin.
2. **Install → download the installer** for each OS and run it on the PCs. It confirms when the first report reaches the server.
   - Windows: double-click `trackobee-setup.bat`
   - macOS: `sh trackobee-setup.command`
   - Linux: `sh trackobee-setup.sh`
3. **Open Employees.** Each PC appears within about 15 seconds.
4. **(Optional) connect your website** with one call on login and logout:
   ```bash
   curl -X POST "https://<project>.supabase.co/functions/v1/tb-events" \
     -H "Authorization: Bearer <org API key>" -H "Content-Type: application/json" \
     -d '{"event":"login","user":"priya","name":"Priya N","ip":"203.0.113.5"}'    # and {"event":"logout","user":"priya"} on sign-out
   ```
   `ip` is the user's public IP (usually `X-Forwarded-For`). Optional: `lan_ip`, `host` (computer name, device ID or serial number), `name`, `ts`. JSON or form-encoded; aliases like `signin` / `signout` work.
5. **Review Settings → Data collection** and tell your people what is collected.

To remove the agent, use the uninstaller from the **Install** tab (Windows, macOS, Linux).

## Self-hosting (platform owner)

Prerequisites: a free [Supabase](https://supabase.com) project, a GitHub repository (public, or private on a paid plan for Pages), the [Supabase CLI](https://supabase.com/docs/guides/cli) for manual deploys.

1. **Supabase project.** Authentication → Providers → Email: set minimum password length **10**.
   - **Confirm email:** leave ON if you configure SMTP (Authentication → SMTP; the built-in mailer is rate-limited). Turn it OFF only for instant sign-up without verification.
   - Database → Extensions: enable **pg_cron** (offline detection and retention cleanup).
2. **Apply schema and functions.** Either use CI (secrets `SUPABASE_ACCESS_TOKEN`, `SUPABASE_DB_PASSWORD`, variable `SUPABASE_PROJECT_REF`) or locally:
   ```bash
   supabase link --project-ref <ref>
   supabase db push                                   # migrations v1 to v21, idempotent
   supabase functions deploy tb-manage-users
   supabase functions deploy tb-events --no-verify-jwt
   ```
3. **Create your owner login.** Authentication → Users → *Add user*, then in the SQL editor: `select tb_make_owner('you@example.com');`
   Use an address that is **not** already a workspace admin (for example `you+owner@example.com`): `tb_make_owner` detaches the account from any workspace it administers, and an owner login cannot also be a workspace admin.
4. **Publish the site.** Repository variables `SUPABASE_URL` and `SUPABASE_ANON_KEY` (both public values), optional `SITE_URL` (custom domain); Settings → Pages → Source: *GitHub Actions*; push to `main`. The workflow applies migrations, deploys the functions, builds the Windows and Linux agents, renders the documentation and publishes Pages. A macOS binary can be built on demand with the *Build macOS agent* workflow.
5. *(Optional)* browser extension for real domains: add the secret `EXTENSION_KEY_PEM`, or upload the built zip to the Chrome Web Store and set `CHROME_EXT_STORE_ID`. See the docs, section 5.

## What is recorded, and for how long

- **Login / logoff history for every endpoint:** PC sign-in / sign-out, lock / unlock, offline / online (detected automatically) and website login / logout, each with source and detail.
- **Application name**, plus the **page title** for web browsers only, and the **domain** of the active tab if you install the optional extension. Never URLs, keystrokes, file contents, clipboard or microphone. **Screenshots and camera photos are taken only when an admin requests one, only if the workspace admin has switched On-demand capture on (off by default), and the employee sees a notice on their computer each time; every request is logged.** Location is approximate (public IP, city level).
- **Retention is configurable per workspace, minimum 3 days.** Defaults: login / logoff history **30 days**, activity data **14 days**. Cleanup runs nightly.
- Employee monitoring is regulated in many places (for example GDPR, India's DPDP Act). Give a written notice and get consent where the law requires it.

## Layout

| Path | What |
|---|---|
| `supabase/migrations/` | schema, RLS policies, RPC functions (all objects prefixed `tb_`), v1 to v20 |
| `supabase/functions/tb-events/` | public events API (authenticates with the organization API key) |
| `supabase/functions/tb-manage-users/` | create / delete users, reset passwords, create workspaces (JWT-verified) |
| `site/` | static website: landing page, sign-up, sign-in, dashboard, owner console, docs, `embed.js`, installer generator, browser extension |
| `agent/`, `packaging/` | the endpoint agent and its PyInstaller / pkg / extension build scripts |
| `docs/INTEGRATION.md` | full documentation |
| `.github/workflows/` | `deploy.yml` (migrations, functions, agents, docs, Pages), `build-mac.yml` |
| `app.py`, `serve.py`, `manage.py`, `static/`, `deploy/` | the earlier self-hosted Flask backend (not used by the Supabase setup) |

## Roles

**Admin** everything · **Sub-admin** facilities, integration, installers, origins, content filter, force-update, view · **Read-only** view. Enforced by Postgres RLS.
The **platform owner** has an owner console: toggle "require approval for new workspaces", approve / reject, suspend, delete, and **record each workspace's licence** (trial, per PC, unlimited).

## Security notes

RLS on every table (no anonymous table access); `security definer` functions with explicit role checks, fixed `search_path`, execute revoked from `public`; organization API key, agent token and embed secret are per organization, admin-only and rotatable; the agent's local port accepts only your allowed origins; website users are linked to PCs either by an HMAC-signed token (exact) or by the API. Heartbeat and event writes are only possible through the ingest functions. Report a vulnerability by opening a GitHub issue **without** secrets or customer data, or by contacting the maintainer through the GitHub profile below.

## Tests

Licensing: `supabase/tests/v20_licensing_test.sql` (35 checks: trial expiry, per-PC seats, fail-open, owner and admin permissions) runs against a scratch Postgres. SQL: 125 checks (roles, RLS isolation, ingest, report math, owner flow, self-serve claim, events API pairing, retention, offline / online) run against Postgres. Edge Functions: 30 + 33 checks under Deno with a fake Supabase client. Live end-to-end and real-browser suites were run against a Supabase project.

## Developer

Built and maintained by **RejoyKRoy** · [github.com/RejoyKRoy](https://github.com/RejoyKRoy) · [Issues and feature requests](https://github.com/RejoyKRoy/trackobee/issues)

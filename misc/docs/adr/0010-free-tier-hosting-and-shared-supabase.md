# 0010 — Free-tier hosting and a shared Supabase project

Status: Accepted (2026-12-03). Supersedes the Render hosting in ADR 0001 and REQUIREMENTS §12 for the free tier.
`render.yaml` stays in git until the cutover is confirmed; the paid Render Blueprint is at `9f0652f`.

## Decision

Everything runs on free plans, one environment (`staging`):

| Piece | Where | Free-plan limit that matters |
|---|---|---|
| Web app (Next.js) | Cloudflare Workers through OpenNext (`frontend/wrangler.jsonc`) | 100k requests/day, ~10 ms CPU per request, 64 MiB bundle (ours: 2 MiB gzipped) |
| API + Worker (.NET) | Oracle Cloud Always Free Arm (A1) VM, Docker Compose (`misc/deploy/oracle/compose.yaml`) | Always on; Oracle may reclaim an instance that stays under 20% CPU (95th percentile) for 7 days |
| Public HTTPS to the API | Cloudflare Tunnel from the VM (`cloudflared`), no inbound ports | Needs a domain on Cloudflare (the only cost: the domain itself) |
| Database, Auth, Storage | One Supabase project shared by several apps | 500 MB database, 1 GB storage, 50k monthly users; pauses after 7 idle days (the always-on Worker keeps it active) |
| Cache, rate limits | Aiven for Valkey, free plan (`rediss://`) | 1 node, ~0.5 GB data; may be powered off when idle, with notice |
| Auth email | Resend free SMTP, plugged into Supabase | 3,000 emails/month, 100/day; needs the domain verified |
| Images | GitHub Container Registry, built on GitHub's free Arm runners | Free for public repositories |

If the web app goes over Workers Free's CPU limit, it moves to the same VM (`web` Compose profile, repo variable
`WEB_HOST=oracle`) behind the same tunnel. Nothing else changes.

### One Supabase project, many apps
- **Database:** each app owns one schema named after it (`timecheck`, plus `timecheck_hangfire` for Hangfire). Nothing of
  TimeCheck's stays in `public`. The Data API exposes none of them; all data still goes through the .NET API (§8.2).
- **Migrations:** `supabase db push` keeps one history per project and refuses when another app has pushed migrations it doesn't
  have, so deploys run `database/migrate.sh`, which records history per app in `platform.schema_migrations`. Locally,
  `supabase db reset` is unchanged.
- **Storage:** one private bucket per app (`timecheck`), a folder per kind (`devotions/`, `exports/`, `avatars/`). Only the
  backend touches it (service key, signed URLs), so per-folder policies aren't needed.
- **Auth (central RBAC):** Supabase Auth is one user directory for every app, so one person has one sign-in account across
  apps. The shared `platform` schema says who may use which app and with which platform role:
  - `platform.apps(slug)` and `platform.user_roles(auth_user_id, app_slug, role)`, with role `user | admin | super_admin`.
    App `platform` means all apps, for operators of the shared project.
  - A custom access token hook (`platform.custom_access_token_hook`) adds `app_roles`, e.g. `{"timecheck":"admin"}`, to every
    token. Other apps can authorize from it.
  - TimeCheck keeps its own four roles (REQUIREMENTS §4) in `timecheck.app_users`, and a trigger keeps its `platform.user_roles`
    row in step: Member and Leader map to `user`, Admin to `admin`, Super Admin to `super_admin`. TimeCheck still authorizes
    from its own table and ignores claims beyond `sub` (ADR 0002), so a stale token never grants more than the database does.
  - Adding someone who already has an account in another app links that account instead of inviting a second one.
    Erasing someone from TimeCheck deletes the sign-in account only if no other app still grants them a role.
  - Project-wide auth settings (Site URL, email templates, SMTP, MFA, password rules) are shared. The templates link through
    `{{ .RedirectTo }}`, which each app sets to its own `/auth/confirm`, and their wording names no app.

## Consequences
- A person's password, MFA factors and sessions are shared by every app. A TimeCheck force-logout ends their sessions in every
  app; an admin password reset changes it everywhere.
- Someone linked from another app gets no invite email; their leader tells them to sign in to TimeCheck with their existing account.
- The schema move is one forward migration (`20261203000100_shared_project.sql`). The running API breaks between that migration
  and the new deploy, a few minutes on staging. Files already in the old `devotions`/`exports` buckets aren't moved.
- Valkey connections from Workers are opened per request (Workers can't reuse a socket across requests). If Valkey is
  unreachable the BFF limiter fails open, as before, and Supabase's own auth rate limits still apply.
- Next.js 16 `proxy.ts` on OpenNext is experimental. A broken proxy shows up in the smoke tests.
- `public` belongs to the other apps now: the migration hands back Supabase's stock default privileges there (anon,
  authenticated, service_role) and stops granting `timecheck_app` anything new in it. Other apps must protect their `public`
  tables with RLS, as Supabase expects.
- Free plans can change without notice (Oracle halved the A1 allowance in 2026). Check each provider's page before relying on
  a number here.

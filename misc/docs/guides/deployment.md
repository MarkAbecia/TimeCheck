# Deploy TimeCheck on free plans and change its configuration

One environment, **staging**, entirely on free plans (ADR 0010). The Render setup this replaces is `render.yaml` (free) and
`9f0652f` (paid) in git history.

| Piece | Where | Built from |
|---|---|---|
| Domain, DNS, HTTPS | Cloudflare (free plan) | — |
| Web app (Next.js) | Cloudflare Workers (free), `timecheck-web` | `frontend/` via OpenNext (`wrangler.jsonc`) |
| API **and** Worker (.NET) | Oracle Cloud Always Free Arm VM, Docker Compose, reached through a Cloudflare Tunnel | `backend/Dockerfile.api`, `backend/Dockerfile.worker` |
| Database, sign-in, file storage | One Supabase project, **shared with other apps** | `database/supabase/migrations` |
| Cache and rate limits | Aiven for Valkey (free) | — |
| Sign-in emails | Resend (free) through Supabase's SMTP setting | `database/supabase/templates` |
| Images | GitHub Container Registry (free for public repos) | `.github/workflows/deploy.yml` |

What the free plans mean for the app:

- **Nothing sleeps.** The VM is always on, so jobs run on time and the first visit is fast.
- **One thing costs money: the domain** (about US$10 a year at Cloudflare Registrar). Resend and the Cloudflare Tunnel both need one.
- **Oracle can reclaim an idle VM.** If the VM's CPU stays under 20% (95th percentile) for 7 days, Oracle may stop it, after an
  email. TimeCheck uses little CPU, so watch for that email. Upgrading the account to Pay-As-You-Go stops reclamation and
  stays $0 while you use only Always Free shapes; it needs a card on file.
- **Workers Free allows about 10 ms of CPU per request.** If pages fail with "exceeded CPU" (Workers → timecheck-web → Logs),
  move the web app to the VM (Part 3, last step). The rest of this guide doesn't change.
- **Aiven may power off an idle free Valkey** after emailing you. Power it on again from the Aiven console. Until then sign-in
  rate limits fall back to Supabase's own, and the API reports "not ready".
- **Supabase pauses a project after 7 days without activity.** The Worker queries the database every minute, so this
  shouldn't happen while the VM runs.

Other apps sharing the Supabase project follow the same rules: own schema, own bucket, own row in `platform.apps`, and
their own copy of `database/migrate.sh` with their app name (ADR 0010).

**Cutover order.** If Render staging uses the same Supabase project, the first deploy's migration moves the tables to the
`timecheck` schema and the Render services stop working at once. Do Parts 1–6 first (every secret and variable set), suspend
the Render services, and only then push to `main`. After pulling this change, local databases need `npx supabase migration up`
(or `db reset`) from `database/`.

---

## Part 1 — Domain on Cloudflare

1. **Create a Cloudflare account** at dash.cloudflare.com (free plan, no card needed).
2. **Get a domain onto Cloudflare.** Either:
   - *Buy one at Cloudflare:* Domain Registration → Register Domains. It's at cost and Cloudflare holds the DNS automatically. Or
   - *Bring one you own:* Add a site → enter the domain → choose the **Free** plan. Cloudflare shows two nameservers. At your
     registrar, replace the domain's nameservers with those two. Wait until Cloudflare emails that the site is active (minutes to
     a day).
3. **SSL/TLS → Overview:** set the mode to **Full (strict)**. **SSL/TLS → Edge Certificates:** turn on *Always Use HTTPS*.
4. Pick the two hostnames you'll use. This guide uses `app.<domain>` for the web app and `api.<domain>` for the API.

## Part 2 — Supabase (shared project)

Use one project for all your apps. If TimeCheck's existing staging project is already that project, skip step 1.

1. **Create the project** (only once for all apps). At supabase.com: New project, region **Southeast Asia (Singapore)**, strong
   database password (save it in the password manager). Then Project Settings → JWT Keys → migrate to the new asymmetric
   signing keys. The API checks tokens against the published public keys.
2. **Copy these values** (Project Settings → API Keys, and the Connect button):
   - Project URL (`https://<ref>.supabase.co`), publishable key (`sb_publishable_…`), secret key (server-only).
   - The **transaction pooler** (port 6543) and **session pooler** (port 5432) connection strings.
3. **Apply the migrations once by hand**, from the repo root in Git Bash (needs `psql`; or let the first deploy do it):
   ```bash
   DATABASE_URL='postgresql://postgres.<ref>:<db-password>@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres' bash database/migrate.sh
   ```
   Use the session pooler: GitHub's runners and many home networks have no IPv6, and the direct `db.<ref>.supabase.co` host is IPv6-only.
   If the project already holds TimeCheck tables from `supabase db push`, the script takes over that history and runs only what's new.
4. **Create the API's login role and the church** (SQL editor):
   ```sql
   create role timecheck_api login password '<32+ random characters>' in role timecheck_app;
   select timecheck.create_church('<Church name>', 'Asia/Manila');
   ```
   Never run `seed.sql` on a hosted project. It holds the dev accounts.
5. **Turn on the access-token hook** (central roles, ADR 0010): Authentication → Hooks → *Customize Access Token (JWT) Claims*
   → Postgres function `platform.custom_access_token_hook` → Create. Every app then gets `app_roles` in its tokens.
6. **Authentication settings** (shared by every app on the project):

   | Dashboard page | Setting |
   |---|---|
   | Sign In / Providers | Email on. **Allow new users to sign up: off.** Anonymous sign-ins: off. |
   | Sign In / Providers → Email | Minimum password length 12, letters and digits required |
   | Multi-Factor | TOTP (authenticator app): enabled |
   | URL Configuration | Site URL: your main app's URL. Redirect URLs: **add** `https://app.<domain>/auth/confirm` (keep other apps' entries). |
   | Emails → SMTP Settings | Part 5 |
   | Emails → Templates → Invite user | Subject "You've been invited". Body: `database/supabase/templates/invite.html` |
   | Emails → Templates → Reset password | Subject "Reset your password". Body: `database/supabase/templates/recovery.html` |

   The templates link through `{{ .RedirectTo }}`, which each app sets to its own `/auth/confirm`, so one template serves all apps.

## Part 3 — Web app on Cloudflare Workers

1. **API token for GitHub:** My Profile → API Tokens → Create Token → template **Edit Cloudflare Workers** → limit it to your
   account and your domain → Create. Copy the token. Copy your **Account ID** from the Workers & Pages overview page. Both go
   into GitHub in Part 6.
2. **First deploy, from your machine** (it creates the Worker so you can attach the domain and secrets):
   ```powershell
   cd frontend; npm ci; npx wrangler login; npm run cf:build; npx wrangler deploy
   ```
3. **Attach the domain:** Workers & Pages → `timecheck-web` → Settings → Domains & Routes → Add → Custom domain →
   `app.<domain>`. Cloudflare creates the DNS record and certificate. Deploys leave it in place.
4. **Secrets** (Settings → Variables and Secrets → Add, type *Secret*, or `npx wrangler secret put <NAME>` in `frontend/`):

   | Name | Value |
   |---|---|
   | `APP_URL` | `https://app.<domain>` |
   | `SUPABASE_URL` | Project URL |
   | `SUPABASE_PUBLISHABLE_KEY` | Publishable key (never the secret one) |
   | `API_URL` | `https://api.<domain>` |
   | `REDIS_URL` | Aiven Valkey service URI, `rediss://default:<password>@<host>:<port>` (Part 5) |

5. **If pages exceed the CPU limit** (Logs show "Exceeded CPU Limit"): run the web app on the VM instead. In Part 4, add the
   tunnel hostname `app.<domain>` → `http://web:3000`, create `/opt/timecheck/.env.web` with the five values above, and add
   `COMPOSE_PROFILES=web` to `/opt/timecheck/.env`. In GitHub set the variable `WEB_HOST` = `oracle`. Then remove the custom
   domain from the Worker so the tunnel can take `app.<domain>`.

## Part 4 — API and Worker on Oracle Cloud

1. **Create the VM.** Oracle Cloud console, in your **home region** (Always Free Arm runs only there) → Compute → Instances →
   Create:
   - Image: **Canonical Ubuntu 24.04** (aarch64). Shape: **VM.Standard.A1.Flex**, 1 OCPU and 6 GB is plenty. Stay inside the
     Always Free allowance your console shows (it was cut in 2026), or the instance can be disabled.
   - Networking: a public subnet with a public IPv4 address. Leave the security list as is: only SSH (22) is open, and the
     app needs no inbound port because the tunnel dials out.
   - SSH keys: upload your own public key. Create.
2. **Install Docker** (SSH in as `ubuntu`):
   ```bash
   sudo apt-get update && sudo apt-get install -y ca-certificates curl
   curl -fsSL https://get.docker.com | sudo sh
   sudo usermod -aG docker ubuntu && sudo mkdir -p /opt/timecheck && sudo chown ubuntu /opt/timecheck
   ```
   Log out and in again so the `docker` group applies.
3. **A deploy key for GitHub.** On your machine: `ssh-keygen -t ed25519 -f timecheck-deploy -N '""'`. Append
   `timecheck-deploy.pub` to `/home/ubuntu/.ssh/authorized_keys` on the VM. The private key goes into GitHub (Part 6), then
   delete the local copy. Also run `ssh-keyscan <vm public ip>` and keep the output for `ORACLE_KNOWN_HOSTS`.
4. **Cloudflare Tunnel:** Cloudflare dashboard → Zero Trust → Networks → Tunnels → Create a tunnel → *Cloudflared* → name it
   `timecheck` → copy the **token** from the install command (the long string after `--token`). Skip the install step: the
   container runs it. Under *Public hostnames* add `api.<domain>` → type **HTTP**, URL **`api:8080`**. (Zero Trust's free plan
   may ask you to pick a plan once; choose Free.)
5. **Copy the Compose file:** `scp misc/deploy/oracle/compose.yaml ubuntu@<vm ip>:/opt/timecheck/`.
6. **Create `/opt/timecheck/.env`** on the VM (`nano /opt/timecheck/.env`, then `chmod 600 .env`). Generate the keys first,
   fresh per environment, and keep a copy in the password manager. If the encryption keys are lost, the encrypted member data is
   lost with them:
   ```powershell
   $b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Fill($b); [Convert]::ToBase64String($b)
   npx web-push generate-vapid-keys
   ```

   | Key | Value |
   |---|---|
   | `IMAGE_TAG` | the deployed commit; the workflow rewrites it. Start with the latest commit SHA on `main`. |
   | `TUNNEL_TOKEN` | token from step 4 |
   | `ASPNETCORE_ENVIRONMENT` | `Production` |
   | `Auth__SupabaseUrl` | Project URL |
   | `Auth__ServiceRoleKey` | Secret key |
   | `ConnectionStrings__Default` | Transaction pooler, Npgsql form, user `timecheck_api.<ref>`, ending `;Max Auto Prepare=0;No Reset On Close=true` |
   | `ConnectionStrings__Hangfire` | Session pooler (port 5432), same user |
   | `Redis__Configuration` | Aiven Valkey URI `rediss://default:<password>@<host>:<port>` |
   | `Cors__AllowedOrigins__0`, `Notifications__AppUrl` | `https://app.<domain>` |
   | `Encryption__ActiveKeyId` / `Encryption__Keys__1` / `Encryption__BlindIndexKey` | `1` / first random value / second random value |
   | `Notifications__Push__PublicKey` / `__PrivateKey` / `__Subject` | VAPID pair / `mailto:` someone reads |
   | `Notifications__Email__Provider`, `Ai__Provider` | `none` (ADR 0007, ADR 0006) |

   Npgsql form: `Host=aws-0-ap-southeast-1.pooler.supabase.com;Port=6543;Database=postgres;Username=timecheck_api.<ref>;Password=<pw>;SSL Mode=Require;Max Auto Prepare=0;No Reset On Close=true`
7. **Let the VM pull the images.** After the first deploy run has pushed them (Part 6), open each package on GitHub (your
   profile → Packages → `timecheck-api`, `timecheck-worker`) → Package settings → Change visibility → **Public**. The images hold
   no secrets and the code is public anyway. (To keep them private instead, run `docker login ghcr.io` on the VM with a token
   that has only `read:packages`.)

## Part 5 — Aiven Valkey and Resend

1. **Valkey:** console.aiven.io → Create service → **Valkey** → **Free plan** → a region near Singapore → Create. From the
   service's Overview copy the **Service URI** (`rediss://default:…@…:…`). It goes into `REDIS_URL` (Worker secret) and
   `Redis__Configuration` (VM `.env`). TLS is required, hence `rediss://`.
2. **Resend:** resend.com → Domains → Add domain → your domain. Choose *Sign in to Cloudflare* to add the DNS records for you
   (or copy them into Cloudflare DNS by hand). Wait for **Verified**. Then API Keys → Create → permission *Sending access*,
   limited to the domain.
3. **Supabase SMTP:** Authentication → Emails → SMTP Settings → Enable custom SMTP:
   host `smtp.resend.com`, port `465`, username `resend`, password = the Resend API key, sender `no-reply@<domain>`,
   sender name `TimeCheck` (or a name for all your apps). Resend's free plan sends 100 emails a day.

## Part 6 — GitHub (automatic deploys)

1. Repo Settings → Environments → create **`staging`**. Add:

   | Kind | Name | Value |
   |---|---|---|
   | secret | `SUPABASE_DB_URL` | Session pooler URL as `postgres` (the one in Part 2, step 3) |
   | secret | `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | Part 3, step 1 |
   | secret | `ORACLE_HOST`, `ORACLE_USER` | VM public IP, `ubuntu` |
   | secret | `ORACLE_SSH_KEY` | contents of the private key `timecheck-deploy` |
   | secret | `ORACLE_KNOWN_HOSTS` | `ssh-keyscan` output from Part 4, step 3 |
   | secret | `SMOKE_LEADER_EMAIL`, `SMOKE_LEADER_PASSWORD`, `SMOKE_ADMIN_EMAIL`, `SMOKE_ADMIN_PASSWORD`, `SMOKE_ADMIN_TOTP_SECRET` | Part 7, step 3 |
   | variable | `SMOKE_BASE_URL` | `https://app.<domain>` |
   | variable | `API_BASE_URL` | `https://api.<domain>` |
   | variable | `WEB_HOST` | leave unset (Workers); `oracle` only for the fallback in Part 3 |

2. Delete the old Render secrets (`RENDER_DEPLOY_HOOK_*`) once the new setup works, and suspend the Render services.
3. Every push to `main` now runs `.github/workflows/deploy.yml`: **migrate** (`database/migrate.sh`), **images** (Arm builds to
   GHCR), **backend** (SSH to the VM: set `IMAGE_TAG`, `docker compose pull && up -d`, wait for `/health/ready`), **web**
   (`wrangler deploy`), then **smoke** (waits until `/api/health` reports the new commit, then signs in as the smoke accounts).
   Until the smoke accounts exist (Part 7), expect the smoke job to fail.
5. **Two checks after the first deploy:**
   - *CPU time on Workers Free.* Sign in at `https://app.<domain>`, open a few pages, then Cloudflare → `timecheck-web` →
     Observability. If any request shows CPU time near 10 ms or "Exceeded CPU Limit", switch to the fallback (Part 3, step 5).
   - *Rate limits really work.* Send four password-reset requests for the same email from the sign-in page within a minute.
     The fourth must say to wait (HTTP 429). If it doesn't, the web app can't reach Valkey from Workers and the limiter is
     failing open: check `REDIS_URL`, or move the web app to the VM (Part 3, step 5).
4. After the first run: on the VM, `cd /opt/timecheck && docker compose ps` shows `api`, `worker` and `cloudflared` running, and
   `docker compose logs -f worker` shows `deliver-notifications` and `report-exports` running every minute without errors.

## Part 7 — First accounts

1. **First Super Admin**, on the VM, with the API image that's already there:
   ```bash
   cd /opt/timecheck && docker compose run --rm api create-super-admin --email <email> --first-name <name> --last-name <name> --gender MALE|FEMALE --birthdate yyyy-MM-dd
   ```
   If the email already signs in to another app on the shared project, that account is linked and no invite is sent: sign in at
   `https://app.<domain>` with the existing password. Otherwise the invite arrives: set a password, accept the privacy notice and
   enrol an authenticator. The command refuses once the church has a Super Admin.
2. **Admins, more Super Admins and Leaders** are added in the app. A person is registered into a group first, then given a role.
   1. Sign in as the Super Admin, with your authenticator code. Role changes to or from Admin need it.
   2. **Groups → New group.** Everyone is registered into a group, staff included.
   3. **Members →** the group **→ Register a member.** They get an invite email (or, if they already have an account from
      another app, they just sign in with it; tell them).
   4. Open their name in Members → **Status and role** → set **Role** → **Save**.

      | Role | Who can give it | What they can do | Platform role (`app_roles`) |
      |---|---|---|---|
      | Super Admin | Super Admin | Everything, including Settings, the audit log and managing Admins. Keep it to 1–3 people. | `super_admin` |
      | Admin | Super Admin | Church-wide: all groups and reports, church-wide events, promoting Members to Leaders. | `admin` |
      | Leader | Super Admin or Admin | One cell group: registers members, takes attendance, reviews devotions. | `user` |
      | Member | — | Their own attendance, devotions and profile. | `user` |

   5. Admins and Super Admins must enrol an authenticator the next time they sign in.
   6. To make someone lead a group, give them Leader (or higher) first, then **Groups →** the group **→ Leader**.

   If someone loses their authenticator, an Admin or Super Admin opens them in Members → **Reset sign-in code**. Remember the
   account is shared: the reset applies to every app they use.
3. **Smoke-test accounts.** Register one leader and one admin who aren't real members. Sign in as that admin; on the
   authenticator step, type the key the page shows instead of scanning it, and save it as `SMOKE_ADMIN_TOTP_SECRET`.
4. **Replace a Super Admin (same email)**, e.g. created with the wrong name or birthdate. A temporary second Super Admin does the
   swap, all in the app. You need a second address you receive mail at (a Gmail alias such as `you+temp@gmail.com` works).
   1. As the current Super Admin: Register a member with the temporary email in any group, then **Role: Super Admin → Save**.
   2. From that invite: set a password, accept the notice, enrol an authenticator.
   3. As the temporary one: the old Super Admin → **Account and data → Deactivate**, then **Erase their data**. It can't be
      undone. Their sign-in account is deleted only if no other app on the project still gives them a role.
   4. Still as the temporary one: Register the original email with the right details → **Role: Super Admin → Save**. From the
      invite (or, if the account was kept for another app, with its existing password): sign in, accept, enrol.
   5. As the new Super Admin: the temporary account → **Deactivate → Erase their data**.

   Keep this order so one Super Admin can always sign in.

---

## Changing configuration

| Where | What lives there | How a change takes effect |
|---|---|---|
| **The app's Settings page** (Super Admin) | Age groups, retention periods, devotion times, AI detection switch and thresholds | At once, audited as `settings.update`. |
| **VM `/opt/timecheck/.env`** | API and Worker settings and secrets | Edit, then `cd /opt/timecheck && docker compose up -d` (restarts what changed). |
| **Worker secrets** (Cloudflare → `timecheck-web` → Settings) | Web app settings | Saving deploys a new version at once. |
| **`frontend/wrangler.jsonc`, `misc/deploy/oracle/compose.yaml`** (git) | Worker flags, plain vars; containers and limits | Push to `main`. Copy a changed `compose.yaml` to the VM by hand (`scp`), it isn't synced. |
| **Supabase dashboard** | Sign-in rules, MFA, templates, SMTP, redirect URLs, hooks, backups. **Shared with every app.** | At once. |
| **Code and migrations** (git) | Schema, behaviour, texts | Push to `main`. |

| I want to… | Do this |
|---|---|
| Change the church name shown in the app | `CHURCH_NAME` in `frontend/wrangler.jsonc` → push. |
| See more detail in the logs | VM `.env`: `Serilog__MinimumLevel__Default=Debug` → `docker compose up -d`. Set it back afterwards. Web logs: Cloudflare → `timecheck-web` → Logs. |
| Make everyone accept a new privacy notice | Change the notice text and set `Auth__PrivacyConsentVersion` (VM `.env`) to a new value in the same release. |
| Change sign-in rules (password length, MFA) | Supabase → Authentication, and `database/supabase/config.toml` so local matches. It affects every app on the project. |
| Change an email's wording | Edit `database/supabase/templates/*.html`, paste into Supabase → Emails → Templates. Keep it app-neutral; every app sends it. |
| Change the schema | New SQL file in `database/supabase/migrations`, objects in the `timecheck` schema. It must not break the running version: add first, remove in a later release. |
| Add another app to the Supabase project | Its own schema and bucket; `insert into platform.apps (slug, name) values ('<app>', '<Name>')`; its own `migrate.sh` with `APP=<app>`; its redirect URL in Supabase. Copy the `platform` block from `20261203000100_shared_project.sql` into its first migration (it's idempotent). |
| Rotate a password or key | `../runbooks/rotate-secrets.md`. Never replace `Encryption__Keys__1`; add `Encryption__Keys__2` and set `Encryption__ActiveKeyId=2`. Never rotate `Encryption__BlindIndexKey`. |

Settings that must stay as they are: `ASPNETCORE_ENVIRONMENT=Production`; `Auth__RequireAdminMfa` unset (defaults to true);
never `Ai__Provider=fake`, `Ai__FakeAllowed` or `Notifications__Email__Provider=mailpit`.

A .NET setting `Section:Key` is the variable `Section__Key`; list items use their index (`Cors__AllowedOrigins__0`). The web
app's variables are plain names and are checked at start-up.

## Roll back

1. **Code, backend:** on the VM, set `IMAGE_TAG` in `.env` to the previous good commit SHA, then `docker compose up -d`. API and
   Worker roll back together.
2. **Code, web:** Cloudflare → `timecheck-web` → Deployments → the previous version → *Rollback*, or
   `npx wrangler rollback` in `frontend/`.
3. **Migrations:** don't roll them back. Fix a bad one with a new forward migration.
4. **Bad data:** a reviewed SQL fix; restore from a backup only as a last resort (`../runbooks/restore-backup.md`).

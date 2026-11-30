# Deploy TimeCheck (Render + Supabase) and change its configuration

For now there is one environment, **staging**, on Render's free tier. Production comes later on paid plans, with its own Supabase
project, services and **new** keys. The paid Blueprint (separate Worker, private API) is in git history at `9f0652f`.

What runs where:

| Piece | Where | Built from |
|---|---|---|
| Database, sign-in, file storage | Supabase project | `database/supabase/migrations` |
| Web app (Next.js) | Render free web service `timecheck-web-staging` | `frontend/Dockerfile` |
| API (.NET) **and** Worker (background jobs) | Render free web service `timecheck-api-staging`, both processes in one container | `backend/Dockerfile.free` |
| Cache and rate limits | The workspace's existing free Key Value, shared with another app (one free Key Value per workspace). TimeCheck's keys all start with `tc:`. | — |

What the free tier means for the app:

- **Sleep.** Each service spins down after 15 minutes without requests. The next visit waits about a minute while it wakes.
- **Jobs only run while the API is awake.** Reminders, notification delivery and report exports pause while it sleeps and
  catch up when it wakes. Event generation also runs at every start, so upcoming events still appear.
- **The API is public.** Free services can't receive private network traffic, so the web app calls the API's
  `onrender.com` URL. Every endpoint still requires sign-in.
- **750 free hours a month** are shared by the whole Render workspace. A sleeping service uses none. Free services are
  suspended for the rest of the month once the hours run out.
- **No Shell, no scaling.** One instance each, and commands such as `create-super-admin` run from your machine (Part 4).

Render builds the Docker images itself from the repository. To check an image before deploying, build and run it locally
(`local-setup.md` §9). The quick-reference version of this page is `../runbooks/deploy-and-rollback.md`.

---

## Part 1 — Supabase project

1. **Create the project.** At supabase.com, choose New project. Name it `timecheck-staging`, pick region **Southeast Asia
   (Singapore)**, and set a strong database password. Save the password in the password manager.
2. **Turn on asymmetric JWT signing keys.** In Project Settings → JWT Keys, migrate to the new signing keys. The API checks
   sign-in tokens against Supabase's published public keys (JWKS), so it rejects tokens signed with the old shared secret.
3. **Copy these values** (Project Settings → API Keys, and the Connect button):
   - Project URL (`https://<ref>.supabase.co`)
   - Publishable key (`sb_publishable_…`)
   - Secret / service role key. It is server-only and goes only into Render.
   - Connection strings: the **direct** connection, the **transaction pooler** (port 6543) and the **session pooler** (port 5432).
4. **Apply the migrations**, from `database/`, using the direct connection:
   ```powershell
   npx supabase db push --db-url "postgresql://postgres:<db-password>@db.<ref>.supabase.co:5432/postgres"
   ```
   After this one manual run, every deploy applies new migrations itself (Part 5).
5. **Create the API's login role and the church.** In the SQL editor, run:
   ```sql
   create role timecheck_api login password '<32+ random characters>' in role timecheck_app;
   select public.create_church('<Church name>', 'Asia/Manila');
   ```
   Never run `seed.sql` on a hosted project. It holds the dev accounts.
6. **Authentication settings.** These are set in the dashboard. `database/supabase/config.toml` only configures your local
   Supabase.

   | Dashboard page | Setting |
   |---|---|
   | Sign In / Providers | Email on. **Allow new users to sign up: off.** Anonymous sign-ins: off. |
   | Sign In / Providers → Email | Minimum password length 12, letters and digits required |
   | Multi-Factor | TOTP (authenticator app): enabled |
   | URL Configuration | Site URL = the web URL. Redirect URLs: `<web URL>/auth/confirm` |
   | Emails → SMTP Settings | Turn on custom SMTP with a real mail provider. The built-in sender allows only a few emails an hour, and invites depend on email. |
   | Emails → Templates → Invite user | Subject "You're invited to TimeCheck". Body: `database/supabase/templates/invite.html` |
   | Emails → Templates → Reset password | Subject "Reset your TimeCheck password". Body: `database/supabase/templates/recovery.html` |

## Part 2 — Render secrets group (before the Blueprint)

1. **Generate the keys.** Generate each key fresh for each environment and save a copy in the password manager. If the encryption
   keys are lost, the encrypted member data is lost with them.
   ```powershell
   $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
   $bytes = New-Object byte[] 32
   $rng.GetBytes($bytes)
   [Convert]::ToBase64String($bytes)
   $rng.Dispose()
   ```
   Run that twice, once for `Encryption__Keys__1` and once for `Encryption__BlindIndexKey`. Then generate the web push pair:
   ```powershell
   npx web-push generate-vapid-keys
   ```
2. **Create the group.** In Render, go to Environment Groups → New group, named exactly `timecheck-secrets-staging`, with these
   keys:

   | Key | Value |
   |---|---|
   | `Auth__SupabaseUrl` | Project URL |
   | `Auth__ServiceRoleKey` | Secret / service role key |
   | `ConnectionStrings__Default` | Transaction pooler string with user `timecheck_api.<ref>` and its password, in Npgsql form, ending `;Max Auto Prepare=0;No Reset On Close=true` |
   | `ConnectionStrings__Hangfire` | Session pooler string (port 5432), same user |
   | `Encryption__ActiveKeyId` | `1` |
   | `Encryption__Keys__1` | First random value |
   | `Encryption__BlindIndexKey` | Second random value |
   | `Notifications__Push__PublicKey` / `Notifications__Push__PrivateKey` | The VAPID pair |
   | `Notifications__Push__Subject` | `mailto:` an address someone reads |

   A connection string in Npgsql form looks like this:
   `Host=aws-0-ap-southeast-1.pooler.supabase.com;Port=6543;Database=postgres;Username=timecheck_api.<ref>;Password=<pw>;SSL Mode=Require;Max Auto Prepare=0;No Reset On Close=true`

## Part 3 — Render Blueprint (free tier)

1. Push `main` to GitHub.
2. In Render, go to **New → Blueprint**, connect `MarkAbecia/TimeCheck` and choose `render.yaml`. Optionally, check it first
   with `render blueprints validate render.yaml` (Render CLI 2.7+). Every service in it is `plan: free`, so Render shows no
   monthly cost. If it asks for a payment method, it's for usage beyond the free limits; without one, Render suspends free
   services instead of charging.
3. Render asks once for the values marked `sync: false`. Until you add a custom domain, the URLs are:
   - web URL: `https://timecheck-web-staging.onrender.com`
   - API URL: `https://timecheck-api-staging.onrender.com`

   If a name is taken, Render adds a suffix. Check both URLs on each service's page and use the real ones.

   | Service | Key | Value |
   |---|---|---|
   | web | `APP_URL` | web URL |
   | web | `SUPABASE_URL` | Project URL |
   | web | `SUPABASE_PUBLISHABLE_KEY` | Publishable key |
   | web | `API_URL` | API URL (free services can't use the private network) |
   | web | `REDIS_URL` | Shared Key Value's **internal** URL (`redis://red-…:6379`, on its page under Connect). It must be in Singapore. |
   | api | `Redis__Configuration` | The same internal URL |
   | api | `Cors__AllowedOrigins__0` | web URL |
   | api | `Notifications__AppUrl` | web URL |

4. Apply. Render creates the two web services and builds the images. The API service runs the Worker
   alongside it. It counts as up once `/health/ready` passes, meaning the database and Redis are both reachable. The web app
   counts as up once `/api/health` passes. The first build can take 10 minutes or more on free build minutes.
5. **Copy each service's deploy hook URL** from Settings → Deploy Hook, for web and API. There is no Worker hook on the free
   tier. The hooks are secrets.

## Part 4 — First accounts

1. **First Super Admin.** Free services have no Shell, so run the command from your machine with the same image Render
   builds. Put the API service's settings in `misc/docker/.env.staging`: every key from the secrets group and the shared group,
   plus `Notifications__AppUrl` (the web URL). The `.env.*` names are git-ignored. Use `Redis__Configuration=localhost:6379`,
   because the command doesn't need Render's Redis. Then, from the repo root:
   ```powershell
   docker build -t tc-free -f backend/Dockerfile.free backend
   docker run --rm --env-file misc/docker/.env.staging tc-free create-super-admin --email <email> --first-name <name> --last-name <name> --gender MALE|FEMALE --birthdate yyyy-MM-dd
   ```
   Delete `misc/docker/.env.staging` afterwards, or keep it only in the password manager.
   The invite email arrives. Set a password from the link, accept the privacy notice and enrol an authenticator. The command
   refuses once the church has a Super Admin, so add everyone else in the app (step 2).
2. **Admins, more Super Admins and Leaders.** Everyone after the first Super Admin is added in the app. A person is registered
   into a group first, then given their role.
   1. Sign in as the Super Admin, with your authenticator code. Role changes to or from Admin need it.
   2. **Groups → New group.** Give it a name and choose **Create**. The leader can stay "No leader yet" for now. Everyone is
      registered into a group, staff included.
   3. **Members →** choose the group **→ Register a member.** Fill in their name, birthdate, gender, email and mobile, then
      **Register**. They get an email with a link to set their password. The link expires, so tell them to use it soon.
   4. Open their name in Members. Under **Status and role**, set **Role** and choose **Save**. Add a reason if you like; it's
      kept in the audit log, and they get a notification.

      | Role | Who can give it | What they can do |
      |---|---|---|
      | Super Admin | Super Admin | Everything, including Settings, the audit log and managing Admins. Keep it to 1–3 people. |
      | Admin | Super Admin | Church-wide: all groups and reports, church-wide events, promoting Members to Leaders. |
      | Leader | Super Admin or Admin | One cell group: registers members, takes attendance, reviews devotions. |

   5. Admins and Super Admins must enrol an authenticator app the next time they sign in. They can't skip it.
   6. To make someone lead a group, give them the Leader role (or higher) first, then **Groups →** the group **→ Leader**.

   If someone loses their authenticator, an Admin or Super Admin opens them in Members and chooses **Reset sign-in code**.
   Their next sign-in asks them to enrol again. To take a role away, set it back to Member the same way; it applies on their next request.
3. **Smoke-test accounts.** Using step 2, register one leader and one admin who aren't real members. Sign in as that admin. On
   the authenticator step, type the key the page shows instead of scanning it, and save the key. That key is
   `SMOKE_ADMIN_TOTP_SECRET`.
4. **Replace a Super Admin (same email).** For example, when the first one was created with the wrong name or birthdate.
   Nobody can change their own name or birthdate, and two accounts can't share an email, so a temporary second Super Admin
   does the swap. It all happens in the app, with no SQL and no `create-super-admin`. You need a second email you can receive
   mail at; a Gmail alias such as `yourname+temp@gmail.com` works.
   1. **Make a temporary Super Admin.** Signed in as the current Super Admin (with your code): if there's no group yet,
      **Groups → New group** (for example "Staff"). Then **Members →** that group **→ Register a member** with the temporary
      email, open them, and set **Status and role → Role: Super Admin → Save**.
   2. **Set it up.** From the invite sent to the temporary email: set a password, accept the privacy notice, enrol an
      authenticator.
   3. **Remove the old Super Admin.** Signed in as the temporary one: **Members →** the old Super Admin **→ Account and data →
      Deactivate**, then **Erase their data**. That frees the email and deletes their sign-in. **It can't be undone.** Their
      attendance stays in reports as "Removed member".
   4. **Create the new Super Admin.** Still as the temporary one: **Register a member** with the original email and the right
      details, then **Role: Super Admin → Save**. From the invite: set a password, accept the notice, enrol an authenticator.
   5. **Remove the temporary account.** Signed in as the new Super Admin: open the temporary account → **Deactivate → Erase
      their data**.

   Keep this order, so that at every point one Super Admin can sign in. Don't erase the temporary account until the new one
   has signed in with its authenticator. If an invite is slow to arrive, Supabase's built-in email sends only a few an hour:
   wait, check spam, or set up custom SMTP (Part 1, step 6). To fix only a nickname, mobile or address, no swap is needed:
   change them on your own profile.

## Part 5 — Automatic deploys (GitHub)

1. In repo Settings → Environments, create `staging`, and `production` with you as a **required reviewer**.
2. Add these per environment:

   | Kind | Name | Value |
   |---|---|---|
   | secret | `SUPABASE_DB_URL` | Direct connection URL, as `postgres` |
   | secret | `RENDER_DEPLOY_HOOK_WEB`, `RENDER_DEPLOY_HOOK_API` | Hook URLs from Part 3. Leave `RENDER_DEPLOY_HOOK_WORKER` unset on the free tier; the workflow skips it. |
   | secret | `SMOKE_LEADER_EMAIL`, `SMOKE_LEADER_PASSWORD` | Smoke leader |
   | secret | `SMOKE_ADMIN_EMAIL`, `SMOKE_ADMIN_PASSWORD`, `SMOKE_ADMIN_TOTP_SECRET` | Smoke admin |
   | variable | `SMOKE_BASE_URL` | web URL |

3. From now on, `.github/workflows/deploy.yml` runs these steps in order: **migrate** (`supabase db push`), **deploy** (the three
   hooks) and **smoke** (it waits until the web app reports the new commit, then signs in as the leader and the admin). Auto-deploy
   is off on every service, so code never goes out ahead of its migrations.
   - Staging: every push to `main`.
   - Production: push a tag, then approve the run in GitHub:
     ```powershell
     git tag v1.0.0; git push origin v1.0.0
     ```
4. After the first deploy, open the web app (so the API is awake) and check the API service's logs for 2 minutes. The Worker
   logs there too: `deliver-notifications` and `report-exports` should run every minute without errors.

## Part 6 — Custom domain (production, paid plans)

1. Web service → Settings → Custom Domains → add `timecheck.<your domain>`, then create the DNS record Render shows.
2. Change every place that holds the web URL to the new domain: `APP_URL` (web), `Cors__AllowedOrigins__0` and
   `Notifications__AppUrl` (API), `Notifications__AppUrl` (Worker), the Supabase Site URL and redirect URL, and the GitHub
   variable `SMOKE_BASE_URL`.

---

## Changing configuration

First find where the setting lives. There are five places:

| Where | What lives there | How a change takes effect |
|---|---|---|
| **The app's Settings page** (Super Admin) | Age groups, retention periods, devotion open, close and reminder times, AI detection on/off and thresholds | At once. No deploy. Audited as `settings.update`. |
| **Render environment variables** (a service's Environment tab, or an Environment Group) | Secrets, URLs, providers, logging, feature switches | Saving offers "Save and deploy", which restarts the service with the new values. Changing a group restarts every service linked to it. |
| **`render.yaml`** (in git) | Services, instance plan and count, region, health checks, which variables exist | Commit and push to `main`. Render syncs the Blueprint (or use Blueprint → Manual sync). New `sync: false` keys ask for a value. |
| **Supabase dashboard** | Sign-in rules, MFA, email templates and SMTP, redirect URLs, backups | At once. No deploy. |
| **Code and migrations** (in git) | Schema, behaviour, texts | Push to `main` (staging), then tag (production). |

### Common changes

| I want to… | Do this |
|---|---|
| Change age groups, retention, devotion times or AI thresholds | Sign in as Super Admin → Settings. |
| Change the church name shown in the app | Web service → `CHURCH_NAME` → Save and deploy. |
| See more detail in the logs | API service (it holds the Worker too) → add `Serilog__MinimumLevel__Default` = `Debug` → Save and deploy. Set it back to `Information` afterwards, because debug logging is noisy. |
| Send traces and metrics to a monitoring tool | API → add `OTEL_EXPORTER_OTLP_ENDPOINT` (plus `OTEL_EXPORTER_OTLP_HEADERS` if the tool needs a key). |
| Handle the Sunday peak | Not possible on the free tier (one instance each). Move to paid plans first: restore the paid Blueprint from `9f0652f`, then raise `numInstances` on `timecheck-web-*` and `timecheck-api-*` → push. Keep a single Worker. |
| Move to a new domain | Part 6, step 2. |
| Make everyone accept a new privacy notice | Change the notice text in code. Set `Auth__PrivacyConsentVersion` on the API to a new value (for example `2027-03`) in the same release. Everyone is asked again at their next sign-in. |
| Change sign-in rules (password length, MFA) | Supabase → Authentication. Also update `database/supabase/config.toml`, so local matches. |
| Change an email's wording | Edit `database/supabase/templates/*.html` in git, then paste the new body into Supabase → Emails → Templates for each environment. |
| Change the schema | Add a new SQL file in `database/supabase/migrations` and push. The deploy runs it before the new code. It must not break the version that is running now: add first, and remove only in a later release. |
| Turn email notifications on | Not possible yet. The only production value is `Notifications__Email__Provider=none`, until a provider is chosen and built (ADR 0007). Invites and password resets don't depend on this: they go through Supabase's SMTP. |
| Turn AI detection on | Needs a provider built first (ADR 0006). Until then `Ai__Provider` stays `none`. The Settings switch then only records the church's preference. |
| Rotate a password or key | `../runbooks/rotate-secrets.md`. Never replace `Encryption__Keys__1`. Add `Encryption__Keys__2` and set `Encryption__ActiveKeyId=2`. Never rotate `Encryption__BlindIndexKey`. |

Settings that must stay as they are in production:

- `ASPNETCORE_ENVIRONMENT=Production`: it turns on HSTS and hides the API reference.
- `Auth__RequireAdminMfa`: leave it unset (it defaults to true).
- Never set `Ai__Provider=fake`, `Ai__FakeAllowed` or `Notifications__Email__Provider=mailpit`. They are for local use only.
  `fake` refuses to start without `Ai__FakeAllowed`. `mailpit` would start, but it sends to a mail catcher that doesn't exist
  on Render.

### Naming rule for variables

A .NET setting `Section:Key` becomes the environment variable `Section__Key`. List items use their index:
`Cors:AllowedOrigins[0]` becomes `Cors__AllowedOrigins__0`, and a second web origin would be `Cors__AllowedOrigins__1`. The web
app's variables are plain names (`APP_URL`, `SUPABASE_URL`, …). The web app checks them at start-up and refuses to run if one is
missing or isn't a URL.

## Roll back

1. **Code:** in Render, open the API and the web service, and redeploy each one's previous successful deploy. The API service
   holds the Worker, so they roll back together. The free tier keeps only the two most recent previous deploys.
2. **Migrations:** don't roll them back. They are written so that the previous release runs on the new schema. Fix a bad
   migration with a new forward one.
3. **Bad data:** use a reviewed SQL fix. Restore from a backup only as a last resort (`../runbooks/restore-backup.md`).

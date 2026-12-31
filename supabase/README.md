# Central CRM — Supabase

Project ref: `ltgkeuqernswusnxlujl`

Both mobile apps use this same project:
- Adviser app: `com.tajmahal.poonak.next`
- Manager app: `com.tajmahal.poonak.manager`

## Security model

- Mobile apps contain only the Supabase publishable key. Never embed the service-role key in either APK.
- All CRM tables use RLS. Active adviser sessions are limited by ownership, collaboration membership, or public property-file visibility. The manager role can access office-wide records.
- Public Auth account creation cannot create a CRM profile. The Auth trigger requires a consumed, unexpired, phone-bound manager activation invite.
- `issue-adviser-code` requires a valid manager JWT. `redeem-adviser-code` validates a one-time code and phone itself, so its gateway JWT verification is disabled intentionally. `create-adviser` is retired and returns HTTP 410.
- Activities and ownership history are append-only for authenticated users. Only the manager can read ownership history.
- Duplicate phone numbers are allowed; a manager-only security-invoker view surfaces duplicates across the office without blocking data entry.
- Never expose service-role credentials in source code, app settings, logs, or chat.

## Database migrations

`20261230212620_initial_crm_schema.sql` is the squashed baseline representing the current CRM schema. The intermediate historical migration versions are retained as no-op files because their final schema changes are already included in the baseline. The live project has these versions recorded in its migration ledger.

Later changes are normal incremental migrations. Keep each new SQL change in `supabase/migrations` with the exact version recorded by the Supabase migration ledger.

`schema_snapshot.sql` is a readable copy of the current schema for inspection and manual recovery; it is not an incremental migration.

## Auth dashboard prerequisite

Before activating the first adviser, confirm that the Phone provider and password-based phone sign-in are enabled under Supabase Auth providers. The redemption function creates the phone user as confirmed after validating the manager-issued activation code, so an SMS delivery provider is not required for this code-based onboarding flow. This provider toggle is a project Auth setting and is not exposed by the connected database tools.

## Edge Functions

Source is versioned under `supabase/functions`. JWT settings are in `supabase/config.toml`.

Deploy after linking the project with the Supabase CLI:
```sh
supabase functions deploy issue-adviser-code
supabase functions deploy redeem-adviser-code
supabase functions deploy create-adviser
```

Configure Supabase server secrets through the Supabase dashboard or CLI. Do not commit them.

## Known remaining work

- Property/client media is still device-local; private Storage bucket, upload/download and access policies are not yet implemented.
- Two-device sync is implemented for structured CRM records; live multi-device verification is still required.
- The adviser app's local cache is app-private SharedPreferences but is not separately encrypted at rest yet.
- Deal commission/participant workflows and full daily/weekly/monthly manager reports remain to be completed.
- Supabase currently reports Leaked Password Protection disabled. Enable it from Auth security settings when supported by the project's plan.

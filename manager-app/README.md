# Taj Mahal Poonak Manager

Standalone Flutter Android app for management staff.

- Application ID: `com.tajmahal.poonak.manager`
- Uses the shared Supabase project and manager-only profile role.
- No service-role key is included in the app.
- Adviser activation codes are issued through the authenticated `issue-adviser-code` Edge Function.
- Advisers activate their own account through `redeem-adviser-code` and choose their own password.
- Direct adviser account creation is disabled; the legacy `create-adviser` function returns HTTP 410.
- Build is handled by GitHub Actions; no local computer is required.

The first manager account must be provisioned securely in Supabase Auth and linked to a `profiles` row with role `manager` and `is_active=true`. Public sign-up is intentionally not available.

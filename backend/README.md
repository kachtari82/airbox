# Air box backend (accounts)

This is the database behind the login version of the dashboard. It runs on Supabase.

## One-time setup

1. Create a project at supabase.com (pick a region near your customers, e.g. Frankfurt or Zurich).
2. In the project, open **SQL Editor**, paste the whole of `schema.sql`, and run it.
3. Under **Authentication > URL Configuration**, set **Site URL** to the address of the dashboard
   (for example `https://kachtari82.github.io/airbox/app/`). Confirmation and password-reset emails link there.
4. Under **Project Settings > API Keys**, copy the **Project URL** and the **publishable key**
   (`sb_publishable_...`) into `app/config.js`. Both are public by design.
   Never put the **secret key** (`sb_secret_...`) in the website, the firmware or a chat.

## Adding a box

In the SQL Editor run:

    select * from register_device('Bedroom');

It shows three values once:

- `device_id` and `device_key` go into that box's `secrets.h` (`DEVICE_ID`, `DEVICE_KEY`).
- `claim_code` is what the owner types into the website to link the box to their account. Print it on the box.

Only a hash of the key is stored, so it cannot be shown again. If you lose it, register the box again.

## What is protected, and how

- A signed-in user can read only the boxes linked to their account and those boxes' readings (row-level security).
- Nobody can write readings except a box that presents its own id and key (`ingest`).
- Linking a box needs its claim code and works once (`claim_device`).
- `register_device` can only be run by you in the SQL Editor.

## Known gaps before selling

- Sign-up emails use Supabase's built-in sender, which is limited to a few emails per hour. Connect your own
  email service (Authentication > Emails > SMTP) before real customers sign up.
- No way yet for a user to unlink a box, rename it in the website, or delete their account.
- Claim attempts are not rate-limited beyond Supabase's general limits.
- Old readings are kept forever; decide on a retention period.

# Telegram channel publishing setup

The Android app must never contain the Telegram bot token. The token belongs only in a server-side secret.

## 1. Create a Telegram channel
Create a public channel if possible and choose a username such as `@TajMahalPoonak`. A public username is the simplest channel identifier.

## 2. Create the bot
Open [@BotFather](https://t.me/BotFather), send `/newbot`, choose a display name and a username ending in `bot`. Store the returned token privately. Do not commit it, paste it into source code, or send it in chat.

## 3. Add the bot as channel administrator
Open the channel's Administrators settings, add the new bot, and grant only the permission to post messages. The bot must be an administrator to publish to the channel.

## 4. Deploy the Cloudflare Worker
Create a Worker in Cloudflare and deploy `backend/telegram_worker.js`. Configure these Worker secrets/variables in its Settings:
- `TELEGRAM_BOT_TOKEN`: token received from BotFather (secret).
- `TELEGRAM_CHAT_ID`: public channel username, including @, e.g. `@TajMahalPoonak`. For a private channel, use its numeric chat ID.
- `TAJ_MAHAL_APP_KEY`: a long random secret generated for this app (secret).

The endpoint will be `https://YOUR-WORKER.workers.dev/publish`. The app sends JSON with `text` and optional `photos` (each photo has `name`, `mimeType`, and base64-encoded bytes) using `Authorization: Bearer YOUR_APP_KEY`.

## 5. Current endpoint contract
- POST `/publish`
- JSON: `{ "text": "ad text", "photos": [] }`
- Up to 10 photos per post in this initial endpoint.
- Successful response: `{ "ok": true, "published": true }`

The app-side settings screen and publish action must be connected to the deployed Worker URL and app key before publishing is enabled. Never put the Telegram bot token in the Android app. Test first in a private test channel.

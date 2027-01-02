# Set up Recap for yourself

Start with the iPhone quickstart. You don't need a Recap server, subscription or API key for the on-device route. Self-hosting is optional and is covered below.

## iPhone-first quickstart

### What you need

- An iPhone on iOS 27 or later. To write recaps on the iPhone itself, Apple’s on-device language model must be available and ready. You can instead [use a model on your computer](#optional-use-a-model-on-your-computer) or use your own cloud AI.
- A Mac with Xcode 27.3 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple Developer Program membership to build the app yourself. Or install a TestFlight build someone shares with you (see [Route B](#route-b-someones-testflight-build)). Membership costs $99 per year in the US; see [Apple's program page](https://developer.apple.com/programs/) for current pricing.
- Wi-Fi and storage for speech models if you want to import audio. Parakeet is about 483 MB. A text transcript is a quicker first test and doesn't need a speech model or pendant.

### Install and try your first recap

1. Install the app: follow [build it yourself](#route-a-or-c-build-it-yourself), creating `Config/Local.xcconfig` with your own team and bundle ID (for an app-only setup, leave the server host and Sentry DSN at their defaults), or install a TestFlight build ([Route B](#route-b-someones-testflight-build)).
2. Open Recap and tap **Use Without an Account** on the welcome screen. On a new installation with no saved AI keys, account, server choice or earlier setup, **On-Device Only** turns on by itself when Apple's model is available. Check it in Home's **⋯** menu → **Settings** → **Privacy & Data**, and turn it on if it is off. Transcripts and recaps are made on the iPhone; backup, sharing and Recap in Claude keep their own settings.
3. On an empty Home tap **Import Recording or Transcript…** (with conversations, tap **⋯** → **Import Recording or Transcript…**). To use a file, tap **Add a File**, then **Browse** if it isn't in **Recents**. Or copy a short transcript and tap **Paste** in Recap. Under **When was this?**, check the date, then tap **Add**. You can use the example in [First recap troubleshooting](FIRST-RECAP-HELP.md).
4. Tap **Done**, then go back from **Imports** and close **Settings**. Keep Recap open and look for the imported conversation on Home. The conversation's **Transcript** tab shows the text, even before the recap is ready. If **On-Device Only** turned on by itself, the phone also writes recaps for older conversations. If you turned it on yourself, choose a conversation from the last two days.
5. To try audio, go to **Settings** → **Transcription**, choose **On iPhone**, and download **Parakeet** on Wi-Fi or choose **Apple**. Import an audio file the same way and look for its transcript before checking for a recap. You can also pair an Omi under **Settings** → **Pendant** → **Pair Pendant**.

**Not yet tested on a real iPhone with the public build:** installing under another Apple developer team, transcribing audio on the phone with Parakeet or Apple, and pairing an Omi for the first time. In the iOS 27.3 Simulator, standard Parakeet and the higher-accuracy model both downloaded and saved transcripts of synthetic recordings up to about five minutes.

No recap yet? See [First recap troubleshooting](FIRST-RECAP-HELP.md). **Use Without an Account** does not provide a server backup. Keep your original files until you've checked the import.

### Optional: use a model on your computer

You can use LM Studio, Ollama, or another server that provides OpenAI-compatible `/v1/models` and `/v1/chat/completions` endpoints. The iPhone must be able to reach the server. Enter the computer’s network address, not the loopback address shown on the computer.

1. Turn off **On-Device Only** in **Settings** → **Privacy & Data** if you turned it on yourself.
2. Open **Settings** → **AI** → **Add Your Own Model**. Enter an address such as `192.168.1.20:1234` or `http://computer.local:11434/v1`. Use HTTPS for a public hostname or a full Tailscale `.ts.net` name. An HTTP address or a hostname that resolves to it must stay on a local or private network.
3. Add a key if the server requires one, then tap **Check**. If iOS asks, allow Recap to use your local network. If you already denied it, turn **Local Network** on for Recap in iPhone Settings and check again.
4. Pick one of the returned models and tap **Use Model**. Checking an address or tapping a model in the list does not change your active settings.

Recap sends text for first recaps, rewrites, day and week summaries, topic summaries, template requests, and Ask to the address you enter. Your model receives text, not recordings. This does not change your transcription, backup, or Related Links settings. If your computer is unavailable, the recap waits; Recap does not fall back to a paid key or Recap Cloud. Wake the computer and reopen Recap to try again. If the conversation and recap instructions cannot fit the model’s context window, Recap shows a failure instead of saving a recap from silently shortened text.

For Ask, Recap finds relevant passages on your iPhone and sends them to your model to answer and cite. Your model doesn’t need function tools. Personal Ask answers questions about recordings; it doesn’t run actions or use attachments. If it can’t answer, Recap keeps your question.

### Optional: cloud AI

You can also use a cloud AI provider. Turn off **On-Device Only**, then go to **Settings** → **AI** → **Add Account** and add your own API key. Choose a model from that provider under **First Recap**. If you only have an OpenAI or Gemini key, choose a model from that provider under **Improve With** as well. Day and week summaries and Ask use **Improve With** by default, so choosing only **First Recap** can leave those features without a key. The provider receives your transcript and bills you directly for use.

For cloud transcription, add an [OpenRouter](https://openrouter.ai) key in **Settings** → **AI** → **Advanced** → **OpenRouter** → **API Key** → **Save Key**. Then go to **Settings** → **Transcription**, choose **Cloud**, choose a model under **Cloud Model**, and leave **Skip silence** on (only stretches with speech are sent). **If Cloud fails, use this iPhone** is on by default; turn it off if failed cloud transcriptions should wait instead of falling back. Cloud transcription is unavailable while **On-Device Only** is on. The OpenRouter key pays for cloud transcription; your Claude, OpenAI or Gemini account pays for recaps and Ask.

## Contents

1. [Choose how you will run it](#1-choose-how-you-will-run-it)
2. [What you need](#2-what-you-need)
3. [Set up your server](#3-set-up-your-server)
4. [Get the app onto your iPhone](#4-get-the-app-onto-your-iphone)
5. [First run on the iPhone](#5-first-run-on-the-iphone)
6. [Keep it running](#6-keep-it-running)
7. [Optional extras](#7-optional-extras)
8. [Troubleshooting](#troubleshooting)

## 1. Choose how you will run it

There are three ways. Pick one before you start.

| | **A. App only** | **B. Someone's TestFlight build + your server** | **C. Your own build + your server** |
| --- | --- | --- | --- |
| What you do | Build the app, skip the server | Install a build someone shares with you on TestFlight; run your own server | Build and sign the app yourself; run your own server |
| Needs a Mac and Xcode | Yes | No | Yes |
| Apple signing | Paid Apple Developer Program membership | Provided by the build owner | Paid Apple Developer Program membership |
| Needs a server and a domain | No | Yes | Yes |
| Recording and transcripts | Pendant or import; phone transcription | Pendant or import; phone or server transcription | Pendant or import; phone or server transcription |
| Recaps and Ask | Device model, a model on your computer, or your own cloud provider | Device model, a model on your computer, or your own cloud provider | Device model, a model on your computer, or your own cloud provider |
| Account, backup to your server | No | Yes | Yes |
| Sign in with Apple | No | Yes | Yes |
| Passkeys | No | No (the build only trusts its owner's domain) | Yes |
| Server push (instant "Send to Recap" delivery) | No | No (only the build's owner can send pushes to it) | Yes, optional |
| Use your recaps from Claude or another AI assistant (the connector) | No | Only with a Services ID from the build owner's team (see [the connector](#use-your-recaps-from-claude-the-connector)) | Yes, optional |

Route B is the easiest if you can join a TestFlight build (see [the public beta](#route-b-someones-testflight-build)). Route C gives you everything.

> **Route B needs a recent build.** The build must have the **Use Your Own Server…** button on its sign-in page. The public beta has it; for another build, ask whoever invites you to make sure it is new enough.

Recap also works with no account at all: on first launch choose **Use Without an Account**. Pendant recording, imports and phone transcription work without a server.

## 2. What you need

Everyone:

- An iPhone on iOS 27 or later.
- An [Omi](https://www.omi.me) pendant to record with. Without one you can still import audio files and transcripts.
- For cloud recaps and Ask, your own AI key. Recap works with [Anthropic (Claude)](https://console.anthropic.com), [OpenAI](https://platform.openai.com) or [Google Gemini](https://aistudio.google.com) keys. For cloud transcription, add an [OpenRouter](https://openrouter.ai) key. Transcription on the phone is free.

Routes B and C (your own server):

- A small Linux server you can reach over the internet. Any provider works (for example Linode, DigitalOcean, Hetzner or a computer at home with a public address). Choose Ubuntu 24.04 LTS, at least 2 CPU cores, 4 GB of memory and 60 GB of disk for the server itself. For transcription and speaker labels on the server, use 4 CPU cores and 8 GB of memory: the server container is limited to 1 GB, the voice worker to 3 GB and 4 threads, and optional Granite embeddings add 2 GB. The server refuses new uploads when less than 15 GB is free, so give it room.
- A domain name you control, so the server can have an address like `recap.yourdomain.com` with HTTPS. Any registrar works.
- About an hour (longer with server transcription), and some comfort typing commands over SSH.

Routes A and C (your own build):

- A Mac with Xcode 27.3 or later.
- An [Apple Developer Program](https://developer.apple.com/programs/) membership ($99 a year in the US) to provision the app’s capabilities.

## 3. Set up your server

Skip this section for Route A.

You will end up with three parts on the server:

- **The Recap server**, a Python program in a Docker container. It listens only on the server itself, at `127.0.0.1:8850`.
- **Caddy**, a web server in front of it that gets an HTTPS certificate for your domain automatically and passes requests through.
- **Your data and keys**, in two folders: `/srv/recap` (the database and uploaded files) and `/etc/recap/secrets` (keys). Keys never go in the code folder or in git.

All commands below run on the server as root. Log in with `ssh root@<server address>`, or log in as your user and run `sudo -i` first.

### 3.1 Point your domain at the server

1. Find your server's public IPv4 address in your provider's dashboard.
2. At your domain registrar (or DNS provider), add an **A record**: name `recap` (or whatever you like), value the server's IPv4 address. If your server also has an IPv6 address, add an **AAAA record** with it too.
3. Wait a few minutes, then check from your own computer: `ping recap.yourdomain.com` should show your server's address.

From here on, `recap.yourdomain.com` stands for the address you chose.

### 3.2 Open the firewall for web traffic

The server must accept connections on ports 80 and 443 (Caddy needs both to get its certificate). If your provider has a cloud firewall, allow TCP 22, 80 and 443 there. If you use Ubuntu's `ufw`:

```sh
ufw allow OpenSSH
ufw allow 80/tcp
ufw allow 443/tcp
ufw enable
```

`ufw enable` asks `Proceed with operation (y|n)?`; answer `y`.

Do **not** open port 8850. The Recap server is only reached through Caddy.

### 3.3 Install the tools

Update the system and install the basic tools:

```sh
apt update && apt upgrade -y
apt install -y git python3 sqlite3 gettext-base ca-certificates curl
```

If the upgrade asks which services to restart, press Enter. If it asks for a reboot (or `/var/run/reboot-required` exists afterwards), run `reboot`, reconnect, and continue.

Install Docker Engine from Docker's own repository ([Docker's instructions](https://docs.docker.com/engine/install/ubuntu/)):

```sh
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
apt update
apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
docker compose version
```

The last line should print a version number.

Install Caddy from Caddy's own repository ([Caddy's instructions](https://caddyserver.com/docs/install#debian-ubuntu-raspbian)):

```sh
apt install -y debian-keyring debian-archive-keyring apt-transport-https
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list
chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
apt update
apt install -y caddy
```

### 3.4 Get the code

```sh
git clone https://github.com/mrkinglollipop/Recap.git /opt/recap
cd /opt/recap
git rev-parse HEAD
```

Use your own fork instead if you made one (see [GITHUB.md](GITHUB.md)). The latest reviewed code is on `main`. The last command prints the full 40-character commit, such as `5205c015c2376fdf2848f215699b4229fc2efb3b`: that is the **release** you are about to run. Write it down. Use the full commit wherever `RECAP_RELEASE` is set and in image tags; `deploy/start-worker.sh` requires it.

### 3.5 Make the data and secrets folders

The server runs as user number 10001 inside its container, so that user owns its folders. Nobody else can read them.

```sh
install -d -o 10001 -g 10001 -m 0700 /srv/recap
install -d -m 0755 /etc/recap
install -d -o 10001 -g 10001 -m 0700 /etc/recap/secrets
```

### 3.6 Fill in your settings

Copy the example settings file and open it in a text editor:

```sh
cp /opt/recap/deploy/recap.env.example /etc/recap/recap.env
nano /etc/recap/recap.env
```

Change these lines. Leave every other line as it is. Nothing in this file is secret.

| Setting | Route B (someone's TestFlight build) | Route C (your own build) |
| --- | --- | --- |
| `RECAP_RELEASE` | The full 40-character commit from step 3.4 | Same |
| `RECAP_PUBLIC_HOST` | `recap.yourdomain.com` | Same |
| `RECAP_PUBLIC_URL` | `https://recap.yourdomain.com` | Same |
| `RECAP_OAUTH_ISSUER` | `https://recap.yourdomain.com` | Same |
| `RECAP_PASSKEY_RP_ID` | `recap.yourdomain.com` | Same |
| `RECAP_APPLE_AUDIENCE` | The build's bundle id: `com.matthewschwartz.recap` for the public beta; for another build, ask whoever invited you | Your bundle id, for example `com.yourname.recap` |
| `RECAP_APP_URL_SCHEME` | The same bundle id as above | Your bundle id |
| `RECAP_APPLE_TEAM_ID` | Leave as it is | Your 10-character Apple Team ID (sign in to [your developer account](https://developer.apple.com/account) and look under **Membership details**; see [Apple's Team ID page](https://developer.apple.com/help/glossary/team-id/)) |
| `RECAP_APPLE_APP_ID` | Leave as it is | Your Team ID, a dot, your bundle id: `ABCDE12345.com.yourname.recap` |
| `RECAP_OWNER_TIME_ZONE` | Your time zone, for example `America/Chicago` ([list](https://en.wikipedia.org/wiki/List_of_tz_database_time_zones)) | Same |

Save (in nano: Ctrl-O, Enter, Ctrl-X). Then make the file readable only by root:

```sh
chmod 0400 /etc/recap/recap.env
```

Leave `RECAP_PROCESSING_MASTER_KEY_FILE` as it is; it points at the key you make in step 3.8 for server transcription.

The bundle id matters: when you sign in, Apple gives the app a token addressed to that bundle id, and your server only accepts tokens addressed to the bundle id in `RECAP_APPLE_AUDIENCE`. If it is wrong, sign-in fails.

### 3.7 Make the server's keys

Three keys protect what the server stores. Make them once. **If you lose them, the server cannot read what it stored**, so you will copy them somewhere safe in step 3.11.

The first is the server's sealing keyring, which opens stored Apple refresh tokens:

```sh
cd /opt/recap
python3 deploy/server-keygen.py /etc/recap/secrets/server_keys.json
chown 10001:10001 /etc/recap/secrets/server_keys.json
```

The mirror key (which encrypts the copy of your recaps the server keeps for search and the connector) and the processing master key (which protects server transcription data, voiceprints and results) are made in the next step, once the server's image exists. The server never creates the processing master key itself.

### 3.8 Build and start the server

Set up a short name for the Docker Compose command, so the next commands stay readable. Run this line again whenever you open a new SSH session:

```sh
cd /opt/recap
dc() { docker compose -p recap -f deploy/compose.yaml --env-file /etc/recap/recap.env "$@"; }
```

Build the server's image. This takes a few minutes the first time. Use the full 40-character commit from step 3.4 in place of `RELEASE`:

```sh
docker build -f deploy/server.Dockerfile -t recap-server:RELEASE .
```

Make the mirror key and the processing master key with the image you just built:

```sh
docker run --rm --network none --user 10001:10001 -v /etc/recap/secrets:/keys --entrypoint python recap-server:RELEASE -c "
import os
from cryptography.fernet import Fernet
fd = os.open('/keys/mirror.key', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
os.write(fd, Fernet.generate_key())
os.close(fd)
print('mirror key made')"
docker run --rm --network none --user 10001:10001 -v /etc/recap/secrets:/keys --entrypoint python recap-server:RELEASE -m recap_server.processing.keys generate --out /keys/processing_master.key
chmod 0500 /etc/recap/secrets
ls -ln /etc/recap/secrets
```

The list should show `mirror.key`, `processing_master.key` and `server_keys.json`, all owned by `10001 10001` and readable only by their owner (`-r--------`).

Create the database, then start the server:

```sh
dc run --rm service migrate
dc up -d service
sleep 20
curl -fsS http://127.0.0.1:8850/v1/health
```

The last command should print `{"ok":true}`. If it does not, see [Troubleshooting](#troubleshooting).

Check the log once:

```sh
docker logs recap-service-1 2>&1 | tail -20
```

You should see `mirror key: using RECAP_MIRROR_KEY_FILE (outside the data volume)` and `Application startup complete.`

### 3.9 Put Caddy in front

Write Caddy's configuration from the template, using your settings:

```sh
cd /opt/recap
cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.original
( set -a; . /etc/recap/recap.env; set +a
  envsubst '$RECAP_PUBLIC_HOST $RECAP_APPLE_APP_ID' < deploy/recap.caddy.template > /etc/caddy/Caddyfile )
caddy validate --config /etc/caddy/Caddyfile
systemctl reload caddy
```

`caddy validate` must end with `Valid configuration`. Only then reload.

This replaces Caddy's default page. If this server already runs other websites through Caddy, do not overwrite the file: write the output to `/etc/caddy/recap.caddy` instead and add the line `import /etc/caddy/recap.caddy` to your existing Caddyfile.

### 3.10 Check it from the internet

From your own computer (not the server):

```sh
curl https://recap.yourdomain.com/v1/health
```

It should print `{"ok":true}`. The first request can take up to a minute while Caddy gets its certificate. Then, for Route C only:

```sh
curl https://recap.yourdomain.com/.well-known/apple-app-site-association
```

It should print your Team ID and bundle id, like `{"webcredentials":{"apps":["ABCDE12345.com.yourname.recap"]}}`. Your iPhone reads this file to trust your server for passkeys.

### 3.11 Copy your keys and settings somewhere safe

Copy the whole `/etc/recap/secrets` folder and `/etc/recap/recap.env` off the server into a place only you can open, such as an encrypted folder in your password manager. Do this now, and again whenever you add a key or change a setting. Never put these files in git, email or a chat.

From your own computer:

```sh
scp -r root@recap.yourdomain.com:/etc/recap/secrets ./recap-server-secrets
scp root@recap.yourdomain.com:/etc/recap/recap.env ./recap.env
```

Move `recap-server-secrets` and `recap.env` into your safe place. Treat `recap.env` like the secrets folder: it may hold secrets (for example if you add optional services). The copied secrets folder (and `recap.env`) keeps the server's read-only mode, so before deleting either copy from your Downloads or desktop run:

```sh
chmod -R u+w recap-server-secrets
chmod u+w recap.env
```

The secrets folder holds `server_keys.json`, `mirror.key`, `processing_master.key` and any Apple `.p8` keys you add later. Without `mirror.key`, the server's copy of your recaps cannot be read; without `processing_master.key`, server transcription data cannot be decrypted. Without `recap.env`, you must fill in your settings again.

Your server is ready. Go on to the app.

## 4. Get the app onto your iPhone

### Route B: someone's TestFlight build

**Public beta.** Join the public beta at [https://testflight.apple.com/join/2aWsVdPR](https://testflight.apple.com/join/2aWsVdPR). TestFlight shows the app as **Recap Pendant** (**Recap** on the Home Screen). The beta follows `main` but can be some days behind; it needs iOS 27.0 or later, is iPhone only, and places are limited. Its bundle id is `com.matthewschwartz.recap`: use it for `RECAP_APPLE_AUDIENCE` and `RECAP_APP_URL_SCHEME`.

The build's default sign-in goes to the owner's own server, which takes no new accounts. On first launch, choose **Use Without an Account**, or **Use Your Own Server…** before you sign in. See [First run](#5-first-run-on-the-iphone).

**Another shared build:**

1. Give the person who ships the build the email address of your Apple Account. They add you as an **external tester** in App Store Connect. (Apple reviews the first build of each version before external testers can install it, so the first invitation can take a day or two.)
2. On your iPhone, install [TestFlight](https://apps.apple.com/app/testflight/id899247664) from the App Store.
3. Open the invitation email on the iPhone and tap **View in TestFlight**, then **Accept** and **Install**.
4. Go on to [First run](#5-first-run-on-the-iphone).

Things to know about a shared build:

- The build's owner can see its crash reports (which device, which screen, the error), but not your recordings, transcripts or recaps.
- When the owner stops shipping builds, TestFlight builds expire after 90 days. Plan to move to Route C if you depend on it.
- Sign in with Apple works without a Sign in with Apple key from the build's owner. Deleting your account in the app on Route B cannot revoke Recap's Apple sign-in, because the server has no key for the build's team; to unlink it, revoke access in your Apple Account settings under **Sign in with Apple** ([Apple's instructions](https://support.apple.com/en-us/102571)).

### Route A or C: build it yourself

Do these steps on your Mac.

**4.1 Install the tools.** Install Xcode 27.3 or later from the Mac App Store and open it once to finish its setup. Install [Homebrew](https://brew.sh) if you do not have it, then XcodeGen:

```sh
brew install xcodegen
```

**4.2 Get the code.**

```sh
git clone https://github.com/mrkinglollipop/Recap.git ~/Code/Recap
cd ~/Code/Recap
```

**4.3 Choose your identity.** Your bundle id is the app's unique name, written backwards like a domain: `com.yourname.recap`. Pick one nobody else uses and keep it forever (changing it later makes a different app with empty data). Find your Team ID in your [developer account](https://developer.apple.com/account) under Membership details.

Create `Config/Local.xcconfig` with your values. This file stays on your Mac; git ignores it.

```
RECAP_TEAM_ID = ABCDE12345
RECAP_BUNDLE_ID = com.yourname.recap
```

For Route A, omit `RECAP_SERVER_HOST` from this file and choose **Use Without an Account** instead of signing in. The default host is `recap.example.com`.

For Route C, add `RECAP_SERVER_HOST = recap.yourdomain.com` using your own host, **without** `https://` (the build adds it). Leave `RECAP_SENTRY_DSN` empty to keep crash reporting off unless you have your own [Sentry](https://sentry.io) project; if you do, add `RECAP_SENTRY_DSN = <your DSN without https://>`.

**4.4 Let Xcode create your App IDs.** Sign in to Xcode with your Apple Account (Xcode, Settings, Accounts, +). Then:

```sh
xcodegen generate
open Recap.xcodeproj
```

In Xcode, choose the **Recap** scheme and your iPhone (connected by cable the first time, with [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) turned on). Press Run (⌘R). Signing is automatic: on the first build Xcode registers your App IDs and turns on the capabilities Recap asks for (Sign in with Apple, iCloud, App Groups, Associated Domains, Push Notifications, HealthKit, and the background-processing and memory capabilities). If Xcode reports a signing error, select the Recap target, open **Signing & Capabilities**, choose your team, and check that the bundle ID matches `Config/Local.xcconfig`. If the bundle ID is already taken, choose another and run `xcodegen generate` again.

#### Try the simulator without a signing account

Leave `Config/Local.xcconfig` out and use Xcode 27.3 or later. From the checkout, run:

```sh
xcodegen generate
xcodebuild -project Recap.xcodeproj -scheme Recap -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData/simulator \
  CODE_SIGN_IDENTITY=- build
```

Boot an iPhone simulator, then drag `DerivedData/simulator/Build/Products/Debug-iphonesimulator/Recap.app` onto it. Keep local signing on: turning signing off builds the app but prevents it from opening its Keychain at launch. The simulator is useful for trying text import; speech models and pendant pairing still need an iPhone check.

**4.5 Set up Sign in with Apple on your server (Route C).** Sign in with Apple works without a key: the server verifies Apple's signed identity token. A Sign in with Apple key lets the server exchange the authorization code and revoke Apple sign-in when you delete your account. The key belongs to the app's Apple team, so on Route B skip this step and leave `RECAP_APPLE_KEY_ID` empty; to unlink Apple after deleting your account, revoke access in your Apple Account settings under **Sign in with Apple** ([Apple's instructions](https://support.apple.com/en-us/102571)).

1. In [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list), open your app's identifier (`com.yourname.recap`), check that **Sign in with Apple** is on and set as a primary App ID, and save.
2. Go to **Keys**, click **+**, name it "Recap server", tick **Sign in with Apple**, click **Configure**, choose your primary App ID, then **Save**, **Continue** and **Register** ([Apple's instructions](https://developer.apple.com/help/account/configure-app-capabilities/create-a-sign-in-with-apple-private-key)).
3. **Download** the key (a `.p8` file). Apple lets you download it only once. Note the **Key ID** shown next to it.
4. Copy it to the server and lock it down:

   ```sh
   scp AuthKey_XXXXXXXXXX.p8 root@recap.yourdomain.com:/root/siwa_key.p8
   ```

   Then on the server:

   ```sh
   chmod 0700 /etc/recap/secrets
   install -m 0400 -o 10001 -g 10001 /root/siwa_key.p8 /etc/recap/secrets/siwa_key.p8
   rm /root/siwa_key.p8
   chmod 0500 /etc/recap/secrets
   chmod 0600 /etc/recap/recap.env
   sed -i 's/^RECAP_APPLE_KEY_ID=.*/RECAP_APPLE_KEY_ID=YOURKEYID/' /etc/recap/recap.env
   chmod 0400 /etc/recap/recap.env
   cd /opt/recap && dc up -d --force-recreate service
   ```

   Replace `YOURKEYID` with the Key ID. Add the `.p8` to your safe copy of the secrets (step 3.11).

**4.6 Optional: your own TestFlight.** To install without a cable, or to share with your family, archive in Xcode (Product, Archive) and upload to App Store Connect, then add testers in TestFlight. See Apple's [TestFlight overview](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview). People in your App Store Connect team can test without Apple's review; anyone else is an external tester, and the first build of each version goes through Apple's beta review.

## 5. First run on the iPhone

1. Open Recap. You can decline the contacts and motion prompts to try an import. Allow Bluetooth when pairing a pendant. Notifications are optional.
2. **Route B only:** the build starts pointed at its owner's server, which takes no new accounts. Before signing in, tap **Use Your Own Server…** (below the sign-in buttons). In the **Your Server** sheet, type your server's address in **Server Address** (`recap.yourdomain.com`; `https://` is optional, and only HTTPS works) and tap the checkmark. The app checks your server answers before saving. If it says "No Recap server answered at that address", check the address and step 3.10. The sign-in page then shows your server with a **Change** link. You can change servers only while signed out. If you tapped **Use Without an Account**, the same sign-in options are behind **Sign in to Recap** at the top of Settings. After you sign in, Settings, Account & Backup shows your server under the "Signed in with…" line.
3. Tap **Continue with Apple** (Routes B and C), or **Use Without an Account** (Route A, or to try it first). Sign-in creates your account on your server.
4. If you set up an account and backup, save the **recovery code** the app shows (the app hides the code while the screen is being recorded or mirrored). It is the only way back into your backup if you lose every signed-in device. Keep it with your server keys. This step does not apply when you choose **Use Without an Account**.
5. Pair the pendant when the app offers to, or later in Settings, Pendant; otherwise import audio or a transcript from Home (on an empty Home tap **Import Recording or Transcript…**; with conversations, use the ⋯ menu).
6. Follow the [iPhone-first quickstart](#iphone-first-quickstart) to set up transcription and recaps.
7. Check your transcript and recap; if you signed in, check your backup status in Settings, Account & Backup.

## 6. Keep it running

### Update the server

To update to the latest code on `main`:

```sh
cd /opt/recap
git pull
git rev-parse HEAD
```

Note the new full 40-character commit, then:

```sh
dc() { docker compose -p recap -f deploy/compose.yaml --env-file /etc/recap/recap.env "$@"; }
docker build -f deploy/server.Dockerfile -t recap-server:NEWRELEASE .
sqlite3 /srv/recap/recap-server.sqlite ".backup '/root/recap-before-NEWRELEASE.sqlite'"
sqlite3 /root/recap-before-NEWRELEASE.sqlite 'PRAGMA integrity_check; PRAGMA foreign_key_check;'
```

Continue only if the backup prints `ok` with no foreign-key violations. Let active uploads and worker jobs finish. Stop any running workers that share the database before migrating.

```sh
dc stop service
# Continue only after a clean stop. Exit 137 means Docker forced the stop.
docker inspect -f '{{.State.ExitCode}}' recap-service-1
dc logs --tail 20 service
```

Once the current stop has logged `Application shutdown complete`:

```sh
chmod 0600 /etc/recap/recap.env
sed -i 's/^RECAP_RELEASE=.*/RECAP_RELEASE=NEWRELEASE/' /etc/recap/recap.env
chmod 0400 /etc/recap/recap.env
dc run --rm --no-deps service migrate
dc up -d --no-deps service
until curl -fsS http://127.0.0.1:8850/v1/health >/dev/null 2>&1; do sleep 2; done
curl -fsS http://127.0.0.1:8850/v1/health
```

If you use transcription and speaker labels on the server, rebuild and restart the voice worker at the new commit too:

```sh
RECAP_SRC=/opt/recap bash deploy/start-worker.sh
```

It builds `recap-worker:NEWRELEASE` from the updated checkout and restarts the worker; the models stay in `/srv/recap-models` and are verified again.

If the template `deploy/recap.caddy.template` changed in the update, repeat step 3.9.

To go back, select the previous commit and image with `RECAP_RELEASE` only if you verified that release can open the current database. If the schemas are incompatible, preserve the database and WAL and use a verified recovery plan. Copying an older backup over live data would discard writes since the backup.

### Update the app

- Route B: TestFlight updates the app when the owner ships a build.
- Routes A and C: `git pull`, then `xcodegen generate` and Run in Xcode again. A build installed from Xcode keeps working for up to a year; running it from Xcode again renews it.

### Back up the server

What the server stores:

- `/srv/recap/recap-server.sqlite`: the database (accounts, the encrypted copy of your recaps, processing job records and transcript results).
- `/srv/recap/objects/`: your phone's backup files. The phone encrypts these before upload; the server cannot read them.
- `/srv/recap/processing/`: if you use server transcription, the server's upload copies of recordings and voice-enrollment audio, plus queued first-recap requests. The phone keeps its own recording in this setup, and the database holds results and voiceprints, so it is not in the nightly script below; losing it means the phone can send the audio again.
- `/etc/recap/secrets/`: the keys (`server_keys.json`, `mirror.key`, `processing_master.key` and any `.p8` files). Without `mirror.key` the database's copy of your recaps cannot be read; without `processing_master.key` server transcription data cannot be decrypted. Keep your safe copy from step 3.11.
- `/etc/recap/recap.env`: your settings. It may hold secrets, so copy it off the server with your keys (step 3.11) and keep it separate from the nightly backups.

A simple nightly backup, as root on the server:

```sh
install -d -m 0700 /var/backups/recap
cat > /etc/cron.daily/recap-backup <<'EOF'
#!/bin/sh
set -e
day=$(date +%F)
sqlite3 /srv/recap/recap-server.sqlite ".backup '/var/backups/recap/recap-$day.sqlite'"
tar -C /srv/recap -czf /var/backups/recap/objects-$day.tgz objects
/usr/bin/docker compose -p recap -f /opt/recap/deploy/compose.yaml --env-file /etc/recap/recap.env run -T --rm --no-deps service export-deletions > /var/backups/recap/deletions-$day.json
find /var/backups/recap -type f -mtime +7 -delete
EOF
chmod 0755 /etc/cron.daily/recap-backup
/etc/cron.daily/recap-backup && ls -l /var/backups/recap
```

The nightly script copies the database, `/srv/recap/objects/` and the deletion records (`deletions-*.json`, so a restore does not bring back an account deleted after the backup). It does **not** copy `/srv/recap/processing/`, `/etc/recap/secrets/` or `/etc/recap/recap.env`; keep your safe copies from step 3.11 off the server. The script keeps a week of copies **on the same server**, which protects you from mistakes but not from losing the server. Copy `/var/backups/recap` off the server regularly (your provider's backup service, `rclone` to cloud storage, or `scp` to your own computer). Keep the keys and `recap.env` from step 3.11 separate from these copies.

### Restore from a backup

These steps replace the server's data from a backup. Run them as root on the server with the `dc()` line from step 3.8. **Stop the server first; never restore over a live database.**

On a new server, prepare it before step 1: run steps 3.4–3.8 to clone the code, make the folders and build the image, but skip making new keys and starting the service. Put your saved `/etc/recap/recap.env` (with `RECAP_RELEASE` set to the commit you built) and `/etc/recap/secrets` back with the owners and modes from steps 3.6–3.8, copy your backup files into `/var/backups/recap`, and do step 3.9. If you already started the service in step 3.8, stop it before step 1.

1. Stop the service and any voice worker the way the update steps above do (skip this on a new server). Continue only after a clean stop (exit code `0`, not `137`).

2. Save deletion records from the still-present live database, so accounts deleted after the backup stay deleted (on a new server, copy the newest `deletions-DATE.json` from your backup copy to this path instead):

   ```sh
   dc run --rm --no-deps service export-deletions > /srv/recap/deletions-to-replay.json
   ```

3. Replace the database. This refuses if the live database is still open, keeps the old database beside it as `recap-server.sqlite.before-...`, and starts a new epoch. Use the backup file you want in place of `DATE`:

   ```sh
   cd /opt/recap
   cp /var/backups/recap/recap-DATE.sqlite /srv/recap/restore-input.sqlite
   chown 10001:10001 /srv/recap/restore-input.sqlite
   dc run --rm --no-deps service restore /srv/recap/restore-input.sqlite
   rm /srv/recap/restore-input.sqlite
   ```

4. Put the backup files back and give them to user `10001`:

   ```sh
   tar -C /srv/recap -xzf /var/backups/recap/objects-DATE.tgz
   chown -R 10001:10001 /srv/recap
   ```

5. Replay the deletion records, then remove the replay file:

   ```sh
   dc run --rm --no-deps service reconcile-deletions /srv/recap/deletions-to-replay.json
   rm /srv/recap/deletions-to-replay.json
   ```

6. Start the service, wait until the API answers, then check its health. Restart the voice worker too if you use it:

   ```sh
   dc up -d --no-deps service
   until curl -fsS http://127.0.0.1:8850/v1/health >/dev/null 2>&1; do sleep 2; done
   curl -fsS http://127.0.0.1:8850/v1/health
   RECAP_SRC=/opt/recap bash deploy/start-worker.sh
   ```

After checking your transcript and backup in the app, remove the old `recap-server.sqlite.before-...` file if you do not need it.

## 7. Optional extras

Each is independent; skip any you do not need. Server push is for Route C. The connector works on Route C, and on Route B only with a Services ID from the build owner's team. Server transcription works on Route B and Route C.

### Server push (instant "Send to Recap")

Without push, the app checks the server for new items on its own schedule. With push, the server can wake the app.

1. In your developer account, **Keys**, **+**, tick **Apple Push Notifications service (APNs)**, register, and download the `.p8`. Note its Key ID ([Apple's instructions](https://developer.apple.com/help/account/manage-keys/create-a-private-key)).
2. Install it on the server as `/etc/recap/secrets/apns_key.p8` the same way as the Sign in with Apple key (step 4.5).
3. In `/etc/recap/recap.env` set:

   ```
   RECAP_APNS_KEY_FILE=/run/recap-secrets/apns_key.p8
   RECAP_APNS_KEY_ID=<the key's ID>
   RECAP_APNS_TEAM_ID=<your Team ID>
   RECAP_APNS_TOPIC=<your bundle id>
   ```

4. `dc up -d --force-recreate service`.

### Use your recaps from Claude (the connector)

The server includes a connector so an AI assistant such as Claude can search, read and change your recaps. It needs three separate things: an account signed in on your iPhone, the app's **Recap in Claude** upload, and a **Services ID** for Sign in with Apple on the web.

1. In the app, go to **Settings** → **Recap in Claude** and turn on **Use Recap in Claude**. Choose **Include Audio** if you want audio in the mirror. If another iPhone already shares with Claude, tap **Use This iPhone for Claude**. Uploads go to your Recap server, not to a Claude account, and the server stores them encrypted with `mirror.key`.
2. In Certificates, Identifiers & Profiles, **Identifiers**, **+**, choose **Services IDs**, and register one such as `com.yourname.recap.web`.
3. Open it, tick **Sign in with Apple**, **Configure**: primary App ID your app; domain `recap.yourdomain.com`; return URL `https://recap.yourdomain.com/oauth/apple/callback`. Save ([Apple's instructions](https://developer.apple.com/documentation/signinwithapple/configuring-your-environment-for-sign-in-with-apple)).
4. In `/etc/recap/recap.env` set `RECAP_APPLE_WEB_SERVICES_ID=com.yourname.recap.web`, then `dc up -d --force-recreate service`.
5. In Claude, add a custom connector with the address `https://recap.yourdomain.com/mcp` and sign in with the same Apple Account you use in the app.

On Route C, create the Services ID in your own Apple team as above. On Route B, a Services ID from your own Apple team returns a different Apple user identifier for the same Apple Account, so it does not match the account the TestFlight build created. On Route B the connector works only if the build's owner creates the Services ID in the build's team, registers your domain and return URL, and gives you the Services ID to set here. Passkeys and the recovery code do not link the two.

### Transcription and speaker labels on the server

The server can transcribe recordings and label speakers, so the phone does less work. For recaps, the iPhone can use its on-device model, send text to the model on your computer, or use your cloud AI. This uses a separate voice worker with large speech models and more disk, memory and CPU (see [What you need](#2-what-you-need)). It works on Route B and Route C.

1. Make sure `/etc/recap/recap.env` has `RECAP_RELEASE` set to the full 40-character commit you built the server image from (step 3.4), `RECAP_PUBLIC_URL=https://recap.yourdomain.com` (just the scheme and host, no path or port), and `RECAP_PROCESSING_MASTER_KEY_FILE=/run/recap-secrets/processing_master.key` (already in the example). If you set anything, run `dc up -d --force-recreate service`.

   If `/etc/recap/secrets/processing_master.key` does not exist yet (for example on a server set up before this step), create it with the server image and copy it off the server with step 3.11 (replace `RELEASE` with the full commit). The secrets folder is normally mode `0500`, so open it for writing first and close it again:

   ```sh
   chmod 0700 /etc/recap/secrets
   docker run --rm --network none --user 10001:10001 -v /etc/recap/secrets:/keys --entrypoint python recap-server:RELEASE -m recap_server.processing.keys generate --out /keys/processing_master.key
   chmod 0500 /etc/recap/secrets
   ```

2. Run the worker script as root from the checkout. It builds `recap-worker:RELEASE`, downloads about 1.3 GB of models to `/srv/recap-models` if they are not there yet (checked against pinned SHA-256 hashes), starts the worker and checks it. Later runs verify the models and skip the download.

   ```sh
   cd /opt/recap
   RECAP_SRC=/opt/recap bash deploy/start-worker.sh
   ```

   Wait for `OK: worker running`. Optional: to use OpenRouter cloud speech for the worker, set `RECAP_WORKER_CLOUD_ASR=openrouter` in `/etc/recap/recap.env`, put an OpenRouter key in `/etc/recap/secrets/openrouter.key` owned by `10001` with mode `0400`, and rerun the script; Parakeet stays as the fallback.

3. In the app, go to **Settings** → **Transcription** → **Where Recap Does Its Work** and choose **Recap Server** or **Recap Server Only**. Leave **On-Device Only** off. The **Now** line should say **Using Recap server**.

## Troubleshooting

**`curl http://127.0.0.1:8850/v1/health` fails.** Look at `docker logs recap-service-1 2>&1 | tail -40`.

- `Missing settings` or `must be` messages: a line in `/etc/recap/recap.env` is wrong. Fix it and run `dc up -d service`.
- `RECAP_DATA_DIR must be an existing directory`: step 3.5 did not run.
- A message about the mirror key refusing to start: the key in `/etc/recap/secrets/mirror.key` is not the one the database was made with. Put the right one back from your safe copy. Never make a new one for an existing database.
- `Permission denied`: check the folders and files are owned by `10001` (step 3.5 and `ls -ln /etc/recap/secrets`).

**The app does not show Where Recap Does Its Work.** The server reports processing unavailable when `RECAP_PROCESSING_MASTER_KEY_FILE` is unset or the master key file is missing. Check `ls -ln /etc/recap/secrets` (step 3.8) and `dc logs service | tail -40`.

**`https://recap.yourdomain.com/v1/health` fails but the local check works.** It is Caddy or the network. Check `journalctl -u caddy --since "10 min ago"`. The usual causes are DNS not pointing at the server yet, or ports 80 and 443 blocked by a firewall.

**Sign in with Apple fails in the app.** `RECAP_APPLE_AUDIENCE` does not match the app's bundle id. For Route B, confirm the bundle id with the build's owner (`com.matthewschwartz.recap` for the public beta). Fix the setting and run `dc up -d --force-recreate service`.

**Xcode cannot sign the app.** Check `RECAP_TEAM_ID` in `Config/Local.xcconfig` matches the team selected in Xcode, and that your bundle id is not already taken by someone else (pick another). After changing `Local.xcconfig`, run `xcodegen generate` again.

**Still stuck?** Open an issue on the repository with what you did, what you expected, and what happened. Never paste keys, `recap.env` secrets, or logs that contain your recaps.

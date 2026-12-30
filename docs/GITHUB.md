# Recap on GitHub: a guide for new users

This guide covers everything on GitHub you need to run your own Recap: getting the code, keeping your own copy, staying up to date, the automatic checks, and how to report a problem. You do not need to know git well; each step says exactly what to type or click.

To set up the app and the server themselves, see [SETUP.md](SETUP.md).

## Contents

1. [How the repository works](#1-how-the-repository-works)
2. [Get a GitHub account and git](#2-get-a-github-account-and-git)
3. [Choose: just download, fork, or private copy](#3-choose-just-download-fork-or-private-copy)
4. [Keep your copy up to date](#4-keep-your-copy-up-to-date)
5. [Your own settings and secrets never go in git](#5-your-own-settings-and-secrets-never-go-in-git)
6. [The automatic checks (GitHub Actions)](#6-the-automatic-checks-github-actions)
7. [Report a problem or ask a question](#7-report-a-problem-or-ask-a-question)
8. [Quick reference](#8-quick-reference)

## 1. How the repository works

- Recap is developed here. The `main` branch holds the latest reviewed code.
- **Issues are welcome; outside pull requests are not accepted** (see [CONTRIBUTING.md](../CONTRIBUTING.md)). You may change and run your own copy under the terms in [LICENSE](../LICENSE). If you run a changed copy as a service for other people, read that licence first: it may require you to share your changes.
- Nothing in the repository is tied to anyone's account. The app builds with placeholder values (`com.example.recap`) until you give it yours, and the server reads all its settings from a file on your server.

## 2. Get a GitHub account and git

You need a GitHub account only if you want your own copy on GitHub (a fork or a private copy) or want to open issues. To just download and run the code, git alone is enough.

1. **GitHub account (optional):** sign up at [github.com/signup](https://github.com/signup). Turn on [two-factor authentication](https://docs.github.com/en/authentication/securing-your-account-with-two-factor-authentication-2fa/configuring-two-factor-authentication) right away.
2. **git:**
   - On a Mac, open Terminal and type `git --version`. If git is missing, macOS offers to install the Command Line Tools; accept. (Installing Xcode also installs git.)
   - On an Ubuntu server, `apt install -y git` (the server guide already does this).
3. **Sign git in to GitHub (only for your own copy):** the easiest way is the [GitHub CLI](https://cli.github.com). On a Mac: `brew install gh`, then `gh auth login` and follow the prompts (choose GitHub.com, HTTPS, and log in with a web browser). git then uses that sign-in for pushes.

## 3. Choose: just download, fork, or private copy

| | **Just download** | **Fork** | **Private copy** |
| --- | --- | --- | --- |
| Good for | Running Recap unchanged | Running it with a few changes of your own, in public | Keeping your changes private |
| Your copy is visible to | Nobody (it is only on your computer) | Everyone (forks of a public repository are always public) | Only you |
| Getting updates | `git pull` | **Sync fork** button, or `git pull` | `git pull upstream main` |
| Free automatic checks on GitHub | No | Yes, once you enable Actions | No; run the checks locally |

If unsure, **just download**. You can switch later.

### Just download

On your Mac (for the app) and on your server (for the server):

```sh
git clone https://github.com/mrkinglollipop/Recap.git
```

To clone your own fork instead, use its address from below.

### Fork

1. Open the Recap repository on GitHub and click **Fork** (top right), then **Create fork**. GitHub makes `https://github.com/<you>/Recap`.
2. Clone **your fork**, not the original:

   ```sh
   git clone https://github.com/<you>/Recap.git
   ```

3. Commit and push your changes to it as usual (`git add`, `git commit`, `git push`).

A fork of a public repository is always public: anyone can see your changes, so never commit anything private (section 5). GitHub explains forks in [About forks](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/working-with-forks/about-permissions-and-visibility-of-forks).

### Private copy

GitHub does not allow a private fork of a public repository, so make a new private repository and push the code into it.

1. On GitHub, click **+** (top right), **New repository**. Name it (for example `recap`), choose **Private**, and **do not** add a README, .gitignore or licence. Click **Create repository**.
2. On your Mac:

   ```sh
   git clone https://github.com/mrkinglollipop/Recap.git recap
   cd recap
   git remote rename origin upstream
   git remote add origin https://github.com/<you>/recap.git
   git push -u origin main
   ```

   `upstream` now points at the public Recap (where updates come from) and `origin` at your private copy (where your changes go).

## 4. Keep your copy up to date

To see what changed, look at the repository's commits page. To build the same version later, note its commit with `git rev-parse --short HEAD`.

**Just download:**

```sh
cd recap
git pull
```

**Fork:** on your fork's GitHub page, click **Sync fork**, then **Update branch** ([GitHub's guide](https://docs.github.com/en/pull-requests/how-tos/work-with-forks/syncing-a-fork)). Then `git pull` in each place you cloned it. If you changed the same lines as an update, GitHub offers to open a pull request on your fork so you can resolve the conflict.

**Private copy:**

```sh
cd recap
git pull upstream main
git push origin main
```

After updating:

- **App:** run `xcodegen generate` and build again in Xcode (SETUP.md, section 6).
- **Server:** follow "Update the server" in SETUP.md, section 6. Always update the server, its voice worker if you use server transcription, and the app to the same revision, or update the server first: a newer app may need a newer server.

If `git pull` stops with a message about conflicts, you changed a file the update also changed. If you made no changes you want to keep, `git reset --hard upstream/main` (private copy) or `git reset --hard origin/main` (download or fork) throws your changes away and matches the update. This does not touch `Config/Local.xcconfig`, because git ignores it.

## 5. Your own settings and secrets never go in git

Recap is built so that nothing personal is in the code. Keep it that way in your copy:

| What | Where it lives | In git? |
| --- | --- | --- |
| Your Team ID, bundle id, server host | `Config/Local.xcconfig` on your Mac | **No.** Listed in `.gitignore` |
| Server settings | `/etc/recap/recap.env` on the server | **No.** Outside the code folder |
| Server keys (`server_keys.json`, `mirror.key`, `processing_master.key`, `.p8` files) | `/etc/recap/secrets` on the server, plus your safe copy | **Never** |
| AI keys | The iPhone's keychain, entered in the app | **Never** |
| Your recordings and recaps | Your iPhone, your iCloud, your server | **Never** |

Before every `git commit`, run `git status` and read the list. If you see `Local.xcconfig`, a `.p8`, a `.key`, `recap.env` or anything with "secret" in its name, stop and do not commit it.

If a secret ever reaches GitHub, deleting the file is not enough: it stays in the history. Revoke it straight away and make a new one (for an Apple `.p8`, revoke the key in your developer account under Keys; for an AI key, revoke it in that company's console). See GitHub's [Removing sensitive data](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository).

## 6. The automatic checks (GitHub Actions)

The public repository runs these checks on every pull request and push to `main`:

- **server-tests** runs the server tests on Ubuntu 24.04.
- **privacy** checks the current files and incoming commits for secrets and files that should stay local, such as build settings and signing keys. Never commit personal data: a scanner cannot tell whether a name or address belongs to a real person.
- **lint** reports SwiftLint warnings on Ubuntu 24.04.
- **app-build** compiles the app for the iOS simulator on GitHub's standard [`xcode-27` image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md), selecting Xcode 27.3 explicitly. It does not sign or install the app, run tests, or need an Apple account.

These jobs use only [GitHub's free standard runners for public repositories](https://docs.github.com/en/actions/reference/runners/github-hosted-runners#standard-github-hosted-runners-for-public-repositories). They skip in private copies. They use no repository secrets, no paid larger runners and no self-hosted runners. Pull requests from forks use the same read-only checks; GitHub may require a maintainer to approve a run.

What this means for you:

- **Fork:** If the **Actions** tab asks you to enable workflows in your fork, enable them there if you want these checks.
- **Private copy or local download:** Run the checks yourself. On Ubuntu 24.04, install `libopus0`, `gpg`, `rclone`, `caddy` and `nodejs` with apt, and install [uv](https://docs.astral.sh/uv/). Then run:

  ```sh
  cd server
  uv run --python 3.12 --frozen --with pytest-xdist==3.8.0 pytest -q -rs -n 4
  ```

  For a local compile-only check, select Xcode 27.3 or later, install XcodeGen, and run this from the checkout root:

  ```sh
  xcodegen generate
  xcodebuild build -project Recap.xcodeproj -scheme Recap -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData/ci \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
  ```

  To **run** the app in the simulator, use the [simulator setup instructions](SETUP.md#try-the-simulator-without-a-signing-account) instead.

If a check fails on a snapshot you did not change, open an issue (section 7). If it fails after your own change, click the failed job on the **Actions** tab and read the first `error:` line.

## 7. Report a problem or ask a question

1. Search the repository's **Issues** first; someone may have asked already.
2. Click **Issues**, **New issue**, and say:
   - which route you use (SETUP.md, section 1) and which commit (`git rev-parse --short HEAD`);
   - what you did, what you expected, and what happened instead;
   - the exact error text.
3. **Never** paste keys, the contents of `/etc/recap/secrets`, your AI keys, your recovery code, or logs and screenshots that show your conversations.

Security problems go privately, not in an issue: see [SECURITY.md](../SECURITY.md).

## 8. Quick reference

| I want to | Do this |
| --- | --- |
| Get the code | `git clone https://github.com/mrkinglollipop/Recap.git` |
| See which commit I have | `git rev-parse --short HEAD` |
| Get the latest code | `git pull` (fork: **Sync fork** first; private copy: `git pull upstream main`) |
| See what I changed | `git status` and `git diff` |
| Throw away my changes | `git reset --hard origin/main` (private copy: `upstream/main`) |
| Rebuild the app after an update | `xcodegen generate`, then Run in Xcode |
| Update the server after a pull | SETUP.md, section 6, "Update the server" |

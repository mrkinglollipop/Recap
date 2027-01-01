# Recap

Recap is an iPhone app that records your day through an [Omi](https://www.omi.me) pendant and turns it into recaps you can read, search and ask about. It connects to the pendant over Bluetooth, transcribes and labels speakers on the phone, writes a short summary of each conversation with a full write-up below it, and keeps track of people, places, topics and commitments.

Recap is developed here on the `main` branch and shared under the [GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0).

## Start here

- **[iPhone-first quickstart](docs/SETUP.md#iphone-first-quickstart)**: install the app (TestFlight or your own build) and try an import without a server; optional self-hosting follows.
- **[Recap on GitHub](docs/GITHUB.md)**: getting the code, keeping your copy up to date, the automatic checks, and reporting problems.

## What is here

| Folder | What it is |
| --- | --- |
| `App/`, `Core/`, `Shared/`, `Widgets/` | The iPhone app and its widgets (Swift and SwiftUI, generated with XcodeGen from `project.yml`) |
| `Tests/`, `UITests/` | Unit and UI tests |
| `Config/` | Build settings. `Recap.xcconfig` holds placeholder identity values you replace with your own |
| `server/` | An optional self-hosted server (Python, FastAPI): accounts, encrypted backup, server-side transcription and speaker labels, and a connector for AI assistants |
| `worker/` | The server's voice worker (transcription and speaker labels) |
| `deploy/` | Docker Compose files and templates for running the server |

## Get started

You need an iPhone on iOS 27 or later. You can install a build through the [public TestFlight beta](https://testflight.apple.com/join/2aWsVdPR) (places are limited; see [Route B](docs/SETUP.md#route-b-someones-testflight-build)), or build the app yourself with a Mac, Xcode 27.3 or later, XcodeGen and an Apple Developer Program membership to sign it. You can [try the simulator](docs/SETUP.md#try-the-simulator-without-a-signing-account) without a signing account. With a supported on-device language model you can try a first recap without a server, subscription or API key. You can import a transcript or audio file without a pendant.

Follow the [iPhone-first quickstart](docs/SETUP.md#iphone-first-quickstart) to install the app and make your first recap. You can also [use an OpenAI-compatible model on your computer](docs/SETUP.md#optional-use-a-model-on-your-computer). If you get stuck, see [First recap troubleshooting](docs/FIRST-RECAP-HELP.md).

## Run the server (optional)

The server runs in Docker behind Caddy on a small Linux server with your own domain. [docs/SETUP.md](docs/SETUP.md) walks through it from an empty server. `deploy/recap.env.example` lists its settings and `deploy/compose.yaml` its services. Secrets live in files outside the repository, never in environment files.

See [the automatic checks](docs/GITHUB.md#6-the-automatic-checks-github-actions) for the server test prerequisites and command.

## Models and licences

Third-party code and models, and their licences, are listed in [NOTICE](NOTICE). The app downloads speech and speaker models from Hugging Face on first use; each keeps its own licence. Bark 3 Clean is an optional download licensed for non-commercial use only.

## License and commercial licensing

Recap is free software under the AGPL-3.0: you may use, study, change and share it, but if you distribute it, or run a modified version as a service people use over a network, you must offer your users the complete source of your version under the same license.

The AGPL allows commercial use on its terms. If you need different terms, such as for a closed-source derivative, email [support@kinglollipop.com](mailto:support@kinglollipop.com) about a separate commercial license. The copyright holder is listed in [NOTICE](NOTICE).

## Contributing

Issues are welcome. Outside pull requests are not accepted; see [CONTRIBUTING.md](CONTRIBUTING.md). To report a security problem, see [SECURITY.md](SECURITY.md).

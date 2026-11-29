# SayItDev (`dev`) - Project Instructions

On-device AI and voice for Mac. The **`dev`** CLI runs Apple Intelligence and Apple Speech/TTS locally — speak, listen, transcribe, chat, serve an OpenAI-compatible HTTP API, and launch an embedded Web UI. 100% on-device, no cloud, no API keys.

## Product Surfaces

1. **UNIX CLI** (`dev "prompt"`, `echo "text" | dev`, `dev --stream`, `dev --code`, `dev --schema`)
   - Pipe-friendly, composable, structured exit codes, `-o json`, respects `NO_COLOR` and `-q/--quiet`.
2. **On-Device Voice** (`dev --speak`, `dev --listen`, `dev --transcribe <file>`)
   - Native `AVSpeechSynthesizer` TTS and `SpeechAnalyzer` / `SFSpeechRecognizer` STT with `--locale`, `--timestamps`, `--voice-name`, `--rate`, `--input-device`.
3. **OpenAI-Compatible HTTP Server & Web UI** (`dev --serve`, `dev --ui`)
   - `/v1/chat/completions`, `/v1/responses`, `/v1/models`, `/v1/audio/speech`, `/v1/audio/transcriptions`, `/v1/audio/voices`, `/health`, and embedded Web UI at `/` and `/ui`.
   - Honest 501s for unsupported endpoints (embeddings, legacy completions).
4. **Interactive TUI Chat** (`dev --chat`) and **`SayItDevCore`** Swift Package library (`Sources/Core/`).

## Non-Negotiable Principles

- **100% on-device.** No cloud inference, no API keys.
- **Honest about limitations.** ~4096-token context window, no embeddings, macOS 26+ on Apple Silicon required.
- **Swift 6 strict concurrency.** No data races; build with 0 warnings.
- **Usable security.** Loopback-only by default, origin validation, optional Bearer auth (`--token` / `DEV_TOKEN`), no local file reads from HTTP image URLs.
- **TDD.** Write or update unit tests in `Tests/sayitdevTests/` for every behavior change or bug fix.

## Architecture

- `Sources/Core/` (`SayItDevCore`): Pure Swift types, OpenAI/Responses models, validation, context strategies, tool-call parsing, MCP protocol, error types, retry, multipart parser, generated demos. No FoundationModels dependency.
- `Sources/CLI/` (`SayItDevCLI`): CLI argument parsing, voice config, completions, help/error formatting.
- `Sources/` (`dev` executable): FoundationModels session, Hummingbird HTTP server, voice/speech engines, embedded `WebUI.swift`, MCP client.
- `Tests/sayitdevTests/`: Pure Swift unit test runner (`swift run sayitdev-tests`, no XCTest required).
- `Tests/integration/`: pytest integration suites (model-free + `@pytest.mark.model`).

## Build & Test

```bash
swift build                    # debug build (Command Line Tools only, no Xcode required)
swift run sayitdev-tests       # pure-Swift unit tests
make build                     # release build + ad-hoc sign + generate man page
make install                   # install .build/release/dev + man page to /usr/local
make test                      # release build + unit tests + full integration tests
make preflight                 # light release gate (unit + model-free integration)
make generate-demos            # regenerate Sources/Core/GeneratedDemos.swift after editing demo/
```

**Version**: Single source of truth is `.version`. Never manually edit `.version` or `Sources/BuildInfo.swift` — `make release` updates them atomically.

## Release Workflow

Distribution channel: GitHub Releases (`innovatorved/sayitdev`) + Homebrew tap (`innovatorved/homebrew-tap`, `brew install innovatorved/tap/dev`).

```bash
make preflight
make release TYPE=patch   # or TYPE=minor / TYPE=major
./scripts/post-release-verify.sh
```

`scripts/publish-release.sh` runs locally (Apple Intelligence is unavailable on GitHub-hosted runners): bumps `.version`, builds release binary, runs unit + full integration tests, codesigns (Developer ID with hardened runtime + notarization when available, or local Apple Development fallback), stamps `CHANGELOG.md`, commits + tags + pushes `main`, uploads the tarball + `.sha256` checksum asset to GitHub Releases, and updates `innovatorved/homebrew-tap`.

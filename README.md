# Voice Questions

Voice Questions is a native macOS project for answering a batch of an agent’s questions in Russian. The planned app uses the local microphone and on-device speech recognition. It returns answers to the agent after the user reviews and submits them.

The starter builds a SwiftUI window and a CLI with help and version commands. The app, session protocol, and agent integration are specified in [Requirements](docs/requirements.md). The build sequence is in the [Implementation Plan](docs/implementation-plan.md).

## Build and Run

Use macOS 26 or later and the Swift 6.2+ toolchain from Xcode or its Command Line Tools. The app bundle is ad hoc signed on the build Mac. A local build needs no Apple developer account.

```sh
make check
make run
swift run voice-questions --help
```

`make check` builds both products, exercises the CLI and verifies the signature of `dist/Voice Questions.app`.

## Review

Install [RevMux](https://github.com/umputun/revmux) and authenticate Claude Code and Codex. `make review-config` shows the resolved `focused` profile. Create a review round and use the `scope` path printed by RevMux to describe the diff and checks reviewers should examine.

```sh
revmux new --task feature-review --run 01-initial
revmux --task feature-review --run 01-initial
```

For changes to the interview, ask reviewers to check that delayed transcription stays attached to the right question and that the launcher reads only a result the user submitted. Use synthetic data for review context. RevMux keeps round files under `.revmux/tasks/`.

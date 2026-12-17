# Packaged app tests

Run the macOS app against temporary repositories and isolated settings. Standard scenarios need an unlocked graphical session, Command Line Tools and Accessibility permission for your terminal.

From the repository root, build the bundle and run a scenario.

```sh
swift build -c release
scripts/bundle.sh 0.0.0 0
scripts/canary.sh Nirux.app --scenario ghostty-monaco-restore --evidence-dir /tmp/nirux-evidence
```

[All scenarios, replay and troubleshooting](../../docs/canary.md)

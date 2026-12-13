# Up Next: Integration definitions

RSS and optional discovery services must preserve offline playback and protect private feed credentials. Review share extension, playback controls, watch/TV and App Group wiring separately.

## Capability evidence

These are declarations, not proof of provisioning, runtime success, App Review approval or production availability.

- [PlayNextWidget-macOS.entitlements](../PlayNextWidget/PlayNextWidget-macOS.entitlements)
- [PlayNextWidget.entitlements](../PlayNextWidget/PlayNextWidget.entitlements)
- [PodcastShareExtension-macOS.entitlements](../PodcastShareExtension/PodcastShareExtension-macOS.entitlements)
- [PodcastShareExtension.entitlements](../PodcastShareExtension/PodcastShareExtension.entitlements)
- [Raul-macOS.entitlements](../Raul/Raul-macOS.entitlements)
- [Raul.entitlements](../Raul/Raul.entitlements)

Observed entitlement keys include `com.apple.security.app-sandbox`, `com.apple.security.application-groups`, `com.apple.security.network.client`, `com.apple.developer.aps-environment`, `com.apple.developer.group-session`, `com.apple.developer.icloud-services`, `com.apple.developer.siri`, `com.apple.developer.ubiquity-kvstore-identifier`.

## Existing integration contracts

- [agentic.md](../agentic.md)

## Definition required for a new integration

Record the user entry point; supported target and build type; input/output and data owner; permissions, secrets and retention; whether the action reads or writes; denial, offline and cancellation behavior; and an automated and real-device or service validation step as applicable. Never place secrets or personal fixture data in documentation. Treat App Intents, Shortcuts, MCP, widgets, Handoff and deep links as opt-in work, not requirements or enabled features.

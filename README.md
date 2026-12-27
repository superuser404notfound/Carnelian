# Carnelian

A native iPhone and iPad app to manage a self-hosted [NetBird](https://github.com/netbirdio/netbird) network.

**Status:** planning. There is no code and nothing to install yet. The name may still change.

## Why

I'm on my phone more often than on my laptop, and I didn't enjoy using the NetBird dashboard in a mobile browser. I looked for an app that does the same job and didn't find one, so I'm building it.

## The plan

The app follows the structure of the web dashboard, so you should find things where you expect them. It talks to your own server through the NetBird management API.

1. Peers, users, groups, setup keys and access policies
2. Networks, exit nodes, DNS, posture checks, settings and audit events
3. Reverse proxy, Agent Network and Control Center

Self-hosted servers come first. Features that only exist in NetBird Cloud are not part of the first version.

Carnelian is not a VPN client. To connect your device, use the official NetBird app.

## Security

An app like this holds the keys to a whole network. These are the rules it will be built on:

- Credentials stay in the keychain of the device, without iCloud sync, and open only with Face ID, Touch ID or the device passcode.
- HTTPS only. A self-signed certificate has to be confirmed once by its fingerprint, and the app stops if it changes.
- No server of mine in between, no analytics, no ads. The app talks to your NetBird server and, if you use an external one, to your login provider.
- Tokens, names and IP addresses stay out of the logs.
- A read-only mode per server, and a clear confirmation before anything that can cut off access.

Found a problem? See [SECURITY.md](SECURITY.md).

## License

GPL-3.0 with an exception for app stores, see [LICENSE](LICENSE).

Carnelian is an independent project. It is not affiliated with or endorsed by NetBird GmbH. NetBird is a trademark of NetBird GmbH.

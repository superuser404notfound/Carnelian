# Carnelian

A native iPhone and iPad app to manage a self-hosted [NetBird](https://github.com/netbirdio/netbird) network.

**Status:** in development, first TestFlight build for myself. Connecting to a server and managing peers, users, groups, setup keys and policies works in the simulator against NetBird 0.86.0. A public beta comes once it has held up on my own devices.

## Why

I'm on my phone more often than on my laptop, and I didn't enjoy using the NetBird dashboard in a mobile browser. I looked for an app that does the same job and didn't find one, so I'm building it.

## What works today

- Sign in with your browser or paste an access token. After a browser login the app creates its own token (90 days unless you change it) and drops the browser login. Tokens of service users don't work, use one of a normal user.
- Several servers, each with its own name and a read-only switch.
- Peers: search, filter, details, edit, delete. Before a risky change the app names the groups and policies it touches.
- Groups: create, rename, change members, delete. The page of a group shows which policies, setup keys and users use it.
- Setup keys: create, change the auto-assigned groups, revoke, delete. A new key works once and lasts 7 days unless you change it.
- Access policies: create, edit, switch on and off, delete. You can set protocol, ports, direction, posture checks and who may sign in with NetBird SSH. The app asks first when a change could cut off access or open more than you meant.
- A policy with several rules can only be viewed and deleted. NetBird's API leaves out some of the source groups there, so saving it from the app could remove them.
- As a single source or destination you can pick a peer. Network resources and exit nodes come later, policies that already use one keep it.
- Users and service users: search, filter, change role and auto-assigned groups, delete. Users can also be blocked, and approved if they are waiting for it.
- New users: with an invite link or with a password the server makes up. Both need NetBird's built-in login. You can renew or delete an open invite.
- Access tokens: create and delete your own and those of service users. NetBird lets nobody touch the tokens of another person.
- Your own password, if you use NetBird's built-in login.
- If somebody else changed the same setting in the meantime, you see both values and pick one.

The app shows a new token, setup key, invite link or password only once. It is gone when you close the page or when the app locks. If you copied it, it stays in the clipboard for up to a minute.

You only see what your role in NetBird allows.

### Languages

The app speaks 26 languages. NetBird's own words (Peer, Setup Key, Policy, Posture Check) stay English everywhere, because the dashboard is English only and you look for them there.

English and German are the two I can check myself. The other 24 were translated with AI and read a second time by another AI, no native speaker has seen them yet. If a sentence sounds odd or wrong in your language, please open an issue.

## The plan

The app follows the structure of the web dashboard, so you should find things where you expect them. It talks to your own server through the NetBird management API.

1. Peers, users, groups, setup keys and access policies
2. Networks, exit nodes, DNS, posture checks, settings and audit events
3. Reverse proxy, Agent Network and Control Center

Self-hosted servers come first. Features that only exist in NetBird Cloud are not part of the first version.

The app will be free. If you want to support it, there will be an optional donation as an in-app purchase through Apple.

Carnelian is not a VPN client. To connect your device, use the official NetBird app.

## Security

An app like this holds the keys to a whole network, so these rules come first:

- Credentials stay in the keychain of the device and open only with Face ID, Touch ID or the device passcode. They never go to iCloud.
- The server list (name and address, nothing else) can sync through your iCloud keychain, so a new device already knows your servers. You sign in again on each device. The sync can be switched off.
- HTTPS only, and no switch that turns certificate checks off.
- No server of mine in between, no analytics, no ads. The app talks to your NetBird server and, if you use an external one, to your login provider.
- Tokens, names and IP addresses stay out of the logs.
- A read-only mode per server, and a clear question before anything that can cut off access.

Found a problem? See [SECURITY.md](SECURITY.md).

### Self-signed certificates

If your server uses a self-signed certificate, the app shows its fingerprint once and asks you to confirm it. If the certificate changes later, the app stops and asks again.

For such a server you can only sign in with an access token. The browser doesn't know the fingerprint you confirmed, so someone between you and the server could read your password there. Create the token on a device that already trusts the certificate, your laptop for example.

iOS allows this only for private IP addresses, `localhost`, `.local` names and names without a dot. For public IP addresses, public-looking names and addresses in the NetBird range (`100.64.0.0/10`), install your certificate on the device in the iOS settings instead.

### Removing a server

"Remove from this device" deletes the login and hides the server here. Your other devices keep it. "Remove from all devices" takes it off the synced list as well, and your other devices delete their login for it the next time they sync.

Both also try to delete the access token the app made for itself on this device. If that doesn't work, the app asks before it removes the server and leaves the token behind.

Tokens you pasted and the tokens of your other devices stay valid. Delete them on the server if you no longer need them.

## Build it

I build it with Xcode 27, older versions are untested. You also need [XcodeGen](https://github.com/yonaskolb/XcodeGen). The app runs on iOS and iPadOS 26 or newer.

```bash
brew install xcodegen
Scripts/generate-project.sh
open Carnelian.xcodeproj
```

`project.yml` is the source of the Xcode project. Change settings there and generate again.

The code that talks to NetBird is its own Swift package in `Packages/NetBirdKit`. Its tests run on the Mac without a simulator:

```bash
swift test --package-path Packages/NetBirdKit
```

The app tests run in Xcode with the `CarnelianTests` scheme on any iOS simulator.

`Scripts/check-translations.py` checks the translations: missing texts, plural forms, placeholders and NetBird terms that got translated by mistake.

To try the app against a real NetBird, `Scripts/testserver/up.sh` starts a throwaway server with two peers in Docker on `https://localhost:8443` and prints a token. `Scripts/testserver/down.sh` removes it again.

## License

GPL-3.0 with an exception for app stores, see [LICENSE](LICENSE).

Carnelian is an independent project. It is not affiliated with or endorsed by NetBird GmbH. NetBird is a trademark of NetBird GmbH.

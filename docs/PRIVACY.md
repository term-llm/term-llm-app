# term-llm app privacy policy

Effective 29 November 2026. Applies to the term-llm apps for iPhone, iPad and
Mac.

## Summary

term-llm is a client for term-llm servers that **you** run or choose. The app's
developer does not operate an account system, does not collect analytics, does
not track you, and does not sell or share data. There are no ads and no
third-party analytics or crash-reporting SDKs.

## Where your data goes

- **Your term-llm servers.** Conversations, prompts, voice audio, attachments,
  photos, and any location you choose to share are sent only to the server
  connection you add in the app. That server is operated by you or by whoever
  gave you its address; its operator's own policy covers what it stores. The
  app keeps each connection's credentials in the device Keychain and isolates
  each connection's cookies and web data.
- **The built-in demo.** Try demo runs entirely on the device with scripted
  replies. Nothing you type in the demo is sent anywhere.
- **Notifications.** If you turn on notifications for a server, the app
  registers its Apple Push Notification service device token with the term-llm
  push relay (`push.term-llm.com`). The relay seals the token into an
  encrypted endpoint that it hands back to the app; it keeps no database of
  devices. Notification contents are end-to-end encrypted by your server and
  decrypted only on your device, so the relay cannot read them. The relay keeps
  short-lived operational logs (a non-reversible device identifier, timestamps,
  delivery status) to operate and protect the service.
- **Linked devices.** When you pair with a term-llm host, the app talks to that
  host over an encrypted peer-to-peer connection, set up through the rendezvous
  service named in that host's pairing link. Pairing keys stay in the device
  Keychain.

## Device permissions

The app asks for permission before using each of these, and you can change any
of them in Settings:

- **Microphone and camera:** voice conversations and attachments you send to
  your server.
- **Location:** only when you share your location or ask for directions in a
  conversation; sent only to your server.
- **Apple Music / media library:** searching and playing your music and the
  playlists the app manages. Library data stays on the device unless a
  conversation you enabled device tools for asks for it.
- **Local network:** connecting to servers on your local network or VPN.

Device tools that let an agent use these features are off by default on
iPhone and iPad and must be enabled for each conversation.

## Data on the device

Saved connections, settings, local playlists and cached web data stay on the
device. Deleting the app removes them; you can also remove a connection in the
app at any time.

## Children

The app is not directed at children under 13 and does not knowingly collect
their data.

## Changes and contact

Changes to this policy are published at this address, with its history in the
public repository. Questions: open an issue at
<https://github.com/term-llm/term-llm-app/issues>.

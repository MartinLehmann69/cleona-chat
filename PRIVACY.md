# Cleona Chat — Privacy Policy

**Last updated:** December 22, 2026

## Summary

Cleona Chat is a peer-to-peer messenger without servers and without accounts. We do not collect any data about you. Your messages are encrypted for the recipient; nobody else can read them, including us.

## Data We Collect

**None.** We run no server that receives your messages, contacts or usage data. There is no analytics, no tracking and no advertising.

## How Cleona Chat Works

- **Peer-to-peer:** Messages travel between devices, directly or through other participants' devices. Those devices cannot read them.
- **No account:** Your identity is a cryptographic key pair on your device. No email address or phone number is needed.
- **End-to-end encryption:** Hybrid post-quantum encryption (X25519 + ML-KEM-768, AES-256-GCM). Only the recipient can decrypt.
- **On your device:** Messages and contacts are in an encrypted database (ChaCha20-Poly1305).

## What Leaves Your Device

- **Messages to offline recipients** wait, sealed, on three other participants' devices for at most 7 days.
- **An encrypted recovery package** is kept on other participants' devices, so that you can restore your identity with your 24 words. Only those words open it.
- **Your IP address** is visible to the devices yours connects to, as with any internet connection. A contact you have a call with sees it too.
- **Link previews** are fetched by the sender's device from the linked website. The recipient's device makes no request.

## Finding Other Participants

Cleona first uses its own means: participants it already knows, the local network, invitations, and the address lists of other participants.

Only if these lead nowhere does it read address records from public relays of the Nostr network. This is a fallback and a start aid; no messages, names or contacts pass through it.

A device that can be reached from the internet publishes its own address record on these relays: IP addresses, port and a node key, valid for one day. The relays see the IP address of whoever connects to them. You can switch off reading and publishing in the settings.

## Reports You Choose to Send

Crash reports, log reports and feature requests are sent only after you have seen a preview and agreed. They are published in a public channel that every participant can read, under a pseudonym. **In beta versions the report also contains your user ID**, so that the developers can ask back.

## Public Channels

What you post in a public channel can be read by anyone.

## Other Services

- **Language models** for transcription and translation are downloaded from huggingface.co and Mozilla, only when you choose to. These sources see your IP address.
- **Calendar sync and media archive** connect to the services you set up yourself. Files in the media archive are stored there unencrypted.

Cleona uses no push service.

## Deleting Your Data

Your data is on your devices and under your control. Messages already delivered are on the recipients' devices.

## Encryption Details

See the [Security Whitepaper](docs/SECURITY_WHITEPAPER.md).

## Children's Privacy

We collect no data from anyone, including children.

## Contact

- Email: info@kmx-care.de
- GitHub: https://github.com/MartinLehmann69/cleona-chat

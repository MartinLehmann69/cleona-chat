# Cleona Chat — Security Whitepaper

**Applies to the 4.2 line.** The full specification is [ARCHITECTURE.md](ARCHITECTURE.md); where the two differ, the specification holds. Section numbers (§) refer to it.

## 1. What Cleona is

Cleona Chat is a peer-to-peer messenger without servers. An identity is a set of keys made on the device. There is no account, no phone number and no directory of users.

## 2. What is protected, and against whom

The design target is a strong state actor who controls internet providers, inspects traffic at borders and runs nodes of its own (§2).

| The actor can | The actor cannot |
|---|---|
| run its own nodes and drop what passes through them | read content |
| see that a connection uses Cleona-like traffic | learn from a packet which person it belongs to |
| block the whole protocol at a border | delete a message unnoticed: delivery is confirmed only by the recipient |

**Declared limits.**

- An observer who sees the whole network at once can link sender and recipient by timing. Content stays protected.
- Software with root or kernel rights on your device reads what you read. No messenger can prevent that.
- A contact you call learns your IP address.

## 3. Encryption of content

Every message, file announcement and group message is sealed on its own. There is no session that could fall out of step (§4.3).

- **Key exchange:** X25519 **and** ML-KEM-768 (FIPS 203) together. An attacker has to break both.
- **Encryption:** AES-256-GCM.
- **No downgrade:** there is no mode with classical key exchange alone.
- **Files:** a random key per transfer, sent inside a sealed message (§9.4).
- **Calls:** the call key comes from a hybrid X25519 + ML-KEM-768 exchange; media frames use AES-256-GCM (§17.1).
- **First contact:** the first packet with private content is already sealed with both algorithms (§15.5).

**Forward secrecy.** Messages between contacts are normally sealed against one-time keys that are destroyed after use. Where none is at hand, for example after more than 7 days of silence, the identity's keys are used. These change every 7 days and the previous ones are kept for 7 more. Someone who recorded such messages and later seizes the device can open up to 14 days of them (§4.6).

## 4. Authenticity and signatures

| What | Protection | Post-quantum |
|---|---|---|
| Messages between contacts and in small groups | a keyed tag, no signature once both sides support it | yes |
| Key changes, key announcements | Ed25519 + ML-DSA-65 (FIPS 204) | yes |
| Update manifest | Ed25519 + ML-DSA-65 | yes |
| Posts in large groups and channels | Ed25519 | **no** |
| Moderation, jury votes, public reports | Ed25519, ring signature | **no** |
| Anonymous polls | ring signature | **no** |
| Invitation as a text line | Ed25519 | **no** |

**Deniability.** The tag convinces the recipient, but proves nothing to a third party: both sides could have made it. This is intended (§4.4.3).

**Where post-quantum protection is missing, and why.**

- *Anonymous polls and jury votes* need a signature that hides who voted and still prevents voting twice. No production-ready post-quantum scheme of this kind exists. Someone who records an anonymous vote today and owns a large quantum computer later could find out who cast it. Do not use anonymous polls for a vote that has to stay secret for decades (§18.4).
- *Moderation objects and public reports* are public anyway. A forged signature is the risk there, not disclosure.
- *The invitation line* is checked once, when it is redeemed. An attacker would have to forge the signature while the line is on its way. Someone who can change the line can also replace it with an invitation of their own; verifying the contact afterwards is what protects against that (§15.10).

## 5. Delivery

All ways are tried at the same time; the first confirmation from the recipient ends the attempt (§7, §8):

1. address in the local network
2. public address
3. through a neighbour, at most three hops; the packet carries a code that changes daily, not a name
4. post box, if the recipient is offline

**Offline delivery.** The sealed message is left with three other devices, for at most 7 days. They see a value that changes daily, the size and the time. They cannot read the content and do not learn from the packet who the parties are. Only the recipient can collect it, by proving possession of the matching key (§8.2).

**Cover traffic.** Nodes send packets of a fixed size at random times, so that real packets do not stand out by themselves (§5). It is not full protection against timing analysis.

## 6. Finding other nodes

Cleona uses its own means first (§11.8.3, §11.9):

1. neighbours remembered from the last run, the local network, and the addresses in invitations — all at once
2. the address lists of reachable neighbours
3. nodes that have been running for a while
4. **only if none of these leads on: public relays of the Nostr network**

**Nostr is a fallback and a start aid, not a part of message delivery.** No message, name or contact passes through it. It holds only signed address records: IP addresses, port, node key and validity (one day).

Reading and publishing are separate. A node *reads* the relays only as a last resort. A node that can be reached from outside *publishes* its own address record there at start and when its network changes, so that newcomers can find it. The relays see the IP address of whoever connects. Both can be switched off in the settings; the node then finds others by its own means alone.

## 7. No admission control

Anyone can build and run a node; there is no network key and no reputation score. Protection comes from these rules instead (§10, §20):

- a stranger reaches you only with a valid invitation, and every request costs computing work
- leaving a packet in a post box costs computing work
- every queue and every store has a fixed limit
- places among a node's neighbours go to the devices of contacts first

## 8. Data on the device

- Messages, contacts, calendar and polls are in an encrypted SQLite database per identity (ChaCha20-Poly1305), including its journals.
- Attachments are encrypted on disk.
- Log files are **not** encrypted. Names and private addresses are replaced, the user ID is not.
- What you export, share or copy to your own network storage through the media archive leaves this protection and is stored unencrypted (§21.4.2, §21.6).

## 9. Recovery

The 24 words are the only offline backup. They restore the identity. The data comes back from an encrypted recovery package held by other devices, and from your contacts. There is no procedure by which other people could restore or take over an identity (§13).

## 10. Updates

An update is offered only once it is completely received and its hash and both manifest signatures have been checked. The maintainer key is the one central capability in the system: whoever holds it can sign an official update (§26.7).

## 11. Review status

There has been no external audit of the cryptographic design yet. Reports are welcome, see [SECURITY.md](../SECURITY.md).

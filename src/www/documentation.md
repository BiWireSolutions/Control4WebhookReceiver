# Webhook Receiver

Receive HTTP webhooks on the Control4 controller and use them to trigger programming. Every
webhook slot can drive a **contact sensor**, fire its own **event** and update **variables**, so a
webhook from UniFi Protect, Home Assistant, Node-RED, IFTTT, a NAS, a camera or any other system
can run Composer programming.

[TOC]

## How it works

The driver opens a small HTTP server on the controller (TCP port **8095** by default). Each
**webhook slot** has a URL path, for example `/webhook/1`. When a request arrives on that path the
driver:

1. closes the slot's **contact sensor** output (Pulse, Toggle or Latch, see below);
2. fires the slot's **"(name) Received"** event, then **Any Webhook Received**;
3. sets the variables `LAST_WEBHOOK_NAME`, `LAST_WEBHOOK_BODY`, `WEBHOOK_<n>_COUNT` and the others;
4. answers `200 OK` with `{"ok":true,"triggered":["<name>"]}`.

Up to **16 slots** are available. Several slots may share one path and tell requests apart with a
**Body Filter**.

## Setup

1. **Composer Pro:** *Driver → Add or Update Driver or Agent*, choose `webhook_receiver.c4z`, then add
   **Webhook Receiver** to a room.
2. **Properties:** set **Webhook Count** to the number of slots you need and give each one a **Name**.
3. Copy each slot's read-only **Webhook N URL** (for example
   `http://192.168.1.10:8095/webhook/1`) into the system that sends the webhook. Use **POST**.
4. **Optional, contact sensors:** add a contact sensor driver for each slot you want as a sensor
   (for example *Door Contact Sensor* or *Contact Sensor* from the Sensors category). In
   *Connections → Control*, bind the Webhook Receiver's **Webhook N** output to the sensor's contact
   input. Name the sensor after the webhook (for example *Front Door Person*).
5. **Programming:** program on the contact sensor (*is closed* / *is opened*) or directly on the
   Webhook Receiver's events (*Front Door Person Received*).
6. Test with the **Simulate Webhook** command, or from a computer on the same network:

```
curl -X POST http://192.168.1.10:8095/webhook/1 -d '{"test":true}'
```

The controller needs a fixed IP address (a DHCP reservation) so the webhook URLs keep working.

> Opening `http://<controller-ip>:8095/` in a browser shows "Control4 Webhook Receiver is running",
> a quick way to check the sender can reach the controller.

## UniFi Protect

1. In UniFi Protect open **Alarm Manager** and create an alarm (for example *Person detected* on the
   Front Door camera).
2. Add the action **Webhook** (custom webhook), paste the slot's **Webhook N URL** and choose the
   **POST** method.
3. Save, then trigger the alarm and check **Last Webhook** in Composer.

One alarm per slot is the simplest setup. To use **one URL for several alarms**, give the slots the
same **Path** and put text from the alarm in each slot's **Body Filter**: Protect includes the
alarm's name in the request body (`"alarm":{"name":"Front Door Person", ...}`), so a filter of
`Front Door Person` sends only that alarm to that slot.

The UniFi console has to be able to reach the controller's IP address on the listen port. If the
console and controller are on different VLANs, allow TCP 8095 (or your **Listen Port**) from the
console to the controller.

## Contact modes

| Mode | What the contact does | Typical use |
|---|---|---|
| **Pulse** (default) | Closes, then opens again after **Pulse Seconds**. A webhook that arrives while it is closed restarts the time. | Motion, doorbell, "something happened" |
| **Toggle** | Every webhook flips it: closed, opened, closed... | A sender that reports on and off with the same URL |
| **Latch Closed** | Every webhook closes it. It stays closed until programming runs **Open Contact** or **Reset All Contacts**. | Alarms you acknowledge from Control4 |

For on/off senders, two slots work well: one slot in Latch Closed mode for "on", and programming on
a second slot's event that runs **Open Contact** on the first.

Latched and toggled contacts keep their state through a controller restart; pulses do not.

## Security

- Set **Access Token** to require a secret on every request. The slot URLs then include
  `?token=...` automatically. The token may also be sent as the header `X-Webhook-Token: <token>`
  or `Authorization: Bearer <token>`.
- Requests with a wrong or missing token get `401` and fire **Request Rejected**.
- Only POST (and PUT) trigger slots, unless **Accept GET Requests** is *Yes*.
- The server is plain HTTP on the local network. Don't forward the port to the internet; for
  cloud senders use a VPN or a relay you control.

## Properties

| Property | Meaning |
|---|---|
| **Driver Version** | Version of this driver. |
| **Status** | *Listening on port 8095 · 12 received · 1 rejected*, or why it isn't listening. |
| **Last Webhook** | Name, time and sender address of the last accepted webhook. |
| **Listen Port** | TCP port of the HTTP server (1024-65535, default 8095). |
| **Access Token** | Optional shared secret; empty means no check. |
| **Accept GET Requests** | *Yes* lets GET requests trigger slots (for senders that can only do GET). |
| **Debug Mode** | *On* prints every request and body to the Lua output window. |
| **Webhook Count** | Number of slots in use (1-16). Lowering it removes the events of the hidden slots, and their programming with them. |
| **Webhook N Name** | Used for the event name, the binding name and the variables. |
| **Webhook N URL** | Read-only: the full URL to give the sender. |
| **Webhook N Path** | URL path for the slot. Case and trailing slashes are ignored. Default `/webhook/N`. |
| **Webhook N Body Filter** | Optional text the request body (or query string) must contain, case-insensitive. |
| **Webhook N Contact Mode** | Pulse, Toggle or Latch Closed. |
| **Webhook N Pulse Seconds** | How long a pulse keeps the contact closed. |
| **Webhook N Cooldown Seconds** | Ignore repeats of this slot for this long after one is accepted (0 = off). |

## Programming

**Events:** *(name) Received* for every slot, *Any Webhook Received*, *Request Rejected*.

**Commands:** *Simulate Webhook*, *Close Contact*, *Open Contact* (each on a chosen slot) and
*Reset All Contacts*.

**Variables:**

| Variable | Contents |
|---|---|
| `LAST_WEBHOOK_NAME` | Name of the slot that was triggered last. |
| `LAST_WEBHOOK_PATH` | Its path. |
| `LAST_WEBHOOK_BODY` | The request body (first 1024 bytes). |
| `LAST_WEBHOOK_SOURCE` | IP address of the sender (or *programming*). |
| `LAST_WEBHOOK_TIME` | Controller time it arrived. |
| `TOTAL_RECEIVED` | Accepted webhooks since the last restart or **Reset Counters**. |
| `WEBHOOK_<n>_CLOSED` | Contact state of slot n. |
| `WEBHOOK_<n>_COUNT` | Accepted webhooks for slot n. |

**Actions** (Properties tab): *Show Webhook URLs* prints every URL to the Lua output,
*Reset All Contacts*, *Reset Counters* and *Restart Listener*.

## Responses

| Code | When |
|---|---|
| `200` | The path matched. `triggered` lists the slots that fired; it is empty when a Body Filter or Cooldown skipped them. |
| `401` | Access Token missing or wrong. |
| `404` | No slot uses this path. |
| `405` | Method not allowed (for example GET while Accept GET Requests is *No*). |
| `408` | The request didn't finish within 10 seconds. |
| `413` | Body over 64 KB. |

## Troubleshooting

- **Status says Not listening:** another driver uses the port. Pick another **Listen Port**; the
  driver retries every 10 seconds.
- **Nothing arrives:** check the sender can reach the controller (open the base URL in a browser on
  the same network), the controller IP hasn't changed, and no firewall or VLAN rule blocks the port.
- **401:** the sender's URL is missing `?token=...`; copy the URL property again after changing the
  token.
- **200 but nothing fires:** look at `triggered` in the response and turn on **Debug Mode**; a Body
  Filter or Cooldown is probably skipping it.
- **The contact sensor doesn't change:** check the binding in *Connections → Control*.

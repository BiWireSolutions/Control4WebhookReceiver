# Changelog

## 1.0.0 - 2026-12-31

First release.

- HTTP webhook server on the controller (TCP, default port 8095).
- Up to 16 webhook slots, each with its own path, optional body filter, contact mode
  (Pulse, Toggle, Latch Closed), pulse time and cooldown.
- One CONTACT_SENSOR output per slot, a "(name) Received" event per slot, Any Webhook Received
  and Request Rejected events, and LAST_WEBHOOK_* / WEBHOOK_n_* variables.
- Optional access token (query string, X-Webhook-Token or Bearer header).
- Commands: Simulate Webhook, Close Contact, Open Contact, Reset All Contacts.

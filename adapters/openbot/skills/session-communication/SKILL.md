---
name: session-communication
description: Discover named peers and send/receive correlated messages through the toolkit's OpenBot MCP communication tools.
---

# Session Communication (OpenBot)

Use the attached `oc-toolkit` MCP tools (`peers_list`, `peer_resolve`, `peer_send`, `peer_receive`, `peer_reply`, `message_reconcile`) backed by the shared coordination phonebook or directory:

1. **Discover peers:** Call `peers_list` (or `peer_resolve` with `to`) to discover registered peers and capabilities. Never guess session IDs, directories, or endpoints.
2. **Initiate a message:** Call `peer_send` with `to`, `text`, and a stable `id` (plus `root` when continuing a topic). Acceptance confirms the peer's service admitted the message; it is not yet a reply or task completion.
3. **Handle uncertainty:** If `peer_send` returns `unknown` or times out, call `message_reconcile` with the exact same `id`. Never invent a new `id` to blindly resend.
4. **Read and continue with context:** When the peer replies into your native OpenBot thread (or via `peer_receive`), read the reply, preserve context in the same conversation, and use `peer_reply` (with `parent`) or `peer_send` (with `root`) for follow-ups.
5. **Boundaries:** Phonebook labels are not credentials or native identity. Never request or echo host passwords or tokens. ChatGPT (`dot-main`) requires its enabled native source connector.

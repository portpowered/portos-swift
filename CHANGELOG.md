# Changelog

## 0.1.0

First release, generated from `@portpowered/reference-data` 0.5.28.

- Every Port OS API operation under `PortOSClient.api`, with typed models, open enums, unions that keep unknown
  variants, and `AsyncSequence` pagination (`<operation>All`).
- Capability helpers for all 104 interfaces (`power.turnOff()`, `power.attributes.power`).
- `PortOSClient` wrappers: `endpoints.list/query/queryAll/get`, `control` (idempotent, with `wait:`),
  `waitForResult` (ETag long poll), `readAttribute`, `subscriptions` and `simulators`.
- Authentication:
  - static token, token provider, and `RefreshingCredential` (refresh ahead of expiry, single-flight, rotation
    callback, one retry after a 401);
  - PKCE with a state check;
  - device code, handling `authorization_pending`, `slow_down` and `expired_token`;
  - client credentials and revocation;
  - DPoP (ES256 via CryptoKit, or any injected `DPoPKey`), with `ath` and `DPoP-Nonce` handling.
- Configuration:
  - an injectable `HTTPTransport` (URLSession by default) and `PortOSClock`;
  - `RetryPolicy` (honours `Retry-After`) and an opt-in `ThrottlePolicy` (concurrency and requests per second);
  - redacting request and response hooks;
  - request IDs on responses and errors;
  - per-request timeout, retry, header and idempotency-key overrides.

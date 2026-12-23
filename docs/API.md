# Backend REST API Reference

Base URL: `http://localhost:8080`

## Authentication
- **SDK Ingestion Routes** require: `X-API-Key: <REPLAY_API_KEY>`
- **Admin / Dashboard Routes** require (when `ADMIN_API_KEY` is set): `X-Admin-Key: <ADMIN_API_KEY>` or `Authorization: Bearer <ADMIN_API_KEY>`

---

## Health & Remote Config

### `GET /health`
Returns server status, storage mode, `ffmpeg` availability, and kill-switch state.
```json
{
  "status": "ok",
  "ffmpegAvailable": false,
  "storage": "local_disk",
  "retentionDays": 7,
  "remoteEnabled": true,
  "adminAuthEnabled": false
}
```

### `GET /v1/config`
Returns the current `RemoteConfig`.

### `PATCH /v1/config` *(Admin Auth)*
Persists remote kill-switch toggle to `data/remote_config.json`.
```json
{ "enabled": false }
```

---

## SDK Endpoints *(Require `X-API-Key`)*

### `POST /v1/sessions`
Registers or updates a mobile session. Returns `409 Conflict` if a different `deviceId` tries to overwrite an existing `sessionId`.
```json
{
  "sessionId": "sess_1798012057604_c6747614",
  "deviceId": "dev_214f0ec55dc4",
  "userId": "usr_123",
  "platform": "android",
  "appVersion": "1.0.0",
  "osVersion": "Android 15",
  "startedAtMs": 1798012057604,
  "durationMs": 45000,
  "frameCount": 20,
  "sizeBytes": 133962,
  "routes": ["/home", "/checkout"]
}
```
Response (`200 OK`):
```json
{
  "session": { "...": "..." },
  "uploadRequested": false,
  "remoteConfig": { "enabled": true, "captureIntervalMs": 1000, "pixelRatio": 0.4, "quality": 60, "maxStorageMb": 100, "retentionDays": 7 }
}
```

### `GET /v1/sessions/pending?deviceId=<id>`
Fallback poll called by the mobile SDK on launch / foreground resume.
```json
{
  "deviceId": "dev_214f0ec55dc4",
  "requestedSessionIds": ["sess_1798012057604_c6747614"],
  "remoteConfig": { "...": "..." }
}
```

### `POST /v1/sessions/:id/frames?fileName=frame_0001.jpg`
Uploads raw JPEG/PNG/WebP bytes. Validates magic bytes and enforces `MAX_FRAME_BYTES` (`413 Payload Too Large` on excess).

### `POST /v1/sessions/:id/complete-upload`
Submits `frames` (`frames.jsonl` entries) and `events` (`events.jsonl` entries), reconciles final disk size and frame count, and triggers async `ffmpeg` stitching. Returns `202 Accepted`.

---

## Dashboard Endpoints *(Admin Auth when `ADMIN_API_KEY` set)*

| Method & Path | Description |
| --- | --- |
| `GET /v1/stats` | Summary counters (`totalSessions`, `localOnly`, `requested`, `uploading`, `ready`, `totalBytes`, `retentionDays`). |
| `GET /v1/sessions?status=&search=` | Lists sessions filtered by status and search query (matches `sessionId`, `userId`, `deviceId`, or `routes`). |
| `GET /v1/sessions/:id` | Returns `{ session, frames, events, videoUrl }`. |
| `POST /v1/sessions/:id/request` | Marks a session `REQUESTED` (hooks into silent push if `pushToken` exists + queues for fallback poll). |
| `GET /v1/sessions/:id/frames/:fileName` | Streams a frame image with cache headers. |
| `GET /v1/sessions/:id/video` | Streams stitched MP4 with full **HTTP `206 Partial Content` Range support** (`Content-Range`, `Accept-Ranges: bytes`). |
| `DELETE /v1/sessions/:id` | Deletes session metadata and all associated files on storage. |
| `POST /v1/maintenance/cleanup` | Runs an immediate retention sweep. |

## Common Error Codes
- `400 Bad Request` — Missing required params, invalid path segment, or invalid image magic bytes.
- `401 Unauthorized` — Missing or invalid `X-API-Key` / `X-Admin-Key`.
- `404 Not Found` — Session, frame, or MP4 not found.
- `409 Conflict` — `sessionId` ownership mismatch (`deviceId`).
- `413 Payload Too Large` — Frame or JSON body exceeds configured limit.
- `416 Range Not Satisfiable` — Invalid `Range` header on `/video`.

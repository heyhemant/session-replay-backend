# Session Replay Backend (`session_replay_backend`)

High-performance, native-AOT-compilable **Dart (`shelf`)** control plane API, frame storage layer, 7-day retention worker, and async `ffmpeg` video stitching service.

## Documentation
- **[API Reference](docs/API.md)** — Full REST endpoint spec, auth headers, request/response schemas, status codes, and `curl` examples.
- **[Implementation Guide](docs/IMPLEMENTATION.md)** — Architecture, inverted push/poll upload model, `StorageProvider` abstraction (Supabase-ready), `VideoStitcher` concurrency model, and security hardening.

## Quick Start

```bash
dart pub get
dart run bin/seed_demo.dart   # Optional: seeds 3 demo sessions
dart run bin/server.dart      # Starts on http://0.0.0.0:8080
```

## Production Build (Native AOT Binary)

```bash
dart compile exe bin/server.dart -o build/replay-server
./build/replay-server
```

## Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `8080` | HTTP listen port |
| `HOST` | `0.0.0.0` | Bind interface |
| `REPLAY_API_KEY` | `dev-replay-key-change-me` | Write-only SDK key (`X-API-Key` header) |
| `ADMIN_API_KEY` | *(unset = open in dev)* | Admin auth key (`X-Admin-Key` or `Authorization: Bearer`) |
| `ALLOWED_ORIGINS` | `*` | CORS `Access-Control-Allow-Origin` header value |
| `DATA_DIR` | `data` | Local storage directory |
| `RETENTION_DAYS` | `7` | Auto-delete sessions older than N days (server clock) |
| `CLEANUP_INTERVAL_MINUTES` | `60` | Background retention sweep interval |
| `MAX_FRAME_BYTES` | `2097152` (2 MB) | Maximum uploaded frame payload size |
| `MAX_JSON_BYTES` | `10485760` (10 MB) | Maximum JSON body size |
| `MAX_CONCURRENT_STITCHES` | `2` | Max parallel `ffmpeg` stitching workers |

## Video Stitching (`ffmpeg`)
When `ffmpeg` is available on `PATH`, completed uploads are automatically stitched into browser-playable H.264 MP4s (`replay.mp4`, `yuv420p`, `+faststart`) served with **HTTP `206 Partial Content` Range support**. Without `ffmpeg`, sessions transition to `READY_FRAMES` and remain playable in the dashboard's frame-stream player.

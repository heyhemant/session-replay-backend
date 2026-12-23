# Backend Implementation Guide

## Architecture Overview

```text
Mobile SDK (Flutter)                        Admin Web Dashboard (React + Vite)
  │  X-API-Key                                │  X-Admin-Key (optional in dev)
  ▼                                           ▼
┌────────────────────────────────────────────────────────────────────────────┐
│  ReplayServer (lib/src/server.dart) — shelf + shelf_router                 │
│   • CORS middleware & request body size limits                             │
│   • Incremental O(1) frame upload tracking                                 │
│   • HTTP 206 Range streaming for MP4 scrubbing                             │
│   • Hourly 7-day retention timer (server-assigned createdAtMs)             │
└───────┬──────────────────────────┬──────────────────────────┬──────────────┘
        │                          │                          │
        ▼                          ▼                          ▼
  SessionStore             StorageProvider              VideoStitcher
  (in-memory index +       (LocalDiskStorageProvider;   (bounded concurrency
   atomic JSON + .bak)      swappable to Supabase/S3)    semaphore + ffmpeg)
```

## Key Engineering Decisions

1. **Why Dart (`shelf`) instead of full Serverpod scaffold?**
   - Compiles to a native executable (`dart compile exe`) with minimal RAM and instant startup.
   - Shares data models cleanly with the Flutter SDK.
   - Requires zero Docker locally; ideal for single-node MVP and easy migration to Serverpod/Postgres later.
2. **Inverted Upload Model**: Mobile devices cannot receive direct inbound HTTP calls behind NAT/CGNAT. The backend acts as a command queue (`LOCAL_ONLY → REQUESTED → UPLOADING → STITCHING → READY / READY_FRAMES`).
3. **Tamper-Resistant Retention**: `sweepExpired()` uses server-assigned `createdAtMs` rather than client-supplied `startedAtMs`, so skewed phone clocks cannot bypass the 7-day TTL.
4. **Windows-Safe Persistence**: `SessionStore._persist()` writes to `.tmp`, copies the existing index to `.bak`, and replaces `sessions.json`.
5. **Bounded `ffmpeg` Stitching**: `VideoStitcher` enforces `maxConcurrent` (default `2`), escapes single quotes in `concat.txt`, tracks `lastValidPath`, and kills stuck `ffmpeg` processes after `2 minutes`.
6. **Storage Abstraction**: Implement `StorageProvider` (`lib/src/storage_provider.dart`) to swap Local Disk for **Supabase Storage** (free tier, S3/REST API) or AWS S3 with zero route handler changes.

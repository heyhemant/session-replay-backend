-- Run this in Supabase SQL Editor (Project -> SQL Editor -> New Query)
-- Creates tables for Session Replay metadata and remote SDK kill-switch config.

create table if not exists public.sessions (
  session_id text primary key,
  device_id text not null,
  user_id text,
  platform text,
  app_version text,
  os_version text,
  push_token text,
  started_at_ms bigint not null,
  ended_at_ms bigint,
  duration_ms integer not null default 0,
  frame_count integer not null default 0,
  uploaded_frame_count integer not null default 0,
  size_bytes bigint not null default 0,
  status text not null default 'LOCAL_ONLY',
  requested_at_ms bigint,
  video_ready boolean not null default false,
  video_file_name text,
  error_message text,
  routes jsonb not null default '[]'::jsonb,
  created_at_ms bigint not null default (extract(epoch from now()) * 1000)::bigint,
  updated_at_ms bigint not null default (extract(epoch from now()) * 1000)::bigint
);

create index if not exists idx_sessions_device_status
  on public.sessions (device_id, status);

create index if not exists idx_sessions_created_at_ms
  on public.sessions (created_at_ms);

create table if not exists public.remote_config (
  id integer primary key default 1,
  enabled boolean not null default true,
  updated_at_ms bigint not null default (extract(epoch from now()) * 1000)::bigint
);

insert into public.remote_config (id, enabled)
values (1, true)
on conflict (id) do nothing;

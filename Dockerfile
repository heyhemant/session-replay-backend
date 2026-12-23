# Stage 1: Compile Dart backend to a fast, standalone native AOT executable
FROM dart:stable AS build
WORKDIR /app

COPY pubspec.yaml pubspec.lock ./
RUN dart pub get

COPY bin ./bin
COPY lib ./lib
RUN dart compile exe bin/server.dart -o /app/replay-server

# Stage 2: Minimal runtime image with ffmpeg + CA certs for Supabase HTTPS
FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=build /app/replay-server /app/replay-server

ENV HOST=0.0.0.0
ENV PORT=8080
EXPOSE 8080

CMD ["/app/replay-server"]

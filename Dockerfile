# syntax=docker/dockerfile:1

ARG NODE_VERSION=22
ARG ALPINE_VERSION=3.24

# Stage 1: install production dependencies with the full Node.js toolchain
FROM node:${NODE_VERSION}-alpine${ALPINE_VERSION} AS dependencies

WORKDIR /app

COPY package.json package-lock.json ./

# --ignore-scripts: no install hooks from third-party packages run at build time
RUN --mount=type=cache,target=/root/.npm \
    npm ci --omit=dev --ignore-scripts

# Stage 2: minimal runtime - plain Alpine + the node binary only.
# npm, npx, corepack and yarn are never copied, so their bundled
# dependencies (and their CVEs) are not part of the image at all.
FROM alpine:${ALPINE_VERSION} AS production

RUN apk add --no-cache libstdc++ \
    && addgroup -S -g 1000 app \
    && adduser -S -D -H -u 1000 -G app app

COPY --from=dependencies /usr/local/bin/node /usr/local/bin/node

WORKDIR /app

ENV NODE_ENV=production \
    PORT=8080

# Files stay owned by root and are read-only for the app user
COPY --from=dependencies /app/node_modules ./node_modules
COPY package.json ./
COPY src/ ./src/

USER 1000:1000

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/health || exit 1

CMD ["node", "src/server.js"]

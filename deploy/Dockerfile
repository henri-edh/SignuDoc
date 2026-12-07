# SignuDoc — production image for the internal install on llm1.
#
# Upstream ships no production Dockerfile (only docker-compose.yml for the
# development database), so this one is part of the deployment, not of the
# upstream source. Build context is the repository root:
#
#   docker build -f deploy/Dockerfile -t signudoc:<tag> .
#
# `deploy/deploy.sh` does exactly that; nothing here should be run by hand
# unless you are recovering from a failed deploy.
FROM node:24-alpine AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci

FROM node:24-alpine AS build
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1
COPY --from=deps /app/node_modules ./node_modules
COPY . .
RUN npm run build

FROM node:24-alpine AS run
WORKDIR /app
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    PORT=3210
COPY --from=build /app ./
COPY deploy/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
# .data/storage holds uploads and sealed PDFs; in this deployment it is a
# bind mount of the host directory, so the app user only needs it to exist.
RUN chmod +x /usr/local/bin/docker-entrypoint.sh && mkdir -p /app/.data/storage
EXPOSE 3210
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["npx", "next", "start", "-p", "3210"]

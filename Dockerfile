FROM node:22-bookworm-slim AS base

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates openssl \
    && rm -rf /var/lib/apt/lists/*

FROM base AS build

WORKDIR /app
ENV NPM_CONFIG_UPDATE_NOTIFIER=false

COPY package.json package-lock.json ./
RUN --mount=type=cache,id=inventix-api-npm,target=/root/.npm npm ci

COPY prisma ./prisma
COPY prisma.config.ts ./
RUN DATABASE_URL="mysql://docker-build:docker-build@localhost:3306/inventix" npx prisma generate

COPY nest-cli.json tsconfig.json tsconfig.build.json ./
COPY src ./src
RUN npm run build

FROM base AS production-dependencies

WORKDIR /app
ENV NODE_ENV=production
ENV NPM_CONFIG_UPDATE_NOTIFIER=false

COPY package.json package-lock.json ./
COPY prisma ./prisma
COPY prisma.config.ts ./
RUN --mount=type=cache,id=inventix-api-npm,target=/root/.npm npm ci --omit=dev \
    && DATABASE_URL="mysql://docker-build:docker-build@localhost:3306/inventix" npx prisma generate

FROM base AS runtime

WORKDIR /app
ENV NODE_ENV=production
ENV NPM_CONFIG_UPDATE_NOTIFIER=false

COPY --from=production-dependencies --chown=node:node /app/package.json /app/package-lock.json ./
COPY --from=production-dependencies --chown=node:node /app/node_modules ./node_modules
COPY --from=build --chown=node:node /app/dist ./dist
COPY --from=production-dependencies --chown=node:node /app/prisma ./prisma
COPY --from=production-dependencies --chown=node:node /app/prisma.config.ts ./
COPY --chown=node:node scripts ./scripts

USER node
EXPOSE 3000

CMD ["node", "dist/main.js"]

# syntax=docker/dockerfile:1

FROM node:26-alpine AS base

# --- Dependencies ---
FROM base AS deps
WORKDIR /app
COPY package.json package-lock.json ./
# --include=dev est indispensable : l'hébergeur peut poser NODE_ENV=production dans
# l'environnement de build, ce qui pousse npm à ignorer les devDependencies. Or le build a
# besoin de TypeScript, Tailwind et Next lui-même, tous déclarés en devDependencies.
RUN npm ci --include=dev

# --- Build ---
FROM base AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
# lib/env.ts valide tout l'environnement au chargement, y compris pendant `next build` :
# sans ces valeurs, la collecte des pages échoue sur « Invalid environment variables ».
#
# Les variables NEXT_PUBLIC_* doivent porter leur vraie valeur ici, car Next les inline dans
# le bundle client au moment du build. Les secrets serveur, eux, reçoivent des valeurs de
# remplacement : ils ne servent à rien pendant le build et sont fournis au runtime par
# l'hébergeur. lib/env.ts refuse de démarrer en production si l'une d'elles a survécu.
ARG NEXT_PUBLIC_APP_URL=http://build-placeholder.invalid
ARG NEXT_PUBLIC_APP_NAME=BookList
ARG NEXT_PUBLIC_UMAMI_WEBSITE_ID
ARG NEXT_PUBLIC_TURNSTILE_SITE_KEY=build-placeholder
ARG NEXT_PUBLIC_IS_PREVIEW
ARG NEXT_PUBLIC_BUYMEACOFFEE_SLUG
ARG NEXT_PUBLIC_PWA_INSTALL_PROMPT_ENABLED
# Clé publique des notifications de rappel : lue côté client, donc fixée au build.
ARG NEXT_PUBLIC_VAPID_PUBLIC_KEY
ARG DATABASE_URL=postgres://build-placeholder@build-placeholder.invalid/build-placeholder
ARG BETTER_AUTH_SECRET=build-placeholder-secret-at-least-32-characters
ARG GOOGLE_CLIENT_ID=build-placeholder
ARG GOOGLE_CLIENT_SECRET=build-placeholder
ARG RESEND_API_KEY=build-placeholder
ARG CONTACT_EMAIL=build-placeholder@build-placeholder.invalid
ARG TURNSTILE_SECRET_KEY=build-placeholder
ARG CRON_SECRET=build-placeholder-cron-secret
ENV NEXT_TELEMETRY_DISABLED=1
RUN npm run build
# Le script de seed, compilé en un seul fichier (dépendances comprises, sauf pg déjà
# présent) pour pouvoir le lancer depuis le terminal Coolify : voir drizzle/seed.ts.
RUN npm run db:seed:bundle

# --- Runtime ---
FROM base AS runner
# Runtime hardening: pick up the Alpine security fixes published since the node image was
# built, and drop npm/npx/corepack, which the app never runs at runtime (their bundled
# dependencies, e.g. tar or undici, are what the image scanner keeps flagging).
RUN apk upgrade --no-cache \
 && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
      /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
      /opt/yarn-* /usr/local/bin/yarn /usr/local/bin/yarnpkg

WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1

RUN addgroup --system --gid 1001 nodejs && adduser --system --uid 1001 nextjs

COPY --from=builder /app/public ./public
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static
COPY --from=builder /app/drizzle ./drizzle
COPY --from=builder /app/drizzle.config.ts ./drizzle.config.ts
# De quoi appliquer les migrations au démarrage, sans tsx : `node drizzle/migrate.ts` (Node 24
# exécute le TypeScript). L'image standalone n'embarque que ce que l'application importe ; pg
# y est déjà, ces deux paquets n'ont aucune dépendance.
COPY --from=builder /app/node_modules/drizzle-orm ./node_modules/drizzle-orm
COPY --from=builder /app/node_modules/dotenv ./node_modules/dotenv
# À côté de drizzle/demo-covers.json, que le script lit pour ne pas réinterroger les API.
COPY --from=builder /app/build/seed.mjs ./drizzle/seed.mjs

USER nextjs

EXPOSE 3000
ENV PORT=3000
ENV HOSTNAME=0.0.0.0

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/api/health || exit 1

# Les migrations passent à chaque démarrage, avant l'application : un déploiement qui en
# apporte s'applique tout seul, sans commande à lancer dans Coolify. Celles déjà appliquées
# sont ignorées (table de suivi de Drizzle). Si une migration échoue, le conteneur s'arrête
# avant de servir quoi que ce soit, et Coolify garde l'ancienne version en ligne.
# `exec` : Node reçoit lui-même les signaux d'arrêt envoyés par Docker.
CMD ["sh", "-c", "node drizzle/migrate.ts && exec node server.js"]

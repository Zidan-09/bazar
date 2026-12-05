
# =========================================================
# BUILD COMPARTILHADO
# =========================================================
FROM node:22-bookworm-slim AS build

WORKDIR /app

COPY . .

RUN npm ci

# Compila API e frontend
ENV VITE_API_BASE=/api/v1
RUN npm run build


# =========================================================
# BACKEND FASTIFY
# =========================================================
FROM node:22-bookworm-slim AS api

WORKDIR /app

ENV NODE_ENV=production

COPY --from=build /app/package.json ./package.json
COPY --from=build /app/package-lock.json ./package-lock.json

COPY --from=build /app/node_modules ./node_modules

COPY --from=build /app/apps/api ./apps/api
COPY --from=build /app/apps/web/package.json ./apps/web/package.json
COPY --from=build /app/database ./database

RUN mkdir -p /app/uploads \
    && chown -R node:node /app/uploads

USER node

EXPOSE 3000

CMD ["node", "apps/api/dist/server.js"]


# =========================================================
# FRONTEND REACT + NGINX
# =========================================================
FROM nginx:stable-alpine AS web

COPY deploy/nginx.conf /etc/nginx/conf.d/default.conf

COPY --from=build /app/apps/web/dist /usr/share/nginx/html

EXPOSE 80

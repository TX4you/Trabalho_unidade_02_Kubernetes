# Stage 1 - Build do React
FROM node:18.17.0 AS builder

WORKDIR /app

COPY package*.json ./

RUN if [ -f package-lock.json ]; then \
        npm ci; \
    else \
        npm install; \
    fi

COPY . .

ARG REACT_APP_BACKEND_URL=/api

ENV REACT_APP_BACKEND_URL=${REACT_APP_BACKEND_URL}

RUN npm run build

# Stage 2 - NGINX
FROM nginx:1.28-alpine

ENV BACKEND_HOST=backend \
    BACKEND_PORT=5000 \
    NGINX_ENVSUBST_FILTER=^BACKEND_

COPY --from=builder /app/build/ /usr/share/nginx/html/
COPY nginx.conf.template /etc/nginx/templates/default.conf.template
COPY 15-set-resolver.sh /docker-entrypoint.d/15-set-resolver.sh

RUN chmod +x /docker-entrypoint.d/15-set-resolver.sh

EXPOSE 80

CMD ["nginx", "-g", "daemon off;"]
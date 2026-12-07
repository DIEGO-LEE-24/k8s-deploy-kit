FROM caddy:2.11.7-alpine
RUN apk add --no-cache libcap && setcap -r /usr/bin/caddy && apk del libcap
COPY Caddyfile /etc/caddy/Caddyfile
COPY dist /srv
ARG GIT_SHA=""
LABEL org.opencontainers.image.revision=$GIT_SHA
EXPOSE 80 443

# PG_MAJOR must match the production server.
ARG PG_MAJOR=17
FROM restic/restic:0.18.1 AS restic
FROM postgres:${PG_MAJOR}-alpine
RUN apk add --no-cache bash curl openssh-client su-exec
COPY --from=restic /usr/bin/restic /usr/local/bin/restic
COPY pgb /usr/local/bin/pgb
RUN chmod 755 /usr/local/bin/pgb
ENTRYPOINT ["pgb"]
CMD ["schedule"]

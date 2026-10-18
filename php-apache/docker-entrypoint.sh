#!/bin/bash
set -e
# www-data ya es el uid/gid 1000 del host (Dockerfile): solo se corrige lo que haya creado root
# (p. ej. un `docker exec` sin -u www-data). Nada de chmod masivo ni ACL.
find /var/www/html -xdev -user root -exec chown www-data:www-data {} + 2>/dev/null || true
exec "$@"

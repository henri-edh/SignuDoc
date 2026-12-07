#!/bin/sh
# Apply any pending database migrations, then start the app.
#
# db/migrate.mjs only applies what is new, so this is safe on every start and
# is why a deploy needs no separate migration step: the new container runs it
# before it accepts a request.
set -e

echo "[entrypoint] applying database migrations"
node db/migrate.mjs

echo "[entrypoint] starting: $*"
exec "$@"

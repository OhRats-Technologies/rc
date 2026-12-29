#!/bin/sh
set -eu
umask 077

if [ "$(id -u)" = "0" ]; then
  chown -R rc:rc /data
  chmod 0700 /data
  exec setpriv --reuid=10001 --regid=10001 --clear-groups -- "$@"
fi

exec "$@"

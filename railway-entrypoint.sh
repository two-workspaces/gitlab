#!/bin/bash
# Railway entrypoint for the GitLab Omnibus image.
#
# What it adds to upstream's /assets/init-container:
#   * One volume. Railway gives a service a single volume, and GitLab keeps state in two
#     places: /var/opt/gitlab (repositories, database) and /etc/gitlab (gitlab-secrets.json,
#     SSH host keys). The volume is mounted at /var/opt/gitlab and /etc/gitlab is a symlink
#     into it, so the secrets survive a redeploy. Without them every stored token and CI
#     variable becomes unreadable.
#   * A small nginx that owns $PORT from the first second. It answers Railway's healthcheck
#     and shows a status page while GitLab starts (minutes on a first boot), then proxies to
#     GitLab's own nginx. A slow boot is therefore not counted as a failed deploy.
#   * A memory check. Under GITLAB_MIN_MEMORY_MB GitLab is killed for lack of memory while it
#     starts, again and again, so on a service that small nothing is started and the page
#     says what is needed.
#   * No crash loop: when GitLab can't be configured (a bad variable, say) the page and the
#     logs say so, and it tries again after a pause.
set -u

PORT="${PORT:-80}"
RUN=/run/railway
VOL=/var/opt/gitlab
MIN_MB="${GITLAB_MIN_MEMORY_MB:-3500}"
RETRY_SECONDS="${GITLAB_RETRY_SECONDS:-600}"

say() { echo "Railway: $*"; }

# page TITLE HTML [REFRESH_SECONDS] -- replace the status page the front nginx serves
# whenever GitLab itself isn't answering.
page() {
  local refresh=""
  [ "${3:-0}" -gt 0 ] && refresh="<meta http-equiv=\"refresh\" content=\"$3\">"
  mkdir -p "$RUN/www"
  cat > "$RUN/www/status.html.new" <<HTML
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">$refresh
<title>$1</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:3rem auto;padding:0 1rem;color:#222}code{background:#f2f2f2;padding:.1em .3em;border-radius:3px}</style></head>
<body><h1>$1</h1>
$2
</body></html>
HTML
  chmod 0644 "$RUN/www/status.html.new"
  mv -f "$RUN/www/status.html.new" "$RUN/www/status.html"
}

# Upstream's init runs this once `gitlab-ctl reconfigure` has finished (see the hook below).
if [ "${1:-}" = "--configured" ]; then
  page "GitLab is starting" "<p>GitLab is configured and its web server is coming up. This usually takes another minute or two, and this page reloads itself.</p><p>If you still see this after ten minutes, GitLab is not answering: open this service's Deploy Logs on Railway, and check that the service has enough memory.</p>" 10
  say "GitLab is configured; the web server answers in a minute or two."
  exit 0
fi

# Close registration once, on the first boot. GitLab keeps this setting in its database and
# has no configuration key for it, and its default leaves the sign-up form open on a public
# address. GitLab also caches its settings for a minute, so the front nginx holds visitors
# on the status page (the $RUN/hold file) until the change is in the database and that
# minute has passed: the sign-up form is never reachable while it is open. The marker on
# the volume keeps a later choice made in the admin area.
SIGNUP_MARKER="$VOL/railway-etc/.railway-signup-closed"
close_signup() {
  local out="" i
  for i in $(seq 1 300); do
    out=$(gitlab-psql -d gitlabhq_production -tAc "UPDATE application_settings SET signup_enabled = false" 2>&1 | tail -n 1)
    case "$out" in
      "UPDATE 0") ;;   # the settings row doesn't exist yet; GitLab creates it as it starts
      UPDATE*)
        touch "$SIGNUP_MARKER"
        sleep 65
        rm -f "$RUN/hold"
        say "registration is closed: only accounts you create can sign in. Change it under Admin > Settings > General > Sign-up restrictions."
        return ;;
    esac
    sleep 3
  done
  rm -f "$RUN/hold"
  say "could not close registration ($out). New accounts still need your approval; close it under Admin > Settings > General > Sign-up restrictions."
}

start_front() {
  mkdir -p "$RUN/www" "$RUN/tmp"
  chmod 0755 "$RUN" "$RUN/www"
  cat > "$RUN/nginx.conf" <<CONF
user nobody nogroup;
worker_processes 1;
pid $RUN/nginx.pid;
error_log stderr crit;
events { worker_connections 1024; }
http {
  include /opt/gitlab/embedded/conf/mime.types;
  access_log off;
  server_tokens off;
  client_max_body_size 0;
  client_body_temp_path $RUN/tmp/body;
  proxy_temp_path $RUN/tmp/proxy;
  map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }
  server {
    listen $PORT default_server;
    listen [::]:$PORT default_server;

    # Railway's healthcheck. Always 200: the deploy is healthy once this container is up,
    # and the page below tells a person what GitLab itself is doing.
    location = /-/railway/health { default_type text/plain; return 200 "ok\n"; }

    location = /-/railway/status.html {
      internal;
      alias $RUN/www/status.html;
      default_type text/html;
      add_header Retry-After 15 always;
      add_header Cache-Control "no-store" always;
    }

    location / {
      # First boot only: wait until registration is closed (see close_signup).
      if (-f $RUN/hold) { return 502; }
      proxy_pass http://127.0.0.1:8929;
      proxy_http_version 1.1;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Forwarded-For \$http_x_forwarded_for;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$connection_upgrade;
      proxy_request_buffering off;
      proxy_buffering off;
      proxy_connect_timeout 5s;
      proxy_read_timeout 3600s;
      proxy_send_timeout 3600s;
      # GitLab not listening yet (502 here) or its Rails server not up yet (502/504 from
      # GitLab's nginx): show the status page instead.
      proxy_intercept_errors on;
      error_page 502 504 =503 /-/railway/status.html;
    }
  }
}
CONF
  # Restart it if it ever dies: it is the only thing Railway's healthcheck and visitors reach.
  ( while :; do /opt/gitlab/embedded/sbin/nginx -c "$RUN/nginx.conf" -g 'daemon off;'; sleep 2; done ) &
  front=$!
}

stopping=0
child=""
on_term() {
  stopping=1
  [ -n "$child" ] && kill -TERM "$child" 2>/dev/null
}
trap on_term TERM INT

# Sleep that a SIGTERM cuts short.
nap() { sleep "$1" & child=$!; wait "$child" 2>/dev/null; child=""; }

finish() {
  [ -n "${front:-}" ] && kill "$front" 2>/dev/null
  [ -f "$RUN/nginx.pid" ] && kill "$(cat "$RUN/nginx.pid")" 2>/dev/null
  exit 0
}

# Show a notice and stay up, so Railway doesn't restart the container in a loop.
hold() {
  while [ "$stopping" = 0 ]; do nap 3600; done
  finish
}

page "GitLab is starting" "<p>GitLab takes a few minutes to start, and up to ten the first time, while it creates its database. This page reloads itself, and the sign-in page appears when GitLab is ready.</p>" 15
start_front

# --- Memory check -------------------------------------------------------------------
# Railway shows a service's size in two ways (measured 2026-11-29). On some boots
# /sys/fs/cgroup/memory.max holds the limit. On others the replica is a small VM, that file
# is missing, and the RAM in the machine starts at about half the limit (470 MB on a 1 GB
# service, 982 MB on a 2 GB one, 726 MB on a 0.5 GB one). So: the cgroup limit when it is a
# number, otherwise twice the machine's RAM as the best estimate of the limit.
cg=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
total_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
[[ "$total_kb" =~ ^[0-9]+$ ]] || total_kb=0
total_mb=$((total_kb / 1024))
if [[ "$cg" =~ ^[0-9]+$ ]]; then
  mem_mb=$((cg / 1024 / 1024)); mem_text="limited to $mem_mb MB"
elif [ "$total_mb" -gt 0 ]; then
  mem_mb=$((total_mb * 2)); mem_text="running on a machine with $total_mb MB"
else
  mem_mb=0; mem_text=""
fi
say "memory: cgroup limit ${cg:-none}, machine RAM $total_mb MB, counted as $mem_mb MB (0 = unknown); /dev/shm $(df -m /dev/shm 2>/dev/null | awk 'NR==2{print $2}') MB."
if [ "$mem_mb" -gt 0 ] && [ "$mem_mb" -lt "$MIN_MB" ]; then
  need_gb=$(( (MIN_MB + 1023) / 1024 ))
  page "GitLab needs at least $need_gb GB of memory" "<p>This service is $mem_text. GitLab runs a web server, background workers, Git storage, PostgreSQL and Redis in one container and is killed for lack of memory under about $need_gb GB, so nothing has been started.</p><p>Railway's Free (0.5 GB) and Trial (1 GB) plans are too small. On Hobby or Pro, raise this service's memory limit to $need_gb GB or more under Settings &gt; Resource Limits, then redeploy.</p>"
  say "this service is $mem_text, under the $MIN_MB MB GitLab needs. Serving instructions on :$PORT instead of starting it."
  hold
fi

# --- Variables that would otherwise fail deep inside the first boot -------------------
# Ports GitLab's own services bind inside the container (Puma is 8080, its nginx 8929).
case " 22 5432 6379 8060 8065 8075 8080 8082 8083 8090 8092 8150 8151 8153 8154 8155 8181 8929 9090 9093 9100 9121 9168 9187 9229 9236 " in
  *" $PORT "*)
    page "PORT $PORT is used inside GitLab" "<p>One of GitLab's own services listens on port $PORT inside the container, so it can't also be the public port. Set <code>PORT</code> back to <code>80</code> on this service, point the domain at port 80 under Settings &gt; Networking, and redeploy.</p>"
    say "PORT=$PORT is taken by one of GitLab's own services. Set PORT to 80. Not starting GitLab."
    hold ;;
esac
url="${GITLAB_EXTERNAL_URL:-}"
[ -z "$url" ] && [ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ] && url="https://$RAILWAY_PUBLIC_DOMAIN"
if [ -z "$url" ]; then
  page "GitLab has no address" "<p><code>GITLAB_EXTERNAL_URL</code> is empty and this service has no Railway domain. Generate a domain under Settings &gt; Networking (port $PORT), or set <code>GITLAB_EXTERNAL_URL</code> to the address people will use, then redeploy.</p>"
  say "GITLAB_EXTERNAL_URL is empty and there is no RAILWAY_PUBLIC_DOMAIN. Not starting GitLab."
  hold
fi
if ! [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]]; then
  page "GITLAB_EXTERNAL_URL is not a web address" "<p>It has to look like <code>https://gitlab.example.com</code>. Fix the variable on this service and redeploy. Deleting it makes GitLab use the Railway domain.</p>"
  say "GITLAB_EXTERNAL_URL is not a web address (expected something like https://gitlab.example.com). Not starting GitLab."
  hold
fi
first_boot=0
[ -f "$VOL/gitlab-rails/VERSION" ] || first_boot=1
if [ "$first_boot" = 1 ] && [ -n "${GITLAB_ROOT_PASSWORD:-}" ] && [ "${#GITLAB_ROOT_PASSWORD}" -lt 8 ]; then
  page "GITLAB_ROOT_PASSWORD is too short" "<p>GitLab refuses passwords under 8 characters. Set a longer one on this service and redeploy.</p>"
  say "GITLAB_ROOT_PASSWORD is shorter than the 8 characters GitLab requires. Not starting GitLab."
  hold
fi

# --- One volume ---------------------------------------------------------------------
# Docker mounts an anonymous volume at /etc/gitlab because the image declares one; Railway
# ignores VOLUME. Only relink when it is a plain directory, which is the Railway case.
mkdir -p "$VOL/railway-etc"
chmod 0775 "$VOL/railway-etc"
if [ ! -L /etc/gitlab ] && ! mountpoint -q /etc/gitlab; then
  rm -rf /etc/gitlab
  ln -s "$VOL/railway-etc" /etc/gitlab
fi
mountpoint -q "$VOL" || say "warning: no volume is mounted at $VOL, so repositories and the database are lost on every redeploy."

# --- Hand over to upstream's init ---------------------------------------------------
user_config="${GITLAB_OMNIBUS_CONFIG:-}"
export GITLAB_OMNIBUS_CONFIG="from_file('/opt/railway/gitlab-railway.rb')
$user_config"
user_hook="${GITLAB_POST_RECONFIGURE_SCRIPT:-}"
export GITLAB_POST_RECONFIGURE_SCRIPT="/usr/local/bin/railway-entrypoint.sh --configured
$user_hook"

signup="${GITLAB_SIGNUP_ENABLED:-false}"
if [ "${signup,,}" != "true" ] && [ ! -e "$SIGNUP_MARKER" ]; then
  touch "$RUN/hold"
  close_signup &
fi

[ "$#" -gt 0 ] || set -- /assets/init-container
if [ "$first_boot" = 1 ]; then
  say "first boot: GitLab creates its database now, which takes a few minutes."
  [ -n "${GITLAB_ROOT_PASSWORD:-}" ] || say "GITLAB_ROOT_PASSWORD is empty, so GitLab generates the root password: read it within 24 hours from /etc/gitlab/initial_root_password (railway ssh)."
fi

while [ "$stopping" = 0 ]; do
  "$@" &
  child=$!
  # A trapped signal interrupts wait; keep waiting until upstream's init has really gone,
  # so PostgreSQL gets its clean shutdown.
  while kill -0 "$child" 2>/dev/null; do wait "$child"; rc=$?; done
  child=""
  [ "$stopping" = 1 ] && break

  # Upstream's init only returns on its own when configuring GitLab failed.
  say "GitLab could not be configured (exit $rc). The error is in the lines above. Trying again in $((RETRY_SECONDS / 60)) minutes; redeploy after fixing a variable to retry at once."
  page "GitLab could not start" "<p>Configuring GitLab failed. Open this service's Deploy Logs on Railway: the error is just above the line that starts with <code>Railway: GitLab could not be configured</code>.</p><p>Common causes are a variable with a wrong value and a service with too little memory. GitLab tries again every $((RETRY_SECONDS / 60)) minutes, and a redeploy retries at once.</p>" 60
  # Its services are still running under runsvdir; stop them before the next attempt.
  timeout 120 gitlab-ctl stop >/dev/null 2>&1
  pkill -HUP -x runsvdir 2>/dev/null
  pkill -f 'gitlab-ctl tail' 2>/dev/null
  nap "$RETRY_SECONDS"
  [ "$stopping" = 0 ] && page "GitLab is starting" "<p>GitLab is being configured again after a failed start. This page reloads itself.</p>" 15
done
finish

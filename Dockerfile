# GitLab's official Omnibus image (Community Edition), pinned to a release. The wrapper adds
# the Railway entrypoint and the settings it loads: one volume for data and secrets, TLS left
# to Railway's edge, a status page while GitLab starts, and a memory check instead of a crash
# loop on a service that is too small. Everything else is upstream's.
FROM gitlab/gitlab-ce:19.6.2-ce.0

COPY --chmod=0755 railway-entrypoint.sh /usr/local/bin/railway-entrypoint.sh
COPY --chmod=0644 gitlab-railway.rb /opt/railway/gitlab-railway.rb

ENTRYPOINT ["/usr/local/bin/railway-entrypoint.sh"]
CMD ["/assets/init-container"]

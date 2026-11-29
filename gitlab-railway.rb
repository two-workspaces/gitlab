# Railway settings for GitLab. The entrypoint loads this file through
# GITLAB_OMNIBUS_CONFIG, before /etc/gitlab/gitlab.rb (on the volume) and before any
# GITLAB_OMNIBUS_CONFIG the deployer sets, so both of those can override it.

# --- Address -----------------------------------------------------------------------
# Railway terminates TLS at its edge and forwards plain http. The entrypoint's small
# nginx owns $PORT; GitLab's own nginx listens behind it on loopback.
url = ENV['GITLAB_EXTERNAL_URL'].to_s.strip.chomp('/')
url = "https://#{ENV['RAILWAY_PUBLIC_DOMAIN']}" if url.empty? && !ENV['RAILWAY_PUBLIC_DOMAIN'].to_s.empty?
external_url url unless url.empty?

nginx['listen_addresses'] = ['127.0.0.1']
nginx['listen_port'] = 8929
nginx['listen_https'] = false
letsencrypt['enable'] = false
# Without these GitLab sees http and builds http links and redirect loops.
nginx['proxy_set_headers'] = { 'X-Forwarded-Proto' => 'https', 'X-Forwarded-Ssl' => 'on' } if url.start_with?('https://')
# The visitor's address arrives in X-Forwarded-For, from Railway's edge (100.64.0.0/10).
nginx['real_ip_trusted_addresses'] = ['127.0.0.1', '100.64.0.0/10']
nginx['real_ip_header'] = 'X-Forwarded-For'
nginx['real_ip_recursive'] = 'on'

# Git over SSH goes through Railway's TCP proxy, which has its own host and port.
unless ENV['RAILWAY_TCP_PROXY_DOMAIN'].to_s.empty? || ENV['RAILWAY_TCP_PROXY_PORT'].to_s.empty?
  gitlab_rails['gitlab_ssh_host'] = ENV['RAILWAY_TCP_PROXY_DOMAIN']
  gitlab_rails['gitlab_shell_ssh_port'] = ENV['RAILWAY_TCP_PROXY_PORT'].to_i
end

# --- First boot only ---------------------------------------------------------------
# GitLab reads both of these when it creates its database and never again.
root_password = ENV['GITLAB_ROOT_PASSWORD'].to_s
gitlab_rails['initial_root_password'] = root_password unless root_password.empty?
# Closed sign-up: on a public address an open one lets strangers register.
gitlab_rails['gitlab_signup_enabled'] = (ENV['GITLAB_SIGNUP_ENABLED'].to_s.downcase == 'true')

# --- Email -------------------------------------------------------------------------
if ENV['SMTP_ADDRESS'].to_s.empty?
  # No mail server: turn sending off rather than queue mail that can never leave.
  gitlab_rails['gitlab_email_enabled'] = false
else
  smtp_port = (ENV['SMTP_PORT'].to_s.empty? ? '587' : ENV['SMTP_PORT']).to_i
  gitlab_rails['smtp_enable'] = true
  gitlab_rails['smtp_address'] = ENV['SMTP_ADDRESS']
  gitlab_rails['smtp_port'] = smtp_port
  unless ENV['SMTP_USER_NAME'].to_s.empty?
    gitlab_rails['smtp_user_name'] = ENV['SMTP_USER_NAME']
    gitlab_rails['smtp_password'] = ENV['SMTP_PASSWORD'].to_s
    gitlab_rails['smtp_authentication'] = 'login'
  end
  if smtp_port == 465
    gitlab_rails['smtp_tls'] = true
  else
    gitlab_rails['smtp_enable_starttls_auto'] = true
  end
  unless ENV['SMTP_FROM'].to_s.empty?
    gitlab_rails['gitlab_email_from'] = ENV['SMTP_FROM']
    gitlab_rails['smtp_domain'] = ENV['SMTP_FROM'].split('@').last
  end
end

# --- Memory ------------------------------------------------------------------------
# GitLab's own settings for a small server
# (docs.gitlab.com/omnibus/settings/memory_constrained_envs): one Puma process
# instead of a cluster, fewer Sidekiq threads, no bundled Prometheus stack, memory
# handed back to the system sooner. PUMA_WORKERS raises the first for a bigger team.
puma['worker_processes'] = ENV['PUMA_WORKERS'].to_s =~ /\A\d+\z/ ? ENV['PUMA_WORKERS'].to_i : 0
sidekiq['concurrency'] = 10
prometheus_monitoring['enable'] = false
gitlab_kas['enable'] = false
gitlab_rails['env'] = { 'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000' }
gitaly['configuration'] = {
  concurrency: [
    { rpc: '/gitaly.SmartHTTPService/PostReceivePack', max_per_repo: 3 },
    { rpc: '/gitaly.SSHService/SSHUploadPack', max_per_repo: 3 }
  ]
}
gitaly['env'] = {
  'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000',
  'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2'
}

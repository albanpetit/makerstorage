require_relative "boot"

require "rails"
# Every framework from "rails/all" except Action Mailbox and Action Text, which
# the app doesn't use: loading them only exposed their public ingress routes.
require "active_record/railtie"
require "active_storage/engine"
require "action_controller/railtie"
require "action_view/railtie"
require "action_mailer/railtie"
require "active_job/railtie"
require "action_cable/engine"
require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module Makerstorage
  # Build Action Mailer SMTP settings from environment variables so outgoing mail
  # is configured the same, provider-agnostic way in every environment. Returns
  # nil when SMTP_ADDRESS is unset, signalling that mail delivery isn't configured
  # (self-hosters set these to point at their own mail provider — see README).
  def self.smtp_settings_from_env
    return nil if ENV["SMTP_ADDRESS"].blank?

    # Use .presence throughout: values arriving from the deployment are often set to an
    # empty string rather than left unset, and "" must fall back to the default.
    settings = {
      address: ENV["SMTP_ADDRESS"],
      port:    (ENV["SMTP_PORT"].presence || "587").to_i
    }
    settings[:domain] = ENV["SMTP_DOMAIN"] if ENV["SMTP_DOMAIN"].present?

    if ENV["SMTP_USERNAME"].present?
      settings[:user_name]      = ENV["SMTP_USERNAME"]
      settings[:password]       = ENV["SMTP_PASSWORD"]
      settings[:authentication] = (ENV["SMTP_AUTHENTICATION"].presence || "plain").to_sym
    end

    # TLS mode: STARTTLS on 587 (default), implicit TLS on 465, or plain.
    case (ENV["SMTP_TLS"].presence || "starttls").downcase
    when "ssl", "tls"           then settings[:tls] = true
    when "none", "off", "false" then settings[:enable_starttls_auto] = false
    else                             settings[:enable_starttls_auto] = true
    end

    settings
  end

  # Hosts (and their subdomains) whose part images may be hotlinked: the
  # supplier catalogs' image CDNs. Part#image_source_url only accepts these and
  # the Content-Security-Policy's img-src lists them, so a part can't make every
  # member's browser load an image from an arbitrary server.
  SUPPLIER_IMAGE_HOSTS = %w[mouser.com digikey.com lcsc.com].freeze

  # HTTPS is opt-in (FORCE_SSL): LAN installs often serve plain HTTP.
  def self.force_ssl_from_env?
    %w[1 true yes].include?(ENV["FORCE_SSL"].to_s.strip.downcase)
  end

  # The Content-Security-Policy ships report-only; CSP_ENFORCE=true makes
  # browsers block violations instead, once the [CSP] report logs show the
  # policy fits the install.
  def self.csp_enforced_from_env?
    %w[1 true yes].include?(ENV["CSP_ENFORCE"].to_s.strip.downcase)
  end

  # Absolute links in emails (e.g. password reset) point at APP_HOST. They use
  # APP_PROTOCOL when set (e.g. "https" behind a TLS proxy that doesn't set
  # FORCE_SSL), else https only with FORCE_SSL — plain-HTTP LAN installs would
  # otherwise mail dead https links.
  def self.mailer_url_options_from_env
    protocol = ENV["APP_PROTOCOL"].to_s.strip.downcase.presence_in(%w[http https])
    {
      host: ENV["APP_HOST"].presence || "localhost",
      protocol: protocol || (force_ssl_from_env? ? "https" : "http")
    }
  end

  # Host names the app answers to (ALLOWED_HOSTS, comma-separated; a leading
  # dot also allows subdomains). Unset, any Host is served, as LAN installs
  # reached by IP need. Set, other Host headers get a 403, so absolute URLs
  # built from the request (OAuth/MCP metadata) can't be pointed elsewhere.
  def self.allowed_hosts_from_env
    ENV["ALLOWED_HOSTS"].to_s.split(",").map(&:strip).compact_blank.presence
  end

  # How many organizations one account may own (MAX_ORGANIZATIONS_PER_USER).
  # Unset or blank means no limit, the right default for a private install; a
  # shared instance sets one, since the storage quota is per organization and
  # creating organizations would otherwise get around it.
  def self.max_organizations_per_user_from_env
    value = ENV["MAX_ORGANIZATIONS_PER_USER"].to_s.strip
    value.match?(/\A\d+\z/) ? value.to_i.nonzero? : nil
  end

  # Disk space an organization's files may take in all (ORGANIZATION_STORAGE_QUOTA:
  # bytes, or a number with KB/MB/GB/TB, e.g. "2GB"). Unset or blank means no
  # limit, the right default for a private install; a shared instance where
  # anyone can sign up should set one. nil when unset or unreadable.
  def self.storage_quota_from_env
    value = ENV["ORGANIZATION_STORAGE_QUOTA"].to_s.strip.upcase.delete(" ")
    match = value.match(/\A(\d+(?:\.\d+)?)(B|KB|MB|GB|TB)?\z/)
    return nil unless match

    units = { "B" => 1, "KB" => 1.kilobyte, "MB" => 1.megabyte, "GB" => 1.gigabyte, "TB" => 1.terabyte }
    (match[1].to_f * units.fetch(match[2] || "B")).to_i.nonzero?
  end

  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # UI languages (see ApplicationController#switch_locale): English by
    # default, French for users who pick it or whose browser asks for it.
    # Rails/Devise strings come from the rails-i18n and devise-i18n gems, the
    # app's own from config/locales, the React UI's from app/frontend/locales.
    config.i18n.available_locales = %i[en fr]
    config.i18n.default_locale = :en
    config.i18n.load_path += Dir[Rails.root.join("config/locales/**/*.yml")]

    # Email verification (Devise :confirmable, see User). On, signup still signs
    # in straight away, but answering an invitation needs a confirmed address and
    # a new sign-in email only applies once confirmed. Production turns it off
    # when no SMTP server is configured, since no confirmation mail could arrive.
    config.x.email_verification = true

    # Email notifications (low-stock and late-order digests, see
    # NotificationDigestJob). Production turns them off without SMTP, and the
    # settings that control them then say mail isn't set up.
    config.x.email_notifications = true

    # Direct printing to network label printers (LabelPrinting::Network). On
    # unless NETWORK_PRINTING=false, e.g. on a shared instance with no printers.
    config.x.network_printing = !%w[0 false no off].include?(ENV["NETWORK_PRINTING"].to_s.strip.downcase)

    # Total size of an organization's files (AttachmentValidation), nil = no limit.
    config.x.organization_storage_quota = Makerstorage.storage_quota_from_env
    # Organizations one account may own, nil = no limit (User#organization_limit_reached?).
    config.x.max_organizations_per_user = Makerstorage.max_organizations_per_user_from_env

    # Privacy policy and legal notice of the instance's operator (GDPR art. 13,
    # French LCEN), linked from the sign-in pages and the profile. Each install
    # writes its own: unset, no link is shown.
    config.x.privacy_policy_url = ENV["PRIVACY_POLICY_URL"].presence
    config.x.legal_notice_url = ENV["LEGAL_NOTICE_URL"].presence
  end
end

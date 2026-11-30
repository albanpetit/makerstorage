require "test_helper"

# Capybara 3.40 (the latest release) resets Chrome between tests with
# Storage.clearDataForOrigin(origin: "*"). Chrome 158 rejects "*" as an origin
# ("invalid argument: * is not a valid URL"), which errors every system test
# in teardown. Clear cookies browser-wide and storage for the app's own origin
# instead, which is all a reset needs here. Drop once Capybara fixes it.
module ChromeStorageResetFix
  private

  def execute_cdp(cmd, params = {})
    return super unless cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"

    super("Network.clearBrowserCookies")
    types = params[:storageTypes].to_s.split(",") - [ "cookies" ]
    origin = Capybara.app_host.presence || Capybara.current_session.server&.base_url
    super("Storage.clearDataForOrigin", origin: origin, storageTypes: types.join(",")) if types.any? && origin
  end
end
Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeStorageResetFix)

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  if ENV["CAPYBARA_SERVER_PORT"]
    served_by host: "rails-app", port: ENV["CAPYBARA_SERVER_PORT"]

    # Inertia's config.encrypt_history (config/initializers/inertia_rails.rb)
    # needs window.crypto.subtle, which Chrome only exposes in a secure context
    # (https, or the literal hostname "localhost"). The app here is served at the
    # docker-compose alias "rails-app" so the separate Selenium container can
    # reach it, which fails that check and leaves every Inertia visit hanging.
    # Telling Chrome to trust this one origin fixes that without touching the
    # encrypt_history setting itself.
    driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ], options: {
      browser: :remote,
      url: "http://#{ENV["SELENIUM_HOST"]}:4444"
    } do |chrome_options|
      chrome_options.add_argument("--unsafely-treat-insecure-origin-as-secure=http://rails-app:#{ENV["CAPYBARA_SERVER_PORT"]}")
    end
  else
    driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ]
  end

  # A test that shrinks the window (phone layouts) would otherwise leave the
  # next test in the same browser session at phone width, hiding the sidebar.
  setup do
    current_window.resize_to(1400, 1400)
  end
end

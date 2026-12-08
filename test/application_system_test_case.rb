require "test_helper"
require "capybara/selenium/driver"

# Capybara 3.40.0 clears the browser between tests with
# Storage.clearDataForOrigin on the origin "*", which Chrome 158 refuses
# ("invalid argument: * is not a valid URL"), so every system test errors in
# its teardown. Fixed upstream (teamcapybara/capybara#2868, 0a1a87b), but not
# yet in a release: this is that fix, which on Chrome 158 clears every cookie
# and the local storage of the page being left. The guard turns it off once a
# newer Capybara is installed; delete it then.
if Gem::Version.new(Capybara::VERSION) <= Gem::Version.new("3.40.0")
  module ChromeResetOnChrome158
    def reset!
      return unless @browser

      switch_to_window(window_handles.first)
      window_handles.slice(1..).each { |win| close_window(win) }
      return super if chromedriver_version < 73

      timer = Capybara::Helpers.timer(expire_in: 10)
      begin
        origin = current_origin
        clear_storage unless uniform_storage_clear?
        @browser.navigate.to("about:blank")
        wait_for_empty_page(timer)
      rescue *unhandled_alert_errors
        accept_unhandled_reset_alert
        retry
      end

      clear_browser_data(origin)
    end

    private

    def clear_browser_data(origin)
      execute_cdp("Storage.clearDataForOrigin", origin: "*", storageTypes: storage_types_to_clear)
    rescue Selenium::WebDriver::Error::InvalidArgumentError
      execute_cdp("Network.clearBrowserCookies")
      return unless origin && clear_all_storage?

      execute_cdp("Storage.clearDataForOrigin", origin: origin, storageTypes: "local_storage")
    end

    def current_origin
      origin = Addressable::URI.parse(current_url)&.origin
      origin if origin&.start_with?("http")
    end
  end

  Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeResetOnChrome158)
end

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  driven_by :selenium, using: :headless_chrome, screen_size: [1400, 1400]
end

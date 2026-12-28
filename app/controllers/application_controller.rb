class ApplicationController < ActionController::Base
  include Authentication
  include SplatAuthorization

  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  # A page we have, asked for in a format we don't have it in, is a 406. Rails
  # says so itself when an action leaves the rendering to it, but one that calls
  # render gets this, a 500. A page or partial that isn't there is still our bug.
  rescue_from ActionView::MissingTemplate do |error|
    raise if error.partial || !any_templates?(error.path, error.prefixes)

    raise ActionController::UnknownFormat, error.message.lines.first
  end

  before_action :set_current_attributes

  helper_method :queue_depth, :authorized_user?, :ingest_health, :tuber_reachable?

  private

  def set_current_attributes
    # SPLAT_HOST wins when set: the externally reachable authority can differ
    # from the one being browsed (proxied deploys, Tailscale). Unset, fall back
    # to the authority of the request itself rather than a hardcoded
    # localhost:3000, so a server on a non-default port hands out a DSN that
    # points back at itself. Jobs and mailers have no request, and keep reading
    # ENV (see Current.splat_host).
    Current.splat_host = ENV["SPLAT_HOST"].presence || request.host_with_port
    Current.splat_internal_host = ENV.fetch("SPLAT_INTERNAL_HOST", nil)

    refresh_mcp_authentication
  end

  # Any authenticated web request renews the user's MCP token, so "have you used
  # Splat lately" — the same signal that keeps a web session alive — is what
  # keeps MCP alive. require_authentication runs first and has already bounced
  # anyone without a valid session, so reaching here means the session is good.
  #
  # Refresh only, never mint: a token appears when the user opens Settings → MCP,
  # not on every page. No-ops without OIDC (no per-user tokens) and for the
  # token-authenticated MCP endpoint (no session, current_user_email blank).
  def refresh_mcp_authentication
    return unless SplatAuthorization.oidc_configured?
    return if current_user_email.blank?

    McpToken.find_by(user_email: current_user_email)&.touch_authenticated!
  end

  def queue_depth
    @queue_depth ||= Rails.cache.fetch("tuber_ready_count", expires_in: 5.seconds) do
      Ingest::Tuber.queue_depth
    end
  end

  # The last ingest enqueue failure within the health window, or nil when
  # healthy. Drives the header's "ingestion degraded" warning.
  def ingest_health
    Ingest::Health.status
  end

  # Whether tuber answered a probe recently. Cached briefly (like queue_depth)
  # so the header doesn't dial tuber on every request. Lets the chrome show
  # "Tuber unreachable" instead of a misleading green "0".
  def tuber_reachable?
    return @tuber_reachable unless @tuber_reachable.nil?
    @tuber_reachable = Rails.cache.fetch("tuber_reachable", expires_in: 5.seconds) do
      Ingest::Tuber.reachable?
    end
  end
end

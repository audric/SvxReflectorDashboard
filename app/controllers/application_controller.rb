class ApplicationController < ActionController::Base
  helper_method :current_user, :logged_in?, :reflector_mode, :reflector_cached, :google_oauth_enabled?, :plain_registration_enabled?
  before_action :set_brand_name
  after_action :close_redis

  private

  def set_brand_name
    @reflector_host = Setting.get('brand_name', ENV.fetch('BRAND_NAME', ''))
  end

  def current_user
    @current_user ||= User.find_by(id: session[:user_id]) if session[:user_id]
  end

  def logged_in?
    current_user.present?
  end

  def require_login
    unless logged_in?
      redirect_to login_path, alert: "Please log in"
    end
  end

  # One Redis client per request, lazy. Closed in close_redis (after_action).
  # Per-call Redis.new leaked T_DATA + malloc fragmentation.
  def redis
    @redis ||= Redis.new(url: ENV.fetch('REDIS_URL', 'redis://redis:6379/1'))
  end

  def close_redis
    @redis&.close
    @redis = nil
  end

  # Raw JSON strings of the poller's reflector:<name> keys (snapshot, trunks,
  # satellites, cluster_tgs, config). Names not yet read in this request are
  # fetched in one MGET; everything is memoised for the rest of the request.
  def reflector_cached(*names)
    @_reflector_cached ||= {}
    missing = names - @_reflector_cached.keys
    if missing.any?
      vals = redis.mget(*missing.map { |n| "reflector:#{n}" })
      missing.zip(vals) { |n, v| @_reflector_cached[n] = v }
    end
    @_reflector_cached.values_at(*names)
  end

  def reflector_mode
    @_reflector_mode ||= begin
      config = JSON.parse(reflector_cached('config').first || '{}')
      config['mode'] || 'reflector'
    rescue
      'reflector'
    end
  end

  def google_oauth_enabled?
    ENV['GOOGLE_CLIENT_ID'].present? && ENV['GOOGLE_CLIENT_SECRET'].present?
  end

  # Plain (password) registration form. Env var sets the default; an admin can
  # override it at runtime via the Settings tab (Setting key 'plain_registration').
  def plain_registration_enabled?
    val = Setting.get('plain_registration', ENV.fetch('PLAIN_REGISTRATION', 'true'))
    ActiveModel::Type::Boolean.new.cast(val)
  end

  def require_admin
    require_login
    return if performed?
    unless current_user.admin?
      redirect_to root_path, alert: "Admin access required"
    end
  end
end

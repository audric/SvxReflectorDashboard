class ExternalReflector < ApplicationRecord
  validates :name, presence: true, uniqueness: true
  validates :status_url, presence: true, format: { with: /\Ahttps?:\/\//i, message: "must start with http:// or https://" }

  scope :enabled, -> { where(enabled: true) }
  scope :ordered, -> { order(:name) }

  # Pick up a new or edited reflector without waiting for the next scheduled run.
  after_commit(on: %i[create update]) { RefreshExternalReflectorsJob.perform_later }

  # Node lists live in Redis so the jobs process can refresh them and the web
  # processes only read. A reflector that stops answering drops out when its
  # entry expires.
  CACHE_TTL = 5.minutes

  def self.node_cache
    @node_cache ||= ActiveSupport::Cache::RedisCacheStore.new(
      url: ENV.fetch("REDIS_URL", "redis://redis:6379/1"), namespace: "external_reflector"
    )
  end

  def cached_nodes
    self.class.node_cache.read(id) || {}
  end

  def refresh_nodes
    nodes = fetch_nodes
    self.class.node_cache.write(id, nodes, expires_in: CACHE_TTL) if nodes
    nodes
  end

  # Fetches and sanitizes the remote /status node list. Returns nil on failure.
  def fetch_nodes
    require "net/http"
    uri = URI(status_url)
    # Net::HTTP needs bare IPv6 addresses without the brackets URI keeps.
    http = Net::HTTP.new(uri.host.delete("[]"), uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 3
    http.read_timeout = 5
    response = http.get(uri.request_uri)
    return nil unless response.is_a?(Net::HTTPSuccess)

    nodes = JSON.parse(response.body)["nodes"]
    return {} unless nodes.is_a?(Hash)
    # Drop non-Hash node entries and sanitize qth
    nodes.reject! { |_, v| !v.is_a?(Hash) }
    nodes.each_value do |node|
      if node["qth"].is_a?(Array)
        node["qth"].select! { |q| q.is_a?(Hash) }
        node["qth"].each do |q|
          %w[rx tx].each { |d| q[d].is_a?(Hash) ? q[d].reject! { |_, v| !v.is_a?(Hash) } : q.delete(d) }
        end
      else
        node.delete("qth")
      end
    end
    nodes
  rescue => e
    Rails.logger.warn "[ExternalReflectors] Failed to fetch #{status_url}: #{e.message}"
    nil
  end
end

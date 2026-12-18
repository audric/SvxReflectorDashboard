# Recomputes the long-period /stats aggregates so page loads only read the
# cached result. Scheduled in config/recurring.yml.
class RefreshStatsJob < ApplicationJob
  queue_as :default

  def perform(*periods)
    periods = HistoricalStats::BACKGROUND if periods.empty?
    redis = Redis.new(url: ENV.fetch("REDIS_URL", "redis://redis:6379/1"))
    cluster_tgs = JSON.parse(redis.get("reflector:cluster_tgs") || "[]")
    redis.close

    periods.each do |period|
      start = Time.now
      HistoricalStats.refresh(period, cluster_tgs)
      Rails.logger.info("[RefreshStatsJob] period=#{period} elapsed=#{(Time.now - start).round(1)}s")
    end
  end
end

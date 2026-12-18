# Historical aggregates for the /stats page.
#
# The result is cached in Redis so the web processes and the jobs process
# share it. Short periods are cheap and computed on demand. The long ones
# read a large part of node_events, so RefreshStatsJob recomputes them in the
# background and a page load only reads the cached copy; it computes inline
# only when nothing is cached yet.
class HistoricalStats
  PERIODS    = %w[all day week month year].freeze
  BACKGROUND = %w[month year all].freeze
  MAX_AGE    = { 'day' => 30.seconds, 'week' => 30.seconds,
                 'month' => 1.hour, 'year' => 1.hour, 'all' => 1.hour }.freeze

  class << self
    def fetch(period, cluster_tgs)
      cache.fetch(key(period, cluster_tgs), expires_in: MAX_AGE.fetch(period)) { compute(period, cluster_tgs) }
    end

    def refresh(period, cluster_tgs)
      cache.write(key(period, cluster_tgs), compute(period, cluster_tgs), expires_in: MAX_AGE.fetch(period))
    end

    # Three passes over the period's rows: airtime per (callsign, tg, source),
    # talk counts per (callsign, tg), and traffic per source. Everything the
    # page shows is derived from those in Ruby.
    def compute(period, cluster_tgs)
      scope = NodeEvent.by_period(period)

      air = NodeEvent.airtime_groups(period: period)
      airtime_by_cs  = sum_by(air) { |r| r['callsign'] }
      airtime_by_tg  = sum_by(air.reject { |r| r['tg'].to_i == 0 }) { |r| r['tg'].to_i }
      airtime_by_src = sum_by(air.reject { |r| r['source'].to_s.empty? }) { |r| r['source'] }

      total_ms     = airtime_by_cs.values.sum
      tx_count     = air.sum { |r| r['tx_count'].to_i }
      longest      = air.max_by { |r| r['longest_ms'].to_i }
      hist_longest = longest && { callsign: longest['callsign'], ms: longest['longest_ms'].to_i }

      talks       = scope.talks.group(:callsign, :tg).count
      talks_by_cs = Hash.new(0)
      talks_by_tg = Hash.new(0)
      talks.each do |(cs, tg), n|
        talks_by_cs[cs] += n
        talks_by_tg[tg.to_i] += n unless tg.to_i == 0
      end
      talks_by_cs.default = talks_by_tg.default = nil

      top_talkers = top(talks_by_cs)
      top_tgs     = top(talks_by_tg)

      talkers_air_keys = top(airtime_by_cs).keys
      tgs_air_keys     = top(airtime_by_tg).keys

      trunk_traffic    = scope.where.not(source: [nil, '']).group(:source).order('count_all DESC').count
      cluster_tg_usage = talks_by_tg.slice(*cluster_tgs.map(&:to_i)).sort_by { |_, n| -n }.to_h

      {
        hist_talks:               talks_by_cs.values.sum,
        hist_tg_joins:            scope.tg_joins.count,
        hist_unique_nodes:        talks_by_cs.size,
        hist_unique_tgs:          talks_by_tg.size,
        top_talkers:              top_talkers,
        top_tgs:                  top_tgs,
        hist_airtime_ms:          total_ms,
        hist_avg_tx_ms:           tx_count.zero? ? nil : (total_ms / tx_count),
        hist_longest:             hist_longest,
        top_talkers_airtime:      airtime_by_cs.slice(*top_talkers.keys),
        top_tgs_airtime:          airtime_by_tg.slice(*top_tgs.keys),
        top_talkers_alt:          talkers_air_keys.index_with { |k| talks_by_cs[k] || 0 },
        top_talkers_alt_airtime:  talkers_air_keys.index_with { |k| airtime_by_cs[k] || 0 },
        top_tgs_alt:              tgs_air_keys.index_with { |k| talks_by_tg[k] || 0 },
        top_tgs_alt_airtime:      tgs_air_keys.index_with { |k| airtime_by_tg[k] || 0 },
        trunk_traffic:            trunk_traffic,
        trunk_traffic_airtime:    airtime_by_src.slice(*trunk_traffic.keys),
        cluster_tg_usage:         cluster_tg_usage,
        cluster_tg_usage_airtime: airtime_by_tg.slice(*cluster_tg_usage.keys),
        airtime_by_cs:            airtime_by_cs,
        talks_by_cs:              talks_by_cs,
      }
    end

    private

    def cache
      @cache ||= ActiveSupport::Cache::RedisCacheStore.new(
        url: ENV.fetch('REDIS_URL', 'redis://redis:6379/1'), namespace: 'stats'
      )
    end

    def key(period, cluster_tgs)
      "hist:#{period}:#{Array(cluster_tgs).map(&:to_i).sort.join(',')}"
    end

    def sum_by(rows)
      rows.each_with_object(Hash.new(0)) { |r, h| h[yield(r)] += r['effective_ms'].to_i }.tap { |h| h.default = nil }
    end

    def top(counts, n = 20)
      counts.sort_by { |_, v| -v }.first(n).to_h
    end
  end
end

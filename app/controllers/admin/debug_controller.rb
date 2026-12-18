module Admin
  class DebugController < ApplicationController
    layout false
    before_action :require_admin

    PREVIEW_BYTES = 2048
    PREVIEW_ITEMS = 50

    def show
      load_redis_data
      return render(json: @full_value || { error: @error }) if params[:key].present?
      respond_to do |format|
        format.html
        format.json { render json: { info: @redis_info, keys: @keys, pubsub_channels: @pubsub_channels, selected_db: @selected_db, databases: @databases } }
      end
    end

    private

    def load_redis_data
      redis_url = ENV.fetch("REDIS_URL", "redis://redis:6379/1")
      @default_db = URI.parse(redis_url).path.to_s.delete_prefix("/").presence || "0"
      @selected_db = params[:db].present? ? params[:db].to_i.to_s : @default_db

      # Connect to the selected database
      uri = URI.parse(redis_url)
      uri.path = "/#{@selected_db}"
      redis = Redis.new(url: uri.to_s)

      info = redis.info
      @redis_info = info.slice(
        "redis_version", "uptime_in_seconds", "connected_clients",
        "used_memory_human", "used_memory_peak_human",
        "total_connections_received", "total_commands_processed"
      )
      @redis_info["database"] = @selected_db

      # Collect which databases have keys for the selector
      @databases = (0..15).map { |i| { index: i, info: info["db#{i}"] } }.select { |d| d[:info] || d[:index].to_s == @selected_db }

      if params[:key].present?
        @full_value = full_value(redis, params[:key].to_s)
        redis.close
        return
      end

      # Two pipelined round-trips for the whole listing: type + TTL for every
      # key, then a size and a bounded preview per key. Large values are not
      # transferred; the page links to ?key= for the full one.
      keys  = redis.scan_each(count: 1000).to_a.uniq.sort
      meta  = keys.empty? ? [] : redis.pipelined { |p| keys.each { |k| p.type(k); p.ttl(k) } }
      types = meta.each_slice(2).map(&:first)
      data  = keys.empty? ? [] : redis.pipelined do |p|
        keys.zip(types).each do |key, type|
          case type
          when "string" then p.strlen(key); p.getrange(key, 0, PREVIEW_BYTES - 1)
          when "hash"   then p.hlen(key);   p.hscan(key, 0, count: PREVIEW_ITEMS)
          when "set"    then p.scard(key);  p.sscan(key, 0, count: PREVIEW_ITEMS)
          when "list"   then p.llen(key);   p.lrange(key, 0, PREVIEW_ITEMS - 1)
          when "zset"   then p.zcard(key);  p.zrange(key, 0, PREVIEW_ITEMS - 1, with_scores: true)
          else               p.echo("");    p.echo("")
          end
        end
      end

      @keys = keys.each_with_index.map do |key, i|
        type, ttl = meta[i * 2], meta[i * 2 + 1]
        size, raw = data[i * 2], data[i * 2 + 1]
        shown, value =
          case type
          when "string" then [raw.to_s.bytesize, raw.to_s.force_encoding("UTF-8").scrub("?")]
          when "hash"   then (h = raw.last.to_h; [h.size, h.to_json])
          when "set"    then [raw.last.size, raw.last.to_json]
          when "list", "zset" then [raw.size, raw.to_json]
          else [0, "(#{type})"]
          end
        size = nil unless %w[string hash set list zset].include?(type)
        { key: key, type: type, ttl: ttl, size: size, value: value, truncated: size.to_i > shown }
      end

      @pubsub_channels = redis.pubsub("channels")

      redis.close
    rescue => e
      @error = "#{e.class}: #{e.message}"
    end

    # The complete value of one key, for the "full value" link.
    def full_value(redis, key)
      type = redis.type(key)
      value = case type
              when "string" then redis.get(key).to_s.force_encoding("UTF-8").scrub("?")
              when "hash"   then redis.hgetall(key)
              when "set"    then redis.smembers(key)
              when "list"   then redis.lrange(key, 0, -1)
              when "zset"   then redis.zrange(key, 0, -1, with_scores: true)
              end
      { key: key, type: type, value: value }
    end
  end
end

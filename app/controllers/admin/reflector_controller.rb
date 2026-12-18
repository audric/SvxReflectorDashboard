module Admin
  class ReflectorController < ApplicationController
    layout false
    before_action :require_reflector_admin

    def edit
      @config = ReflectorConfig.load
      @has_certs = Dir.glob(Rails.root.join("reflector_pki", "certs", "*.crt")).any?
      publish_trunk_status_urls(@config)
    end

    def backups
      dir = File.dirname(ReflectorConfig.config_path)
      base = File.basename(ReflectorConfig.config_path)
      @backups = Dir.glob(File.join(dir, "#{base}.*.bak")).sort.reverse.map do |path|
        stamp = File.basename(path).match(/\.(\d{8}_\d{6})\.bak$/)&.[](1)
        label = stamp ? Time.strptime(stamp, "%Y%m%d_%H%M%S").strftime("%Y-%m-%d %H:%M:%S") : File.basename(path)
        { filename: File.basename(path), label: label, content: File.read(path) }
      end
      render json: @backups
    end

    def pending_csrs
      container = find_reflector_container
      unless container
        render json: []
        return
      end

      # Single exec: get filename, mtime, and subject for each CSR
      script = <<~SH
        for f in /var/lib/svxlink/pki/pending_csrs/*.csr; do
          [ -f "$f" ] || continue
          subj=$(openssl req -in "$f" -noout -subject 2>/dev/null | sed 's/^subject=//')
          echo "$(basename "$f" .csr)\t$(stat -c %Y "$f")\t${subj}"
        done
      SH
      output = docker_exec(container["Id"], ["sh", "-c", script])
      csrs = output.strip.split("\n").select(&:present?).map do |line|
        parts = line.split("\t", 3)
        {
          callsign: parts[0],
          date: parts[1] ? Time.at(parts[1].to_i).strftime("%Y-%m-%d %H:%M") : nil,
          subject: parts[2].to_s.strip.presence
        }
      end
      render json: csrs
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to list pending CSRs: #{e.class} #{e.message}"
      render json: []
    end

    def inspect_csr
      callsign = params[:callsign].to_s.strip.gsub(/[^A-Za-z0-9\-_]/, "")
      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      output = docker_exec(container["Id"], [
        "openssl", "req", "-in", "/var/lib/svxlink/pki/pending_csrs/#{callsign}.csr", "-noout",
        "-subject", "-nameopt", "multiline"
      ])
      key_info = docker_exec(container["Id"], [
        "openssl", "req", "-in", "/var/lib/svxlink/pki/pending_csrs/#{callsign}.csr", "-noout", "-text"
      ])
      # Extract just the public key info section
      key_lines = []
      in_key = false
      key_info.each_line do |line|
        if line =~ /Public Key Algorithm|Public-Key/
          in_key = true
        elsif in_key && line =~ /\A\s{8,}/
          # continuation of key block
        elsif in_key
          in_key = false
        end
        key_lines << line.rstrip if in_key
      end

      render json: {
        callsign: callsign,
        subject: output.strip,
        key_info: key_lines.join("\n")
      }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to inspect CSR: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def sign_csr
      callsign = params[:callsign].to_s.strip
      if callsign.blank?
        render json: { error: "Callsign required" }, status: :bad_request
        return
      end

      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      safe_callsign = callsign.gsub(/[^A-Za-z0-9\-_]/, "")
      docker_exec(container["Id"], ["sh", "-c", "printf '%s\\n' \"$1\" > /dev/shm/reflector_ctrl", "--", "CA SIGN #{safe_callsign}"])
      render json: { ok: true, callsign: safe_callsign }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to sign CSR: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def reject_csr
      callsign = params[:callsign].to_s.strip.gsub(/[^A-Za-z0-9\-_]/, "")
      if callsign.blank?
        render json: { error: "Callsign required" }, status: :bad_request
        return
      end

      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      docker_exec(container["Id"], ["rm", "-f", "/var/lib/svxlink/pki/pending_csrs/#{callsign}.csr"])
      render json: { ok: true, callsign: callsign }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to reject CSR: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def certificates
      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      script = <<~SH
        for name in svxreflector_root_ca svxreflector_issuing_ca; do
          f="/var/lib/svxlink/pki/certs/${name}.crt"
          [ -f "$f" ] && echo "CERT:${name}" && openssl x509 -in "$f" -noout -subject -issuer -dates -serial -ext subjectAltName 2>/dev/null && echo "---"
        done
        for f in /var/lib/svxlink/pki/certs/*.crt; do
          bn=$(basename "$f" .crt)
          [ "$bn" = "svxreflector_root_ca" ] && continue
          [ "$bn" = "svxreflector_issuing_ca" ] && continue
          echo "CERT:${bn}" && openssl x509 -in "$f" -noout -subject -issuer -dates -serial -ext subjectAltName 2>/dev/null && echo "---"
        done
      SH
      output = docker_exec(container["Id"], ["sh", "-c", script])

      certs = []
      current = nil
      output.each_line do |line|
        line = line.strip
        if line.start_with?("CERT:")
          current = { name: line.sub("CERT:", ""), fields: {} }
          certs << current
        elsif line == "---"
          current = nil
        elsif current && line.include?("=")
          key, val = line.split("=", 2)
          current[:fields][key.strip] = val.to_s.strip
        elsif current && line.present?
          # Multi-line field continuation (e.g. SAN)
          last_key = current[:fields].keys.last
          current[:fields][last_key] = "#{current[:fields][last_key]} #{line}".strip if last_key
        end
      end

      render json: certs
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to list certificates: #{e.class} #{e.message}"
      render json: []
    end

    def export_ca_bundle
      container = find_reflector_container
      unless container
        head :not_found
        return
      end

      bundle = docker_exec(container["Id"], ["cat", "/var/lib/svxlink/pki/ca-bundle.crt"])
      send_data bundle, filename: "ca-bundle.crt", type: "application/x-pem-file", disposition: "attachment"
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to export CA bundle: #{e.class} #{e.message}"
      head :internal_server_error
    end

    def block_node
      callsign = params[:callsign].to_s.strip.gsub(/[^A-Za-z0-9\-_]/, "")
      seconds = params[:seconds].to_i
      if callsign.blank?
        render json: { error: "Callsign required" }, status: :bad_request
        return
      end

      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      docker_exec(container["Id"], ["sh", "-c", "printf '%s\\n' \"$1\" > /dev/shm/reflector_ctrl", "--", "NODE BLOCK #{callsign} #{seconds}"])
      render json: { ok: true, callsign: callsign, seconds: seconds }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to block node: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def revoke_cert
      callsign = params[:callsign].to_s.strip.gsub(/[^A-Za-z0-9\-_]/, "")
      if callsign.blank?
        render json: { error: "Callsign required" }, status: :bad_request
        return
      end

      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      docker_exec(container["Id"], ["sh", "-c", "printf '%s\\n' \"$1\" > /dev/shm/reflector_ctrl", "--", "CA RM #{callsign}"])
      render json: { ok: true, callsign: callsign }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to revoke certificate: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def redis_import
      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      dry_run = params[:dry_run].present? && params[:dry_run] != false
      cmd = ["svxreflector", "--import-conf-to-redis", "--config", "/mnt/reflector/svxreflector.conf"]
      cmd << "--dry-run" if dry_run

      output = docker_exec(container["Id"], cmd)
      render json: { ok: true, output: output.strip, dry_run: dry_run }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Redis import failed: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def redis_export
      config = ReflectorConfig.load
      unless config.redis_mode?
        render json: { error: "[REDIS] section not configured" }, status: :unprocessable_entity
        return
      end

      r = config.reflector_redis
      lines = []

      # Read users
      users = {}
      r.scan_each(match: config.redis_key("user:*")) do |key|
        callsign = key.split(":").last
        data = r.hgetall(key)
        users[callsign] = data["group"] || callsign if data["enabled"] != "0"
      end
      lines << "[USERS] #{users.size} entries"
      config.users = users.sort.to_h

      # Read passwords
      passwords = {}
      r.scan_each(match: config.redis_key("group:*")) do |key|
        name = key.split(":").last
        data = r.hgetall(key)
        passwords[name] = data["password"] if data["password"].present?
      end
      lines << "[PASSWORDS] #{passwords.size} entries"
      config.passwords = passwords.sort.to_h

      # Read cluster TGs
      cluster_key = config.redis_key("cluster:tgs")
      cluster_tgs = r.smembers(cluster_key).map(&:to_i).sort
      if cluster_tgs.any?
        config.global["CLUSTER_TGS"] = cluster_tgs.join(",")
        lines << "CLUSTER_TGS: #{cluster_tgs.join(', ')}"
      end

      # Read per-trunk filters
      config.trunks.each do |section_name, trunk|
        label = section_name.delete_prefix("TRUNK_").downcase

        bl = r.smembers(config.redis_key("trunk:#{label}:blacklist"))
        trunk["BLACKLIST_TGS"] = bl.join(",") if bl.any?

        al = r.smembers(config.redis_key("trunk:#{label}:allow"))
        trunk["ALLOW_TGS"] = al.join(",") if al.any?

        tm = r.hgetall(config.redis_key("trunk:#{label}:tgmap"))
        trunk["TG_MAP"] = tm.map { |k, v| "#{k}:#{v}" }.join(",") if tm.any?

        lines << "[#{section_name}] filters synced" if bl.any? || al.any? || tm.any?
      end

      config.save
      lines << "Config file saved."

      render json: { ok: true, output: lines.join("\n") }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Redis export failed: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def reset_pki
      container = find_reflector_container
      unless container
        render json: { error: "Reflector container not found" }, status: :not_found
        return
      end

      docker_exec(container["Id"], ["sh", "-c", "rm -rf /var/lib/svxlink/pki/*"])
      docker_api_post("/containers/#{container["Id"]}/restart?t=5")
      render json: { ok: true }
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to reset PKI: #{e.class} #{e.message}"
      render json: { error: e.message }, status: :internal_server_error
    end

    def update
      config = ReflectorConfig.new
      existing = ReflectorConfig.load

      # Trunk mode: reflector or satellite — strip the opposite mode's keys
      trunk_mode = params.dig(:config, :trunk_mode).to_s
      satellite_keys = %w[SATELLITE_OF SATELLITE_PORT SATELLITE_SECRET SATELLITE_ID SATELLITE_FILTER]
      reflector_only_keys = %w[LOCAL_PREFIX CLUSTER_TGS LOCAL_ALIASES TWIN_LISTEN_PORT]

      # Global settings
      (params.dig(:config, :global) || {}).each do |key, value|
        # In reflector mode, skip satellite global keys
        next if trunk_mode == 'reflector' && satellite_keys.include?(key)
        # In satellite mode, skip trunk/cluster global keys
        next if trunk_mode == 'satellite' && reflector_only_keys.include?(key)
        value = value.split(",").map(&:strip).reject(&:blank?).map(&:to_i).sort.join(",") if key == "CLUSTER_TGS" && value.present?
        config.global[key] = value if value.present?
      end

      # Ensure COMMAND_PTY is always set — required for node block, PKI signing, etc.
      config.global["COMMAND_PTY"] ||= "/dev/shm/reflector_ctrl"

      # Certificate sections (ROOT_CA, ISSUING_CA, SERVER_CERT)
      # When certs exist, these fields are disabled in the form and not submitted.
      # Preserve existing values so they aren't silently dropped from the config file.
      %w[root_ca issuing_ca server_cert].each do |section|
        submitted = params.dig(:config, section.to_sym)
        if submitted.present?
          submitted.each do |key, value|
            config.send(section)[key] = value if value.present?
          end
        else
          config.send("#{section}=", existing.send(section))
        end
      end

      # Users
      callsigns = Array(params.dig(:config, :user_callsigns))
      groups = Array(params.dig(:config, :user_groups))
      callsigns.zip(groups).each do |callsign, group|
        config.users[callsign.strip] = group.strip if callsign.present? && group.present?
      end

      # Passwords
      group_names = Array(params.dig(:config, :password_names))
      group_passwords = Array(params.dig(:config, :password_values))
      group_names.zip(group_passwords).each do |name, password|
        config.passwords[name.strip] = password.strip if name.present? && password.present?
      end

      # TG rules
      cfg = params[:config] || {}
      tg_numbers = Array(cfg[:tg_numbers]).map(&:to_s)
      tg_allows = Array(cfg[:tg_allows]).map(&:to_s)
      tg_auto_qsys = Array(cfg[:tg_auto_qsys]).map(&:to_s)
      tg_show_activities = Array(cfg[:tg_show_activities]).map(&:to_s)
      tg_allow_monitors = Array(cfg[:tg_allow_monitors]).map(&:to_s)
      tg_numbers.each_with_index do |num, i|
        next if num.blank?
        tg_num = num.to_i
        next if tg_num <= 0

        rules = {}
        rules["ALLOW"] = tg_allows[i] if tg_allows[i].present?
        rules["AUTO_QSY_AFTER"] = tg_auto_qsys[i] if tg_auto_qsys[i].present?
        rules["SHOW_ACTIVITY"] = tg_show_activities[i] if tg_show_activities[i].present?
        rules["ALLOW_MONITOR"] = tg_allow_monitors[i] if tg_allow_monitors[i].present?
        config.tg_rules[tg_num] = rules
      end

      # Trunk peers (reflector mode only)
      if trunk_mode != 'satellite'
        trunk_names = Array(cfg[:trunk_names])
        trunk_hosts = Array(cfg[:trunk_hosts])
        trunk_ports = Array(cfg[:trunk_ports])
        trunk_secrets = Array(cfg[:trunk_secrets])
        trunk_prefixes = Array(cfg[:trunk_remote_prefixes])
        trunk_status_urls = Array(cfg[:trunk_status_urls])
        trunk_paireds = Array(cfg[:trunk_paireds])
        trunk_peer_ids = Array(cfg[:trunk_peer_ids])
        trunk_blacklist_tgs = Array(cfg[:trunk_blacklist_tgs])
        trunk_allow_tgs = Array(cfg[:trunk_allow_tgs])
        trunk_tg_maps = Array(cfg[:trunk_tg_maps])
        trunk_routable_prefixes = Array(cfg[:trunk_routable_prefixes])
        trunk_names.each_with_index do |name, i|
          next if name.blank?
          section = name.strip.upcase
          section = "TRUNK_#{section}" unless section.start_with?("TRUNK_")
          trunk_data = {
            "HOST" => trunk_hosts[i].to_s.strip,
            "PORT" => trunk_ports[i].to_s.strip,
            "SECRET" => trunk_secrets[i].to_s.strip,
            "REMOTE_PREFIX" => trunk_prefixes[i].to_s.strip,
            "STATUS_URL" => trunk_status_urls[i].to_s.strip,
            "PEER_ID" => trunk_peer_ids[i].to_s.strip,
            "BLACKLIST_TGS" => trunk_blacklist_tgs[i].to_s.strip,
            "ALLOW_TGS" => trunk_allow_tgs[i].to_s.strip,
            "TG_MAP" => trunk_tg_maps[i].to_s.strip,
            "ROUTABLE_PREFIXES" => trunk_routable_prefixes[i].to_s.strip
          }.reject { |_, v| v.blank? }
          trunk_data["PAIRED"] = "1" if trunk_paireds[i] == "1"
          config.trunks[section] = trunk_data
        end

        # Satellite server section (reflector mode only).
        # Writes [SATELLITE] when LISTEN_PORT is set AND a usable secret exists
        # (either the fallback SECRET= or at least one SECRET_<id>= entry).
        sat_port = cfg.dig(:satellite, :LISTEN_PORT).to_s.strip
        sat_secret = cfg.dig(:satellite, :SECRET).to_s.strip
        sat_ids = Array(cfg[:satellite_secret_ids]).map { |s| s.to_s.strip }
        sat_values = Array(cfg[:satellite_secret_values]).map { |s| s.to_s.strip }

        per_id = {}
        sat_ids.zip(sat_values).each do |id, val|
          next if id.blank? || val.blank?
          unless id =~ /\A[A-Za-z0-9-]+\z/
            redirect_to(edit_admin_reflector_path,
                        alert: "Invalid satellite id #{id.inspect}: only A-Z, a-z, 0-9, and dash allowed.") and return
          end
          if per_id.key?(id)
            redirect_to(edit_admin_reflector_path,
                        alert: "Duplicate satellite id #{id.inspect} — each id may only appear once.") and return
          end
          per_id[id] = val
        end

        sat_has_secret = sat_secret.present? || per_id.any?
        sat_has_any = sat_port.present? || sat_has_secret

        if sat_has_any && (sat_port.blank? || !sat_has_secret)
          missing = []
          missing << "LISTEN_PORT (default 5303)" if sat_port.blank?
          missing << "a fallback SECRET or at least one per-id secret" unless sat_has_secret
          redirect_to(edit_admin_reflector_path,
                      alert: "Cannot save satellite listener: missing #{missing.join(' and ')}.") and return
        end

        if sat_port.present? && sat_has_secret
          config.satellite["LISTEN_PORT"] = sat_port
          config.satellite["SECRET"] = sat_secret if sat_secret.present?
          per_id.each { |id, val| config.satellite["SECRET_#{id}"] = val }
        end

        # Twin section (reflector mode only)
        (params.dig(:config, :twin) || {}).each do |key, value|
          config.twin[key] = value if value.present?
        end
      end

      # Redis section
      (params.dig(:config, :redis_section) || {}).each do |key, value|
        config.redis_section[key] = value if value.present?
      end

      # MQTT
      (params.dig(:config, :mqtt) || {}).each do |key, value|
        config.mqtt[key] = value if value.present?
      end

      config.save
      sync_redis_config(config) if config.redis_mode?
      publish_trunk_status_urls(config)

      config_warning = [routable_prefix_conflicts(config), local_alias_warnings(config)].compact.join(" ").presence

      if params[:restart] == "1"
        restart_svxreflector
        refresh_reflector_config_cache
        redirect_to edit_admin_reflector_path, notice: "Configuration saved and svxreflector restarted.", alert: config_warning
      else
        send_hot_cfg_commands(config)
        redirect_to edit_admin_reflector_path, notice: "Configuration saved (hot-reloadable fields applied via CFG pipe).", alert: config_warning
      end
    end
    private

    # Non-blocking sanity check: warns when a trunk's ROUTABLE_PREFIXES entry
    # overlaps a prefix already defined elsewhere (the reflector's LOCAL_PREFIX,
    # CLUSTER_TGS, the same trunk's REMOTE_PREFIX, or another trunk's
    # REMOTE_PREFIX/ROUTABLE_PREFIXES). Such overlaps risk routing ambiguity or
    # loops. Returns a flash-ready string, or nil when there are no conflicts.
    def routable_prefix_conflicts(config)
      split = ->(v) { v.to_s.split(",").map(&:strip).reject(&:blank?) }
      local   = split.call(config.global["LOCAL_PREFIX"])
      cluster = split.call(config.global["CLUSTER_TGS"])
      msgs = []
      config.trunks.each do |name, cfg|
        split.call(cfg["ROUTABLE_PREFIXES"]).each do |p|
          sources = []
          sources << "LOCAL_PREFIX" if local.include?(p)
          sources << "CLUSTER_TGS" if cluster.include?(p)
          sources << "this trunk's REMOTE_PREFIX" if split.call(cfg["REMOTE_PREFIX"]).include?(p)
          config.trunks.each do |other, ocfg|
            next if other == name
            sources << "#{other} (REMOTE_PREFIX)"     if split.call(ocfg["REMOTE_PREFIX"]).include?(p)
            sources << "#{other} (ROUTABLE_PREFIXES)" if split.call(ocfg["ROUTABLE_PREFIXES"]).include?(p)
          end
          msgs << "#{name}: routable prefix \"#{p}\" also in #{sources.join(', ')}" if sources.any?
        end
      end
      return nil if msgs.empty?
      "Heads up — overlapping routable prefixes may cause routing loops or ambiguity: #{msgs.join('; ')}."
    end

    # Non-blocking sanity check for LOCAL_ALIASES=localTG:aliasTG[/dir]. The
    # reflector rejects (and skips) invalid entries at load; this mirrors those
    # rules so the operator sees why an alias won't take effect. Warns when:
    # the aliasTG is not owned by any LOCAL_PREFIX, the short side IS owned by a
    # prefix (nothing to re-home), a short key is duplicated, or an entry is
    # malformed. Returns a flash-ready string, or nil when all entries are sane.
    def local_alias_warnings(config)
      raw = config.global["LOCAL_ALIASES"].to_s.strip
      return nil if raw.blank?
      prefixes = config.global["LOCAL_PREFIX"].to_s.split(",").map(&:strip).reject(&:blank?)
      owned = ->(tg) { prefixes.any? { |p| tg.to_s.start_with?(p) } }
      seen = {}
      msgs = []
      raw.split(",").each do |entry|
        lhs, dir = entry.strip.split("/", 2)
        short_s, alias_s = lhs.to_s.split(":", 2).map { |x| x.to_s.strip }
        if short_s.to_s !~ /\A\d+\z/ || alias_s.to_s !~ /\A\d+\z/
          msgs << "\"#{entry.strip}\" is not localTG:aliasTG"
          next
        end
        msgs << "#{dir} is not a valid direction (use in or out)" if dir.present? && !%w[in out].include?(dir.strip.downcase)
        msgs << "alias #{alias_s} is not owned by any LOCAL_PREFIX" unless owned.call(alias_s)
        msgs << "short TG #{short_s} is already owned by a LOCAL_PREFIX (no alias needed)" if owned.call(short_s)
        msgs << "short TG #{short_s} is aliased more than once" if seen[short_s]
        seen[short_s] = true
      end
      return nil if msgs.empty?
      "Check LOCAL_ALIASES — the reflector will skip: #{msgs.join('; ')}."
    end

    def require_reflector_admin
      require_admin
      return if performed?
      unless current_user.reflector_admin?
        redirect_to root_path, alert: "Reflector admin access required"
      end
    end

    # Sends CFG pipe commands for all hot-reloadable fields so they take
    # effect immediately without restarting the reflector.
    HOT_GLOBAL_KEYS = %w[SQL_TIMEOUT SQL_TIMEOUT_BLOCKTIME ACCEPT_CALLSIGN REJECT_CALLSIGN CODECS].freeze

    def send_hot_cfg_commands(config)
      commands = []

      # USERS
      config.users.each { |callsign, group| commands << "CFG USERS #{callsign} #{group}" }

      # PASSWORDS
      config.passwords.each { |name, password| commands << "CFG PASSWORDS #{name} #{password}" }

      # TG rules
      config.tg_rules.each do |tg_num, rules|
        rules.each { |key, value| commands << "CFG TG##{tg_num} #{key} #{value}" }
      end

      # Hot GLOBAL keys
      HOT_GLOBAL_KEYS.each do |key|
        commands << "CFG GLOBAL #{key} #{config.global[key]}" if config.global[key].present?
      end

      ReflectorConfig.send_cfg_commands(commands) if commands.any?
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to send hot CFG commands: #{e.message}"
    end

    # Syncs users, passwords, cluster TGs, and per-trunk filters to the
    # reflector's config Redis store. Mirrors the key layout used by
    # `svxreflector --import-conf-to-redis`.
    def sync_redis_config(config)
      r = config.reflector_redis
      return unless r

      # ── Users: {prefix}:user:<callsign> → HSET group, enabled ──
      # Clear existing user keys and re-create from config
      r.scan_each(match: config.redis_key("user:*")) { |k| r.del(k) }
      config.users.each do |callsign, group|
        r.hset(config.redis_key("user:#{callsign}"), "group", group, "enabled", "1")
      end

      # ── Passwords: {prefix}:group:<name> → HSET password ──
      r.scan_each(match: config.redis_key("group:*")) { |k| r.del(k) }
      config.passwords.each do |name, password|
        r.hset(config.redis_key("group:#{name}"), "password", password)
      end

      # ── Cluster TGs: {prefix}:cluster:tgs → SADD ──
      cluster_key = config.redis_key("cluster:tgs")
      r.del(cluster_key)
      cluster_tgs = config.global["CLUSTER_TGS"].to_s.split(",").map(&:strip).reject(&:blank?)
      r.sadd(cluster_key, cluster_tgs) if cluster_tgs.any?

      # ── Per-trunk filters ──
      config.trunks.each do |section_name, trunk|
        label = section_name.delete_prefix("TRUNK_").downcase

        # Blacklist: {prefix}:trunk:<label>:blacklist → SADD
        bl_key = config.redis_key("trunk:#{label}:blacklist")
        r.del(bl_key)
        bl = trunk["BLACKLIST_TGS"].to_s.split(",").map(&:strip).reject(&:blank?)
        r.sadd(bl_key, bl) if bl.any?

        # Allow: {prefix}:trunk:<label>:allow → SADD
        al_key = config.redis_key("trunk:#{label}:allow")
        r.del(al_key)
        al = trunk["ALLOW_TGS"].to_s.split(",").map(&:strip).reject(&:blank?)
        r.sadd(al_key, al) if al.any?

        # TG map: {prefix}:trunk:<label>:tgmap → HSET peer_tg local_tg
        tm_key = config.redis_key("trunk:#{label}:tgmap")
        r.del(tm_key)
        trunk["TG_MAP"].to_s.split(",").map(&:strip).reject(&:blank?).each do |mapping|
          peer_tg, local_tg = mapping.split(":", 2)
          r.hset(tm_key, peer_tg.strip, local_tg.strip) if peer_tg.present? && local_tg.present?
        end

        # Peer definition: {prefix}:trunk:<label>:peer → HSET
        peer_key = config.redis_key("trunk:#{label}:peer")
        r.del(peer_key)
        peer_fields = {}
        peer_fields["host"] = trunk["HOST"] if trunk["HOST"].present?
        peer_fields["port"] = trunk["PORT"] if trunk["PORT"].present?
        peer_fields["secret"] = trunk["SECRET"] if trunk["SECRET"].present?
        peer_fields["remote_prefix"] = trunk["REMOTE_PREFIX"] if trunk["REMOTE_PREFIX"].present?
        peer_fields["routable_prefixes"] = trunk["ROUTABLE_PREFIXES"] if trunk["ROUTABLE_PREFIXES"].present?
        peer_fields["peer_id"] = trunk["PEER_ID"] if trunk["PEER_ID"].present?
        r.hset(peer_key, peer_fields) if peer_fields.any?
      end

      Rails.logger.info "[ReflectorConfig] Synced config to reflector Redis (#{config.users.size} users, #{config.trunks.size} trunks)"
    rescue => e
      Rails.logger.error "[ReflectorConfig] Redis config sync failed: #{e.message}"
    end

    # After saving config and restarting the reflector, immediately refresh
    # the cached /config so the UI reflects the new mode without waiting for
    # the updater's 60-second poll cycle.
    def refresh_reflector_config_cache
      status_url = Setting.get('reflector_status_url', ENV.fetch('REFLECTOR_STATUS_URL', 'http://svxreflector:8080/status'))
      # Give the reflector a moment to restart before fetching
      Thread.new do
        sleep 6
        begin
          uri = URI.parse(status_url)
          http = Net::HTTP.new(uri.host.delete('[]'), uri.port)
          http.use_ssl = uri.scheme == 'https'
          http.open_timeout = 5
          http.read_timeout = 5
          res = http.get(uri.request_uri)
          if res.is_a?(Net::HTTPSuccess)
            data = JSON.parse(res.body)
            config = data.slice('mode', 'version', 'local_prefix', 'satellite', 'cluster_tgs', 'twin', 'http_port', 'listen_port').compact
            # Own client: this thread outlives the request's shared one.
            conn = Redis.new(url: ENV.fetch('REDIS_URL', 'redis://redis:6379/1'))
            conn.set('reflector:config', config.to_json)
            conn.close
            Rails.logger.info "[ReflectorConfig] Refreshed config cache from /status after save"
          end
        rescue => e
          Rails.logger.warn "[ReflectorConfig] Config cache refresh failed: #{e.message}"
        end
      end
    end

    # Publish trunk STATUS_URLs to Redis so the updater can start polling threads
    # without needing direct access to svxreflector.conf
    def publish_trunk_status_urls(config = nil)
      config ||= ReflectorConfig.load
      urls = {}
      allow = {}
      config.trunks.each do |name, cfg|
        urls[name] = cfg['STATUS_URL'] if cfg['STATUS_URL'].present?
        # What this trunk actually carries, for peer-stat filtering: explicit
        # ALLOW_TGS if set, otherwise the peer's REMOTE_PREFIX(es) as prefixes.
        spec = cfg['ALLOW_TGS'].to_s.strip
        spec = cfg['REMOTE_PREFIX'].to_s.split(',').map { |p| "#{p.strip}*" }.reject { |p| p == '*' }.join(',') if spec.empty?
        allow[name] = spec if spec.present?
      end
      # trunk_allow_tgs is consumed by the poller (log_events) to keep peer
      # traffic on TGs this trunk doesn't carry out of statistics — see
      # ReflectorListener.tg_matches_filter?.
      redis.mset('reflector:trunk_status_urls', urls.to_json,
                 'reflector:trunk_allow_tgs', allow.to_json)
    rescue => e
      Rails.logger.warn "[ReflectorConfig] Failed to publish trunk STATUS_URLs: #{e.message}"
    end

    def restart_svxreflector
      require "net/http"
      require "socket"

      containers = docker_api_get("/containers/json")

      # Restart svxreflector
      reflector = containers.find { |c| c["Names"].any? { |n| n =~ /-svxreflector-\d+$/ } }
      if reflector
        Rails.logger.info "[ReflectorConfig] Restarting svxreflector #{reflector["Id"][0..11]}"
        docker_api_post("/containers/#{reflector["Id"]}/restart?t=5")
      else
        Rails.logger.error "[ReflectorConfig] svxreflector container not found"
      end

      # Restart updater (re-detects listener source)
      updater = containers.find { |c| c["Names"].any? { |n| n =~ /-updater-\d+$/ } }
      if updater
        Rails.logger.info "[ReflectorConfig] Restarting updater #{updater["Id"][0..11]}"
        docker_api_post("/containers/#{updater["Id"]}/restart?t=3")
      else
        Rails.logger.warn "[ReflectorConfig] updater container not found"
      end
    rescue => e
      Rails.logger.error "[ReflectorConfig] Failed to restart containers: #{e.class} #{e.message}"
    end

    def docker_api_get(path)
      sock = UNIXSocket.new("/var/run/docker.sock")
      sock.write("GET #{path} HTTP/1.0\r\nHost: localhost\r\n\r\n")
      response = sock.read
      sock.close
      body = response.split("\r\n\r\n", 2).last
      JSON.parse(body)
    end

    def docker_api_post(path)
      sock = UNIXSocket.new("/var/run/docker.sock")
      sock.write("POST #{path} HTTP/1.0\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n")
      response = sock.read
      sock.close
      Rails.logger.info "[ReflectorConfig] Docker API response: #{response.split("\r\n").first}"
    end

    def docker_api_post_json(path, data)
      json = data.to_json
      sock = UNIXSocket.new("/var/run/docker.sock")
      sock.write("POST #{path} HTTP/1.0\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: #{json.bytesize}\r\n\r\n#{json}")
      response = sock.read
      sock.close
      body = response.split("\r\n\r\n", 2).last
      JSON.parse(body) rescue {}
    end

    def find_reflector_container
      containers = docker_api_get("/containers/json")
      containers.find { |c| c["Names"].any? { |n| n =~ /-svxreflector-\d+$/ } }
    end

    def docker_exec(container_id, cmd)
      result = docker_api_post_json("/containers/#{container_id}/exec", {
        Cmd: cmd, AttachStdout: true, AttachStderr: true
      })
      exec_id = result["Id"]
      return "" unless exec_id

      start_body = { Detach: false, Tty: false }.to_json
      sock = UNIXSocket.new("/var/run/docker.sock")
      sock.write("POST /exec/#{exec_id}/start HTTP/1.0\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: #{start_body.bytesize}\r\n\r\n#{start_body}")
      response = sock.read
      sock.close

      raw = response.split("\r\n\r\n", 2).last
      parse_exec_output(raw)
    end

    def parse_exec_output(raw)
      output = ""
      pos = 0
      while pos + 8 <= raw.bytesize
        size = raw[pos + 4, 4].unpack1("N")
        break if pos + 8 + size > raw.bytesize
        output << raw[pos + 8, size]
        pos += 8 + size
      end
      output
    end
  end
end

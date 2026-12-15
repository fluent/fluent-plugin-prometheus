require 'fluent/plugin/input'
require 'fluent/version'
require 'fluent/plugin/prometheus'
require 'fluent/plugin/prometheus_metrics'
require 'ipaddr'
require 'net/http'
require 'openssl'
require 'zlib'

module Fluent::Plugin
  class PrometheusInput < Fluent::Plugin::Input
    Fluent::Plugin.register_input('prometheus', self)

    # The http_server helper supports IPv6 bind addresses since fluentd v1.20.0
    # (fluent/fluentd#5239).
    IPV6_HELPER_FLUENTD_VERSION = Gem::Version.new('1.20.0')
    private_constant :IPV6_HELPER_FLUENTD_VERSION

    helpers :thread, :http_server

    config_param :bind, :string, default: '127.0.0.1'
    config_param :port, :integer, default: 24231
    config_param :metrics_path, :string, default: '/metrics'
    config_param :aggregated_metrics_path, :string, default: '/aggregated_metrics'

    desc 'Enable ssl configuration for the server'
    config_section :ssl, required: false, multi: false do
      config_param :enable, :bool, default: false, deprecated: 'Use <transport tls> section'

      desc 'Path to the ssl certificate in PEM format.  Read from file and added to conf as "SSLCertificate"'
      config_param :certificate_path, :string, default: nil, deprecated: 'Use cert_path in <transport tls> section'

      desc 'Path to the ssl private key in PEM format.  Read from file and added to conf as "SSLPrivateKey"'
      config_param :private_key_path, :string, default: nil, deprecated: 'Use private_key_path in <transport tls> section'

      desc 'Path to CA in PEM format.  Read from file and added to conf as "SSLCACertificateFile"'
      config_param :ca_path, :string, default: nil, deprecated: 'Use ca_path in <transport tls> section'

      desc 'Additional ssl conf for the server.  Ref: https://github.com/ruby/webrick/blob/master/lib/webrick/ssl.rb'
      config_param :extra_conf, :hash, default: nil, symbolize_keys: true, deprecated: 'See http helper config'
    end

    desc 'Content encoding of the exposed metrics, Currently supported encoding is identity, gzip. Ref: https://prometheus.io/docs/instrumenting/exposition_formats/#basic-info'
    config_param :content_encoding, :enum, list: [:identity, :gzip], default: :identity

    desc 'Suppress repeated error logs in a certain period of time (1h) or until message was changed'
    config_param :ignore_error_log_interval, :time, default: 3600

    def initialize
      super
      @registry = ::Prometheus::Client.registry
      @secure = nil
      @error_log_throttle = nil
    end

    def configure(conf)
      super

      # Get how many workers we have
      sysconf = if self.respond_to?(:owner) && owner.respond_to?(:system_config)
                  owner.system_config
                elsif self.respond_to?(:system_config)
                  self.system_config
                else
                  nil
                end
      @num_workers = sysconf && sysconf.workers ? sysconf.workers : 1
      @secure = @transport_config.protocol == :tls || (@ssl && @ssl['enable'])

      @base_port = @port
      @port += fluentd_worker_id

      @error_log_throttle = Fluent::Plugin::Prometheus::LogThrottle.new(@ignore_error_log_interval)
    end

    def multi_workers_ready?
      true
    end

    def start
      super

      # Normalize bind address: strip brackets if present (for consistency)
      # Brackets are only for URI formatting, not for socket binding
      @bind = @bind[1..-2] if @bind.start_with?('[') && @bind.end_with?(']')

      scheme = @secure ? 'https' : 'http'
      # Format bind address properly for URLs (add brackets for IPv6)
      bind_display = @bind.include?(':') ? "[#{@bind}]" : @bind
      log.debug "listening prometheus http server on #{scheme}://#{bind_display}:#{@port}/#{@metrics_path} for worker#{fluentd_worker_id}"

      proto = @secure ? :tls : :tcp

      # extra_conf is passed to WEBrick as SSL options, so it needs WEBrick.
      # IPv6 is served by the http_server helper only where it behaves like WEBrick,
      # see #ipv6_served_by_helper?
      ipv6 = @bind.include?(':')
      use_webrick = (@ssl && @ssl['enable'] && @ssl['extra_conf']) || (ipv6 && !ipv6_served_by_helper?)

      # The WEBrick server only takes TLS settings from the deprecated <ssl> section
      if ipv6 && @secure && use_webrick
        raise Fluent::ConfigError, 'IPv6 with TLS needs fluentd v1.20.0 or later, <transport tls> instead of <ssl> extra_conf, and a specific bind address instead of :: or an address with a zone ID. Use bind 0.0.0.0 with TLS, or bind ::1 without TLS.'
      end

      if use_webrick
        start_webrick
        return
      end

      begin
        require 'async'
        require 'fluent/plugin/in_prometheus/async_wrapper'
        extend AsyncWrapper
      rescue LoadError => _
        # ignore
      end

      tls_opt = if @ssl && @ssl['enable']
                  ssl_config = {}

                  if (@ssl['certificate_path'] && @ssl['private_key_path'].nil?) || (@ssl['certificate_path'].nil? && @ssl['private_key_path'])
                    raise Fluent::ConfigError.new('both certificate_path and private_key_path must be defined')
                  end

                  if @ssl['certificate_path']
                    ssl_config['cert_path'] = @ssl['certificate_path']
                  end

                  if @ssl['private_key_path']
                    ssl_config['private_key_path'] = @ssl['private_key_path']
                  end

                  if @ssl['ca_path']
                    ssl_config['ca_path'] = @ssl['ca_path']
                    # Only ca_path is insecure in fluentd
                    # https://github.com/fluent/fluentd/blob/2236ad45197ba336fd9faf56f442252c8b226f25/lib/fluent/plugin_helper/cert_option.rb#L68
                    ssl_config['insecure'] = true
                  end

                  ssl_config
                end

      # Use raw bind address for socket binding (no brackets)
      # Brackets are only for URL/URI formatting, not for bind()
      http_server_create_http_server(:in_prometheus_server, addr: @bind, port: @port, logger: log, proto: proto, tls_opts: tls_opt) do |server|
        server.get(@metrics_path) { |_req| all_metrics }
        server.get(@aggregated_metrics_path) { |_req| all_workers_metrics }
      end
    end

    def shutdown
      if @webrick_server
        @webrick_server.shutdown
        @webrick_server = nil
      end
      super
    end

    private

    # For compatibility because http helper can't support extra_conf option
    # Also used for IPv6 addresses that the helper can't serve, see #ipv6_served_by_helper?
    def start_webrick
      require 'webrick/https'
      require 'webrick'

      config = {
        BindAddress: @bind,
        Port: @port,
        MaxClients: 100,
        Logger: WEBrick::Log.new(STDERR, WEBrick::Log::FATAL),
        AccessLog: [],
      }
      
      # Configure SSL if enabled
      if @ssl && @ssl['enable']
        if (@ssl['certificate_path'] && @ssl['private_key_path'].nil?) || (@ssl['certificate_path'].nil? && @ssl['private_key_path'])
          raise RuntimeError.new("certificate_path and private_key_path most both be defined")
        end

        ssl_config = {
          SSLEnable: true,
          SSLCertName: [['CN', 'nobody'], ['DC', 'example']]
        }

        if @ssl['certificate_path']
          cert = OpenSSL::X509::Certificate.new(File.read(@ssl['certificate_path']))
          ssl_config[:SSLCertificate] = cert
        end

        if @ssl['private_key_path']
          begin
            key_contents = File.read(@ssl['private_key_path'])
          rescue SystemCallError => e
            raise e.class, 'private_key_path', cause: nil
          end
          key = OpenSSL::PKey.read(key_contents)
          ssl_config[:SSLPrivateKey] = key
        end

        ssl_config[:SSLCACertificateFile] = @ssl['ca_path'] if @ssl['ca_path']
        ssl_config = ssl_config.merge(@ssl['extra_conf']) if @ssl['extra_conf']
        config = ssl_config.merge(config)
      end

      @log.on_debug do
        @log.debug("WEBrick conf: #{config}")
      end

      @webrick_server = WEBrick::HTTPServer.new(config)
      @webrick_server.mount_proc(@metrics_path) do |_req, res|
        status, header, body = all_metrics
        res.status = status
        copy_webrick_headers(header, res)
        res.body = body
        res
      end

      @webrick_server.mount_proc(@aggregated_metrics_path) do |_req, res|
        status, header, body = all_workers_metrics
        res.status = status
        copy_webrick_headers(header, res)
        res.body = body
        res
      end

      thread_create(:in_prometheus_webrick) do
        @webrick_server.start
      end
    end

    # The http_server helper serves IPv6 bind addresses from fluentd v1.20.0, except:
    # - the unspecified address (::), which WEBrick binds IPv6-only but the helper
    #   doesn't, so it would also accept IPv4 connections
    # - an address with a zone ID (fe80::1%eth0), which the helper can't build a URI for
    def ipv6_served_by_helper?
      return false if Gem::Version.new(Fluent::VERSION) < IPV6_HELPER_FLUENTD_VERSION
      return false if @bind.include?('%')

      !IPAddr.new(@bind).to_i.zero?
    rescue IPAddr::Error
      false
    end

    def copy_webrick_headers(header, res)
      header.each do |name, value|
        next if name == 'Content-Encoding' && value == 'identity'
        res[name] = value
      end
    end

    def all_metrics
      response(::Prometheus::Client::Formats::Text.marshal(@registry))
    rescue => e
      log_error_throttled(:metrics, "in_prometheus: failed to render metrics", error: e)
      [500, { 'Content-Type' => 'text/plain' }, "in_prometheus server error: <#{e.class}>"]
    end

    def all_workers_metrics
      full_result = PromMetricsAggregator.new

      send_request_to_each_worker do |resp|
        if resp.code.to_s == '200'
          full_result.add_metrics(resp.body)
        end
      end
      response(full_result.get_metrics)
    rescue => e
      log_error_throttled(:workers_metrics, "in_prometheus: failed to render workers metrics", error: e)
      [500, { 'Content-Type' => 'text/plain' }, "in_prometheus server error: <#{e.class}>"]
    end

    def send_request_to_each_worker
      # Convert bind address to localhost for inter-worker communication
      # 0.0.0.0 and :: are not connectable, use localhost instead
      bind = case @bind
             when '0.0.0.0'
               '127.0.0.1'
             when '::'
               '::1'  # IPv6 localhost
             else
               @bind
             end
      [*(@base_port...(@base_port + @num_workers))].each do |worker_port|
        do_request(host: bind, port: worker_port, secure: @secure) do |http|
          yield(http.get(@metrics_path))
        end
      end
    end

    # might be replaced by AsyncWrapper if async gem is installed
    def do_request(host:, port:, secure:)
      http = Net::HTTP.new(host, port)

      if secure
        http.use_ssl = true
        # target is our child process. so it's secure.
        http.verify_mode = OpenSSL::SSL::VERIFY_NONE
      end

      http.start do
        yield(http)
      end
    end

    def response(metrics)
      body = nil
      case @content_encoding
      when :gzip
        gzip = Zlib::GzipWriter.new(StringIO.new)
        gzip << metrics
        body = gzip.close.string
      when :identity
        body = metrics
      end
      [200, { 'Content-Type' => ::Prometheus::Client::Formats::Text::CONTENT_TYPE, 'Content-Encoding' => @content_encoding.to_s }, body]
    end

    def log_error_throttled(scope, message, error:)
      fingerprint = [error.class, error.message]
      emit, suppressed = @error_log_throttle.check(scope, fingerprint)
      return unless emit

      if suppressed > 0
        log.error message, error_class: error.class, error: error, suppressed_log_count: suppressed
      else
        log.error message, error_class: error.class, error: error
      end
    end
  end
end

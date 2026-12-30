require 'spec_helper'
require 'fluent/plugin/in_prometheus'
require 'fluent/test/driver/input'

require 'net/http'
require 'zlib'
require 'tmpdir'
require 'fileutils'

describe Fluent::Plugin::PrometheusInput do
  CONFIG = %[
  @type prometheus
]

  LOCAL_CONFIG = %[
  @type prometheus
  bind 127.0.0.1
]

  let(:config) { CONFIG }
  let(:port) { 24231 }
  let(:driver) { Fluent::Test::Driver::Input.new(Fluent::Plugin::PrometheusInput).configure(config) }

  describe '#configure' do
    describe 'bind' do
      let(:config) { CONFIG + %[
  bind ::1
] }
      it 'should be configurable' do
        expect(driver.instance.bind).to eq('::1')
      end
    end

    describe 'bind with brackets' do
      let(:config) { CONFIG + %[
  bind "[::1]"
] }
      it 'should remove the brackets' do
        expect(driver.instance.bind).to eq('::1')
      end
    end

    describe 'default bind' do
      let(:config) { CONFIG }
      it 'should be accessible from 127.0.0.1 by default' do
        expect(driver.instance.bind).to eq('127.0.0.1')
      end
    end

    describe 'port' do
      let(:config) { CONFIG + %[
  port 8888
] }
      it 'should be configurable' do
        expect(driver.instance.port).to eq(8888)
      end
    end

    describe 'metrics_path' do
      let(:config) { CONFIG + %[
  metrics_path /_test
] }
      it 'should be configurable' do
        expect(driver.instance.metrics_path).to eq('/_test')
      end
    end

    describe 'content_encoding_identity' do
      let(:config) { CONFIG + %[
    content_encoding identity
] }
      it 'should be configurable' do
        expect(driver.instance.content_encoding).to eq(:identity)
      end
    end

    describe 'content_encoding_gzip' do
      let(:config) { CONFIG + %[
    content_encoding gzip
] }
      it 'should be configurable' do
        expect(driver.instance.content_encoding).to eq(:gzip)
      end
    end

    describe 'default ignore_error_log_interval' do
      let(:config) { CONFIG }
      it 'should be 3600 seconds by default' do
        expect(driver.instance.ignore_error_log_interval).to eq(3600)
      end
    end

    describe 'error_log_interval' do
      let(:config) { CONFIG + %[
    ignore_error_log_interval 60
] }
      it 'should be configurable' do
        expect(driver.instance.ignore_error_log_interval).to eq(60)
      end
    end
  end

  describe '#start' do
    context 'with transport section' do
      let(:config) do
        %[
           @type prometheus
           bind 127.0.0.1
           <transport tls>
             insecure true
           </transport>
         ]
      end

      it 'returns 200' do
        driver.run(timeout: 1) do
          Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
            req = Net::HTTP::Get.new('/metrics')
            res = http.request(req)
            expect(res.code).to eq('200')
          end
        end
      end
    end

    context 'IPv6 with TLS' do
      let(:config) do
        %[
           @type prometheus
           bind ::1
           <transport tls>
             insecure true
           </transport>
         ]
      end

      it 'returns 200 with the http_server helper on fluentd v1.20.0 or later' do
        skip 'IPv6 not available on this system' unless ipv6_enabled?
        skip 'needs fluentd v1.20.0 or later' if Gem::Version.new(Fluent::VERSION) < Gem::Version.new('1.20.0')

        expect(driver.instance).not_to receive(:start_webrick)
        driver.run(timeout: 3) do
          Net::HTTP.start('::1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
            req = Net::HTTP::Get.new('/metrics')
            res = http.request(req)
            expect(res.code).to eq('200')
          end
        end
      end

      it 'raises ConfigError on fluentd older than v1.20.0' do
        stub_const('Fluent::VERSION', '1.19.4')
        expect { driver }.to raise_error(Fluent::ConfigError, /IPv6 with TLS needs fluentd v1.20.0 or later/)
      end
    end

    ['::', '0:0:0:0:0:0:0:0', 'fe80::1%eth0'].each do |address|
      context "IPv6 with TLS on #{address}" do
        let(:config) do
          %[
             @type prometheus
             bind #{address}
             <transport tls>
               insecure true
             </transport>
           ]
        end

        it 'raises ConfigError even on fluentd v1.20.0 or later' do
          stub_const('Fluent::VERSION', '1.20.0')
          expect { driver }.to raise_error(Fluent::ConfigError, /a specific bind address instead of ::/)
        end
      end
    end

    context 'IPv6 with <ssl> extra_conf' do
      let(:config) do
        %[
           @type prometheus
           bind ::1
           <ssl>
             enable true
             extra_conf {}
           </ssl>
         ]
      end

      it 'raises ConfigError even on fluentd v1.20.0 or later' do
        stub_const('Fluent::VERSION', '1.20.0')
        expect { driver }.to raise_error(Fluent::ConfigError, /IPv6 with TLS needs fluentd v1.20.0 or later/)
      end
    end

    context 'IPv6 without TLS' do
      let(:config) do
        %[
           @type prometheus
           bind ::1
         ]
      end

      it 'uses the http_server helper on fluentd v1.20.0 or later' do
        stub_const('Fluent::VERSION', '1.20.0')
        expect(driver.instance).not_to receive(:start_webrick)
        expect(driver.instance).to receive(:http_server_create_http_server).with(:in_prometheus_server, hash_including(addr: '::1', proto: :tcp))
        driver.run(timeout: 1)
      end

      it 'falls back to webrick on fluentd older than v1.20.0' do
        stub_const('Fluent::VERSION', '1.19.4')
        expect(driver.instance).to receive(:start_webrick).once
        expect(driver.instance).not_to receive(:http_server_create_http_server)
        driver.run(timeout: 1)
      end
    end

    # The helper doesn't set IPV6_V6ONLY and can't build a URI with a zone ID,
    # so these binds stay on WEBrick as before.
    ['::', '0:0:0:0:0:0:0:0', 'fe80::1%eth0'].each do |address|
      context "IPv6 without TLS on #{address}" do
        let(:config) do
          %[
             @type prometheus
             bind #{address}
           ]
        end

        it 'stays on webrick on fluentd v1.20.0 or later' do
          stub_const('Fluent::VERSION', '1.20.0')
          expect(driver.instance).to receive(:start_webrick).once do
            expect(driver.instance.bind).to eq(address)
          end
          expect(driver.instance).not_to receive(:http_server_create_http_server)
          driver.run(timeout: 1)
        end
      end
    end

    context 'old parameters are given' do
      context 'when extra_conf is used' do
        let(:config) do
          %[
            @type prometheus
            bind 127.0.0.1
            <ssl>
              enable true
              extra_conf { "SSLCertName": [["CN", "nobody"], ["DC", "example"]] }
            </ssl>
         ]
        end

        it 'uses webrick' do
          expect(driver.instance).to receive(:start_webrick).once
          driver.run(timeout: 1)
        end

        it 'returns 200' do
          driver.run(timeout: 1) do
            Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
              req = Net::HTTP::Get.new('/metrics')
              res = http.request(req)
              expect(res.code).to eq('200')
            end
          end
        end

        # Each of these requests needs a second connection to the same server.
        it 'returns 200 for concurrent /aggregated_metrics requests' do
          driver.run(timeout: 10) do
            threads = Array.new(10) do
              Thread.new do
                Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
                  http.get('/aggregated_metrics').code
                end
              end
            end
            expect(threads.map(&:value)).to all(eq('200'))
          ensure
            threads&.each(&:kill)
          end
        end

        it 'accepts a new connection while others are kept open' do
          driver.run(timeout: 10) do
            open_connections = []
            10.times do
              open_connections << Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true)
            end
            open_connections.each { |http| expect(http.get('/metrics').code).to eq('200') }
          ensure
            open_connections&.each(&:finish)
          end
        end

        context 'with MaxClients in extra_conf' do
          let(:config) do
            %[
              @type prometheus
              bind 127.0.0.1
              <ssl>
                enable true
                extra_conf { "SSLCertName": [["CN", "nobody"], ["DC", "example"]], "MaxClients": 1 }
              </ssl>
           ]
          end

          it 'ignores it and returns 200 for /aggregated_metrics' do
            driver.run(timeout: 10) do
              Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
                expect(http.get('/aggregated_metrics').code).to eq('200')
              end
            end
          end
        end

        context 'with content_encoding gzip' do
          let(:config) do
            %[
              @type prometheus
              bind 127.0.0.1
              content_encoding gzip
              <ssl>
                enable true
                extra_conf { "SSLCertName": [["CN", "nobody"], ["DC", "example"]] }
              </ssl>
           ]
          end

          %w[/metrics /aggregated_metrics].each do |path|
            it "sends the Content-Encoding header on #{path}" do
              driver.run(timeout: 1) do
                registry = driver.instance.instance_variable_get(:@registry)
                registry.counter(:test, docstring: "Testing metrics") unless registry.exist?(:test)
                Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
                  req = Net::HTTP::Get.new(path)
                  req['accept-encoding'] = nil
                  res = http.request(req)
                  expect(res.code).to eq('200')
                  expect(res['content-encoding']).to eq('gzip')
                  expect(Zlib.gunzip(res.body.to_s)).to include("# HELP test Testing metrics")
                end
              end
            end
          end
        end

        context 'with content_encoding identity' do
          let(:config) do
            %[
              @type prometheus
              bind 127.0.0.1
              <ssl>
                enable true
                extra_conf { "SSLCertName": [["CN", "nobody"], ["DC", "example"]] }
              </ssl>
           ]
          end

          %w[/metrics /aggregated_metrics].each do |path|
            it "sends no Content-Encoding header on #{path}" do
              driver.run(timeout: 1) do
                registry = driver.instance.instance_variable_get(:@registry)
                registry.counter(:test, docstring: "Testing metrics") unless registry.exist?(:test)
                Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
                  req = Net::HTTP::Get.new(path)
                  req['accept-encoding'] = nil
                  res = http.request(req)
                  expect(res.code).to eq('200')
                  expect(res['content-encoding']).to be_nil
                  expect(res.body).to include("# HELP test Testing metrics")
                end
              end
            end
          end
        end
      end

      context 'when extra_conf is used with certificate_path and private_key_path' do
        let(:tmpdir) { Dir.mktmpdir }
        let(:key) { OpenSSL::PKey::RSA.new(2048) }
        let(:cert) do
          cert = OpenSSL::X509::Certificate.new
          cert.version = 2
          cert.serial = 1
          cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
          cert.public_key = key.public_key
          cert.not_before = Time.now - 60
          cert.not_after = Time.now + 3600
          cert.sign(key, OpenSSL::Digest::SHA256.new)
          cert
        end
        let(:cert_path) { File.join(tmpdir, 'cert.pem').tap { |path| File.write(path, cert.to_pem) } }
        let(:private_key_path) { File.join(tmpdir, 'key.pem').tap { |path| File.write(path, key.to_pem) } }
        let(:config) do
          %[
            @type prometheus
            bind 127.0.0.1
            <ssl>
              enable true
              certificate_path #{cert_path}
              private_key_path #{private_key_path}
              extra_conf { "SSLVerifyClient": 0 }
            </ssl>
         ]
        end

        after { FileUtils.rm_rf(tmpdir) }

        it 'serves the given certificate' do
          driver.run(timeout: 1) do
            Net::HTTP.start('127.0.0.1', port, verify_mode: OpenSSL::SSL::VERIFY_NONE, use_ssl: true) do |http|
              res = http.request(Net::HTTP::Get.new('/metrics'))
              expect(res.code).to eq('200')
              expect(http.peer_cert.to_der).to eq(cert.to_der)
            end
          end
        end

        context 'when private_key_path holds the key itself instead of a path' do
          let(:private_key_path) { %["#{key.to_pem.gsub("\n", '\n')}"] }

          it 'raises an error that does not include the key' do
            expect { driver.run(timeout: 1) }.to raise_error(SystemCallError) { |e|
              expect(e.message).to eq(e.class.new('private_key_path').message)
              expect(e.cause).to be_nil
            }
          end
        end
      end

      context 'cert_path and private_key_path combination' do
        let(:config) do
          %[
            @type prometheus
            bind 127.0.0.1
            <ssl>
              enable true
              certificate_path path
              private_key_path path1
            </ssl>
          ]
        end

        it 'converts them into new transport section' do
          expect(driver.instance).to receive(:http_server_create_http_server).with(
                                       :in_prometheus_server,
                                       addr: anything,
                                       logger: anything,
                                       port: anything,
                                       proto: :tls,
                                       tls_opts: { 'cert_path' => 'path', 'private_key_path' => 'path1' }
                                     ).once

          driver.run(timeout: 1)
        end
      end

      context 'insecure and ca_path' do
        let(:config) do
          %[
            @type prometheus
            bind 127.0.0.1
            <ssl>
              enable true
              ca_path path
            </ssl>
           ]
        end

        it 'converts them into new transport section' do
          expect(driver.instance).to receive(:http_server_create_http_server).with(
                                       :in_prometheus_server,
                                       addr: anything,
                                       logger: anything,
                                       port: anything,
                                       proto: :tls,
                                       tls_opts: { 'ca_path' => 'path', 'insecure' => true }
                                     ).once

          driver.run(timeout: 1)
        end
      end

      ['certificate_path', 'private_key_path'].each do |param|
        ['', 'extra_conf {}'].each do |extra_conf|
          context "when only #{param} is given#{' with extra_conf' unless extra_conf.empty?}" do
            let(:ssl_enable) { true }
            let(:config) do
              %[
                @type prometheus
                bind 127.0.0.1
                <ssl>
                  enable #{ssl_enable}
                  #{param} path
                  #{extra_conf}
                </ssl>
              ]
            end

            it 'raises ConfigError' do
              expect { driver }.to raise_error(Fluent::ConfigError, 'both certificate_path and private_key_path must be defined')
            end

            context 'and enable is false' do
              let(:ssl_enable) { false }

              it 'does not raise an error' do
                expect { driver }.not_to raise_error
              end
            end
          end
        end
      end
    end
  end

  describe '#run' do
    context '/metrics' do
      let(:config) { LOCAL_CONFIG }
      it 'returns 200' do
        driver.run(timeout: 1) do
          Net::HTTP.start("127.0.0.1", port) do |http|
            req = Net::HTTP::Get.new("/metrics")
            res = http.request(req)
            expect(res.code).to eq('200')
          end
        end
      end
    end

    context '/foo' do
      let(:config) { LOCAL_CONFIG }
      it 'does not return 200' do
        driver.run(timeout: 1) do
          Net::HTTP.start("127.0.0.1", port) do |http|
            req = Net::HTTP::Get.new("/foo")
            res = http.request(req)
            expect(res.code).not_to eq('200')
          end
        end
      end
    end

    context 'response content_encoding identity' do
      let(:config) { LOCAL_CONFIG + %[
        content_encoding identity
  ] }
      it 'exposes metric' do
        driver.run(timeout: 1) do
          registry = driver.instance.instance_variable_get(:@registry)
          registry.counter(:test,docstring: "Testing metrics") unless registry.exist?(:test)
          Net::HTTP.start("127.0.0.1", port) do |http|
            req = Net::HTTP::Get.new("/metrics")
            req['accept-encoding'] = nil
            res = http.request(req)
            expect(res.body).to include("test Testing metrics")
          end
        end
      end
    end

    context 'response content_encoding gzip' do
      let(:config) { LOCAL_CONFIG + %[
        content_encoding gzip
  ] }
      it 'exposes metric' do
        driver.run(timeout: 1) do
          registry = driver.instance.instance_variable_get(:@registry)
          registry.counter(:test,docstring: "Testing metrics") unless registry.exist?(:test)
          Net::HTTP.start("127.0.0.1", port) do |http|
            req = Net::HTTP::Get.new("/metrics")
            req['accept-encoding'] = nil
            res = http.request(req)
            gzip = Zlib::GzipReader.new(StringIO.new(res.body.to_s))
            expect(gzip.read).to include("test Testing metrics")
          end
        end
      end
    end
  end

  describe '#run /aggregated_metrics' do
    shared_examples 'aggregated metrics' do |encoding|
      let(:config) { LOCAL_CONFIG + %[
        content_encoding #{encoding}
  ] }

      it 'aggregates the metrics of the workers' do
        driver.run(timeout: 1) do
          registry = driver.instance.instance_variable_get(:@registry)
          registry.counter(:test, docstring: "Testing metrics") unless registry.exist?(:test)
          Net::HTTP.start("127.0.0.1", port) do |http|
            req = Net::HTTP::Get.new("/aggregated_metrics")
            req['accept-encoding'] = nil
            res = http.request(req)
            expect(res.code).to eq('200')
            expect(res['content-encoding']).to eq(encoding)
            body = encoding == 'gzip' ? Zlib::GzipReader.new(StringIO.new(res.body.to_s)).read : res.body
            expect(body).to include("# HELP test Testing metrics")
          end
        end
      end
    end

    context 'content_encoding identity' do
      include_examples 'aggregated metrics', 'identity'
    end

    context 'content_encoding gzip' do
      include_examples 'aggregated metrics', 'gzip'

      it 'aggregates a non-ASCII label value when the default external encoding is US-ASCII' do
        default_external = Encoding.default_external
        driver.run(timeout: 1) do
          registry = driver.instance.instance_variable_get(:@registry)
          counter = registry.exist?(:test_label) ? registry.get(:test_label) : registry.counter(:test_label, docstring: "Testing labels", labels: [:msg])
          counter.increment(labels: { msg: "\u65e5\u672c\u8a9e" })
          Encoding.default_external = Encoding::US_ASCII
          Net::HTTP.start("127.0.0.1", port) do |http|
            req = Net::HTTP::Get.new("/aggregated_metrics")
            req['accept-encoding'] = nil
            res = http.request(req)
            expect(res.code).to eq('200')
            body = Zlib.gunzip(res.body.to_s).force_encoding(Encoding::UTF_8)
            expect(body).to include(%[test_label{msg="\u65e5\u672c\u8a9e"} 1.0])
          end
        end
      ensure
        Encoding.default_external = default_external
      end
    end
  end

  describe '#run_multi_workers' do
    context '/metrics' do
      Fluent::SystemConfig.overwrite_system_config('workers' => 4) do
        let(:config) { FULL_CONFIG + %[
          port #{port - 2}
        ] }

        it 'should configure port using sequential number' do
          driver = Fluent::Test::Driver::Input.new(Fluent::Plugin::PrometheusInput)
          driver.instance.instance_eval{ @_fluentd_worker_id = 2 }
          driver.configure(config)
          expect(driver.instance.port).to eq(port)
          driver.run(timeout: 1) do
            Net::HTTP.start("127.0.0.1", port) do |http|
              req = Net::HTTP::Get.new("/metrics")
              res = http.request(req)
              expect(res.code).to eq('200')
            end
          end
        end
      end
    end
  end

  describe '#run with IPv6' do
    shared_examples 'IPv6 server binding' do |bind_addr, connect_addr, description|
      let(:config) do
        # Quote the bind address if it contains brackets
        bind_value = bind_addr.include?('[') ? "\"#{bind_addr}\"" : bind_addr
        %[
          @type prometheus
          bind #{bind_value}
        ]
      end

      it description do
        skip 'IPv6 not available on this system' unless ipv6_enabled?

        driver.run(timeout: 3) do
          Net::HTTP.start(connect_addr, port) do |http|
            req = Net::HTTP::Get.new('/metrics')
            res = http.request(req)
            expect(res.code).to eq('200')
          end
        end
      end
    end

    context 'IPv6 loopback address ::1' do
      include_examples 'IPv6 server binding', '::1', '::1', 'binds and serves on IPv6 loopback address'
    end

    context 'IPv6 any address ::' do
      include_examples 'IPv6 server binding', '::', '::1', 'binds on :: and connects via ::1'

      it 'is IPv6 only and refuses IPv4 connections' do
        skip 'IPv6 not available on this system' unless ipv6_enabled?

        driver.run(timeout: 3) do
          expect { TCPSocket.new('127.0.0.1', port).close }.to raise_error(Errno::ECONNREFUSED)
        end
      end
    end

    context 'pre-bracketed IPv6 address [::1]' do
      include_examples 'IPv6 server binding', '[::1]', '::1', 'handles pre-bracketed address correctly'
    end
  end

  describe 'error handling (information disclosure)' do
    let(:config) { LOCAL_CONFIG }
    let(:secret_message) { 'dummy secret detail: password=deadbeef' }

    shared_examples 'suppressed exception response' do
      it 'returns 500 with text/plain' do
        status, header, _body = subject
        expect(status).to eq(500)
        expect(header['Content-Type']).to eq('text/plain')
      end

      it 'exposes the exception class only' do
        _status, _header, body = subject
        expect(body).to eq('in_prometheus server error: <RuntimeError>')
        expect(body).not_to include(secret_message)
      end

      it 'logs the detail on the server side' do
        subject
        expect(driver.logs.any? { |log| log.include?(log_message) }).to be true
        expect(driver.logs.any? { |log| log.include?(secret_message) }).to be true
      end
    end

    context '#all_metrics' do
      subject { driver.instance.send(:all_metrics) }

      let(:log_message) { 'in_prometheus: failed to render metrics' }

      before do
        allow(::Prometheus::Client::Formats::Text).to receive(:marshal).and_raise(RuntimeError, secret_message)
      end

      include_examples 'suppressed exception response'
    end

    context '#all_workers_metrics' do
      subject { driver.instance.send(:all_workers_metrics) }

      let(:log_message) { 'in_prometheus: failed to render workers metrics' }

      before do
        allow(driver.instance).to receive(:send_request_to_each_worker).and_raise(RuntimeError, secret_message)
      end

      include_examples 'suppressed exception response'
    end

    context 'over HTTP' do
      before do
        allow(::Prometheus::Client::Formats::Text).to receive(:marshal).and_raise(RuntimeError, secret_message)
      end

      it 'does not leak the exception message to the client' do
        driver.run(timeout: 1) do
          Net::HTTP.start('127.0.0.1', port) do |http|
            req = Net::HTTP::Get.new('/metrics')
            res = http.request(req)
            expect(res.code).to eq('500')
            expect(res.body).to eq('in_prometheus server error: <RuntimeError>')
            expect(res.body).not_to include(secret_message)
          end
        end
      end
    end
  end

  # The LogThrottle spec covers the throttling itself. These examples cover how
  # in_prometheus uses it: the scope it throttles on, the fingerprint it makes
  # from an error, the suppressed_log_count in the log, and what the client
  # gets meanwhile.
  describe 'error log throttling' do
    let(:config) { LOCAL_CONFIG }
    let(:secret_message) { 'dummy secret detail: password=deadbeef' }
    let(:log_message) { 'in_prometheus: failed to render metrics' }
    let(:workers_log_message) { 'in_prometheus: failed to render workers metrics' }

    # Fluent::Clock.now is monotonic, so a plain Hash is enough to drive it
    let(:clock) { { now: 1000.0 } }

    def error_logs(message)
      driver.logs.select { |log| log.include?(message) }
    end

    context 'when rendering metrics keeps failing' do
      before do
        allow(Fluent::Clock).to receive(:now) { clock[:now] }
        allow(::Prometheus::Client::Formats::Text).to receive(:marshal).and_raise(RuntimeError, secret_message)
      end

      # every iteration raises from the same line, so the exceptions are equal
      # to each other and only ignore_error_log_interval can let a log through
      it 'logs the repeated same failure only once within ignore_error_log_interval' do
        5.times { driver.instance.send(:all_metrics) }
        expect(error_logs(log_message).size).to eq(1)
      end

      it 'keeps returning 500 to the client even while the log is suppressed' do
        responses = 5.times.map { driver.instance.send(:all_metrics) }
        expect(error_logs(log_message).size).to eq(1)
        responses.each do |status, _header, body|
          expect(status).to eq(500)
          expect(body).to eq('in_prometheus server error: <RuntimeError>')
        end
      end

      it 'reports how many logs were suppressed in the meantime' do
        3.times { driver.instance.send(:all_metrics) }
        clock[:now] += driver.instance.ignore_error_log_interval
        driver.instance.send(:all_metrics)
        logs = error_logs(log_message)
        expect(logs.size).to eq(2)
        expect(logs.first).not_to include('suppressed_log_count')
        expect(logs.last).to include('suppressed_log_count=2')
      end
    end

    describe 'telling the errors apart' do
      before do
        allow(Fluent::Clock).to receive(:now) { clock[:now] }
      end

      def log_error(scope, message, error)
        driver.instance.send(:log_error_throttled, scope, message, error: error)
      end

      # the class and the message both take part in the fingerprint
      it 'logs immediately when the error class differs' do
        log_error(:metrics, log_message, RuntimeError.new(secret_message))
        log_error(:metrics, log_message, ArgumentError.new(secret_message))
        expect(error_logs(log_message).size).to eq(2)
      end

      it 'logs immediately when the error differs' do
        log_error(:metrics, log_message, RuntimeError.new(secret_message))
        log_error(:metrics, log_message, RuntimeError.new('another failure'))
        expect(error_logs(log_message).size).to eq(2)
      end

      # the scope, not the log message, picks the slot to throttle on
      it 'suppresses an equal error within a scope even when the log message differs' do
        error = RuntimeError.new(secret_message)
        log_error(:metrics, log_message, error)
        log_error(:metrics, workers_log_message, error)
        expect(error_logs(workers_log_message)).to be_empty
      end

      # the only example which takes the interval from the configuration
      context 'with ignore_error_log_interval 0' do
        let(:config) { LOCAL_CONFIG + %[
  ignore_error_log_interval 0
] }

        it 'logs every occurrence of the same error' do
          3.times { log_error(:metrics, log_message, RuntimeError.new(secret_message)) }
          expect(error_logs(log_message).size).to eq(3)
        end
      end
    end

    # /metrics and /aggregated_metrics are usually scraped in turn, so both of
    # them must be throttled on their own slot
    context 'when both endpoints keep failing alternately' do
      before do
        allow(Fluent::Clock).to receive(:now) { clock[:now] }
        allow(::Prometheus::Client::Formats::Text).to receive(:marshal).and_raise(RuntimeError, secret_message)
        allow(driver.instance).to receive(:send_request_to_each_worker).and_raise(ArgumentError, 'another failure')
      end

      it 'logs each failure only once within ignore_error_log_interval' do
        5.times do
          driver.instance.send(:all_metrics)
          driver.instance.send(:all_workers_metrics)
        end
        expect(error_logs(log_message).size).to eq(1)
        expect(error_logs(workers_log_message).size).to eq(1)
      end
    end
  end
end

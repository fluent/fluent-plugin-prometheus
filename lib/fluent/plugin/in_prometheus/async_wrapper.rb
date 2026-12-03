require 'async'
require 'async/http/endpoint'
require 'zlib'

module Fluent::Plugin
  class PrometheusInput
    module AsyncWrapper
      def do_request(host:, port:, secure:)
        # Format host for URI - bracket IPv6 addresses if not already bracketed
        uri_host = if host.include?(':') && !host.start_with?('[')
                     "[#{host}]"
                   else
                     host
                   end
        
        options = AsyncWrapper.const_defined?(:ConnectWrapper, false) ? { wrapper: ConnectWrapper.new } : {}
        endpoint =
          if secure
            context = OpenSSL::SSL::SSLContext.new
            context.verify_mode = OpenSSL::SSL::VERIFY_NONE
            Async::HTTP::Endpoint.parse("https://#{uri_host}:#{port}", ssl_context: context, **options)
          else
            Async::HTTP::Endpoint.parse("http://#{uri_host}:#{port}", **options)
          end

        Async::HTTP::Client.open(endpoint) do |client|
          yield(AsyncHttpWrapper.new(client))
        end
      end

      Response = Struct.new(:code, :body, :headers)

      # When the host name resolves to more than one address, IO::Endpoint
      # tries the next address after any error from a connect, also after the
      # timeout of AsyncHttpWrapper#get. The timer has fired by then, so
      # nothing would limit the request any more. Raise the timeout again
      # for the next addresses instead.
      #
      # async-http before 0.65 builds its endpoints on async-io instead. Its
      # HostEndpoint only tries the next address after a refused or
      # unreachable connect, so the timeout is not lost there.
      if defined?(::IO::Endpoint::Generic) && Async::HTTP::Endpoint < ::IO::Endpoint::Generic
        require 'io/endpoint/wrapper'

        class ConnectWrapper < ::IO::Endpoint::Wrapper
          def connect(*arguments, **options, &block)
            raise @timeout if @timeout
            super
          rescue Async::TimeoutError => error
            @timeout = error
            raise
          end
        end
      end

      class AsyncHttpWrapper
        # Async::HTTP has no timeout of its own, so a worker that accepts the
        # connection but never answers would hold /aggregated_metrics forever.
        # Give up after 60 seconds for the whole request, from connecting to
        # reading the body. Net::HTTP waits up to 60 seconds for each read instead.
        REQUEST_TIMEOUT = 60

        def initialize(http)
          @http = http
        end

        def get(path)
          # The request runs in this task, so a timeout is raised inside it and
          # releases its connection.
          Async::Task.current.with_timeout(REQUEST_TIMEOUT) do
            response = @http.get(path)

            body = response.read || ''
            # Net::HTTP decodes the body by itself. The workers encode their
            # response with content_encoding, so decode it here as well.
            if response.headers['content-encoding']&.include?('gzip')
              body = Zlib.gunzip(body)
            end

            Response.new(response.status.to_s, body, response.headers)
          end
        end
      end
    end
  end
end

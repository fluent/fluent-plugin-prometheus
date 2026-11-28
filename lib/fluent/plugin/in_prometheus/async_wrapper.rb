require 'async'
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
        
        endpoint =
          if secure
            context = OpenSSL::SSL::SSLContext.new
            context.verify_mode = OpenSSL::SSL::VERIFY_NONE
            Async::HTTP::Endpoint.parse("https://#{uri_host}:#{port}", ssl_context: context)
          else
            Async::HTTP::Endpoint.parse("http://#{uri_host}:#{port}")
          end

        Async::HTTP::Client.open(endpoint) do |client|
          yield(AsyncHttpWrapper.new(client))
        end
      end

      Response = Struct.new(:code, :body, :headers)

      class AsyncHttpWrapper
        # Async::HTTP has no timeout of its own, so a worker that accepts the
        # connection but never answers would hold /aggregated_metrics forever.
        # Give up after 60 seconds, the default read timeout of Net::HTTP.
        REQUEST_TIMEOUT = 60

        def initialize(http)
          @http = http
        end

        def get(path)
          Async::Task.current.with_timeout(REQUEST_TIMEOUT) do
            error = nil
            request = Async::Task.current.async {
              begin
                @http.get(path)
              rescue => e               # Async::Reactor rescue all error. handle it by itself
                error = e
              end
            }
            begin
              response = request.wait
            ensure
              # After a timeout the request still holds its connection, and
              # closing the client would wait for it.
              request.stop
            end

            if error
              raise error
            end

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

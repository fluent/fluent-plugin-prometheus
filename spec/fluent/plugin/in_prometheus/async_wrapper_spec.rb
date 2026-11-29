require 'spec_helper'
require 'fluent/plugin/in_prometheus'
begin
  require 'async/http'
rescue LoadError
  # async-http is a runtime dependency of fluentd v1.19.0 and later only.
  return
end
require 'fluent/plugin/in_prometheus/async_wrapper'
require 'socket'

describe Fluent::Plugin::PrometheusInput::AsyncWrapper do
  let(:client) { Object.new.extend(described_class) }

  it 'times out before a slow worker responds' do
    stub_const("#{described_class}::AsyncHttpWrapper::REQUEST_TIMEOUT", 0.5)
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    answered = Queue.new
    acceptor = Thread.new do
      socket = server.accept
      begin
        sleep 3
        answered << true
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
      rescue IOError, SystemCallError
      ensure
        socket.close
      end
    end

    expect {
      Sync do
        client.do_request(host: '127.0.0.1', port: port, secure: false) do |http|
          http.get('/metrics')
        end
      end
    }.to raise_error(Async::TimeoutError)
    expect(answered).to be_empty
  ensure
    acceptor&.kill
    acceptor&.join
    server&.close
  end
end

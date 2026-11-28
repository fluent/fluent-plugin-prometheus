require 'spec_helper'
require 'fluent/plugin/in_prometheus'
require 'fluent/plugin/in_prometheus/async_wrapper'
require 'socket'

describe Fluent::Plugin::PrometheusInput::AsyncWrapper do
  let(:client) { Object.new.extend(described_class) }

  it 'gives up on a worker that accepts the connection but does not respond' do
    stub_const("#{described_class}::AsyncHttpWrapper::REQUEST_TIMEOUT", 0.5)
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    accepted = []
    acceptor = Thread.new { loop { accepted << server.accept } }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect {
      Sync do
        client.do_request(host: '127.0.0.1', port: port, secure: false) do |http|
          http.get('/metrics')
        end
      end
    }.to raise_error(Async::TimeoutError)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
  ensure
    acceptor&.kill
    accepted&.each(&:close)
    server&.close
  end
end
